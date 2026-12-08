import Foundation

public enum ADBServerStartError: Error, Equatable, Sendable, CustomStringConvertible {
    case noBinary
    case notLoopback
    case startFailed(String)
    case notReady(String)

    public var description: String {
        switch self {
        case .noBinary:
            return "adb binary not found; set ADB or install platform-tools"
        case .notLoopback:
            return "cannot start a local adb server for a non-loopback endpoint"
        case .startFailed(let message):
            return "adb start-server failed: \(message)"
        case .notReady(let message):
            return "adb server did not become ready: \(message)"
        }
    }
}

/// Ensures the local adb server is reachable. If it is already running, it is
/// only probed and never started or stopped. If it is absent, one
/// `adb start-server` is allowed, then the connector waits for readiness. The
/// server is never stopped.
public struct ADBServerConnector: Sendable {
    public typealias StartServer = @Sendable (ADBServerEndpoint) throws -> Void

    public let endpoint: ADBServerEndpoint
    public let adbBinary: String?
    public let operationTimeout: TimeInterval
    public let retry: ADBRetryPolicy
    private let startServer: StartServer?

    public init(
        endpoint: ADBServerEndpoint = .default,
        adbBinary: String? = nil,
        operationTimeout: TimeInterval = 5,
        retry: ADBRetryPolicy = .default,
        startServer: StartServer? = nil
    ) {
        self.endpoint = endpoint
        self.adbBinary = adbBinary
        self.operationTimeout = operationTimeout
        self.retry = retry
        self.startServer = startServer
    }

    public func connect() throws -> ADBHostClient {
        let client = ADBHostClient(
            endpoint: endpoint,
            operationTimeout: operationTimeout
        )

        do {
            _ = try client.serverVersion()
            return client
        } catch let error as ADBError {
            guard case .serverUnavailable = error else { throw error }
        }

        guard endpoint.isLoopback else {
            throw ADBServerStartError.notLoopback
        }

        if let startServer {
            try startServer(endpoint)
        } else {
            guard let binary = adbBinary ?? Self.locateADBBinary() else {
                throw ADBServerStartError.noBinary
            }
            try Self.runStartServer(binary: binary, endpoint: endpoint)
        }

        var lastError: Error = ADBServerStartError.notReady("no probe attempted")
        for attempt in 0..<max(1, retry.maxAttempts) {
            do {
                _ = try client.serverVersion()
                return client
            } catch {
                lastError = error
                if attempt + 1 < max(1, retry.maxAttempts) {
                    Thread.sleep(forTimeInterval: retry.delay)
                }
            }
        }

        throw ADBServerStartError.notReady(String(describing: lastError))
    }

    public static func locateADBBinary(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> String? {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let candidates = [
            environment["ADB"],
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ].compactMap { $0 }

        return candidates.first { fileManager.isExecutableFile(atPath: $0) }
    }

    private static func runStartServer(
        binary: String,
        endpoint: ADBServerEndpoint
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-P", String(endpoint.port), "start-server"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw ADBServerStartError.startFailed(String(describing: error))
        }
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw ADBServerStartError.startFailed(
                "exit status \(process.terminationStatus)"
            )
        }
    }
}

private extension ADBServerEndpoint {
    var isLoopback: Bool {
        host == "127.0.0.1" || host == "localhost" || host == "::1"
    }
}
