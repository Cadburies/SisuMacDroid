//! Wire protocol. Requests are one JSON object per line on stdin. Responses
//! are frames on stdout: `u32` little-endian payload length, one kind byte,
//! payload. Kind 0 is a JSON message; kind 1 is raw file bytes belonging to the
//! request in flight; kind 2 is upload progress (`u64` little-endian bytes sent
//! so far), sent after every chunk so a live upload never looks silent.
//! Requests are handled one at a time, so frames never interleave across
//! requests, and every request ends with exactly one JSON frame carrying its `id`.
//!
//! Mutations: `upload` streams a local file (`local_path`, exactly `size`
//! bytes) as a new object; `create_folder`, `delete`, `rename` (same folder),
//! and `move` (same storage, keeps the name and handle). A `parent` of 0 is the
//! storage root. None of them checks for an existing object of the same name;
//! the caller does.

use serde::{Deserialize, Serialize};
use std::io::{self, Write};

pub const PROTOCOL_VERSION: u32 = 2;
pub const FRAME_JSON: u8 = 0;
pub const FRAME_DATA: u8 = 1;
pub const FRAME_PROGRESS: u8 = 2;
/// Upper bound for one `read` request; callers page larger reads.
pub const MAX_READ_LENGTH: u64 = 16 * 1024 * 1024;

#[derive(Debug, Deserialize)]
pub struct Request {
    pub id: u64,
    #[serde(flatten)]
    pub op: Op,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Op {
    Hello,
    Devices,
    Open {
        serial: Option<String>,
    },
    Storages,
    List {
        storage: u64,
        parent: Option<u64>,
    },
    Stat {
        storage: u64,
        handle: u64,
    },
    Resolve {
        storage: u64,
        path: Vec<String>,
    },
    Read {
        storage: u64,
        handle: u64,
        offset: u64,
        length: u64,
    },
    Upload {
        storage: u64,
        parent: u64,
        name: String,
        local_path: String,
        size: u64,
    },
    CreateFolder {
        storage: u64,
        parent: u64,
        name: String,
    },
    Delete {
        storage: u64,
        handle: u64,
    },
    Rename {
        storage: u64,
        handle: u64,
        name: String,
    },
    Move {
        storage: u64,
        handle: u64,
        parent: u64,
    },
    Close,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ErrorBody {
    pub code: &'static str,
    pub message: String,
    pub retryable: bool,
}

impl ErrorBody {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            retryable: false,
        }
    }
}

#[derive(Debug, Serialize, Clone, PartialEq, Eq)]
pub struct DeviceSummary {
    pub serial: Option<String>,
    pub vendor_id: u16,
    pub product_id: u16,
    pub manufacturer: Option<String>,
    pub product: Option<String>,
    pub location_id: u64,
    /// The MTP DeviceInfo model (e.g. `SM-S928U1`); only known once opened.
    pub model: Option<String>,
}

#[derive(Debug, Serialize, Clone, PartialEq, Eq)]
pub struct StorageSummary {
    pub id: u64,
    pub description: String,
    pub total_bytes: u64,
    pub free_bytes: u64,
    /// False when the storage or the device refuses writes; the volume must
    /// then mount read-only.
    pub writable: bool,
}

#[derive(Debug, Serialize, Clone, PartialEq, Eq)]
pub struct Entry {
    pub handle: u64,
    /// The containing folder's handle; 0 is the storage root.
    pub parent: u64,
    pub name: String,
    pub size: u64,
    pub folder: bool,
    pub modified: Option<Timestamp>,
    /// Another entry in the same folder has the same UTF-8 bytes.
    pub duplicate: bool,
    /// The name cannot be a Finder path component (`/`, NUL, `.`, `..`, empty).
    pub valid_name: bool,
}

/// A device date as written. Android writes wall-clock time in the phone's
/// zone with no offset; the consumer converts it with the local time zone for
/// that date (DST-correct). `offset_minutes` is set only when the device wrote one.
#[derive(Debug, Serialize, Clone, PartialEq, Eq)]
pub struct Timestamp {
    pub wall: String,
    pub offset_minutes: Option<i16>,
}

pub struct FrameWriter<W: Write> {
    out: W,
}

impl<W: Write> FrameWriter<W> {
    pub fn new(out: W) -> Self {
        Self { out }
    }

    pub fn data(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.frame(FRAME_DATA, bytes)
    }

    pub fn progress(&mut self, sent: u64) -> io::Result<()> {
        self.frame(FRAME_PROGRESS, &sent.to_le_bytes())?;
        self.out.flush()
    }

    pub fn ok(&mut self, id: u64, body: serde_json::Value) -> io::Result<()> {
        let mut message = serde_json::json!({ "id": id, "ok": true });
        if let (Some(target), serde_json::Value::Object(fields)) = (message.as_object_mut(), body) {
            target.extend(fields);
        }
        self.json(&message)
    }

    pub fn error(&mut self, id: Option<u64>, error: &ErrorBody) -> io::Result<()> {
        self.json(&serde_json::json!({ "id": id, "ok": false, "error": error }))
    }

    fn json(&mut self, value: &serde_json::Value) -> io::Result<()> {
        let bytes = serde_json::to_vec(value).map_err(io::Error::other)?;
        self.frame(FRAME_JSON, &bytes)?;
        self.out.flush()
    }

    fn frame(&mut self, kind: u8, payload: &[u8]) -> io::Result<()> {
        let length = u32::try_from(payload.len())
            .map_err(|_| io::Error::other("frame payload exceeds u32"))?;
        self.out.write_all(&length.to_le_bytes())?;
        self.out.write_all(&[kind])?;
        self.out.write_all(payload)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_read_request() {
        let request: Request = serde_json::from_str(
            r#"{"id":7,"op":"read","storage":1,"handle":42,"offset":0,"length":10}"#,
        )
        .unwrap();
        assert_eq!(request.id, 7);
        assert!(matches!(
            request.op,
            Op::Read {
                storage: 1,
                handle: 42,
                offset: 0,
                length: 10
            }
        ));
    }

    #[test]
    fn parses_upload_request() {
        let request: Request = serde_json::from_str(
            r#"{"id":2,"op":"upload","storage":1,"parent":0,"name":"a.txt","local_path":"/tmp/a","size":3}"#,
        )
        .unwrap();
        match request.op {
            Op::Upload {
                storage: 1,
                parent: 0,
                name,
                local_path,
                size: 3,
            } => {
                assert_eq!(name, "a.txt");
                assert_eq!(local_path, "/tmp/a");
            }
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn rejects_unknown_ops_and_missing_fields() {
        assert!(serde_json::from_str::<Request>(r#"{"id":1,"op":"format","storage":1}"#).is_err());
        assert!(serde_json::from_str::<Request>(r#"{"id":1,"op":"delete","handle":1}"#).is_err());
        assert!(
            serde_json::from_str::<Request>(r#"{"id":1,"op":"read","storage":1,"handle":2}"#)
                .is_err()
        );
    }

    #[test]
    fn frames_are_length_prefixed_with_kind() {
        let mut buffer = Vec::new();
        let mut writer = FrameWriter::new(&mut buffer);
        writer.data(b"abc").unwrap();
        writer.ok(3, serde_json::json!({ "bytes": 3 })).unwrap();

        assert_eq!(&buffer[..4], &3u32.to_le_bytes());
        assert_eq!(buffer[4], FRAME_DATA);
        assert_eq!(&buffer[5..8], b"abc");
        let length = u32::from_le_bytes(buffer[8..12].try_into().unwrap()) as usize;
        assert_eq!(buffer[12], FRAME_JSON);
        let json: serde_json::Value = serde_json::from_slice(&buffer[13..13 + length]).unwrap();
        assert_eq!(json, serde_json::json!({ "id": 3, "ok": true, "bytes": 3 }));
    }
}
