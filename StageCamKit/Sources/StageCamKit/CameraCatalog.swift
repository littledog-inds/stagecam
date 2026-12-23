import Foundation

/// Control transport used by a camera model family.
public enum CameraControlTransport: String, Codable, CaseIterable, Hashable, Sendable {
    case wifiStation
    case bleGPSRemote
    case bleDirect
    case lanPeer
    case manualOnly

    public var displayName: String {
        switch self {
        case .wifiStation: "5 GHz Wi-Fi Station (BLE Join)"
        case .bleGPSRemote: "Bluetooth LE (GPS Remote)"
        case .bleDirect: "Bluetooth LE (Direct)"
        case .lanPeer: "Show Wi-Fi LAN Peer"
        case .manualOnly: "Manual / Inventory Only"
        }
    }
}

/// Hardware qualification label in the catalog (per-unit capability gating still requires live tests).
public enum CameraCatalogSupportStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case supported
    case experimental
    case planned

    public var displayName: String {
        switch self {
        case .supported: "Supported"
        case .experimental: "Experimental"
        case .planned: "Planned"
        }
    }
}

/// Model-level hardware capability metadata loaded from `camera-catalog.json`.
/// Per-unit recording and control admission still requires real hardware test evidence on each unit.
public struct CameraCapabilityFlags: Codable, Equatable, Hashable, Sendable {
    public let multiLens: Bool
    public let opticalStops: [Double]
    public let digitalZoomStops: [Double]
    public let gimbal: Bool
    public let livePreview: Bool
    public let hevc: Bool
    public let bleStationCommissioning: Bool
    public let timecodeRead: Bool
    public let builtInTracking: Bool

    public init(
        multiLens: Bool,
        opticalStops: [Double],
        digitalZoomStops: [Double] = [],
        gimbal: Bool,
        livePreview: Bool,
        hevc: Bool,
        bleStationCommissioning: Bool,
        timecodeRead: Bool = false,
        builtInTracking: Bool = false
    ) {
        self.multiLens = multiLens
        self.opticalStops = opticalStops
        self.digitalZoomStops = digitalZoomStops
        self.gimbal = gimbal
        self.livePreview = livePreview
        self.hevc = hevc
        self.bleStationCommissioning = bleStationCommissioning
        self.timecodeRead = timecodeRead
        self.builtInTracking = builtInTracking
    }

    private enum CodingKeys: String, CodingKey {
        case multiLens
        case opticalStops
        case digitalZoomStops
        case gimbal
        case livePreview
        case hevc
        case bleStationCommissioning
        case timecodeRead
        case builtInTracking
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.multiLens = try c.decodeIfPresent(Bool.self, forKey: .multiLens) ?? false
        self.opticalStops = try c.decodeIfPresent([Double].self, forKey: .opticalStops) ?? []
        self.digitalZoomStops = try c.decodeIfPresent([Double].self, forKey: .digitalZoomStops) ?? []
        self.gimbal = try c.decodeIfPresent(Bool.self, forKey: .gimbal) ?? false
        self.livePreview = try c.decodeIfPresent(Bool.self, forKey: .livePreview) ?? false
        self.hevc = try c.decodeIfPresent(Bool.self, forKey: .hevc) ?? false
        self.bleStationCommissioning = try c.decodeIfPresent(Bool.self, forKey: .bleStationCommissioning) ?? false
        self.timecodeRead = try c.decodeIfPresent(Bool.self, forKey: .timecodeRead) ?? false
        self.builtInTracking = try c.decodeIfPresent(Bool.self, forKey: .builtInTracking) ?? false
    }

    /// Compact optical-stop labels, e.g. `["1x", "3x"]` or `["0.5x", "1x", "2x", "4x"]`.
    public var formattedOpticalStops: [String] {
        opticalStops.map(OpticalLens.formatZoomLabel)
    }

    /// Compact digital-zoom stop labels, e.g. `["6x", "12x", "18x"]` or `["2x", "4x"]`.
    public var formattedDigitalZoomStops: [String] {
        digitalZoomStops.map(OpticalLens.formatZoomLabel)
    }

    /// Human-readable capability badges for Gear Inventory and Catalog views.
    public var summaryBadges: [String] {
        var badges: [String] = []
        if multiLens {
            let stops = formattedOpticalStops.joined(separator: "/")
            badges.append(stops.isEmpty ? "Multi-Lens" : "Multi-Lens (\(stops))")
        } else if opticalStops.count > 1 {
            badges.append("Zoom (\(formattedOpticalStops.joined(separator: "/")))")
        }
        if !digitalZoomStops.isEmpty {
            badges.append("Digital (\(formattedDigitalZoomStops.joined(separator: "/")))")
        }
        if gimbal { badges.append("Gimbal") }
        if livePreview { badges.append("Live Preview") }
        if hevc { badges.append("HEVC") }
        if bleStationCommissioning { badges.append("BLE Wi-Fi Join") }
        if timecodeRead { badges.append("Timecode") }
        if builtInTracking { badges.append("Tracking") }
        return badges
    }
}

/// One data-driven camera model definition from `camera-catalog.json`.
public struct CameraCatalogEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let vendor: String
    public let modelName: String
    public let aliases: [String]
    public let family: CameraFamily
    public let bleModelId: Int?
    public let controlTransport: CameraControlTransport
    public let supportStatus: CameraCatalogSupportStatus
    public let minimumTestedFirmware: String?
    public let latestKnownFirmware: String?
    public let capabilities: CameraCapabilityFlags
    public let notes: String

    public init(
        id: String,
        vendor: String,
        modelName: String,
        aliases: [String] = [],
        family: CameraFamily,
        bleModelId: Int? = nil,
        controlTransport: CameraControlTransport,
        supportStatus: CameraCatalogSupportStatus,
        minimumTestedFirmware: String? = nil,
        latestKnownFirmware: String? = nil,
        capabilities: CameraCapabilityFlags,
        notes: String = ""
    ) {
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.vendor = vendor.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.aliases = aliases
        self.family = family
        self.bleModelId = bleModelId
        self.controlTransport = controlTransport
        self.supportStatus = supportStatus
        self.minimumTestedFirmware = minimumTestedFirmware?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.latestKnownFirmware = latestKnownFirmware?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.capabilities = capabilities
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case vendor
        case modelName
        case aliases
        case family
        case bleModelId
        case controlTransport
        case supportStatus
        case minimumTestedFirmware
        case latestKnownFirmware
        case capabilities
        case notes
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            vendor: try c.decode(String.self, forKey: .vendor),
            modelName: try c.decode(String.self, forKey: .modelName),
            aliases: try c.decodeIfPresent([String].self, forKey: .aliases) ?? [],
            family: try c.decode(CameraFamily.self, forKey: .family),
            bleModelId: try c.decodeIfPresent(Int.self, forKey: .bleModelId),
            controlTransport: try c.decode(CameraControlTransport.self, forKey: .controlTransport),
            supportStatus: try c.decode(CameraCatalogSupportStatus.self, forKey: .supportStatus),
            minimumTestedFirmware: try c.decodeIfPresent(String.self, forKey: .minimumTestedFirmware),
            latestKnownFirmware: try c.decodeIfPresent(String.self, forKey: .latestKnownFirmware),
            capabilities: try c.decode(CameraCapabilityFlags.self, forKey: .capabilities),
            notes: try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        )
    }

    public var displayName: String {
        if modelName.localizedCaseInsensitiveContains(vendor) {
            return modelName
        }
        return "\(vendor) \(modelName)"
    }
}

/// Validation and resource-loading errors for `CameraCatalog`.
public enum CameraCatalogError: Error, Equatable, LocalizedError {
    case missingResource(String)
    case emptyCatalog
    case emptyModelID
    case duplicateModelID(String)

    public var errorDescription: String? {
        switch self {
        case .missingResource(let name):
            "Bundled camera catalog resource '\(name)' was not found."
        case .emptyCatalog:
            "Camera catalog must contain at least one model entry."
        case .emptyModelID:
            "Camera catalog entry has an empty model identifier."
        case .duplicateModelID(let id):
            "Camera catalog contains a duplicate model identifier '\(id)'."
        }
    }
}

/// Bundled data-driven catalog of known camera models, control transports, capability flags, and
/// minimum tested firmware baselines.
public struct CameraCatalog: Equatable, Sendable {
    public static let resourceName = "camera-catalog"
    public static let resourceExtension = "json"

    public let schemaVersion: Int
    public let catalogDate: String
    public let models: [CameraCatalogEntry]

    private let modelsByNormalizedID: [String: CameraCatalogEntry]
    private let modelsByBLEID: [Int: CameraCatalogEntry]

    private struct WirePayload: Codable {
        let schemaVersion: Int?
        let catalogDate: String
        let models: [CameraCatalogEntry]
    }

    public init(
        schemaVersion: Int = 1,
        catalogDate: String,
        models: [CameraCatalogEntry]
    ) throws {
        guard !models.isEmpty else {
            throw CameraCatalogError.emptyCatalog
        }
        var byID: [String: CameraCatalogEntry] = [:]
        var byBLE: [Int: CameraCatalogEntry] = [:]
        for entry in models {
            let trimmedID = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else {
                throw CameraCatalogError.emptyModelID
            }
            let normalizedID = trimmedID.lowercased()
            if byID[normalizedID] != nil {
                throw CameraCatalogError.duplicateModelID(trimmedID)
            }
            byID[normalizedID] = entry
            if let bleModelId = entry.bleModelId, byBLE[bleModelId] == nil {
                byBLE[bleModelId] = entry
            }
        }
        self.schemaVersion = schemaVersion
        self.catalogDate = catalogDate.trimmingCharacters(in: .whitespacesAndNewlines)
        self.models = models
        self.modelsByNormalizedID = byID
        self.modelsByBLEID = byBLE
    }

    /// Decodes and validates a `camera-catalog.json` payload, rejecting empty or duplicate model IDs.
    public static func decode(from data: Data) throws -> CameraCatalog {
        let payload = try JSONDecoder().decode(WirePayload.self, from: data)
        return try CameraCatalog(
            schemaVersion: payload.schemaVersion ?? 1,
            catalogDate: payload.catalogDate,
            models: payload.models
        )
    }

    /// Loads and validates `camera-catalog.json` from `bundle` (defaults to `StageCamKit`'s resource bundle).
    public static func loadFromBundle(_ bundle: Bundle? = nil) throws -> CameraCatalog {
        let resolvedBundle = bundle ?? .module
        guard let url = resolvedBundle.url(forResource: resourceName, withExtension: resourceExtension) else {
            throw CameraCatalogError.missingResource("\(resourceName).\(resourceExtension)")
        }
        let data = try Data(contentsOf: url)
        return try decode(from: data)
    }

    /// Deterministic bundled camera catalog. Decodes `camera-catalog.json` from `StageCamKit`'s
    /// resource bundle and falls back safely to `compiledFallback` if the resource cannot be read at runtime.
    public static let bundled: CameraCatalog = {
        if let decoded = try? loadFromBundle() {
            return decoded
        }
        return compiledFallback
    }()

    /// Looks up a catalog model by its canonical `id` (case-insensitive).
    public func model(id: String) -> CameraCatalogEntry? {
        modelsByNormalizedID[id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// Matches a camera by BLE model ID first, then canonical ID / model name / alias,
    /// optionally using `family` as a tie-breaker.
    public func match(
        modelName: String,
        bleModelId: Int? = nil,
        family: CameraFamily? = nil
    ) -> CameraCatalogEntry? {
        if let bleModelId, let hit = modelsByBLEID[bleModelId] {
            return hit
        }
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exactID = model(id: trimmed) {
            return exactID
        }
        let normalizedTarget = Self.normalizeKey(trimmed)
        guard !normalizedTarget.isEmpty else { return nil }

        let exactMatches = models.filter { entry in
            Self.normalizeKey(entry.id) == normalizedTarget
                || Self.normalizeKey(entry.modelName) == normalizedTarget
                || Self.normalizeKey(entry.displayName) == normalizedTarget
                || entry.aliases.contains(where: { Self.normalizeKey($0) == normalizedTarget })
        }
        if let family, let familyHit = exactMatches.first(where: { $0.family == family }) {
            return familyHit
        }
        if let first = exactMatches.first {
            return first
        }
        return nil
    }

    /// Builds a `FirmwareCatalog` from entries declaring `latestKnownFirmware`.
    public func firmwareCatalog() -> FirmwareCatalog {
        var latestByModel: [String: String] = [:]
        for entry in models {
            guard let latest = entry.latestKnownFirmware, !latest.isEmpty else { continue }
            latestByModel[entry.modelName] = latest
            latestByModel[entry.displayName] = latest
            latestByModel[entry.id] = latest
            for alias in entry.aliases {
                latestByModel[alias] = latest
            }
        }
        return FirmwareCatalog(latestByNormalizedModel: latestByModel, catalogDate: catalogDate)
    }

    /// Produces a stable slug for unlisted models not present in `camera-catalog.json`.
    public static func fallbackModelID(forModelName modelName: String) -> String {
        let lower = modelName.lowercased()
        var slug = ""
        var previousWasDash = false
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                slug.unicodeScalars.append(scalar)
                previousWasDash = false
            } else if !previousWasDash && !slug.isEmpty {
                slug.append("-")
                previousWasDash = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "unknown-camera" : "custom-\(slug)"
    }

    private static func normalizeKey(_ raw: String) -> String {
        raw.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Compiled fallback matching `Resources/camera-catalog.json` so release/test runtimes never crash.
    public static let compiledFallback: CameraCatalog = {
        let entries: [CameraCatalogEntry] = [
            CameraCatalogEntry(
                id: "dji-osmo-pocket-4-pro",
                vendor: "DJI",
                modelName: "Osmo Pocket 4 Pro",
                aliases: ["Pocket 4 Pro", "Pocket 4P", "OsmoPocket4P", "OsmoPocket4Pro"],
                family: .djiStation,
                bleModelId: 0x0022,
                controlTransport: .wifiStation,
                supportStatus: .supported,
                minimumTestedFirmware: "01.02.1149",
                latestKnownFirmware: "01.02.1149",
                capabilities: CameraCapabilityFlags(
                    multiLens: true,
                    opticalStops: [1.0, 3.0],
                    digitalZoomStops: [6.0, 12.0, 18.0],
                    gimbal: true,
                    livePreview: true,
                    hevc: true,
                    bleStationCommissioning: true,
                    timecodeRead: true,
                    builtInTracking: true
                ),
                notes: "Primary reference gimbal camera over 5 GHz station Wi-Fi via OpenCine."
            ),
            CameraCatalogEntry(
                id: "dji-osmo-pocket-4",
                vendor: "DJI",
                modelName: "Osmo Pocket 4",
                aliases: ["Pocket 4", "OsmoPocket4"],
                family: .djiStation,
                bleModelId: 0x0021,
                controlTransport: .wifiStation,
                supportStatus: .supported,
                minimumTestedFirmware: nil,
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    digitalZoomStops: [2.0, 4.0],
                    gimbal: true,
                    livePreview: true,
                    hevc: true,
                    bleStationCommissioning: true,
                    timecodeRead: true,
                    builtInTracking: true
                ),
                notes: "Single-lens 3-axis gimbal camera over 5 GHz station Wi-Fi via OpenCine with 1x optical and 2x/4x digital zoom."
            ),
            CameraCatalogEntry(
                id: "dji-osmo-pocket-3",
                vendor: "DJI",
                modelName: "Osmo Pocket 3",
                aliases: ["Pocket 3", "OsmoPocket3"],
                family: .djiStation,
                bleModelId: 0x0020,
                controlTransport: .wifiStation,
                supportStatus: .supported,
                minimumTestedFirmware: "01.06.10.04",
                latestKnownFirmware: "01.06.10.04",
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    digitalZoomStops: [2.0, 4.0],
                    gimbal: true,
                    livePreview: true,
                    hevc: true,
                    bleStationCommissioning: true,
                    timecodeRead: true,
                    builtInTracking: true
                ),
                notes: "3-axis gimbal camera over 5 GHz station Wi-Fi via OpenCine."
            ),
            CameraCatalogEntry(
                id: "dji-osmo-nano",
                vendor: "DJI",
                modelName: "Osmo Nano",
                aliases: ["Nano", "OsmoNano"],
                family: .djiStation,
                bleModelId: 0x0019,
                controlTransport: .wifiStation,
                supportStatus: .supported,
                minimumTestedFirmware: "01.01.27.51",
                latestKnownFirmware: "01.01.27.51",
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    gimbal: false,
                    livePreview: true,
                    hevc: true,
                    bleStationCommissioning: true,
                    timecodeRead: false,
                    builtInTracking: false
                ),
                notes: "Compact action/overhead camera over 5 GHz station Wi-Fi (channels 149-165)."
            ),
            CameraCatalogEntry(
                id: "dji-osmo-action-6",
                vendor: "DJI",
                modelName: "Osmo Action 6",
                aliases: ["Action 6", "OsmoAction6"],
                family: .djiStation,
                bleModelId: 0x0018,
                controlTransport: .wifiStation,
                supportStatus: .supported,
                minimumTestedFirmware: "01.06.01.37",
                latestKnownFirmware: "01.06.01.37",
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    gimbal: false,
                    livePreview: true,
                    hevc: true,
                    bleStationCommissioning: true,
                    timecodeRead: true,
                    builtInTracking: false
                ),
                notes: "Fixed-lens action camera over 5 GHz station Wi-Fi via OpenCine."
            ),
            CameraCatalogEntry(
                id: "insta360-go-3s",
                vendor: "Insta360",
                modelName: "Insta360 GO 3S",
                aliases: ["GO 3S", "GO3S"],
                family: .insta360GPSRemote,
                bleModelId: nil,
                controlTransport: .bleGPSRemote,
                supportStatus: .experimental,
                minimumTestedFirmware: nil,
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    gimbal: false,
                    livePreview: false,
                    hevc: true,
                    bleStationCommissioning: false,
                    timecodeRead: false,
                    builtInTracking: false
                ),
                notes: "Controlled over Bluetooth LE via Insta360 CE80 GPS Remote peripheral emulation."
            ),
            CameraCatalogEntry(
                id: "insta360-x3",
                vendor: "Insta360",
                modelName: "Insta360 X3",
                aliases: ["X3", "ONE X3", "Insta360 ONE X3"],
                family: .insta360GPSRemote,
                bleModelId: nil,
                controlTransport: .bleGPSRemote,
                supportStatus: .experimental,
                minimumTestedFirmware: nil,
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    gimbal: false,
                    livePreview: false,
                    hevc: true,
                    bleStationCommissioning: false,
                    timecodeRead: false,
                    builtInTracking: false
                ),
                notes: "Controlled over Bluetooth LE via Insta360 CE80 GPS Remote peripheral emulation."
            ),
            CameraCatalogEntry(
                id: "insta360-x4",
                vendor: "Insta360",
                modelName: "Insta360 X4",
                aliases: ["X4"],
                family: .insta360GPSRemote,
                bleModelId: nil,
                controlTransport: .bleGPSRemote,
                supportStatus: .experimental,
                minimumTestedFirmware: nil,
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    gimbal: false,
                    livePreview: false,
                    hevc: true,
                    bleStationCommissioning: false,
                    timecodeRead: false,
                    builtInTracking: false
                ),
                notes: "Controlled over Bluetooth LE via Insta360 CE80 GPS Remote peripheral emulation."
            ),
            CameraCatalogEntry(
                id: "insta360-x5",
                vendor: "Insta360",
                modelName: "Insta360 X5",
                aliases: ["X5"],
                family: .insta360GPSRemote,
                bleModelId: nil,
                controlTransport: .bleGPSRemote,
                supportStatus: .experimental,
                minimumTestedFirmware: nil,
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    gimbal: false,
                    livePreview: false,
                    hevc: true,
                    bleStationCommissioning: false,
                    timecodeRead: false,
                    builtInTracking: false
                ),
                notes: "Controlled over Bluetooth LE via Insta360 CE80 GPS Remote peripheral emulation."
            ),
            CameraCatalogEntry(
                id: "insta360-x6",
                vendor: "Insta360",
                modelName: "Insta360 X6",
                aliases: ["X6"],
                family: .insta360GPSRemote,
                bleModelId: nil,
                controlTransport: .bleGPSRemote,
                supportStatus: .experimental,
                minimumTestedFirmware: nil,
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    gimbal: false,
                    livePreview: false,
                    hevc: true,
                    bleStationCommissioning: false,
                    timecodeRead: false,
                    builtInTracking: false
                ),
                notes: "Controlled over Bluetooth LE via Insta360 CE80 GPS Remote peripheral emulation."
            ),
            CameraCatalogEntry(
                id: "insta360-luna-ultra",
                vendor: "Insta360",
                modelName: "Insta360 Luna Ultra",
                aliases: ["Luna Ultra"],
                family: .insta360Luna,
                bleModelId: nil,
                controlTransport: .wifiStation,
                supportStatus: .experimental,
                minimumTestedFirmware: nil,
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: true,
                    opticalStops: [1.0, 3.0],
                    gimbal: true,
                    livePreview: true,
                    hevc: true,
                    bleStationCommissioning: true,
                    timecodeRead: false,
                    builtInTracking: true
                ),
                notes: "Controlled via pinned OpenCine Insta360Apple (BE80 + TCP 6666 + 30 s keepalive)."
            ),
            CameraCatalogEntry(
                id: "insta360-luna-pro",
                vendor: "Insta360",
                modelName: "Insta360 Luna Pro",
                aliases: ["Luna Pro"],
                family: .insta360Luna,
                bleModelId: nil,
                controlTransport: .wifiStation,
                supportStatus: .experimental,
                minimumTestedFirmware: nil,
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: false,
                    opticalStops: [1.0],
                    gimbal: true,
                    livePreview: true,
                    hevc: true,
                    bleStationCommissioning: true,
                    timecodeRead: false,
                    builtInTracking: true
                ),
                notes: "Controlled via pinned OpenCine Insta360Apple (BE80 + TCP 6666 + 30 s keepalive)."
            ),
            CameraCatalogEntry(
                id: "apple-iphone-camera-node",
                vendor: "Apple",
                modelName: "iPhone Camera Node",
                aliases: ["iPhone", "iPhone Camera", "iPhone 18 Pro Max", "iPhone Pro"],
                family: .iPhoneCamera,
                bleModelId: nil,
                controlTransport: .lanPeer,
                supportStatus: .planned,
                minimumTestedFirmware: "26.0",
                latestKnownFirmware: nil,
                capabilities: CameraCapabilityFlags(
                    multiLens: true,
                    opticalStops: [0.5, 1.0, 2.0, 4.0],
                    gimbal: false,
                    livePreview: true,
                    hevc: true,
                    bleStationCommissioning: false,
                    timecodeRead: true,
                    builtInTracking: false
                ),
                notes: "StageCam running on an iPhone (iOS 26+) in camera mode over the local show Wi-Fi network."
            ),
        ]
        // Verified statically unique IDs; safe fallback construction.
        return try! CameraCatalog(schemaVersion: 1, catalogDate: "2026-12-21", models: entries)
    }()
}
