import dnssd
import Foundation

/// Finds phones showing "Pair device with pairing code" (Bonjour
/// `_adb-tls-pairing._tcp`), so the user types only the code. Runs once per
/// Pair click with a deadline; it browses and resolves, and never connects
/// to the phone.
public enum PairingDiscovery {
    public struct Service: Equatable, Sendable {
        public let name: String
        public let host: String
        public let port: UInt16
        public var address: String { "\(host):\(port)" }

        public init(name: String, host: String, port: UInt16) {
            self.name = name
            self.host = host
            self.port = port
        }
    }

    public static func find(timeout: TimeInterval = 4) -> [Service] {
        let deadline = Date().addingTimeInterval(timeout)
        let names = browse(until: min(deadline, Date().addingTimeInterval(1.5)))
        return names.compactMap { resolve($0, until: deadline) }
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    /// Pumps `ref` until `done()` or the deadline.
    private static func pump(_ ref: DNSServiceRef, until deadline: Date, done: () -> Bool) {
        let fd = DNSServiceRefSockFD(ref)
        while !done() {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, fd >= 0 else { return }
            var pollfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollfd, 1, Int32(remaining * 1000))
            guard ready > 0, DNSServiceProcessResult(ref) == kDNSServiceErr_NoError else { return }
        }
    }

    private static func browse(until deadline: Date) -> [String] {
        let found = Box<[String]>([])
        var ref: DNSServiceRef?
        let context = Unmanaged.passUnretained(found).toOpaque()
        let status = DNSServiceBrowse(&ref, 0, 0, "_adb-tls-pairing._tcp", "local.", { _, flags, _, error, name, _, _, context in
            guard error == kDNSServiceErr_NoError, flags & kDNSServiceFlagsAdd != 0,
                  let name, let context else { return }
            let found = Unmanaged<Box<[String]>>.fromOpaque(context).takeUnretainedValue()
            let text = String(cString: name)
            if !found.value.contains(text) { found.value.append(text) }
        }, context)
        guard status == kDNSServiceErr_NoError, let ref else { return [] }
        defer { DNSServiceRefDeallocate(ref) }
        // Browse results arrive in one burst; wait out the window.
        pump(ref, until: deadline) { false }
        return found.value
    }

    private static func resolve(_ name: String, until deadline: Date) -> Service? {
        let target = Box<(host: String, port: UInt16)?>(nil)
        var ref: DNSServiceRef?
        let status = DNSServiceResolve(&ref, 0, 0, name, "_adb-tls-pairing._tcp", "local.", { _, _, _, error, _, host, port, _, _, context in
            guard error == kDNSServiceErr_NoError, let host, let context else { return }
            let target = Unmanaged<Box<(host: String, port: UInt16)?>>.fromOpaque(context).takeUnretainedValue()
            target.value = (String(cString: host), UInt16(bigEndian: port))
        }, Unmanaged.passUnretained(target).toOpaque())
        guard status == kDNSServiceErr_NoError, let ref else { return nil }
        pump(ref, until: deadline) { target.value != nil }
        DNSServiceRefDeallocate(ref)
        guard let (hostName, port) = target.value else { return nil }

        let address = Box<String?>(nil)
        var lookup: DNSServiceRef?
        let lookupStatus = DNSServiceGetAddrInfo(&lookup, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_IPv4), hostName, { _, _, _, error, _, socketAddress, _, context in
            guard error == kDNSServiceErr_NoError, let socketAddress, let context,
                  socketAddress.pointee.sa_family == sa_family_t(AF_INET) else { return }
            var ip = socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil else { return }
            let text = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            Unmanaged<Box<String?>>.fromOpaque(context).takeUnretainedValue().value = text
        }, Unmanaged.passUnretained(address).toOpaque())
        guard lookupStatus == kDNSServiceErr_NoError, let lookup else { return nil }
        pump(lookup, until: deadline) { address.value != nil }
        DNSServiceRefDeallocate(lookup)
        return address.value.map { Service(name: name, host: $0, port: port) }
    }
}
