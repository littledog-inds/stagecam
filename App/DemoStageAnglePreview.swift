import SwiftUI
import UIKit

/// Subtle, cinema-framed stage-angle artwork used only in `#if DEBUG --screenshot-demo woodstock`
/// on the iPad Simulator where no physical DJI HEVC stream exists. When `scripts/screenshots.sh`
/// stages AI-generated fictional small-club demo stills into `tmp/demo-stills/`, renders those
/// images aspect-filled inside each pane (never bundled in Release builds, never shown on live
/// hardware).
struct DemoStageAnglePreview: View {
    let paneIndex: Int
    let cameraName: String
    let role: String

    private static let stillNames = [
        "cam1-wide.jpg",
        "cam2-medium.jpg",
        "cam3-stage-right.jpg",
        "cam4-stage-left.jpg",
    ]

    private var palette: [Color] {
        switch paneIndex % 4 {
        case 0: [Color(red: 0.14, green: 0.18, blue: 0.28), Color(red: 0.05, green: 0.07, blue: 0.12)]
        case 1: [Color(red: 0.24, green: 0.14, blue: 0.10), Color(red: 0.08, green: 0.05, blue: 0.05)]
        case 2: [Color(red: 0.10, green: 0.21, blue: 0.18), Color(red: 0.04, green: 0.08, blue: 0.08)]
        default: [Color(red: 0.20, green: 0.13, blue: 0.24), Color(red: 0.07, green: 0.05, blue: 0.10)]
        }
    }

    private var stagedStillImage: UIImage? {
        #if DEBUG
        let fileName = Self.stillNames[paneIndex % Self.stillNames.count]
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("demo-stills", isDirectory: true)
            .appendingPathComponent(fileName)
        return UIImage(contentsOfFile: url.path)
        #else
        return nil
        #endif
    }

    var body: some View {
        if let image = stagedStillImage {
            GeometryReader { geo in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }
        } else {
            ZStack {
                LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(
                    colors: [Color.white.opacity(0.14), Color.clear],
                    center: paneIndex.isMultiple(of: 2) ? .center : .top,
                    startRadius: 10,
                    endRadius: 260
                )
                VStack(spacing: 4) {
                    Image(systemName: "video.fill")
                        .font(.title.weight(.ultraLight))
                        .foregroundStyle(.white.opacity(0.28))
                    Text(role.isEmpty ? cameraName : role)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.45))
                    Text(cameraName)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.30))
                }
            }
        }
    }
}
