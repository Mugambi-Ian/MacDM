# WP2 report — store and secrets

## Built

`MacDMStore`, except `ToolLocator`, which is untouched: `AtomicFile`, `FileJobStore`,
`FileResumeStore`, `FileSettingsStore`, `FileHostProfileStore`, `KeychainSecretStore`,
`FileSecretStore`, `SecretStores`, `SingleInstanceLock`. The data directory is created 0700 and every
file in it is written 0600. All paths come from `AppPaths`. No new public symbols.

## Acceptance cases

| Case | State |
|---|---|
| S3 | Pass. The test runner is started again as a child that upserts and flushes in a loop, and is killed, 8 rounds. |
| S4, S5, S9 | Pass. |
| S10 | Pass in debug builds, with little margin for loading. Not measured in release. |
| S11 | The lock is tested, from this process and from another. Activating the running copy needs AppKit and is left to the app. |

S10 as measured in debug, 5,000 jobs (2.9 MB): load 110 to 150 ms (limit 150), save after one change
9 to 17 ms (limit 50), cold full encode and write 160 to 530 ms (reported only). The test takes the
best of up to 20 runs. On a heavily loaded machine it can still fail on load time.

## Behaviour worth knowing

- A change is written 1 s (settings: 0.5 s) after the first unsaved change. Later changes do not
  postpone it.
- Secret headers and user-info in URLs are stripped from what `jobs.json` receives.
- A damaged `jobs.json` is moved aside also when the backup is good. A damaged backup is kept too.
- A damaged `settings.json` makes `load` throw; it is moved aside at the next write.
- The keychain is used when the signature has certificates and is not ad-hoc. Entries in
  `secrets.json` that this build cannot name stay in the file.

## For other work packages

- Removing a job does not remove its secrets by itself: the queue must call `removeAll(forJob:)`.
- Somebody must call `FileResumeStore.deleteOrphans`. After `.startedEmpty` it should not be called,
  or old sidecars of the lost list are deleted.
- The app shows the alert for `FileJobStore.notice()` and calls both `flush` methods on quit.
- In a test, do not call `Process.waitUntilExit` from async code: it hung once here. Use the
  termination handler.
- A child test runner must drop the parent's `--filter`, because filters add to each other.

## Not verified

- `SecretStores.forCurrentProcess` and the keychain store inside the signed app. The keychain store
  was run against the login keychain from the test runner only.
- A real power loss.
