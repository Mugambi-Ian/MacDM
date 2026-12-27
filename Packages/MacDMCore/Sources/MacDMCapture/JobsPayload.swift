import Foundation
import MacDMModels

/// The body of `POST /jobs` (spec/07 section 2.1), checked and turned into drafts. All or nothing:
/// one unacceptable job refuses the request.
struct JobsPayload: Sendable {
    enum Failure: Error, Equatable { case malformed, tooLarge, streamingUnavailable }

    static let maximumJobs = 200
    static let maximumString = 8 * 1024
    static let maximumCookies = 16 * 1024
    static let maximumBrowserName = 64

    var drafts: [JobDraft]
    var confirm: Bool
    /// nil when the request did not name one.
    var browser: String?
    /// Lets the browser take the request back, or send it twice without adding twice.
    var requestID: UUID?

    init(_ body: Data) throws(Failure) {
        // The decoder would also take UTF-16 and UTF-32, which always contain zero bytes here.
        guard !body.contains(0), let wire = try? JSONDecoder().decode(Wire.self, from: body), !wire.jobs.isEmpty
        else { throw .malformed }
        guard wire.jobs.count <= Self.maximumJobs else { throw .tooLarge }
        try Self.checkLength(wire.browser)

        confirm = wire.confirm ?? false
        browser = wire.browser.flatMap(Self.browserName)
        if let request = wire.request {
            guard request.utf8.count == 36, let id = UUID(uuidString: request) else { throw .malformed }
            requestID = id
        }
        let origin = JobOrigin.browser(name: browser ?? "Browser")
        var drafts: [JobDraft] = []
        for job in wire.jobs { drafts.append(try Self.draft(job, origin: origin)) }
        self.drafts = drafts
    }

    private struct Wire: Decodable {
        struct Job: Decodable {
            var url: String
            var finalUrl, filename, referrer, mime, userAgent, cookies, kind: String?
            var size: Int64?
            var headers: [[String]]?
        }
        var jobs: [Job]
        var confirm: Bool?
        var browser: String?
        var request: String?
    }

    private static func draft(_ job: Wire.Job, origin: JobOrigin) throws(Failure) -> JobDraft {
        for text in [job.url, job.finalUrl, job.filename, job.referrer, job.mime, job.userAgent, job.kind] {
            try checkLength(text)
        }
        try checkLength(job.cookies, limit: maximumCookies)

        let kind = job.kind ?? "http"
        guard ["http", "hls", "dash", "torrent"].contains(kind) else { throw .malformed }
        if kind == "hls" || kind == "dash", !Features.streamingVideo { throw .streamingUnavailable }
        let isTorrent = kind == "torrent"
        let (url, urlAuthorization) = try link(job.url, allowsMagnet: isTorrent).separatingUserInfo()

        var draft = JobDraft(url: url, origin: origin)
        // Left open when the browser did not say, so that the queue can recognise a playlist.
        // The torrent kind is looked up by name because the model gains it only in milestone 3.
        draft.kind = job.kind.flatMap(JobKind.init(rawValue:))
        draft.mimeType = nonEmpty(job.mime) ?? (isTorrent ? "application/x-bittorrent" : nil)
        if let final = nonEmpty(job.finalUrl) {
            draft.resolvedURL = try link(final, allowsMagnet: isTorrent).separatingUserInfo().url
        }
        // Browsers may suggest a relative path. Only its last part is a name.
        draft.name = job.filename?.split(separator: "/").last.map { FileName.sanitise(String($0)) }
        // The browser has already weighed the page's and the server's names. The link's own, which the
        // engine would find, is often worse.
        draft.explicitName = draft.name != nil
        // Browsers report an unknown size as -1.
        draft.expectedSize = job.size.flatMap { $0 >= 0 ? $0 : nil }
        draft.request.userAgent = try headerValue(job.userAgent)
        draft.request.referer = webURL(job.referrer)
        draft.secrets.cookie = try headerValue(job.cookies)

        let headers = job.headers ?? []
        guard headers.count <= HTTPRequestParser.maximumHeaders else { throw .tooLarge }
        for pair in headers {
            guard pair.count == 2 else { throw .malformed }
            try checkLength(pair[0])
            try checkLength(pair[1])
            guard !pair[0].isEmpty, pair[0].utf8.allSatisfy(Ascii.isToken) else { throw .malformed }
            guard let value = try headerValue(pair[1]) else { continue }
            let header = HTTPHeader(name: pair[0], value: value)
            switch pair[0].lowercased() {
            case "cookie": draft.secrets.cookie = draft.secrets.cookie ?? value
            case "authorization": draft.secrets.authorization = draft.secrets.authorization ?? value
            case "user-agent": draft.request.userAgent = draft.request.userAgent ?? value
            case "referer": draft.request.referer = draft.request.referer ?? webURL(value)
            case let name where header.isSecret || header.isReserved || connectionHeaders.contains(name): continue
            default: draft.request.headers.append(header)
            }
        }
        draft.secrets.authorization = draft.secrets.authorization ?? urlAuthorization
        return draft
    }

    // MARK: Fields

    private static func link(_ text: String, allowsMagnet: Bool) throws(Failure) -> URL {
        guard !hasControlCharacters(text), let url = URL(string: text) else { throw .malformed }
        guard url.isWebURL || allowsMagnet && url.scheme?.lowercased() == "magnet" else { throw .malformed }
        return url
    }

    /// Informational, so an odd one (`about:blank`) is dropped rather than refused.
    private static func webURL(_ text: String?) -> URL? {
        guard let text, !hasControlCharacters(text), let url = URL(string: text), url.isWebURL else { return nil }
        return url.separatingUserInfo().url
    }

    /// nil when empty. A line break would let the value add headers to the download request.
    private static func headerValue(_ text: String?) throws(Failure) -> String? {
        guard let text = nonEmpty(text) else { return nil }
        guard !hasControlCharacters(text) else { throw .malformed }
        return text
    }

    /// What the browser calls itself, fit to show; nil when nothing is left.
    static func browserName(_ text: String) -> String? {
        let clean = String(text.unicodeScalars.filter { $0.properties.generalCategory != .control })
            .trimmingCharacters(in: .whitespaces)
        return nonEmpty(String(clean.prefix(maximumBrowserName)))
    }

    private static func nonEmpty(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }

    private static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private static func checkLength(_ text: String?, limit: Int = maximumString) throws(Failure) {
        if let text, text.utf8.count > limit { throw .tooLarge }
    }

    /// They describe the browser's own connection, not the download.
    private static let connectionHeaders: Set<String> = [
        "connection", "keep-alive", "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade",
        "content-length", "expect",
    ]
}
