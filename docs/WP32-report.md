# WP32 report — torrent search over sources the owner adds

## Built

- `MacDMSearch`: address rules, Torznab `caps` and `search`, result parsing over the hardened reader
  of `MacDMFeeds`, merging by info-hash, bounded fetching with a 15 s timeout, same-host redirects
  only, payload fetching for Download, and the source list (settings plus secret store).
- `MacDMModels`: `SearchSource`, `Settings.searchSources`, `SecretKey.searchAPIKey`.
- `MacDMTestSupport`: `ScriptedSource`, a scripted HTTP source on loopback.
- App, new files only: `Model/Search/` (`SearchModel`, `SearchSettingsModel`, `SearchSourceForm`),
  `Views/Search/SearchView`, `Views/Settings/SearchSettingsView`. **Not connected to the app yet.**
- `project.yml`: `MacDMSearch` added to the app and its unit tests.

No sources, names, or addresses ship with it. The module writes no log and keeps no query.

## To connect (integrator)

1. After the settings load, make one `SearchClient(secrets:)`, then
   `SearchModel(client:settings:torrentDirectory:add:)` and
   `SearchSettingsModel(settings:secrets:client:)`. `torrentDirectory`: a folder of its own under
   the data directory, for example `torrents/search`.
2. `add(urls, immediately)` gets `magnet:` links and `file:` addresses of `.torrent` files. Route
   them like `AppModel.receive(urls, origin:, immediately:)`. **Today's Add flow takes web links
   only** (`AddForm.parse` and `JobDraft` handling use `isWebURL`): the torrent integration has to
   accept both kinds. Decide there who deletes the `.torrent` files once the job holds its own copy;
   nothing deletes them now.
3. `SidebarItem.search`, a "Search" item (`magnifyingglass`) at the top of the sidebar, and
   `SearchView(model:)` in the detail area.
4. `Tab("Search", systemImage: "magnifyingglass") { SearchSettingsView(model:) }` in `SettingsView`.
5. `sourcesDidChange = { model.settings.searchSources = $0; Task { await searchModel.reloadSources() } }`.
6. The new strings are not yet in `Localizable.xcstrings`.
7. `docs/contracts.md` does not list the new symbols.

## Acceptance cases

T43, T44, T45 pass, as tests named after them (`Tests/MacDMSearchTests/AcceptanceTests.swift`; T45
also in `App/MacDM/Tests/Unit/SearchModelTests.swift`).

## Choices and limits

- "Private addresses" means literal addresses (and `localhost`). A host name such as one ending in
  `.local` needs https.
- A redirect is followed only to the same host, scheme, and port, or from http to https on that host.
- A magnet link is preferred over a `.torrent` address. A `.torrent` file is fetched by the module,
  so that an address holding the key never reaches the job list. That fetch may answer with a
  redirect to a magnet link.
- A key pasted inside an address is moved to the secret store. Moving a source to another host drops
  its key. At most 32 sources, 1,000 items per source, 5,000 rows.
- Text the server puts in an `<error>` reply is never shown.
- http requests go directly; https uses the configured proxy. A proxy that needs a password is not
  supported.
- An indexer that answers `t=caps` without checking the key will pass "Test" with a wrong key.

## Verified, and not

- Ran: `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`; `scripts/build.sh`; the app's search model tests.
- The views were rendered offscreen once by a temporary test. That showed the results table, the
  error row, and the source list; it did not draw buttons, plain text, or the empty state, so those
  are unseen. No clicking, sheets, Option-click, context menus, or VoiceOver.
- No real source, no https, and no proxy has been tried.
