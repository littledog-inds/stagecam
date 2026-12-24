import StageCamKit
import SwiftUI

/// Dark-auditorium Owned-Unit Gear Inventory & Supported Camera Catalog browser.
/// Reconciles live show-kit telemetry non-destructively while preserving serials, notes, and retired units.
struct GearInventoryView: View {
    let store: StageControllerStore
    @State private var showingAddSheet = false
    @State private var unitToRetire: OwnedCameraUnit?
    @State private var confirmResetInventory = false

    private var units: [OwnedCameraUnit] {
        store.gearInventory.units
    }

    var body: some View {
        Form {
            if let loadError = store.gearInventoryLoadError {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Saved Gear Inventory Locked", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(loadError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Writes are paused to protect your saved file. Retry loading or explicitly reset from the active show kit.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button {
                                _ = store.retryLoadGearInventory()
                            } label: {
                                Text("Retry Load")
                                    .consoleSingleLinePill()
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            Button(role: .destructive) {
                                confirmResetInventory = true
                            } label: {
                                Text("Reset from Active Kit")
                                    .consoleSingleLinePill()
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                if units.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No owned camera units recorded yet.")
                            .font(.subheadline.weight(.semibold))
                        Text("Commissioned cameras sync automatically here, or add spare and manual cameras directly from the catalog.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else {
                    ForEach(units) { unit in
                        let inActiveKit = store.isUnitInActiveKit(unit)
                        NavigationLink {
                            OwnedUnitDetailView(store: store, unitID: unit.id)
                        } label: {
                            OwnedUnitRow(
                                unit: unit,
                                catalog: store.cameraCatalog,
                                firmwareCatalog: store.firmwareCatalog,
                                isInActiveKit: inActiveKit
                            )
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !inActiveKit {
                                Button("Retire", role: .destructive) {
                                    unitToRetire = unit
                                }
                            }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Owned Units (\(units.count))")
                        .monospacedDigit()
                    Spacer()
                    Button {
                        _ = store.reconcileGearInventory()
                    } label: {
                        Label("Sync Live", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .consoleAccessibleHitTarget()
                    }
                    .textCase(nil)
                }
            } footer: {
                Text("Sync Live pulls firmware, BLE identifiers, and verified capabilities from active sessions without clearing serial numbers, notes, or retired bodies.")
            }

            Section {
                NavigationLink {
                    CameraCatalogReferenceView(catalog: store.cameraCatalog)
                } label: {
                    HStack {
                        Label("Supported Camera Catalog", systemImage: "books.vertical")
                        Spacer()
                        Text("\(store.cameraCatalog.models.count) models")
                            .font(.caption.monospaced().monospacedDigit())
                            .foregroundStyle(.secondary)
                            .consoleSingleLinePill()
                    }
                }
                LabeledContent("Catalog Date", value: store.cameraCatalog.catalogDate)
            } header: {
                Text("Reference Catalog")
            }
        }
        .consoleFormStyle(dimmed: store.isAuditoriumDimActive)
        .navigationTitle("Gear Inventory")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingAddSheet = true
                } label: {
                    Label("Add Unit", systemImage: "plus")
                }
                .disabled(store.gearInventoryLoadError != nil)
            }
        }
        .onAppear {
            _ = store.reconcileGearInventory()
        }
        .sheet(isPresented: $showingAddSheet) {
            AddOwnedUnitSheet(store: store)
        }
        .confirmationDialog(
            "Retire \(unitToRetire?.nickname ?? "camera unit")?",
            isPresented: Binding(
                get: { unitToRetire != nil },
                set: { if !$0 { unitToRetire = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = unitToRetire {
                Button("Remove from Gear Inventory", role: .destructive) {
                    _ = store.removeOwnedUnit(target.id)
                    unitToRetire = nil
                }
            }
            Button("Cancel", role: .cancel) {
                unitToRetire = nil
            }
        } message: {
            Text("Removes this unit record from Gear Inventory without affecting any active recording.")
        }
        .confirmationDialog(
            "Reset Gear Inventory from Active Kit?",
            isPresented: $confirmResetInventory,
            titleVisibility: .visible
        ) {
            Button("Overwrite Saved Inventory", role: .destructive) {
                _ = store.resetGearInventoryFromActiveKit()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces the unreadable gear-inventory.json file with units from the active show kit.")
        }
        .preferredColorScheme(.dark)
    }
}

private struct OwnedUnitRow: View {
    let unit: OwnedCameraUnit
    let catalog: CameraCatalog
    let firmwareCatalog: FirmwareCatalog
    let isInActiveKit: Bool

    private var entry: CameraCatalogEntry? {
        unit.catalogEntry(in: catalog)
    }

    private var fwStatus: FirmwareStatus {
        unit.firmwareStatus(using: firmwareCatalog, catalog: catalog)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(unit.nickname)
                    .font(.subheadline.weight(.semibold))
                    .consoleTailTruncatingLabel()
                Spacer()
                VerificationBadge(
                    isVerified: unit.isHardwareVerified,
                    drifted: unit.hasFirmwareDriftedSinceVerification
                )
            }

            HStack(spacing: 6) {
                Text(unit.resolvedModelName(in: catalog))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .consoleTailTruncatingLabel()
                if !isInActiveKit {
                    Text("Not in active kit")
                        .font(.caption2.weight(.medium))
                        .consoleSingleLinePill()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(.secondary)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    if let serial = unit.serialNumber {
                        Label(serial, systemImage: "barcode")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .consoleTailTruncatingLabel()
                    }
                    FirmwareStatusChip(status: fwStatus)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if let serial = unit.serialNumber {
                        Label(serial, systemImage: "barcode")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .consoleTailTruncatingLabel()
                    }
                    FirmwareStatusChip(status: fwStatus)
                }
            }

            if let entry, !entry.capabilities.summaryBadges.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(entry.capabilities.summaryBadges, id: \.self) { badge in
                            Text(badge)
                                .font(.caption2)
                                .consoleSingleLinePill()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.07), in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct OwnedUnitDetailView: View {
    let store: StageControllerStore
    let unitID: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var nickname = ""
    @State private var serialNumber = ""
    @State private var macAddress = ""
    @State private var notes = ""
    @State private var selectedCatalogID = ""
    @State private var initialized = false
    @State private var confirmRetire = false
    @State private var savedBanner = false

    private var unit: OwnedCameraUnit? {
        store.gearInventory.units.first(where: { $0.id == unitID })
    }

    private var selectedEntry: CameraCatalogEntry? {
        store.cameraCatalog.model(id: selectedCatalogID) ?? unit?.catalogEntry(in: store.cameraCatalog)
    }

    private var hasUnsavedChanges: Bool {
        guard let unit else { return false }
        let cleanNick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSerial = serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMAC = macAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanNick != unit.nickname
            || cleanSerial != (unit.serialNumber ?? "")
            || cleanMAC != (unit.macAddress ?? "")
            || cleanNotes != unit.notes
            || selectedCatalogID != unit.catalogModelID
    }

    var body: some View {
        Form {
            if let unit {
                Section("Unit Identity") {
                    TextField("Nickname", text: $nickname)
                        .autocorrectionDisabled()
                    Picker("Catalog Model", selection: $selectedCatalogID) {
                        if store.cameraCatalog.model(id: selectedCatalogID) == nil {
                            Text(unit.resolvedModelName(in: store.cameraCatalog))
                                .tag(selectedCatalogID)
                        }
                        ForEach(store.cameraCatalog.models) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .disabled(store.isUnitInActiveKit(unit))
                    TextField("Serial Number", text: $serialNumber)
                        .font(.subheadline.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                    TextField("MAC Address (optional)", text: $macAddress)
                        .font(.subheadline.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                    if let bleID = unit.bleIdentifier {
                        LabeledContent("BLE Identifier") {
                            Text(bleID.uuidString)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    if let lastSeen = unit.lastSeenAt {
                        LabeledContent("Last Seen", value: lastSeen.formatted(date: .abbreviated, time: .shortened))
                    }
                }

                Section("Firmware & Hardware Verification") {
                    let fwStatus = unit.firmwareStatus(
                        using: store.firmwareCatalog,
                        catalog: store.cameraCatalog
                    )
                    LabeledContent("Last Seen Firmware") {
                        FirmwareStatusChip(status: fwStatus)
                    }
                    if let minFW = selectedEntry?.minimumTestedFirmware {
                        LabeledContent("Min Tested Firmware", value: minFW)
                    }
                    LabeledContent("Hardware Status") {
                        VerificationBadge(
                            isVerified: unit.isHardwareVerified,
                            drifted: unit.hasFirmwareDriftedSinceVerification
                        )
                    }
                    if let verifiedAt = unit.verifiedAt {
                        LabeledContent(
                            "Verified Date",
                            value: verifiedAt.formatted(date: .abbreviated, time: .shortened)
                        )
                    }
                    if let verifiedFW = unit.verifiedFirmware {
                        LabeledContent("Verified Firmware", value: verifiedFW)
                    }
                    if unit.hasFirmwareDriftedSinceVerification {
                        Text("Firmware changed since this unit last passed the 3 s capability test. Re-run the capability test before a show.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if !unit.verifiedCapabilities.isEmpty {
                        ForEach(CameraCapability.allCases, id: \.self) { cap in
                            if let state = unit.verifiedCapabilities[cap] {
                                LabeledContent(cap.displayLabel) {
                                    Text(state.displayLabel)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(state.tintColor)
                                }
                            }
                        }
                    }
                }

                if let entry = selectedEntry {
                    Section("Catalog Specifications") {
                        LabeledContent("Vendor", value: entry.vendor)
                        LabeledContent("Transport", value: entry.controlTransport.displayName)
                        LabeledContent("Support Tier", value: entry.supportStatus.displayName)
                        if let bleModelId = entry.bleModelId {
                            LabeledContent("DJI BLE Model ID", value: String(format: "0x%04X", bleModelId))
                        }
                        if !entry.capabilities.formattedOpticalStops.isEmpty {
                            LabeledContent(
                                "Optical Stops",
                                value: entry.capabilities.formattedOpticalStops.joined(separator: " · ")
                            )
                        }
                        if !entry.capabilities.formattedDigitalZoomStops.isEmpty {
                            LabeledContent(
                                "Digital Zoom",
                                value: entry.capabilities.formattedDigitalZoomStops.joined(separator: " · ")
                            )
                        }
                        if !entry.capabilities.summaryBadges.isEmpty {
                            Text(entry.capabilities.summaryBadges.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !entry.notes.isEmpty {
                            Text(entry.notes)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                CameraCapabilitiesSectionView(profile: store.featureProfile(for: unit))

                Section("Operator Notes") {
                    TextField("Rigging, ND filter, cage, or mic pairing notes…", text: $notes, axis: .vertical)
                        .lineLimit(3...6)
                }

                Section {
                    let showingSaved = savedBanner && !hasUnsavedChanges
                    Button {
                        let ok = store.updateOwnedUnit(
                            unit.id,
                            nickname: nickname,
                            serialNumber: serialNumber,
                            macAddress: macAddress,
                            notes: notes,
                            catalogModelID: selectedCatalogID
                        )
                        savedBanner = ok
                    } label: {
                        HStack {
                            Spacer()
                            Label(
                                showingSaved ? "Saved" : "Save Changes",
                                systemImage: showingSaved ? "checkmark.circle.fill" : "square.and.arrow.down"
                            )
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(showingSaved ? .green : .accentColor)
                            Spacer()
                        }
                    }
                    .disabled(
                        nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !hasUnsavedChanges
                            || store.gearInventoryLoadError != nil
                    )

                    if store.isUnitInActiveKit(unit) {
                        Text("Remove this camera from the active show kit before retiring it from Gear Inventory.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Retire / Remove Unit", role: .destructive) {
                            confirmRetire = true
                        }
                        .disabled(store.gearInventoryLoadError != nil)
                    }
                }
            } else {
                Text("This unit is no longer in Gear Inventory.")
                    .foregroundStyle(.secondary)
            }
        }
        .consoleFormStyle()
        .navigationTitle(unit?.nickname ?? "Unit Details")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !initialized, let unit else { return }
            nickname = unit.nickname
            serialNumber = unit.serialNumber ?? ""
            macAddress = unit.macAddress ?? ""
            notes = unit.notes
            selectedCatalogID = unit.catalogModelID
            initialized = true
        }
        .confirmationDialog(
            "Retire \(unit?.nickname ?? "camera unit")?",
            isPresented: $confirmRetire,
            titleVisibility: .visible
        ) {
            Button("Remove from Gear Inventory", role: .destructive) {
                if let unit, store.removeOwnedUnit(unit.id) {
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this unit record from Gear Inventory without affecting any active recording.")
        }
        .preferredColorScheme(.dark)
    }
}

private struct AddOwnedUnitSheet: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedCatalogID: String = ""
    @State private var nickname = ""
    @State private var serialNumber = ""
    @State private var macAddress = ""
    @State private var notes = ""

    private var selectedModel: CameraCatalogEntry? {
        store.cameraCatalog.model(id: selectedCatalogID) ?? store.cameraCatalog.models.first
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Camera Model") {
                    Picker("Model", selection: $selectedCatalogID) {
                        ForEach(store.cameraCatalog.models) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    if let model = selectedModel {
                        LabeledContent("Transport", value: model.controlTransport.displayName)
                        if !model.capabilities.summaryBadges.isEmpty {
                            Text(model.capabilities.summaryBadges.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Unit Details") {
                    TextField("Nickname (e.g. Stage Left P4P)", text: $nickname)
                        .autocorrectionDisabled()
                    TextField("Serial Number (optional)", text: $serialNumber)
                        .font(.subheadline.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                    TextField("MAC Address (optional)", text: $macAddress)
                        .font(.subheadline.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                    TextField("Notes (optional)", text: $notes, axis: .vertical)
                        .lineLimit(2...5)
                }
            }
            .consoleFormStyle()
            .navigationTitle("Add Owned Unit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        guard let model = selectedModel else { return }
                        let trimmedName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                        let unit = OwnedCameraUnit(
                            catalogModelID: model.id,
                            modelNameFallback: model.modelName,
                            nickname: trimmedName.isEmpty ? model.modelName : trimmedName,
                            serialNumber: serialNumber,
                            macAddress: macAddress,
                            notes: notes
                        )
                        if store.upsertOwnedUnit(unit) {
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                if selectedCatalogID.isEmpty {
                    selectedCatalogID = store.cameraCatalog.models.first?.id ?? ""
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// Offline-safe reference browser for `camera-catalog.json`.
struct CameraCatalogReferenceView: View {
    let catalog: CameraCatalog

    var body: some View {
        Form {
            ForEach(catalog.models) { model in
                Section(model.displayName) {
                    LabeledContent("Support", value: model.supportStatus.displayName)
                    LabeledContent("Transport", value: model.controlTransport.displayName)
                    if let minFW = model.minimumTestedFirmware {
                        LabeledContent("Min Tested Firmware", value: minFW)
                    }
                    if let latestFW = model.latestKnownFirmware {
                        LabeledContent("Latest Known Firmware", value: latestFW)
                    }
                    if !model.capabilities.formattedOpticalStops.isEmpty {
                        LabeledContent(
                            "Optical Stops",
                            value: model.capabilities.formattedOpticalStops.joined(separator: " · ")
                        )
                    }
                    if !model.capabilities.formattedDigitalZoomStops.isEmpty {
                        LabeledContent(
                            "Digital Zoom",
                            value: model.capabilities.formattedDigitalZoomStops.joined(separator: " · ")
                        )
                    }
                    if !model.capabilities.summaryBadges.isEmpty {
                        Text(model.capabilities.summaryBadges.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !model.notes.isEmpty {
                        Text(model.notes)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .consoleFormStyle()
        .navigationTitle("Camera Catalog")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(.dark)
    }
}

private struct VerificationBadge: View {
    let isVerified: Bool
    let drifted: Bool

    var body: some View {
        if drifted {
            Label("Retest FW", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
                .consoleSingleLinePill()
        } else if isVerified {
            Label("Verified", systemImage: "checkmark.seal.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.green)
                .consoleSingleLinePill()
        } else {
            Label("Unverified", systemImage: "questionmark.circle")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}

private struct FirmwareStatusChip: View {
    let status: FirmwareStatus

    var body: some View {
        switch status {
        case .current(let reported):
            Text("FW \(reported) · Current")
                .font(.caption2.monospaced())
                .foregroundStyle(.green)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        case .downlevel(let reported, let latest):
            Text("FW \(reported) → \(latest)")
                .font(.caption2.monospaced())
                .foregroundStyle(.orange)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        case .unlisted(let reported):
            Text("FW \(reported)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        case .unknown:
            Text("FW unknown")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }
}

private extension CameraCapability {
    var displayLabel: String {
        switch self {
        case .discover: "Discover"
        case .pair: "Pair"
        case .joinShowNetwork: "Join Show Wi-Fi"
        case .startStopRecording: "Start / Stop Record"
        case .recordingState: "Recording State"
        case .battery: "Battery Telemetry"
        case .storage: "Storage Telemetry"
        case .livePreview: "Live Preview"
        case .switchLensOrZoom: "Lens / Zoom"
        case .builtInTracking: "Built-In Tracking"
        case .gimbalMoves: "Gimbal Control"
        case .readTimecode: "Read Timecode"
        case .setTimecode: "Set Timecode"
        }
    }
}

private extension CapabilitySupport {
    var displayLabel: String {
        switch self {
        case .confirmed: "Confirmed"
        case .notWorking: "Not Working"
        case .unknown: "Unknown"
        }
    }

    var tintColor: Color {
        switch self {
        case .confirmed: .green
        case .notWorking: .red
        case .unknown: .secondary
        }
    }
}
