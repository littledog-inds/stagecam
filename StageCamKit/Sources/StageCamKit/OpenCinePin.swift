/// The OpenCine commit this build links. Must equal `openCineRevision` in Package.swift;
/// `scripts/check-pin.sh` fails the check if they drift.
public enum OpenCinePin {
    public static let revision = "eb302d290a2f49c6a878e988350ad5c50cf1c9a8"

    /// First 12 characters, for display.
    public static var shortRevision: String { String(revision.prefix(12)) }

    /// True when `revision` is a full 40-character lowercase hex commit SHA.
    public static var isFullCommitSHA: Bool {
        revision.count == 40 && revision.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}
