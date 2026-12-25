import StageCamKit
import SwiftUI
import UniformTypeIdentifiers

/// Transferable sanitized Protocol Inspector export in JSONL or plain-text format.
/// Captures an immutable filtered snapshot when the share item is created so live ring rotation
/// cannot alter exported frames while the share sheet is open.
struct SanitizedProtocolInspectorExport: Transferable {
    enum Format: Sendable {
        case jsonl
        case plainText
    }

    let framesSnapshot: [ProtocolWireFrame]
    let format: Format

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { export in
            let text: String
            switch export.format {
            case .jsonl:
                // Strict JSON Lines: never emit non-JSON plain text in a JSONL export.
                text = ProtocolInspectorStore.exportJSONL(frames: export.framesSnapshot)
            case .plainText:
                text = ProtocolInspectorStore.exportPlainText(frames: export.framesSnapshot)
            }
            return Data(text.utf8)
        }
    }
}

/// Strictly read-only, dark-auditorium `Live Wire` protocol visualizer shown inside `WireLogSheet`
/// ONLY when the opt-in Developer `Protocol Inspector` toggle is enabled in Preferences.
struct ProtocolInspectorView: View {
    let inspector: ProtocolInspectorStore
    let cameraID: UUID
    let cameraName: String
    let isDimmed: Bool

    @State private var directionFilter: ProtocolWireDirectionFilter = .all
    @State private var hideHeartbeats = true
    @State private var scopeToCamera = true
    @State private var searchQuery = ""

    private var activeCameraFilter: UUID? {
        scopeToCamera ? cameraID : nil
    }

    private var filteredFrames: [ProtocolWireFrame] {
        inspector.filteredFrames(
            cameraID: activeCameraFilter,
            direction: directionFilter,
            hideHeartbeats: hideHeartbeats,
            query: searchQuery
        )
    }

    var body: some View {
        let frames = filteredFrames
        VStack(spacing: 8) {
            statusHeaderBar(matchingCount: frames.count)
            searchField
            filterChipsRow
            exportRow(frames: frames)
            frameListContent(frames: frames)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black)
    }

    @ViewBuilder
    private func statusHeaderBar(matchingCount: Int) -> some View {
        HStack(spacing: 8) {
            Text("READ-ONLY")
                .font(.caption2.weight(.bold).monospaced())
                .consoleSingleLinePill()
                .foregroundStyle(ConsolePalette.steelHighlight)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ConsolePalette.steelHighlight.opacity(0.16), in: Capsule())

            Text("\(matchingCount) / \(inspector.visibleFrames.count) (cap \(inspector.capacity))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()

            if inspector.isPaused {
                Text("PAUSED")
                    .font(.caption2.weight(.bold).monospaced())
                    .consoleSingleLinePill()
                    .foregroundStyle(ConsolePalette.amberWarning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(ConsolePalette.amberWarning.opacity(0.18), in: Capsule())
            }

            Spacer(minLength: 4)

            Button {
                inspector.setPaused(!inspector.isPaused)
            } label: {
                Label(
                    inspector.isPaused ? "Resume" : "Pause",
                    systemImage: inspector.isPaused ? "play.fill" : "pause.fill"
                )
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(Color.white.opacity(0.10), in: Capsule())
                .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(inspector.isPaused ? "Resume live wire updates" : "Pause live wire updates")

            Button {
                inspector.clear()
            } label: {
                Image(systemName: "trash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(inspector.visibleFrames.isEmpty && inspector.bufferedFrameCount == 0)
            .accessibilityLabel("Clear captured protocol frames")
        }
    }

    @ViewBuilder
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("Filter opcode, 00/99 topic, 02/8E PID…", text: $searchQuery)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.caption.monospaced())
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear protocol filter")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, searchQuery.isEmpty ? 10 : 2)
        .frame(minHeight: 44)
        .background(
            isDimmed ? ConsolePalette.cardSurfaceDimmed : ConsolePalette.cardSurface,
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var filterChipsRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(ProtocolWireDirectionFilter.allCases) { filter in
                    directionChip(filter)
                }

                Rectangle()
                    .fill(ConsolePalette.hairline)
                    .frame(width: 1, height: 20)

                toggleChip(
                    title: "Hide Heartbeats",
                    systemImage: hideHeartbeats ? "waveform.path.ecg.rectangle.fill" : "waveform.path.ecg",
                    isOn: hideHeartbeats
                ) {
                    hideHeartbeats.toggle()
                }

                toggleChip(
                    title: scopeToCamera ? cameraName : "All Cameras",
                    systemImage: scopeToCamera ? "camera" : "camera.on.rectangle",
                    isOn: scopeToCamera
                ) {
                    scopeToCamera.toggle()
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func directionChip(_ filter: ProtocolWireDirectionFilter) -> some View {
        let selected = directionFilter == filter
        Button {
            directionFilter = filter
        } label: {
            Text(filter.label)
                .font(.caption.weight(.semibold).monospaced())
                .consoleSingleLinePill()
                .foregroundStyle(selected ? .white : .secondary)
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(
                    selected ? Color.white.opacity(0.18) : Color.white.opacity(0.08),
                    in: Capsule()
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func toggleChip(
        title: String,
        systemImage: String,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(isOn ? .white : .secondary)
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(
                isOn ? Color.white.opacity(0.18) : Color.white.opacity(0.08),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isOn ? ConsolePalette.steelHighlight.opacity(0.6) : Color.white.opacity(0.08),
                        lineWidth: 0.75
                    )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    @ViewBuilder
    private func exportRow(frames: [ProtocolWireFrame]) -> some View {
        HStack(spacing: 8) {
            Text("Secrets & GPS redacted before buffering")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            ShareLink(
                item: SanitizedProtocolInspectorExport(
                    framesSnapshot: frames,
                    format: .jsonl
                ),
                preview: SharePreview("StageCam Wire Capture (JSONL)")
            ) {
                Label("JSONL", systemImage: "square.and.arrow.up")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
                    .padding(.horizontal, 9)
                    .frame(minHeight: 34)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .consoleAccessibleHitTarget()
            }
            .disabled(frames.isEmpty)

            ShareLink(
                item: SanitizedProtocolInspectorExport(
                    framesSnapshot: frames,
                    format: .plainText
                ),
                preview: SharePreview("StageCam Wire Capture (Text)")
            ) {
                Label("Text", systemImage: "doc.plaintext")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
                    .padding(.horizontal, 9)
                    .frame(minHeight: 34)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .consoleAccessibleHitTarget()
            }
            .disabled(frames.isEmpty)
        }
    }

    @ViewBuilder
    private func frameListContent(frames: [ProtocolWireFrame]) -> some View {
        if frames.isEmpty {
            VStack(spacing: 8) {
                Spacer(minLength: 20)
                Image(systemName: "waveform.path.ecg.rectangle")
                    .font(.title)
                    .foregroundStyle(.secondary)
                Text("No wire frames captured yet")
                    .font(.headline)
                Text("Live DJI DUML frames for connected StageCam sessions appear here at up to 4 Hz while Protocol Inspector is enabled. Insta360 CE80 / UCD2 decoding and redaction are wired for library sessions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Spacer(minLength: 20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(frames.reversed()) { frame in
                        ProtocolWireFrameRow(frame: frame, isDimmed: isDimmed)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

private struct ProtocolWireFrameRow: View {
    let frame: ProtocolWireFrame
    let isDimmed: Bool

    private static let timestampFormat = Date.VerbatimFormatStyle(
        format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits).\(secondFraction: .fractional(1))",
        locale: Locale(identifier: "en_US_POSIX"),
        timeZone: .current,
        calendar: Calendar(identifier: .gregorian)
    )

    private var directionColor: Color {
        frame.direction == .rx ? ConsolePalette.steelHighlight : ConsolePalette.emeraldText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(frame.direction.label)
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(directionColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(directionColor.opacity(0.18), in: Capsule())

                Text(frame.opcodeCode)
                    .font(.caption.weight(.semibold).monospaced())
                    .foregroundStyle(.white)

                Text(frame.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(frame.timestamp, format: Self.timestampFormat)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Text(frame.cameraName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                if let seq = frame.sequenceNumber {
                    Text("seq=\(seq)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let flags = frame.flags {
                    Text(String(format: "flags=0x%02X", flags))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Text("\(frame.originalPayloadLength) B")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if !frame.changedByteIndices.isEmpty {
                    Text("Δ\(frame.changedByteIndices.count)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(ConsolePalette.amberWarning)
                }
            }

            Text(highlightedPayloadText)
                .font(.caption2.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isDimmed ? ConsolePalette.cardSurfaceDimmed : ConsolePalette.cardSurface,
            in: RoundedRectangle(cornerRadius: 9)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(
                    frame.isRedacted
                        ? ConsolePalette.crimsonBadge.opacity(0.35)
                        : (!frame.changedByteIndices.isEmpty
                            ? ConsolePalette.amberWarning.opacity(0.32)
                            : Color.white.opacity(0.07)),
                    lineWidth: 0.75
                )
        )
    }

    private var highlightedPayloadText: AttributedString {
        if frame.isRedacted {
            var redacted = AttributedString(frame.displayHex)
            redacted.foregroundColor = ConsolePalette.amberWarning
            return redacted
        }
        if frame.payloadBytes.isEmpty {
            var empty = AttributedString("(empty)")
            empty.foregroundColor = .secondary
            return empty
        }
        var result = AttributedString()
        for (index, byte) in frame.payloadBytes.enumerated() {
            if index > 0 {
                result.append(AttributedString(" "))
            }
            var token = AttributedString(String(format: "%02X", byte))
            if frame.changedByteIndices.contains(index) {
                token.foregroundColor = ConsolePalette.amberWarning
                token.inlinePresentationIntent = .stronglyEmphasized
            } else {
                token.foregroundColor = Color(white: 0.78)
            }
            result.append(token)
        }
        if frame.isPayloadTruncated {
            var suffix = AttributedString(" … (\(frame.originalPayloadLength) B)")
            suffix.foregroundColor = .secondary
            result.append(suffix)
        }
        return result
    }
}
