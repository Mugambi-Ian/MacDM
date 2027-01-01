# 04 — Queue, Schedules, Speed Limits, Power, Network

Module: `MacDMQueue`. Milestones: M1 (sections 1, 2, 7), M2 (sections 3 to 6). Builder: Sonnet, reviewed by Opus.

`QueueController` decides which jobs run. It is the only component that calls `DownloadEngine.start`, and the only writer of `Job.status`.

---

## 1. Public interface

```swift
public actor QueueController {
    public init(engine: DownloadEngine, media: MediaDownloading, post: PostProcessing,
                jobs: JobStoring, resume: ResumeStoring, secrets: SecretStoring,
                settings: SettingsStoring, system: SystemConditions, clock: any Clock<Duration>)

    public func events() -> AsyncStream<QueueEvent>   // jobChanged, jobRemoved, progress, summary

    // Commands (all idempotent)
    public func add(_ drafts: [JobDraft]) async -> [Job.ID]
    public func resume(_ ids: [Job.ID]) async          // paused/failed -> queued
    public func pause(_ ids: [Job.ID]) async
    public func startNow(_ ids: [Job.ID]) async         // run immediately, ignoring the slot limit and schedule
    public func remove(_ ids: [Job.ID], partFile: PartFileDisposition) async   // .keep, .delete
    public func restart(_ ids: [Job.ID]) async          // delete part file + sidecar, queue from zero
    public func move(_ ids: [Job.ID], before: Job.ID?) async   // manual reorder
    public func setPriority(_ ids: [Job.ID], _ p: Int) async
    public func update(_ id: Job.ID, _ change: JobEdit) async  // name, destination, limit, policy, hash, mirrors
    public func updateLink(_ id: Job.ID, newURL: URL) async throws
    public func pauseAll() async
    public func resumeAll() async
    public func settingsDidChange() async
}
```

`JobDraft` is what every capture path produces (add sheet, clipboard, browser, URL scheme, feed): URLs, optional name, destination, headers, secrets, policy, hash, `startPaused`.

---

## 2. Scheduling algorithm

Runs on every relevant change (job added, finished, paused, settings changed, system condition changed, schedule boundary).

1. `eligible` = jobs with status `queued`.
2. `blocked` conditions, checked in this order; a blocked job becomes `waiting` with that reason:
   1. `disk`: destination volume missing or last attempt hit disk-full and free space has not grown.
   2. `network`: no satisfied network path.
   3. `constrainedNetwork`: path is constrained or expensive and the matching setting is on.
   4. `schedule`: outside every schedule window (section 3) and the job was not started with `startNow`.
3. `waiting` jobs whose condition has cleared return to `queued`.
4. Sort eligible by `priority` descending, then `queueIndex` ascending, then `createdAt` ascending.
5. `slots = maxRunningJobs == 0 ? unlimited : maxRunningJobs - runningCount`. Jobs in `processing` do not occupy a slot.
6. Start the first `slots` jobs. Jobs started with `startNow` do not count against `slots` and are never pre-empted.
7. Pre-emption: none in version 1. Raising a queued job's priority does not stop a running one.
8. The ceiling of an adaptive job is `settings.adaptiveMaximum` (1...256, default 32), whatever `max` is stored with the job; a fixed job has its own number. If `maxTotalConnections > 0`, either is at most `max(1, maxTotalConnections / runningCount)`. The result is pushed to the engine with `setConnectionPolicy`, also when the setting changes while jobs run.

Adding jobs:

- A new job is `queued` unless the draft says `startPaused`.
- Duplicate detection at add time: if a non-completed job has the same primary URL, the add is rejected with `.duplicate(existing:)` and the UI selects the existing job. If a completed job has the same URL, the UI asks "Download again?".
- `queueIndex` is assigned as max + 1.

Completion path: engine `.finished` sets `processing`, then `post.run(job)` (spec/09), then `completed` or `failed`.

Failure path: engine `.failed` sets `failed` with `lastError`. Automatic retries (owner, 2026-12-28): a failure that an outage or a busy server explains does not fail the job at once. It becomes `waiting` with the reason `retry`, keeps its `lastError`, and is queued again by itself, up to 15 times in a row: after 5 s, then twice as long each time, and never more than 10 minutes (an hour and a half in all). Such failures are `stalled`, `network` (but not a refused certificate or an unusable address), `protocolViolation`, and the HTTP statuses 408, 425, 429 and 500 to 599. Whatever arrived since the failure before starts the count again, and so does the owner's Resume, which tries at once. Pause puts the retry off. After the 15th the job is `failed` as for a fatal failure, which is never retried. The count is kept in memory only: after a relaunch a job that waited for a retry is queued. The owner can retry any time.

Launch: after loading jobs (spec/02 section 4.2), run the algorithm once. Jobs that were running at quit are `queued` and therefore resume automatically; jobs the owner paused stay paused.

Quit: `pauseAll` semantics without changing persisted status — each running job is checkpointed and stopped, its status saved as `queued`.

---

## 3. Schedule windows (when downloads may run)

```swift
public struct ScheduleWindow: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var enabled: Bool
    public var days: Set<Weekday>        // .monday ... .sunday; the day the window starts
    public var start: TimeOfDay          // hour, minute, local time
    public var end: TimeOfDay            // if end <= start the window crosses midnight
}
```

Semantics:

1. If there are no enabled windows, downloads may always run.
2. If there is at least one enabled window, queued jobs run only while the current local time is inside any enabled window.
3. A window with `start == end` covers 24 hours of its days.
4. At a window's end, running jobs (not started with `startNow`) are checkpointed and become `waiting(schedule)`. At the next start they return to `queued`.
5. Evaluation uses `Calendar.current` and the current time zone. Daylight-saving gaps and overlaps follow `Calendar.nextDate(after:matching:)`; a start time that does not exist on a given day fires at the first valid instant after it.
6. The controller arms one timer for the next boundary and re-evaluates on: timer fire, wake from sleep (`NSWorkspace.didWakeNotification`), `NSSystemClockDidChange`, `NSSystemTimeZoneDidChange`, and settings change.

UI summary strings (for the status bar and menu bar): "Downloads resume at 23:00" and "Downloads pause at 07:00".

---

## 4. Bandwidth windows and limits

```swift
public struct BandwidthWindow: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var enabled: Bool
    public var days: Set<Weekday>
    public var start: TimeOfDay
    public var end: TimeOfDay
    public var limit: Int64              // bytes/s; must be > 0
}
```

Effective global limit at any moment:

1. If `limitEnabled` (the tortoise toggle) is on and `globalLimit > 0`: `globalLimit`.
2. Else if inside one or more enabled bandwidth windows: the smallest `limit` among them.
3. Else: none.

Effective per-job limit: `job.speedLimit ?? (defaultJobLimit > 0 ? defaultJobLimit : nil)`.

The controller pushes both to the engine with `setLimits` whenever they change. Boundaries share the schedule timer.

Limit entry in the UI accepts KB/s and MB/s (decimal units shown, stored as bytes with 1 KB = 1,000 bytes for limits; sizes elsewhere use the system file formatter).

---

## 5. Power

1. While at least one job is `running` or `processing` and `preventSleepWhileDownloading` is on, hold `ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading")`. Release it when none are. Display sleep is not prevented.
2. Before sleep (`NSWorkspace.willSleepNotification`): checkpoint every running job. Connections are left to fail and retry naturally.
3. After wake: re-evaluate schedule; the engine's retry logic re-establishes connections. Reset each job's stall timer on wake so sleep time does not count as a stall.
4. "After all downloads: sleep / shut down / quit" is in spec/09 section 7.

---

## 6. Network and disk conditions

```swift
public protocol SystemConditions: Sendable {
    func networkUpdates() -> AsyncStream<NetworkState>     // satisfied, constrained, expensive
    func volumeAvailable(_ path: String) -> Bool
    func freeSpace(_ path: String) -> Int64?
}
```

1. Network state comes from `NWPathMonitor`. Changes are debounced 2 s to ride out Wi-Fi roaming.
2. When the path becomes unsatisfied, running jobs are not stopped immediately: the engine retries with back-off for 30 s. If still unsatisfied, they become `waiting(network)` after a checkpoint. They return to `queued` 2 s after the path is satisfied.
3. Constrained (Low Data Mode) and expensive (personal hotspot, cellular) paths move jobs to `waiting(constrainedNetwork)` when the corresponding setting is on. `startNow` overrides it for that job.
4. Disk: a job paused by the engine for disk-full becomes `waiting(disk)`. The controller polls free space every 30 s for such jobs and re-queues when free space exceeds the job's remaining bytes plus 100 MB.
5. A destination on a volume that is not mounted: `waiting(disk)`, re-checked on `NSWorkspace.didMountNotification`.

---

## 7. Summary state for the UI

`QueueEvent.summary(QueueSummary)` is emitted at most 4 times per second:

```swift
public struct QueueSummary: Sendable {
    public var running: Int
    public var queued: Int
    public var waiting: Int
    public var totalBytesPerSecond: Double
    public var aggregateFraction: Double?     // received/total over running jobs with known totals
    public var effectiveGlobalLimit: Int64?
    public var nextScheduleChange: (date: Date, resumes: Bool)?
}
```

---

## 8. Acceptance tests

Use a fake engine (scripted events) and a manual clock.

| # | Case | Expectation |
|---|---|---|
| Q1 | 5 queued, `maxRunningJobs = 2` | Exactly 2 running; as each finishes the next starts in priority then index order. |
| Q2 | `maxRunningJobs = 0` | All 5 run. |
| Q3 | `startNow` on a 3rd job | Runs in addition to the 2; not counted. |
| Q4 | Pause, resume | Status transitions legal; engine `pause` called once. |
| Q5 | Duplicate URL add | Rejected with the existing id. |
| Q6 | Window 23:00 to 07:00 daily, clock at 22:59 then 23:00 | Jobs `waiting(schedule)` then running within 1 s of the boundary. |
| Q7 | Window crossing midnight on Friday | Still inside at Saturday 02:00; outside at Saturday 08:00. |
| Q8 | Clock jumps forward 2 hours (simulated notification) | Re-evaluated immediately. |
| Q9 | DST spring-forward day with start at 02:30 | Fires at 03:00 local; no crash, no double fire. |
| Q10 | Bandwidth window + tortoise toggle | Engine receives the right limit at each change. |
| Q11 | Network lost for 10 s | Jobs keep `running`. Lost for 40 s: `waiting(network)`; restored: running again. |
| Q12 | Disk full event, then space freed | `waiting(disk)` then running. |
| Q13 | Quit with 2 running | Both checkpointed; persisted as `queued`; relaunch resumes both. |
| Q14 | `maxTotalConnections = 16`, 4 running | Each gets adaptive max 4. |
| Q15 | Reorder | `move` changes start order. |
