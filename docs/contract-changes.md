# Changes to the frozen contracts

## WP26: torrents (spec/13), granted in its brief

All additive. Data written before still loads.

- New file `Sources/MacDMModels/Torrent.swift`: `TorrentState`, `TorrentFile`, `SeedPolicy`, `SeedingState`,
  `TorrentInput`, `TorrentPreview`, `TorrentProgress`, `TorrentDownloading`.
- `JobKind.torrent`; `Job.torrent: TorrentState?`; `JobEvent.metadata(TorrentState)`.
- Nine settings, `torrentPort` to `torrentSeedPolicy` (spec/13 section 3).
- `EngineError`: `unsafePath`, `invalidTorrent`, `v2Unsupported`, `noPeers`, `metadataTimeout`,
  `filesMissing`, `portInUse` (spec/13 section 10.5).

Mechanical edits in other modules:

- `MacDMQueue/Execution.swift`: a torrent job fails with the code `torrentNotWired` instead of
  reaching the media downloader; discarding one does not call it either; `.metadata` is ignored.
- `MacDMQueue/Commands.swift`: a torrent job gets no `MediaSelection`.
- `MacDMQueueTests/BehaviourTests.swift`: one test of the above.
- `MacDMModelsTests/CodingTests.swift`: the "every field changed" fixtures include the new fields.

## WP29: encryption and port forwarding (spec/13 sections 3, 15, 16), granted in its brief

All additive. Data written before still loads.

- `Settings.torrentEncryption: TorrentEncryption` (`.prefer`) and `Settings.torrentPortForwarding: Bool` (`true`).
- `enum TorrentEncryption { prefer, require, off }` with `helpText`, the sentence of section 15.6.
- `TorrentProgress.PeerRow.isEncrypted`, last in its initialiser, default `false` (section 20.18 shows it).

`MacDMModelsTests/CodingTests.swift`: the "every field changed" and defaults tests include the new settings.
