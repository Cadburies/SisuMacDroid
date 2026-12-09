import CryptoKit
import Foundation
import SisuMacDroidCore

/// A phone ready to mount: its store plus what the volume is called.
public struct ConnectedPhone: Sendable {
    public let store: any RemoteStore
    public let transport: Transport
    public let serial: String
    public let model: String
    /// Releases the transport (stops the MTP sidecar). Never stops the adb server.
    public let release: @Sendable () -> Void
    /// False once the transport session died; the volume must be remounted.
    public let isHealthy: @Sendable () -> Bool
    /// Registers a one-shot callback for a dead transport session.
    public let onLost: @Sendable (@escaping @Sendable () -> Void) -> Void
    /// The adb client for an ADB phone (clipboard bridge); nil over MTP.
    public let adbClient: ADBHostClient?

    /// `<Model> (<last 4 of serial>)`, identical over ADB and MTP.
    public var volumeName: String {
        "\(model) (\(serial.suffix(4)))"
    }

    /// Stable per phone for the life of the install.
    public var volumeID: UUID {
        Self.volumeID(serial: serial)
    }

    static func volumeID(serial: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("sisumacdroid:\(serial)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

public enum PhoneConnectorError: Error, Equatable, Sendable, CustomStringConvertible {
    case noPhone(adb: String, mtp: String)

    public var description: String {
        switch self {
        case .noPhone(let adb, let mtp):
            return "No phone available. ADB: \(adb). MTP: \(mtp)."
        }
    }
}

/// Chooses the transport (auto order USB ADB > Wi-Fi ADB > USB MTP, or the
/// pin) and opens one phone. MTP is tried only when no ADB transport is
/// online, and its adapter re-checks ADB before claiming the USB device.
public enum PhoneConnector {
    public static func connect(
        mtpSidecar: URL,
        pin: TransportPin = .automatic,
        adbServer: ADBServerConnector = ADBServerConnector()
    ) throws -> ConnectedPhone {
        var adbProblem = "not checked"
        var adbClient: ADBHostClient?
        var adbTransport: ADBFileTransport?
        do {
            let transport = try ADBFileTransport.connect(server: adbServer)
            adbTransport = transport
            adbClient = transport.client
        } catch let error as ADBTransportError {
            adbProblem = error.description
            adbClient = try? adbServer.connect()
        } catch {
            adbProblem = String(describing: error)
        }

        var available = Set<Transport>()
        if let adbTransport { available.insert(adbTransport.transport) }
        let wantsMTP: Bool = {
            switch pin {
            case .automatic: return available.isEmpty
            case .pinned(let transport): return transport == .usbMTP
            }
        }()

        var mtpProblem = "not needed"
        var mtp: MTPFileTransport?
        if wantsMTP {
            do {
                mtp = try MTPFileTransport.open(sidecar: mtpSidecar, adb: adbClient)
                available.insert(.usbMTP)
            } catch MTPTransportError.exclusiveAccess(let message) {
                let owners = USBPhones.exclusiveOwners()
                mtpProblem = owners.isEmpty ? message : "\(message) (held by \(owners.joined(separator: ", ")))"
            } catch {
                mtpProblem = String(describing: error)
            }
        }

        let chosen: Transport
        do {
            chosen = try TransportSelector.select(available: available, pin: pin)
        } catch {
            mtp?.close()
            throw PhoneConnectorError.noPhone(adb: adbProblem, mtp: mtpProblem)
        }

        if chosen == .usbMTP, let mtp {
            do {
                let storage = try mtp.primaryStorage()
                let serial = mtp.device.serial ?? "unknown"
                return ConnectedPhone(
                    store: MTPRemoteStore(transport: mtp, storage: storage),
                    transport: .usbMTP,
                    serial: serial,
                    model: mtp.device.model ?? mtp.device.product ?? "Android",
                    release: { mtp.close() },
                    isHealthy: { !mtp.isSessionLost },
                    onLost: { mtp.onSessionLost($0) },
                    adbClient: nil
                )
            } catch {
                mtp.close()
                throw error
            }
        }

        mtp?.close()
        guard let adbTransport else {
            throw PhoneConnectorError.noPhone(adb: adbProblem, mtp: mtpProblem)
        }
        let serial = adbTransport.device.serial
        let model = (try? adbTransport.client.shell(serial: serial, command: "getprop ro.product.model", timeout: 5).output)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ConnectedPhone(
            store: ADBRemoteStore(transport: adbTransport),
            transport: adbTransport.transport,
            serial: serial,
            model: (model?.isEmpty == false ? model : adbTransport.device.model) ?? "Android",
            release: { adbTransport.client.release() },
            isHealthy: { true },
            onLost: { _ in },
            adbClient: adbTransport.client
        )
    }
}
