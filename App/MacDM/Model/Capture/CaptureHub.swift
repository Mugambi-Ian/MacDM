import AppKit
import MacDMModels
import Observation

/// Where `macdm://` links, the Services entry, and the App Intents meet the model. It holds what
/// arrives before the queue has started, which is how a launch by one of them works, and never
/// replaces a sheet that is open: a web page must not be able to change one under the owner's hand.
@MainActor
final class CaptureHub {
    static let shared = CaptureHub()

    /// Requests held while a sheet is open. A page that floods the scheme loses the rest.
    static let maximumWaiting = 5

    struct NotReady: Error {}

    private(set) var model: AppModel?
    private var waiting: [AddRequest] = []
    private var observing = false
    /// Replaces the model's own window handling in tests.
    private let bringForward: (@MainActor () -> Void)?
    private let patience: Duration

    init(patience: Duration = .seconds(30), bringForward: (@MainActor () -> Void)? = nil) {
        self.patience = patience
        self.bringForward = bringForward
    }

    /// Called once `AppModel.start()` has returned.
    func modelDidStart(_ model: AppModel) {
        self.model = model
    }

    func readyModel() async throws -> AppModel {
        let clock = ContinuousClock()
        let deadline = clock.now + patience
        while true {
            if let model { return model }
            guard clock.now < deadline else { throw NotReady() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: What the system asks the app to open

    /// `macdm:` and magnet links can come from any web page, so they count as such. Files, and web
    /// links dropped on the Dock icon, are the owner's own doing.
    func open(_ urls: [URL]) {
        let links = urls.filter { $0.scheme?.lowercased() == MacDMLink.scheme }.compactMap(MacDMLink.parse)
        let magnets = LinkInput.unique(urls.filter(TorrentLink.isMagnet).compactMap { MacDMLink.target($0.absoluteString) })
        let others = urls.filter { !TorrentLink.isMagnet($0) && $0.scheme?.lowercased() != MacDMLink.scheme }
        guard !links.isEmpty || !magnets.isEmpty || !others.isEmpty else { return }
        Task {
            for link in links { await handle(link) }
            let opened = LinkInput.urls(opened: others)
            guard !magnets.isEmpty || !opened.isEmpty, let model = try? await readyModel() else { return }
            if !magnets.isEmpty { present(AddRequest(urls: magnets, origin: .urlScheme), in: model) }
            if !opened.isEmpty { present(AddRequest(urls: opened, origin: .dragDrop), in: model) }
        }
    }

    func handle(_ link: MacDMLink) async {
        guard let model = try? await readyModel() else { return }
        switch link {
        case .show(let id):
            showMainWindow(of: model)
            guard let id else { return }
            // Right after a launch the queue's first events may still be on their way.
            for _ in 0..<100 where model.boxes[id] == nil {
                try? await Task.sleep(for: .milliseconds(20))
            }
            if model.boxes[id] != nil { model.show([id]) }
        case .add(let urls, let referrer, let name):
            present(AddRequest(urls: urls, origin: .urlScheme, name: name, referrer: referrer), in: model)
        }
    }

    // MARK: The Add sheet

    func addFromService(_ urls: [URL]) {
        Task {
            guard !urls.isEmpty, let model = try? await readyModel() else { return }
            present(AddRequest(urls: urls, origin: .service), in: model)
        }
    }

    /// Opens the sheet for links a browser handed over. `finished` are those downloaded before.
    func confirm(_ drafts: [JobDraft], finished: [AddRequest.Finished] = [], in model: AppModel) {
        guard let origin = drafts.first?.origin else { return }
        present(AddRequest(urls: LinkInput.unique(drafts.map(\.url)), origin: origin, captured: drafts, finished: finished), in: model)
    }

    /// A question about what a browser handed over is on its way: the owner has to see the window.
    func bringForward(_ model: AppModel) { showMainWindow(of: model) }

    private func present(_ request: AddRequest, in model: AppModel) {
        showMainWindow(of: model)
        guard waiting.count < Self.maximumWaiting,
              !waiting.contains(where: { $0.urls == request.urls && $0.origin == request.origin })
        else { return }
        waiting.append(request)
        presentNext(in: model)
    }

    private func presentNext(in model: AppModel) {
        guard !waiting.isEmpty, !observing else { return }
        let busy = withObservationTracking {
            model.addRequest != nil || model.prompt != nil || model.importSession != nil || model.browserImport != nil
                || model.linkOffer != nil
                || model.feeds?.editor != nil
        } onChange: { [weak self, weak model] in
            // Runs before the change lands; look again afterwards.
            Task { @MainActor in
                guard let self, let model else { return }
                self.observing = false
                self.presentNext(in: model)
            }
        }
        if busy {
            observing = true
        } else {
            model.detailsID = nil
            model.addRequest = waiting.removeFirst()
            presentNext(in: model)
        }
    }

    // MARK: Window

    /// Opens the window again if it was closed: the desktop services hold SwiftUI's `openWindow`.
    private func showMainWindow(of model: AppModel) {
        if let bringForward { bringForward() } else { model.desktop?.showMainWindow() }
    }
}
