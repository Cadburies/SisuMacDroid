import Darwin
import Foundation

/// New or changed file content staged on the Mac's disk until it is uploaded.
/// Phones cannot take random-offset writes (ADB sync streams whole files, MTP
/// needs the size up front), so writes land here and are committed as one
/// upload. Content never lives in RAM beyond one request's payload.
final class WriteSpool {
    let url: URL
    private let descriptor: Int32

    init(directory: URL) throws {
        url = directory.appendingPathComponent("spool-\(UUID().uuidString)")
        descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw RemoteStoreError.io("cannot create spool file: \(String(cString: strerror(errno)))")
        }
    }

    deinit {
        close(descriptor)
        unlink(url.path)
    }

    var size: UInt64 {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return 0 }
        return UInt64(info.st_size)
    }

    func write(_ data: Data, at offset: UInt64) throws {
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let wrote = pwrite(descriptor, raw.baseAddress! + done, raw.count - done, off_t(offset) + off_t(done))
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw errno == ENOSPC ? RemoteStoreError.noSpace : RemoteStoreError.io("spool write failed: \(errno)")
                }
                done += wrote
            }
        }
    }

    func read(at offset: UInt64, length: Int) throws -> Data {
        var data = Data(count: length)
        var done = 0
        try data.withUnsafeMutableBytes { raw in
            while done < length {
                let got = pread(descriptor, raw.baseAddress! + done, length - done, off_t(offset) + off_t(done))
                if got < 0 {
                    if errno == EINTR { continue }
                    throw RemoteStoreError.io("spool read failed: \(errno)")
                }
                if got == 0 { break }
                done += got
            }
        }
        data.count = done
        return data
    }

    func truncate(to size: UInt64) throws {
        guard ftruncate(descriptor, off_t(size)) == 0 else {
            throw errno == ENOSPC ? RemoteStoreError.noSpace : RemoteStoreError.io("spool truncate failed: \(errno)")
        }
    }
}
