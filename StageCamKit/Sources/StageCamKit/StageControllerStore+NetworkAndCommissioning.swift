import Foundation

extension StageControllerStore {
    public func refreshLocalStationIP() {
        let current = transport.localStationAddress()
        if current != localStationIP {
            localStationIP = current
        }
    }

    /// Reads the stored `SHOW` Wi-Fi password from Keychain, propagating Keychain errors instead of
    /// silently collapsing them to an empty string.
    public func loadShowNetworkPassword() throws -> String? {
        try secrets.readSecret(account: Self.showPasswordAccount)
    }

    /// Reads the stored `SHOW` Wi-Fi password off `@MainActor` through `StageCamPersistenceActor`.
    public func loadShowNetworkPasswordAsync() async throws -> String? {
        try await persistenceActor.readSecret(account: Self.showPasswordAccount)
    }

    /// Saves `ssid` to the kit JSON and updates the Keychain password when `password` is non-nil.
    /// Passing `password: nil` leaves any existing Keychain entry untouched.
    @discardableResult
    public func saveShowNetwork(ssid: String, password: String?) -> Bool {
        if let loadError = showKitLoadError {
            lastError = "\(loadError) Retry loading or explicitly reset Show Kit before saving changes."
            return false
        }
        let trimmed = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = "Show network SSID cannot be empty."
            return false
        }
        var nextKit = kit
        nextKit.showNetworkSSID = trimmed
        do {
            // Write Keychain first so a Keychain failure never leaves show-kit.json diverged.
            if let password {
                if password.isEmpty {
                    try secrets.deleteSecret(account: Self.showPasswordAccount)
                } else {
                    try secrets.writeSecret(password, account: Self.showPasswordAccount)
                }
            }
            try persistence.save(nextKit)
            kit = nextKit
            lastError = nil
            return true
        } catch {
            lastError = "Failed to save show network settings: \(error.localizedDescription)"
            return false
        }
    }

    public func startBLEScan() {
        stopBLEScan()
        discoveredCameras.removeAll()
        lastError = nil
        isScanningBLE = true
        let stream = transport.scanBLE()
        bleScanTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                switch event {
                case .discovered(let found):
                    if let idx = self.discoveredCameras.firstIndex(where: { $0.id == found.id }) {
                        self.discoveredCameras[idx] = found
                    } else {
                        self.discoveredCameras.append(found)
                    }
                case .unavailable(let reason):
                    self.lastError = reason
                }
            }
            self?.isScanningBLE = false
        }
    }

    public func stopBLEScan() {
        bleScanTask?.cancel()
        bleScanTask = nil
        transport.stopBLEScan()
        isScanningBLE = false
    }

    /// Result of adding a camera, separating kit save from immediate LAN connection outcome.
    public struct AddCameraOutcome: Equatable, Sendable {
        public let camera: KitCamera
        public let connected: Bool
    }

    /// Commissions a discovered DJI camera onto the `SHOW` network over BLE, verifies its `07/07`
    /// LAN identity on the subnet (excluding sibling hosts), saves/upserts it in the kit, and
    /// connects its datalink.
    @discardableResult
    public func addCameraByCommissioning(
        _ discovered: DJIDiscoveredCamera,
        nickname: String,
        role: String
    ) async -> AddCameraOutcome? {
        guard !isCommissioning else {
            lastError = "A camera commissioning operation is already in progress."
            return nil
        }
        guard !directSoftAP.isDirectModeActive && !directSoftAP.state.isBusy else {
            lastError = "Disconnect Direct Camera Wi-Fi before commissioning cameras onto \(kit.showNetworkSSID)."
            return nil
        }

        stopBLEScan()
        stopPhoneBonjourBrowse()
        lastError = nil
        commissioningStatus = "Pairing with \(discovered.name) over Bluetooth — tap Accept on the camera screen if prompted…"
        defer { commissioningStatus = nil }

        let ssid = kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else {
            lastError = "Configure your Show Wi-Fi network name (SSID) first."
            return nil
        }
        do {
            _ = try loadShowNetworkPassword()
        } catch {
            lastError = "Could not read show network password from Keychain: \(error.localizedDescription)"
            return nil
        }

        let existingMatch = kit.cameras.first(where: { $0.bleIdentifier == discovered.id })
        if let existingMatch, restoringCameraIDs.contains(existingMatch.id) {
            lastError = "\(existingMatch.nickname) is currently restoring its Wi-Fi AP."
            return nil
        }
        if let existingMatch, let existingSession = sessions[existingMatch.id] {
            if existingSession.telemetry.recording.isConfirmedRecording {
                lastError = "\(existingMatch.nickname) is currently recording. Stop recording before re-joining it over Bluetooth."
                return nil
            }
            if existingSession.linkStatus.isConnected || existingSession.linkStatus.isAttemptingConnection {
                lastError = "\(existingMatch.nickname) is already connected on \(kit.showNetworkSSID)."
                return nil
            }
        }
        do {
            let result = try await bluetoothGate.withExclusiveAccess(
                onWaiting: { [weak self] in
                    self?.commissioningStatus = "Waiting for Bluetooth…"
                },
                operation: {
                    guard !self.directSoftAP.isDirectModeActive && !self.directSoftAP.state.isBusy else {
                        throw DirectSoftAPError.stationCommissioningForbiddenInDirectMode
                    }
                    let freshSSID = self.kit.showNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !freshSSID.isEmpty else {
                        throw DJIStationError.noLocalStationNetwork
                    }
                    let freshPassword = try self.loadShowNetworkPassword() ?? ""
                    let freshExcluded = self.claimedHosts(excludingCameraID: existingMatch?.id)
                    self.commissioningStatus = "Pairing with \(discovered.name) over Bluetooth — tap Accept on the camera screen if prompted…"
                    return try await self.transport.commissionToStation(
                        camera: discovered,
                        ssid: freshSSID,
                        password: freshPassword,
                        excludingHosts: freshExcluded,
                        progress: { [weak self] step in
                            self?.commissioningStatus = step
                        }
                    )
                }
            )

            let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)

            var saved: KitCamera
            if var existing = existingMatch {
                if !cleanName.isEmpty { existing.nickname = cleanName }
                if !cleanRole.isEmpty { existing.role = cleanRole }
                existing.modelName = discovered.modelName
                existing.modelId = discovered.modelId ?? existing.modelId
                existing.bleAdvertisedName = discovered.name
                existing.stationIdentity = result.stationIdentity
                existing.lastKnownHost = result.verifiedHost ?? existing.lastKnownHost
                existing.capabilities[.discover] = .confirmed
                existing.capabilities[.pair] = .confirmed
                if result.verifiedHost != nil {
                    existing.capabilities[.joinShowNetwork] = .confirmed
                }
                saved = existing
            } else {
                saved = KitCamera(
                    nickname: cleanName.isEmpty ? discovered.modelName : cleanName,
                    role: cleanRole,
                    family: .djiStation,
                    modelName: discovered.modelName,
                    modelId: discovered.modelId,
                    bleIdentifier: discovered.id,
                    bleAdvertisedName: discovered.name,
                    stationIdentity: result.stationIdentity,
                    lastKnownHost: result.verifiedHost,
                    capabilities: [
                        .discover: .confirmed,
                        .pair: .confirmed,
                        .joinShowNetwork: result.verifiedHost != nil ? .confirmed : .unknown,
                    ]
                )
            }

            upsertCamera(saved, replaceSession: existingMatch != nil)
            if let postJoinError = result.postJoinLANError {
                lastError = postJoinError.localizedDescription
                let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
                return AddCameraOutcome(camera: finalCamera, connected: false)
            }
            if let session = sessions[saved.id] {
                // Initial commissioning just ran BLE join; never trigger a second BLE join if LAN lags.
                await session.connect(explicitHost: result.verifiedHost, allowBLEFallback: false)
                let connected = session.linkStatus.isConnected
                if !connected, let err = session.lastError {
                    lastError = err
                }
                let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
                return AddCameraOutcome(camera: finalCamera, connected: connected)
            }
            return AddCameraOutcome(camera: saved, connected: false)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Manual IP fallback when a camera is already on `SHOW` or subnet discovery is unavailable.
    @discardableResult
    public func addCameraByManualIP(
        host: String,
        nickname: String,
        role: String,
        modelName: String = "Osmo Pocket 4 Pro"
    ) async -> AddCameraOutcome? {
        guard commissioningStatus == nil else { return nil }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidIPv4(trimmedHost) else {
            lastError = DJIStationError.invalidHost(trimmedHost).localizedDescription
            return nil
        }
        stopBLEScan()
        stopPhoneBonjourBrowse()
        lastError = nil
        commissioningStatus = "Connecting to \(trimmedHost)…"
        defer { commissioningStatus = nil }

        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingMatch = kit.cameras.first(where: {
            $0.family == .djiStation && $0.lastKnownHost == trimmedHost
        })

        let saved: KitCamera
        let replaceExistingSession: Bool
        if var existing = existingMatch {
            if existing.stationIdentity != nil {
                // Hard safety rule: never disconnect or hijack a camera that is actively recording
                // or connected with unknown recording state.
                if let existingSession = sessions[existing.id],
                   existingSession.telemetry.recording.isConfirmedRecording
                       || (existingSession.linkStatus.isConnected && existingSession.telemetry.recording == .unknown)
                {
                    lastError = "Stop \(existing.nickname) before reassigning \(trimmedHost)."
                    return nil
                }
                // N14: Disconnect the original BLE-paired session before releasing its stale DHCP
                // lease so it releases its active host claim while preserving `stationIdentity`.
                sessions[existing.id]?.disconnect()
                if let oldIdx = kit.cameras.firstIndex(where: { $0.id == existing.id }) {
                    var released = kit.cameras[oldIdx]
                    released.lastKnownHost = nil
                    kit.cameras[oldIdx] = released
                    sessions[released.id]?.applyMetadataUpdate(released)
                }
                saved = KitCamera(
                    nickname: cleanName.isEmpty ? modelName : cleanName,
                    role: cleanRole,
                    family: .djiStation,
                    modelName: modelName,
                    lastKnownHost: trimmedHost,
                    capabilities: [:]
                )
                replaceExistingSession = false
            } else {
                let previousBLEIdentifier = existing.bleIdentifier
                let modelChanged = existing.modelName != modelName
                // N14: Verify gear-inventory invalidation persists BEFORE reusing the UUID so
                // stale capability evidence cannot resurrect across an app restart.
                if gearInventoryLoadError != nil {
                    lastError = "Reload or reset Gear Inventory before replacing \(existing.nickname) at \(trimmedHost)."
                    return nil
                }
                let previousInventory = gearInventory
                guard clearGearInventoryVerification(
                    cameraID: existing.id,
                    bleIdentifier: previousBLEIdentifier,
                    clearBLEIdentifier: true,
                    resetCatalogModel: modelChanged,
                    persistImmediately: true
                ) else {
                    gearInventory = previousInventory
                    return nil
                }
                if !cleanName.isEmpty { existing.nickname = cleanName }
                if !cleanRole.isEmpty { existing.role = cleanRole }
                existing.modelName = modelName
                // N14: Manual-IP reuse of a DHCP address does not verify hardware identity;
                // clear stale capability evidence and prior unverified metadata before reconnecting.
                existing.modelId = nil
                existing.bleIdentifier = nil
                existing.bleAdvertisedName = nil
                existing.capabilities = [:]
                existing.lastTestedAt = nil
                existing.firmwareWhenTested = nil
                saved = existing
                replaceExistingSession = true
            }
        } else {
            saved = KitCamera(
                nickname: cleanName.isEmpty ? modelName : cleanName,
                role: cleanRole,
                family: .djiStation,
                modelName: modelName,
                lastKnownHost: trimmedHost,
                capabilities: [:]
            )
            replaceExistingSession = false
        }
        upsertCamera(saved, replaceSession: replaceExistingSession)
        if let session = sessions[saved.id] {
            await session.connect(explicitHost: trimmedHost, allowBLEFallback: false)
            let connected = session.linkStatus.isConnected
            if !connected, let err = session.lastError {
                lastError = err
            }
            let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
            return AddCameraOutcome(camera: finalCamera, connected: connected)
        }
        return AddCameraOutcome(camera: saved, connected: false)
    }

    // MARK: - iPhone Camera Node Discovery & Management

    public func startPhoneBonjourBrowse() {
        stopPhoneBonjourBrowse()
        guard let phoneTransport else {
            lastError = PhoneCameraTransportError.transportUnavailable.localizedDescription
            return
        }
        discoveredPhoneNodes.removeAll()
        lastError = nil
        isBrowsingPhoneNodes = true
        let stream = phoneTransport.browseBonjour()
        phoneBrowseTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                switch event {
                case .discovered(let node):
                    if let idx = self.discoveredPhoneNodes.firstIndex(where: { $0.serviceName == node.serviceName }) {
                        self.discoveredPhoneNodes[idx] = node
                    } else {
                        self.discoveredPhoneNodes.append(node)
                    }
                case .removed(let name):
                    self.discoveredPhoneNodes.removeAll { $0.serviceName == name }
                case .unavailable(let reason):
                    self.lastError = reason
                }
            }
            self?.isBrowsingPhoneNodes = false
        }
    }

    public func stopPhoneBonjourBrowse() {
        phoneBrowseTask?.cancel()
        phoneBrowseTask = nil
        phoneTransport?.stopBonjourBrowse()
        isBrowsingPhoneNodes = false
    }

    /// Adds or updates an iPhone Camera Node discovered over Bonjour (`_stagecam._tcp`).
    @discardableResult
    public func addPhoneCameraFromDiscovery(
        _ node: PhoneCameraDiscoveredNode,
        nickname: String,
        role: String,
        authToken: String? = nil
    ) async -> AddCameraOutcome? {
        guard commissioningStatus == nil else { return nil }
        guard phoneTransport != nil else {
            lastError = PhoneCameraTransportError.transportUnavailable.localizedDescription
            return nil
        }
        stopPhoneBonjourBrowse()
        lastError = nil
        commissioningStatus = "Connecting to \(node.displayName)…"
        defer { commissioningStatus = nil }

        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)

        // Match strictly by durable `nodeID` when both sides have one so a different iPhone using
        // the same Bonjour service name never inherits another unit's hardware verification.
        let existingMatch = kit.cameras.first(where: { cam in
            guard cam.family == .iPhoneCamera else { return false }
            if let incomingID = node.nodeID, let savedID = cam.phoneNodeID {
                return incomingID == savedID
            }
            if node.nodeID != nil, cam.phoneNodeID == nil {
                return cam.bonjourServiceName == node.serviceName && !cam.isHardwareVerified
            }
            return cam.bonjourServiceName == node.serviceName && cam.phoneNodeID == nil
        })

        var saved: KitCamera
        if var existing = existingMatch {
            if !cleanName.isEmpty { existing.nickname = cleanName }
            if !cleanRole.isEmpty { existing.role = cleanRole }
            existing.modelName = node.modelName
            existing.bonjourServiceName = node.serviceName
            existing.phoneNodeID = node.nodeID ?? existing.phoneNodeID
            if let host = node.host, Self.isValidIPv4(host) {
                existing.lastKnownHost = host
            }
            if let port = node.port, port > 0 {
                existing.lastKnownPort = port
            }
            existing.capabilities[.discover] = .confirmed
            saved = existing
        } else {
            saved = KitCamera(
                nickname: cleanName.isEmpty ? node.displayName : cleanName,
                role: cleanRole,
                family: .iPhoneCamera,
                modelName: node.modelName,
                lastKnownHost: node.host,
                lastKnownPort: node.port ?? PhoneCameraProtocol.defaultPort,
                bonjourServiceName: node.serviceName,
                phoneNodeID: node.nodeID,
                capabilities: [.discover: .confirmed]
            )
        }

        if let authToken {
            savePhoneAuthToken(authToken, for: saved.id)
        }

        upsertCamera(saved, replaceSession: existingMatch != nil)
        if let session = phoneSessions[saved.id] {
            await session.connect(explicitHost: node.host, explicitPort: node.port)
            let connected = session.linkStatus.isConnected
            if !connected, let err = session.lastError {
                lastError = err
            }
            let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
            return AddCameraOutcome(camera: finalCamera, connected: connected)
        }
        return AddCameraOutcome(camera: saved, connected: false)
    }

    /// Manual IP:port fallback for adding an iPhone Camera Node when Bonjour is unavailable.
    @discardableResult
    public func addPhoneCameraByManualIP(
        host: String,
        port: UInt16 = PhoneCameraProtocol.defaultPort,
        nickname: String,
        role: String,
        authToken: String? = nil
    ) async -> AddCameraOutcome? {
        guard commissioningStatus == nil else { return nil }
        guard phoneTransport != nil else {
            lastError = PhoneCameraTransportError.transportUnavailable.localizedDescription
            return nil
        }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidIPv4(trimmedHost) else {
            lastError = PhoneCameraTransportError.invalidHost(trimmedHost).localizedDescription
            return nil
        }
        guard port > 0 else {
            lastError = PhoneCameraTransportError.invalidPort(port).localizedDescription
            return nil
        }

        stopPhoneBonjourBrowse()
        lastError = nil
        commissioningStatus = "Connecting to \(trimmedHost):\(port)…"
        defer { commissioningStatus = nil }

        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingMatch = kit.cameras.first(where: {
            $0.family == .iPhoneCamera && $0.lastKnownHost == trimmedHost
        })

        let saved: KitCamera
        let replaceExistingSession: Bool
        if var existing = existingMatch {
            if existing.phoneNodeID != nil {
                // Hard safety rule: never disconnect or hijack a phone node that is recording or
                // connected in unknown recording state.
                if let existingSession = phoneSessions[existing.id],
                   existingSession.telemetry.recording.isConfirmedRecording
                       || (existingSession.linkStatus.isConnected && existingSession.telemetry.recording == .unknown)
                {
                    lastError = "Stop \(existing.nickname) before reassigning \(trimmedHost)."
                    return nil
                }
                // N14: Disconnect the original phone session BEFORE releasing its DHCP lease so
                // any pending reconnect cannot transmit its Keychain token to a replacement phone.
                phoneSessions[existing.id]?.disconnect()
                if let oldIdx = kit.cameras.firstIndex(where: { $0.id == existing.id }) {
                    var released = kit.cameras[oldIdx]
                    released.lastKnownHost = nil
                    kit.cameras[oldIdx] = released
                    phoneSessions[released.id]?.applyMetadataUpdate(released)
                }
                saved = KitCamera(
                    nickname: cleanName.isEmpty ? "iPhone Camera" : cleanName,
                    role: cleanRole,
                    family: .iPhoneCamera,
                    modelName: "iPhone",
                    lastKnownHost: trimmedHost,
                    lastKnownPort: port,
                    capabilities: [:]
                )
                replaceExistingSession = false
            } else {
                // N14: Verify Keychain credential cleanup and inventory invalidation BEFORE
                // reusing an identity-free manual-IP UUID so a replacement phone never receives
                // the previous phone's saved passcode or inherits stale Verified badges.
                if gearInventoryLoadError != nil {
                    lastError = "Reload or reset Gear Inventory before replacing \(existing.nickname) at \(trimmedHost)."
                    return nil
                }
                do {
                    try updatePhoneAuthTokenOrThrow(authToken, for: existing.id)
                } catch {
                    lastError = "Unable to update phone passcode before connecting: \(error.localizedDescription)"
                    return nil
                }
                let previousInventory = gearInventory
                guard clearGearInventoryVerification(
                    cameraID: existing.id,
                    bleIdentifier: existing.bleIdentifier,
                    clearBLEIdentifier: false,
                    resetCatalogModel: false,
                    persistImmediately: true
                ) else {
                    gearInventory = previousInventory
                    return nil
                }
                if !cleanName.isEmpty { existing.nickname = cleanName }
                if !cleanRole.isEmpty { existing.role = cleanRole }
                existing.lastKnownPort = port
                existing.bonjourServiceName = nil
                existing.capabilities = [:]
                existing.lastTestedAt = nil
                existing.firmwareWhenTested = nil
                saved = existing
                replaceExistingSession = true
            }
        } else {
            saved = KitCamera(
                nickname: cleanName.isEmpty ? "iPhone Camera" : cleanName,
                role: cleanRole,
                family: .iPhoneCamera,
                modelName: "iPhone",
                lastKnownHost: trimmedHost,
                lastKnownPort: port,
                capabilities: [:]
            )
            replaceExistingSession = false
        }

        if !replaceExistingSession, let authToken {
            do {
                try updatePhoneAuthTokenOrThrow(authToken, for: saved.id)
            } catch {
                lastError = "Unable to save phone passcode before connecting: \(error.localizedDescription)"
                return nil
            }
        }

        upsertCamera(saved, replaceSession: replaceExistingSession)
        if let session = phoneSessions[saved.id] {
            await session.connect(explicitHost: trimmedHost, explicitPort: port)
            let connected = session.linkStatus.isConnected
            if !connected, let err = session.lastError {
                lastError = err
            }
            let finalCamera = kit.cameras.first(where: { $0.id == saved.id }) ?? saved
            // N14 deduplication: if the newly connected manual-IP phone authenticated with the
            // exact same durable `phoneNodeID` as an existing phone entry (e.g., operator re-added
            // the same reachable phone manually), merge back into the original UUID so duplicate
            // entries with identical `phoneNodeID` never accumulate.
            if connected,
               let authenticatedNodeID = finalCamera.phoneNodeID,
               let existingIdx = kit.cameras.firstIndex(where: {
                   $0.id != saved.id && $0.family == .iPhoneCamera && $0.phoneNodeID == authenticatedNodeID
               })
            {
                let originalID = kit.cameras[existingIdx].id
                session.disconnect()
                phoneSessions.removeValue(forKey: saved.id)
                kit.cameras.removeAll { $0.id == saved.id }
                gearInventory.units.removeAll { $0.id == saved.id }
                try? secrets.deleteSecret(account: Self.phoneAuthAccount(for: saved.id))

                guard let refreshedIdx = kit.cameras.firstIndex(where: { $0.id == originalID }) else {
                    return AddCameraOutcome(camera: finalCamera, connected: false)
                }
                var mergedOriginal = kit.cameras[refreshedIdx]
                if !cleanName.isEmpty { mergedOriginal.nickname = cleanName }
                if !cleanRole.isEmpty { mergedOriginal.role = cleanRole }
                mergedOriginal.lastKnownHost = trimmedHost
                mergedOriginal.lastKnownPort = port
                mergedOriginal.modelName = finalCamera.modelName
                kit.cameras[refreshedIdx] = mergedOriginal
                if let authToken {
                    try? updatePhoneAuthTokenOrThrow(authToken, for: originalID)
                }
                phoneSessions[originalID]?.applyMetadataUpdate(mergedOriginal)
                persistKit()
                _ = reconcileGearInventory()
                virtualSwitcher?.reconcileCameras()
                if let originalSession = phoneSessions[originalID] {
                    await originalSession.connect(explicitHost: trimmedHost, explicitPort: port)
                    let reconnected = originalSession.linkStatus.isConnected
                    if !reconnected, let err = originalSession.lastError {
                        lastError = err
                    }
                    let mergedFinal = kit.cameras.first(where: { $0.id == originalID }) ?? mergedOriginal
                    return AddCameraOutcome(camera: mergedFinal, connected: reconnected)
                }
                return AddCameraOutcome(camera: mergedOriginal, connected: false)
            }
            return AddCameraOutcome(camera: finalCamera, connected: connected)
        }
        return AddCameraOutcome(camera: saved, connected: false)
    }

    private func updatePhoneAuthTokenOrThrow(_ token: String?, for cameraID: UUID) throws {
        let account = Self.phoneAuthAccount(for: cameraID)
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            try secrets.deleteSecret(account: account)
        } else {
            try secrets.writeSecret(trimmed, account: account)
        }
    }

    public func savePhoneAuthToken(_ token: String, for cameraID: UUID) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = Self.phoneAuthAccount(for: cameraID)
        if trimmed.isEmpty {
            try? secrets.deleteSecret(account: account)
        } else {
            try? secrets.writeSecret(trimmed, account: account)
        }
    }

    public func loadPhoneAuthToken(for cameraID: UUID) -> String? {
        try? secrets.readSecret(account: Self.phoneAuthAccount(for: cameraID))
    }

    /// Edits an existing camera's nickname, role, and optional manual IP without re-commissioning.
    /// Clears hardware-verified evidence when an identity-free camera changes host so an untested
    /// camera body is never treated as verified.
    @discardableResult
    public func updateCamera(
        _ id: UUID,
        nickname: String,
        role: String,
        host: String?,
        port: UInt16? = nil,
        allowMixedFrameRateOverride: Bool? = nil
    ) -> Bool {
        guard !restoringCameraIDs.contains(id) else {
            lastError = "Wait for AP restoration to finish before editing this camera."
            return false
        }
        guard let idx = kit.cameras.firstIndex(where: { $0.id == id }) else { return false }
        let previous = kit.cameras[idx]
        var updated = previous
        let cleanName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty {
            updated.nickname = cleanName
        }
        updated.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        if let allowMixedFrameRateOverride {
            updated.allowMixedFrameRateOverride = allowMixedFrameRateOverride
        }
        var hostChangedWithoutIdentity = false
        if let port, port > 0 {
            updated.lastKnownPort = port
        }
        if let host {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                updated.lastKnownHost = nil
            } else {
                guard Self.isValidIPv4(trimmed) else {
                    lastError = DJIStationError.invalidHost(trimmed).localizedDescription
                    return false
                }
                updated.lastKnownHost = trimmed
            }
            if updated.stationIdentity == nil && updated.phoneNodeID == nil && updated.lastKnownHost != previous.lastKnownHost {
                updated.capabilities = [:]
                updated.lastTestedAt = nil
                updated.firmwareWhenTested = nil
                hostChangedWithoutIdentity = true
            }
        }
        kit.cameras[idx] = updated
        guard persistKit() else {
            kit.cameras[idx] = previous
            return false
        }
        sessions[id]?.applyMetadataUpdate(updated)
        phoneSessions[id]?.applyMetadataUpdate(updated)
        if hostChangedWithoutIdentity {
            if !clearGearInventoryVerification(
                cameraID: id,
                bleIdentifier: updated.bleIdentifier,
                clearBLEIdentifier: false,
                resetCatalogModel: false,
                persistImmediately: true
            ) {
                return true
            }
        }
        lastError = nil
        return true
    }

    @discardableResult
    private func clearGearInventoryVerification(
        cameraID: UUID,
        bleIdentifier: UUID?,
        clearBLEIdentifier: Bool,
        resetCatalogModel: Bool,
        persistImmediately: Bool
    ) -> Bool {
        guard let unitIdx = gearInventory.units.firstIndex(where: {
            $0.id == cameraID || (bleIdentifier != nil && $0.bleIdentifier == bleIdentifier)
        }) else { return true }
        gearInventory.units[unitIdx].verifiedCapabilities = [:]
        gearInventory.units[unitIdx].verifiedAt = nil
        gearInventory.units[unitIdx].verifiedFirmware = nil
        gearInventory.units[unitIdx].lastSeenFirmware = nil
        if clearBLEIdentifier {
            gearInventory.units[unitIdx].bleIdentifier = nil
        }
        if resetCatalogModel {
            gearInventory.units[unitIdx].catalogModelID = ""
            gearInventory.units[unitIdx].modelNameFallback = ""
        }
        if persistImmediately, gearInventoryLoadError == nil {
            return persistGearInventory()
        }
        return true
    }

    public func connectCamera(_ id: UUID) async {
        refreshLocalStationIP()
        guard !restoringCameraIDs.contains(id) else {
            lastError = "Wait for AP restoration to finish before connecting."
            return
        }
        if let dji = sessions[id] {
            await dji.connect()
        } else if let phone = phoneSessions[id] {
            await phone.connect()
        }
        restoreRememberedInlinePreviewsIfSafe(for: id)
    }

    public func disconnectCamera(_ id: UUID) {
        previewCoordinator.disconnectCameraPreview(for: id) {
            sessions[id]?.disconnect()
            phoneSessions[id]?.disconnect()
        }
        timecodeJam.invalidatePreRollJam()
    }

    private func restoreAccessPointSafetyBlockReason(
        for id: UUID,
        nickname _: String
    ) -> String? {
        sessions[id]?.accessPointRestoreBlockReason()
    }

    /// Removes a camera from the kit without stopping any active recording.
    /// When `restoreAccessPoint` is `true`, refuses to disconnect or restore AP unless the camera
    /// is confirmed stopped and idle, runs BLE AP restoration first, and retains the camera if
    /// restoration fails so the operator keeps its Bluetooth identifier to retry or remove anyway.
    @discardableResult
    public func removeCamera(_ id: UUID, restoreAccessPoint: Bool = false) async -> Bool {
        guard !restoringCameraIDs.contains(id) else {
            lastError = "AP restoration is already in progress for this camera."
            return false
        }
        guard let saved = kit.cameras.first(where: { $0.id == id }) else { return false }
        if restoreAccessPoint, saved.bleIdentifier != nil,
           let blockReason = restoreAccessPointSafetyBlockReason(for: id, nickname: saved.nickname)
        {
            lastError = blockReason
            return false
        }
        restoringCameraIDs.insert(id)
        defer { restoringCameraIDs.remove(id) }

        if restoreAccessPoint, let bleID = saved.bleIdentifier {
            var safetyBlockReason: String?
            let restored: Bool
            do {
                restored = try await bluetoothGate.withExclusiveAccess {
                    if let reason = self.restoreAccessPointSafetyBlockReason(
                        for: id,
                        nickname: saved.nickname
                    ) {
                        safetyBlockReason = reason
                        return false
                    }
                    self.sessions[id]?.disconnect()
                    return await self.transport.restoreAccessPoint(
                        bleIdentifier: bleID,
                        name: saved.bleAdvertisedName ?? saved.modelName,
                        modelId: saved.modelId
                    )
                }
            } catch {
                restored = false
            }
            if let safetyBlockReason {
                lastError = safetyBlockReason
                return false
            }
            if !restored {
                lastError = "Could not restore \(saved.nickname)'s Wi-Fi AP over Bluetooth. Camera was kept so you can retry or remove without AP restore."
                return false
            }
        } else {
            sessions[id]?.disconnect()
        }

        // Disconnect again in case anything raced before removal.
        sessions[id]?.disconnect()
        phoneSessions[id]?.disconnect()
        let previousCameras = kit.cameras
        let previousPaneOrder = kit.woodstockPaneOrder
        let previousStagePlot = kit.stagePlot
        kit.cameras.removeAll { $0.id == id }
        kit.woodstockPaneOrder.removeAll { $0 == id }
        kit.stagePlot.removePlacement(for: id)
        guard persistKit() else {
            kit.cameras = previousCameras
            kit.woodstockPaneOrder = previousPaneOrder
            kit.stagePlot = previousStagePlot
            return false
        }
        sessions.removeValue(forKey: id)
        phoneSessions.removeValue(forKey: id)
        if saved.family == .iPhoneCamera {
            try? secrets.deleteSecret(account: Self.phoneAuthAccount(for: id))
        }
        previewCoordinator.handleCameraRemoved(id)
        timecodeJam.invalidatePreRollJam()
        liveDirector.handleCameraRemoved(id)
        virtualSwitcher.handleCameraRemoved(id)
        gimbalAutoAim.clearUndoSnapshot(for: id)
        handleAlertTelemetryChanged()
        lastError = nil
        return true
    }

    @discardableResult
    public func restoreAccessPoint(for id: UUID) async -> Bool {
        guard !restoringCameraIDs.contains(id) else {
            lastError = "AP restoration is already in progress for this camera."
            return false
        }
        guard let saved = kit.cameras.first(where: { $0.id == id }),
            let bleID = saved.bleIdentifier
        else {
            lastError = "Camera has no saved Bluetooth identifier for AP restore."
            return false
        }
        if let blockReason = restoreAccessPointSafetyBlockReason(for: id, nickname: saved.nickname) {
            lastError = blockReason
            return false
        }
        restoringCameraIDs.insert(id)
        defer { restoringCameraIDs.remove(id) }

        var safetyBlockReason: String?
        let ok: Bool
        do {
            ok = try await bluetoothGate.withExclusiveAccess {
                if let reason = self.restoreAccessPointSafetyBlockReason(
                    for: id,
                    nickname: saved.nickname
                ) {
                    safetyBlockReason = reason
                    return false
                }
                self.sessions[id]?.disconnect()
                return await self.transport.restoreAccessPoint(
                    bleIdentifier: bleID,
                    name: saved.bleAdvertisedName ?? saved.modelName,
                    modelId: saved.modelId
                )
            }
        } catch {
            ok = false
        }
        if let safetyBlockReason {
            lastError = safetyBlockReason
            return false
        }
        if !ok {
            lastError = "Could not restore \(saved.nickname) to its own Wi-Fi AP."
        }
        return ok
    }

    /// Connects all offline cameras using a two-phase strategy:
    /// 1. Parallel LAN fast-path (`allowBLEFallback: false`) so cameras already on the show Wi-Fi
    ///    come online together in 1-2 seconds without contending over CoreBluetooth.
    /// 2. Serial Bluetooth-to-Wi-Fi fallback (`allowBLEFallback: true`) one camera at a time for
    ///    any camera that still needs commissioning after a power cycle.
    public func connectAllOffline() async {
        refreshLocalStationIP()
        guard !isConnectingAll, !isCommissioning else { return }
        let djiCandidates = orderedSessions.filter {
            !$0.linkStatus.isConnected
                && !$0.linkStatus.isAttemptingConnection
                && !isRestoringCamera($0.cameraID)
        }
        let phoneCandidates = kit.cameras.compactMap { phoneSessions[$0.id] }.filter {
            !$0.linkStatus.isConnected
                && !$0.linkStatus.isAttemptingConnection
                && !isRestoringCamera($0.cameraID)
        }
        let totalCount = djiCandidates.count + phoneCandidates.count
        guard totalCount > 0 else { return }

        isConnectingAll = true
        lastError = nil
        activityLog.append("connectAll", "starting for \(totalCount) offline camera(s)", severity: .info)

        // Phase 1: parallel LAN fast-path across both DJI and iPhone Camera Nodes.
        let djiLanTasks: [Task<Void, Never>] = djiCandidates.map { session in
            Task { @MainActor in
                await session.connect(explicitHost: nil, allowBLEFallback: false)
            }
        }
        let phoneTasks: [Task<Void, Never>] = phoneCandidates.map { session in
            Task { @MainActor in
                await session.connect()
            }
        }
        for task in djiLanTasks {
            await task.value
        }
        for task in phoneTasks {
            await task.value
        }

        // Phase 2: serial BLE fallback for DJI cameras still offline with a saved Bluetooth identifier.
        for session in djiCandidates {
            guard !Task.isCancelled else { break }
            guard !session.linkStatus.isConnected,
                  !session.linkStatus.isAttemptingConnection,
                  !isRestoringCamera(session.cameraID),
                  session.camera.bleIdentifier != nil
            else { continue }
            await session.connect(explicitHost: nil, allowBLEFallback: true)
        }

        let onlineNow = djiCandidates.filter { $0.linkStatus.isConnected }.count
            + phoneCandidates.filter { $0.linkStatus.isConnected }.count
        if onlineNow == totalCount {
            notifications.dismissPinnedAlerts(dedupeKey: "connectAll-partial")
            notifications.post(
                category: "connectAll",
                message: "Connected \(onlineNow)/\(totalCount) camera\(totalCount == 1 ? "" : "s")",
                severity: .info,
                logToStore: true
            )
        } else {
            let offlineCount = totalCount - onlineNow
            notifications.post(
                category: "connectAll",
                message: "Connected \(onlineNow)/\(totalCount) cameras — \(offlineCount) still offline.",
                severity: .warning,
                dedupeKey: "connectAll-partial",
                logToStore: true
            )
        }
        isConnectingAll = false
        restoreRememberedInlinePreviewsIfSafe()
    }

    internal func upsertCamera(_ saved: KitCamera, replaceSession: Bool) {
        if let idx = kit.cameras.firstIndex(where: { $0.id == saved.id }) {
            kit.cameras[idx] = saved
        } else {
            kit.cameras.append(saved)
        }
        var didReplaceSession = false
        switch saved.family {
        case .djiStation:
            if replaceSession {
                didReplaceSession = true
                takeCoordinator.clearParticipantToken(for: saved.id)
                previewCoordinator.clearPreviewStateForSessionReplacement(saved.id)
                sessions[saved.id]?.disconnect()
                sessions[saved.id] = makeSession(for: saved)
            } else if sessions[saved.id] == nil {
                sessions[saved.id] = makeSession(for: saved)
            }
        case .iPhoneCamera:
            if replaceSession {
                didReplaceSession = true
                takeCoordinator.clearParticipantToken(for: saved.id)
                previewCoordinator.clearPreviewStateForSessionReplacement(saved.id)
                phoneSessions[saved.id]?.disconnect()
                if let created = makePhoneSession(for: saved) {
                    phoneSessions[saved.id] = created
                }
            } else if phoneSessions[saved.id] == nil, let created = makePhoneSession(for: saved) {
                phoneSessions[saved.id] = created
            }
        default:
            break
        }
        if didReplaceSession {
            refreshLivePreviewPolicies()
        }
        persistKit()
        _ = reconcileGearInventory()
        virtualSwitcher?.reconcileCameras()
    }

    internal func claimedHosts(excludingCameraID excludedID: UUID? = nil) -> Set<String> {
        var hosts = Set<String>()
        for (id, session) in sessions where id != excludedID {
            if case .connected(let host) = session.linkStatus {
                hosts.insert(host)
            }
        }
        for (id, session) in phoneSessions where id != excludedID {
            if case .connected(let host) = session.linkStatus {
                hosts.insert(host)
            }
        }
        return hosts
    }

    /// Strict dotted-quad IPv4 check matching `inet_pton` (ASCII digits only, no signs or leading zeros).
    public static func isValidIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return false }
            guard part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return false }
            if part.count > 1, part.first == "0" { return false }
            guard let num = Int(part), (0...255).contains(num) else { return false }
            octets.append(num)
        }
        return octets[0] > 0 && octets[0] < 224 && octets[0] != 127
    }
}
