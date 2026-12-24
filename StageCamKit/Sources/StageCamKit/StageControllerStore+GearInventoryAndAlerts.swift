import Foundation

extension StageControllerStore {
    public func firmwareStatus(for session: DJIStationSession) -> FirmwareStatus {
        let status = session.presentation.rosterStatus
        return firmwareCatalog.status(
            forModel: status.modelName,
            reportedFirmware: status.firmware
        )
    }

    public func hasFirmwareChangedSinceTest(for session: DJIStationSession) -> Bool {
        FirmwareCatalog.hasDriftedSinceTest(
            reported: session.presentation.rosterStatus.firmware,
            tested: session.camera.firmwareWhenTested
        )
    }

    /// Resolves the unified `CameraFeatureProfile` for any camera in the show kit, layering live
    /// session probes when active or falling back cleanly to catalog + driver defaults when offline.
    public func featureProfile(for camera: KitCamera) -> CameraFeatureProfile {
        if let djiSession = sessions[camera.id] {
            return djiSession.featureProfile
        }
        if let phoneSession = phoneSessions[camera.id] {
            return phoneSession.featureProfile
        }
        return CameraFeatureProfile.resolve(camera: camera, catalog: cameraCatalog)
    }

    /// Resolves the unified `CameraFeatureProfile` for an owned Gear Inventory unit.
    /// Prefers live session telemetry when connected; when offline or telemetry firmware is absent,
    /// distinguishes Gear Inventory `lastSeenFirmware` from `verifiedFirmware` / `firmwareWhenTested`.
    public func featureProfile(for unit: OwnedCameraUnit) -> CameraFeatureProfile {
        if let djiSession = sessions[unit.id]
            ?? (unit.bleIdentifier.flatMap { ble in sessions.values.first(where: { $0.camera.bleIdentifier == ble }) })
        {
            if djiSession.linkStatus.isConnected, djiSession.telemetry.firmware != nil {
                return djiSession.featureProfile
            }
            let isConnected = djiSession.linkStatus.isConnected
            return CameraFeatureProfile.resolve(
                camera: djiSession.camera,
                catalog: cameraCatalog,
                driver: .dji(
                    model: djiSession.resolvedModel,
                    modelId: djiSession.camera.modelId,
                    captureProfile: djiSession.resolvedModel.captureProfile,
                    controlCapabilities: djiSession.controlCapabilities,
                    stealthCapability: djiSession.stealthCapability,
                    voiceControlCapability: djiSession.voiceControlCapability,
                    shotRecallCapability: djiSession.shotRecallCapability
                ),
                probe: CameraFeatureRuntimeProbe(
                    telemetryFirmware: isConnected ? djiSession.telemetry.firmware : nil,
                    lastSeenInventoryFirmware: unit.lastSeenFirmware,
                    captureContext: isConnected ? djiSession.opticalCaptureContext : OpticalCaptureContext(),
                    recordingState: isConnected ? djiSession.telemetry.recording : .unknown,
                    linkStatus: djiSession.linkStatus,
                    isInPlaybackMode: isConnected && (djiSession.isInPlaybackMode || djiSession.isPlaybackExitUncertain || djiSession.isMediaBrowseHoldingCamera),
                    reportedZoomFactor: isConnected ? djiSession.reportedZoomFactor : nil,
                    lastAcceptedZoomRequest: isConnected ? djiSession.lastAcceptedZoomRequest : nil
                )
            )
        }
        if let phoneSession = phoneSessions[unit.id] {
            if phoneSession.linkStatus.isConnected, phoneSession.telemetry.firmware != nil {
                return phoneSession.featureProfile
            }
            let isConnected = phoneSession.linkStatus.isConnected
            return CameraFeatureProfile.resolve(
                camera: phoneSession.camera,
                catalog: cameraCatalog,
                driver: .phoneNode(
                    platform: phoneSession.nodePlatform,
                    shotRecallCapability: phoneSession.shotRecallCapability
                ),
                probe: CameraFeatureRuntimeProbe(
                    telemetryFirmware: isConnected ? phoneSession.telemetry.firmware : nil,
                    lastSeenInventoryFirmware: unit.lastSeenFirmware,
                    recordingState: isConnected ? phoneSession.telemetry.recording : .unknown,
                    linkStatus: phoneSession.linkStatus,
                    reportedZoomFactor: (isConnected && phoneSession.activeLens != nil) ? phoneSession.currentZoomFactor : nil,
                    phoneLenses: (isConnected && !phoneSession.availableLenses.isEmpty) ? phoneSession.availableLenses : nil,
                    phonePlatform: isConnected ? phoneSession.nodePlatform : nil
                )
            )
        }
        if let entry = unit.catalogEntry(in: cameraCatalog) {
            return CameraFeatureProfile.resolve(
                catalogEntry: entry,
                lastSeenFirmware: unit.lastSeenFirmware,
                recordedFirmware: unit.verifiedFirmware
            )
        }
        return CameraFeatureProfile.unlisted(
            modelID: unit.catalogModelID,
            modelName: unit.resolvedModelName(in: cameraCatalog),
            lastSeenFirmware: unit.lastSeenFirmware,
            verifiedFirmware: unit.verifiedFirmware
        )
    }

    // MARK: - Owned-Unit Gear Inventory

    /// Returns `true` when `unit` corresponds to a camera currently in the active `ShowKit`,
    /// matching by unit UUID or shared Bluetooth peripheral identifier (same rules as reconciliation).
    public func isUnitInActiveKit(_ unit: OwnedCameraUnit) -> Bool {
        kit.cameras.contains { cam in
            cam.id == unit.id || (unit.bleIdentifier != nil && cam.bleIdentifier == unit.bleIdentifier)
        }
    }

    /// Retries loading persisted gear inventory after a load failure, unlocking writes on success.
    @discardableResult
    public func retryLoadGearInventory() -> Bool {
        do {
            let loaded = try gearInventoryStore.load()
            let reconciled = GearInventoryStore.reconcile(
                existing: loaded,
                kit: kit,
                healthSnapshots: cameraHealthSnapshots(),
                catalog: cameraCatalog,
                now: dateNow()
            )
            gearInventory = reconciled
            gearInventoryLoadError = nil
            if reconciled != loaded {
                return persistGearInventory()
            }
            lastError = nil
            return true
        } catch {
            let message = "Could not load gear inventory: \(error.localizedDescription)"
            gearInventoryLoadError = message
            lastError = message
            return false
        }
    }

    /// Explicitly resets the persisted gear inventory from the active `ShowKit` (operator recovery
    /// action after an unrecoverable corrupt file).
    @discardableResult
    public func resetGearInventoryFromActiveKit() -> Bool {
        let rebuilt = GearInventoryStore.reconcile(
            existing: GearInventory(),
            kit: kit,
            healthSnapshots: cameraHealthSnapshots(),
            catalog: cameraCatalog,
            now: dateNow()
        )
        let previous = gearInventory
        let previousLoadError = gearInventoryLoadError
        gearInventory = rebuilt
        gearInventoryLoadError = nil
        guard persistGearInventory() else {
            gearInventory = previous
            gearInventoryLoadError = previousLoadError
            return false
        }
        lastError = nil
        return true
    }

    /// Builds live `CameraHealth` snapshots from all active camera sessions.
    public func cameraHealthSnapshots() -> [CameraHealth] {
        let now = dateNow()
        return orderedSessions.map { session in
            CameraHealth.from(session: session, observedAt: now)
        }
    }

    /// Non-destructively reconciles `gearInventory` against `kit` and live `CameraHealth` snapshots.
    /// Never removes retired units or wipes operator-entered serials/notes.
    @discardableResult
    public func reconcileGearInventory(healthSnapshots: [CameraHealth]? = nil) -> Bool {
        let snapshots = healthSnapshots ?? cameraHealthSnapshots()
        let reconciled = GearInventoryStore.reconcile(
            existing: gearInventory,
            kit: kit,
            healthSnapshots: snapshots,
            catalog: cameraCatalog,
            now: dateNow()
        )
        guard reconciled != gearInventory else { return gearInventoryLoadError == nil }
        if gearInventoryLoadError != nil {
            // Keep in-memory state fresh without clobbering the unreadable on-disk file.
            gearInventory = reconciled
            return false
        }
        let previous = gearInventory
        gearInventory = reconciled
        guard persistGearInventory() else {
            gearInventory = previous
            return false
        }
        return true
    }

    /// Adds or replaces an owned camera unit in the persisted gear inventory.
    @discardableResult
    public func upsertOwnedUnit(_ unit: OwnedCameraUnit) -> Bool {
        let trimmedNickname = unit.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNickname.isEmpty else {
            lastError = "Camera unit nickname cannot be empty."
            return false
        }
        var cleaned = unit
        cleaned.nickname = trimmedNickname
        let previous = gearInventory
        if let idx = gearInventory.units.firstIndex(where: { $0.id == cleaned.id }) {
            gearInventory.units[idx] = cleaned
        } else {
            gearInventory.units.append(cleaned)
        }
        guard persistGearInventory() else {
            gearInventory = previous
            return false
        }
        lastError = nil
        return true
    }

    /// Updates operator-managed metadata for one owned camera unit.
    @discardableResult
    public func updateOwnedUnit(
        _ id: UUID,
        nickname: String,
        serialNumber: String?,
        macAddress: String?,
        notes: String,
        catalogModelID: String? = nil
    ) -> Bool {
        guard let idx = gearInventory.units.firstIndex(where: { $0.id == id }) else { return false }
        let trimmedNickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNickname.isEmpty else {
            lastError = "Camera unit nickname cannot be empty."
            return false
        }
        let previous = gearInventory
        var updated = gearInventory.units[idx]
        updated.nickname = trimmedNickname
        updated.serialNumber = OwnedCameraUnit.cleanOptionalText(serialNumber)
        updated.macAddress = OwnedCameraUnit.cleanOptionalText(macAddress)
        updated.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if let catalogModelID {
            let trimmedModel = catalogModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedModel.isEmpty && trimmedModel != updated.catalogModelID {
                guard !isUnitInActiveKit(updated) else {
                    lastError = "Remove \(updated.nickname) from the active show kit before changing its camera model."
                    return false
                }
                updated.catalogModelID = trimmedModel
                if let entry = cameraCatalog.model(id: trimmedModel) {
                    updated.modelNameFallback = entry.modelName
                }
                // Changing hardware model invalidates prior body verification and firmware baselines.
                updated.verifiedCapabilities = [:]
                updated.verifiedAt = nil
                updated.verifiedFirmware = nil
                updated.lastSeenFirmware = nil
            }
        }
        gearInventory.units[idx] = updated
        guard persistGearInventory() else {
            gearInventory = previous
            return false
        }
        lastError = nil
        return true
    }

    /// Removes a retired camera unit from the persisted gear inventory.
    /// Refuses removal while the camera is still in the active `ShowKit` so reconciliation never
    /// silently recreates it without its serial number or notes.
    @discardableResult
    public func removeOwnedUnit(_ id: UUID) -> Bool {
        guard let unit = gearInventory.units.first(where: { $0.id == id }) else { return false }
        guard !isUnitInActiveKit(unit) else {
            lastError = "Remove \(unit.nickname) from the active show kit before retiring it from Gear Inventory."
            return false
        }
        let previous = gearInventory
        gearInventory.units.removeAll { $0.id == id }
        guard persistGearInventory() else {
            gearInventory = previous
            return false
        }
        lastError = nil
        return true
    }

    @discardableResult
    internal func persistGearInventory() -> Bool {
        if let loadError = gearInventoryLoadError {
            lastError = "\(loadError) Reload or explicitly reset Gear Inventory before saving changes."
            return false
        }
        do {
            try gearInventoryStore.save(gearInventory)
            return true
        } catch {
            lastError = "Failed to save gear inventory: \(error.localizedDescription)"
            return false
        }
    }

    /// Current per-camera battery and storage alert snapshots in show-kit display order.
    /// Reads ONLY `presentation.rosterStatus`, `presentation.battery`, and `presentation.storage`
    /// so 1 Hz REC elapsed-seconds ticks and link throughput updates never invalidate alert observers.
    public var cameraAlertSnapshots: [CameraAlertSnapshot] {
        let prefs = kit.preferences
        return allOrderedSessions.map { session in
            let presentation = session.presentation
            let status = presentation.rosterStatus
            return CameraAlertSnapshot(
                cameraID: session.cameraID,
                nickname: status.nickname,
                role: status.role,
                isConnected: status.isConnected,
                battery: presentation.battery,
                storage: presentation.storage,
                preferences: prefs
            )
        }
    }

    /// Consumes and clears the latest pending haptic event so subsequent alerts start fresh
    /// without downgrading an unconsumed critical haptic.
    @discardableResult
    public func consumePendingCameraAlertHapticEvent() -> CameraAlertHapticEvent? {
        guard let event = latestCameraAlertHapticEvent else { return nil }
        latestCameraAlertHapticEvent = nil
        return event
    }

    internal func handleAlertTelemetryChanged() {
        let result = evaluateCameraAlertTransitions()
        if result.worstNewBatteryAlert > .normal || result.worstNewStorageAlert >= .critical {
            cameraAlertHapticSequence &+= 1
            let incomingCritical = result.worstNewBatteryAlert == .critical
                || result.worstNewStorageAlert >= .critical
            let preservedCritical = (latestCameraAlertHapticEvent?.isCritical ?? false) || incomingCritical
            latestCameraAlertHapticEvent = CameraAlertHapticEvent(
                sequence: cameraAlertHapticSequence,
                isCritical: preservedCritical
            )
        }
    }

    /// Lightweight transition keys so SwiftUI views only re-evaluate Activity Log transitions
    /// when connectivity, battery/storage alert thresholds, or recovery hysteresis boundaries change.
    public var cameraAlertTransitionKeys: [CameraAlertTransitionKey] {
        cameraAlertSnapshots.map { snapshot in
            CameraAlertTransitionKey(
                cameraID: snapshot.cameraID,
                isConnected: snapshot.isConnected,
                batteryAlertLevel: snapshot.batteryAlertLevel,
                storageAlertLevel: snapshot.storageAlertLevel,
                isBatteryClearOfHysteresis: CameraAlertTransitionTracker.hasBatteryRecoveredClearly(snapshot: snapshot),
                isStorageClearOfHysteresis: CameraAlertTransitionTracker.hasStorageRecoveredClearly(snapshot: snapshot)
            )
        }
    }

    /// Evaluates battery and storage threshold transitions across all configured cameras, emitting
    /// deduplicated named `.warning`/`.critical` entries to `activityLog` (and updating
    /// `notifications.unreadAlertCount`) only when a camera newly escalates.
    @discardableResult
    public func evaluateCameraAlertTransitions() -> CameraAlertTransitionTracker.TransitionResult {
        let result = cameraAlertTransitionTracker.update(snapshots: cameraAlertSnapshots)
        for event in result.events {
            let entryID = UUID()
            if event.severity == .critical {
                // Dedicated critical battery/storage banners in ControllerView & WoodstockMosaicView
                // present live aggregate state, so suppress a duplicate pinned banner while still
                // logging the named event and incrementing `notifications.unreadAlertCount`.
                notifications.markEntryHandledByDedicatedBanner(entryID)
                notifications.dismissInfoToast()
            }
            activityLog.append(
                event.rawCategory,
                event.message,
                severity: event.severity,
                id: entryID
            )
        }
        return result
    }
}
