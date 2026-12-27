# WP7 — questions and the choices made meanwhile

## Decide

1. **Remove completed after N days.** The setting can be changed, but `MacDMQueue` does not act on it
   and no work package names it. The queue is the natural owner.
2. **"Not Now" on first launch.** Spec/03 section 3.1 ties the offer to there being no `settings.json`,
   so after "Not Now" the offer returns only until some setting is saved. If it should keep returning
   until "Don't Ask Again" or an import, drop the first-launch condition in `offerImportIfNeeded`.
