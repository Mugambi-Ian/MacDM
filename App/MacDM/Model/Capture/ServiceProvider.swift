import AppKit
import MacDMModels

/// The Services menu entry "Download with MacDM" (spec/07 section 7.2, `NSServices` in Info.plist).
@MainActor
final class ServiceProvider: NSObject {
    /// `NSApp` does not promise to keep its provider alive.
    static let shared = ServiceProvider(hub: .shared)

    private let hub: CaptureHub

    init(hub: CaptureHub) {
        self.hub = hub
    }

    @objc(downloadWithMacDM:userData:error:)
    func downloadWithMacDM(_ pasteboard: NSPasteboard, userData: String?,
                           error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = Self.urls(on: pasteboard)
        if urls.isEmpty {
            error.pointee = String(localized: "There are no web links in the selection.") as NSString
        } else {
            hub.addFromService(urls)
        }
    }

    static func urls(on pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        return urls(objects: objects, text: pasteboard.string(forType: .string))
    }

    /// Selected links and the links spelled out in selected text, without repeats. Both are untrusted
    /// and bounded; only web links and magnet links come out.
    static func urls(objects: [URL], text: String?) -> [URL] {
        let linked = objects.prefix(LinkInput.maximumLinks).filter {
            LinkInput.isLink($0) && $0.absoluteString.utf8.count <= MacDMLink.maximumValueBytes
        }
        let written = text.map { String($0.prefix(LinkInput.maximumFileBytes)) }.map(URLExtraction.links) ?? []
        return LinkInput.unique(linked + written.filter { $0.absoluteString.utf8.count <= MacDMLink.maximumValueBytes })
    }
}
