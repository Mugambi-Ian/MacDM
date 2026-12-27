import MacDMModels
import SwiftUI
import UniformTypeIdentifiers

/// The sidebar's "Feeds" section (spec/10 section 5.1). `tag` turns a feed into the sidebar's own
/// selection value.
struct FeedsSidebarSection<Tag: Hashable>: View {
    let model: FeedsModel
    let tag: (Feed.ID) -> Tag

    var body: some View {
        Section("Feeds") {
            ForEach(model.feeds) { feed in
                row(feed)
            }
            Button("Add Feed…", systemImage: "plus") { model.presentAdd() }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .onDrop(of: [.url, .plainText], isTargeted: nil, perform: drop)
                .contextMenu { Button("Add Feed…") { model.presentAdd() } }
                .accessibilityIdentifier("sidebar.addFeed")
        }
    }

    private func row(_ feed: Feed) -> some View {
        HStack {
            Label(feed.title, systemImage: "dot.radiowaves.up.forward")
                .foregroundStyle(feed.enabled ? .primary : .secondary)
            if let error = feed.lastError {
                Spacer()
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .help(error)
                    .accessibilityLabel("Feed error: \(error)")
            }
        }
        .badge(model.newCount(feed.id))
        .tag(tag(feed.id))
        .onDrop(of: [.url, .plainText], isTargeted: nil, perform: drop)
        .contextMenu {
            Button("Refresh") { model.refresh(feed.id) }
            Button("Edit…") { model.presentEdit(feed) }
            Button("Mark All as Seen") { model.markAllSeen(feed.id) }
                .disabled(model.newCount(feed.id) == 0)
            Button("Copy Feed Link") { model.copyLink(feed) }
            Divider()
            Button(feed.enabled ? "Disable" : "Enable") { model.setEnabled(!feed.enabled, for: feed) }
            Button("Remove…", role: .destructive) { model.removal = feed }
        }
        .accessibilityIdentifier("sidebar.feed")
    }

    /// The sheet's test fetch decides whether the link really is a feed.
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        Task {
            if let url = await LinkInput.urls(from: providers).first { model.presentAdd(url) }
        }
        return true
    }
}

/// The sheet and the removal confirmation, for the main window.
struct FeedPresentations: ViewModifier {
    @Bindable var model: FeedsModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.editor) { form in
                FeedEditorSheet(model: model, form: form)
            }
            .confirmationDialog(
                Text("Remove the feed “\(model.removal?.title ?? "")”?"),
                isPresented: Binding(get: { model.removal != nil }, set: { if !$0 { model.removal = nil } }),
                presenting: model.removal
            ) { feed in
                Button("Remove", role: .destructive) { model.remove(feed) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Downloads already added from it stay in the list.")
            }
    }
}

extension View {
    func feedPresentations(_ model: FeedsModel) -> some View { modifier(FeedPresentations(model: model)) }
}

/// File > Add Feed… (Option-Command-N).
struct AddFeedButton: View {
    let model: FeedsModel?
    /// The sheet needs the main window.
    var openWindow: () -> Void = {}

    var body: some View {
        Button("Add Feed…") {
            openWindow()
            model?.presentAdd()
        }
            .keyboardShortcut("n", modifiers: [.command, .option])
            .disabled(model == nil)
    }
}
