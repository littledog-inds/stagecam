import Foundation
import Security

/// Persistence seam for the minimal show kit (non-secret data only; Wi-Fi passwords stay in Keychain).
public protocol ShowKitPersistence: Sendable {
    func load() throws -> ShowKit
    func save(_ kit: ShowKit) throws
    /// True when an on-disk kit file exists and MUST have a verified `.corrupt` backup matching
    /// its current bytes before `resetShowKit()` is permitted to overwrite it.
    var requiresCorruptBackupBeforeReset: Bool { get }
    /// Preserves a `.corrupt` backup copy containing the EXACT current contents of an unreadable
    /// kit file without deleting or modifying the original file. Returns `nil` on failure.
    func preserveCorruptBackup() -> URL?
    /// Loads take IDs whose GPS opt-out cleanup failed, stored independently of `show-kit.json`
    /// so corrupt-kit recovery or `resetShowKit()` never loses active GPS export blocks.
    /// Throws when the on-disk block file exists but cannot be read or decoded so callers fail closed.
    func loadGPSCleanupBlockedTakeIDs() throws -> Set<UUID>
    /// Saves take IDs whose GPS opt-out cleanup failed independently of `show-kit.json`.
    /// Propagates write errors so callers fail closed if backup persistence fails.
    func saveGPSCleanupBlockedTakeIDs(_ ids: Set<UUID>) throws
}

public extension ShowKitPersistence {
    var requiresCorruptBackupBeforeReset: Bool { false }
    func preserveCorruptBackup() -> URL? { nil }
    func loadGPSCleanupBlockedTakeIDs() throws -> Set<UUID> { [] }
    func saveGPSCleanupBlockedTakeIDs(_ ids: Set<UUID>) throws {}
}

/// JSON file store writing atomically inside Application Support.
public struct JSONFileShowKitStore: ShowKitPersistence {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("StageCam", isDirectory: true)
            .appendingPathComponent("show-kit.json")
    }

    public func load() throws -> ShowKit {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return ShowKit()
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ShowKit.self, from: data)
    }

    public func save(_ kit: ShowKit) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(kit)
        try StorageProtection.writeProtectedAtomically(data, to: fileURL)
    }

    public var requiresCorruptBackupBeforeReset: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    public func preserveCorruptBackup() -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path),
              let rawData = try? Data(contentsOf: fileURL)
        else {
            return nil
        }

        let primaryBackupURL = fileURL.appendingPathExtension("corrupt")
        if fm.fileExists(atPath: primaryBackupURL.path) {
            if let existing = try? Data(contentsOf: primaryBackupURL), existing == rawData {
                return primaryBackupURL
            }
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(secondsFromGMT: 0)
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = fmt.string(from: Date())
            let shortID = UUID().uuidString.prefix(8).lowercased()
            let uniqueBackupURL = fileURL
                .deletingLastPathComponent()
                .appendingPathComponent("\(fileURL.lastPathComponent).\(stamp)-\(shortID).corrupt")
            do {
                try StorageProtection.writeProtectedAtomically(rawData, to: uniqueBackupURL)
                guard let verified = try? Data(contentsOf: uniqueBackupURL), verified == rawData else {
                    return nil
                }
                return uniqueBackupURL
            } catch {
                // Never fall back to an older backup whose bytes do not match the current file.
                return nil
            }
        }

        do {
            try StorageProtection.writeProtectedAtomically(rawData, to: primaryBackupURL)
            guard let verified = try? Data(contentsOf: primaryBackupURL), verified == rawData else {
                return nil
            }
            return primaryBackupURL
        } catch {
            return nil
        }
    }

    private var gpsCleanupBlockedFileURL: URL {
        fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("gps-cleanup-blocked.json")
    }

    public func loadGPSCleanupBlockedTakeIDs() throws -> Set<UUID> {
        guard FileManager.default.fileExists(atPath: gpsCleanupBlockedFileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: gpsCleanupBlockedFileURL)
        let ids = try JSONDecoder().decode([UUID].self, from: data)
        return Set(ids)
    }

    public func saveGPSCleanupBlockedTakeIDs(_ ids: Set<UUID>) throws {
        let fm = FileManager.default
        if ids.isEmpty {
            if fm.fileExists(atPath: gpsCleanupBlockedFileURL.path) {
                try fm.removeItem(at: gpsCleanupBlockedFileURL)
            }
            return
        }
        let sorted = ids.sorted { $0.uuidString < $1.uuidString }
        let data = try JSONEncoder().encode(sorted)
        try StorageProtection.writeProtectedAtomically(data, to: gpsCleanupBlockedFileURL)
    }
}

/// Thread-safe in-memory store for unit tests.
public final class InMemoryShowKitStore: ShowKitPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var kit: ShowKit

    public init(initial: ShowKit = ShowKit()) {
        self.kit = initial
    }

    public func load() throws -> ShowKit {
        lock.withLock { kit }
    }

    public func save(_ kit: ShowKit) throws {
        lock.withLock { self.kit = kit }
    }
}

/// Secret storage seam for show-network Wi-Fi passwords (Keychain on device, in-memory in tests).
public protocol SecretStore: Sendable {
    func readSecret(account: String) throws -> String?
    func writeSecret(_ secret: String, account: String) throws
    func deleteSecret(account: String) throws
}

public enum SecretStoreError: Error, Equatable, LocalizedError {
    case osStatus(OSStatus)
    case invalidEncoding

    public var errorDescription: String? {
        switch self {
        case .osStatus(let status): "Keychain error (\(status))"
        case .invalidEncoding: "Stored secret could not be decoded as UTF-8."
        }
    }
}

/// Keychain-backed secret store (`AfterFirstUnlockThisDeviceOnly`, never backed up to another device).
public struct KeychainSecretStore: SecretStore {
    public let service: String

    public init(service: String = "com.littledoginds.stagecam.secrets") {
        self.service = service
    }

    public func readSecret(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SecretStoreError.osStatus(status)
        }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw SecretStoreError.invalidEncoding
        }
        return value
    }

    public func writeSecret(_ secret: String, account: String) throws {
        let data = Data(secret.utf8)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw SecretStoreError.osStatus(updateStatus)
        }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw SecretStoreError.osStatus(addStatus)
        }
    }

    public func deleteSecret(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.osStatus(status)
        }
    }
}

/// Thread-safe in-memory secret store for unit tests.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String] = [:]

    public init(initial: [String: String] = [:]) {
        self.secrets = initial
    }

    public func readSecret(account: String) throws -> String? {
        lock.withLock { secrets[account] }
    }

    public func writeSecret(_ secret: String, account: String) throws {
        lock.withLock { secrets[account] = secret }
    }

    public func deleteSecret(account: String) throws {
        lock.withLock { _ = secrets.removeValue(forKey: account) }
    }
}

/// Serialized off-`@MainActor` persistence actor for `ShowKit`, take sidecars, and Keychain
/// secrets so disk encoding, atomic file writes, and Keychain queries never block UI rendering
/// or interleave out of order.
public actor StageCamPersistenceActor {
    private let kitStore: any ShowKitPersistence
    private let sidecarStore: any ShowTakeSidecarPersistence
    private let secretStore: any SecretStore

    public init(
        kitStore: any ShowKitPersistence,
        sidecarStore: any ShowTakeSidecarPersistence,
        secretStore: any SecretStore
    ) {
        self.kitStore = kitStore
        self.sidecarStore = sidecarStore
        self.secretStore = secretStore
    }

    public func loadKit() throws -> ShowKit {
        try kitStore.load()
    }

    public func saveKit(_ kit: ShowKit) throws {
        try kitStore.save(kit)
    }

    public func loadGPSCleanupBlockedTakeIDs() throws -> Set<UUID> {
        try kitStore.loadGPSCleanupBlockedTakeIDs()
    }

    public func saveGPSCleanupBlockedTakeIDs(_ ids: Set<UUID>) throws {
        try kitStore.saveGPSCleanupBlockedTakeIDs(ids)
    }

    public func loadAllTakes() throws -> [ShowTakeSidecar] {
        try sidecarStore.loadAll()
    }

    @discardableResult
    public func saveTake(_ take: ShowTakeSidecar) throws -> URL {
        try sidecarStore.save(take)
    }

    public func deleteTake(_ take: ShowTakeSidecar) throws {
        try sidecarStore.delete(take)
    }

    public func readSecret(account: String) throws -> String? {
        try secretStore.readSecret(account: account)
    }

    public func writeSecret(_ secret: String, account: String) throws {
        try secretStore.writeSecret(secret, account: account)
    }

    public func deleteSecret(account: String) throws {
        try secretStore.deleteSecret(account: account)
    }
}
