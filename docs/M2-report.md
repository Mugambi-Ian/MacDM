# Milestone 2 report

"Tests" means automated tests against loopback servers and temporary folders. "App" means seen in the
launched app.

| Case | State |
|---|---|
| Q6–Q12 | Pass in tests. A schedule also holds and releases a real download on the real stack, by a manual clock. |
| N1–N3, N5–N8 | Pass in tests, with stand-ins for the pasteboard, notifications and Dock. |
| N4 | Not run. |
| N9 | Passes in tests with a stand-in. The real login item: not run. |
| C1 | Passes in tests, up to the finished file. Seen in the app. |
| C2–C11 | Pass in tests. |
| C12, C13 | Not run: the extension was not loaded into a browser. Its logic passes with a mocked browser. |
| C14 | Not run (Safari). |
| C15 | Passes in tests. In the app a second copy's `macdm://` link was taken without contacting it. From a web page: not run. |
| C16 | Passes in tests on the real queue. The Shortcuts app: not run. |
| F1–F13 | Pass in tests. A feed item also becomes a finished download on the real stack. |

F is from milestone 3 and is listed because the feeds are wired. V (streaming video) is switched off by the
owner's decision; its module's own tests still run.

## Capture security

Tests cover the token and lock-out, foreign origins and hosts, addresses other than loopback, oversized,
slow and random input, regeneration, and cookies kept out of the list and logs. New here: the browser name
header counts only after the token was accepted, request ids are UUIDs and at most 256 are remembered, a
cookie from the browser stays with its own link, and a captured file never overwrites. No independent
adversarial review was made.

## Before calling this milestone done

Load the extension in a Chromium browser and in Safari (C12 to C14), look at every new view in light and
dark, and check the real menu bar, notifications and login item.
