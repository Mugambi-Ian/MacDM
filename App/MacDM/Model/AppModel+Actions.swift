import Foundation
import MacDMModels

/// A pending confirmation before removing downloads.
struct Removal: Identifiable, Equatable {
    let id = UUID()
    var ids: [Job.ID]
    /// Unfinished for "Remove"; completed with a file for "Remove and Delete File".
    var affected: [Job]
}

/// A small sheet asking for one value.
struct Prompt: Identifiable, Equatable {
    enum Kind: Equatable { case updateLink, addMirror, speedLimit, torrentFiles, verify, uploadLimit, rename, newFolder, renameFolder }
    let id = UUID()
    var kind: Kind
    var ids: [Job.ID]
    /// For `newFolder` the folder it is made in; for `renameFolder` the folder itself.
    var folder: String?
}

/// What the Add sheet opens with.
struct AddRequest: Identifiable, Equatable {
    let id = UUID()
    var urls: [URL] = []
    var origin: JobOrigin = .manual
    var category: Category?
    /// Suggested by a `macdm://` link.
    var name: String?
    var referrer: URL?
    /// What a browser handed over for these links: names, cookies, and the like.
    var captured: [JobDraft] = []
    /// Those of them that were downloaded before.
    var finished: [Finished] = []

    struct Finished: Equatable {
        var draft: JobDraft
        var job: Job.ID
    }
}

extension AppModel {
    // MARK: Adding

    func showAddSheet(urls: [URL] = [], origin: JobOrigin = .manual, category: Category? = nil) {
        detailsID = nil
        addRequest = AddRequest(urls: urls, origin: origin, category: category)
    }

    func addFromClipboard() {
        showAddSheet(urls: URLExtraction.links(in: system.pasteboardText() ?? ""), origin: .clipboard)
    }

    /// Drop, paste, Dock. `immediately` is the Option key.
    func receive(_ urls: [URL], origin: JobOrigin, category: Category? = nil, immediately: Bool = false) {
        guard !urls.isEmpty else { return }
        if immediately {
            let drafts = urls.map { JobDraft(url: $0, origin: origin, category: category) }
            Task {
                let outcomes = await queue.submit(drafts)
                let existing = outcomes.compactMap { outcome -> Job.ID? in
                    switch outcome {
                    case .duplicate(let id), .duplicateCompleted(let id): id
                    default: nil
                    }
                }
                if !existing.isEmpty { show(Set(existing)) }
            }
        } else {
            showAddSheet(urls: urls, origin: origin, category: category)
        }
    }

    /// Selects jobs, leaving a filter or search that hides them.
    func show(_ ids: Set<Job.ID>) {
        searchText = ""
        sidebar = !ids.isEmpty && ids.isSubset(of: deleted) ? .deleted : .all
        selection = ids
    }

    // MARK: Menu commands

    func perform(_ action: JobAction, on ids: Set<Job.ID>) {
        let targets = orderedIDs(ids)
        let items = items(for: ids)
        guard action.isEnabled(for: items) else { return }
        let files = items.compactMap { $0.finalPath.map { URL(filePath: $0) } }
        switch action {
        case .open: open(files)
        case .showInFinder: showInFinder(targets)
        case .quickLook: quickLook(files)
        case .resume: command { await $0.resume(targets) }
        case .pause: command { await $0.pause(targets) }
        case .startNow: command { await $0.startNow(targets) }
        case .retry:
            let failed = items.filter { $0.status == .failed }.map(\.id)
            command { await $0.resume(failed) }
        case .getInfo:
            // A torrent has a window of its own (spec/13 section 20.18).
            if items[0].kind == .torrent, let openInspector {
                selection = [targets[0]]
                detailsID = nil
                openInspector()
            } else {
                showDetails(targets[0])
            }
        case .copyLink:
            copy(jobs(targets).compactMap { $0.magnetLink ?? $0.primaryURL?.absoluteString }.joined(separator: "\n"))
        case .copyPath:
            copy(files.map { $0.path(percentEncoded: false) }.joined(separator: "\n"))
        case .updateLink: prompt = Prompt(kind: .updateLink, ids: targets)
        case .addMirror: prompt = Prompt(kind: .addMirror, ids: targets)
        case .speedLimit: prompt = Prompt(kind: .speedLimit, ids: targets)
        case .moveTop: move(targets, before: order.first { !ids.contains($0) })
        case .moveBottom: move(targets, before: nil)
        case .downloadAgain:
            let again = items.filter { $0.status == .completed || $0.status == .failed }.map(\.id)
            let torrents = items.filter { $0.filesProblem != nil }.map(\.id)
            command { queue in
                // Keeps what is still there.
                for id in torrents { await queue.downloadTorrentAgain(id) }
                await queue.restart(again.filter { !torrents.contains($0) })
            }
        case .remove: requestRemove(ids)
        case .removeAndDelete:
            let completed = items.filter { $0.finalPath != nil || $0.hasTorrentFiles }.map(\.id)
            fileRemoval = Removal(ids: completed, affected: jobs(completed))
        case .verify: prompt = Prompt(kind: .verify, ids: targets)
        case .extract: extract(items.filter(\.isArchive).map(\.id))
        case .extractTo:
            let archives = items.filter(\.isArchive).map(\.id)
            Task { await extractElsewhere(archives) }
        case .keepAnyway:
            let kept = items.filter(\.isChecksumMismatch).map(\.id)
            command { queue in for id in kept { await queue.keepAnyway(id) } }
        case .startSeeding, .stopSeeding:
            let torrents = items.filter { $0.seeding != nil }.map(\.id)
            command { await $0.setSeeding(torrents, active: action == .startSeeding) }
        case .copyMagnet: copy(jobs(targets).compactMap(\.magnetLink).joined(separator: "\n"))
        case .copyInfoHash: copy(jobs(targets).compactMap(\.torrent?.infoHash).joined(separator: "\n"))
        case .chooseFiles: prompt = Prompt(kind: .torrentFiles, ids: targets)
        case .recheck: command { await $0.recheck(targets) }
        case .reannounce: command { await $0.reannounce(targets) }
        case .forceStart:
            let torrents = items.filter { $0.options != nil }
            forceStart(torrents.map(\.id), !torrents.allSatisfy { $0.options?.isForced == true })
        case .uploadLimit: prompt = Prompt(kind: .uploadLimit, ids: targets)
        case .superSeeding:
            let seeds = items.filter { $0.status == .completed && $0.seeding == .on }
            let isOn = !seeds.allSatisfy { $0.options?.superSeeding == true }
            changeOptions(seeds.map(\.id)) { $0.superSeeding = isOn }
        case .setLocation:
            let movable = items.filter { $0.status != .processing && $0.filesProblem != .missing }.map(\.id)
            Task { await chooseLocation(movable) }
        case .rename: prompt = Prompt(kind: .rename, ids: targets)
        case .locate: Task { await locate(targets[0]) }
        case .stopFileWork: stopFileWork(targets)
        case .torrentOptions, .connections, .priority, .category: break  // submenus
        }
    }

    /// "Extract To…": the owner chooses the folder, on another disk when this one has no room.
    func extractElsewhere(_ ids: [Job.ID]) async {
        guard let first = jobs(ids).first,
              let folder = await system.choose(FileChoice(
                kind: .folder, prompt: String(localized: "Extract Here"),
                message: String(localized: "Choose the folder to extract into."), directory: first.folder)) else { return }
        extract(ids, into: folder)
    }

    /// "Extract", one archive after another. The post-processor posts the notification when it is done.
    private func extract(_ ids: [Job.ID], into folder: URL? = nil) {
        var previous: Task<Void, Never>?
        for id in ids where extractions[id] == nil {
            let task = Task { [previous] in
                await previous?.value
                let said = Task.isCancelled ? nil : await extract(id, into: folder)
                boxes[id]?.row.unpacking = nil
                extractions[id] = nil
                // Last, when everything about it is settled: "Extract" can be chosen again at once.
                if let said { alert = said }
            }
            extractions[id] = task
            previous = task
        }
    }

    /// Returns what there is to say at the end. Ends early, without a word, when the task is cancelled.
    private func extract(_ id: Job.ID, into folder: URL?) async -> AppAlert? {
        var said: AppAlert?
        for await event in await queue.extract(id, into: folder) {
            switch event {
            case .stage(let stage):
                let isNew = boxes[id]?.row.unpacking == nil
                var unpacking = boxes[id]?.row.unpacking ?? Unpacking()
                if stage == .extracting {
                    unpacking.begin(at: .now)
                } else if isNew || unpacking.isChecking && (unpacking.fraction ?? 0) == 0 {
                    // Said again when the reading through itself begins: that is where its time starts.
                    unpacking.check(at: .now)
                }
                boxes[id]?.row.unpacking = unpacking
                // Nothing of the last attempt is left to read beside the new one.
                if isNew { await queue.extractionStarted(id) }
            case .size(let bytes):
                boxes[id]?.row.unpacking?.bytes = bytes
            case .fraction(let fraction):
                if let box = boxes[id], var unpacking = box.row.unpacking,
                   unpacking.reach(fraction, at: .now) { box.row.unpacking = unpacking }
            // Stopped by the owner, who knows.
            case .failed(let error, _) where error.code == "cancelled": break
            case .failed(let error, _):
                let next = error.code == "extractionFailed"
                    ? " " + String(localized: "Try Extract again, or download the archive again.") : ""
                said = AppAlert(title: String(localized: "“\(boxes[id]?.row.job.name ?? "")” was not extracted"),
                                detail: error.message + next)
                // Not when it is being extracted already.
                if error.code == "extractionFailed" { await queue.setExtraction(id, ExtractionResult(problem: error.message)) }
            case .done(let job):
                await queue.setExtraction(id, job.extraction)
                let new = job.warnings.filter { boxes[id]?.row.job.warnings.contains($0) == false }
                if !new.isEmpty {
                    said = AppAlert(title: String(localized: "“\(job.name)” was extracted with warnings"),
                                    detail: new.joined(separator: "\n") + "\n" + String(localized: "Check the extracted files."))
                }
            case .warning: break
            }
        }
        return said
    }

    /// "Stop" beside an archive that is being extracted. Stopping removes what was unpacked so far,
    /// which only the owner may decide: it is asked first.
    func stopExtracting(_ id: Job.ID) {
        guard boxes[id]?.row.isExtracting == true else { return }
        extractionToStop = id
    }

    /// "Stop and Remove" in that question. The archive is named by the button: the question is
    /// closed, and with it forgotten, before this runs.
    func confirmStopExtracting(_ id: Job.ID) async {
        extractionToStop = nil
        guard boxes[id]?.row.isExtracting == true else { return }
        // Said first, so that what is removed is removed because of it.
        await queue.stopExtracting(id)
        extractions[id]?.cancel()
    }

    func dismissExtractionProblem(_ id: Job.ID) {
        guard var result = boxes[id]?.row.job.extraction else { return }
        result.problem = nil
        command { [result] in await $0.setExtraction(id, result.folder == nil ? nil : result) }
    }

    /// The job that has this torrent already, whichever of its hashes either was added by.
    func torrentJob(_ torrent: TorrentState) -> Job.ID? {
        boxes.values.first { $0.row.job.torrent?.isSameTorrent(as: torrent) == true }?.id
    }

    /// The clipboard watcher must not offer what MacDM put there itself.
    func copy(_ text: String) {
        system.copy(text)
        desktop?.didWritePasteboard()
    }

    private func command(_ work: @escaping @Sendable (any QueueFacade) async -> Void) {
        let queue = queue
        Task { await work(queue) }
    }

    func pauseAll() { command { await $0.pauseAll() } }
    func resumeAll() { command { await $0.resumeAll() } }

    /// Toolbar: the selection, or everything when nothing is selected.
    func toolbarPause() {
        if selection.isEmpty { pauseAll() } else { perform(.pause, on: selection) }
    }

    func toolbarResume() {
        if selection.isEmpty { resumeAll() } else { perform(.resume, on: selection) }
    }

    // MARK: Open and look

    /// Double-click and Return.
    func activate(_ ids: Set<Job.ID>) {
        guard ids.count == 1, let id = ids.first, let job = boxes[id]?.row.job else {
            let files = items(for: ids).compactMap { $0.finalPath.map { URL(filePath: $0) } }
            open(files)
            return
        }
        if job.status == .completed, let path = job.finalPath {
            open([URL(filePath: path)])
        } else {
            showDetails(id)
        }
    }

    /// Space.
    func preview(_ ids: Set<Job.ID>) {
        let items = items(for: ids)
        let files = items.compactMap { $0.finalPath.map { URL(filePath: $0) } }
        if !files.isEmpty {
            quickLook(files)
        } else if items.count == 1 {
            showDetails(items[0].id)
        }
    }

    func open(_ files: [URL]) {
        for file in files {
            if FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
                system.open(file)
            } else {
                alert = AppAlert(title: String(localized: "“\(file.lastPathComponent)” can’t be found"),
                                 detail: String(localized: "It may have been moved or deleted. Look for it in the Trash, or download it again."))
            }
        }
    }

    private func quickLook(_ files: [URL]) {
        quickLookURLs = files
        quickLookURL = quickLookURL == nil ? files.first : nil
    }

    private func showInFinder(_ ids: [Job.ID]) {
        let urls = jobs(ids).flatMap { job -> [URL] in
            guard job.status == .completed, let path = job.finalPath else {
                return [URL(filePath: job.destinationDirectory, directoryHint: .isDirectory)]
            }
            let file = URL(filePath: path)
            guard let folder = job.extraction?.folder, FileManager.default.fileExists(atPath: folder) else { return [file] }
            // The archive may have been moved to the Trash once it was extracted.
            return (FileManager.default.fileExists(atPath: path) ? [file] : []) + [URL(filePath: folder, directoryHint: .isDirectory)]
        }
        system.reveal(urls)
    }

    func showDetails(_ id: Job.ID) {
        selection = [id]
        detailsAnchoredToRow = visibleRowIDs.contains(id) && visible.contains { $0.id == id }
        detailsID = id
    }

    // MARK: Remove

    /// Completed downloads leave the list at once; unfinished ones ask first.
    func requestRemove(_ ids: Set<Job.ID>) {
        let targets = orderedIDs(ids)
        let unfinished = jobs(targets).filter { $0.status != .completed }
        if unfinished.isEmpty {
            removeFromList(targets)
        } else {
            removal = Removal(ids: targets, affected: unfinished)
        }
    }

    func confirmRemove(_ removal: Removal, keepPartFiles: Bool) {
        let unfinished = removal.affected.map(\.id)
        let finished = removal.ids.filter { !unfinished.contains($0) }
        self.removal = nil
        command { await $0.remove(unfinished, partFile: keepPartFiles ? .keep : .delete) }
        if !finished.isEmpty { removeFromList(finished) }
    }

    func confirmRemoveAndDelete(_ removal: Removal) async {
        fileRemoval = nil
        // Others may have put files into a torrent's folder, so the client says what is the torrent's.
        let torrents = removal.affected.filter { $0.kind == .torrent }
        let others = removal.affected.filter { $0.kind != .torrent }
        let files = others.compactMap { $0.finalPath.map { URL(filePath: $0) } }
        let failed = await system.recycle(files)
        let kept = Set(failed.map { $0.path(percentEncoded: false) })
        let gone = others.filter { !kept.contains($0.finalPath ?? "") }.map(\.id)
        await queue.remove(gone, partFile: .delete)
        let stayed = torrents.isEmpty ? [] : await queue.removeWithData(torrents.map(\.id))
        let names = failed.map(\.lastPathComponent) + torrents.filter { stayed.contains($0.id) }.map(\.name)
        if names.count > 1 {
            let list = names.prefix(5).map { "“\($0)”" }.joined(separator: "\n") + (names.count > 5 ? "\n…" : "")
            alert = AppAlert(title: String(localized: "\(names.count) downloads could not be moved to the Trash"),
                             detail: String(localized: "They are still in your list. Show them in Finder to delete them there.") + "\n" + list)
        } else if let first = names.first {
            alert = AppAlert(title: String(localized: "“\(first)” could not be moved to the Trash"),
                             detail: String(localized: "It is still in your list. Show it in Finder to delete it there."))
        }
    }

    private func removeFromList(_ ids: [Job.ID]) {
        let removed = jobs(ids)
        guard !removed.isEmpty else { return }
        registerUndo(String(localized: "Remove")) { model in model.restore(removed) }
        command { await $0.remove(ids, partFile: .keep) }
    }

    private func restore(_ removed: [Job]) {
        registerUndo(String(localized: "Remove")) { model in model.removeAgain(removed) }
        // Its cookie and sign-in were deleted when it left the list.
        let jobs = removed.map { job in
            var job = job
            job.request.hasCookie = false
            job.request.hasAuthorization = false
            return job
        }
        command { await $0.insert(jobs) }
    }

    private func removeAgain(_ removed: [Job]) {
        registerUndo(String(localized: "Remove")) { model in model.restore(removed) }
        let ids = removed.map(\.id)
        command { await $0.remove(ids, partFile: .keep) }
    }

    // MARK: Priority, category, order

    func setPriority(_ ids: Set<Job.ID>, _ priority: Int) {
        let old = items(for: ids).map { ($0.id, $0.priority) }.filter { $0.1 != priority }
        guard !old.isEmpty else { return }
        applyPriorities(old.map { ($0.0, priority) }, undo: old)
    }

    private func applyPriorities(_ new: [(Job.ID, Int)], undo old: [(Job.ID, Int)]) {
        registerUndo(String(localized: "Priority Change")) { model in model.applyPriorities(old, undo: new) }
        command { queue in
            for (priority, group) in Dictionary(grouping: new, by: \.1) {
                await queue.setPriority(group.map(\.0), priority)
            }
        }
    }

    /// nil: automatic.
    func setCategory(_ ids: Set<Job.ID>, _ category: Category?) {
        let old = items(for: ids).map { ($0.id, $0.autoCategory ? nil : Optional($0.category)) }
        guard !old.isEmpty else { return }
        applyCategories(old.map { ($0.0, category) }, undo: old)
    }

    private func applyCategories(_ new: [(Job.ID, Category?)], undo old: [(Job.ID, Category?)]) {
        registerUndo(String(localized: "Category Change")) { model in model.applyCategories(old, undo: new) }
        command { queue in
            for (id, category) in new { await queue.update(id, .category(category)) }
        }
    }

    /// Moves jobs in the manual queue order; nil means the end.
    func move(_ ids: [Job.ID], before target: Job.ID?) {
        guard !ids.isEmpty, target.map({ !ids.contains($0) }) ?? true else { return }
        rebuild()
        applyMoves([(ids, target)], undo: restoringMoves(for: Set(ids)))
    }

    /// Moves that put the given jobs back where they are now, one at a time from the last.
    private func restoringMoves(for ids: Set<Job.ID>) -> [([Job.ID], Job.ID?)] {
        order.indices.reversed().compactMap { index in
            guard ids.contains(order[index]) else { return nil }
            return ([order[index]], index + 1 < order.count ? order[index + 1] : nil)
        }
    }

    private func applyMoves(_ moves: [([Job.ID], Job.ID?)], undo: [([Job.ID], Job.ID?)]) {
        registerUndo(String(localized: "Reorder")) { model in model.applyMoves(undo, undo: moves) }
        command { queue in
            for (ids, target) in moves { await queue.move(ids, before: target) }
        }
    }

    /// A row drop at `index` of the visible list, only meaningful in queue order.
    func drop(_ ids: [Job.ID], at index: Int) {
        guard sort.column == nil else { return }
        let moving = Set(ids)
        let target = visible.dropFirst(max(0, index)).first { !moving.contains($0.id) }?.id
        // Past the last visible row means just after it, which may not be the end of the whole queue.
        let fallback = visible.last { !moving.contains($0.id) }.flatMap { last in
            order.drop { $0 != last.id }.dropFirst().first { !moving.contains($0) }
        }
        move(orderedIDs(moving), before: target ?? fallback)
    }

    private func registerUndo(_ name: String, _ handler: @escaping @MainActor (AppModel) -> Void) {
        guard let undoManager else { return }
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { handler(model) }
        }
        undoManager.setActionName(name)
        undoManager.endUndoGrouping()
    }

    // MARK: Edits from the popover and prompts

    func update(_ id: Job.ID, _ change: JobEdit) {
        command { await $0.update(id, change) }
    }

    func update(_ ids: [Job.ID], _ change: JobEdit) {
        command { queue in
            for id in ids { await queue.update(id, change) }
        }
    }

    func updateLink(_ id: Job.ID, _ url: URL) async {
        do {
            try await queue.updateLink(id, newURL: url)
        } catch {
            alert = AppAlert(title: String(localized: "The link could not be updated"),
                             detail: ((error as? EngineError)?.message() ?? error.localizedDescription) + " "
                                 + String(localized: "Check the new link, then try again."))
        }
    }

    func addMirror(_ id: Job.ID, _ url: URL) {
        guard let job = boxes[id]?.row.job else { return }
        let mirrors = job.sources.dropFirst().map(\.url)
        guard url != job.primaryURL, !mirrors.contains(url) else { return }
        update(id, .mirrors(mirrors + [url]))
    }

    // MARK: Settings

    /// `change` runs twice: at once on the copy shown here, and then on what is stored, which another
    /// writer may have changed meanwhile. The copy then takes over the stored result. So `change` must do
    /// the same both times: make new ids and dates outside it.
    func updateSettings(_ change: @escaping @Sendable (inout Settings) -> Void) {
        change(&settings)
        desktop?.settingsChanged()
        settingsChanges += 1
        let number = settingsChanges
        // One save at a time, in the order the changes were made.
        settingsSave = Task { [previous = settingsSave, store = services.settings, queue] in
            await previous?.value
            do {
                let stored = try await store.update(change)
                // With a newer change on its way, `stored` is already out of date.
                if number == settingsChanges, stored != settings {
                    settings = stored
                    desktop?.settingsChanged()
                }
            } catch {
                alert = AppAlert(title: String(localized: "The settings could not be saved"),
                                 detail: error.localizedDescription + " "
                                     + String(localized: "Make sure the disk has free space, then make the change again."))
            }
            await queue.settingsDidChange()
            await live?.settingsWereSaved()
        }
    }

    func toggleLimit() {
        updateSettings { settings in
            settings.limitEnabled.toggle()
            if settings.limitEnabled && settings.globalLimit <= 0 { settings.globalLimit = 1_000_000 }
        }
    }

    func setGlobalLimit(_ limit: Int64?) {
        updateSettings { settings in
            settings.limitEnabled = limit != nil
            if let limit { settings.globalLimit = limit }
        }
    }

    // MARK: Sample data

    #if DEBUG
    func loadSampleData(_ count: Int) {
        guard let sample = services.sample else { return }
        let jobs = SampleData.jobs(count, directory: settings.downloadDirectory)
        Task { await sample.insert(jobs) }
    }
    #endif
}
