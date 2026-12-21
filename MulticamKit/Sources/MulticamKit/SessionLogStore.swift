import Foundation

/// Lightweight rolling file log stored in `Application Support/StageCam/session.log` (no secrets).
/// Enables post-run inspection via `xcrun devicectl device copy from` over USB.
public final class SessionLogStore: @unchecked Sendable {
    public static let shared = SessionLogStore(fileURL: defaultURL())

    private let fileURL: URL
    private let maxBytes: Int
    private let keepBytes: Int
    private let queue = DispatchQueue(label: "com.littledoginds.stagecam.sessionlog")
    private let formatter: ISO8601DateFormatter

    public init(fileURL: URL, maxBytes: Int = 256 * 1024, keepBytes: Int = 128 * 1024) {
        self.fileURL = fileURL
        self.maxBytes = maxBytes
        self.keepBytes = keepBytes
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.formatter = fmt
    }

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("StageCam", isDirectory: true)
            .appendingPathComponent("session.log")
    }

    public func append(_ category: String, _ message: String) {
        let timestamp = formatter.string(from: Date())
        let sanitized = message.replacingOccurrences(of: "\n", with: " ")
        let line = "\(timestamp) [\(category)] \(sanitized)\n"
        queue.async { [fileURL, maxBytes, keepBytes] in
            let fm = FileManager.default
            let dir = fileURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = Data(line.utf8)
            if fm.fileExists(atPath: fileURL.path) {
                if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                    let size = attrs[.size] as? Int,
                    size >= maxBytes,
                    let existing = try? Data(contentsOf: fileURL)
                {
                    let trimmed = existing.suffix(keepBytes)
                    try? (trimmed + data).write(to: fileURL, options: .atomic)
                    return
                }
                if let handle = try? FileHandle(forWritingTo: fileURL) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                }
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }
}
