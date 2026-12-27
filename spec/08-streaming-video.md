# 08 — Streaming Video (HLS and DASH)

Module: `MacDMMedia`. Milestone: M3. Builder: Opus.

Scope (decision D10): the owner supplies a direct stream link — an HLS playlist (`.m3u8`) or a DASH manifest (`.mpd`) — by pasting it or through the browser extension's media list. MacDM downloads the pieces and merges them into one file with the ffmpeg already installed on this Mac.

Out of scope, and refused with a clear message: DRM-protected streams (FairPlay, Widevine, PlayReady, `SAMPLE-AES`), live streams, and resolving a web page into a stream.

---

## 1. Public interface

```swift
public protocol MediaDownloading: Sendable {
    func inspect(_ url: URL, context: RequestContext, secrets: JobSecrets) async throws -> MediaManifest
    func start(_ job: Job, selection: MediaSelection, resume: MediaResumeState?) -> AsyncStream<JobEvent>
    func pause(_ id: Job.ID) async
    func cancel(_ id: Job.ID, deleteWorkingFiles: Bool) async
}

public struct MediaManifest: Sendable {
    public var kind: JobKind                       // .hls or .dash
    public var title: String?                      // from the URL or manifest
    public var duration: Duration?
    public var videoOptions: [VideoOption]         // id, width, height, bitrate, codecs, frame rate
    public var audioOptions: [AudioOption]         // id, language, name, channels, bitrate, isDefault
    public var subtitleOptions: [SubtitleOption]   // id, language, name (WebVTT only)
    public var protection: Protection              // .none, .aes128, .drm(system: String)
    public var isLive: Bool
}

public struct MediaSelection: Codable, Sendable, Equatable {
    public var videoID: String?
    public var audioIDs: [String]
    public var subtitleIDs: [String]
    public var container: MediaContainer           // .mp4, .mkv
}
```

The media downloader emits the same `JobEvent`s as the HTTP engine so the queue and UI treat it uniformly. `JobProgress.total` is an estimate (sum of known piece sizes plus average times remaining pieces) until all piece sizes are known; `segments` represents pieces, not byte ranges.

---

## 2. Detection

A draft becomes a media job when any holds:

- The URL path ends in `.m3u8` or `.mpd`.
- The capture request says `kind: hls` or `dash`.
- A probe of an extension-less URL returns content type `application/vnd.apple.mpegurl`, `application/x-mpegURL`, `audio/mpegurl`, or `application/dash+xml`, or the first bytes are `#EXTM3U` or an XML root `<MPD`.

---

## 3. HLS

### 3.1 Parsing

Line-based parser for RFC 8216 playlists. Manifests are fetched with the job's headers and cookies; maximum manifest size 5 MiB; relative URIs resolved against the manifest URL after redirects.

Master playlist tags used: `EXT-X-STREAM-INF` (`BANDWIDTH`, `AVERAGE-BANDWIDTH`, `RESOLUTION`, `FRAME-RATE`, `CODECS`, `AUDIO`, `SUBTITLES`), `EXT-X-MEDIA` (`TYPE`, `GROUP-ID`, `NAME`, `LANGUAGE`, `DEFAULT`, `AUTOSELECT`, `URI`, `CHANNELS`), `EXT-X-SESSION-KEY`.

Media playlist tags used: `EXTINF`, `EXT-X-BYTERANGE`, `EXT-X-KEY` (`METHOD`, `URI`, `IV`, `KEYFORMAT`), `EXT-X-MAP` (`URI`, `BYTERANGE`), `EXT-X-MEDIA-SEQUENCE`, `EXT-X-DISCONTINUITY`, `EXT-X-ENDLIST`, `EXT-X-PLAYLIST-TYPE`, `EXT-X-TARGETDURATION`.

A playlist given directly as a media playlist (no variants) is treated as one video option of unknown resolution.

### 3.2 What is supported

| Feature | Handling |
|---|---|
| `METHOD=NONE` | Supported. |
| `METHOD=AES-128` with an `https` key URI and `KEYFORMAT` absent or `identity` | Supported. This is transport encryption with a key the server hands to any authorised player; it is not DRM. The key is fetched with the job's headers and cookies. |
| `METHOD=SAMPLE-AES`, `SAMPLE-AES-CTR`, or any `KEYFORMAT` other than `identity` (for example `com.apple.streamingkeydelivery`) | Refused: `.drmProtected(system:)`. |
| Key URI with scheme `skd:` or anything not http(s) | Refused as DRM. |
| No `EXT-X-ENDLIST` (live or event still in progress) | Refused: `.liveStreamUnsupported`. |
| MPEG-TS segments, fMP4 segments with `EXT-X-MAP`, byte-range segments | Supported. |
| Separate audio renditions | Supported; merged. |
| WebVTT subtitle renditions | Supported; muxed as `mov_text` in mp4 or kept as WebVTT in mkv. Other subtitle formats skipped with a warning. |
| Discontinuities | Passed through to ffmpeg. |
| Key rotation (multiple `EXT-X-KEY`) | Supported; each key fetched once and stored locally. |

### 3.3 Variant selection

Default video: the highest resolution not above `preferredVideoHeight` (0 means no cap); ties broken by highest `BANDWIDTH`; among equal resolution and bitrate prefer `avc1`, then `hvc1`/`hev1`, then others (broadest playback). Default audio: the `DEFAULT=YES` rendition in the variant's audio group, else the first. Subtitles: none by default.

### 3.4 Download

Working directory: `~/Library/Application Support/MacDM/media/<jobID>/`:

```
state.json                 MediaResumeState: selection, piece list with done flags and sizes
video/00000.ts …           or .m4s, plus init.mp4 for fMP4
audio-<id>/00000.aac …
subs-<id>/00000.vtt …
keys/0.key …
video.m3u8, audio-<id>.m3u8   local playlists rewritten to local file names
```

1. Pieces are fetched with a pool of connections (same adaptive controller as spec/01 section 6, counting pieces per second instead of bytes for small pieces, bytes otherwise; start 8, maximum 16 for media).
2. Each piece is written to `<n>.tmp` then renamed when complete. A piece is either fully present or absent; no partial-piece resume.
3. Byte-range pieces of one large file are fetched with `Range` and validated like engine segments.
4. Retries, back-off, re-resolve, speed limits, cookies: identical rules to spec/01 sections 7, 8, 10 (the implementation reuses the engine's `Connection`, `TokenBucket`, and error classification; no duplicate HTTP stack).
5. `state.json` is rewritten atomically every 2 s and on pause. Resume skips pieces marked done whose files exist with the recorded size.
6. Expired playlist URLs: on `403`/`410` for pieces, refetch the media playlist; if the piece count and media sequence match, continue with the new URIs.

### 3.5 Merge

Local playlists reference local piece files and local key files (`URI="keys/0.key"`), keeping original `IV` attributes. Then:

```
ffmpeg -hide_banner -nostdin -y
  -protocol_whitelist file,crypto
  -allowed_extensions ALL
  -i video.m3u8 [-i audio-<id>.m3u8 …] [-i subs-<id>.m3u8 …]
  -map 0:v:0 -map 1:a:0 …
  -c copy [-c:s mov_text]
  [-bsf:a aac_adtstoasc]            (TS input into mp4)
  -movflags +faststart              (mp4)
  -progress pipe:1
  <dest>/<name>.macdmpart.mp4
```

- No re-encoding, ever. If stream copy into mp4 fails because of an incompatible codec, retry once into mkv and add a warning.
- `-protocol_whitelist file,crypto` guarantees ffmpeg makes no network request.
- ffmpeg progress (`out_time_us`) drives a "Merging…" phase shown as `processing`.
- On success the output is handed to post-processing (spec/09) like any finished download, and the working directory is deleted. On failure the working directory is kept and the job fails with the last 20 lines of ffmpeg stderr in `lastError.detail`.

---

## 4. DASH

### 4.1 Parsing

`XMLParser`-based reader for static MPDs (`type="static"`). Maximum manifest size 5 MiB. `BaseURL` resolution at MPD, Period, AdaptationSet, and Representation levels.

| Feature | Handling |
|---|---|
| `type="dynamic"` | Refused: `.liveStreamUnsupported`. |
| Any `ContentProtection` element on a selected AdaptationSet or Representation | Refused: `.drmProtected(system:)`, naming the scheme from `schemeIdUri` when recognised (Widevine, PlayReady, FairPlay, ClearKey). ClearKey is also refused in version 1. |
| `SegmentTemplate` with `$Number$`, `$Time$`, `$RepresentationID$`, `$Bandwidth$`, width-formatted identifiers (`%05d`), with `duration` or `SegmentTimeline` (`S@t,d,r`, including `r=-1`) | Supported. |
| `SegmentList` | Supported. |
| `SegmentBase` / single `BaseURL` file with `indexRange` | Supported as a plain ranged HTTP download of that file through the normal engine. |
| Multiple Periods | Supported when every period offers the selected representation id or an equivalent by resolution and codec; otherwise only the first period is downloaded and a warning is added. |
| Subtitles: WebVTT or TTML as a single file | WebVTT supported; TTML skipped with a warning. |

### 4.2 Selection

Video: same rule as 3.3 using `height`, `bandwidth`, `codecs`. Audio: the AdaptationSet whose `lang` matches the system language if present, else the first; within it, the highest bandwidth.

### 4.3 Download and merge

1. Pieces per track: initialisation segment then media segments, fetched as in 3.4.
2. Per track, concatenate init + segments into `video.mp4` / `audio-<id>.m4a` by appending bytes in order (valid for fragmented MP4).
3. Merge:

```
ffmpeg -hide_banner -nostdin -y -i video.mp4 -i audio-<id>.m4a
  -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart -progress pipe:1 <out>
```

WebM/Matroska tracks (`vp9`, `opus`) are merged into mkv regardless of the container setting, with a warning.

---

## 5. ffmpeg

1. Discovery order: `settings.ffmpegPath` if set; `/opt/homebrew/bin/ffmpeg`; `/usr/local/bin/ffmpeg`; each directory in the login shell's `PATH` (read once via `/bin/zsh -lc 'echo $PATH'`, 2 s timeout).
2. Validate by running `ffmpeg -version` (2 s timeout); record the version string for the Video settings tab.
3. Not found: media jobs fail at add time with "ffmpeg is needed to save streaming video" and the Homebrew command `brew install ffmpeg` with a copy button. MacDM never downloads or bundles ffmpeg and never runs Homebrew itself.
4. Execution: `Process` with an explicit argument array (no shell), working directory set to the job's media directory, environment reduced to `PATH` and `HOME`, stdin closed. Terminated on job cancel. Output file names are passed as arguments, never interpolated into a string.

---

## 6. Add-sheet variant for media

When a draft is a media job, the Add sheet (spec/05 section 5) replaces Connections with:

| Field | Control |
|---|---|
| Quality | pop-up of video options: "1080p — 5.2 Mbit/s — H.264"; default per 3.3 |
| Audio | pop-up (multi-select menu when more than one language) |
| Subtitles | multi-select menu, default none |
| Format | MP4 / MKV |
| Name | text field; default from the manifest URL's parent path component or page title sent by the extension, plus the container extension |

Shown above the fields: duration and estimated size (bitrate times duration). If inspection finds DRM or a live stream, the sheet shows the refusal message and disables Add.

Captures arriving without confirmation (from the extension) use the defaults.

---

## 7. Messages

| Code | Message |
|---|---|
| `drmProtected` | "This video is copy-protected (Widevine) and can't be downloaded." |
| `liveStreamUnsupported` | "Live streams can't be downloaded. Try again after the broadcast has ended." |
| `ffmpegMissing` | "ffmpeg is needed to save streaming video." |
| `mergeFailed` | "The video pieces were downloaded but could not be combined." |
| `manifestChanged` | "The stream changed while downloading. Download it again from the beginning?" |

---

## 8. Acceptance tests

Fixtures are generated at test time with ffmpeg from a synthetic source (`-f lavfi -i testsrc2 -f lavfi -i sine`), served by `rangeserver`. No third-party media is stored in the repository.

| # | Case | Expectation |
|---|---|---|
| V1 | HLS VOD, TS, 3 variants | Highest chosen; output plays; `ffprobe` duration within 0.5 s of source; video and audio streams present. |
| V2 | `preferredVideoHeight = 720` | 720p variant chosen. |
| V3 | HLS fMP4 with `EXT-X-MAP` and separate audio rendition | Output has both streams. |
| V4 | HLS AES-128 with key rotation | Output plays; key files fetched once each. |
| V5 | HLS `SAMPLE-AES` or `KEYFORMAT="com.apple.streamingkeydelivery"` | Refused at inspect; no piece fetched. |
| V6 | HLS without `EXT-X-ENDLIST` | Refused as live. |
| V7 | Byte-range HLS | Correct ranges requested; output plays. |
| V8 | Pause at 50 percent of pieces, resume | No completed piece refetched. |
| V9 | Kill mid-piece, resume | Partial piece refetched; output plays. |
| V10 | DASH static, `SegmentTemplate` with `$Number$` | Output plays. |
| V11 | DASH `SegmentTimeline` with `$Time$` and repeats | Correct segment URLs (compare against a list produced by the fixture generator). |
| V12 | DASH with `ContentProtection` | Refused at inspect. |
| V13 | DASH `type="dynamic"` | Refused as live. |
| V14 | ffmpeg path set to a missing file | `ffmpegMissing`; no pieces fetched. |
| V15 | During merge, assert ffmpeg opens no sockets | Run under a test that fails if the process calls `connect` (use `-protocol_whitelist` and verify the argument is present; plus a fixture playlist containing an `http` URI must make the merge fail rather than fetch). |
| V16 | Parser fuzz: 5,000 mutated playlists and MPDs | No crash, no hang over 1 s each. |
