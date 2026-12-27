import Foundation
import MacDMModels
import SwiftUI
import Testing
@testable import MacDM

/// What the inspector shows of the later additions to the torrent client.
@MainActor
struct InspectorDataTests {
    private typealias Pieces = TorrentProgress.PieceMap

    private func state(_ lengths: [(Int64, Bool)], pieceLength: Int64 = 100, pieceCount: Int, version: TorrentMetaVersion? = .v1) -> TorrentState {
        TorrentState(infoHash: String(repeating: "c3", count: 20), pieceLength: pieceLength, pieceCount: pieceCount,
                     files: lengths.enumerated().map { TorrentFile(path: ["\($0)"], length: $1.0, wanted: $1.1) }, metaVersion: version)
    }

    private func setUp(_ torrent: TorrentState) -> (Fixture, InspectorModel, Job) {
        let job = Job(kind: .torrent, name: "T", sources: [Source(url: URL(filePath: "/nonexistent/x.torrent"))],
                      destinationDirectory: "/nonexistent", status: .running, torrent: torrent)
        let fixture = Fixture()
        fixture.show([job])
        fixture.model.selection = [job.id]
        let inspector = InspectorModel(app: fixture.model)
        inspector.show(job.id)
        return (fixture, inspector, job)
    }

    // MARK: Pieces

    @Test func bitsAreCountedAcrossBytes() {
        let bytes = (0..<9).map { UInt8(truncatingIfNeeded: $0 * 77 + 13) }
        let bits = PieceMap.Bits(Data(bytes))
        let pieces = Pieces(pieceCount: 72, verified: Data(bytes))
        for first in 0...72 {
            for end in first...72 {
                #expect(bits.count(first..<end) == (first..<end).count { pieces.isVerified($0) })
            }
        }
        #expect(bits.count(70..<900) == (70..<72).count { pieces.isVerified($0) })
    }

    @Test func theExactMapShowsEveryPiece() throws {
        // 0, 1 and 9 are here; 3 is half here; nobody has 5; 7 and 8 are not wanted.
        let pieces = Pieces(pieceCount: 10, verified: Data([0b1100_0000, 0b0100_0000]), started: [.init(piece: 3, received: 50, size: 100)],
                            availability: [1, 1, 1, 1, 1, 0, 2, 0, 0, 1])
        let map = try #require(PieceMap(pieces, wanted: [0..<7, 9..<10], cellLimit: 100))
        #expect(map.cells.map(\.state) == [.have, .have, .missing, .downloading, .missing, .unavailable, .missing, .unwanted, .unwanted, .have])
        #expect(map.cells[3].fraction == 0.5 && !map.isApproximate)
        #expect(map.have == 3 && map.downloading == 1 && map.missing == 4 && map.unwanted == 2)
        #expect(map.availability?.nowhere == 1 && map.availability?.summary.contains("0 to 2") == true)

        let small = try #require(PieceMap(pieces, wanted: nil, cellLimit: 5))
        #expect(small.cells.count == 5 && small.have == 3 && small.unwanted == 0 && small.have + small.downloading + small.missing == 10)
        #expect(small.cells[0].state == .have && small.cells[1].state == .downloading && small.cells[1].fraction == 0.25)
        #expect(small.cells[4].state == .partial)
    }

    @Test func numbersFromNowhereDoNoHarm() {
        let wild = Pieces(pieceCount: 4, verified: Data([0xFF, 0xFF]), started: [.init(piece: -1, received: 9, size: 0), .init(piece: 99, received: 1, size: 1)],
                          availability: [3], availabilityGroup: 0)
        #expect(PieceMap(wild, wanted: nil, cellLimit: 9)?.have == 4)
        #expect(PieceMap(Pieces(pieceCount: 9, verified: Data()), wanted: [], cellLimit: 9)?.unwanted == 9)
        #expect(PieceMap(Pieces(pieceCount: 0, verified: Data()), wanted: nil, cellLimit: 9) == nil)
    }

    @Test func T70_aHugeMapStaysBoundedAndExact() throws {
        let count = 1_000_001
        var verified = Data(repeating: 0xFF, count: count / 8 + 1)
        verified[5_000] = 0xFE
        let map = try #require(PieceMap(Pieces(pieceCount: count, verified: verified, availability: [Int](repeating: 1, count: 2_000),
                                               availabilityGroup: 501), wanted: nil, cellLimit: PieceMapLayout.maximumCells))
        #expect(map.cells.count == PieceMapLayout.maximumCells && map.have == count - 1 && map.missing == 1)
        #expect(map.cells.count { $0.state == .partial } == 1)
        #expect(map.availability?.parts.count == PieceMap.Availability.maximumParts && map.availability?.nowhere == nil)
    }

    @Test func theWantedPiecesFollowTheLayoutOfTheFiles() {
        // One after the other: both files touch piece 1.
        #expect(PieceMap.wantedPieces(state([(150, true), (150, false)], pieceCount: 3), pieceCount: 3) == [0..<2])
        #expect(PieceMap.wantedPieces(state([(150, false), (150, true)], pieceCount: 3), pieceCount: 3) == [1..<3])
        // Each on a piece of its own, as in version 2 or with padding.
        #expect(PieceMap.wantedPieces(state([(150, true), (150, false)], pieceCount: 4, version: .v2), pieceCount: 4) == [0..<2])
        #expect(PieceMap.wantedPieces(state([(50, false), (100, true)], pieceCount: 2, version: .v2), pieceCount: 2) == [1..<2])
        #expect(PieceMap.wantedPieces(state([(50, false), (100, true)], pieceCount: 2), pieceCount: 2) == [0..<2])
        #expect(PieceMap.wantedPieces(state([(100, true), (100, false), (100, true)], pieceCount: 3), pieceCount: 3) == [0..<1, 2..<3])
        #expect(PieceMap.wantedPieces(state([(150, true), (150, false)], pieceCount: 9), pieceCount: 9) == nil)
        #expect(PieceMap.wantedPieces(state([(.max, true), (.max, false)], pieceCount: 9), pieceCount: 9) == nil)
    }

    @Test func theInspectorPrefersTheExactMap() throws {
        let (_, inspector, job) = setUp(state([(100, true), (200, false)], pieceCount: 3))
        #expect(inspector.pieceMap(cellLimit: 10) == nil && inspector.startedPieces.rows.isEmpty)
        var pieces = Pieces(pieceCount: 3, verified: Data([0]), started: [.init(piece: 0, received: 10, size: 100)], availability: [1, 1, 1])
        func apply() { inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, pieces: pieces)) }
        apply()
        #expect(inspector.pieceMap(cellLimit: 10)?.cells.map(\.state) == [.downloading, .unwanted, .unwanted])
        let row = try #require(inspector.startedPieces.rows.first)
        pieces.started[0].received = 60
        apply()
        #expect(inspector.startedPieces.rows.first === row && row.value.received == 60)
        #expect(inspector.pieceMap(cellLimit: 10)?.cells[0].fraction == 0.6)
        inspector.apply(nil)
        #expect(inspector.startedPieces.rows.isEmpty && inspector.pieceMap(cellLimit: 10) == nil)
    }

    // MARK: General

    @Test func whatTheMakerSaysIsPlainShortText() {
        var torrent = state([(100, true)], pieceCount: 1)
        torrent.comment = "See [this](https://x.example.com) \u{202E}gpj.exe\n" + String(repeating: "x", count: 2_000)
        torrent.creator = " \u{202E} "
        torrent.creationDate = Date(timeIntervalSince1970: 1_000_000)
        let (_, inspector, _) = setUp(torrent)
        let lines = Dictionary(uniqueKeysWithValues: inspector.generalSections.flatMap(\.lines).map { ($0.id, $0.value) })
        let comment = lines[.comment] ?? ""
        // A `String`, which SwiftUI shows as it is: no link and no formatting comes of it.
        #expect(comment.hasPrefix("See [this](https://x.example.com) gpj.exe\nx") && comment.hasSuffix("x…") && comment.count == 501)
        #expect(lines[.creator] == nil && lines[.made] != nil && lines[.version] == "BitTorrent version 1")
    }

    @Test func eachHashCanBeCopied() {
        var torrent = state([(100, true)], pieceCount: 1, version: .hybrid)
        torrent.infoHashV2 = String(repeating: "d4", count: 32)
        let (fixture, inspector, _) = setUp(torrent)
        func ids() -> Set<InfoLine.ID> { Set(inspector.generalSections.flatMap(\.lines).map(\.id)) }
        #expect(ids().isSuperset(of: [.infoHash, .infoHashV2, .version]))
        inspector.copyHash(.infoHashV2)
        #expect(fixture.system.copied == torrent.infoHashV2)
        inspector.copyHash(.infoHash)
        #expect(fixture.system.copied == torrent.infoHash)

        torrent.metaVersion = .v2
        let (_, second, _) = setUp(torrent)
        let shown = second.generalSections.flatMap(\.lines).map(\.id)
        #expect(!shown.contains(.infoHash) && shown.contains(.infoHashV2))
    }

    @Test func webSeedsShowTheirStateAndOnlyTheirHost() {
        var torrent = state([(100, true)], pieceCount: 1)
        torrent.webSeeds = ["http://files.example.com/s3cret/a.bin"]
        let (_, inspector, job) = setUp(torrent)
        #expect(inspector.webSeeds.map(\.host) == ["files.example.com"] && inspector.webSeeds.first?.status == "Not active")
        inspector.apply(TorrentProgress(jobID: job.id, phase: .downloading, webSeeds: [
            .init(host: "a", status: .downloading, connections: 1, bytesPerSecond: 1_000, downloadedBytes: 5_000),
            .init(host: "a", status: .waiting("busy")), .init(host: "b", status: .dropped("no ranges")), .init(host: "c", status: .idle)]))
        #expect(inspector.webSeeds.map(\.status) == ["Downloading, \(Format.speed(1_000))", "Waiting to try again", "Not used any more", "Not needed now"])
        #expect(inspector.webSeeds[1].detail == "busy" && inspector.webSeeds[2].detail == "no ranges")
        #expect(inspector.webSeeds[0].detail?.contains("downloaded") == true)
    }

    @Test func everySourceOfPeersHasAName() {
        var peer = PeerValue(address: "10.0.0.1:1", client: "C", progress: 0, downloadBytesPerSecond: 0, uploadBytesPerSecond: 0, flags: [])
        #expect(PeerColumn.sourceText(peer) == "Added by you")
        let names = PeerValue.Source.allCases.map { source in
            peer.source = source
            return PeerColumn.sourceText(peer)
        }
        #expect(Set(names).count == PeerValue.Source.allCases.count && !names.contains(Format.none))
    }

    // MARK: Layout

    @Test func theNewPartsLayOut() {
        var torrent = state([(1_000, true)], pieceCount: 10)
        torrent.comment = "A comment"
        torrent.infoHashV2 = String(repeating: "d4", count: 32)
        let (_, inspector, job) = setUp(torrent)
        inspector.apply(TorrentProgress(
            jobID: job.id, phase: .downloading,
            pieces: Pieces(pieceCount: 10, verified: Data([0xF0, 0]), started: [.init(piece: 5, received: 5, size: 100)],
                           availability: [0, 1, 2, 3, 4, 5, 0, 0, 1, 1]),
            webSeeds: [.init(host: "a", status: .waiting("busy"))]))
        for view in [AnyView(InspectorGeneralTab(inspector: inspector)), AnyView(InspectorPiecesTab(inspector: inspector)),
                     AnyView(AddTrackersSheet(inspector: inspector))] {
            draw(view)
        }
    }
}

/// Builds, lays out and draws a view without a window.
@MainActor
func draw(_ view: some View, width: Double = 760, height: Double = 620) {
    let host = NSHostingView(rootView: view.frame(width: width, height: height))
    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
    host.layoutSubtreeIfNeeded()
    #expect(host.fittingSize.width > 100)
    _ = host.bitmapImageRepForCachingDisplay(in: host.bounds).map { host.cacheDisplay(in: host.bounds, to: $0) }
}
