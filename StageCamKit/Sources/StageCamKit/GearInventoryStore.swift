import Foundation

/// Live health and identity snapshot for one camera session, consumed by `GearInventoryStore`
/// to non-destructively reconcile firmware, serial, BLE/MAC, verification evidence, and last-seen dates.
public struct CameraHealth: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let serialNumber: String?
    public let macAddress: String?
    public let bleIdentifier: UUID?
    public let firmwareVersion: String?
    public let linkStatus: CameraLinkStatus
    public let linkHealth: LinkHealth
    public let verifiedCapabilities: [CameraCapability: CapabilitySupport]
    public let verifiedAt: Date?
    public let firmwareWhenVerified: String?
    public let observedAt: Date

    public init(
        cameraID: UUID,
        serialNumber: String? = nil,
        macAddress: String? = nil,
        bleIdentifier: UUID? = nil,
        firmwareVersion: String? = nil,
        linkStatus: CameraLinkStatus = .disconnected,
        linkHealth: LinkHealth = .offline,
        verifiedCapabilities: [CameraCapability: CapabilitySupport] = [:],
        verifiedAt: Date? = nil,
        firmwareWhenVerified: String? = nil,
        observedAt: Date = Date()
    ) {
        self.cameraID = cameraID
        self.serialNumber = OwnedCameraUnit.cleanOptionalText(serialNumber)
        self.macAddress = OwnedCameraUnit.cleanOptionalText(macAddress)
        self.bleIdentifier = bleIdentifier
        self.firmwareVersion = OwnedCameraUnit.cleanOptionalText(firmwareVersion)
        self.linkStatus = linkStatus
        self.linkHealth = linkHealth
        self.verifiedCapabilities = verifiedCapabilities
        self.verifiedAt = verifiedAt
        self.firmwareWhenVerified = OwnedCameraUnit.cleanOptionalText(firmwareWhenVerified)
        self.observedAt = observedAt
    }

    /// Captures a `CameraHealth` snapshot from a live `DJIStationSession`.
    @MainActor
    public static func from(
        session: DJIStationSession,
        serialNumber: String? = nil,
        macAddress: String? = nil,
        observedAt: Date = Date()
    ) -> CameraHealth {
        CameraHealth(
            cameraID: session.cameraID,
            serialNumber: serialNumber,
            macAddress: macAddress,
            bleIdentifier: session.camera.bleIdentifier,
            firmwareVersion: session.telemetry.firmware,
            linkStatus: session.linkStatus,
            linkHealth: session.linkMetrics.health,
            verifiedCapabilities: session.camera.capabilities,
            verifiedAt: session.camera.lastTestedAt,
            firmwareWhenVerified: session.camera.firmwareWhenTested,
            observedAt: observedAt
        )
    }
}

/// Persisted record of one physical camera unit owned by the operator.
public struct OwnedCameraUnit: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var catalogModelID: String
    /// Preserved model label for units whose model is unlisted in the active catalog.
    public var modelNameFallback: String
    public var nickname: String
    public var serialNumber: String?
    /// Wi-Fi / Bluetooth MAC address if known (normalized trimmed string).
    public var macAddress: String?
    /// CoreBluetooth peripheral identifier if previously discovered on this device.
    public var bleIdentifier: UUID?
    public var lastSeenFirmware: String?
    public var verifiedCapabilities: [CameraCapability: CapabilitySupport]
    public var verifiedAt: Date?
    public var verifiedFirmware: String?
    public var notes: String
    public var lastSeenAt: Date?

    public init(
        id: UUID = UUID(),
        catalogModelID: String,
        modelNameFallback: String = "",
        nickname: String,
        serialNumber: String? = nil,
        macAddress: String? = nil,
        bleIdentifier: UUID? = nil,
        lastSeenFirmware: String? = nil,
        verifiedCapabilities: [CameraCapability: CapabilitySupport] = [:],
        verifiedAt: Date? = nil,
        verifiedFirmware: String? = nil,
        notes: String = "",
        lastSeenAt: Date? = nil
    ) {
        self.id = id
        self.catalogModelID = catalogModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelNameFallback = modelNameFallback.trimmingCharacters(in: .whitespacesAndNewlines)
        self.nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        self.serialNumber = Self.cleanOptionalText(serialNumber)
        self.macAddress = Self.cleanOptionalText(macAddress)
        self.bleIdentifier = bleIdentifier
        self.lastSeenFirmware = Self.cleanOptionalText(lastSeenFirmware)
        self.verifiedCapabilities = verifiedCapabilities
        self.verifiedAt = verifiedAt
        self.verifiedFirmware = Self.cleanOptionalText(verifiedFirmware)
        self.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lastSeenAt = lastSeenAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case catalogModelID
        case modelNameFallback
        case nickname
        case serialNumber
        case macAddress
        case bleIdentifier
        case lastSeenFirmware
        case verifiedCapabilities
        case verifiedAt
        case verifiedFirmware
        case notes
        case lastSeenAt
    }

    /// Backward-compatible decoder that supplies safe defaults for optional/future fields.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let catalogModelID = try c.decodeIfPresent(String.self, forKey: .catalogModelID) ?? "unknown-camera"
        let modelNameFallback = try c.decodeIfPresent(String.self, forKey: .modelNameFallback) ?? ""
        let nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        let serialNumber = try c.decodeIfPresent(String.self, forKey: .serialNumber)
        let macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress)
        let bleIdentifier = try c.decodeIfPresent(UUID.self, forKey: .bleIdentifier)
        let lastSeenFirmware = try c.decodeIfPresent(String.self, forKey: .lastSeenFirmware)
        let verifiedCapabilities = try c.decodeIfPresent([CameraCapability: CapabilitySupport].self, forKey: .verifiedCapabilities) ?? [:]
        let verifiedAt = try c.decodeIfPresent(Date.self, forKey: .verifiedAt)
        let verifiedFirmware = try c.decodeIfPresent(String.self, forKey: .verifiedFirmware)
        let notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        let lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt)

        self.init(
            id: id,
            catalogModelID: catalogModelID,
            modelNameFallback: modelNameFallback,
            nickname: nickname.isEmpty ? (modelNameFallback.isEmpty ? catalogModelID : modelNameFallback) : nickname,
            serialNumber: serialNumber,
            macAddress: macAddress,
            bleIdentifier: bleIdentifier,
            lastSeenFirmware: lastSeenFirmware,
            verifiedCapabilities: verifiedCapabilities,
            verifiedAt: verifiedAt,
            verifiedFirmware: verifiedFirmware,
            notes: notes,
            lastSeenAt: lastSeenAt
        )
    }

    /// True only after hardware capability verification confirms both start/stop and state readback.
    public var isHardwareVerified: Bool {
        verifiedCapabilities[.startStopRecording] == .confirmed
            && verifiedCapabilities[.recordingState] == .confirmed
    }

    /// True when the unit's last-seen firmware differs from the firmware it was verified on.
    public var hasFirmwareDriftedSinceVerification: Bool {
        FirmwareCatalog.hasDriftedSinceTest(reported: lastSeenFirmware, tested: verifiedFirmware)
    }

    /// Resolves this unit's catalog entry, if listed.
    public func catalogEntry(in catalog: CameraCatalog = .bundled) -> CameraCatalogEntry? {
        if let direct = catalog.model(id: catalogModelID) {
            return direct
        }
        if !modelNameFallback.isEmpty {
            return catalog.match(modelName: modelNameFallback)
        }
        return nil
    }

    /// Human-readable model title from the catalog or stored fallback name.
    public func resolvedModelName(in catalog: CameraCatalog = .bundled) -> String {
        if let entry = catalogEntry(in: catalog) {
            return entry.displayName
        }
        return modelNameFallback.isEmpty ? catalogModelID : modelNameFallback
    }

    /// Evaluates firmware currency against `firmwareCatalog`.
    public func firmwareStatus(
        using firmwareCatalog: FirmwareCatalog = .bundled,
        catalog: CameraCatalog = .bundled
    ) -> FirmwareStatus {
        let modelLookup = catalogEntry(in: catalog)?.modelName
            ?? (modelNameFallback.isEmpty ? catalogModelID : modelNameFallback)
        return firmwareCatalog.status(forModel: modelLookup, reportedFirmware: lastSeenFirmware)
    }

    public var confirmedCapabilityCount: Int {
        verifiedCapabilities.values.filter { $0 == .confirmed }.count
    }

    static func cleanOptionalText(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func normalizedIdentifier(_ raw: String?) -> String? {
        guard let clean = cleanOptionalText(raw) else { return nil }
        let collapsed = clean.lowercased().filter { $0.isLetter || $0.isNumber }
        return collapsed.isEmpty ? nil : collapsed
    }
}

/// Root persisted container for the operator's owned camera units.
public struct GearInventory: Codable, Equatable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var units: [OwnedCameraUnit]

    public init(schemaVersion: Int = GearInventory.currentSchemaVersion, units: [OwnedCameraUnit] = []) {
        self.schemaVersion = schemaVersion
        self.units = units
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case units
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.units = try c.decodeIfPresent([OwnedCameraUnit].self, forKey: .units) ?? []
    }
}

/// Persistence seam for owned-unit gear inventory (JSON file in app, in-memory in tests).
public protocol GearInventoryPersistence: Sendable {
    func load() throws -> GearInventory
    func save(_ inventory: GearInventory) throws
}

/// Atomic JSON store writing `gear-inventory.json` inside Application Support.
public struct JSONFileGearInventoryStore: GearInventoryPersistence {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("StageCam", isDirectory: true)
            .appendingPathComponent("gear-inventory.json")
    }

    public func load() throws -> GearInventory {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return GearInventory()
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(GearInventory.self, from: data)
    }

    public func save(_ inventory: GearInventory) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(inventory)
        try data.write(to: fileURL, options: .atomic)
    }
}

/// Thread-safe in-memory gear inventory store for unit tests and screenshot demos.
public final class InMemoryGearInventoryStore: GearInventoryPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var inventory: GearInventory

    public init(initial: GearInventory = GearInventory()) {
        self.inventory = initial
    }

    public func load() throws -> GearInventory {
        lock.withLock { inventory }
    }

    public func save(_ inventory: GearInventory) throws {
        lock.withLock { self.inventory = inventory }
    }
}

/// Coordinates loading, persisting, and non-destructively reconciling owned camera units from
/// `ShowKit` records and live `CameraHealth` snapshots.
public struct GearInventoryStore: Sendable {
    private let persistence: any GearInventoryPersistence

    public init(
        persistence: any GearInventoryPersistence = JSONFileGearInventoryStore(
            fileURL: JSONFileGearInventoryStore.defaultURL()
        )
    ) {
        self.persistence = persistence
    }

    public func load() throws -> GearInventory {
        try persistence.load()
    }

    public func save(_ inventory: GearInventory) throws {
        try persistence.save(inventory)
    }

    /// Loads the current inventory, reconciles it non-destructively with `kit` and `healthSnapshots`,
    /// persists only if anything changed, and returns the updated inventory.
    @discardableResult
    public func syncAndSave(
        kit: ShowKit,
        healthSnapshots: [CameraHealth] = [],
        catalog: CameraCatalog = .bundled,
        now: Date = Date()
    ) throws -> GearInventory {
        let existing = try persistence.load()
        let reconciled = Self.reconcile(
            existing: existing,
            kit: kit,
            healthSnapshots: healthSnapshots,
            catalog: catalog,
            now: now
        )
        if reconciled != existing {
            try persistence.save(reconciled)
        }
        return reconciled
    }

    /// Pure non-destructive reconciliation between persisted owned gear, `ShowKit`, and live
    /// `CameraHealth` snapshots:
    /// - Retains retired units no longer present in `kit`.
    /// - Never clears operator-entered serials, MAC addresses, notes, or prior verification evidence with `nil`.
    /// - Never moves `lastSeenAt` or `verifiedAt` backward in time.
    /// - Deduplicates by unit `id`, then `bleIdentifier`, then normalized `serialNumber`.
    public static func reconcile(
        existing: GearInventory,
        kit: ShowKit,
        healthSnapshots: [CameraHealth] = [],
        catalog: CameraCatalog = .bundled,
        now: Date = Date()
    ) -> GearInventory {
        var result = existing
        let healthByCameraID = Dictionary(
            healthSnapshots.map { ($0.cameraID, $0) },
            uniquingKeysWith: { lhs, rhs in rhs.observedAt >= lhs.observedAt ? rhs : lhs }
        )

        var handledHealthIDs: Set<UUID> = []

        for cam in kit.cameras {
            let health = healthByCameraID[cam.id]
            if health != nil {
                handledHealthIDs.insert(cam.id)
            }
            let matchedCatalog = catalog.match(
                modelName: cam.modelName,
                bleModelId: cam.modelId,
                family: cam.family
            )
            let resolvedCatalogID = matchedCatalog?.id ?? CameraCatalog.fallbackModelID(forModelName: cam.modelName)

            let matchIndex = findMatchingUnitIndex(
                in: result.units,
                id: cam.id,
                bleIdentifier: health?.bleIdentifier ?? cam.bleIdentifier,
                serialNumber: health?.serialNumber
            )

            if let idx = matchIndex {
                var unit = result.units[idx]
                // Upgrade catalogModelID if the existing one is missing/custom and catalog now matches.
                if catalog.model(id: unit.catalogModelID) == nil, let matchedCatalog {
                    unit.catalogModelID = matchedCatalog.id
                }
                if unit.modelNameFallback.isEmpty {
                    unit.modelNameFallback = cam.modelName
                }
                if unit.nickname.isEmpty {
                    let trimmed = cam.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                    unit.nickname = trimmed.isEmpty ? cam.modelName : trimmed
                }
                if let ble = health?.bleIdentifier ?? cam.bleIdentifier {
                    unit.bleIdentifier = ble
                }
                if let serial = OwnedCameraUnit.cleanOptionalText(health?.serialNumber) {
                    unit.serialNumber = serial
                }
                if let mac = OwnedCameraUnit.cleanOptionalText(health?.macAddress) {
                    unit.macAddress = mac
                }
                let incomingObserved = observedDate(for: health)
                let isFreshObservation: Bool
                if let incomingObserved {
                    isFreshObservation = unit.lastSeenAt == nil || incomingObserved >= unit.lastSeenAt!
                } else {
                    isFreshObservation = false
                }
                if let liveFW = OwnedCameraUnit.cleanOptionalText(health?.firmwareVersion),
                   isFreshObservation || unit.lastSeenFirmware == nil
                {
                    unit.lastSeenFirmware = liveFW
                } else if unit.lastSeenFirmware == nil,
                          let testedFW = OwnedCameraUnit.cleanOptionalText(cam.firmwareWhenTested)
                {
                    unit.lastSeenFirmware = testedFW
                }

                let incomingCapabilities = health?.verifiedCapabilities.isEmpty == false
                    ? (health?.verifiedCapabilities ?? [:])
                    : cam.capabilities
                let incomingVerifiedAt = health?.verifiedAt ?? cam.lastTestedAt
                let incomingVerifiedFW = health?.firmwareWhenVerified ?? cam.firmwareWhenTested

                // An identity-free manual IP camera whose kit verification was cleared (e.g. host
                // changed) must invalidate stale inventory verification even across restarts.
                let isIdentityFreeReset = cam.stationIdentity == nil
                    && cam.bleIdentifier == nil
                    && unit.bleIdentifier == nil
                    && cam.capabilities.isEmpty
                    && cam.lastTestedAt == nil
                    && cam.firmwareWhenTested == nil
                    && incomingCapabilities.isEmpty
                    && incomingVerifiedAt == nil

                if isIdentityFreeReset {
                    unit.verifiedCapabilities = [:]
                    unit.verifiedAt = nil
                    unit.verifiedFirmware = nil
                    if !isFreshObservation {
                        unit.lastSeenFirmware = nil
                    }
                } else {
                    mergeVerification(
                        into: &unit,
                        capabilities: incomingCapabilities,
                        verifiedAt: incomingVerifiedAt,
                        verifiedFirmware: incomingVerifiedFW
                    )
                }

                if let observed = incomingObserved {
                    if let existingSeen = unit.lastSeenAt {
                        unit.lastSeenAt = max(existingSeen, observed)
                    } else {
                        unit.lastSeenAt = observed
                    }
                }
                result.units[idx] = unit
            } else {
                let initialCapabilities = health?.verifiedCapabilities.isEmpty == false
                    ? (health?.verifiedCapabilities ?? [:])
                    : cam.capabilities
                let initialVerifiedAt = health?.verifiedAt ?? cam.lastTestedAt
                let initialVerifiedFW = OwnedCameraUnit.cleanOptionalText(health?.firmwareWhenVerified ?? cam.firmwareWhenTested)
                let initialLastFW = OwnedCameraUnit.cleanOptionalText(health?.firmwareVersion) ?? initialVerifiedFW
                let initialLastSeen = observedDate(for: health) ?? initialVerifiedAt

                let trimmedName = cam.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                let unit = OwnedCameraUnit(
                    id: cam.id,
                    catalogModelID: resolvedCatalogID,
                    modelNameFallback: cam.modelName,
                    nickname: trimmedName.isEmpty ? cam.modelName : trimmedName,
                    serialNumber: health?.serialNumber,
                    macAddress: health?.macAddress,
                    bleIdentifier: health?.bleIdentifier ?? cam.bleIdentifier,
                    lastSeenFirmware: initialLastFW,
                    verifiedCapabilities: initialCapabilities,
                    verifiedAt: initialVerifiedAt,
                    verifiedFirmware: initialVerifiedFW,
                    notes: "",
                    lastSeenAt: initialLastSeen
                )
                result.units.append(unit)
            }
        }

        // Also apply any standalone deduplicated health snapshots referencing existing inventory units not in `kit`.
        let standaloneSnapshots = healthByCameraID.values
            .filter { !handledHealthIDs.contains($0.cameraID) }
            .sorted { lhs, rhs in
                if lhs.observedAt != rhs.observedAt { return lhs.observedAt < rhs.observedAt }
                return lhs.cameraID.uuidString < rhs.cameraID.uuidString
            }
        for health in standaloneSnapshots {
            guard let idx = findMatchingUnitIndex(
                in: result.units,
                id: health.cameraID,
                bleIdentifier: health.bleIdentifier,
                serialNumber: health.serialNumber
            ) else {
                continue
            }
            var unit = result.units[idx]
            if let ble = health.bleIdentifier {
                unit.bleIdentifier = ble
            }
            if let serial = OwnedCameraUnit.cleanOptionalText(health.serialNumber) {
                unit.serialNumber = serial
            }
            if let mac = OwnedCameraUnit.cleanOptionalText(health.macAddress) {
                unit.macAddress = mac
            }
            let incomingObserved = observedDate(for: health)
            let isFreshObservation = incomingObserved.map { unit.lastSeenAt == nil || $0 >= unit.lastSeenAt! } ?? false
            if let liveFW = OwnedCameraUnit.cleanOptionalText(health.firmwareVersion),
               isFreshObservation || unit.lastSeenFirmware == nil
            {
                unit.lastSeenFirmware = liveFW
            }
            mergeVerification(
                into: &unit,
                capabilities: health.verifiedCapabilities,
                verifiedAt: health.verifiedAt,
                verifiedFirmware: health.firmwareWhenVerified
            )
            if let observed = incomingObserved {
                if let existingSeen = unit.lastSeenAt {
                    unit.lastSeenAt = max(existingSeen, observed)
                } else {
                    unit.lastSeenAt = observed
                }
            }
            result.units[idx] = unit
        }

        return result
    }

    private static func findMatchingUnitIndex(
        in units: [OwnedCameraUnit],
        id: UUID,
        bleIdentifier: UUID?,
        serialNumber: String?
    ) -> Int? {
        if let idx = units.firstIndex(where: { $0.id == id }) {
            return idx
        }
        if let bleIdentifier, let idx = units.firstIndex(where: { $0.bleIdentifier == bleIdentifier }) {
            return idx
        }
        if let normalizedSerial = OwnedCameraUnit.normalizedIdentifier(serialNumber),
           let idx = units.firstIndex(where: { OwnedCameraUnit.normalizedIdentifier($0.serialNumber) == normalizedSerial })
        {
            return idx
        }
        return nil
    }

    private static func mergeVerification(
        into unit: inout OwnedCameraUnit,
        capabilities: [CameraCapability: CapabilitySupport],
        verifiedAt: Date?,
        verifiedFirmware: String?
    ) {
        let shouldAcceptNewerVerification: Bool
        if let incomingDate = verifiedAt {
            if let existingDate = unit.verifiedAt {
                shouldAcceptNewerVerification = incomingDate >= existingDate
            } else {
                shouldAcceptNewerVerification = true
            }
        } else {
            shouldAcceptNewerVerification = false
        }

        if shouldAcceptNewerVerification {
            unit.verifiedAt = verifiedAt
            if let fw = OwnedCameraUnit.cleanOptionalText(verifiedFirmware) {
                unit.verifiedFirmware = fw
            }
            if !capabilities.isEmpty {
                // Apply explicit test results — including `.unknown` or `.notWorking` from an
                // inconclusive/failed retest — so an unverified unit never stays falsely Verified.
                for (cap, support) in capabilities {
                    unit.verifiedCapabilities[cap] = support
                }
            }
        } else if !capabilities.isEmpty {
            if unit.verifiedAt == nil {
                // Merge non-unknown discovery/pairing capabilities without clobbering existing evidence.
                for (cap, support) in capabilities where support != .unknown {
                    if unit.verifiedCapabilities[cap] == nil || unit.verifiedCapabilities[cap] == .unknown {
                        unit.verifiedCapabilities[cap] = support
                    }
                }
                if unit.verifiedFirmware == nil, let fw = OwnedCameraUnit.cleanOptionalText(verifiedFirmware) {
                    unit.verifiedFirmware = fw
                }
            } else {
                // Recommissioned camera with no new passing test date yet: explicit `.notWorking` or
                // `.unknown` results from a failed/inconclusive test must clear prior verified badges.
                for (cap, support) in capabilities where support == .notWorking || support == .unknown {
                    unit.verifiedCapabilities[cap] = support
                }
            }
        }
    }

    private static func observedDate(for health: CameraHealth?) -> Date? {
        guard let health else { return nil }
        if health.linkStatus.isConnected || health.linkHealth != .offline || health.firmwareVersion != nil {
            return health.observedAt
        }
        return nil
    }
}
