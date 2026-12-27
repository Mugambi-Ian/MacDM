# WP35b: connecting what the later torrent packages added

Branch `worktree-agent-a04bbe9a34190d6e2`. Running notes; the state of the last commit.

## Done

- **Web seeds.** `CoreStack` gives the torrent client an engine of its own for them, which never gets speed limits. A torrent with a web seed and no peers completes in the app's process (`aTorrentWithOnlyAWebSeedCompletes`).
- **Trackers, below the interface.** `QueueController.setTrackers` and `trackerAddresses`, and the same in the app's queue. A list the owner changed is kept as it is: before, the client's next report added removed trackers again.
