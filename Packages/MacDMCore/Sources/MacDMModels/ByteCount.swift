import Foundation

/// Sizes as the Finder writes them: decimal units, "KB" with a capital K. Nothing is spelled out.
public enum ByteCount {
    public static func text(_ count: Int64) -> String {
        // The system formatter says "Zero KB".
        count == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
