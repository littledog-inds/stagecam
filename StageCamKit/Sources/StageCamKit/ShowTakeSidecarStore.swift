import Foundation

/// Persistence contract for per-take sidecars (`show-take.json`, optional `track.gpx`, `take.fcpxml`).
public protocol ShowTakeSidecarPersistence: Sendable {
    func save(_ take: ShowTakeSidecar) throws -> URL
    func saveManifestOnly(_ take: ShowTakeSidecar) throws -> URL
    func loadAll() throws -> [ShowTakeSidecar]
    func exportURLs(for take: ShowTakeSidecar) -> [URL]
    func delete(_ take: ShowTakeSidecar) throws
}

public extension ShowTakeSidecarPersistence {
    @discardableResult
    func saveManifestOnly(_ take: ShowTakeSidecar) throws -> URL {
        try save(take)
    }
}

/// File-backed atomic store under `Library/Application Support/StageCam/Takes/`.
public final class FileShowTakeSidecarStore: ShowTakeSidecarPersistence, @unchecked Sendable {
    public let baseDirectory: URL
    private let backgroundTaskDriver: any BackgroundTaskDriver

    public init(
        baseDirectory: URL = FileShowTakeSidecarStore.defaultDirectory(),
        backgroundTaskDriver: any BackgroundTaskDriver = SystemBackgroundTaskDriver.shared
    ) {
        self.baseDirectory = baseDirectory
        self.backgroundTaskDriver = backgroundTaskDriver
    }

    public static func defaultDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("StageCam/Takes", isDirectory: true)
    }

    public func takeDirectory(for take: ShowTakeSidecar) -> URL {
        baseDirectory.appendingPathComponent(take.folderName, isDirectory: true)
    }

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(ShowTakeISO8601Codec.formatFractional(date))
        }
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            if let date = ShowTakeISO8601Codec.parse(str) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(str)")
        }
        return decoder
    }

    /// Persists ONLY durable `show-take.json` atomically during live cue/cut logging, deferring
    /// `take.fcpxml` and `track.gpx` rendering until take finalization or explicit export.
    /// Removes any previously rendered derived files so stale exports (including stale `track.gpx`)
    /// can never be served alongside a newer manifest.
    @discardableResult
    public func saveManifestOnly(_ take: ShowTakeSidecar) throws -> URL {
        let sanitized = take.sanitizedForPrivacy()
        let bgTask = BackgroundTaskAssertion.begin(
            name: "StageCam.SidecarManifest.\(sanitized.folderName)",
            driver: backgroundTaskDriver
        )
        defer { bgTask.end() }

        let fm = FileManager.default
        let dir = takeDirectory(for: sanitized)
        try StorageProtection.ensureDirectory(at: baseDirectory, excludeFromBackup: false, protect: true)
        try StorageProtection.ensureDirectory(at: dir, excludeFromBackup: false, protect: true)

        let encoder = Self.makeJSONEncoder()
        let jsonURL = dir.appendingPathComponent("show-take.json")
        try StorageProtection.writeProtectedAtomically(try encoder.encode(sanitized), to: jsonURL)

        // Invalidate previously rendered derived files so `exportURLs(for:)` rebuilds them fresh
        // from the latest `show-take.json`. Fail closed if a stale `track.gpx` cannot be removed
        // after GPS opt-out.
        let gpxURL = dir.appendingPathComponent("track.gpx")
        if fm.fileExists(atPath: gpxURL.path) {
            if !sanitized.locationTaggingEnabled {
                try fm.removeItem(at: gpxURL)
            } else {
                try? fm.removeItem(at: gpxURL)
            }
        }
        let fcpxmlURL = dir.appendingPathComponent("take.fcpxml")
        if fm.fileExists(atPath: fcpxmlURL.path) {
            try? fm.removeItem(at: fcpxmlURL)
        }

        try? StorageProtection.applyFileProtection(at: dir)
        return jsonURL
    }

    @discardableResult
    public func save(_ take: ShowTakeSidecar) throws -> URL {
        // Re-enforce privacy invariant before writing to disk.
        let sanitized = take.sanitizedForPrivacy()
        let bgTask = BackgroundTaskAssertion.begin(
            name: "StageCam.SidecarWrite.\(sanitized.folderName)",
            driver: backgroundTaskDriver
        )
        defer { bgTask.end() }

        let fm = FileManager.default
        let dir = takeDirectory(for: sanitized)
        try StorageProtection.ensureDirectory(at: baseDirectory, excludeFromBackup: false, protect: true)

        // Stage JSON, optional GPX, and FCPXML into a hidden sibling directory first, then
        // atomically swap/move into place so partial writes never leave mismatched or stale
        // GPS files alongside an updated manifest.
        let stagingDir = baseDirectory.appendingPathComponent(
            ".staging-\(sanitized.folderName)-\(UUID().uuidString)",
            isDirectory: true
        )
        try StorageProtection.ensureDirectory(at: stagingDir, excludeFromBackup: false, protect: true)
        defer {
            if fm.fileExists(atPath: stagingDir.path) {
                try? fm.removeItem(at: stagingDir)
            }
        }

        let encoder = Self.makeJSONEncoder()
        let stagedJSONURL = stagingDir.appendingPathComponent("show-take.json")
        try StorageProtection.writeProtectedAtomically(try encoder.encode(sanitized), to: stagedJSONURL)

        if let gpx = GPXTrackExporter.render(sanitized) {
            let stagedGPXURL = stagingDir.appendingPathComponent("track.gpx")
            try StorageProtection.writeProtectedAtomically(Data(gpx.utf8), to: stagedGPXURL)
        }

        let stagedFCPXMLURL = stagingDir.appendingPathComponent("take.fcpxml")
        let fcpxml = FCPXMLTakeExporter.render(
            sanitized,
            frameRate: FCPXMLTakeExporter.resolvedFrameRate(for: sanitized)
        )
        try StorageProtection.writeProtectedAtomically(Data(fcpxml.utf8), to: stagedFCPXMLURL)

        if fm.fileExists(atPath: dir.path) {
            _ = try fm.replaceItemAt(dir, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: dir)
        }
        try? StorageProtection.applyFileProtection(at: dir)

        return dir.appendingPathComponent("show-take.json")
    }

    public func loadAll() throws -> [ShowTakeSidecar] {
        guard FileManager.default.fileExists(atPath: baseDirectory.path) else { return [] }
        let dirs = try FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        let decoder = Self.makeJSONDecoder()
        var takes: [ShowTakeSidecar] = []
        for dir in dirs {
            let jsonURL = dir.appendingPathComponent("show-take.json")
            guard FileManager.default.fileExists(atPath: jsonURL.path),
                  let data = try? Data(contentsOf: jsonURL),
                  let take = try? decoder.decode(ShowTakeSidecar.self, from: data)
            else { continue }
            takes.append(take)
        }
        return takes.sorted { $0.startedAtUTC > $1.startedAtUTC }
    }

    /// Rebuilds missing `take.fcpxml` and opt-in `track.gpx` from the durable on-disk `show-take.json`
    /// (for example on explicit mid-take export or after an unclean crash during live recording).
    public func rebuildDerivedExportsIfNeeded(for take: ShowTakeSidecar) throws {
        let fm = FileManager.default
        let dir = takeDirectory(for: take)
        let jsonURL = dir.appendingPathComponent("show-take.json")
        guard fm.fileExists(atPath: jsonURL.path) else { return }

        let fcpxmlURL = dir.appendingPathComponent("take.fcpxml")
        let gpxURL = dir.appendingPathComponent("track.gpx")
        let needsFCPXML = !fm.fileExists(atPath: fcpxmlURL.path)
        let mightNeedGPX = take.locationTaggingEnabled
            && (take.startLocation != nil || !take.locationTrack.isEmpty)
            && !fm.fileExists(atPath: gpxURL.path)

        guard needsFCPXML || mightNeedGPX else { return }

        // Always source rebuilt exports from durable on-disk `show-take.json` AND intersect GPS
        // consent with the caller's `take.locationTaggingEnabled` so a stale snapshot never
        // recreates `track.gpx` after GPS opt-out.
        let data = try Data(contentsOf: jsonURL)
        let diskTake = try Self.makeJSONDecoder().decode(ShowTakeSidecar.self, from: data)
        let sanitized = diskTake.sanitizedForPrivacy(
            locationTaggingEnabled: diskTake.locationTaggingEnabled && take.locationTaggingEnabled
        )

        if needsFCPXML {
            let fcpxml = FCPXMLTakeExporter.render(
                sanitized,
                frameRate: FCPXMLTakeExporter.resolvedFrameRate(for: sanitized)
            )
            try StorageProtection.writeProtectedAtomically(Data(fcpxml.utf8), to: fcpxmlURL)
        }
        if mightNeedGPX, let gpx = GPXTrackExporter.render(sanitized) {
            try StorageProtection.writeProtectedAtomically(Data(gpx.utf8), to: gpxURL)
        }
    }

    public func exportURLs(for take: ShowTakeSidecar) -> [URL] {
        try? rebuildDerivedExportsIfNeeded(for: take)
        let dir = takeDirectory(for: take)
        var candidates = [
            dir.appendingPathComponent("show-take.json"),
            dir.appendingPathComponent("take.fcpxml"),
        ]
        // Never export a stale track.gpx if location tagging is disabled on this take.
        if take.locationTaggingEnabled {
            candidates.insert(dir.appendingPathComponent("track.gpx"), at: 1)
        }
        return candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    public func delete(_ take: ShowTakeSidecar) throws {
        let dir = takeDirectory(for: take)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }
}

/// In-memory sidecar store for deterministic unit testing.
public final class InMemoryShowTakeSidecarStore: ShowTakeSidecarPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: ShowTakeSidecar] = [:]

    public init() {}

    @discardableResult
    public func save(_ take: ShowTakeSidecar) throws -> URL {
        let sanitized = take.sanitizedForPrivacy()
        lock.withLock { storage[sanitized.id] = sanitized }
        return URL(fileURLWithPath: "/memory/\(sanitized.folderName)/show-take.json")
    }

    public func loadAll() throws -> [ShowTakeSidecar] {
        lock.withLock { storage.values.sorted { $0.startedAtUTC > $1.startedAtUTC } }
    }

    public func exportURLs(for take: ShowTakeSidecar) -> [URL] { [] }

    public func delete(_ take: ShowTakeSidecar) throws {
        _ = lock.withLock { storage.removeValue(forKey: take.id) }
    }
}

/// Per-clip timing context passed during lossless QuickTime tagging so split files from a long
