# WP36: RAR extraction on real archives

## Built
- `RarSupport.swift`: asks each 7-Zip once whether it can decompress RAR (`7zz i`, codecs 40303 and
  40305), and plans who unpacks what.
- `RarVerification.swift`: compares bsdtar's result with the sizes and CRC32 of the 7-Zip listing.
- `ProcessRunner`: files joined on standard input, a write limit, and a watchdog.
- `Tools/rartable/rartable.py`: surveys the fixtures and prints the table in `RealRarTable.swift`.

## Who unpacks a RAR
1. A 7-Zip with RAR decompression: in the app, the one it carries (SPEC D17). If the first one found
   has none, `/opt/homebrew/bin` and `/usr/local/bin` are also looked at.
2. `unar`.
3. A 7-Zip without it: only when nothing is compressed, and there are no links or it is encrypted.
4. bsdtar, when no entry is encrypted.
5. Otherwise a failure that names the cause and the remedy. No password is asked for.

So 2 to 5 only matter when the app's own 7-Zip is missing. An archive with encrypted names then goes
straight to 5, since nothing says whether it is compressed.

## The findings in the brief, checked again
All confirmed, with these differences:
- The folder holds 107 archive files, not 104.
- `rar5_unicode` and `rar5_hardlink` are right with bsdtar; the mismatch was the hard link, which is
  listed without a CRC of its own.
- Two of the three endless files (`rar5_dirdata`, `rar5_bad_window_sz_in_mltarc_file`) also print
  complaints without end, so printing must not count as progress.
- 7-Zip refuses to list all three, so they never reach bsdtar in practice.

## Fixtures
"Right" means: size and CRC32 (or BLAKE2sp) equal to those in the archive's headers. "Links out": the
files are right, and 7-Zip leaves the links out.

| Archives | Carried 7-Zip | Homebrew 7-Zip | bsdtar |
|---|---|---|---|
| `rar5_fileattr`, `rar5_hardlink`, `rar5_owner`, `rar5_stored`, `rar5_stored_manyfiles`, `rar5_zip_in_rar`, `rar_noeof`, `rar_subblock`, `rar_windows`, `rar5_sfx.exe` | right | right | right |
| `rar`, `rar5_symlink`, `rar5_unicode` | links out | links out | right |
| `rar5_arm`, `rar5_blake2`, `rar5_compressed`, `rar5_multiple_files`, `rar5_multiple_files_solid`, `rar5_solid`, `rar5_win32`, `rar_binary_data`, `rar_filter`, `rar_multi_lzss_blocks`, `rar_ppmd_lzss_conversion`, `rar_sfx.exe` | right | Unsupported Method | right |
| `rar_compress_best`, `rar_compress_normal`, `rar_unicode` | links out | Unsupported Method | right |
| sets `rar5_multiarchive`, `rar5_multiarchive_solid` | right | Unsupported Method | right when joined |
| set `rar_multivolume` | links out | Unsupported Method | right when joined |
| `rar3_lowdist_reset`, `rar5_solid_window_shrink`, `rar_filter_incomplete_block` | right | Unsupported Method | wrong data, refused |
| `rar5_extra_field_version` (keeps old file versions) | right | Unsupported Method | other names, refused |
| `rar_unbound_staticdata` | Data Error, refused | Unsupported Method | right |
| 9 encrypted archives | right with the password | Unsupported Method, or not opened | no |
| `rar4_encrypted`, `rar5_encrypted` | refused: `d.txt` has another password | Unsupported Method | no |
| `rar5_solid_window_history` | Data Error, refused | Unsupported Method | wrong data, refused |
| the other 45 `.rar` files | refused | refused | refused, or never reached |

The passwords are in the README of the fixtures; `12345678` was found by trying.
`rar5_extra_data_size_toolong.rar.Z` is not taken for an archive, and the `.exe` files are left alone.

## Defects found and fixed
- Compressed RAR was reported as damaged.
- A 7-Zip in `/usr/local/bin` was never found while Homebrew's was there.
- 7-Zip leaves links out silently, and the archive could then go to the Trash. Now a warning, which
  also keeps the archive.
- A link that could not be read in an unencrypted RAR led to a password prompt.
- An adopted download was marked verified even without a checksum to compare.

- 7-Zip had no guard against an archive that sends it in circles. It now has the watchdog too, with
  more patience.

## Limits
- One password per archive. One with several is refused with "needs a password", after asking.
- Only without the carried 7-Zip: bsdtar cannot read RAR5 dictionaries over 64 MB. The message says so; it does not say "damaged".
- With bsdtar, BLAKE2 entries: size only, with a warning, and the archive is kept.
- Files stored as copies of another file (RAR5) need a 7-Zip with RAR support; no fixture has one.

## Not verified
- `unar`: not on this Mac.
- The carried 7-Zip as found inside the app's bundle: the tests run the same file by its path.
- Encrypted RAR without compression on Homebrew's 7-Zip: no fixture.
- Old-style volumes made by RAR itself. The tests rename real volumes; for RAR4 one header bit is
  cleared and its checksum redone.
- Solid RAR4 without a password, sets of many gigabytes, and a disk that fills up during extraction.
- The messages on screen.

## For the app
- Settings still offer `brew install sevenzip` when no 7-Zip is found. That copy cannot unpack RAR.
- A failed extraction is only shown as a warning in the details; there is no notification.

## Test runs
`scripts/test.sh` now gets the RAR-capable 7-Zip from `scripts/build-7zz.sh` and passes it on in
`MACDM_TEST_RAR_7ZZ`, so nothing about RAR is skipped. On a very busy Mac several full runs failed in
tests of other modules with limits in real time (`MacDMTorrentTests`, `FetchSessionTests`, the capture
server), different ones each time and also without `RealRarTests`; `E20_throughput` once never ended.
