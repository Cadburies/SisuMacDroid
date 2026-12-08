//! `sisumacdroid-mtp`: MTP sidecar.
//!
//!   sisumacdroid-mtp [--virtual DIR [--virtual-read-only]] serve
//!   sisumacdroid-mtp devices
//!   sisumacdroid-mtp list [--serial S] [--storage N] /path/in/storage
//!   sisumacdroid-mtp read [--serial S] [--storage N] /path/in/storage > file
//!
//! `serve` is the daemon protocol (see `protocol.rs`), including uploads and
//! other mutations. The other commands are read-only diagnostics built on the
//! same session.

mod names;
mod protocol;
mod session;

use protocol::{ErrorBody, FrameWriter, MAX_READ_LENGTH, Op, PROTOCOL_VERSION, Request};
use session::{Failure, Session};
use std::io::{self, BufRead, BufWriter, Write};
use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let virtual_device = match take_virtual(&mut args) {
        Ok(v) => v,
        Err(message) => return usage(&message),
    };

    let result = match args.first().map(String::as_str) {
        Some("serve") if args.len() == 1 => serve(virtual_device),
        Some("devices") if args.len() == 1 => devices(),
        Some(command @ ("list" | "read")) => one_shot(command, &args[1..]),
        _ => return usage("missing or unknown command"),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("sisumacdroid-mtp: {message}");
            ExitCode::from(1)
        }
    }
}

fn usage(message: &str) -> ExitCode {
    eprintln!(
        "sisumacdroid-mtp: {message}\n\
         usage: sisumacdroid-mtp serve | devices | list|read [--serial S] [--storage N] /path"
    );
    ExitCode::from(2)
}

#[cfg(feature = "virtual-device")]
fn take_virtual(args: &mut Vec<String>) -> Result<bool, String> {
    use mtp_rs::virtual_device::{
        VirtualDeviceConfig, VirtualStorageConfig, register_virtual_device,
    };

    let Some(index) = args.iter().position(|a| a == "--virtual") else {
        return Ok(false);
    };
    let dir = args
        .get(index + 1)
        .cloned()
        .ok_or("--virtual needs a directory")?;
    args.drain(index..=index + 1);
    let read_only = match args.iter().position(|a| a == "--virtual-read-only") {
        Some(i) => {
            args.remove(i);
            true
        }
        None => false,
    };
    let _registered = register_virtual_device(&VirtualDeviceConfig {
        manufacturer: "SisuMacDroid".into(),
        model: "Virtual Phone".into(),
        serial: "sisumacdroid-virtual".into(),
        storages: vec![VirtualStorageConfig {
            description: "Internal shared storage".into(),
            capacity: 1024 * 1024 * 1024,
            backing_dir: dir.into(),
            read_only,
        }],
        // Off: mtp-rs 0.41's watcher files an out-of-band create under the
        // storage root when its folder has not been listed yet, so the object
        // vanishes from its real folder and shows up at the root. FSEvents
        // also replays the writes a test makes just before launch. Listings
        // read the backing dir anyway, so external creates still appear.
        watch_backing_dirs: false,
        ..Default::default()
    });
    Ok(true)
}

#[cfg(not(feature = "virtual-device"))]
fn take_virtual(args: &mut [String]) -> Result<bool, String> {
    if args.iter().any(|a| a.starts_with("--virtual")) {
        return Err("--virtual needs a build with the virtual-device feature".into());
    }
    Ok(false)
}

fn serve(virtual_device: bool) -> Result<(), String> {
    let stdin = io::stdin().lock();
    let mut out = FrameWriter::new(BufWriter::new(io::stdout().lock()));
    let mut session = Session::default();

    for line in stdin.lines() {
        let line = line.map_err(|e| format!("stdin: {e}"))?;
        if line.trim().is_empty() {
            continue;
        }
        let request: Request = match serde_json::from_str(&line) {
            Ok(request) => request,
            Err(e) => {
                let id = serde_json::from_str::<serde_json::Value>(&line)
                    .ok()
                    .and_then(|v| v.get("id").and_then(serde_json::Value::as_u64));
                out.error(id, &ErrorBody::new("invalid_request", e.to_string()))
                    .map_err(|e| format!("stdout: {e}"))?;
                continue;
            }
        };
        let closing = matches!(request.op, Op::Close);
        handle(&mut session, &mut out, request, virtual_device)
            .map_err(|e| format!("stdout: {e}"))?;
        if closing {
            break;
        }
    }
    // stdin closed or close requested: release the USB session either way.
    let _ = session.close();
    Ok(())
}

fn handle<W: Write>(
    session: &mut Session,
    out: &mut FrameWriter<W>,
    request: Request,
    virtual_device: bool,
) -> io::Result<()> {
    use serde_json::json;
    let id = request.id;
    let result: Result<serde_json::Value, Failure> = match request.op {
        Op::Hello => Ok(json!({
            "protocol": PROTOCOL_VERSION,
            "max_read": MAX_READ_LENGTH,
            "virtual": virtual_device,
        })),
        Op::Devices => session.devices().map(|d| json!({ "devices": d })),
        Op::Open { serial } => session
            .open(serial.as_deref())
            .map(|(device, storages)| json!({ "device": device, "storages": storages })),
        Op::Storages => session.storages().map(|s| json!({ "storages": s })),
        Op::List { storage, parent } => session
            .list(storage, parent)
            .map(|e| json!({ "entries": e })),
        Op::Stat { storage, handle } => {
            session.stat(storage, handle).map(|e| json!({ "entry": e }))
        }
        Op::Resolve { storage, path } => session
            .resolve(storage, &path)
            .map(|e| json!({ "entry": e })),
        Op::Read {
            storage,
            handle,
            offset,
            length,
        } => session
            .read(storage, handle, offset, length, |chunk| out.data(chunk))
            .map(|bytes| json!({ "bytes": bytes })),
        Op::Upload {
            storage,
            parent,
            name,
            local_path,
            size,
        } => session
            .upload(storage, parent, &name, &local_path, size, |sent| {
                out.progress(sent)
            })
            .map(|e| json!({ "entry": e })),
        Op::CreateFolder {
            storage,
            parent,
            name,
        } => session
            .create_folder(storage, parent, &name)
            .map(|e| json!({ "entry": e })),
        Op::Delete { storage, handle } => session.delete(storage, handle).map(|()| json!({})),
        Op::Rename {
            storage,
            handle,
            name,
        } => session
            .rename(storage, handle, &name)
            .map(|e| json!({ "entry": e })),
        Op::Move {
            storage,
            handle,
            parent,
        } => session
            .move_object(storage, handle, parent)
            .map(|e| json!({ "entry": e })),
        Op::Close => session.close().map(|()| json!({})),
    };
    match result {
        Ok(body) => out.ok(id, body),
        Err(Failure::Reply(error)) => out.error(Some(id), &error),
        Err(Failure::Io(error)) => Err(error),
    }
}

fn devices() -> Result<(), String> {
    let session = Session::default();
    for d in session.devices().map_err(describe)? {
        println!(
            "{}\t{:04x}:{:04x}\t{}\t{}",
            d.serial.as_deref().unwrap_or("-"),
            d.vendor_id,
            d.product_id,
            d.manufacturer.as_deref().unwrap_or("-"),
            d.product.as_deref().unwrap_or("-"),
        );
    }
    Ok(())
}

fn one_shot(command: &str, args: &[String]) -> Result<(), String> {
    let mut serial = None;
    let mut storage_index = 0usize;
    let mut path = None;
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--serial" => serial = Some(iter.next().ok_or("--serial needs a value")?.clone()),
            "--storage" => {
                storage_index = iter
                    .next()
                    .and_then(|v| v.parse().ok())
                    .ok_or("--storage needs an index")?;
            }
            other if path.is_none() && other.starts_with('/') => path = Some(other.to_string()),
            other => return Err(format!("unexpected argument {other:?}")),
        }
    }
    let path = path.ok_or("missing /path")?;
    let components: Vec<String> = path
        .split('/')
        .filter(|c| !c.is_empty())
        .map(String::from)
        .collect();

    let mut session = Session::default();
    let (_, storages) = session.open(serial.as_deref()).map_err(describe)?;
    let storage = storages.get(storage_index).ok_or_else(|| {
        if storages.is_empty() {
            "the phone exposes no storage; unlock it and choose File transfer".to_string()
        } else {
            format!(
                "storage index {storage_index} out of range ({} storages)",
                storages.len()
            )
        }
    })?;

    let target = session.resolve(storage.id, &components).map_err(describe)?;
    let result = if command == "list" {
        let parent = (!components.is_empty()).then_some(target.handle);
        session
            .list(storage.id, parent)
            .map_err(describe)
            .map(|entries| {
                for e in entries {
                    let flags = match (e.duplicate, e.valid_name) {
                        (true, _) => "\tDUPLICATE",
                        (false, false) => "\tINVALID_NAME",
                        _ => "",
                    };
                    println!(
                        "{}\t{}\t{}\t{}{flags}",
                        if e.folder { "d" } else { "-" },
                        e.size,
                        e.modified.as_ref().map_or("-", |m| m.wall.as_str()),
                        e.name
                    );
                }
            })
    } else {
        let mut stdout = io::stdout().lock();
        let mut offset = 0u64;
        loop {
            let delivered = session
                .read(
                    storage.id,
                    target.handle,
                    offset,
                    MAX_READ_LENGTH,
                    |chunk| stdout.write_all(chunk),
                )
                .map_err(describe)?;
            if delivered == 0 {
                break;
            }
            offset += delivered;
        }
        stdout.flush().map_err(|e| e.to_string())
    };
    let _ = session.close();
    result
}

fn describe(failure: Failure) -> String {
    match failure {
        Failure::Reply(error) => format!("{}: {}", error.code, error.message),
        Failure::Io(error) => format!("output: {error}"),
    }
}
