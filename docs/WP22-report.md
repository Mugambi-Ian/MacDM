# WP22: archive sets and extraction

## Done
Set detection, readiness across jobs, password prompt and stored password per set, listing checks,
extraction into a staging folder with no-overwrite rename, quarantine carried onto the output,
keep or Trash of the volumes, manual `PostProcessor.extract`.

## Protections
- Listing is refused for absolute paths, `..`, links that leave the folder, writing through a link.
- Listing and extraction run under `sandbox-exec`: no network, no writes outside the staging folder.
- The password goes to 7-Zip on standard input. `unar` only accepts it as an argument, which other
  local processes of the same user can read while it runs.

## Differences from the specification
- 7-Zip gets `-spd`, `-o.` with the folder as working directory, and `-sccUTF-8`; `-bd` is dropped.
- The tar family goes to `bsdtar` even when 7-Zip is present.
- 7-Zip leaves links out altogether; `ditto` and `bsdtar` keep the safe ones.
- Free space is also checked against the listed unpacked size.
- There is no "waiting for other parts" state; the last member to finish extracts.
- For an adopted set only the job that triggered gets a verification result.
- A member with its own "do not extract" does not register with the set.
- Volumes go to the Trash only when there was no warning.

## New public symbols
`PostProcessor.Extraction`, `PostProcessor.extractions()`, `PasswordAlert`.

## The app still has to
- Offer "Extract" (`PostProcessor.extract`).
- Call `notifications.follow(await processor.extractions())`.

## Cases
P5 to P10 pass; those needing 7-Zip ran with 7-Zip 26.06 and are skipped without it.

## Not verified
A RAR made by `rar` or WinRAR (only hand-written RAR5 store volumes, no RAR4), the `unar`/`lsar`
paths (not installed), and the password prompt on screen.
