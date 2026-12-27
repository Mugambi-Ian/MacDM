import MacDMSearch
import SwiftUI

/// Search results from the owner's sources, shown in the detail area.
struct SearchView: View {
    @Bindable var model: SearchModel
    @FocusState private var queryFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if model.hasSources {
                bar
                Divider()
                problems
                table
            } else {
                ContentUnavailableView {
                    Label("No Search Sources", systemImage: "magnifyingglass")
                } description: {
                    Text("MacDM searches only the sources you add. Add a Torznab-compatible address in Settings > Search.")
                } actions: {
                    SettingsLink { Text("Open Settings…") }
                }
                .frame(maxHeight: .infinity)
                .accessibilityIdentifier("search.empty")
            }
        }
        .navigationTitle("Search")
        .task {
            await model.reloadSources()
            queryFocused = true
        }
    }

    private var bar: some View {
        HStack {
            TextField("Search your sources", text: $model.query)
                .textFieldStyle(.roundedBorder)
                .focused($queryFocused)
                .onSubmit { model.search() }
                .accessibilityIdentifier("search.query")
            if model.isSearching {
                ProgressView().controlSize(.small)
                Button("Stop") { model.stop() }
            } else {
                Button("Search") { model.search() }
                    .disabled(!model.canSearch)
            }
            Button("Download") { download(model.selection) }
                .disabled(model.selection.isEmpty)
                .help("Download the selected results. Hold Option to add them without asking.")
        }
        .padding(12)
    }

    @ViewBuilder private var problems: some View {
        if !model.failures.isEmpty || model.downloadProblem != nil {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(model.failures) { failure in
                    Label {
                        Text(verbatim: "\(failure.source.name): \(SearchModel.message(failure.error))")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                }
                if let problem = model.downloadProblem {
                    Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.triangle") }
                }
            }
            .font(.callout)
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
        }
    }

    private var table: some View {
        Table(model.rows, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.name) { row in
                Text(verbatim: row.name).lineLimit(1).help(Text(verbatim: row.name))
            }
            .width(min: 180, ideal: 250)
            TableColumn("Size", value: \.size) { row in
                Text(verbatim: row.result.size.map(Format.bytes) ?? Format.none).monospacedDigit()
            }
            .width(ideal: 80)
            TableColumn("Seeders", value: \.seeders) { row in
                Text(verbatim: row.result.seeders?.formatted() ?? Format.none).monospacedDigit()
            }
            .width(min: 84, ideal: 86)
            TableColumn("Leechers", value: \.leechers) { row in
                Text(verbatim: row.result.leechers?.formatted() ?? Format.none).monospacedDigit()
            }
            .width(min: 70, ideal: 76)
            TableColumn("Age", value: \.age) { row in
                Text(verbatim: row.result.published.map { Format.added($0, now: RelativeClock.shared.now) } ?? Format.none)
            }
            .width(ideal: 76)
            TableColumn("Source", value: \.source) { row in
                Text(verbatim: row.source).lineLimit(1)
            }
            .width(ideal: 120)
        }
        .contextMenu(forSelectionType: SearchRow.ID.self) { ids in
            if !ids.isEmpty {
                Button("Download…") { model.download(ids, immediately: false) }
                Button("Download Immediately") { model.download(ids, immediately: true) }
                if ids.count == 1, let row = model.rows.first(where: { ids.contains($0.id) }), row.result.magnet != nil {
                    Button("Copy Magnet Link") { model.copyMagnet(row) }
                }
            }
        } primaryAction: { ids in
            download(ids)
        }
        .alternatingRowBackgrounds(model.rows.isEmpty ? .disabled : .enabled)
        .overlay {
            if model.rows.isEmpty, model.hasSearched, !model.isSearching {
                ContentUnavailableView("No Results", systemImage: "magnifyingglass")
            }
        }
        .accessibilityIdentifier("search.results")
    }

    private func download(_ ids: Set<SearchRow.ID>) {
        model.download(ids, immediately: NSEvent.modifierFlags.contains(.option))
    }
}
