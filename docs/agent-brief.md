# Brief for every build agent

You are building one work package (WP) of MacDM in your own git worktree, branched from
`build/integration`. Other agents are building other work packages in parallel in their own
worktrees. Stay inside the files your work package owns.

## Read first, in this order

1. `AGENTS.md` — commit rules. Binding.
2. `SPEC.md` — master specification.
3. `spec/12-build-test-agents.md` — toolchain, test rules, definition of done (section 7), agent rules (section 8).
4. `docs/contracts.md` and `docs/WP0-report.md` — the frozen public contracts and how the skeleton is laid out.
5. `docs/questions/WP0.md` and the decisions below.
6. The spec files and sections named in your own brief.

## Decisions made by the integrator after WP0

1. **Numbered archive volumes and capture.** A file name is treated as matching `captureExtensions`
   when its extension is listed, or when `ArchiveSet.identify` recognises it and `rar`, `7z` or `zip`
   (the set's own type) is listed.
2. **"Keep Anyway" after a checksum mismatch.** The status table gains `failed -> processing`. The
   integrator makes this change in `MacDMModels` before WP21 starts; nobody else edits the table.
3. **`ToolLocator`** is built by the integrator before Milestone 3 starts. WP18 and WP22 only use it.
4. **S10.** `FileJobStore` caches each job's encoded bytes and re-encodes only jobs that changed.
   The 50 ms write limit applies to a save after changing one job among 5,000; a cold full encode is
   measured and reported, not gated.

5. **UI tests take over the screen and the owner is using this Mac.** Write UI tests where your
   brief asks, but do not run the `MacDMUITests` target. Run `MACDM_SKIP_UI_TESTS=1 scripts/test.sh`,
   which runs the package tests and the app unit tests only. Do not launch the app in the
   foreground repeatedly; one short launch through `scripts/run.sh` to confirm it starts is enough.
6. **Queue order display.** The table shows priority first, then queue index, as built in WP6. A
   drag cannot cross a priority boundary. This stays.
7. **Tests that start child processes** must not pass the parent's `--filter` to the child and must
   not call `waitUntilExit` from async code (use the termination handler). A runaway test in WP2
   forked for several minutes; do not repeat it.

8. **Temporary files.** Several agents share this Mac and may share a scratch folder. Create your own
   uniquely named folder with `mktemp -d` for logs, probes and throwaway programs, and delete only
   what is inside it. Never run a wildcard delete in a folder you did not create.
9. **Settings are saved only through `SettingsStoring.update { }`** (read, change, write as one
   step). There is no `save`. A closure passed to it or to `AppModel.updateSettings` may run more
   than once, so create ids and dates outside it.
10. **Timing limits in tests must not depend on how busy the Mac is.** Other agents are building
   and testing at the same time and the load is often high. Use the injected clock; where real
   time is unavoidable, leave a wide margin.

## Contracts are frozen

`MacDMModels` and every public signature created in WP0 are frozen. Implement the bodies marked
`fatalError("WPn")` for your n. If you believe a contract must change, do not change it: write the
problem and your proposed change to `docs/questions/WP<n>.md` and work within the contract as far as
you can. Adding new `internal` or `private` types inside your own module is always fine. Adding a new
`public` symbol inside your own module is fine when your brief or spec calls for it; list each one in
your report.

## Rules that are easy to break

- Commit only on your own worktree branch. Never commit to, merge into, or check out `main` or
  `build/integration`. Never push. One-line messages, `{type}({module}): {short_msg}`, no body, no
  footers. Never write the assistant's product name in a tracked file name, file content, or commit
  message.
- Swift 6 strict concurrency. Zero warnings in project code (warnings are errors).
- No third-party dependencies. No installs. Tools present: `/opt/homebrew/bin/xcodegen`,
  `/opt/homebrew/bin/7zz`, `/opt/homebrew/bin/ffmpeg`, `/usr/bin/bsdtar`, system `python3`.
- Tests talk only to `127.0.0.1`, use temporary directories only, and use the injected clock for
  timing logic. Use Swift Testing. Name each acceptance test with its case id first
  (`E4_pauseResume…`).
- Never read, write, or touch `~/Library/Application Support/com.HyperDM.HDM/`,
  `/Applications/Hyper Download Manager.app`, `~/Downloads`, or the real
  `~/Library/Application Support/MacDM/`. Never put real URLs, file names, or personal data in the
  repository.
- Treat all external input as untrusted: bounded sizes, checked arithmetic, no force-unwraps on
  parsed data. Run tools with `Process` and argument arrays, never a shell string.
- Free disk space is about 10 GB and several agents are building at once. Do not create large test
  files on disk (the range server generates content from a seed). Delete temporary files you make.
- Do not edit the files in `spec/`. Do not edit another module's sources. If another module's stub
  blocks you, use the in-memory fakes in `MacDMTestSupport` or write a fake in your own tests.

## Done means

Section 7 of `spec/12`. In particular: `scripts/test.sh` passes in your worktree; your acceptance
cases exist as named tests and pass; no `fatalError("WP<your n>")` is left; your work is committed on
your branch in a few logical commits; `docs/WP<n>-report.md` is written.

## Final message to the integrator

State plainly: branch name; commit list; the exact `scripts/test.sh` result (counts); each acceptance
case id with pass, fail, or not written and why; every new public symbol; every deviation from the
spec; anything you did not verify by running it. Do not say something works unless you ran it.
