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
        let now = Date()
        queue.async { [self] in
            let timestamp = self.formatter.string(from: now)
            let sanitized = message.replacingOccurrences(of: "\n", with: " ")
            let line = "\(timestamp) [\(category)] \(sanitized)\n"
            let fm = FileManager.default
            let dir = self.fileURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = Data(line.utf8)
            if fm.fileExists(atPath: self.fileURL.path) {
                if let attrs = try? fm.attributesOfItem(atPath: self.fileURL.path),
                    let size = attrs[.size] as? Int,
                    size >= self.maxBytes,
                    let existing = try? Data(contentsOf: self.fileURL)
                {
                    let retained = Self.trimmedToLineBoundary(existing, keepBytes: self.keepBytes)
                    try? (retained + data).write(to: self.fileURL, options: .atomic)
                    return
                }
                if let handle = try? FileHandle(forWritingTo: self.fileURL) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                }
            } else {
                try? data.write(to: self.fileURL, options: .atomic)
            }
        }
    }

    /// Waits for all queued writes to finish (primarily for deterministic tests).
    public func flush() {
        queue.sync {}
    }

    /// Slices the trailing `keepBytes` and advances past the first newline so rotation never
    /// splits a multibyte UTF-8 sequence or leaves a truncated first log entry.
    private static func trimmedToLineBoundary(_ existing: Data, keepBytes: Int) -> Data {
        guard keepBytes > 0 else { return Data() }
        guard existing.count > keepBytes else { return existing }
        let tail = existing.suffix(keepBytes)
        if let newlineIndex = tail.firstIndex(of: UInt8(ascii: "\n")) {
            let nextIndex = tail.index(after: newlineIndex)
            return Data(tail[nextIndex...])
        }
        return Data()
    }
}
