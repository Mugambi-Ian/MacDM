import Foundation
import MacDMModels

/// A link found on the pasteboard, waiting for the owner's answer (spec/06 section 2.3).
public struct ClipboardOffer: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var url: URL
    public var fileName: String
    public var expires: Date

    public init(id: UUID = UUID(), url: URL, fileName: String, expires: Date) {
        self.id = id
        self.url = url
        self.fileName = fileName
        self.expires = expires
    }
}

/// Decides which copied links are worth offering (spec/06 section 2.2), and remembers the last 50
/// for 24 hours. Pure logic; the pasteboard itself is read by the app.
public struct ClipboardRules: Sendable {
    public init() {}

    /// The links in `text` that qualify now. Each one returned is remembered as offered.
    public mutating func qualifying(in text: String, settings: Settings, existing: Set<URL>, now: Date) -> [URL] { fatalError("WP11") }
}
