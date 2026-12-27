import MacDMModels
import SwiftUI

/// One feed's items, shown in place of the downloads table (spec/10 section 5.2).
struct FeedDetailView: View {
    let model: FeedsModel
    let feedID: Feed.ID
    @State private var selection: Set<FeedItem.ID> = []

    private var items: [FeedItem] { model.items[feedID] ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            if let feed = model.feed(feedID) { header(feed) }
            Divider()
            table
        }
        .navigationTitle(model.feed(feedID)?.title ?? "")
        .toolbar {
            ToolbarItem {
                Button("Refresh", systemImage: "arrow.clockwise") { model.refresh(feedID) }
                    .keyboardShortcut("r")
                    .disabled(model.refreshing.contains(feedID))
                    .help("Check this feed now")
            }
            ToolbarItem {
                Button("Download", systemImage: "arrow.down.circle") { model.download(chosen(selection)) }
                    .disabled(!chosen(selection).contains(where: model.canDownload))
                    .help("Download the selected items")
            }
        }
        .onChange(of: feedID) { selection = [] }
    }

    private func header(_ feed: Feed) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(feed.title).font(.headline)
                if model.refreshing.contains(feedID) { ProgressView().controlSize(.small) }
            }
            // Redrawn each minute so that the relative times stay true.
            TimelineView(.periodic(from: .now, by: 60)) { _ in
                Text(verbatim: timing(feed))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = feed.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    private func timing(_ feed: Feed) -> String {
        var parts: [String] = []
        if let checked = feed.lastChecked {
            parts.append(String(localized: "Checked \(Format.relative(checked, now: RelativeClock.shared.now))"))
        }
        if !feed.enabled {
            parts.append(String(localized: "Disabled"))
        } else if let next = model.nextChecks[feedID] {
            parts.append(String(localized: "Next check \(Format.relative(next, now: RelativeClock.shared.now))"))
        }
        return parts.joined(separator: " · ")
    }

    private var table: some View {
        Table(items, selection: $selection) {
            TableColumn("Title") { item in
                Text(verbatim: item.title.isEmpty ? item.enclosures.first?.url.lastPathComponent ?? item.id : item.title)
                    .lineLimit(1)
                    .foregroundStyle(item.enclosures.isEmpty ? .secondary : .primary)
            }
            .width(min: 160, ideal: 260)
            TableColumn("Published") { item in
                Text(verbatim: item.published?.formatted(date: .abbreviated, time: .shortened) ?? Format.none)
            }
            .width(ideal: 140)
            TableColumn("Size") { item in
                Text(verbatim: item.enclosures.first?.length.map(Format.bytes) ?? Format.none)
                    .monospacedDigit()
            }
            .width(ideal: 80)
            TableColumn("State") { item in
                HStack {
                    Text(model.stateText(item))
                        .lineLimit(1)
                        .foregroundStyle(item.state == .new ? .primary : .secondary)
                    if item.state == .new {
                        Spacer()
                        Button("Download") { model.download([item]) }
                            .controlSize(.small)
                    }
                }
            }
            .width(min: 120, ideal: 200)
        }
        .contextMenu(forSelectionType: FeedItem.ID.self) { ids in
            let chosen = chosen(ids)
            Button("Download") { model.download(chosen) }
                .disabled(!chosen.contains(where: model.canDownload))
            if chosen.count == 1, model.downloadedFile(chosen[0]) != nil {
                Button("Open") { model.activate(chosen[0]) }
            }
        } primaryAction: { ids in
            for item in chosen(ids) { model.activate(item) }
        }
        .accessibilityIdentifier("feed.items")
    }

    private func chosen(_ ids: Set<FeedItem.ID>) -> [FeedItem] {
        items.filter { ids.contains($0.id) }
    }
}
