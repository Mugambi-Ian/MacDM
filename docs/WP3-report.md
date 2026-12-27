# WP3 report — HyperDM import and adoption

## Built

- `MacDMImport`: `HyperDMMeta.parse` and `hash8`; the lenient `state.json` reader; job and settings
  mapping; search and eligibility checks; safe cursors; adoption by `fclonefileat` with a full copy as
  the agreed fallback; plan, commit, and report.
- `macdm-cli import-preview` and `meta-dump`. They print no query strings, cookies, or headers.
- `HyperDMFixture` (tests only): writes `state.json`, `.meta`, and sparse `.part` files whose content
  is that of the range server for the same seed.

HyperDM's files are opened in one place, `ReadOnlyFile`, with `O_RDONLY`. The clone is made from that
open descriptor, so the file that was checked is the file that is cloned. After the clone, both files
and the running state are checked again; if anything changed, the clone is deleted and the job starts
from the beginning.

## Acceptance cases

| Case | State |
|---|---|
| I1 to I7, I11, I12, I14 to I18 | Pass. |
| I13 | Passes on a real exFAT disk image made with `hdiutil` (no privileges needed), and with an injected `ENOTSUP` and `EXDEV`. |
| I8, I9, I10 with the real engine | Written in `EngineAdoptionTests.swift`, compiled, **not run**. |
| I8, I9, I10 without the engine | Pass: `I8_adoptionOutputCompletes`, `I9_adoptionRewindsOverMissingData`, `I10_changedETagIsRefusedByTheServer`. A small test client continues the resume state against the range server; the SHA-256 matches, or the server answers 200 when the tag differs. |

To switch the engine cases on, set `MACDM_TEST_REAL_ENGINE=1` or make `realEngineIsAvailable` true in
`EngineAdoptionTests.swift`. The I8 engine case checks fetched bytes as a range, not as an exact
number, because re-splitting may request a tail twice. The exact number is checked without the engine.

## Not verified

- The real stores. `AtomicFile.write` is a stub here, so tests inject a writer for the report and the
  unmapped file. The default path that calls `AtomicFile` has not been run.
- Anything against real HyperDM data, or a HyperDM version other than the one in the specification.
- Other volumes that cannot clone, such as HFS+ and network shares.
- Data missing in the middle of a segment, with later data present. Neither the specified walk nor this
  one looks further back than the last non-zero byte. A checksum or archive test would find it.

Questions and choices: `docs/questions/WP3.md`.
