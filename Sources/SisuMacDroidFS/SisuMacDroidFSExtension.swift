import SisuMacDroidCore
import Foundation
import FSKit
import os

@main
struct SisuMacDroidFSExtension: UnaryFileSystemExtension {
    var fileSystem: any FSUnaryFileSystem & FSUnaryFileSystemOperations {
        SisuMacDroidFileSystem()
    }
}

/// The resource is a small file the app writes (`MountConfiguration`): it
/// names the volume and points at this mount's daemon endpoint. The extension
/// holds no transport and no device state; every operation goes to the daemon.
final class SisuMacDroidFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    private let logger = Logger(subsystem: "com.frikolivier.SisuMacDroid", category: "FileSystem")

    func probeResource(
        resource: FSResource,
        replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void
    ) {
        guard let configuration = Self.configuration(of: resource) else {
            replyHandler(FSProbeResult.notRecognized, nil)
            return
        }
        replyHandler(
            FSProbeResult.usable(
                name: configuration.volumeName,
                containerID: FSContainerIdentifier(uuid: configuration.volumeID)
            ),
            nil
        )
    }

    func loadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler: @escaping (FSVolume?, (any Error)?) -> Void
    ) {
        guard let configuration = Self.configuration(of: resource) else {
            replyHandler(nil, fs_errorForPOSIXError(EINVAL))
            return
        }
        let client = VolumeClient(port: configuration.port, token: configuration.token)
        do {
            let info = try client.connect()
            containerStatus = .ready
            replyHandler(SisuMacDroidVolume(configuration: configuration, info: info, client: client), nil)
        } catch {
            logger.error("filesystem: load failed: \(String(describing: error), privacy: .public)")
            client.close()
            replyHandler(nil, fs_errorForPOSIXError(ENOTCONN))
        }
    }

    func unloadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler: @escaping ((any Error)?) -> Void
    ) {
        replyHandler(nil)
    }

    private static func configuration(of resource: FSResource) -> MountConfiguration? {
        guard let pathResource = resource as? FSPathURLResource else { return nil }
        let url = pathResource.url
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        return try? MountConfiguration.load(from: url)
    }
}
