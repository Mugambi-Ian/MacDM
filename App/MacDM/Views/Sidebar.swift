import MacDMModels
import SwiftUI
import UniformTypeIdentifiers

struct Sidebar: View {
    let model: AppModel

    var body: some View {
        List(selection: Binding<SidebarItem?>(get: { model.sidebar }, set: { if let item = $0 { model.sidebar = item } })) {
            if model.search != nil { row(.search) }
            Section("Library") {
                ForEach(SidebarItem.library + [.deleted], id: \.self) { item in
                    row(item)
                }
            }
            Section("Torrents") {
                ForEach(SidebarItem.torrentGroup, id: \.self) { item in
                    row(item)
                }
            }
            Section("Categories") {
                ForEach(Category.allCases, id: \.self) { category in
                    row(.category(category))
                        .onDrop(of: LinkInput.dropTypes, isTargeted: nil) { providers in
                            drop(providers, into: category)
                        }
                }
            }
            if let feeds = model.feeds { FeedsSidebarSection(model: feeds, tag: SidebarItem.feed) }
        }
        .onPasteCommand(of: LinkInput.pasteTypes, perform: paste)
        .listStyle(.sidebar)
        .accessibilityIdentifier("sidebar")
    }

    private func row(_ item: SidebarItem) -> some View {
        Label(item.title, systemImage: item.symbol)
            .badge(model.badges[item] ?? 0)
            .tag(item)
            .accessibilityIdentifier("sidebar.\(item.rawValue)")
    }

    /// A link pasted while a feed is selected is a new feed; anywhere else it is a download.
    private func paste(_ providers: [NSItemProvider]) {
        let feeds = model.sidebar.feedID == nil ? nil : model.feeds
        Task {
            let urls = await LinkInput.urls(from: providers)
            if let feeds {
                if let url = urls.first { feeds.presentAdd(url) }
            } else {
                model.receive(urls, origin: .manual)
            }
        }
    }

    private func drop(_ providers: [NSItemProvider], into category: Category) -> Bool {
        guard !providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.macdmJob.identifier) }) else {
            return false
        }
        let immediately = NSEvent.modifierFlags.contains(.option)
        Task {
            let urls = await LinkInput.urls(from: providers)
            model.receive(urls, origin: .dragDrop, category: category, immediately: immediately)
        }
        return true
    }
}
