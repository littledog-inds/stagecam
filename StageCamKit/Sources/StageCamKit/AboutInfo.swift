import Foundation

/// Attribution entry for an open-source library linked into StageCam.
public struct ThirdPartyNotice: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let license: String
    public let copyright: String
    public let revision: String?
    public let linkedModules: [String]
    public let repositoryURL: URL
    public let notes: String

    public init(
        id: String,
        name: String,
        license: String,
        copyright: String,
        revision: String?,
        linkedModules: [String],
        repositoryURL: URL,
        notes: String
    ) {
        self.id = id
        self.name = name
        self.license = license
        self.copyright = copyright
        self.revision = revision
        self.linkedModules = linkedModules
        self.repositoryURL = repositoryURL
        self.notes = notes
    }
}

/// One core StageCam recording safety or privacy guarantee displayed in About.
public struct SafetyGuarantee: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let detail: String
    public let systemImage: String

    public init(id: String, title: String, detail: String, systemImage: String) {
        self.id = id
        self.title = title
        self.detail = detail
        self.systemImage = systemImage
    }
}

/// Brand-neutral, secret-free metadata presented in the About StageCam screen.
public struct StageCamAboutInfo: Sendable, Equatable {
    public let appName: String
    public let tagline: String
    public let marketingVersion: String
    public let buildNumber: String
    public let bundleIdentifier: String
    public let openCineRevision: String
    public let openCineShortRevision: String
    public let firmwareCatalogDate: String
    public let licenseName: String
    public let repositoryURL: URL
    public let thirdPartyNotices: [ThirdPartyNotice]
    public let safetyGuarantees: [SafetyGuarantee]
    public let trademarkNotice: String

    public init(
        appName: String = "StageCam",
        tagline: String = "Multi-vendor, multi-camera live controller",
        marketingVersion: String,
        buildNumber: String,
        bundleIdentifier: String,
        openCineRevision: String = OpenCinePin.revision,
        openCineShortRevision: String = OpenCinePin.shortRevision,
        firmwareCatalogDate: String,
        licenseName: String = "MIT License",
        repositoryURL: URL = URL(string: "https://github.com/littledog-inds/stagecam")!,
        thirdPartyNotices: [ThirdPartyNotice] = StageCamAboutInfo.defaultThirdPartyNotices,
        safetyGuarantees: [SafetyGuarantee] = StageCamAboutInfo.defaultSafetyGuarantees,
        trademarkNotice: String = StageCamAboutInfo.defaultTrademarkNotice
    ) {
        let trimmedVersion = marketingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBuild = buildNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBundle = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        self.appName = appName
        self.tagline = tagline
        self.marketingVersion = trimmedVersion.isEmpty ? "0.1.0" : trimmedVersion
        self.buildNumber = trimmedBuild.isEmpty ? "1" : trimmedBuild
        self.bundleIdentifier = trimmedBundle.isEmpty ? "com.littledoginds.stagecam" : trimmedBundle
        self.openCineRevision = openCineRevision
        self.openCineShortRevision = openCineShortRevision
        self.firmwareCatalogDate = firmwareCatalogDate
        self.licenseName = licenseName
        self.repositoryURL = repositoryURL
        self.thirdPartyNotices = thirdPartyNotices
        self.safetyGuarantees = safetyGuarantees
        self.trademarkNotice = trademarkNotice
    }

    /// Reads version, build, and bundle identifier from `bundle` (defaults to `Bundle.main`).
    public static func current(
        bundle: Bundle = .main,
        firmwareCatalogDate: String
    ) -> StageCamAboutInfo {
        let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.0"
        let build = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        let bundleID = bundle.bundleIdentifier ?? "com.littledoginds.stagecam"
        return StageCamAboutInfo(
            marketingVersion: version,
            buildNumber: build,
            bundleIdentifier: bundleID,
            firmwareCatalogDate: firmwareCatalogDate
        )
    }

    /// Compact version label for headers and Preferences rows, e.g. `v0.1.0 (1)`.
    public var versionDisplay: String {
        "v\(marketingVersion) (\(buildNumber))"
    }

    /// Secret-free diagnostic snippet suitable for copying into bug reports.
    /// Never includes Wi-Fi credentials, IP addresses, camera serials, or GPS coordinates.
    public func diagnosticSummary(deviceModel: String, osVersion: String) -> String {
        let cleanModel = deviceModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOS = osVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = [
            "\(appName) \(versionDisplay)",
            "Bundle: \(bundleIdentifier)",
            "OpenCine: \(openCineShortRevision) (\(openCineRevision))",
            "Firmware Catalog: \(firmwareCatalogDate)",
        ]
        if !cleanModel.isEmpty || !cleanOS.isEmpty {
            let platform = [cleanModel, cleanOS].filter { !$0.isEmpty }.joined(separator: " · ")
            lines.append("Device: \(platform)")
        }
        return lines.joined(separator: "\n")
    }

    public static let defaultThirdPartyNotices: [ThirdPartyNotice] = [
        ThirdPartyNotice(
            id: "opencine",
            name: "OpenCine",
            license: "Apache License 2.0",
            copyright: "Copyright 2026 Erik Sutton and OpenCine contributors",
            revision: OpenCinePin.revision,
            linkedModules: [
                "OpenCineCore",
                "OpenCineMedia",
                "OpenCineCameraVocabulary",
                "OpenCineMulticam",
                "OpenCineDJI",
                "OpenCineDJIApple",
                "OpenCineMotion",
            ],
            repositoryURL: URL(string: "https://github.com/erik-sutton95/OpenCine")!,
            notes: "Provides the pinned DJI station-mode driver, multicam orchestration primitives, and media utilities."
        ),
    ]

    public static let defaultSafetyGuarantees: [SafetyGuarantee] = [
        SafetyGuarantee(
            id: "disconnect-never-stops",
            title: "Never stop on disconnect",
            detail: "Wi-Fi drops, thermal throttling, app backgrounding, or crashes leave rolling cameras recording locally to their cards.",
            systemImage: "shield.checkered"
        ),
        SafetyGuarantee(
            id: "unknown-stays-unknown",
            title: "Unknown state stays unknown",
            detail: "Lost telemetry is flagged as unknown rather than guessing idle or recording.",
            systemImage: "questionmark.circle"
        ),
        SafetyGuarantee(
            id: "separate-transport",
            title: "Separate Start and Stop",
            detail: "Group controls never toggle, and Stop All binds confirmation to the exact active takes.",
            systemImage: "record.circle"
        ),
        SafetyGuarantee(
            id: "offline-privacy",
            title: "Offline and private by default",
            detail: "Zero analytics or cloud uploads. Show Wi-Fi passwords stay in Keychain and GPS tagging defaults to off.",
            systemImage: "lock.shield"
        ),
    ]

    public static let defaultTrademarkNotice =
        "StageCam is an independent open-source project and is not affiliated with, endorsed by, or sponsored by DJI, Insta360, Zoom, GL.iNet, Samsung, Blackmagic Design, or Apple. All trademarks belong to their respective owners."
}
