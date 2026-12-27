# Contract changes

Changes to public symbols after the contracts were frozen, newest work package last.

## WP8 — milestone 1 wiring

| Module | Change | Why |
|---|---|---|
| MacDMModels | `PostEvent.failed` gains `actualSHA256: String? = nil` | A checksum mismatch can report the hash it found. Patterns that match the case need a second element. |
| MacDMModels | `SystemActions.moveToTrash(_:) async throws` is a new requirement | One Trash for the core and the app. Every conformer has to add it. |
| MacDMModels | `URLExtraction.maximumLength` (65,536) | Longer links are dropped whole instead of being cut. |
| MacDMStore | `FileSettingsStore.setAsideDamagedFile() async throws -> URL?` | The app can start with a damaged settings file. |
| MacDMImport | `ImportEnvironment.hyperDMVersion`, and a defaulted parameter of its initialiser | The version in the import report. |
| MacDMTestSupport | `LoopbackGuard.install(in:log:) -> Log` and `LoopbackGuard.Log`; static `violations` removed | A violation belongs to the test that caused it. Names ending in `.localhost` now count as loopback. |
| MacDMTestSupport | `Process.waitByPolling(milliseconds:)` | `RangeServer.stop()` cannot hang. |
| Package.swift | `MacDMTestSupport` is a library product | The app's unit tests use it. |
