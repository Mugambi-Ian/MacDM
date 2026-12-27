import AppKit
import SwiftUI

/// A folder by its icon and name. The whole path is in the help tag and is what VoiceOver reads.
struct FolderLabel: View {
    let path: String

    var body: some View {
        HStack(spacing: 5) {
            Image(nsImage: Self.icon(path))
                .resizable()
                .frame(width: 16, height: 16)
            Text(verbatim: Self.name(path))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(path)
    }

    /// As the Finder shows it, so that a system folder is in the owner's language.
    static func name(_ path: String) -> String {
        let shown = FileManager.default.displayName(atPath: path)
        return shown.isEmpty ? path : shown
    }

    private static func icon(_ path: String) -> NSImage {
        FileManager.default.fileExists(atPath: path)
            ? NSWorkspace.shared.icon(forFile: path) : NSWorkspace.shared.icon(for: .folder)
    }
}
