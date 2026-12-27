# WP12 report — loopback capture API

## Built

`MacDMCapture`, except `ClipboardRules`, which is marked for WP11 and untouched.

- `CaptureServer`: listeners on `127.0.0.1` and `::1`, all endpoints of spec/07 section 2, all rules of
  section 3. A port change opens the new port before closing the old one.
- `HTTPRequestParser`: one request per connection, one accepted spelling of everything.
- `RequestGate`, `RateLimiter`, `CaptureToken`, `JobsPayload`, `LoopbackListener`: internal.
- `CaptureRules.matches(fileName:extensions:)`: which file names are captured, with numbered archive
  volumes. This is the one new public symbol.

## Acceptance cases

C1 to C11 pass as named tests. C5 ran against a real LAN address on this Mac.
C11 uses the real job and secret stores with a stand-in for the queue, because this module sits below
the queue, and reads this process's own log to check that no secret is in it.

## Tests beyond the listed cases

DNS rebinding variants, form posts from other sites, pages trying to trip the lock-out, request
smuggling, folded and repeated headers, path tricks, header injection through job fields, a token
replaced while a request is in flight, connection flooding, a planted link in place of the token file, and
another program holding the port on `::1` only.

## For other work packages

- WP11: use `CaptureRules.matches` for the extension rule.
- WP13: 60 requests a minute is the total for all browsers, so the popup should poll no faster than
  every 2 to 3 seconds. Numbered volumes must be matched in the extension too, since
  `/settings/capture` lists extensions only. See also questions 2 to 4 and 6.
- WP16: `lastSeen()` is kept in memory and is empty after a launch.
- The app: call `start(port:)` for a port change; on `portInUse` the old listener is still running.
  `CaptureHandling.confirm` should return once the sheet is asked for, since the request waits for it.

## Not verified

- A real browser or extension. That `Sec-Fetch-Mode` is `cors` for an extension's `fetch` in Chrome and
  Safari comes from the Fetch standard, not from a test here.
- The app itself: nothing in it starts the server yet.
- What happens when a listener fails after it has started: the server forgets it, so that the next
  `start` reopens the port. No test provokes that.
