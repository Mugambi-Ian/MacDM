import Foundation
import MacDMModels
import MacDMSearch
import Observation

/// One row of the results table, with values that sort.
struct SearchRow: Identifiable, Equatable {
    let result: SearchResult
    var id: String { result.id }
    var name: String { result.title }
    /// -1 when the source did not say, which puts the row last when sorted largest first.
    var size: Int64 { result.size ?? -1 }
    var seeders: Int { result.seeders ?? -1 }
    var leechers: Int { result.leechers ?? -1 }
    /// Seconds since 1970, negated: ascending is newest first, and unknown dates come last.
    var age: Double { result.published.map { -$0.timeIntervalSince1970 } ?? .infinity }
    var source: String { result.sources.map(\.name).joined(separator: ", ") }
}

/// The search view's state (spec/13 section 18 item 4). Nothing typed here is logged or kept.
@Observable @MainActor
final class SearchModel {
    static let defaultOrder = [KeyPathComparator(\SearchRow.seeders, order: .reverse)]

    var query = ""
    private(set) var rows: [SearchRow] = []
    var sortOrder = SearchModel.defaultOrder {
        didSet { rows.sort(using: sortOrder) }
    }
    var selection: Set<SearchRow.ID> = []
    private(set) var failures: [SourceFailure] = []
    private(set) var isSearching = false
    /// True once a search has run, so that "no results" is not shown before one.
    private(set) var hasSearched = false
    /// False until a source is added and enabled.
    private(set) var hasSources = false
    /// Why the last download could not be started.
    var downloadProblem: String?

    private let client: SearchClient
    private let settings: any SettingsStoring
    private let torrentDirectory: URL
    /// Magnet links, or `file:` addresses of `.torrent` files, for the normal Add flow. `immediately`
    /// is the Option key: add without the sheet.
    @ObservationIgnored private let add: @MainActor (_ urls: [URL], _ immediately: Bool) -> Void
    /// Set by the owner of the model, which knows the pasteboard.
    @ObservationIgnored var copyText: (String) -> Void = { _ in }
    @ObservationIgnored private var searching: Task<Void, Never>?

    init(client: SearchClient, settings: any SettingsStoring, torrentDirectory: URL,
         add: @escaping @MainActor (_ urls: [URL], _ immediately: Bool) -> Void) {
        self.client = client
        self.settings = settings
        self.torrentDirectory = torrentDirectory
        self.add = add
    }

    /// Call when the view appears and after the sources change.
    func reloadSources() async {
        hasSources = (try? await settings.load())?.searchSources.contains(where: \.enabled) ?? false
    }

    var canSearch: Bool { hasSources && !SearchClient.normalise(query).isEmpty }

    /// Starts a search and ends the one before it.
    @discardableResult
    func search() -> Task<Void, Never>? {
        let text = SearchClient.normalise(query)
        guard !text.isEmpty else { return nil }
        searching?.cancel()
        isSearching = false
        rows = []
        failures = []
        selection = []
        downloadProblem = nil
        let task = Task { [client, settings] in
            guard let current = try? await settings.load(), !Task.isCancelled else { return }
            let sources = current.searchSources.filter(\.enabled)
            hasSources = !sources.isEmpty
            guard hasSources else { return }
            isSearching = true
            hasSearched = true
            for await report in await client.search(text, sources: sources, network: SearchNetwork(current)) {
                if Task.isCancelled { return }
                rows = report.results.map(SearchRow.init).sorted(using: sortOrder)
                failures = report.failures
            }
            if !Task.isCancelled { isSearching = false }
        }
        searching = task
        return task
    }

    func stop() {
        searching?.cancel()
        searching = nil
        isSearching = false
        Task { await client.cancel() }
    }

    /// Adds the chosen rows, in the order shown.
    @discardableResult
    func download(_ ids: Set<SearchRow.ID>, immediately: Bool) -> Task<Void, Never> {
        let chosen = rows.filter { ids.contains($0.id) }.map(\.result)
        downloadProblem = nil
        return Task {
            let network = SearchNetwork((try? await settings.load()) ?? Settings())
            var urls: [URL] = []
            var problems: [String] = []
            for result in chosen {
                do {
                    switch try await client.payload(for: result, network: network) {
                    case .magnet(let url): urls.append(url)
                    case .file(let data): urls.append(try store(data))
                    }
                } catch {
                    // By source name and reason only: an address may hold a key.
                    let source = result.sources.first { $0.id == result.torrent?.sourceID } ?? result.sources.first
                    let reason = (error as? SearchError).map(Self.message)
                        ?? String(localized: "The torrent file could not be saved.")
                    problems.append("\(source?.name ?? result.title): \(reason)")
                }
            }
            if !problems.isEmpty { downloadProblem = problems.joined(separator: "\n") }
            if !urls.isEmpty { add(urls, immediately) }
        }
    }

    /// Torrent files can carry private passkeys, so they are readable by the owner only.
    private func store(_ data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: torrentDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = torrentDirectory.appending(path: "\(UUID().uuidString).torrent", directoryHint: .notDirectory)
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: data,
                                             attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        return file
    }

    func copyMagnet(_ row: SearchRow) {
        guard let magnet = row.result.magnet else { return }
        copyText(magnet.absoluteString)
    }

    // MARK: Words

    static func message(_ error: SearchError) -> String {
        switch error {
        case .invalidAddress: String(localized: "The address is not a web address.")
        case .insecureAddress: String(localized: "Use https. Plain http is allowed only for this Mac and private network addresses.")
        case .keyUnavailable: String(localized: "The API key could not be read or saved.")
        case .keyRejected: String(localized: "The API key was not accepted.")
        case .limitReached: String(localized: "The request limit has been reached.")
        case .server(let code): String(localized: "The source reported error \(code).")
        case .httpStatus(let status): String(localized: "The source answered with status \(status).")
        case .timedOut: String(localized: "The source did not answer in time.")
        case .tooLarge: String(localized: "The reply is too large.")
        case .malformed: String(localized: "The reply could not be read.")
        case .notASource: String(localized: "This address is not a Torznab source.")
        case .searchUnavailable: String(localized: "This source does not offer search.")
        case .redirectRefused: String(localized: "The source redirected to another address, which MacDM does not follow.")
        case .notATorrent: String(localized: "The download is not a torrent file.")
        case .network: String(localized: "The source could not be reached.")
        }
    }
}
