import Foundation
import MacDMModels
import MacDMTorrent

/// The lines of the General tab.
struct InfoLine: Identifiable, Equatable {
    enum ID: String, CaseIterable {
        case status, size, selected, downloaded, uploaded, ratio, uploadSpeed, peers, availability
        case added, started, completed, seedingSince
        case infoHash, infoHashV2, version, privacy, pieces, comment, creator, made, encryption, portForwarding
    }

    var id: ID
    var label: String
    var value: String
}

struct InfoSection: Identifiable, Equatable {
    var id: String { title }
    var title: String
    var lines: [InfoLine]
}

extension InspectorModel {
    var generalSections: [InfoSection] {
        guard let row, let torrent = row.job.torrent else { return [] }
        let job = row.job
        func line(_ id: InfoLine.ID, _ label: String, _ value: String) -> InfoLine {
            InfoLine(id: id, label: label, value: value)
        }
        func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

        var transfer = [line(.status, String(localized: "Status"), Self.status(row))]
        transfer.append(line(.size, String(localized: "Total size"), job.totalBytes.map(Format.bytes) ?? Format.none))
        if torrent.metadataComplete, torrent.files.contains(where: { !$0.wanted }) {
            transfer.append(line(.selected, String(localized: "Selected size"), Format.bytes(torrent.wantedBytes)))
        }
        transfer.append(line(.downloaded, String(localized: "Downloaded"),
                             Format.bytes(numbers?.downloaded ?? torrent.downloadedBytes)))
        transfer.append(line(.uploaded, String(localized: "Uploaded"), Format.bytes(row.uploaded ?? 0)))
        transfer.append(line(.ratio, String(localized: "Ratio"), Format.ratio(row.ratio)))
        if let numbers {
            transfer.append(line(.uploadSpeed, String(localized: "Upload speed"), Format.speed(numbers.uploadSpeed)))
            transfer.append(line(.peers, String(localized: "Peers"), String(
                localized: "\(numbers.peersConnected) connected, \(numbers.seedsConnected) of them complete, \(numbers.peersKnown) known")))
            if job.status != .completed {
                transfer.append(line(.availability, String(localized: "Complete copies"), Format.ratio(numbers.availability)))
            }
        }

        var dates = [line(.added, String(localized: "Added"), date(job.createdAt))]
        if let started = job.startedAt { dates.append(line(.started, String(localized: "Started"), date(started))) }
        if let completed = job.completedAt { dates.append(line(.completed, String(localized: "Completed"), date(completed))) }
        if case .active(let since) = torrent.seeding, job.isSeeding {
            dates.append(line(.seedingSince, String(localized: "Seeding since"), date(since)))
        }

        var about: [InfoLine] = []
        // Of a version 2 torrent the short hash is only the beginning of the long one.
        if torrent.metaVersion != .v2 || torrent.infoHashV2 == nil {
            about.append(line(.infoHash, torrent.infoHashV2 == nil ? String(localized: "Info hash") : String(localized: "Info hash, version 1"),
                              torrent.infoHash))
        }
        if let hash = torrent.infoHashV2 { about.append(line(.infoHashV2, String(localized: "Info hash, version 2"), hash)) }
        if let version = torrent.metaVersion {
            let format = switch version {
            case .v1: String(localized: "BitTorrent version 1")
            case .v2: String(localized: "BitTorrent version 2")
            case .hybrid: String(localized: "Both BitTorrent versions")
            }
            about.append(line(.version, String(localized: "Format"), format))
        }
        about.append(line(.privacy, String(localized: "Privacy"), torrent.isPrivate
            ? String(localized: "Private: peers come from its trackers only")
            : String(localized: "Public")))
        if torrent.metadataComplete, torrent.pieceCount > 0 {
            about.append(line(.pieces, String(localized: "Pieces"), String(
                localized: "\(torrent.pieceCount) pieces, \(Format.pieceLength(torrent.pieceLength)) each")))
        }
        if let comment = torrent.comment.flatMap(Self.plain) { about.append(line(.comment, String(localized: "Comment"), comment)) }
        if let creator = torrent.creator.flatMap(Self.plain) { about.append(line(.creator, String(localized: "Made with"), creator)) }
        if let made = torrent.creationDate { about.append(line(.made, String(localized: "Made on"), date(made))) }

        var encryption = switch app.settings.torrentEncryption {
        case .prefer: String(localized: "Preferred")
        case .require: String(localized: "Required")
        case .off: String(localized: "Off")
        }
        if let numbers, numbers.peersConnected > 0 {
            encryption = String(localized: "\(encryption), \(numbers.encryptedPeers) of \(numbers.peersConnected) peers encrypted")
        }
        var connection = [line(.encryption, String(localized: "Encryption"), encryption)]
        if let portForwarding {
            connection.append(line(.portForwarding, String(localized: "Port forwarding"),
                                   [portForwarding.summary, portForwarding.lastError].compactMap(\.self).joined(separator: ". ")))
        }

        return [InfoSection(title: String(localized: "Transfer"), lines: transfer),
                InfoSection(title: String(localized: "Dates"), lines: dates),
                InfoSection(title: String(localized: "Torrent"), lines: about),
                InfoSection(title: String(localized: "Connection"), lines: connection)]
    }

    /// What it is doing, in words.
    static func status(_ row: JobRow) -> String {
        if let note = row.statusNote { return note }
        return switch row.job.status {
        case .queued: String(localized: "Queued")
        case .waiting: String(localized: "Waiting")
        case .running: String(localized: "Downloading")
        case .paused: String(localized: "Paused")
        case .processing: String(localized: "Processing…")
        case .completed: row.job.isSeeding ? String(localized: "Seeding") : String(localized: "Completed")
        case .failed: String(localized: "Failed")
        }
    }

    var saveLocation: String? { job.map { $0.finalPath ?? $0.destinationDirectory } }

    func revealLocation() {
        guard let job else { return }
        app.perform(.showInFinder, on: [job.id])
    }

    /// The hash that `line` shows.
    func copyHash(_ line: InfoLine.ID) {
        guard let torrent = job?.torrent else { return }
        switch line {
        case .infoHash: app.copy(torrent.infoHash)
        case .infoHashV2: if let hash = torrent.infoHashV2 { app.copy(hash) }
        default: break
        }
    }

    static let maximumText = 500

    /// Text from the maker of the torrent, whom nobody knows: shortened, and without the marks that
    /// make text read differently from what it is.
    static func plain(_ text: String) -> String? {
        let marks: Set<Unicode.Scalar> = ["\u{200E}", "\u{200F}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
                                          "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{061C}"]
        let clean = String(String.UnicodeScalarView(text.unicodeScalars.prefix(maximumText * 8).filter { !marks.contains($0) }))
        let short = clean.prefix(maximumText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !short.isEmpty else { return nil }
        return clean.count > maximumText ? short + "…" : short
    }
}
