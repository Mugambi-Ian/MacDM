import MacDMModels
import QuickLook
import SwiftUI

struct MainWindow: View {
    @Bindable var model: AppModel
    /// Toolbars with the same name share their items: two windows at once need two names.
    var toolbarID = "main"
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model)
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 280)
        } detail: {
            content
                .modifier(ClipboardOfferBanner(model: model))
                .safeAreaInset(edge: .bottom, spacing: 0) { StatusBar(model: model) }
        }
        .frame(minWidth: 720, minHeight: 420)
        .searchable(text: $model.searchText, isPresented: $model.isSearchPresented, placement: .toolbar,
                    prompt: Text("Search"))
        .toolbar(id: toolbarID) { MainToolbar(model: model) }
        .quickLookPreview($model.quickLookURL, in: model.quickLookURLs)
        .task { await RelativeClock.shared.run() }
        // Coming back from the Finder, where a file may have been deleted.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.checkFiles() }
        }
        .onAppear { model.undoManager = undoManager }
        .onChange(of: undoManager) { model.undoManager = undoManager }
        .sheet(item: $model.addRequest) { request in AddSheet(model: model, request: request) }
        .sheet(item: $model.prompt) { prompt in PromptSheet(model: model, prompt: prompt) }
        .sheet(item: $model.creation) { form in CreateTorrentSheet(model: model, form: form) }
        .fileImporter(isPresented: $model.isChoosingTorrent, allowedContentTypes: [.torrent], allowsMultipleSelection: true) { result in
            if case .success(let files) = result { model.receive(LinkInput.urls(opened: files), origin: .manual) }
        }
        .modifier(RemovalAlerts(model: model))
        .modifier(LinkOfferAlert(model: model))
        .modifier(StopExtractionAlert(model: model))
        .modifier(UpdateAlert(model: model))
        .modifier(OptionalFeedPresentations(model: model.feeds))
        .alert(Text(verbatim: model.alert?.title ?? ""),
               isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
               presenting: model.alert) { _ in
            Button("OK") {}
        } message: { alert in
            Text(verbatim: alert.detail)
        }
    }

    @ViewBuilder private var content: some View {
        if let search = model.search, model.sidebar == .search {
            SearchView(model: search)
        } else if let feeds = model.feeds, let id = model.sidebar.feedID {
            FeedDetailView(model: feeds, feedID: id)
        } else {
            JobTable(model: model)
        }
    }
}

private struct OptionalFeedPresentations: ViewModifier {
    let model: FeedsModel?

    func body(content: Content) -> some View {
        // In the background, so that the window keeps its state when the feeds arrive.
        content.background { if let model { Color.clear.feedPresentations(model) } }
    }
}

/// "Start Over" for a new link of a file that is already downloaded (spec/07 section 2.2).
private struct LinkOfferAlert: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        // Its own view: the window has other alerts.
        content.background {
            Color.clear.alert(
                Text(verbatim: model.linkOffer?.title ?? ""),
                isPresented: Binding(get: { model.linkOffer != nil },
                                     set: { if !$0, let offer = model.linkOffer { model.dismiss(offer) } }),
                presenting: model.linkOffer
            ) { offer in
                Button("Start Over") { Task { await model.startOver(offer) } }
                Button("Cancel", role: .cancel) { model.dismiss(offer) }
            } message: { offer in
                Text(verbatim: offer.detail)
            }
        }
    }
}

/// "Stop" on an extraction removes what was unpacked so far, so it asks (spec/09 section 5.4).
private struct StopExtractionAlert: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content.background {
            Color.clear.alert(
                Text("Stop extracting “\(model.extractionToStop.flatMap { model.boxes[$0]?.row.job.name } ?? "")”?"),
                isPresented: Binding(get: { model.extractionToStop != nil }, set: { if !$0 { model.extractionToStop = nil } }),
                presenting: model.extractionToStop
            ) { id in
                // Closing the question forgets which archive it was about: the button remembers.
                Button("Stop and Remove", role: .destructive) { Task { await model.confirmStopExtracting(id) } }
                Button("Keep Extracting", role: .cancel) { model.extractionToStop = nil }
            } message: { _ in
                Text("What has been unpacked so far will be removed. The archive itself stays.")
            }
        }
    }
}

/// What a check for a new version found (spec/05 section 16).
private struct UpdateAlert: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content.background {
            Color.clear.alert(
                Text(verbatim: model.updateNotice?.title ?? ""),
                isPresented: Binding(get: { model.updateNotice != nil }, set: { if !$0 { model.updateNotice = nil } }),
                presenting: model.updateNotice
            ) { notice in
                if case .available(_, _, let page) = notice {
                    Button("View Release") { model.system.open(page) }
                        .keyboardShortcut(.defaultAction)
                    Button("Later", role: .cancel) {}
                } else {
                    Button("OK") {}
                }
            } message: { notice in
                Text(verbatim: notice.detail)
            }
        }
    }
}

private struct RemovalAlerts: ViewModifier {
    @Bindable var model: AppModel
    @State private var keepPartFiles = false

    func body(content: Content) -> some View {
        content
            .alert(RemovalWording.title(model.removal?.ids.count ?? 0),
                   isPresented: Binding(get: { model.removal != nil }, set: { if !$0 { model.removal = nil } }),
                   presenting: model.removal) { removal in
                Button("Remove", role: .destructive) { model.confirmRemove(removal, keepPartFiles: keepPartFiles) }
                Button("Cancel", role: .cancel) {}
            } message: { removal in
                if removal.affected.count == 1 {
                    Text("The partial file will be deleted.")
                } else {
                    Text("Partial files will be deleted.")
                }
            }
            .dialogSuppressionToggle("Keep partial files", isSuppressed: $keepPartFiles)
            .onChange(of: model.removal) { keepPartFiles = false }
            .background {
                // A second alert needs its own view.
                Color.clear.alert(
                    RemovalWording.deleteTitle(model.fileRemoval?.affected ?? []),
                    isPresented: Binding(get: { model.fileRemoval != nil }, set: { if !$0 { model.fileRemoval = nil } }),
                    presenting: model.fileRemoval
                ) { removal in
                    Button("Move to Trash", role: .destructive) { Task { await model.confirmRemoveAndDelete(removal) } }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("You can get files back from the Trash.")
                }
            }
    }
}
