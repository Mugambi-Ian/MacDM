# Review of the torrent client

Scope: `Packages/MacDMCore/Sources/MacDMTorrent` as of `05fd664`, read against hostile input. Every fix
has a test in `ReviewTests.swift` that failed before it. The features of wp34 were merged at the end: the
fixes were fitted to them and all tests run again. The follow-up at the end covers what was open then.

## Confirmed and fixed

| # | Severity | Where | Trigger | Test |
|---|---|---|---|---|
| 1 | high | `RouterLink.swift`, `HTTPReply.parse` | A device in the local network answers with thousands of `HTTP/1.1 100`: recursion, stack overflow, crash | `manyInterimAnswersOfARouterAreRead` |
| 2 | high | `Metainfo.checkCollisions` | A torrent file or magnet metadata with deep paths: 0.9 MB took 10.8 s of processor time and about 175 MB, 10 MiB far more | `deepPathsAreCheapToCheck` |
| 3 | high | `SessionPeers`, `TorrentSession.tick` | Four peers take the last blocks and send only `unchoke`: the request timeout never came, the torrent never finished | `peersThatOnlyUnchokeDoNotHoldBlocks` |
| 4 | high | `PiecePicker.startPiece` | A peer has pieces nobody else has, sends a block of each and chokes: the memory for started pieces was full, nothing new was fetched while it stayed | `piecesNobodyCanFinishMakeRoom` |
| 5 | high | `TorrentSession.open`, `partName` | No stranger needed: a torrent named like a running HTTP download took its `.macdmpart` over, cut and overwrote it | `thePartialFileOfAnotherDownloadIsLeftAlone` |
| 6 | high | `TorrentSession.end` | No stranger needed: pause or quit while the files get their final names; everything was downloaded again under another name | `aPauseWhileTheFilesGetTheirNamesKeepsTheDownload` |
| 7 | medium | `SessionPeers`, upload window | Requests for one byte: up to about 524,000 reads and writes in hand for a peer that never reads | `tinyRequestsAreLimitedToo` |
| 8 | medium | `SessionPeers`, private torrents | A private version 2 magnet link waiting for its piece hashes offered the DHT, told peers the port of our node and took theirs | `aPrivateTorrentWithoutItsPieceHashesKeepsTheDHTOut` |
| 9 | low | `Metainfo.isPrivate` | `private` with another number than 1 was public here and private in other clients | `anyNumberButZeroMeansPrivate` |
| 10 | low | `SessionPeers`, `interested` | Repeated `interested` made the client choose among all peers each time | `repeatedInterestIsNoNews` |
| 11 | low | `SessionPeers.rechoke` | A peer snubbed while downloading was kept out of the regular slots for as long as we seeded | `whoWasSlowToGiveMayStillReceive` |
| 12 | low | `TorrentStorage.removePads` | A foreign file in `.macdm-pad` failed a complete download at the end, every time | `strangeFilesAmongThePaddingDoNotStopTheEnd` |
| 13 | low | `TorrentSession.end` | No stranger needed: `completed` was cancelled on its way when a torrent that does not seed ended, and then left out; the tracker did not count the download. Seen in a full run on a busy Mac | `completedStillArrivesWhenTheTorrentStops` |

## Suspected, not proven and not changed

- A crash between the final rename and saving the record: the record names the partial file, so the torrent probably starts over beside the finished files. A window of milliseconds.
- Version 1 padding files whose bytes are not zero: such a piece cannot be read back as it was hashed, so a check would not complete. Only a broken or hostile torrent has them.
- A finished file replaced by another of the same size while the app was closed is trusted until the next check.
- Trackers and web seeds named by a torrent may lie in the local network. Web seeds refuse this Mac; HTTP trackers do not, so a torrent can make the client send a GET to a port of this Mac.
- A tracker's failure text is shown. If it repeats a passkey without an address around it, the passkey is shown.
- A peer that uses the peer id of another keeps the honest one out.
- With a single upload slot there is no optimistic one, so a newcomer may wait for a long time.
- More than about 466,000 `have` at once exceed the write limit and end connections, in torrents that large.
- Metadata of a magnet link close to 10 MiB might exceed the limit once saved as a torrent file, and be unreadable after a restart.
- `HTTPReply.parse` starts over with each part received: quadratic, local network only, ended by the 5 s limit.
- Cost per message grows with the number of waiting pieces (`requestMore`, `needsAny`) in very large torrents. Not measured.
- A peer that claims to have everything turns super-seeding off for that torrent for good (`seedAppeared`), whether or not it is true.

## Read and found sound

- Bencode: bounds, depth, overflow. Peer messages: lengths, indexes, bit fields.
- Hybrid torrents from a version 1 magnet link (`docs/questions/WP31.md`): the provisional rule holds. Pieces pass SHA-1, the version 2 trees are compared before the download may finish, and a mismatch fails it.
- Hash proofs and who is blamed; a piece counts only after its hash and the write.
- Storage: spans within the files, symbolic links not followed, final rename never replaces.
- DHT: answers matched to queries, tokens, limits of store, routing table and lookups, BEP 42 vote.
- Trackers: size after decompression, transaction ids, intervals, errors without the address.
- PCP, NAT-PMP, UPnP, local discovery: lengths, same host only, own network only.
- uTP: windows, numbers around the wrap, acknowledgements of any kind; counts stay right in the new test with random input.
- Proxy (wp34): every place that opens a connection asks the gate, everything over UDP is off with SOCKS, and our IPv6 address is not told to trackers. `ProxyTests` checks this at the sockets.
- Encryption `require` never opens a plain connection. BEP 27 in exchange, hole punching, local discovery and metadata.
- `nonisolated(unsafe)`: two, `UTPStream.id` and `isClosed`, both touched on the service queue only. `@unchecked Sendable`: none.

New tests with random input, seeded and limited by count: `ParserFuzz` (router answers, trackers, scrape, local discovery, uTP acknowledgements). They found nothing.

## Checked against what

- Published values: CRC-32C, BEP 42, BEP 40, BEP 6 allowed-fast, RC4, the messages in BEP 5, layouts of PCP and NAT-PMP.
- An independent program in `Tools/`: MSE, uTP packets and transfers, BEP 52 roots and hash requests, HTTP and UDP trackers.
- **Only this code and tests written with it**: extension handshake, BEP 9, BEP 11, BEP 55, BEP 14, BEP 6 messages, IPv6 DHT (BEP 32), choking and the picker's strategy, LEDBAT's behaviour among other traffic, UPnP. DHT answers we send are only read back by our own parser. The programs in `Tools/` were written for this project, so a shared misreading of a standard would not show. Nothing was tried against another client.

## Not examined

The rest of wp34 (blocklist, moving and renaming, creating, super-seeding, statistics, watch folder); the programs in `Tools/` line by line; the HTTP engine behind web seeds; real routers; behaviour in torrents of hundreds of thousands of pieces.

# Follow-up

The suspicions above, the parts of wp34 that were left, and four points from wp35b. Tests are in
`ReviewFollowUpTests.swift` unless another file is named. Each failed before its fix, except where it says so.

## Confirmed and fixed

| # | Severity | Where | Trigger | Test |
|---|---|---|---|---|
| 14 | high | `TrackerSchedule`, `WebSeeds` | A torrent from the internet names trackers or web seeds in the home network or on this Mac, or a tracker redirects there: the client asked them | `trackersNearbyAreShownButNotAsked`, `aTorrentOfTheLocalNetworkUsesItsTrackers`, `webSeedsNearbyBelongToTorrentsNearby`, `aTrackerCannotRedirectToThisMac` |
| 15 | high | `TorrentSession.open` | A crash between the final rename and the record: downloaded again beside the finished files | `filesThatGotTheirNamesBeforeACrashAreFound`, `filesNextToUnwantedOnesAreFoundToo`, `theRecordIsCompleteBeforeTheFilesGetTheirNames` |
| 16 | high | `TorrentStorage.rename` | On a volume where case matters, renaming `a.bin` to `A.bin` replaced somebody's own `A.bin` | `aRenameThatChangesOnlyTheCaseReplacesNothing` |
| 17 | high | `BlocklistKeeper` | The stored blocklist is damaged or gone: every peer was let in | `aListThatCannotBeReadLetsNobodyThrough` |
| 18 | high | `IPBlocklist` | A list in the DAT format: the usual spelling with spaces and zeros was ignored, so nothing was blocked | `theDATFormatIsRead` |
| 19 | medium | `TorrentSession.open` | A finished file is replaced by one of the same size while the app is closed: wrong bytes were offered | `aFileReplacedWhileMacDMWasClosedIsCheckedBeforeSeeding` |
| 20 | medium | `PieceVerifier` | Version 1 padding that is not zero: no check ever completed | `paddingThatIsNotEmptyIsRefused` |
| 21 | medium | `TrackerError` | A tracker repeats a passkey in its failure text | `whatATrackerSaysIsShownWithoutSecrets` |
| 22 | medium | `SuperSeeder` | One peer that claims everything ended super-seeding for good | `superSeedingIsNotEndedByOneClaim` |
| 23 | medium | `SessionPeers.shookHands` | A peer with the id of another keeps the honest one out | `aPeerIDIsNoProofOfIdentity` |
| 24 | medium | `Choker` | One upload slot: a new peer never got a first piece | `oneUploadSlotGoesRound` |
| 25 | medium | `Metainfo`, `BencodeDecoder` | Magnet metadata close to 10 MiB cannot be read after a restart | `aLargeInfoDictionaryIsReadAgain` |
| 26 | medium | `EngineBlocklists` | The blocklist's server redirects to a nearer network: followed | `aBlocklistServerCannotEither` (`WebSeedRedirectTests`) |
| 27 | medium | `TorrentClient` | A proxy is set that cannot be used: the blocklist was fetched without it | `theBlocklistIsNotFetchedAroundTheProxy` |
| 28 | medium | `WatchFolder` | Another file takes the name while the first is added: deleted or put away unread | `aFileThatTakesThePlaceOfAnotherIsNotPutAwayUnseen` (`WatchFolderTests`) |
| 29 | medium | `WatchFolder` | `Added` is a symbolic link: files were moved out of the folder | `filesAreNotPutAwayThroughALink` (`WatchFolderTests`) |
| 30 | medium | `TorrentSession`, `QueueController` | Check Files, Rename or Set Location while a torrent opens: dropped or refused | `commandsWaitUntilTheTorrentIsOpen`, `commandsWaitUntilTheClientHasTheSeed` (`TorrentFileTests`) |
| 31 | medium | `QueueController.takeTorrentState` | An older report undid super-seeding in the queue only | `anOldReportDoesNotUndoSuperSeeding` (`TorrentFileTests`), `superSeedingIsReportedWhenItWasChanged` |
| 32 | medium | `TorrentSession.recheck`, `open` | Missing files counted as damaged, files of another size as missing, and those were downloaded whole | `filesThatAreGoneAreMissingNotDamaged`, `aFileOfTheWrongSizeIsDamagedNotMissing` |
| 33 | low | `QueueController.workOnFiles` | Locate right after the files were missed: refused | `filesAreLocatedAsSoonAsTheyAreMissed` (`TorrentFileTests`); `filesAreLocatedWhileTheClientSaysGoodbye` also passed before |
| 34 | low | `TorrentClient.record` | The times of finished files were dropped when a torrent that rests was moved or reopened. Found by reading | `aFileReplacedAfterAMoveIsNoticedToo`, written after the fix and **not shown failing without it** |
| 35 | low | `TorrentSession.after` | The pause of a speed limit was counted from when its task began to sleep, so a busy Mac made it too long and the torrent stayed below its limit | `T58_uploadLimitsOfOneTorrentAndExemption` (`OptionTests`), now and then; `aPauseThatIsOverEndsAtOnce`, written with the fix |

17 and 27 were found and fixed in wp34 at the same time. For 17 its version is the one that is kept, since it also
remembers peers until they can be judged.

Add Peer and Ban Peer are new: `thePeersOfTheOwner`, `whomTheOwnerCannotAdd`.

## Decided

- Padding: only hashes are in a torrent, so filled padding shows with the first piece that is right with it. The torrent then fails with a clear message.
- A torrent whose trackers are all local may use them, and its web seeds. Somebody can make such a torrent; that is the rule as decided.
- Tracker texts: parts of the address shorter than four characters and words like `announce` stay readable. A text with a whole address in it is not shown at all, as before.
- Super-seeding ends when peers of two networks claim everything.
- When a file is missing and another is damaged, "missing" is said. The damage is found by the check after Locate.
- Automatic bans last until MacDM quits. Those of the owner are stored (36).

## Looked at and not changed

- More than about 466,000 `have` at once end a connection. The peer is not blamed and gets a bit field when it comes back.
- `HTTPReply.parse` is quadratic in at most 256 KiB, for one device in the own network, for 5 s.

## Read and found sound

- Blocklist: limits of file, text and ranges are kept before memory is taken, also with many gzip members; a web page instead of a list leaves the old one in force.
- Moving: one rename or a copy that is compared; names that exist are never replaced; a crash at any step is settled at the next start; names with `/`, `..` or nothing are refused.
- Locate: sizes first, then every piece is checked before anybody gets it. Links are not followed.
- Creating: links and special files are left out, a change of size or time while hashing is an error, piece sizes and counts are bounded. `CreationTests` compares all three versions with the programs in `Tools/`.
- Statistics: sums stop at the largest number, a hostile file does no harm, reset and restart keep what they should.
- Proxy: no way around it for peers, trackers and web seeds, no name is looked up here, the password is in no description or error.

## Tests

`T58_uploadLimitsOfOneTorrentAndExemption` stopped now and then, before these changes too. The cause was 35, not
the test. An earlier commit here (`d4a2fed`) gave the test more room instead; that did not help and is taken back.
With the fix it passed 100 times in a row, against 2 failures in 12 runs before.

## Not examined

Whether other clients refuse filled padding too (nothing was tried against one), real routers and proxies, and torrents of hundreds of thousands of pieces.

# Last items

Tests are in `ReviewLastTests.swift` unless another file is named. Each failed before its fix, except where it says so.

| # | Severity | Where | How | Test |
|---|---|---|---|---|
| 36 | medium | `BanList` | MacDM is opened again: the bans of the owner were gone. Now in `torrent-bans.json`, read before the client listens; at most 2,000, the oldest goes first, with a line in the log | `bansOfTheOwnerSurviveARestart`; `onlyTheBansOfTheOwnerAreStored` (new interface, not shown failing) |
| 37 | high | `TorrentMover` | A file changes during a move to another volume: the change was deleted with the old file. Now it is copied again, up to the moment before the deletion, and the torrent is checked. Changed at both places: both stay | `aChangeDuringAMoveIsNotLost`, `filesChangedAtBothPlacesStay` |
| 38 | medium | `TorrentResume.settled`, `QueueController.start` | A crash after the copy got its name: two copies. Now the old one goes at the next launch, if it is as it was copied or has the same bytes, and the queue learns the place | `aCrashDuringAMoveLeavesOneCopy`; `whatACrashLeavesIsSettledAtLaunch`, `aMoveThatACrashInterruptedIsKnownAtLaunch` (`TorrentFileTests`) (new interface, not shown failing) |
| 39 | medium | `TorrentFiles` | The files are asked for while a torrent at rest is moved: taken for a crash, and the copy was deleted under the move | `aMoveIsNotDisturbedByQuestions` |
| 40 | medium | `ClientFiles.moveResting` | Unfinished files called `.part` stayed behind in a move to another volume | `filesWithTheSuffixMoveToo` |
| 41 | low | `IPBlocklist` | `::ffff:1.2.3.0/120` was ignored | `mappedNetworksBlockTheirIPv4Addresses`, `aConnectionFromAMappedAddressIsBlocked` |

A mapped address was judged as IPv4 before too, by blocklist, bans, nearer networks and the loopback policy:
`aMappedAddressIsJudgedAsIPv4` passed at once.

While 38 was written, a folder of somebody else that took the name during the copy could be taken for the copy
after a crash: `aFolderOfSomebodyElseIsNotTakenForTheCopy`.

Left: between the last look at a file and its deletion there is a moment that no check can close, and a program
that keeps size and modification time while it writes is not noticed. If a disk is away at launch, the old
copy goes at a later launch.
