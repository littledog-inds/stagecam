import Foundation
import OpenCineDJI
import Testing
@testable import StageCamKit

@Suite("Camera catalog, owned-unit gear inventory, and TestFlight license hygiene")
struct CameraCatalogInventoryTests {
    // MARK: - Bundled Camera Catalog

    @Test("Bundled camera-catalog.json decodes directly from StageCamKit resource bundle and covers all StageCam models")
    func bundledCatalogDecodesFromModule() throws {
        let catalog = try CameraCatalog.loadFromBundle()
        #expect(catalog == CameraCatalog.bundled)
        #expect(catalog.schemaVersion == 1)
        #expect(!catalog.catalogDate.isEmpty)

        let expectedIDs: Set<String> = [
            "dji-osmo-pocket-4-pro",
            "dji-osmo-pocket-3",
            "dji-osmo-nano",
            "dji-osmo-action-6",
            "insta360-go-3s",
            "apple-iphone-camera-node",
        ]
        #expect(expectedIDs.isSubset(of: Set(catalog.models.map(\.id))))

        let p4p = try #require(catalog.model(id: "dji-osmo-pocket-4-pro"))
        #expect(p4p.vendor == "DJI")
        #expect(p4p.bleModelId == 0x0022)
        #expect(p4p.controlTransport == .wifiStation)
        #expect(p4p.capabilities.multiLens == true)
        #expect(p4p.capabilities.opticalStops == [1.0, 3.0])
        #expect(p4p.capabilities.gimbal == true)
        #expect(p4p.capabilities.livePreview == true)
        #expect(p4p.capabilities.hevc == true)
        #expect(p4p.capabilities.bleStationCommissioning == true)
        #expect(p4p.minimumTestedFirmware == "01.02.1149")

        let go3s = try #require(catalog.model(id: "insta360-go-3s"))
        #expect(go3s.vendor == "Insta360")
        #expect(go3s.controlTransport == .bleGPSRemote)
        #expect(go3s.capabilities.livePreview == false)
        #expect(go3s.capabilities.bleStationCommissioning == false)

        let iphone = try #require(catalog.model(id: "apple-iphone-camera-node"))
        #expect(iphone.vendor == "Apple")
        #expect(iphone.controlTransport == .lanPeer)
        #expect(iphone.capabilities.multiLens == true)
        #expect(iphone.capabilities.opticalStops == [0.5, 1.0, 2.0, 4.0])
        #expect(iphone.minimumTestedFirmware == "26.0")

        // FirmwareCatalog.bundled derives cleanly from the bundled catalog.
        let fw = catalog.firmwareCatalog()
        #expect(fw == FirmwareCatalog.bundled)
        #expect(fw.status(forModel: "Osmo Pocket 4 Pro", reportedFirmware: "01.02.1149") == .current(reported: "01.02.1149"))
        #expect(fw.status(forModel: "Osmo Action 6", reportedFirmware: "01.06.00.12") == .downlevel(reported: "01.06.00.12", latest: "01.06.01.37"))
    }

    @Test("Catalog resolves models by BLE ID, canonical name, and aliases")
    func catalogMatching() {
        let catalog = CameraCatalog.bundled
        #expect(catalog.match(modelName: "Unknown", bleModelId: 0x0022)?.id == "dji-osmo-pocket-4-pro")
        #expect(catalog.match(modelName: "Pocket 4P")?.id == "dji-osmo-pocket-4-pro")
        #expect(catalog.match(modelName: "OsmoPocket3")?.id == "dji-osmo-pocket-3")
        #expect(catalog.match(modelName: "GO 3S")?.id == "insta360-go-3s")
        #expect(catalog.match(modelName: "iPhone 18 Pro Max")?.id == "apple-iphone-camera-node")
        #expect(catalog.match(modelName: "Unlisted Vintage Cam") == nil)
    }

    @Test("Catalog decode rejects duplicate model IDs (exact and case-insensitive) and empty IDs")
    func catalogRejectsDuplicateAndEmptyIDs() {
        let duplicateJSON = """
        {
          "schemaVersion": 1,
          "catalogDate": "2026-12-21",
          "models": [
            {
              "id": "dji-osmo-pocket-3",
              "vendor": "DJI",
              "modelName": "Osmo Pocket 3",
              "family": "djiStation",
              "controlTransport": "wifiStation",
              "supportStatus": "supported",
              "capabilities": { "gimbal": true }
            },
            {
              "id": "DJI-OSMO-POCKET-3",
              "vendor": "DJI",
              "modelName": "Osmo Pocket 3 Duplicate",
              "family": "djiStation",
              "controlTransport": "wifiStation",
              "supportStatus": "supported",
              "capabilities": { "gimbal": true }
            }
          ]
        }
        """
        #expect(throws: CameraCatalogError.duplicateModelID("DJI-OSMO-POCKET-3")) {
            _ = try CameraCatalog.decode(from: Data(duplicateJSON.utf8))
        }

        let emptyIDJSON = """
        {
          "schemaVersion": 1,
          "catalogDate": "2026-12-21",
          "models": [
            {
              "id": "   ",
              "vendor": "DJI",
              "modelName": "Blank ID",
              "family": "djiStation",
              "controlTransport": "wifiStation",
              "supportStatus": "experimental",
              "capabilities": {}
            }
          ]
        }
        """
        #expect(throws: CameraCatalogError.emptyModelID) {
            _ = try CameraCatalog.decode(from: Data(emptyIDJSON.utf8))
        }
    }

    // MARK: - Owned-Unit Gear Inventory Persistence & Decoding

    @Test("JSONFileGearInventoryStore performs atomic save and round-trip load")
    func atomicFileRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-gear-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("gear-inventory.json")
        let store = JSONFileGearInventoryStore(fileURL: fileURL)

        // Missing file loads empty inventory cleanly.
        let initial = try store.load()
        #expect(initial == GearInventory())

        let bleID = UUID()
        let verifiedDate = Date(timeIntervalSince1970: 1_797_811_200) // whole seconds for ISO8601 round-trip
        let lastSeenDate = Date(timeIntervalSince1970: 1_797_897_600)
        let unit = OwnedCameraUnit(
            catalogModelID: "dji-osmo-pocket-4-pro",
            modelNameFallback: "Osmo Pocket 4 Pro",
            nickname: "Stage Center P4P",
            serialNumber: "1581F6N824001234",
            macAddress: "60:60:1F:AA:BB:CC",
            bleIdentifier: bleID,
            lastSeenFirmware: "01.02.1149",
            verifiedCapabilities: [
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
                .livePreview: .confirmed,
            ],
            verifiedAt: verifiedDate,
            verifiedFirmware: "01.02.1149",
            notes: "Center balcony tripod + DJI Mic 3 RX",
            lastSeenAt: lastSeenDate
        )

        try store.save(GearInventory(units: [unit]))
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let reloaded = try store.load()
        #expect(reloaded.schemaVersion == 1)
        #expect(reloaded.units == [unit])
        #expect(reloaded.units.first?.isHardwareVerified == true)
        #expect(reloaded.units.first?.hasFirmwareDriftedSinceVerification == false)
    }

    @Test("GearInventory and OwnedCameraUnit support backward-compatible Codable decoding")
    func backwardCompatibleDecoding() throws {
        // Minimal legacy payload omitting schemaVersion, optional identifiers, capabilities, notes, and dates.
        let legacyJSON = """
        {
          "units": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "catalogModelID": "dji-osmo-nano",
              "nickname": "Overhead Nano"
            }
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(GearInventory.self, from: Data(legacyJSON.utf8))
        #expect(decoded.schemaVersion == GearInventory.currentSchemaVersion)
        #expect(decoded.units.count == 1)
        let unit = try #require(decoded.units.first)
        #expect(unit.id == UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        #expect(unit.catalogModelID == "dji-osmo-nano")
        #expect(unit.nickname == "Overhead Nano")
        #expect(unit.serialNumber == nil)
        #expect(unit.macAddress == nil)
        #expect(unit.bleIdentifier == nil)
        #expect(unit.lastSeenFirmware == nil)
        #expect(unit.verifiedCapabilities.isEmpty)
        #expect(unit.notes.isEmpty)
        #expect(unit.isHardwareVerified == false)
    }

    // MARK: - Reconciliation from ShowKit + CameraHealth

    @Test("Reconciliation merges ShowKit and CameraHealth non-destructively while preserving serials, notes, and retired units")
    func nonDestructiveReconciliation() throws {
        let p4pID = UUID()
        let p4pBLE = UUID()
        let retiredID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_797_800_000)
        let t2 = Date(timeIntervalSince1970: 1_797_850_000)

        let existingUnit = OwnedCameraUnit(
            id: p4pID,
            catalogModelID: "dji-osmo-pocket-4-pro",
            modelNameFallback: "Osmo Pocket 4 Pro",
            nickname: "My Main P4P",
            serialNumber: "SN-P4P-001",
            macAddress: "60:60:1F:11:22:33",
            bleIdentifier: p4pBLE,
            lastSeenFirmware: "01.02.1100",
            verifiedCapabilities: [
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
            ],
            verifiedAt: t1,
            verifiedFirmware: "01.02.1100",
            notes: "Keep ND16 filter in case",
            lastSeenAt: t1
        )
        let retiredUnit = OwnedCameraUnit(
            id: retiredID,
            catalogModelID: "insta360-go-3s",
            modelNameFallback: "Insta360 GO 3S",
            nickname: "Piano GO 3S",
            serialNumber: "SN-GO3S-999",
            notes: "Spare clip-on camera"
        )

        let nanoID = UUID()
        let nanoBLE = UUID()
        let kit = ShowKit(
            showNetworkSSID: "SHOW",
            cameras: [
                KitCamera(
                    id: p4pID,
                    nickname: "Pocket 4 Pro",
                    role: "Wide",
                    family: .djiStation,
                    modelName: "Osmo Pocket 4 Pro",
                    modelId: 0x0022,
                    bleIdentifier: p4pBLE,
                    capabilities: [
                        .startStopRecording: .confirmed,
                        .recordingState: .confirmed,
                    ],
                    firmwareWhenTested: "01.02.1100",
                    lastTestedAt: t1
                ),
                KitCamera(
                    id: nanoID,
                    nickname: "Overhead Nano",
                    role: "Overhead",
                    family: .djiStation,
                    modelName: "Osmo Nano",
                    modelId: 0x0019,
                    bleIdentifier: nanoBLE,
                    capabilities: [
                        .discover: .confirmed,
                        .pair: .confirmed,
                        .startStopRecording: .confirmed,
                        .recordingState: .confirmed,
                    ],
                    firmwareWhenTested: "01.01.27.51",
                    lastTestedAt: t2
                ),
            ]
        )

        // Health snapshot reports newer firmware on P4P (triggering firmware drift detection)
        // and leaves serial/MAC nil so reconciliation must preserve existing values.
        let healthSnapshots = [
            CameraHealth(
                cameraID: p4pID,
                serialNumber: nil,
                macAddress: nil,
                bleIdentifier: p4pBLE,
                firmwareVersion: "01.02.1149",
                linkStatus: .connected(host: "192.168.8.101"),
                linkHealth: .good,
                verifiedCapabilities: [
                    .startStopRecording: .confirmed,
                    .recordingState: .confirmed,
                ],
                verifiedAt: t1,
                firmwareWhenVerified: "01.02.1100",
                observedAt: t2
            ),
            CameraHealth(
                cameraID: nanoID,
                serialNumber: "SN-NANO-777",
                macAddress: "60:60:1F:44:55:66",
                bleIdentifier: nanoBLE,
                firmwareVersion: "01.01.27.51",
                linkStatus: .connected(host: "192.168.8.103"),
                linkHealth: .good,
                verifiedCapabilities: [
                    .startStopRecording: .confirmed,
                    .recordingState: .confirmed,
                ],
                verifiedAt: t2,
                firmwareWhenVerified: "01.01.27.51",
                observedAt: t2
            ),
        ]

        let memoryStore = InMemoryGearInventoryStore(initial: GearInventory(units: [existingUnit, retiredUnit]))
        let inventoryStore = GearInventoryStore(persistence: memoryStore)
        let synced = try inventoryStore.syncAndSave(
            kit: kit,
            healthSnapshots: healthSnapshots,
            catalog: .bundled,
            now: t2
        )

        #expect(synced.units.count == 3)

        // Existing P4P kept custom nickname, serial, MAC, notes, updated firmware & lastSeen, and flags drift.
        let syncedP4P = try #require(synced.units.first(where: { $0.id == p4pID }))
        #expect(syncedP4P.nickname == "My Main P4P")
        #expect(syncedP4P.serialNumber == "SN-P4P-001")
        #expect(syncedP4P.macAddress == "60:60:1F:11:22:33")
        #expect(syncedP4P.notes == "Keep ND16 filter in case")
        #expect(syncedP4P.lastSeenFirmware == "01.02.1149")
        #expect(syncedP4P.verifiedFirmware == "01.02.1100")
        #expect(syncedP4P.hasFirmwareDriftedSinceVerification == true)
        #expect(syncedP4P.lastSeenAt == t2)

        // Retired unit not in ShowKit is retained untouched.
        let syncedRetired = try #require(synced.units.first(where: { $0.id == retiredID }))
        #expect(syncedRetired == retiredUnit)

        // New Nano unit added and matched to catalog entry.
        let syncedNano = try #require(synced.units.first(where: { $0.id == nanoID }))
        #expect(syncedNano.catalogModelID == "dji-osmo-nano")
        #expect(syncedNano.serialNumber == "SN-NANO-777")
        #expect(syncedNano.macAddress == "60:60:1F:44:55:66")
        #expect(syncedNano.isHardwareVerified == true)
        #expect(syncedNano.hasFirmwareDriftedSinceVerification == false)
        #expect(syncedNano.firmwareStatus() == .current(reported: "01.01.27.51"))
    }

    @Test("Reconciliation deduplicates re-added camera by BLE identifier instead of creating duplicate unit")
    func deduplicatesByBLEIdentifier() {
        let sharedBLE = UUID()
        let originalID = UUID()
        let readdedID = UUID()

        let existing = GearInventory(units: [
            OwnedCameraUnit(
                id: originalID,
                catalogModelID: "dji-osmo-pocket-3",
                modelNameFallback: "Osmo Pocket 3",
                nickname: "Stage Right P3",
                serialNumber: "SN-P3-42",
                bleIdentifier: sharedBLE,
                notes: "Original body"
            ),
        ])
        let kit = ShowKit(cameras: [
            KitCamera(
                id: readdedID,
                nickname: "Pocket 3",
                family: .djiStation,
                modelName: "Osmo Pocket 3",
                modelId: 0x0020,
                bleIdentifier: sharedBLE,
                firmwareWhenTested: "01.06.10.04"
            ),
        ])

        let reconciled = GearInventoryStore.reconcile(existing: existing, kit: kit)
        #expect(reconciled.units.count == 1)
        #expect(reconciled.units.first?.id == originalID)
        #expect(reconciled.units.first?.serialNumber == "SN-P3-42")
        #expect(reconciled.units.first?.notes == "Original body")
        #expect(reconciled.units.first?.lastSeenFirmware == "01.06.10.04")
    }

    // MARK: - TestFlight License & Attribution Completeness

    @Test("Bundled license texts load full StageCam MIT, OpenCine Apache 2.0, and OpenCine NOTICE from Bundle.module")
    func bundledLicensesAreComplete() throws {
        let mit = try #require(BundledLicenses.loadResource(named: BundledLicenses.stageCamLicenseResource))
        #expect(mit.contains("MIT License"))
        #expect(mit.contains("Copyright (c) 2026 Littledog Industries"))
        #expect(mit.contains("Permission is hereby granted, free of charge"))

        let apache = try #require(BundledLicenses.loadResource(named: BundledLicenses.openCineLicenseResource))
        #expect(apache.contains("Apache License"))
        #expect(apache.contains("Version 2.0, January 2004"))
        #expect(apache.contains("4. Redistribution."))
        #expect(apache.contains("9. Accepting Warranty or Additional Liability."))

        let notice = try #require(BundledLicenses.loadResource(named: BundledLicenses.openCineNoticeResource))
        #expect(notice.contains("OpenCine"))
        #expect(notice.contains("Copyright 2026 Erik Sutton and OpenCine contributors"))
        #expect(notice.contains("SZ DJI Technology Co., Ltd."))

        let about = StageCamAboutInfo.current(firmwareCatalogDate: FirmwareCatalog.bundled.catalogDate)
        #expect(about.stageCamLicenseText == mit)
        let openCineNotice = try #require(about.thirdPartyNotices.first(where: { $0.id == "opencine" }))
        #expect(openCineNotice.licenseText == apache)
        #expect(openCineNotice.noticeText == notice)
        #expect(openCineNotice.revision == OpenCinePin.revision)
    }

    // MARK: - Adversarial Safety Regressions (Codex Review)

    @Test("Inconclusive capability retest clears verified status while stale firmware observations are ignored")
    func inconclusiveRetestAndStaleFirmwareGuards() throws {
        let camID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_797_800_000)
        let t2 = Date(timeIntervalSince1970: 1_797_850_000)

        let existing = GearInventory(units: [
            OwnedCameraUnit(
                id: camID,
                catalogModelID: "dji-osmo-pocket-4-pro",
                modelNameFallback: "Osmo Pocket 4 Pro",
                nickname: "Main P4P",
                lastSeenFirmware: "01.02.1149",
                verifiedCapabilities: [
                    .startStopRecording: .confirmed,
                    .recordingState: .confirmed,
                ],
                verifiedAt: t1,
                verifiedFirmware: "01.02.1100",
                lastSeenAt: t2
            ),
        ])

        // 1) Inconclusive retest (same verifiedAt, explicit `.unknown` for startStopRecording)
        //    must clear verified status; older firmware snapshot (t1 < t2) must NOT overwrite 01.02.1149.
        let kit = ShowKit(cameras: [
            KitCamera(
                id: camID,
                nickname: "Main P4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                capabilities: [
                    .startStopRecording: .unknown,
                    .recordingState: .confirmed,
                ],
                firmwareWhenTested: "01.02.1100",
                lastTestedAt: t1
            ),
        ])
        let staleHealth = CameraHealth(
            cameraID: camID,
            firmwareVersion: "01.02.1100",
            linkStatus: .connected(host: "192.168.8.101"),
            linkHealth: .good,
            verifiedCapabilities: [
                .startStopRecording: .unknown,
                .recordingState: .confirmed,
            ],
            verifiedAt: t1,
            firmwareWhenVerified: "01.02.1100",
            observedAt: t1
        )

        let reconciled = GearInventoryStore.reconcile(
            existing: existing,
            kit: kit,
            healthSnapshots: [staleHealth],
            now: t2
        )
        let unit = try #require(reconciled.units.first)
        #expect(unit.isHardwareVerified == false)
        #expect(unit.verifiedCapabilities[.startStopRecording] == .unknown)
        #expect(unit.lastSeenFirmware == "01.02.1149")
        #expect(unit.hasFirmwareDriftedSinceVerification == true)
        #expect(unit.lastSeenAt == t2)

        // 2) Standalone out-of-order snapshots deduplicate by latest observedAt instead of input order.
        let standaloneID = UUID()
        let standaloneBase = GearInventory(units: [
            OwnedCameraUnit(
                id: standaloneID,
                catalogModelID: "dji-osmo-pocket-3",
                modelNameFallback: "Osmo Pocket 3",
                nickname: "Spare P3",
                lastSeenFirmware: "01.06.09.00",
                lastSeenAt: t1
            ),
        ])
        let newerSnap = CameraHealth(
            cameraID: standaloneID,
            firmwareVersion: "01.06.10.04",
            linkStatus: .connected(host: "192.168.8.102"),
            linkHealth: .good,
            observedAt: t2
        )
        let olderSnap = CameraHealth(
            cameraID: standaloneID,
            firmwareVersion: "01.06.08.00",
            linkStatus: .connected(host: "192.168.8.102"),
            linkHealth: .good,
            observedAt: t1
        )
        let standaloneResult = GearInventoryStore.reconcile(
            existing: standaloneBase,
            kit: ShowKit(),
            healthSnapshots: [newerSnap, olderSnap],
            now: t2
        )
        let standaloneUnit = try #require(standaloneResult.units.first)
        #expect(standaloneUnit.lastSeenFirmware == "01.06.10.04")
        #expect(standaloneUnit.lastSeenAt == t2)
    }

    @Test("Corrupt gear-inventory.json locks persistence without overwriting saved file until reloaded or reset")
    @MainActor
    func corruptInventoryProtectsDiskFile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-corrupt-gear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let gearURL = tempDir.appendingPathComponent("gear-inventory.json")
        let corruptPayload = Data("{ truncated json".utf8)
        try corruptPayload.write(to: gearURL)

        let camID = UUID()
        let kit = ShowKit(cameras: [
            KitCamera(id: camID, nickname: "Pocket 4 Pro", family: .djiStation, modelName: "Osmo Pocket 4 Pro"),
        ])
        let store = StageControllerStore(
            transport: IdleTestTransport(),
            persistence: InMemoryShowKitStore(initial: kit),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: JSONFileGearInventoryStore(fileURL: gearURL),
            locationProvider: NullLocationTaggingProvider()
        )

        #expect(store.gearInventoryLoadError != nil)
        #expect(store.updateOwnedUnit(camID, nickname: "Edited", serialNumber: "SN1", macAddress: nil, notes: "note") == false)
        #expect(store.reconcileGearInventory() == false)
        // Original corrupt file remains untouched on disk for recovery.
        #expect(try Data(contentsOf: gearURL) == corruptPayload)

        // Explicit operator reset unlocks and writes valid JSON.
        #expect(store.resetGearInventoryFromActiveKit() == true)
        #expect(store.gearInventoryLoadError == nil)
        let reloaded = try JSONFileGearInventoryStore(fileURL: gearURL).load()
        #expect(reloaded.units.count == 1)
    }

    @Test("Active kit units cannot be retired prematurely, BLE-matched units count as active, and manual IP change resets verification")
    @MainActor
    func activeKitRetirementGuardAndManualIPReset() {
        let bleID = UUID()
        let inventoryID = UUID()
        let kitCamID = UUID()
        let manualID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_797_800_000)

        let existingInventory = GearInventory(units: [
            OwnedCameraUnit(
                id: inventoryID,
                catalogModelID: "dji-osmo-pocket-3",
                modelNameFallback: "Osmo Pocket 3",
                nickname: "Stage Right P3",
                serialNumber: "SN-P3-88",
                bleIdentifier: bleID,
                notes: "Do not lose"
            ),
            OwnedCameraUnit(
                id: manualID,
                catalogModelID: "dji-osmo-action-6",
                modelNameFallback: "Osmo Action 6",
                nickname: "Manual Action 6",
                lastSeenFirmware: "01.06.01.37",
                verifiedCapabilities: [
                    .startStopRecording: .confirmed,
                    .recordingState: .confirmed,
                ],
                verifiedAt: t1,
                verifiedFirmware: "01.06.01.37",
                lastSeenAt: t1
            ),
            OwnedCameraUnit(
                id: UUID(),
                catalogModelID: "insta360-go-3s",
                modelNameFallback: "Insta360 GO 3S",
                nickname: "Retired GO 3S"
            ),
        ])

        let kit = ShowKit(cameras: [
            // Different UUID from inventoryID, but same BLE identifier!
            KitCamera(
                id: kitCamID,
                nickname: "Pocket 3",
                family: .djiStation,
                modelName: "Osmo Pocket 3",
                modelId: 0x0020,
                bleIdentifier: bleID
            ),
            // Identity-free manual IP camera
            KitCamera(
                id: manualID,
                nickname: "Manual Action 6",
                family: .djiStation,
                modelName: "Osmo Action 6",
                lastKnownHost: "192.168.8.104",
                capabilities: [
                    .startStopRecording: .confirmed,
                    .recordingState: .confirmed,
                ],
                firmwareWhenTested: "01.06.01.37",
                lastTestedAt: t1
            ),
        ])

        let store = StageControllerStore(
            transport: IdleTestTransport(),
            persistence: InMemoryShowKitStore(initial: kit),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: InMemoryGearInventoryStore(initial: existingInventory),
            locationProvider: NullLocationTaggingProvider()
        )

        // BLE-matched unit is recognized as active and protected from premature retirement.
        let bleUnit = store.gearInventory.units.first(where: { $0.id == inventoryID })!
        #expect(store.isUnitInActiveKit(bleUnit) == true)
        #expect(store.removeOwnedUnit(inventoryID) == false)
        #expect(store.gearInventory.units.contains(where: { $0.id == inventoryID }))

        // Truly inactive unit CAN be retired.
        let retiredUnit = store.gearInventory.units.first(where: { $0.nickname == "Retired GO 3S" })!
        #expect(store.isUnitInActiveKit(retiredUnit) == false)
        #expect(store.removeOwnedUnit(retiredUnit.id) == true)

        // Changing host on an identity-free manual IP camera resets inventory verification and firmware
        // baseline, and stays cleared even after subsequent reconciliation.
        #expect(store.updateCamera(manualID, nickname: "Manual Action 6", role: "", host: "192.168.8.155") == true)
        _ = store.reconcileGearInventory()
        let resetUnit = store.gearInventory.units.first(where: { $0.id == manualID })!
        #expect(resetUnit.isHardwareVerified == false)
        #expect(resetUnit.verifiedAt == nil)
        #expect(resetUnit.verifiedFirmware == nil)
        #expect(resetUnit.lastSeenFirmware == nil)
        let updatedKitCam = store.kit.cameras.first(where: { $0.id == manualID })!
        #expect(updatedKitCam.firmwareWhenTested == nil)
    }

    @Test("Recommissioned camera failing first test clears Verified, model edit invalidates evidence, and Xtra stays unlisted for DJI firmware")
    @MainActor
    func round2CodexRegressions() throws {
        let bleID = UUID()
        let origID = UUID()
        let recommissionedID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_797_800_000)

        // 1) Recommissioned camera with BLE match and failed capability test (lastTestedAt == nil) clears Verified.
        let priorVerified = GearInventory(units: [
            OwnedCameraUnit(
                id: origID,
                catalogModelID: "dji-osmo-pocket-3",
                modelNameFallback: "Osmo Pocket 3",
                nickname: "Pocket 3",
                bleIdentifier: bleID,
                lastSeenFirmware: "01.06.10.04",
                verifiedCapabilities: [
                    .startStopRecording: .confirmed,
                    .recordingState: .confirmed,
                ],
                verifiedAt: t1,
                verifiedFirmware: "01.06.10.04"
            ),
        ])
        let recommissionedKit = ShowKit(cameras: [
            KitCamera(
                id: recommissionedID,
                nickname: "Pocket 3",
                family: .djiStation,
                modelName: "Osmo Pocket 3",
                bleIdentifier: bleID,
                capabilities: [
                    .discover: .confirmed,
                    .pair: .confirmed,
                    .startStopRecording: .notWorking,
                ],
                lastTestedAt: nil
            ),
        ])
        let synced = GearInventoryStore.reconcile(existing: priorVerified, kit: recommissionedKit)
        let unit = try #require(synced.units.first)
        #expect(unit.isHardwareVerified == false)
        #expect(unit.verifiedCapabilities[.startStopRecording] == .notWorking)

        // 2) Changing model on an inactive verified unit invalidates prior verification & firmware;
        //    active unit refuses model change.
        let inactiveID = UUID()
        let activeID = UUID()
        let store = StageControllerStore(
            transport: IdleTestTransport(),
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [
                KitCamera(id: activeID, nickname: "Active P4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro"),
            ])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: InMemoryGearInventoryStore(initial: GearInventory(units: [
                OwnedCameraUnit(
                    id: inactiveID,
                    catalogModelID: "dji-osmo-pocket-4-pro",
                    modelNameFallback: "Osmo Pocket 4 Pro",
                    nickname: "Spare P4P",
                    lastSeenFirmware: "01.02.1149",
                    verifiedCapabilities: [
                        .startStopRecording: .confirmed,
                        .recordingState: .confirmed,
                    ],
                    verifiedAt: t1,
                    verifiedFirmware: "01.02.1149"
                ),
            ])),
            locationProvider: NullLocationTaggingProvider()
        )
        #expect(store.updateOwnedUnit(activeID, nickname: "Active P4P", serialNumber: nil, macAddress: nil, notes: "", catalogModelID: "insta360-go-3s") == false)
        #expect(store.updateOwnedUnit(inactiveID, nickname: "Spare GO 3S", serialNumber: nil, macAddress: nil, notes: "", catalogModelID: "insta360-go-3s") == true)
        let edited = try #require(store.gearInventory.units.first(where: { $0.id == inactiveID }))
        #expect(edited.catalogModelID == "insta360-go-3s")
        #expect(edited.isHardwareVerified == false)
        #expect(edited.verifiedAt == nil)
        #expect(edited.verifiedFirmware == nil)
        #expect(edited.lastSeenFirmware == nil)

        // 3) Xtra rebrands remain unlisted against DJI firmware baselines.
        #expect(FirmwareCatalog.bundled.status(forModel: "Xtra Muse", reportedFirmware: "01.06.10.04") == .unlisted(reported: "01.06.10.04"))
        #expect(FirmwareCatalog.bundled.status(forModel: "Xtra Atto", reportedFirmware: "01.01.27.51") == .unlisted(reported: "01.01.27.51"))

        // 4) Failed inventory save during manual IP change preserves in-memory invalidation & error.
        let manualID = UUID()
        let failingInventory = FailingSaveGearInventoryStore(initial: GearInventory(units: [
            OwnedCameraUnit(
                id: manualID,
                catalogModelID: "dji-osmo-action-6",
                modelNameFallback: "Osmo Action 6",
                nickname: "Manual A6",
                lastSeenFirmware: "01.06.01.37",
                verifiedCapabilities: [
                    .startStopRecording: .confirmed,
                    .recordingState: .confirmed,
                ],
                verifiedAt: t1,
                verifiedFirmware: "01.06.01.37"
            ),
        ]))
        let manualKit = ShowKit(cameras: [
            KitCamera(
                id: manualID,
                nickname: "Manual A6",
                family: .djiStation,
                modelName: "Osmo Action 6",
                lastKnownHost: "192.168.8.104",
                capabilities: [
                    .startStopRecording: .confirmed,
                    .recordingState: .confirmed,
                ],
                firmwareWhenTested: "01.06.01.37",
                lastTestedAt: t1
            ),
        ])
        let failingStore = StageControllerStore(
            transport: IdleTestTransport(),
            persistence: InMemoryShowKitStore(initial: manualKit),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: failingInventory,
            locationProvider: NullLocationTaggingProvider()
        )
        _ = failingStore.updateCamera(manualID, nickname: "Manual A6", role: "", host: "192.168.8.199")
        let invalidated = try #require(failingStore.gearInventory.units.first(where: { $0.id == manualID }))
        #expect(invalidated.isHardwareVerified == false)
        #expect(failingStore.lastError != nil)
        // Even if the app restarts with the stale on-disk inventory, reconciling against the saved
        // cleared kit recovers the invalidation.
        let recoveredOnRestart = GearInventoryStore.reconcile(
            existing: try failingInventory.load(),
            kit: failingStore.kit
        )
        let restartedUnit = try #require(recoveredOnRestart.units.first(where: { $0.id == manualID }))
        #expect(restartedUnit.isHardwareVerified == false)
        #expect(restartedUnit.verifiedAt == nil)
    }

    @Test("Live firmware telemetry frame automatically syncs gear inventory without opening Gear Inventory")
    @MainActor
    func liveFirmwareReplyAutoSyncsInventory() async throws {
        let camID = UUID()
        let tNow = Date(timeIntervalSince1970: 1_797_900_000)
        let kit = ShowKit(cameras: [
            KitCamera(
                id: camID,
                nickname: "Pocket 4 Pro",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                lastKnownHost: "192.168.8.101"
            ),
        ])
        let transport = FirmwareEchoTransport()
        let gearPersistence = InMemoryGearInventoryStore()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: kit),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: gearPersistence,
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { tNow },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let session = try #require(store.sessions[camID])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        let deliver = try #require(transport.onFrame)
        let versionPayload = Array("dji\0Osmo Pocket 4 Pro\001.02.1149\0".utf8)
        deliver(Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 1,
            flags: 0xC0,
            cmdSet: 0x00,
            cmdId: 0x00,
            payload: versionPayload
        ))

        let persisted = try gearPersistence.load()
        let unit = try #require(persisted.units.first(where: { $0.id == camID }))
        #expect(unit.lastSeenFirmware == "01.02.1149")
        #expect(unit.lastSeenAt == tNow)
        session.disconnect()
    }
}

@MainActor
private final class FirmwareEchoDatalink: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    private var nextSeq: UInt16 = 1

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        defer { nextSeq &+= 1 }
        return nextSeq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics {
        DJIDatalinkMetrics(receivedDatagrams: 1, receiveErrors: 0, lastDatagramAge: 0.1)
    }

    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class IdleTestTransport: DJIStationTransport {
    func localStationAddress() -> String? { "192.168.8.10" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { false }
    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        throw DJIStationError.cameraNotFoundOnNetwork
    }
    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        throw DJIStationError.noLocalStationNetwork
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { false }
}

@MainActor
private final class FirmwareEchoTransport: DJIStationTransport {
    var onFrame: (@MainActor (Duml.Frame) -> Void)?
    func localStationAddress() -> String? { "192.168.8.10" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }
    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        self.onFrame = onFrame
        return FirmwareEchoDatalink(host: host)
    }
    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        throw DJIStationError.noLocalStationNetwork
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { false }
}

private final class FailingSaveGearInventoryStore: GearInventoryPersistence, @unchecked Sendable {
    private let initial: GearInventory
    init(initial: GearInventory) { self.initial = initial }
    func load() throws -> GearInventory { initial }
    func save(_ inventory: GearInventory) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}
