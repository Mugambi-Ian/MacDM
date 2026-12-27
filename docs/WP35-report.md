# WP35 report — torrent inspector (first half)

## Built

- Torrent inspector window (spec/13 section 20.18): one window that follows the selection; Command-I, the
  context menu and the toolbar's Get Info open it for a torrent. Tabs General, Trackers, Peers, Files, Pieces.
  Code: `App/MacDM/Model/Inspector/`, `App/MacDM/Views/Torrent/Inspector/`.
- Rows are diffed (`LiveRows`, `FileOutline`): a row keeps its identity and is written only when it changes.
  The main list no longer writes a row whose torrent numbers did not change.
- Tests: `App/MacDM/Tests/Unit/InspectorTests.swift` (T70).

Nobody has seen these views. They were only laid out and drawn into an off-screen bitmap.
