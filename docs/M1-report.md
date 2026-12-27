# Milestone 1 report

"Tests" means automated tests against loopback servers and temporary folders. "App" means seen in the
launched app. Screenshots, asked for by spec/12, were not taken: the shell may not capture the screen.

| Case | State |
|---|---|
| E1–E20 | Pass in tests. E20 in release: 1.05 to 1.70 s (WP1). A 20 MB download also completed in the app. |
| S1–S9 | Pass in tests. |
| S10 | Passes in tests on a quiet Mac, with little margin; fails under heavy load. Not measured in release. |
| S11 | Lock and hand-over pass in tests. In the app, a second copy ended by itself and the first took its link. That the first came to the front was not observed. |
| I1–I18 | Pass in tests, on made-up HyperDM data only. |
| Q1–Q5, Q13–Q15 | Pass in tests. |
| P1–P3 | Pass in tests, with a stand-in for the Trash. |
| U1 | Partly: 5,000 rows in 1.1 to 1.7 s in a debug build (WP6), so the 1 s target is not shown. Scrolling not measured. |
| U2 | Model test passes. The UI test exists and was not run here. |
| U3 | UI test exists, not run here. |
| U4 | Model test passes. The UI test was not run here. |
| U5 | Partly: opening a `.webloc` was seen once (WP6). Dragging to Finder and the Dock icon: not run. |
| U6 | Model test passes. The UI test was not run here. |
| U7 | Not written. |
| U8 | Not run (VoiceOver). |
| U9 | Not run (no screenshots). |
| U10 | Model test passes. The UI test was not run here. |

## Performance (SPEC section 7.4)

Loopback throughput is met. Memory was 119 MB with 5,000 rows in a debug build (WP6). Idle CPU, CPU with
three fast downloads, and frame rate were not measured.
