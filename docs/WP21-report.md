# WP21: checksum

## Done
- Stage 2 compares SHA-256 for a job that has an expected value, unless "Verify checksums" is off.
  A mismatch fails the job with `checksumMismatch` and keeps the part file. Torrents are left alone.
- `QueueController.keepAnyway` finishes such a job with a warning. Restarting clears the failed state.
- `VerifyChecksumSheet` hashes a finished file on request. It stores nothing.
- Only SHA-256, and only values the owner typed or that came from an import. No checksum files are
  looked for.

## New public symbols
`Checksum.isActive(_:)`, `Checksum.normalise(_:)`, `Checksum.sha256(of:progress:)`,
`VerifyChecksumSheet(file:expected:copy:)`.

## The app still has to
- Offer "Verify Checksum..." and present `VerifyChecksumSheet`.
- Show the expected-checksum field in the Add sheet only when `Checksum.isActive(settings)`.
- Offer "Keep Anyway" for a `checksumMismatch` failure.

## Cases
P4 passes (stage and queue tests). The sheet has not been looked at on screen.
