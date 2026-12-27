# Real RAR archives

These are the RAR test archives of the libarchive project, decoded from the `.uu` files in
`libarchive/test/` (the `test_read_format_` prefix removed from each name). They were made with RAR
and WinRAR, not written by hand, and cover RAR4 and RAR5: multi-part sets, password-protected
archives with and without encrypted file names, solid archives, Unicode names, links, a
self-extracting archive of each format, and many deliberately damaged archives.

- Source: https://github.com/libarchive/libarchive
- Tree: `2d3a853910193791ca11e71784542603e17f4924` (fetched 2026-12-27)
- Licence: `COPYING.libarchive` in this folder

Treat every file here as hostile input: open them only through the confined extractor or in a
temporary folder.

Passwords: `12345678` for `rar_encryption_data`, `rar_encryption_partially` and
`rar_encryption_header`; `password` for the others, except that `d.txt` in `rar4_encrypted` and
`rar5_encrypted` has `password2`.
