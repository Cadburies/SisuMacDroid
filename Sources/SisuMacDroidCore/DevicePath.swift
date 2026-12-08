public enum DevicePathError: Error, Equatable, Sendable {
    case emptyRoot
    case rootNotAbsolute
    case rootIsFilesystemRoot
    case invalidRoot
    case emptyComponent
    case separatorInComponent
    case nullByteInComponent
    case relativeComponent
}

/// An absolute path on the Android device, built only from validated single
/// path components. The root is shared storage; `/` and relative roots are
/// rejected so a Finder name cannot escape the mounted volume.
///
/// Components keep their exact Unicode scalars, and equality/hashing compare
/// UTF-8 bytes: composed and decomposed spellings are different paths, as they
/// are different files on the phone (Swift `String` equality would merge them).
public struct DevicePath: Hashable, Sendable, CustomStringConvertible {
    /// Absolute path components, e.g. `["sdcard", "DCIM", "Camera"]`.
    public let components: [String]

    public var string: String { "/" + components.joined(separator: "/") }
    public var description: String { string }

    public init(root: String = "/sdcard", components: [String] = []) throws {
        var absoluteComponents = try Self.parseRoot(root)
        for component in components {
            try Self.validate(component)
            absoluteComponents.append(component)
        }
        self.init(validated: absoluteComponents)
    }

    public func appending(_ component: String) throws -> DevicePath {
        try appending([component])
    }

    public func appending(_ newComponents: [String]) throws -> DevicePath {
        for component in newComponents {
            try Self.validate(component)
        }
        return DevicePath(validated: components + newComponents)
    }

    private init(validated components: [String]) {
        self.components = components
    }

    public static func == (lhs: DevicePath, rhs: DevicePath) -> Bool {
        lhs.components.count == rhs.components.count
            && zip(lhs.components, rhs.components).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(components.count)
        for component in components {
            hasher.combine(component.utf8.count)
            for byte in component.utf8 {
                hasher.combine(byte)
            }
        }
    }

    private static func parseRoot(_ root: String) throws -> [String] {
        guard !root.isEmpty else { throw DevicePathError.emptyRoot }
        guard root.hasPrefix("/") else { throw DevicePathError.rootNotAbsolute }
        guard root != "/" else { throw DevicePathError.rootIsFilesystemRoot }
        guard !root.hasSuffix("/") else { throw DevicePathError.invalidRoot }

        let parts = root.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty }) else {
            throw DevicePathError.invalidRoot
        }

        var result: [String] = []
        result.reserveCapacity(parts.count)
        for part in parts {
            try validate(String(part))
            result.append(String(part))
        }
        return result
    }

    private static func validate(_ component: String) throws {
        guard !component.isEmpty else { throw DevicePathError.emptyComponent }
        guard !component.contains("/") else { throw DevicePathError.separatorInComponent }
        guard !component.contains("\0") else { throw DevicePathError.nullByteInComponent }
        guard component != ".", component != ".." else {
            throw DevicePathError.relativeComponent
        }
    }
}
