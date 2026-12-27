import Foundation
import MacDMModels
import MacDMSearch
import Observation

/// The add and edit sheet's values.
@Observable @MainActor
final class SearchSourceForm: Identifiable {
    enum Test: Equatable {
        case idle, checking
        case passed(String)
        case failed(String)
    }

    let id: SearchSource.ID
    let original: SearchSource?
    /// A key is saved for this source. It is never read back into the field.
    let hasStoredKey: Bool

    var name: String
    var address: String
    var key = ""
    var removesKey = false
    var test = Test.idle
    var problem: String?

    init(editing source: SearchSource?, hasStoredKey: Bool) {
        original = source
        id = source?.id ?? UUID()
        self.hasStoredKey = hasStoredKey
        name = source?.displayName ?? ""
        address = source?.baseURL.absoluteString ?? ""
    }

    var isNew: Bool { original == nil }
    var canSave: Bool { !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The stored key would not be used: the address now points somewhere else.
    var dropsStoredKey: Bool {
        guard hasStoredKey, let original, let parsed = try? SourceAddress.parse(address) else { return false }
        return SourceList.changesHost(from: original.baseURL, to: parsed.url)
    }

    /// The source and what to do about its key, or nil after saying what is wrong.
    func entry() -> (source: SearchSource, key: SourceList.KeyChange)? {
        let parsed: SourceAddress.Parsed
        do {
            parsed = try SourceAddress.parse(address)
        } catch {
            problem = SearchModel.message(error)
            return nil
        }
        problem = nil
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = SearchSource(id: id, displayName: typed.isEmpty ? parsed.url.host() ?? "" : typed,
                                  baseURL: parsed.url, enabled: original?.enabled ?? true)
        let typedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // A key pasted inside the address goes to the secret store with the rest.
        let change: SourceList.KeyChange = if !typedKey.isEmpty {
            .set(typedKey)
        } else if let found = parsed.apiKey {
            .set(found)
        } else if removesKey {
            .set("")
        } else {
            .keep
        }
        return (source, change)
    }
}

/// The Search settings tab.
@Observable @MainActor
final class SearchSettingsModel {
    private(set) var sources: [SearchSource] = []
    private(set) var keyed: Set<SearchSource.ID> = []
    var selection: SearchSource.ID?
    /// Non-nil while the add or edit sheet is up.
    var editor: SearchSourceForm?
    var removal: SearchSource?
    var problem: String?

    /// The integrator copies the list into the app's own settings here and tells the search view.
    @ObservationIgnored var sourcesDidChange: (@MainActor ([SearchSource]) -> Void)?

    private let list: SourceList
    private let client: SearchClient
    private let settings: any SettingsStoring

    init(settings: any SettingsStoring, secrets: any SecretStoring, client: SearchClient) {
        self.settings = settings
        self.client = client
        list = SourceList(settings: settings, secrets: secrets)
    }

    func reload() async {
        do {
            show(try await list.all(), notify: false)
        } catch {
            problem = String(localized: "The search sources could not be read.")
        }
    }

    private func show(_ sources: [SearchSource], notify: Bool = true) {
        self.sources = sources
        keyed = Set(sources.map(\.id).filter(list.hasKey))
        if notify { sourcesDidChange?(sources) }
    }

    func presentAdd() {
        editor = SearchSourceForm(editing: nil, hasStoredKey: false)
    }

    func presentEdit(_ id: SearchSource.ID) {
        guard let source = sources.first(where: { $0.id == id }) else { return }
        editor = SearchSourceForm(editing: source, hasStoredKey: keyed.contains(id))
    }

    /// Saves and closes the sheet; what is wrong is shown in it.
    func save(_ form: SearchSourceForm) async {
        guard let entry = form.entry() else { return }
        do {
            show(try await list.save(entry.source, key: entry.key))
            selection = entry.source.id
            editor = nil
        } catch let error as SearchError {
            form.problem = SearchModel.message(error)
        } catch {
            form.problem = String(localized: "The source could not be saved.")
        }
    }

    func setEnabled(_ enabled: Bool, _ id: SearchSource.ID) async {
        do {
            show(try await list.setEnabled(enabled, id))
        } catch {
            problem = String(localized: "The source could not be saved.")
        }
    }

    func remove(_ source: SearchSource) async {
        do {
            show(try await list.remove(source.id))
            if selection == source.id { selection = nil }
        } catch {
            problem = String(localized: "The source could not be removed.")
        }
    }

    /// The "Test" button: asks the source what it can do, with the values in the sheet.
    func test(_ form: SearchSourceForm) async {
        guard let entry = form.entry() else {
            form.test = .idle
            return
        }
        form.test = .checking
        let key: String? = switch entry.key {
        case .set(let value): value
        // nil: the stored key, which is only for the host it was saved for.
        case .keep: form.dropsStoredKey || !form.hasStoredKey ? "" : nil
        }
        do {
            let network = SearchNetwork((try? await settings.load()) ?? Settings())
            let found = try await client.test(entry.source, apiKey: key, network: network)
            let title = found.title ?? entry.source.displayName
            form.test = .passed(String(localized: "Connected to \(title): \(found.categoryCount) categories."))
        } catch {
            form.test = .failed(SearchModel.message(error))
        }
    }
}
