import Foundation

extension StageControllerStore {
    /// Validates a `VenueAudioPreset` candidate without mutating store state or `lastError`.
    public func validateVenueAudioPreset(_ preset: VenueAudioPreset) -> String? {
        let trimmed = VenueAudioPreset.cleanedName(preset.name)
        guard !trimmed.isEmpty else {
            return "Venue preset name cannot be empty."
        }
        guard trimmed.count <= 60 else {
            return "Venue preset name must be 60 characters or fewer."
        }
        let normalizedKey = trimmed.lowercased()
        if kit.venueAudioPresets.contains(where: {
            $0.id != preset.id
                && VenueAudioPreset.cleanedName($0.name).lowercased() == normalizedKey
        }) {
            return "A venue audio preset named \"\(trimmed)\" already exists."
        }
        return nil
    }

    /// Persists an updated `StagePlotLayout` inside `ShowKit` with rollback-safe persistence.
    @discardableResult
    public func saveStagePlot(_ layout: StagePlotLayout) -> Bool {
        let previous = kit.stagePlot
        let normalized = layout.normalized()
        kit.stagePlot = normalized
        if !persistKit() {
            kit.stagePlot = previous
            return false
        }
        lastError = nil
        return true
    }

    /// Applies an in-place mutation to `kit.stagePlot` and persists atomically with rollback on failure.
    @discardableResult
    public func updateStagePlot(_ mutate: (inout StagePlotLayout) -> Void) -> Bool {
        var draft = kit.stagePlot
        mutate(&draft)
        return saveStagePlot(draft)
    }

    /// Clears in-memory Stage Plot layout and Gimbal Auto-Aim undo/status history during explicit
    /// full local data erasure (`StageCamDataEraser.eraseAllLocalData`) without rewriting disk files.
    public func resetStagePlotAndAutoAimAfterDataErasure() {
        kit.stagePlot = StagePlotLayout()
        gimbalAutoAim.resetAfterDataErasure()
    }

    /// Saves or updates a named `VenueAudioPreset` inside `ShowKit` with rollback-safe persistence.
    @discardableResult
    public func saveVenueAudioPreset(_ preset: VenueAudioPreset) -> Bool {
        if let validationError = validateVenueAudioPreset(preset) {
            lastError = validationError
            return false
        }
        let updated = preset.normalized()
        let previous = kit.venueAudioPresets
        if let idx = kit.venueAudioPresets.firstIndex(where: { $0.id == updated.id }) {
            kit.venueAudioPresets[idx] = updated
        } else {
            kit.venueAudioPresets.append(updated)
        }
        if !persistKit() {
            kit.venueAudioPresets = previous
            return false
        }
        lastError = nil
        activityLog.append("audioPreset", "Saved venue audio preset \"\(updated.name)\" (\(updated.dspSummary)).")
        return true
    }

    /// Deletes a saved `VenueAudioPreset` from `ShowKit` with rollback-safe persistence.
    @discardableResult
    public func deleteVenueAudioPreset(_ id: UUID) -> Bool {
        guard let target = kit.venueAudioPresets.first(where: { $0.id == id }) else {
            lastError = "Venue audio preset not found."
            return false
        }
        let previous = kit.venueAudioPresets
        kit.venueAudioPresets.removeAll { $0.id == id }
        if !persistKit() {
            kit.venueAudioPresets = previous
            return false
        }
        lastError = nil
        activityLog.append("audioPreset", "Deleted venue audio preset \"\(target.name)\".")
        return true
    }

    /// Validates a preset candidate without mutating store state or `lastError`.
    public func validatePreset(_ preset: CameraPreset) -> String? {
        let trimmed = Self.sanitizedPresetName(preset.name)
        guard !trimmed.isEmpty else {
            return "Preset name cannot be empty."
        }
        guard trimmed.count <= 60 else {
            return "Preset name must be 60 characters or fewer."
        }
        let normalizedKey = trimmed.lowercased()
        if kit.presets.contains(where: {
            $0.id != preset.id
                && Self.sanitizedPresetName($0.name).lowercased() == normalizedKey
        }) {
            return "A preset named \"\(trimmed)\" already exists."
        }
        return nil
    }

    private static func sanitizedPresetName(_ name: String) -> String {
        name
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    public func savePreset(_ preset: CameraPreset) -> Bool {
        if let validationError = validatePreset(preset) {
            lastError = validationError
            return false
        }
        var updated = preset
        updated.name = Self.sanitizedPresetName(preset.name)
        let previous = kit.presets
        if let idx = kit.presets.firstIndex(where: { $0.id == updated.id }) {
            kit.presets[idx] = updated
        } else {
            kit.presets.append(updated)
        }
        if !persistKit() {
            kit.presets = previous
            return false
        }
        lastError = nil
        return true
    }

    @discardableResult
    public func deletePreset(_ id: UUID) -> Bool {
        guard kit.presets.contains(where: { $0.id == id }) else {
            lastError = "Preset not found."
            return false
        }
        guard kit.presets.count > 1 else {
            lastError = "Keep at least one camera preset."
            return false
        }
        let previous = kit.presets
        kit.presets.removeAll { $0.id == id }
        if !persistKit() {
            kit.presets = previous
            return false
        }
        lastError = nil
        return true
    }

    // MARK: - Shot Recall Presets (Gimbal & Lens Framing)

    /// Returns the ordered Shot Recall presets saved for `cameraID`.
    public func shotPresets(for cameraID: UUID) -> [ShotRecallPreset] {
        kit.cameras.first(where: { $0.id == cameraID })?.shotPresets ?? []
    }

    /// Returns the hardware-derived Shot Recall capability for `cameraID`.
    public func shotRecallCapability(for cameraID: UUID) -> ShotRecallCapability {
        if let dji = sessions[cameraID] {
            return dji.shotRecallCapability
        }
        if let phone = phoneSessions[cameraID] {
            return phone.shotRecallCapability
        }
        if let cam = kit.cameras.first(where: { $0.id == cameraID }) {
            return ShotRecallCapability.make(for: cam)
        }
        return .unsupported(reason: "Camera not found in active show kit.")
    }

    /// Applies a failable in-place mutation to one `KitCamera`, atomically persisting `ShowKit`
    /// with rollback on save failure and propagating metadata updates to active DJI/Phone sessions.
    @discardableResult
    internal func mutateCamera(
        _ id: UUID,
        missingError: String? = nil,
        _ mutate: (inout KitCamera) -> Bool
    ) -> KitCamera? {
        guard let idx = kit.cameras.firstIndex(where: { $0.id == id }) else {
            if let missingError {
                lastError = missingError
            }
            return nil
        }
        let previous = kit.cameras[idx]
        var updated = previous
        guard mutate(&updated) else {
            return nil
        }
        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previous
            return nil
        }
        sessions[id]?.applyMetadataUpdate(updated)
        phoneSessions[id]?.applyMetadataUpdate(updated)
        return updated
    }

    /// Adds a new Shot Recall preset or updates an existing one (by `id`) for `cameraID`,
    /// enforcing per-model capability sanitization, the max-5 cap, and atomic persistence.
    @discardableResult
    public func saveShotPreset(_ preset: ShotRecallPreset, for cameraID: UUID) -> Bool {
        guard kit.cameras.contains(where: { $0.id == cameraID }) else {
            lastError = "Camera not found in active show kit."
            return false
        }
        let cap = shotRecallCapability(for: cameraID)
        guard cap.isSupported else {
            lastError = cap.summaryReason
            return false
        }

        let cleaned = preset.sanitized(for: cap)
        guard !cleaned.name.isEmpty else {
            lastError = "Shot preset name cannot be empty."
            return false
        }
        guard cleaned.hasActionableTarget else {
            lastError = "Configure at least a gimbal position, optical lens, or zoom stop."
            return false
        }

        var framingChanged = false
        guard let updated = mutateCamera(cameraID, missingError: "Camera not found in active show kit.", { camera in
            if let existingIdx = camera.shotPresets.firstIndex(where: { $0.id == cleaned.id }) {
                let old = camera.shotPresets[existingIdx]
                framingChanged = old.gimbalFraming != cleaned.gimbalFraming
                    || old.opticalLensID != cleaned.opticalLensID
                    || old.zoomFactor != cleaned.zoomFactor
                camera.shotPresets[existingIdx] = cleaned
            } else {
                guard camera.shotPresets.count < ShotRecallPreset.maxPresetsPerCamera else {
                    lastError = "Maximum \(ShotRecallPreset.maxPresetsPerCamera) shot presets per camera."
                    return false
                }
                camera.shotPresets.append(cleaned)
            }
            return true
        }) else {
            return false
        }
        if framingChanged {
            sessions[cameraID]?.clearActiveShotPresetIfMatches(cleaned.id)
            phoneSessions[cameraID]?.clearActiveShotPresetIfMatches(cleaned.id)
        }
        activityLog.append("shotRecall", "saved \(cleaned.name) for \(updated.nickname)", severity: .info)
        notifications.post(
            category: "shotRecall",
            message: "Saved shot \(cleaned.name) for \(updated.nickname)",
            severity: .info,
            logToStore: false
        )
        lastError = nil
        return true
    }

    /// Renames one saved Shot Recall preset on `cameraID` with atomic persistence.
    @discardableResult
    public func renameShotPreset(_ presetID: UUID, to newName: String, for cameraID: UUID) -> Bool {
        guard kit.cameras.contains(where: { $0.id == cameraID }) else {
            lastError = "Camera not found in active show kit."
            return false
        }
        let cleanedName = ShotRecallPreset.sanitizeName(newName)
        guard !cleanedName.isEmpty else {
            lastError = "Shot preset name cannot be empty."
            return false
        }
        guard mutateCamera(cameraID, missingError: "Camera not found in active show kit.", { camera in
            guard let presetIdx = camera.shotPresets.firstIndex(where: { $0.id == presetID }) else {
                lastError = "Shot preset not found."
                return false
            }
            camera.shotPresets[presetIdx].name = cleanedName
            return true
        }) != nil else {
            return false
        }
        lastError = nil
        return true
    }

    /// Moves a saved Shot Recall preset up (`offset < 0`) or down (`offset > 0`) in slot order.
    @discardableResult
    public func moveShotPreset(_ presetID: UUID, offset: Int, for cameraID: UUID) -> Bool {
        guard offset != 0 else { return false }
        guard mutateCamera(cameraID, { camera in
            guard let currentIdx = camera.shotPresets.firstIndex(where: { $0.id == presetID }) else {
                return false
            }
            let targetIdx = currentIdx + offset
            guard camera.shotPresets.indices.contains(targetIdx) else { return false }
            let item = camera.shotPresets.remove(at: currentIdx)
            camera.shotPresets.insert(item, at: targetIdx)
            return true
        }) != nil else {
            return false
        }
        lastError = nil
        return true
    }

    /// Reorders all saved Shot Recall presets for `cameraID` according to `orderedIDs`.
    @discardableResult
    public func reorderShotPresets(for cameraID: UUID, orderedIDs: [UUID]) -> Bool {
        guard let existing = kit.cameras.first(where: { $0.id == cameraID })?.shotPresets,
              !existing.isEmpty
        else { return false }

        let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        var seen = Set<UUID>()
        var reordered: [ShotRecallPreset] = []
        for id in orderedIDs where seen.insert(id).inserted {
            if let preset = byID[id] {
                reordered.append(preset)
            }
        }
        for preset in existing where seen.insert(preset.id).inserted {
            reordered.append(preset)
        }
        guard reordered != existing else { return true }

        guard mutateCamera(cameraID, { camera in
            camera.shotPresets = reordered
            return true
        }) != nil else {
            return false
        }
        lastError = nil
        return true
    }

    /// Deletes one saved Shot Recall preset from `cameraID` with atomic persistence.
    @discardableResult
    public func deleteShotPreset(_ presetID: UUID, for cameraID: UUID) -> Bool {
        guard mutateCamera(cameraID, { camera in
            let originalCount = camera.shotPresets.count
            camera.shotPresets.removeAll { $0.id == presetID }
            return camera.shotPresets.count != originalCount
        }) != nil else {
            return false
        }
        sessions[cameraID]?.clearActiveShotPresetIfMatches(presetID)
        phoneSessions[cameraID]?.clearActiveShotPresetIfMatches(presetID)
        lastError = nil
        return true
    }

    /// Recalls a saved Shot Recall preset on `cameraID`, routing through its serial session gate.
    @discardableResult
    public func recallShotPreset(_ presetID: UUID, for cameraID: UUID) async -> ShotRecallResult {
        guard let camera = kit.cameras.first(where: { $0.id == cameraID }) else {
            return ShotRecallResult(
                presetID: presetID,
                presetName: "Shot",
                outcome: .blockedUnsupported("Camera not found in active show kit."),
                gimbalStage: .skipped(reason: "Not found"),
                lensOrZoomStage: .skipped(reason: "Not found"),
                summaryMessage: "Camera not found in active show kit."
            )
        }
        guard let preset = camera.shotPresets.first(where: { $0.id == presetID }) else {
            let reason = "Shot preset not found on \(camera.nickname)."
            return ShotRecallResult(
                presetID: presetID,
                presetName: "Shot",
                outcome: .failed(reason),
                gimbalStage: .skipped(reason: "Not found"),
                lensOrZoomStage: .skipped(reason: "Not found"),
                summaryMessage: reason
            )
        }
        if let dji = sessions[cameraID] {
            return await dji.recallShotPreset(preset)
        }
        if let phone = phoneSessions[cameraID] {
            return await phone.recallShotPreset(preset)
        }
        let cap = ShotRecallCapability.make(for: camera)
        return ShotRecallResult(
            presetID: preset.id,
            presetName: preset.name,
            outcome: .blockedUnsupported(cap.summaryReason),
            gimbalStage: .skipped(reason: "Unsupported"),
            lensOrZoomStage: .skipped(reason: "Unsupported"),
            summaryMessage: cap.summaryReason
        )
    }
}
