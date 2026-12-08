//! The single MTP session. Every method runs to completion before the next
//! request is read, so device access is serialized without locks.

use crate::names::{duplicate_flags, is_valid_component};
use crate::protocol::{
    DeviceSummary, Entry, ErrorBody, MAX_READ_LENGTH, StorageSummary, Timestamp,
};
use futures::executor::block_on;
use mtp_rs::mtp::{MtpDevice, Storage};
use mtp_rs::{
    ByteRange, Error as MtpError, NewObjectInfo, ObjectHandle, ObjectInfo, StorageId, UploadError,
    UploadPacing, UtcOffset,
};
use std::fs::File;
use std::io::{self, Read};
use std::rc::Rc;

/// Bytes read from the local file and handed to the device per step. Bounds
/// memory and spaces progress frames.
const UPLOAD_CHUNK: u64 = 1024 * 1024;

/// A failed operation. `Io` means the output sink broke (the parent is gone);
/// the process must stop rather than report it to the device client.
pub enum Failure {
    Reply(ErrorBody),
    Io(io::Error),
}

impl From<ErrorBody> for Failure {
    fn from(error: ErrorBody) -> Self {
        Failure::Reply(error)
    }
}

pub type Outcome<T> = Result<T, Failure>;

struct OpenDevice {
    device: MtpDevice,
    storages: Vec<Rc<Storage>>,
}

#[derive(Default)]
pub struct Session {
    open: Option<OpenDevice>,
}

impl Session {
    pub fn devices(&self) -> Outcome<Vec<DeviceSummary>> {
        let devices = MtpDevice::list_devices().map_err(|e| map_error(&e))?;
        Ok(devices
            .into_iter()
            .map(|d| DeviceSummary {
                serial: d.serial_number,
                vendor_id: d.vendor_id,
                product_id: d.product_id,
                manufacturer: d.manufacturer,
                product: d.product,
                location_id: d.location_id,
                model: None,
            })
            .collect())
    }

    /// Opens exactly one device: the given USB serial, or the only one present.
    pub fn open(&mut self, serial: Option<&str>) -> Outcome<(DeviceSummary, Vec<StorageSummary>)> {
        if self.open.is_some() {
            return Err(ErrorBody::new("already_open", "an MTP session is already open").into());
        }

        let candidates = self.devices()?;
        let chosen = match serial {
            Some(serial) => candidates
                .into_iter()
                .find(|d| d.serial.as_deref() == Some(serial))
                .ok_or_else(|| {
                    ErrorBody::new("no_device", format!("no MTP device with serial {serial}"))
                })?,
            None => match candidates.len() {
                0 => return Err(ErrorBody::new("no_device", "no MTP device is connected").into()),
                1 => candidates.into_iter().next().expect("one candidate"),
                _ => {
                    let serials: Vec<String> = candidates
                        .iter()
                        .map(|d| {
                            d.serial
                                .clone()
                                .unwrap_or_else(|| format!("location {:x}", d.location_id))
                        })
                        .collect();
                    return Err(ErrorBody::new(
                        "multiple_devices",
                        format!("multiple MTP devices; choose one: {}", serials.join(", ")),
                    )
                    .into());
                }
            },
        };

        let device =
            block_on(MtpDevice::open_by_location(chosen.location_id)).map_err(|e| map_error(&e))?;
        let mut chosen = chosen;
        chosen.model = Some(device.device_info().model.clone());
        self.open = Some(OpenDevice {
            device,
            storages: Vec::new(),
        });
        let storages = self.storages()?;
        Ok((chosen, storages))
    }

    /// Re-reads storages. Android reports none while the phone is locked or not
    /// in File transfer mode; that is an empty list, not an error.
    pub fn storages(&mut self) -> Outcome<Vec<StorageSummary>> {
        let open = self.require_open()?;
        let storages = block_on(open.device.storages()).map_err(|e| map_error(&e));
        let storages = self.end_session_if_dead(storages)?;
        let open = self.require_open()?;
        let can_write = open.device.supports_upload();
        let summaries = storages
            .iter()
            .map(|s| {
                let info = s.info();
                StorageSummary {
                    id: s.id().0,
                    description: info.description.clone(),
                    total_bytes: info.total_capacity,
                    free_bytes: info.free_space,
                    writable: can_write && info.is_writable,
                }
            })
            .collect();
        open.storages = storages.into_iter().map(Rc::new).collect();
        Ok(summaries)
    }

    pub fn list(&mut self, storage: u64, parent: Option<u64>) -> Outcome<Vec<Entry>> {
        let storage = self.storage(storage)?;
        if let Some(parent) = parent {
            let info = self.run(block_on(storage.get_object_info(ObjectHandle(parent))))?;
            if !info.is_folder() {
                return Err(ErrorBody::new(
                    "not_a_directory",
                    format!("object {parent} is not a folder"),
                )
                .into());
            }
        }
        let objects = self.run(block_on(storage.list_objects(parent.map(ObjectHandle))))?;
        Ok(entries(objects))
    }

    pub fn stat(&mut self, storage: u64, handle: u64) -> Outcome<Entry> {
        let storage = self.storage(storage)?;
        let info = self.run(block_on(storage.get_object_info(ObjectHandle(handle))))?;
        Ok(entry(&info, false))
    }

    /// Walks path components from the storage root. A component matching more
    /// than one object by bytes is ambiguous, not "the first one".
    pub fn resolve(&mut self, storage: u64, path: &[String]) -> Outcome<Entry> {
        let mut current = Entry {
            handle: ObjectHandle::ROOT.0,
            parent: ObjectHandle::ROOT.0,
            name: String::new(),
            size: 0,
            folder: true,
            modified: None,
            duplicate: false,
            valid_name: true,
        };
        for (index, component) in path.iter().enumerate() {
            if !is_valid_component(component) {
                return Err(ErrorBody::new(
                    "invalid_request",
                    format!("invalid path component {component:?}"),
                )
                .into());
            }
            if !current.folder {
                return Err(ErrorBody::new("not_a_directory", path[..index].join("/")).into());
            }
            let parent = (current.handle != ObjectHandle::ROOT.0).then_some(current.handle);
            let children = self.list(storage, parent)?;
            let mut matches = children
                .into_iter()
                .filter(|e| e.name.as_bytes() == component.as_bytes());
            let found = matches
                .next()
                .ok_or_else(|| ErrorBody::new("not_found", path[..=index].join("/")))?;
            if matches.next().is_some() {
                return Err(ErrorBody::new("ambiguous_name", path[..=index].join("/")).into());
            }
            current = found;
        }
        Ok(current)
    }

    /// Streams `[offset, offset + length)` of a file to `sink`, clamped to the
    /// file size. Returns the bytes delivered. A short transfer is an error,
    /// never a silent success.
    pub fn read(
        &mut self,
        storage: u64,
        handle: u64,
        offset: u64,
        length: u64,
        mut sink: impl FnMut(&[u8]) -> io::Result<()>,
    ) -> Outcome<u64> {
        if length > MAX_READ_LENGTH {
            return Err(ErrorBody::new(
                "invalid_request",
                format!("read length exceeds {MAX_READ_LENGTH}"),
            )
            .into());
        }
        let storage = self.storage(storage)?;
        let info = self.run(block_on(storage.get_object_info(ObjectHandle(handle))))?;
        if info.is_folder() {
            return Err(
                ErrorBody::new("is_a_directory", format!("object {handle} is a folder")).into(),
            );
        }
        if length == 0 || offset >= info.size {
            return Ok(0);
        }
        let wanted = length.min(info.size - offset);

        let partial = self
            .require_open()?
            .device
            .capabilities()
            .supports_partial_download;
        let range = if partial {
            ByteRange::Range {
                offset,
                len: wanted,
            }
        } else if offset == 0 && wanted == info.size {
            ByteRange::Full
        } else {
            return Err(ErrorBody::new("unsupported", "device only serves whole files").into());
        };

        let mut download = self.run(block_on(storage.download(ObjectHandle(handle), range)))?;
        let mut delivered = 0u64;
        while let Some(chunk) = block_on(download.next_chunk()) {
            let chunk = self.run(chunk)?;
            sink(&chunk).map_err(Failure::Io)?;
            delivered += chunk.len() as u64;
        }
        if delivered != wanted {
            return Err(ErrorBody::new(
                "short_read",
                format!("device sent {delivered} of {wanted} bytes"),
            )
            .into());
        }
        Ok(delivered)
    }

    /// Uploads `local_path` (exactly `size` bytes) as a new object named
    /// `name` under `parent` (0 = root), streaming `UPLOAD_CHUNK` at a time.
    /// `progress` gets the running byte count after each chunk. On failure the
    /// partial object, if the device kept one, is deleted before replying.
    pub fn upload(
        &mut self,
        storage: u64,
        parent: u64,
        name: &str,
        local_path: &str,
        size: u64,
        mut progress: impl FnMut(u64) -> io::Result<()>,
    ) -> Outcome<Entry> {
        require_valid_name(name)?;
        let mut file = File::open(local_path).map_err(|e| {
            ErrorBody::new("invalid_request", format!("cannot open local file: {e}"))
        })?;
        let actual = file
            .metadata()
            .map_err(|e| ErrorBody::new("io", format!("cannot stat local file: {e}")))?
            .len();
        if actual != size {
            return Err(ErrorBody::new(
                "invalid_request",
                format!("local file has {actual} bytes, request says {size}"),
            )
            .into());
        }

        let storage = self.storage(storage)?;
        let mut upload = match block_on(storage.start_upload(
            parent_handle(parent),
            NewObjectInfo::file(name, size),
            UploadPacing::default(),
        )) {
            Ok(upload) => upload,
            Err(error) => return Err(self.abandon(&storage, error).into()),
        };

        let mut sent = 0u64;
        while sent < size {
            let length = (size - sent).min(UPLOAD_CHUNK);
            let mut chunk = vec![0u8; length as usize];
            if let Err(e) = file.read_exact(&mut chunk) {
                let partial = block_on(upload.cancel());
                delete_quietly(&storage, partial);
                return Err(ErrorBody::new(
                    "io",
                    format!("local file read failed after {sent} bytes: {e}"),
                )
                .into());
            }
            if let Err(error) = block_on(upload.write_chunk(chunk.into())) {
                return Err(self.abandon(&storage, error).into());
            }
            sent += length;
            if let Err(e) = progress(sent) {
                let partial = block_on(upload.cancel());
                delete_quietly(&storage, partial);
                return Err(Failure::Io(e));
            }
        }
        let handle = match block_on(upload.finish()) {
            Ok(handle) => handle,
            Err(error) => return Err(self.abandon(&storage, error).into()),
        };
        let info = self.run(block_on(storage.get_object_info(handle)))?;
        Ok(entry(&info, false))
    }

    pub fn create_folder(&mut self, storage: u64, parent: u64, name: &str) -> Outcome<Entry> {
        require_valid_name(name)?;
        let storage = self.storage(storage)?;
        let handle = self.run(block_on(storage.create_folder(parent_handle(parent), name)))?;
        let info = self.run(block_on(storage.get_object_info(handle)))?;
        Ok(entry(&info, false))
    }

    /// Deletes one object. On Android a folder goes with everything in it;
    /// callers that promise non-recursive removal list it first.
    pub fn delete(&mut self, storage: u64, handle: u64) -> Outcome<()> {
        let storage = self.storage(storage)?;
        self.run(block_on(storage.delete(ObjectHandle(handle))))
    }

    /// Renames in place; the handle stays the same.
    pub fn rename(&mut self, storage: u64, handle: u64, name: &str) -> Outcome<Entry> {
        require_valid_name(name)?;
        let storage = self.storage(storage)?;
        self.run(block_on(storage.rename(ObjectHandle(handle), name)))?;
        let info = self.run(block_on(storage.get_object_info(ObjectHandle(handle))))?;
        Ok(entry(&info, false))
    }

    /// Moves into `parent` (0 = root) on the same storage, keeping the name.
    pub fn move_object(&mut self, storage: u64, handle: u64, parent: u64) -> Outcome<Entry> {
        let storage = self.storage(storage)?;
        self.run(block_on(storage.move_object(
            ObjectHandle(handle),
            ObjectHandle(parent),
            None,
        )))?;
        let info = self.run(block_on(storage.get_object_info(ObjectHandle(handle))))?;
        Ok(entry(&info, false))
    }

    /// Deletes what a failed upload left on the device, then reports the
    /// upload's own error (ending the session if the device is gone).
    fn abandon(&mut self, storage: &Storage, error: UploadError) -> ErrorBody {
        delete_quietly(storage, error.partial);
        match self.end_session_if_dead::<()>(Err(map_error(&error.source))) {
            Err(body) => body,
            Ok(()) => unreachable!("an error stays an error"),
        }
    }

    pub fn close(&mut self) -> Outcome<()> {
        if let Some(open) = self.open.take() {
            block_on(open.device.close()).map_err(|e| map_error(&e))?;
        }
        Ok(())
    }

    fn require_open(&mut self) -> Result<&mut OpenDevice, ErrorBody> {
        self.open
            .as_mut()
            .ok_or_else(|| ErrorBody::new("not_open", "no MTP session is open"))
    }

    fn storage(&mut self, id: u64) -> Outcome<Rc<Storage>> {
        let open = self.require_open()?;
        if let Some(storage) = open.storages.iter().find(|s| s.id() == StorageId(id)) {
            return Ok(Rc::clone(storage));
        }
        let storage = block_on(open.device.storage(StorageId(id))).map_err(|e| map_error(&e));
        let storage = Rc::new(self.end_session_if_dead(storage)?);
        self.require_open()?.storages.push(Rc::clone(&storage));
        Ok(storage)
    }

    fn run<T>(&mut self, result: Result<T, MtpError>) -> Outcome<T> {
        let mapped = result.map_err(|e| map_error(&e));
        self.end_session_if_dead(mapped).map_err(Failure::from)
    }

    /// A disconnected or reset device cannot serve further requests on this
    /// session; drop it so the client must reopen instead of hitting a dead one.
    fn end_session_if_dead<T>(&mut self, result: Result<T, ErrorBody>) -> Result<T, ErrorBody> {
        if let Err(error) = &result
            && matches!(error.code, "disconnected" | "device_reset")
        {
            self.open = None;
        }
        result
    }
}

/// `parent` 0 is the storage root on the wire; mtp-rs spells that `None`.
fn parent_handle(parent: u64) -> Option<ObjectHandle> {
    (parent != ObjectHandle::ROOT.0).then_some(ObjectHandle(parent))
}

fn require_valid_name(name: &str) -> Result<(), ErrorBody> {
    if is_valid_component(name) {
        Ok(())
    } else {
        Err(ErrorBody::new(
            "invalid_request",
            format!("invalid name {name:?}"),
        ))
    }
}

/// Best-effort cleanup of an abandoned upload; the upload's error is what
/// gets reported.
fn delete_quietly(storage: &Storage, partial: Option<ObjectHandle>) {
    if let Some(handle) = partial {
        let _ = block_on(storage.delete(handle));
    }
}

fn entries(objects: Vec<ObjectInfo>) -> Vec<Entry> {
    let flags = duplicate_flags(objects.iter().map(|o| o.filename.as_str()));
    let mut entries: Vec<Entry> = objects
        .iter()
        .zip(flags)
        .map(|(object, duplicate)| entry(object, duplicate))
        .collect();
    entries.sort_by(|a, b| {
        a.name
            .as_bytes()
            .cmp(b.name.as_bytes())
            .then(a.handle.cmp(&b.handle))
    });
    entries
}

fn entry(info: &ObjectInfo, duplicate: bool) -> Entry {
    Entry {
        handle: info.handle.0,
        // Some devices write "all objects" for a root object's parent.
        parent: if info.parent == ObjectHandle::ALL {
            ObjectHandle::ROOT.0
        } else {
            info.parent.0
        },
        name: info.filename.clone(),
        size: info.size,
        folder: info.is_folder(),
        modified: info.modified.as_ref().map(|m| Timestamp {
            wall: format!(
                "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}",
                m.year, m.month, m.day, m.hour, m.minute, m.second
            ),
            offset_minutes: m.offset.map(UtcOffset::minutes),
        }),
        duplicate,
        valid_name: is_valid_component(&info.filename),
    }
}

pub fn map_error(error: &MtpError) -> ErrorBody {
    let code = match error {
        MtpError::NotFound => "not_found",
        MtpError::StaleHandle => "stale_handle",
        MtpError::AccessDenied => "access_denied",
        MtpError::ExclusiveAccess => "exclusive_access",
        MtpError::PermissionDenied => "permission_denied",
        MtpError::Unsupported => "unsupported",
        MtpError::Busy => "busy",
        MtpError::StorageFull => "storage_full",
        MtpError::Cancelled => "cancelled",
        MtpError::Disconnected => "disconnected",
        MtpError::DeviceReset => "device_reset",
        MtpError::Timeout => "timeout",
        MtpError::NoDevice => "no_device",
        MtpError::NameTooLong { .. } => "invalid_name",
        MtpError::AlreadyExists => "exists",
        MtpError::InvalidData { .. } => "protocol",
        MtpError::Io { .. } => "io",
        _ => "device_error",
    };
    let message = if error.is_exclusive_access() {
        "another app holds the phone's MTP connection; quit Android File Transfer, \
         Image Capture, or Photos and try again"
            .to_string()
    } else {
        error.to_string()
    };
    ErrorBody {
        code,
        message,
        retryable: error.is_retryable(),
    }
}

#[cfg(all(test, feature = "virtual-device"))]
mod tests {
    use super::*;
    use mtp_rs::virtual_device::{
        VirtualDeviceConfig, VirtualStorageConfig, register_virtual_device,
        unregister_virtual_device,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};

    static NEXT: AtomicUsize = AtomicUsize::new(0);

    struct Fixture {
        _dir: tempfile::TempDir,
        location: u64,
        serial: String,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            unregister_virtual_device(self.location);
        }
    }

    fn fixture(read_only: bool) -> Fixture {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join("DCIM/Camera")).unwrap();
        std::fs::create_dir_all(dir.path().join("Empty")).unwrap();
        std::fs::write(
            dir.path().join("DCIM/Camera/a.jpg"),
            (0..=255u8).cycle().take(100_000).collect::<Vec<_>>(),
        )
        .unwrap();
        std::fs::write(dir.path().join("note.txt"), b"hello").unwrap();
        let serial = format!(
            "test-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::SeqCst)
        );
        let info = register_virtual_device(&VirtualDeviceConfig {
            serial: serial.clone(),
            storages: vec![VirtualStorageConfig {
                description: "Internal shared storage".into(),
                capacity: 1 << 30,
                backing_dir: dir.path().to_path_buf(),
                read_only,
            }],
            ..Default::default()
        });
        Fixture {
            _dir: dir,
            location: info.location_id,
            serial,
        }
    }

    fn opened(fixture: &Fixture) -> (Session, StorageSummary) {
        let mut session = Session::default();
        let (device, storages) = session
            .open(Some(&fixture.serial))
            .unwrap_or_else(|_| panic!("open"));
        assert_eq!(device.serial.as_deref(), Some(fixture.serial.as_str()));
        assert_eq!(storages.len(), 1);
        (session, storages[0].clone())
    }

    fn code<T>(outcome: Outcome<T>) -> &'static str {
        match outcome {
            Err(Failure::Reply(e)) => e.code,
            Err(Failure::Io(e)) => panic!("io {e}"),
            Ok(_) => panic!("expected an error"),
        }
    }

    fn path(parts: &[&str]) -> Vec<String> {
        parts.iter().map(|p| p.to_string()).collect()
    }

    #[test]
    fn lists_root_and_folders_sorted_by_bytes() {
        let f = fixture(false);
        let (mut s, storage) = opened(&f);
        let root = s.list(storage.id, None).unwrap_or_else(|_| panic!("list"));
        let names: Vec<_> = root.iter().map(|e| (e.name.as_str(), e.folder)).collect();
        assert_eq!(
            names,
            [("DCIM", true), ("Empty", true), ("note.txt", false)]
        );

        let empty = s
            .resolve(storage.id, &path(&["Empty"]))
            .unwrap_or_else(|_| panic!("resolve"));
        assert!(
            s.list(storage.id, Some(empty.handle))
                .unwrap_or_else(|_| panic!("list"))
                .is_empty()
        );
    }

    #[test]
    fn reads_exact_ranges_and_clamps_at_eof() {
        let f = fixture(false);
        let (mut s, storage) = opened(&f);
        let photo = s
            .resolve(storage.id, &path(&["DCIM", "Camera", "a.jpg"]))
            .unwrap_or_else(|_| panic!("resolve"));
        assert_eq!(photo.size, 100_000);

        let mut bytes = Vec::new();
        let n = s
            .read(storage.id, photo.handle, 99_990, 64, |c| {
                bytes.extend_from_slice(c);
                Ok(())
            })
            .unwrap_or_else(|_| panic!("read"));
        assert_eq!(n, 10);
        let expected: Vec<u8> = (0..=255u8).cycle().skip(99_990).take(10).collect();
        assert_eq!(bytes, expected);

        let n = s
            .read(storage.id, photo.handle, 100_000, 64, |_| {
                panic!("no data past EOF")
            })
            .unwrap_or_else(|_| panic!("read"));
        assert_eq!(n, 0);
    }

    #[test]
    fn path_and_type_errors_are_typed() {
        let f = fixture(false);
        let (mut s, storage) = opened(&f);
        assert_eq!(
            code(s.resolve(storage.id, &path(&["missing.txt"]))),
            "not_found"
        );
        assert_eq!(
            code(s.resolve(storage.id, &path(&["note.txt", "x"]))),
            "not_a_directory"
        );
        assert_eq!(
            code(s.resolve(storage.id, &path(&[".."]))),
            "invalid_request"
        );

        let note = s
            .resolve(storage.id, &path(&["note.txt"]))
            .unwrap_or_else(|_| panic!("resolve"));
        assert_eq!(
            code(s.list(storage.id, Some(note.handle))),
            "not_a_directory"
        );
        let dcim = s
            .resolve(storage.id, &path(&["DCIM"]))
            .unwrap_or_else(|_| panic!("resolve"));
        assert_eq!(
            code(s.read(storage.id, dcim.handle, 0, 10, |_| Ok(()))),
            "is_a_directory"
        );
        assert_eq!(
            code(s.read(storage.id, note.handle, 0, MAX_READ_LENGTH + 1, |_| Ok(()))),
            "invalid_request"
        );
    }

    #[test]
    fn one_session_and_read_only_storage_reported() {
        let f = fixture(true);
        let (mut s, storage) = opened(&f);
        assert!(!storage.writable);
        assert_eq!(code(s.open(Some(&f.serial))), "already_open");
        s.close().unwrap_or_else(|_| panic!("close"));
        assert_eq!(code(s.storages()), "not_open");
    }

    #[test]
    fn unknown_serial_is_no_device() {
        let mut s = Session::default();
        assert_eq!(code(s.open(Some("no-such-serial"))), "no_device");
    }

    fn ok<T>(outcome: Outcome<T>) -> T {
        match outcome {
            Ok(value) => value,
            Err(Failure::Reply(e)) => panic!("{e:?}"),
            Err(Failure::Io(e)) => panic!("io {e}"),
        }
    }

    fn names(s: &mut Session, storage: u64, parent: Option<u64>) -> Vec<String> {
        ok(s.list(storage, parent))
            .into_iter()
            .map(|e| e.name)
            .collect()
    }

    fn read_all(s: &mut Session, storage: u64, handle: u64) -> Vec<u8> {
        let mut bytes = Vec::new();
        ok(s.read(storage, handle, 0, MAX_READ_LENGTH, |c| {
            bytes.extend_from_slice(c);
            Ok(())
        }));
        bytes
    }

    #[test]
    fn uploads_large_file_in_chunks_and_reads_it_back() {
        let f = fixture(false);
        let (mut s, storage) = opened(&f);
        let content: Vec<u8> = (0..3 * 1024 * 1024 + 123u32)
            .map(|i| (i % 251) as u8)
            .collect();
        let local = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(local.path(), &content).unwrap();
        let dcim = ok(s.resolve(storage.id, &path(&["DCIM"])));

        let mut reports = Vec::new();
        let uploaded = ok(s.upload(
            storage.id,
            dcim.handle,
            "big.bin",
            local.path().to_str().unwrap(),
            content.len() as u64,
            |sent| {
                reports.push(sent);
                Ok(())
            },
        ));
        assert_eq!(uploaded.name, "big.bin");
        assert_eq!(uploaded.size, content.len() as u64);
        assert!(!uploaded.folder);
        assert_eq!(reports, [1 << 20, 2 << 20, 3 << 20, content.len() as u64]);
        assert_eq!(read_all(&mut s, storage.id, uploaded.handle), content);
        assert_eq!(
            names(&mut s, storage.id, Some(dcim.handle)),
            ["Camera", "big.bin"]
        );
        assert_eq!(
            std::fs::read(f._dir.path().join("DCIM/big.bin")).unwrap(),
            content
        );

        // Root upload, parent 0.
        std::fs::write(local.path(), b"root").unwrap();
        let root_file = ok(s.upload(
            storage.id,
            0,
            "r.txt",
            local.path().to_str().unwrap(),
            4,
            |_| Ok(()),
        ));
        assert_eq!(read_all(&mut s, storage.id, root_file.handle), b"root");
        assert!(names(&mut s, storage.id, None).contains(&"r.txt".to_string()));
    }

    #[test]
    fn upload_rejects_size_mismatch_and_bad_names_without_creating_anything() {
        let f = fixture(false);
        let (mut s, storage) = opened(&f);
        let local = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(local.path(), b"12345").unwrap();
        let local_path = local.path().to_str().unwrap();
        let before = names(&mut s, storage.id, None);

        assert_eq!(
            code(s.upload(storage.id, 0, "x.txt", local_path, 4, |_| Ok(()))),
            "invalid_request"
        );
        for bad in ["", ".", "..", "a/b"] {
            assert_eq!(
                code(s.upload(storage.id, 0, bad, local_path, 5, |_| Ok(()))),
                "invalid_request"
            );
        }
        assert_eq!(
            code(s.upload(storage.id, 0, "x.txt", "/nonexistent/file", 5, |_| Ok(()))),
            "invalid_request"
        );
        assert_eq!(names(&mut s, storage.id, None), before);
    }

    #[test]
    fn creates_folders_and_rejects_bad_names() {
        let f = fixture(false);
        let (mut s, storage) = opened(&f);
        let made = ok(s.create_folder(storage.id, 0, "New"));
        assert!(made.folder);
        assert_eq!(made.name, "New");
        let inner = ok(s.create_folder(storage.id, made.handle, "Inner"));
        assert_eq!(names(&mut s, storage.id, Some(made.handle)), ["Inner"]);
        assert!(f._dir.path().join("New/Inner").is_dir());
        assert_eq!(ok(s.stat(storage.id, inner.handle)).name, "Inner");
        assert_eq!(
            code(s.create_folder(storage.id, 0, "..")),
            "invalid_request"
        );
    }

    #[test]
    fn delete_rename_and_move_show_in_listings() {
        let f = fixture(false);
        let (mut s, storage) = opened(&f);
        let note = ok(s.resolve(storage.id, &path(&["note.txt"])));
        let empty = ok(s.resolve(storage.id, &path(&["Empty"])));

        let renamed = ok(s.rename(storage.id, note.handle, "Cafe\u{301}.txt"));
        assert_eq!(renamed.handle, note.handle);
        assert_eq!(renamed.name.as_bytes(), "Cafe\u{301}.txt".as_bytes());
        assert_eq!(
            names(&mut s, storage.id, None),
            ["Cafe\u{301}.txt", "DCIM", "Empty"]
        );
        assert_eq!(
            code(s.rename(storage.id, note.handle, "a/b")),
            "invalid_request"
        );

        let moved = ok(s.move_object(storage.id, note.handle, empty.handle));
        assert_eq!(moved.handle, note.handle);
        assert_eq!(moved.parent, empty.handle);
        assert_eq!(renamed.parent, 0);
        assert_eq!(names(&mut s, storage.id, None), ["DCIM", "Empty"]);
        assert_eq!(
            names(&mut s, storage.id, Some(empty.handle)),
            ["Cafe\u{301}.txt"]
        );
        assert_eq!(read_all(&mut s, storage.id, note.handle), b"hello");

        ok(s.move_object(storage.id, note.handle, 0));
        assert!(names(&mut s, storage.id, Some(empty.handle)).is_empty());

        ok(s.delete(storage.id, note.handle));
        assert_eq!(names(&mut s, storage.id, None), ["DCIM", "Empty"]);
        assert!(!f._dir.path().join("Cafe\u{301}.txt").exists());
        assert_eq!(code(s.stat(storage.id, note.handle)), "stale_handle");
    }

    #[test]
    fn read_only_storage_refuses_mutations() {
        let f = fixture(true);
        let (mut s, storage) = opened(&f);
        let note = ok(s.resolve(storage.id, &path(&["note.txt"])));
        assert_eq!(code(s.create_folder(storage.id, 0, "New")), "access_denied");
        assert_eq!(
            code(s.rename(storage.id, note.handle, "n.txt")),
            "access_denied"
        );
        assert_eq!(code(s.delete(storage.id, note.handle)), "access_denied");
        assert_eq!(
            names(&mut s, storage.id, None),
            ["DCIM", "Empty", "note.txt"]
        );
    }
}
