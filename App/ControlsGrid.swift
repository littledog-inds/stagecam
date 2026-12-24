import StageCamKit
import SwiftUI

extension ControllerView {
    private var gridColumnCount: Int {
        ControllerLayoutMetrics.gridColumnCount(
            viewportWidth: mosaicViewportSize.width,
            isCompactWidth: isCompactWidth,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            layoutPreference: store.kit.preferences.controlsLayout,
            sessionCount: rosterSessions.count
        )
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8), count: gridColumnCount)
    }

    var useAsymmetricMosaic: Bool {
        ControllerLayoutMetrics.shouldUseAsymmetricMosaic(
            layoutPreference: store.kit.preferences.controlsLayout,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            isCompactWidth: isCompactWidth,
            sessionCount: rosterSessions.count
        )
    }


    private func cameraTile(
        for managed: ManagedCameraSession,
        compactVertical: Bool
    ) -> some View {
        WoodstockManagedCameraTile(
            store: store,
            commandRouter: commandRouter,
            managed: managed,
            compactVertical: compactVertical,
            onInspectDJI: { activeSheet = .cameraInspector($0) },
            isDimmed: isDimmed,
            isPreviewLayerCovered: showingWoodstockMosaic || expandedPreviewTarget?.id == managed.cameraID,
            onExpandPreview: {
                expandedPreviewTarget = ExpandedCameraPreviewTarget(id: managed.cameraID)
            },
            onEdit: { activeSheet = .editCamera(managed.camera) },
            onShowWireLog: {
                activeSheet = .wireLog(
                    WireLogTarget(
                        id: managed.cameraID,
                        nickname: managed.camera.nickname,
                        entries: managed.commandLog
                    )
                )
            }
        )
    }

    var standardControlsGrid: some View {
        let sessions = rosterSessions
        let rowCount = (sessions.count + gridColumnCount - 1) / gridColumnCount
        let compactVertical = ControlsAsymmetricLayoutPolicy.usesCompactVerticalDensity(
            viewportHeight: Double(mosaicViewportSize.height),
            rowCount: rowCount,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
        let minRowHeight = CGFloat(
            ControlsAsymmetricLayoutPolicy.targetRowMinHeight(
                viewportHeight: Double(mosaicViewportSize.height),
                rowCount: rowCount,
                rowSpacing: 8,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )
        )
        return LazyVGrid(columns: gridColumns, spacing: 8) {
            ForEach(sessions, id: \.cameraID) { managed in
                cameraTile(for: managed, compactVertical: compactVertical)
                    .frame(minHeight: minRowHeight > 0 ? minRowHeight : nil)
            }
        }
    }



    /// Balanced 55/45 split-screen rows for Controls mode (vs 62/38 in pure-video Woodstock),
    /// matching row heights and filling portrait iPad viewports without wasted vertical void.
    var asymmetricWoodstockMosaic: some View {
        let sessions = rosterSessions
        let rows: [[ManagedCameraSession]] = stride(from: 0, to: sessions.count, by: 2).map { start in
            Array(sessions[start..<min(start + 2, sessions.count)])
        }
        let rowSpacing: CGFloat = 8
        let containerWidth = Double(mosaicViewportSize.width > 0 ? mosaicViewportSize.width : 740)
        let compactVertical = ControlsAsymmetricLayoutPolicy.usesCompactVerticalDensity(
            viewportHeight: Double(mosaicViewportSize.height),
            rowCount: rows.count,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
        let minRowHeight = CGFloat(
            ControlsAsymmetricLayoutPolicy.targetRowMinHeight(
                viewportHeight: Double(mosaicViewportSize.height),
                rowCount: rows.count,
                rowSpacing: Double(rowSpacing),
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )
        )
        struct StableMosaicRow: Identifiable {
            let index: Int
            let sessions: [ManagedCameraSession]
            var id: [UUID] { sessions.map(\.cameraID) }
        }
        let stableRows = rows.enumerated().map { StableMosaicRow(index: $0.offset, sessions: $0.element) }
        return VStack(spacing: rowSpacing) {
            ForEach(stableRows) { stableRow in
                let rowIndex = stableRow.index
                let row = stableRow.sessions
                if row.count == 2 {
                    let leftFraction = CGFloat(
                        ControlsAsymmetricLayoutPolicy.leftColumnFraction(
                            rowIndex: rowIndex,
                            availableWidth: containerWidth,
                            asymmetricEnabled: store.kit.preferences.controlsLayout == .asymmetric
                        )
                    )
                    AsymmetricWoodstockRowLayout(
                        leftFraction: leftFraction,
                        spacing: rowSpacing,
                        minRowHeight: minRowHeight
                    ) {
                        cameraTile(for: row[0], compactVertical: compactVertical)
                        cameraTile(for: row[1], compactVertical: compactVertical)
                    }
                } else if let solo = row.first {
                    cameraTile(for: solo, compactVertical: compactVertical)
                        .frame(minHeight: minRowHeight > 0 ? minRowHeight : nil)
                }
            }
        }
    }


    var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.grid.2x2")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No cameras in show kit")
                .font(.headline)
            Text("Tap + to join DJI cameras over Bluetooth, discover iPhone Camera Nodes over Bonjour, or add by IP.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(32)
        .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Proportional two-column SwiftUI `Layout` for balanced Controls rows. Measures each tile at
/// its assigned width and gives the row the taller natural height (or `minRowHeight`) so tiles
/// never clip, overlap, or leave ragged bottom edges.
struct AsymmetricWoodstockRowLayout: Layout {
    let leftFraction: CGFloat
    let spacing: CGFloat
    var minRowHeight: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else {
            let solo = subviews.first?.sizeThatFits(proposal) ?? .zero
            return CGSize(width: solo.width, height: max(minRowHeight, solo.height))
        }
        let totalWidth = proposal.width ?? 600
        let usable = max(0, totalWidth - spacing)
        let leftWidth = (usable * leftFraction).rounded(.down)
        let rightWidth = max(0, usable - leftWidth)
        let leftSize = subviews[0].sizeThatFits(ProposedViewSize(width: leftWidth, height: nil))
        let rightSize = subviews[1].sizeThatFits(ProposedViewSize(width: rightWidth, height: nil))
        return CGSize(width: totalWidth, height: max(minRowHeight, max(leftSize.height, rightSize.height)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else {
            subviews.first?.place(at: bounds.origin, proposal: proposal)
            return
        }
        let usable = max(0, bounds.width - spacing)
        let leftWidth = (usable * leftFraction).rounded(.down)
        let rightWidth = max(0, usable - leftWidth)
        let rowHeight = bounds.height
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            proposal: ProposedViewSize(width: leftWidth, height: rowHeight)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.minX + leftWidth + spacing, y: bounds.minY),
            proposal: ProposedViewSize(width: rightWidth, height: rowHeight)
        )
    }
}



struct WoodstockManagedCameraTile: View {
    let store: StageControllerStore
    let commandRouter: StageCamCommandRouter
    let managed: ManagedCameraSession
    var compactVertical: Bool = false
    let onInspectDJI: (DJIStationSession) -> Void
    let isDimmed: Bool
    let isPreviewLayerCovered: Bool
    let onExpandPreview: () -> Void
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    var body: some View {
        switch managed {
        case .dji(let session):
            WoodstockCameraTile(
                store: store,
                session: session,
                compactVertical: compactVertical,
                onInspect: { onInspectDJI(session) },
                isDimmed: isDimmed,
                isPreviewLayerCovered: isPreviewLayerCovered,
                onExpandPreview: onExpandPreview,
                onEdit: onEdit,
                onShowWireLog: onShowWireLog
            )
        case .phone(let session):
            WoodstockPhoneCameraTile(
                store: store,
                commandRouter: commandRouter,
                session: session,
                compactVertical: compactVertical,
                isDimmed: isDimmed,
                onExpandPreview: onExpandPreview,
                onEdit: onEdit,
                onShowWireLog: onShowWireLog
            )
        }
    }
}

/// One framed box in the Woodstock split-screen mosaic for an iPhone Camera Node.
/// Surfaces recording tally, lens switcher, battery/storage/thermal telemetry, LAN link status,
/// and separate Start / confirmed Stop controls.
