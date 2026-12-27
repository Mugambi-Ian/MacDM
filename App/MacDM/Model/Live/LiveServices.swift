import Foundation
import MacDMCapture
import MacDMFeeds
import MacDMModels
import MacDMPost
import MacDMSearch

/// What runs beside the queue once it has started: the server for the browser extension, the feeds,
/// torrent search, and what is done after downloads.
@MainActor
final class LiveServices {
    let control: CaptureServerControl
    let feeds: FeedsModel
    let search: SearchModel
    let searchSettings: SearchSettingsModel
    /// nil without a desktop to show its questions on.
    let afterAll: AfterAllCoordinator?
    private var extractions: Task<Void, Never>?
    private let stack: CoreStack

    private struct Listener: Equatable {
        var enabled: Bool
        var port: Int
        init(_ settings: Settings) {
            enabled = settings.captureAPIEnabled
            port = settings.captureAPIPort
        }
    }

    /// What the server was last asked for. nil: not started, or stopped.
    private var asked: Listener?
    /// Requests to the server, in the order they were made.
    private var asking: Task<Void, Never>?

    init(model: AppModel, stack: CoreStack, hub: CaptureHub) {
        self.stack = stack
        // The server is started and stopped through `control` only, which knows its state.
        control = CaptureServerControl(server: CaptureServer(paths: stack.paths, handler: CaptureBridge(model: model, hub: hub)))
        feeds = FeedsModel(controller: stack.feeds, settings: stack.settings) { [weak model] id in
            model?.boxes[id].map { box in
                FeedJobState(status: box.row.job.status, fraction: box.row.fraction, finalPath: box.row.job.finalPath)
            }
        }
        let client = SearchClient(secrets: stack.secrets)
        search = SearchModel(client: client, settings: stack.settings, torrentDirectory: stack.paths.incomingTorrentsDirectory) {
            [weak model] urls, immediately in
            model?.receive(urls, origin: .manual, immediately: immediately)
        }
        searchSettings = SearchSettingsModel(settings: stack.settings, secrets: stack.secrets, client: client)
        afterAll = AfterAllCoordinator.install(model: model, settings: stack.settings, secrets: stack.secrets,
                                               system: stack.actions, queue: model.queue)
        if let notifications = model.desktop?.notifications {
            let stream = stack.post.extractions()
            let failures = stack.post.extractionFailures()
            let outcomes = stack.post.extractions()
            extractions = Task { [queue = model.queue] in
                async let done: Void = notifications.follow(stream)
                async let sets: Void = Self.followSets(outcomes, in: queue)
                await notifications.follow(failures)
                _ = await (done, sets)
            }
        }
        searchSettings.sourcesDidChange = { [weak model, search] sources in
            model?.settings.searchSources = sources
            Task { await search.reloadSources() }
        }
        search.copyText = { [weak model] in model?.copy($0) }
        feeds.feedsDidChange = { [weak model] in model?.feedsDidChange($0) }
        feeds.copyText = { [weak model] in model?.copy($0) }
        feeds.openFile = { [weak model] in model?.system.open($0) }
    }

    /// A set is extracted once, by the download that completes it. The rows of the other parts say so too.
    private nonisolated static func followSets(_ extractions: AsyncStream<PostProcessor.Extraction>, in queue: any QueueFacade) async {
        for await extraction in extractions {
            let result = ExtractionResult(folder: extraction.folder.path(percentEncoded: false))
            for job in await queue.allJobs() where job.archiveSetID == extraction.setID && job.id != extraction.jobID {
                await queue.setExtraction(job.id, result)
            }
        }
    }

    func start(_ settings: Settings) async {
        CaptureSettingsServices.control = control
        follow(Listener(settings))
        await asking?.value
        await feeds.start()
    }

    /// Called for every change of the settings, whoever made it.
    func settingsChanged(_ settings: Settings) {
        guard asked != nil else { return }
        follow(Listener(settings))
    }

    /// Called once a change has reached the store, which is where the feeds read it.
    func settingsWereSaved() async { await stack.feeds.settingsDidChange() }

    private func follow(_ wanted: Listener) {
        guard wanted != asked else { return }
        asked = wanted
        asking = Task { [previous = asking, control] in
            await previous?.value
            _ = await control.apply(enabled: wanted.enabled, port: wanted.port)
        }
    }

    /// No more captures or feed items: the queue is about to stop.
    func stop() async {
        afterAll?.stop()
        extractions?.cancel()
        search.stop()
        asked = nil
        await asking?.value
        _ = await control.apply(enabled: false, port: 0)
        await feeds.stop()
        if CaptureSettingsServices.control as? CaptureServerControl === control {
            CaptureSettingsServices.control = UnavailableCapture()
        }
    }
}
