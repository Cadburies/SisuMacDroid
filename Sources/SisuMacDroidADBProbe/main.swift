import Darwin
import Foundation
import SisuMacDroidCore
import SisuMacDroidDaemon

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: sisumacdroid-adbprobe [--host H] [--port P] <command>
      version
      devices
      shell <serial> <command...>
      stream <serial> <seconds> <command...>
      list <serial|-> <device-path>
      read <serial|-> <device-path>
      mtp-list <sidecar> <serial|-> </path/in/storage> [--skip-adb-guard]
      mtp-read <sidecar> <serial|-> </path/in/storage> [--skip-adb-guard]
      mtp-smoke <sidecar> <serial|-> <existing-folder-at-root> [--skip-adb-guard]
      watch <seconds> <interval>
      clip-install <serial|-> <apk>
      clip-send <serial|-> <text>
      clip-stop <serial|->
      pair-find
      pause
    """.utf8))
    exit(2)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

var arguments = Array(CommandLine.arguments.dropFirst())
var host = "127.0.0.1"
var port: UInt16 = 5037

while let option = arguments.first, option.hasPrefix("--") {
    switch option {
    case "--host":
        arguments.removeFirst()
        guard let value = arguments.first else { usage() }
        host = value
        arguments.removeFirst()
    case "--port":
        arguments.removeFirst()
        guard let value = arguments.first, let parsed = UInt16(value) else { usage() }
        port = parsed
        arguments.removeFirst()
    default:
        usage()
    }
}

guard let command = arguments.first else { usage() }
let client = ADBHostClient(
    endpoint: ADBServerEndpoint(host: host, port: port)
)

do {
    switch command {
    case "version":
        print(try client.serverVersion())

    case "devices":
        for device in try client.devices() {
            print("\(device.serial)\t\(device.state)\t\(device.model ?? "-")")
        }

    case "shell":
        guard arguments.count >= 3 else { usage() }
        let serial = arguments[1]
        let command = arguments.dropFirst(2).joined(separator: " ")
        let result = try client.shell(serial: serial, command: command, timeout: 20)
        FileHandle.standardOutput.write(Data(result.output.utf8))
        if result.timedOut {
            FileHandle.standardError.write(Data("TIMEOUT\n".utf8))
            exit(3)
        }

    case "stream":
        guard arguments.count >= 4,
              let timeout = Double(arguments[2]) else { usage() }
        let serial = arguments[1]
        let command = arguments.dropFirst(3).joined(separator: " ")
        let result = try client.streamShell(
            serial: serial,
            command: command,
            timeout: timeout
        ) { chunk in
            FileHandle.standardOutput.write(chunk)
            return true
        }
        if result.timedOut {
            FileHandle.standardError.write(Data("\nSTREAM_TIMEOUT\n".utf8))
        }

    case "pair-find":
        for service in PairingDiscovery.find() {
            print("\(service.name)\t\(service.address)")
        }

    case "clip-install", "clip-send", "clip-stop":
        guard arguments.count >= (command == "clip-stop" ? 2 : 3) else { usage() }
        let transport = try ADBFileTransport.connect(
            server: ADBServerConnector(endpoint: ADBServerEndpoint(host: host, port: port)),
            serial: arguments[1] == "-" ? nil : arguments[1]
        )
        let bridge = ClipboardBridge(client: transport.client, serial: transport.device.serial)
        switch command {
        case "clip-install":
            try bridge.install(apk: URL(fileURLWithPath: arguments[2]))
            print("installed: \(try bridge.isInstalled())")
        case "clip-send":
            print(try bridge.send(arguments[2]) ? "sent (truncated)" : "sent")
        default:
            try bridge.start()
            bridge.stop()
            print("stopped")
        }

    case "list", "read":
        guard arguments.count >= 3 else { usage() }
        let serial = arguments[1] == "-" ? nil : arguments[1]
        let path = try DevicePath(root: arguments[2])
        let transport = try ADBFileTransport.connect(
            server: ADBServerConnector(
                endpoint: ADBServerEndpoint(host: host, port: port)
            ),
            serial: serial
        )

        if command == "list" {
            for entry in try transport.list(path) {
                let type = entry.isDirectory ? "d" : (entry.isSymlink ? "l" : "-")
                let seconds = Int(entry.modified.timeIntervalSince1970)
                print("\(type)\t\(entry.mode & 0o777)\t\(entry.size)\t\(seconds)\t\(entry.name)")
            }
        } else {
            _ = try transport.read(path) { chunk in
                FileHandle.standardOutput.write(chunk)
                return true
            }
        }

    case "mtp-list", "mtp-read":
        guard arguments.count == 4 || (arguments.count == 5 && arguments[4] == "--skip-adb-guard") else {
            usage()
        }
        let transport = try MTPFileTransport.open(
            sidecar: URL(fileURLWithPath: arguments[1]),
            serial: arguments[2] == "-" ? nil : arguments[2],
            // Skipping the guard is a diagnostic for proving MTP reads while ADB is attached.
            adb: arguments.count == 5 ? nil : client
        )
        defer { transport.close() }
        let storage = try transport.primaryStorage().id
        let components = arguments[3].split(separator: "/").map(String.init)
        let target = try transport.resolve(storage: storage, components: components)

        if command == "mtp-list" {
            let parent = components.isEmpty ? nil : target.handle
            for entry in try transport.list(storage: storage, parent: parent) {
                let seconds = entry.modified.map { Int($0.timeIntervalSince1970) } ?? 0
                let flag = entry.isDuplicateName ? "\tDUPLICATE" : (entry.isValidName ? "" : "\tINVALID_NAME")
                print("\(entry.isDirectory ? "d" : "-")\t\(entry.size)\t\(seconds)\t\(entry.name)\(flag)")
            }
        } else {
            var offset: UInt64 = 0
            while true {
                let delivered = try transport.read(
                    storage: storage,
                    handle: target.handle,
                    offset: offset,
                    length: MTPFileTransport.maxReadLength
                ) { FileHandle.standardOutput.write($0) }
                if delivered == 0 { break }
                offset += delivered
            }
        }

    case "mtp-smoke":
        guard arguments.count == 4 || (arguments.count == 5 && arguments[4] == "--skip-adb-guard") else {
            usage()
        }
        let transport = try MTPFileTransport.open(
            sidecar: URL(fileURLWithPath: arguments[1]),
            serial: arguments[2] == "-" ? nil : arguments[2],
            adb: arguments.count == 5 ? nil : client
        )
        defer { transport.close() }
        let storage = try transport.primaryStorage()
        let base = try transport.resolve(storage: storage.id, components: [arguments[3]])
        let store = MTPRemoteStore(transport: transport, storage: storage)
        let failures = try mtpSmoke(store, in: .object(storage: storage.id, handle: base.handle))
        print(failures == 0 ? "MTP SMOKE PASSED" : "MTP SMOKE FAILED: \(failures)")
        if failures > 0 { exit(1) }

    case "watch":
        guard arguments.count >= 3,
              let seconds = Double(arguments[1]),
              let interval = Double(arguments[2]) else { usage() }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            do {
                let devices = try client.devices()
                print("OK \(devices.count)")
            } catch {
                print("ERR \(error)")
            }
            fflush(stdout)
            Thread.sleep(forTimeInterval: interval)
        }

    case "pause":
        client.release()
        print("RELEASED")

    default:
        usage()
    }
} catch {
    fail("ERROR \(error)")
}

/// Drives every write the volume uses through `MTPRemoteStore` on a real
/// phone, inside `base/mtp-smoke`, and removes everything it made.
func mtpSmoke(_ store: MTPRemoteStore, in base: RemoteRef) throws -> Int {
    var failures = 0
    func check(_ name: String, _ ok: Bool) {
        print("\(ok ? "ok  " : "FAIL") \(name)")
        if !ok { failures += 1 }
    }
    func expect(_ name: String, _ wanted: (RemoteStoreError) -> Bool, _ body: () throws -> Void) {
        do {
            try body()
            check("\(name) (no error)", false)
        } catch let error as RemoteStoreError {
            check("\(name) -> \(error)", wanted(error))
        } catch {
            check("\(name) -> \(error)", false)
        }
    }
    func local(_ bytes: Int) throws -> (URL, Data) {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return (url, data)
    }
    func content(_ ref: RemoteRef) throws -> Data {
        let reader = try store.openReader(ref)
        defer { reader.close() }
        var data = Data()
        while true {
            let count = try reader.read(at: UInt64(data.count), length: 1 << 20) { data.append($0) }
            if count == 0 { return data }
        }
    }
    func names(_ ref: RemoteRef) throws -> [String] { try store.list(ref).map(\.name).sorted() }

    let space = try store.capabilities()
    check("space reported (\(space.freeBytes ?? 0) of \(space.totalBytes ?? 0))", (space.totalBytes ?? 0) > 0 && space.freeBytes != nil)

    let dir = try store.makeDirectory(named: "mtp-smoke", in: base)
    let (first, firstData) = try local(3_000_000)
    let (second, secondData) = try local(1_000_000)
    defer {
        try? FileManager.default.removeItem(at: first)
        try? FileManager.default.removeItem(at: second)
    }

    let a = try store.upload(from: first, size: UInt64(firstData.count), modified: nil, named: "a.bin", in: dir.ref, replacing: nil)
    check("upload new 3 MB reads back identical", try content(a.ref) == firstData)
    let replaced = try store.upload(from: second, size: UInt64(secondData.count), modified: nil, named: "a.bin", in: dir.ref, replacing: a.ref)
    check("replace reads back the new content", try content(replaced.ref) == secondData)
    check("no temp or recovery names left", try names(dir.ref) == ["a.bin"])
    expect("upload over existing without replacing", { if case .exists = $0 { return true }; return false }) {
        _ = try store.upload(from: first, size: UInt64(firstData.count), modified: nil, named: "a.bin", in: dir.ref, replacing: nil)
    }

    let b = try store.rename(replaced.ref, isDirectory: false, to: "b.bin", in: dir.ref, replacing: nil)
    check("rename in folder", try names(dir.ref) == ["b.bin"])
    let sub = try store.makeDirectory(named: "sub", in: dir.ref)
    let moved = try store.rename(b, isDirectory: false, to: "b.bin", in: sub.ref, replacing: nil)
    check("move into subfolder", try names(sub.ref) == ["b.bin"] && names(dir.ref) == ["sub"])
    check("moved content intact", try content(moved) == secondData)
    expect("set modified date", { if case .unsupported = $0 { return true }; return false }) {
        try store.setModified(moved, to: Date(timeIntervalSince1970: 1_600_000_000))
    }
    expect("remove non-empty folder", { if case .notEmpty = $0 { return true }; return false }) {
        try store.remove(dir.ref, isDirectory: true)
    }

    try store.remove(moved, isDirectory: false)
    try store.remove(sub.ref, isDirectory: true)
    try store.remove(dir.ref, isDirectory: true)
    check("cleanup leaves nothing", try !names(base).contains("mtp-smoke"))
    return failures
}
