# WP23: command, webhook, after-all actions, After Download tab

## Done
- Command: `/bin/zsh -c` with the owner's text; values only in `MACDM_*` variables; one at a time;
  10 minute limit on the whole process group; last 4 KiB of output in the warning. Off until the
  owner has been shown the text; editing it switches it off. A job can only switch it off.
- Webhook: `https`, or `http` to this Mac or a private address literal; no redirects, cookies or
  proxy for `http`; three attempts (2 s, 10 s); no query, header or secret in the body.
- "Open" only for known document and media kinds; anything else is shown in Finder.
- After all downloads: countdown (10 s quit, 60 s otherwise), cancel, abort on any new or restarted
  job, setting reset before acting.
- After Download settings tab.

## Differences from the specification
- Pausing the last active download does not count as the queue finishing.
- `http` to a host name other than `localhost` is refused, including `.local` names.

## New public symbols
`PostActions` (`init`, `jobFailed`, `queueFinished`, `testCommand`, `testWebhook`),
`WebhookAddress.url(_:)`, `AfterAllController.Event.failed`, `onQueueFinished`, `beforeActing`,
`PostProcessor.actions`. In the app: `AfterAllCoordinator`, `AfterDownloadModel`,
`NotificationService.follow(_:)`, `sleepCountdown(_:)` now takes the action.

## The app still has to
- After `installDesktop`, create and keep
  `AfterAllCoordinator.install(model:settings:secrets:system:queue:)`. Until then nothing happens
  after all downloads, no `queue.finished` or `download.failed` is sent and no command runs for a
  failed download.
- Make sure the app's `PostProcessor` gets `LiveSystemActions`, as the queue factory does now.
- The new interface strings are not in the string catalog.

## Cases
P11 to P15 pass, with fake system actions. Real sleep, shut down and the Automation permission
prompt have never been run. The settings tab and countdown alert have not been looked at on screen.

## Test results (load average 35 to 57 while running)
- Range server 20, web extension 7, tracker 5: pass.
- Package: 637 of 639. `s10_fiveThousandJobsLoadAndSaveQuickly` (150 ms limit, also fails alone)
  and `C6_slowLorisIsClosedWithinFiveSeconds` (failed once) are time limits in other modules.
- App unit tests: 189 of 189 on one run; `quitThenRelaunchResumesWithNothingLost` failed on others.
  The `LiveAppTests` group passed 4 of 4 runs alone.
