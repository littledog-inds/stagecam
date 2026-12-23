import Foundation

/// Shared Apple iOS Data Storage Guidelines helper:
/// - Applies `URLResourceValues.isExcludedFromBackup = true` to disposable logs, caches, and
///   offload staging directories so multi-GB video files and rolling logs never bloat iCloud Backups.
/// - Applies `.completeFileProtectionUntilFirstUserAuthentication` to persisted local files and
///   directories so files remain encrypted at rest while accessible after first unlock.
public enum StorageProtection {
    /// Atomic write options enforcing `completeFileProtectionUntilFirstUserAuthentication` on iOS/iPadOS.
    public static var atomicWriteOptions: Data.WritingOptions {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        [.atomic]
        #endif
    }

    /// Marks `url` as excluded from (or included in) iCloud / iTunes device backups.
    public static func setExcludedFromBackup(_ excluded: Bool = true, at url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try mutableURL.setResourceValues(values)
    }

    /// Reads whether `url` is currently marked `isExcludedFromBackup == true`.
    public static func isExcludedFromBackup(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
    }

    /// Applies `FileProtectionType.completeUntilFirstUserAuthentication` to an existing file or
    /// directory on iOS/iPadOS (safe no-op on macOS host tests).
    public static func applyFileProtection(at url: URL) throws {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #else
        _ = url
        #endif
    }

    #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
    /// Reads the `FileProtectionType` attribute of an existing file or directory on iOS/iPadOS.
    public static func fileProtectionType(at url: URL) -> FileProtectionType? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return attrs[.protectionKey] as? FileProtectionType
    }
    #endif

    /// Creates `url` (and intermediate directories), optionally applying file protection and
    /// backup exclusion.
    public static func ensureDirectory(
        at url: URL,
        excludeFromBackup: Bool = false,
        protect: Bool = true
    ) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if protect {
            try? applyFileProtection(at: url)
        }
        if excludeFromBackup {
            try setExcludedFromBackup(true, at: url)
        }
    }

    /// Atomically writes `data` to `url` with explicit file protection and optional backup exclusion.
    /// Applies protection and backup-exclusion attributes to a sibling staging file BEFORE atomically
    /// replacing `url` so an attribute error can never leave an updated file on disk while throwing.
    public static func writeProtectedAtomically(
        _ data: Data,
        to url: URL,
        excludeFromBackup: Bool = false
    ) throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        try ensureDirectory(at: parent, excludeFromBackup: false, protect: true)

        let tempURL = parent.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer {
            if fm.fileExists(atPath: tempURL.path) {
                try? fm.removeItem(at: tempURL)
            }
        }

        try data.write(to: tempURL, options: atomicWriteOptions)
        try? applyFileProtection(at: tempURL)
        if excludeFromBackup {
            try setExcludedFromBackup(true, at: tempURL)
        }

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            if isDir.boolValue {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EISDIR))
            }
            _ = try fm.replaceItemAt(url, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: url)
        }
    }
}
