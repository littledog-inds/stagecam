import Foundation
import Security

/// Outcome of an explicit user-triggered erasure of StageCam's local sandbox and Keychain data.
public struct StageCamDataEraseReport: Equatable, Sendable {
    public let removedFiles: [String]
    public let clearedUserDefaultsKeys: [String]
    public let keychainCleared: Bool
    public let errors: [String]

    public var succeeded: Bool { errors.isEmpty }

    public init(
        removedFiles: [String],
        clearedUserDefaultsKeys: [String],
        keychainCleared: Bool,
        errors: [String]
    ) {
        self.removedFiles = removedFiles
        self.clearedUserDefaultsKeys = clearedUserDefaultsKeys
        self.keychainCleared = keychainCleared
        self.errors = errors
    }
}

/// Erases StageCam's local configuration, take sidecars, logs, offload cache, UserDefaults keys,
/// and iOS Keychain credentials on explicit user request.
///
/// iOS preserves Keychain items across app deletion by default, so StageCam provides an explicit
/// in-app erase action documented in `PRIVACY.md`.
public enum StageCamDataEraser {
    public static let defaultKeychainService = "com.littledoginds.stagecam.secrets"

    public static let defaultUserDefaultsKeys: [String] = [
        DeviceRoleOverrideStore.defaultsKey,
        NotificationLifespanStore.defaultsKey,
        "com.littledoginds.stagecam.phoneNodeID",
        "com.littledoginds.stagecam.phoneNodeName",
        "com.littledoginds.stagecam.phoneFragmentInterval",
        "com.littledoginds.stagecam.phoneResolution",
        "com.littledoginds.stagecam.phoneFrameRate",
        "com.littledoginds.stagecam.phoneShareStorageTelemetry",
    ]

    /// Deletes every generic-password Keychain item stored under `service`.
    public static func deleteAllKeychainSecrets(service: String = defaultKeychainService) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.osStatus(status)
        }
    }

    /// Erases StageCam's local Application Support data, temporary offload staging, UserDefaults keys,
    /// and (when `eraseKeychain` is true) all Keychain credentials under `keychainService`.
    /// Never touches user camera SD cards or exported Photos/Files clips.
    public static func eraseAllLocalData(
        appSupportDirectory: URL? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        userDefaults: UserDefaults = .standard,
        userDefaultsKeys: [String] = defaultUserDefaultsKeys,
        keychainService: String = defaultKeychainService,
        eraseKeychain: Bool = true
    ) -> StageCamDataEraseReport {
        let fm = FileManager.default
        var removedFiles: [String] = []
        var clearedKeys: [String] = []
        var errors: [String] = []

        let resolvedAppSupport: URL = appSupportDirectory ?? {
            let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            return base.appendingPathComponent("StageCam", isDirectory: true)
        }()

        let candidateTargets: [URL] = [
            resolvedAppSupport.appendingPathComponent("show-kit.json"),
            resolvedAppSupport.appendingPathComponent("gear-inventory.json"),
            resolvedAppSupport.appendingPathComponent("session.log"),
            resolvedAppSupport.appendingPathComponent("Takes", isDirectory: true),
            resolvedAppSupport.appendingPathComponent("OffloadStaging", isDirectory: true),
            temporaryDirectory.appendingPathComponent("StageCamOffload", isDirectory: true),
        ]

        for target in candidateTargets {
            guard fm.fileExists(atPath: target.path) else { continue }
            do {
                try fm.removeItem(at: target)
                removedFiles.append(target.lastPathComponent)
            } catch {
                errors.append("Failed to remove \(target.lastPathComponent): \(error.localizedDescription)")
            }
        }

        for key in userDefaultsKeys {
            if userDefaults.object(forKey: key) != nil {
                userDefaults.removeObject(forKey: key)
                clearedKeys.append(key)
            }
        }

        var keychainCleared = false
        if eraseKeychain {
            do {
                try deleteAllKeychainSecrets(service: keychainService)
                keychainCleared = true
            } catch {
                errors.append("Failed to clear Keychain credentials: \(error.localizedDescription)")
            }
        }

        return StageCamDataEraseReport(
            removedFiles: removedFiles,
            clearedUserDefaultsKeys: clearedKeys,
            keychainCleared: keychainCleared,
            errors: errors
        )
    }
}
