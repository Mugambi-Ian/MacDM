import Foundation
import MacDMModels

/// A new link for a file that is already downloaded: the owner is asked whether to start over
/// (spec/07 section 2.2).
struct LinkOffer: Identifiable, Equatable {
    let id = UUID()
    var draft: JobDraft
    var job: Job.ID
    var name: String

    var title: String { String(localized: "“\(name)” is already downloaded") }
    var detail: String { String(localized: "Start over to download it again with the new link. The file you have is kept.") }
}

extension AppModel {
    /// How long one question stays away before the next: an alert cannot follow another at once.
    static let offerGap: Duration = .milliseconds(400)

    /// Looks for the file of each link among the downloads there are, whatever their links
    /// (spec/07 section 2.2). nil: the file is new, and the link is still to be added.
    ///
    /// - An unfinished download goes on with the new link and keeps what it has: `.duplicate`.
    ///   If the link turns out to be another file of the same name, it is added: `.added`.
    /// - A finished one is asked about: `.duplicateCompleted`.
    func takeUp(_ drafts: [JobDraft]) async -> [AddOutcome?] {
        guard drafts.contains(where: { !$0.allowDuplicate && $0.torrent == nil }) else { return drafts.map { _ in nil } }
        var outcomes: [AddOutcome?] = []
        for draft in drafts {
            let jobs = await queue.allJobs()
            // The queue itself knows a link that it has.
            if jobs.contains(where: { $0.primaryURL == draft.url }) {
                outcomes.append(nil)
            } else if let job = draft.unfinishedJob(among: jobs) {
                outcomes.append(await carryOn(job, with: draft))
            } else if let job = draft.finishedJob(among: jobs.filter { !deleted.contains($0.id) }) {
                ask(LinkOffer(draft: draft, job: job.id, name: job.name))
                outcomes.append(.duplicateCompleted(existing: job.id))
            } else {
                outcomes.append(nil)
            }
        }
        return outcomes
    }

    /// The download that has part of the file takes the new link, if it is the same file, and runs.
    private func carryOn(_ job: Job, with draft: JobDraft) async -> AddOutcome {
        show([job.id])
        // One that runs has a link that works.
        guard job.status != .running else { return .duplicate(existing: job.id) }
        let secrets = draft.givenSecrets
        do {
            try await queue.updateLink(job.id, newURL: draft.url, secrets: secrets.isEmpty ? nil : secrets)
            if job.status == .paused || job.status == .failed { await queue.resume([job.id]) }
            return .duplicate(existing: job.id)
        } catch EngineError.sourceMismatch {
            // The same name and another file: a download of its own.
            var separate = draft
            separate.allowDuplicate = true
            guard let outcome = await queue.submit([separate]).first, let added = outcome.addedID else {
                return .duplicate(existing: job.id)
            }
            show([added])
            alert = AppAlert(
                title: String(localized: "The new link is for a different file"),
                detail: String(localized: "“\(job.name)” keeps its progress and its old link. The new link was added as a separate download."))
            return outcome
        } catch {
            alert = AppAlert(
                title: String(localized: "The link could not be updated"),
                detail: ((error as? EngineError)?.message() ?? error.localizedDescription) + " "
                    + String(localized: "“\(job.name)” keeps its progress. Choose Update Link to try again."))
            return .duplicate(existing: job.id)
        }
    }

    /// One question for each download: a newer link for the same one takes the place of the older.
    private func ask(_ offer: LinkOffer) {
        if linkOffer?.job == offer.job {
            linkOffer?.draft = offer.draft
        } else if let index = waitingOffers.firstIndex(where: { $0.job == offer.job }) {
            waitingOffers[index].draft = offer.draft
        } else {
            waitingOffers.append(offer)
            showNextOffer()
        }
    }

    /// Not over the Add sheet, which may be what asked.
    func showNextOffer(after delay: Duration = .zero) {
        guard linkOffer == nil, addRequest == nil, !waitingOffers.isEmpty else { return }
        if delay == .zero {
            linkOffer = waitingOffers.removeFirst()
        } else {
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                self?.showNextOffer()
            }
        }
    }

    func dismiss(_ offer: LinkOffer) {
        guard linkOffer?.id == offer.id else { return }
        linkOffer = nil
        showNextOffer(after: Self.offerGap)
    }

    /// "Start Over": the file again from the beginning, beside the one there is. What becomes of
    /// two files of one name is the owner's setting, as for "Download Again".
    func startOver(_ offer: LinkOffer) async {
        dismiss(offer)
        var draft = offer.draft
        draft.allowDuplicate = true
        if draft.destinationDirectory == nil,
           let folder = await queue.allJobs().first(where: { $0.id == offer.job })?.destinationDirectory,
           folder != settings.downloadDirectory {
            draft.destinationDirectory = folder
        }
        switch await queue.submit([draft]).first {
        case .added(let id): show([id])
        case .rejected(let error):
            alert = AppAlert(title: String(localized: "The download could not be started over"), detail: error.message)
        default: break
        }
    }

    /// The Add sheet: only links whose files are not here yet are added.
    func add(_ drafts: [JobDraft], from form: AddForm) async -> Bool {
        let taken = await takeUp(drafts)
        let rest = zip(drafts, taken).filter { $0.1 == nil }.map(\.0)
        return rest.isEmpty ? true : await form.submit(rest, to: queue)
    }
}
