# WP5 — questions and the choices made meanwhile

## Decide

1. **No Trash in `SystemActions`.** The brief routes the Trash through the injected protocols, but the
   frozen `SystemActions` has no such method. `PostProcessor` uses `FileManager.trashItem` (Foundation,
   no AppKit) behind an internal closure that tests replace. A test in another module that builds a
   `PostProcessor` with the public initialiser and reaches `overwrite` or `skip` would use the real
   Trash. Proposed change: add `func moveToTrash(_ file: URL) async throws` to `SystemActions`.
2. **`finalPath` after "Skip".** Spec/09 section 3 says the job completes with a warning. `finalPath`
   is left nil, so that removing the job or trashing "its file" cannot touch the file that was already
   there. Should it point at the existing file instead?
3. **Secrets "no longer needed"** (spec/09 section 3 step 7). The same sentence keeps the cookie and
   authorization until the job is removed, so nothing is deleted here. Is `jobPassword` meant to go?
4. **"Replace" for a captured download** under the `ask` policy. It is honoured, because it is the
   owner's own answer; only the `overwrite` setting is downgraded to `number`.

## Chosen, no action needed

5. **Stage order.** Sorting runs before finalising, since it only chooses the folder for the rename.
6. **Metadata is set on the part file just before the rename**, so the file never appears under its
   final name without quarantine.
7. **A folder with the target name** is never trashed or counted as the download: the file is numbered.
8. **A category folder on another volume** (for example a link to an external disk) cannot be renamed
   into; the file stays in the download folder, with a warning.
9. **Archive sets and sorting.** A member goes where an earlier member of its set already is, within
   the destination folder, even if the sort setting has changed since. Otherwise sets sort to `Archives`.
