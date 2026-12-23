import Foundation

/// Loader for full license and upstream attribution texts bundled into `StageCamKit`.
public enum BundledLicenses {
    public static let stageCamLicenseResource = "STAGECAM-LICENSE"
    public static let openCineLicenseResource = "OPENCINE-LICENSE"
    public static let openCineNoticeResource = "OPENCINE-NOTICE"
    public static let ckcpLicenseResource = "CKCP-LICENSE"

    /// Loads a UTF-8 `.txt` resource directly from `bundle` (defaults to `StageCamKit`'s resource bundle).
    public static func loadResource(named name: String, bundle: Bundle? = nil) -> String? {
        let resolvedBundle = bundle ?? .module
        guard let url = resolvedBundle.url(forResource: name, withExtension: "txt"),
              let raw = try? String(contentsOf: url, encoding: .utf8)
        else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static let stageCamMITLicense: String =
        loadResource(named: stageCamLicenseResource) ?? stageCamMITFallback

    public static let openCineApacheLicense: String =
        loadResource(named: openCineLicenseResource) ?? openCineApacheFallback

    public static let openCineNotice: String =
        loadResource(named: openCineNoticeResource) ?? openCineNoticeFallback

    public static let ckcpMITLicense: String =
        loadResource(named: ckcpLicenseResource) ?? ckcpMITFallback

    private static let stageCamMITFallback = """
    MIT License

    Copyright (c) 2026 Littledog Industries

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
    """

    private static let openCineApacheFallback = """
    Apache License, Version 2.0 (January 2004)
    http://www.apache.org/licenses/LICENSE-2.0
    Copyright 2026 Erik Sutton and OpenCine contributors
    """

    private static let openCineNoticeFallback = """
    OpenCine
    Copyright 2026 Erik Sutton and OpenCine contributors
    Licensed under the Apache License, Version 2.0.
    """

    private static let ckcpMITFallback = """
    MIT License
    Copyright (c) 2017 Lin Wei (skywind3000 at gmail.com)
    """
}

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
    public let licenseText: String
    public let noticeText: String?

    public init(
        id: String,
        name: String,
        license: String,
        copyright: String,
        revision: String?,
        linkedModules: [String],
        repositoryURL: URL,
        notes: String,
        licenseText: String = "",
        noticeText: String? = nil
    ) {
        self.id = id
        self.name = name
        self.license = license
        self.copyright = copyright
        self.revision = revision
        self.linkedModules = linkedModules
        self.repositoryURL = repositoryURL
        self.notes = notes
        self.licenseText = licenseText
        self.noticeText = noticeText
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
    public static let defaultPrivacyPolicyURL = URL(string: "https://github.com/littledog-inds/stagecam/blob/main/PRIVACY.md")!

    public let appName: String
    public let tagline: String
    public let marketingVersion: String
    public let buildNumber: String
    public let bundleIdentifier: String
    public let openCineRevision: String
    public let openCineShortRevision: String
    public let firmwareCatalogDate: String
    public let buildMetadata: AppBuildMetadata?
    public let licenseName: String
    public let stageCamLicenseText: String
    public let repositoryURL: URL
    public let privacyPolicyURL: URL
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
        buildMetadata: AppBuildMetadata? = nil,
        licenseName: String = "MIT License",
        stageCamLicenseText: String = BundledLicenses.stageCamMITLicense,
        repositoryURL: URL = URL(string: "https://github.com/littledog-inds/stagecam")!,
        privacyPolicyURL: URL = StageCamAboutInfo.defaultPrivacyPolicyURL,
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
        self.buildMetadata = buildMetadata
        self.licenseName = licenseName
        self.stageCamLicenseText = stageCamLicenseText
        self.repositoryURL = repositoryURL
        self.privacyPolicyURL = privacyPolicyURL
        self.thirdPartyNotices = thirdPartyNotices
        self.safetyGuarantees = safetyGuarantees
        self.trademarkNotice = trademarkNotice
    }

    /// Reads version, build, bundle identifier, and embedded build metadata from `bundle`
    /// (defaults to `Bundle.main`).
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
            firmwareCatalogDate: firmwareCatalogDate,
            buildMetadata: AppBuildMetadata.load(from: bundle)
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
        ]
        if let meta = buildMetadata {
            if let fullSHA = meta.validatedFullCommitSHA {
                lines.append("Commit: \(meta.shortCommitDisplay) (\(fullSHA))")
            } else {
                lines.append("Commit: \(meta.shortCommitDisplay)")
            }
            lines.append("Branch: \(meta.diagnosticBranchDisplay)")
            if meta.isGitHubActions, let workflow = meta.validatedWorkflow {
                lines.append("Build Source: \(meta.buildSourceDisplay) (\(workflow))")
            } else {
                lines.append("Build Source: \(meta.buildSourceDisplay)")
            }
            lines.append("Built: \(meta.formattedBuildDate)")
            if let commitURL = meta.commitURL {
                lines.append("Commit URL: \(commitURL.absoluteString)")
            }
            if let runURL = meta.workflowRunURL {
                lines.append("Workflow Run: \(runURL.absoluteString)")
            }
        }
        lines.append("OpenCine: \(openCineShortRevision) (\(openCineRevision))")
        lines.append("Firmware Catalog: \(firmwareCatalogDate)")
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
                "Insta360Protocol",
                "Insta360Apple",
                "CKcp",
            ],
            repositoryURL: URL(string: "https://github.com/erik-sutton95/OpenCine")!,
            notes: "Provides the pinned DJI station-mode driver, Insta360 Luna station/preview adapter, multicam orchestration primitives, and media utilities.",
            licenseText: BundledLicenses.openCineApacheLicense,
            noticeText: BundledLicenses.openCineNotice
        ),
        ThirdPartyNotice(
            id: "ckcp",
            name: "KCP (ikcp via OpenCine CKcp)",
            license: "MIT License",
            copyright: "Copyright (c) 2017 Lin Wei (skywind3000)",
            revision: nil,
            linkedModules: ["CKcp"],
            repositoryURL: URL(string: "https://github.com/skywind3000/kcp")!,
            notes: "Fast and reliable ARQ protocol statically linked transitively via OpenCine Insta360Apple.",
            licenseText: BundledLicenses.ckcpMITLicense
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
