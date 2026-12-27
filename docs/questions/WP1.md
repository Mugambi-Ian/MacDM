# WP1 — questions

## For the integrator

1. **Plain `http` in the app.** `App/MacDM/Info.plist` has no App Transport Security entry, so the
   app will probably refuse `http://` downloads that the command-line tool accepts. Proposed:
   `NSAppTransportSecurity` with `NSAllowsArbitraryLoads`. Not tried in the app.
2. **Descriptor limit.** Raise the soft limit with `setrlimit` at launch (risk R5).
3. **Loopback guard.** `LoopbackGuard.violations` is shared by the whole test process, and the guard's
   own test adds `guard-test.invalid` to it. Engine tests ignore that one name.
4. **Test helper can hang.** `RangeServer.stop()` calls `Process.waitUntilExit()`, which on a
   concurrency thread can miss the end of the process and wait for ever; it hung one full test run in
   E6 after the download had finished. Engine tests go around it with `TestServer`. Proposed: poll
   `isRunning` in `stop()`, or resume from `terminationHandler`. Other modules' tests are still exposed.
5. **Command-line tool.** It keeps its sidecar next to the part file as `<part file>.json`, because
   `FileResumeStore` was not there yet and `resume` takes a path.
6. **Slow tail.** Section 5 splits nothing below 8 MiB unless the whole job is under 1 MiB/s. With one
   fast and one slow source, the slow connection can finish its last few MiB alone while the fast ones
   have no work (seen in E12). Proposed: split when the time left on the segment is more than a few
   seconds, down to 1 MiB. Built as specified.

## Choices made

7. **Cookies across subdomains.** Section 10 says that a cookie goes only to the host that set it or
   the job's original host. A cookie from `www.` is therefore not sent to `cdn.`, although a browser
   would do so if it carries the parent domain. Some file hosts may need this relaxed.
8. **403 is reported as `linkExpired`** even if the link never worked.
9. **Cookies received during a job** are kept in memory only, not written back to the secret store.
