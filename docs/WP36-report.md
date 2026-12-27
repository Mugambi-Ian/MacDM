# WP36: RAR extraction on real archives

## Built
- `RarSupport.swift`: asks each 7-Zip once whether it can decompress RAR (`7zz i`, codecs 40303 and
  40305), and plans who unpacks what.
- `RarVerification.swift`: compares bsdtar's result with the sizes and CRC32 of the 7-Zip listing.
- `ProcessRunner`: files joined on standard input, a write limit, and a watchdog.
- `Tools/rartable/rartable.py`: surveys the fixtures and prints the table in `RealRarTable.swift`.

## Who unpacks a RAR
1. A 7-Zip with RAR decompression. If the first one found has none, `/opt/homebrew/bin` and
   `/usr/local/bin` are also looked at.
2. `unar`.
3. A 7-Zip without it: only when nothing is compressed, and there are no links or it is encrypted.
4. bsdtar, when no entry is encrypted.
5. Otherwise a failure that names the cause and the remedy. No password is asked for.

An archive with encrypted names goes straight to 5, since nothing says whether it is compressed.

## The findings in the brief, checked again
All confirmed, with these differences:
- The folder holds 107 archive files, not 104.
- `rar5_unicode` and `rar5_hardlink` are right with bsdtar; the mismatch was the hard link, which is
  listed without a CRC of its own.
- Two of the three endless files (`rar5_dirdata`, `rar5_bad_window_sz_in_mltarc_file`) also print
  complaints without end, so printing must not count as progress.
- 7-Zip refuses to list all three, so they never reach bsdtar in practice.

## Fixtures
"Right" means: size and CRC32 (or BLAKE2sp) equal to those in the archive's headers.

| Archives | Homebrew 7-Zip | bsdtar |
|---|---|---|
| `rar5_fileattr`, `rar5_hardlink`, `rar5_owner`, `rar5_stored`, `rar5_stored_manyfiles`, `rar5_zip_in_rar`, `rar_noeof`, `rar_subblock`, `rar_windows`, `rar5_sfx.exe` | right | right |
| `rar`, `rar5_symlink`, `rar5_unicode` | files right, links left out | right |
| `rar5_arm`, `rar5_blake2`, `rar5_compressed`, `rar5_multiple_files`, `rar5_multiple_files_solid`, `rar5_solid`, `rar5_win32`, `rar_binary_data`, `rar_compress_best`, `rar_compress_normal`, `rar_filter`, `rar_multi_lzss_blocks`, `rar_ppmd_lzss_conversion`, `rar_unbound_staticdata`, `rar_unicode`, `rar_sfx.exe` | Unsupported Method | right |
| sets `rar_multivolume`, `rar5_multiarchive`, `rar5_multiarchive_solid` | Unsupported Method | right when joined |
| 11 encrypted archives | Unsupported Method, or not opened | no |
| `rar3_lowdist_reset`, `rar5_solid_window_history`, `rar5_solid_window_shrink`, `rar_filter_incomplete_block` | Unsupported Method | wrong data, refused |
| `rar5_extra_field_version` (keeps old file versions) | Unsupported Method | other names, refused |
| the other 45 `.rar` files | refused | refused, or never reached |

`rar5_extra_data_size_toolong.rar.Z` is not taken for an archive, and the `.exe` files are left alone.

## Defects found and fixed
- Compressed RAR was reported as damaged.
- A 7-Zip in `/usr/local/bin` was never found while Homebrew's was there.
- 7-Zip leaves links out silently, and the archive could then go to the Trash. Now a warning, which
  also keeps the archive.
- A link that could not be read in an unencrypted RAR led to a password prompt.
- An adopted download was marked verified even without a checksum to compare.

## Limits
- bsdtar cannot read RAR5 dictionaries over 64 MB. The message says so; it does not say "damaged".
- BLAKE2 entries: size only, with a warning, and the archive is kept.
- Files stored as copies of another file (RAR5) need a 7-Zip with RAR support.

## Not verified
- Any 7-Zip with RAR support, and `unar`: neither is on this Mac. Two tests are skipped without
  `MACDM_TEST_RAR_7ZZ`.
- Encrypted RAR without compression, which should work with Homebrew's 7-Zip: no fixture.
- Old-style volumes made by RAR itself. The tests rename real volumes; for RAR4 one header bit is
  cleared and its checksum redone.
- Solid RAR4 without a password, sets of many gigabytes, and a disk that fills up during extraction.
- The messages on screen.

## For the app
- Settings show "7-Zip at …" with no hint that this copy lacks RAR support, and offer
  `brew install sevenzip`, which installs such a copy.
- A failed extraction is only shown as a warning in the details; there is no notification.

## Test runs
`MACDM_SKIP_UI_TESTS=1 scripts/test.sh` passed completely once, before WP30 was merged in: 859
package tests, 2 of them skipped for want of a 7-Zip with RAR support, and 243 app tests. With WP30
merged it was run twice and failed both times, on a very busy Mac, in tests of other modules and in
different ones each time: `limitsAreHonoured` and `C6_slowLorisIsClosedWithinFiveSeconds` (limits in
real time), then `T5_seederToLeecherOverTheHTTPTracker`. The script stops there, so the app tests and
the tests of this module were then run on their own, and passed (263 and 135).

Before that, two runs failed in `MacDMTorrentTests`; in one of them `E20_throughput` never ended and
the run was stopped. `RealRarTests` now runs one archive at a time to be a better neighbour. The
torrent failures also came up in a run without it.
