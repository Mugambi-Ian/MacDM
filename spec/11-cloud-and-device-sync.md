# 11 — Cloud Storage and Device Sync (UNDECIDED)

Status: **not approved for build.** The owner selected "RSS, cloud, device sync" as a feature group for version 1, then skipped the two follow-up questions that define what cloud and device sync mean. RSS is specified in [10-rss.md](10-rss.md). This file records what is known, the questions that must be answered, and the hooks the rest of the design leaves open so that either feature can be added without rework.

No agent writes code for this file until the owner answers section 2 and this file is rewritten as a full specification.

---

## 1. What HyperDM has (for reference only)

From HyperDM's `state.json` on this Mac. All of it is empty or off, so the owner has not used these features there, and their data shapes are unknown:

| HyperDM setting | Value | Presumed feature |
|---|---|---|
| `cloud_storages` | empty list | Upload finished downloads to cloud storage |
| `uploads` (top level) | empty list | Upload queue |
| `p2p_enabled` | false | Pairing with other devices |
| `p2p_port` | 17877 | Listener port for pairing |
| `p2p_peers` | empty list | Paired devices |
| `p2p_pairing_token` | empty | Pairing secret |

The importer does not carry any of these over (spec/03 section 2.4).

---

## 2. Questions for the owner

### 2.1 Cloud storage — which targets?

| Option | What it would involve |
|---|---|
| iCloud Drive | Copy or move finished files into a chosen iCloud Drive folder. No sign-in, no credentials. Roughly one day of work. |
| S3-compatible (Amazon S3, Backblaze B2, Cloudflare R2, MinIO) | Access key and secret in the secret store; multipart upload with resume; request signing implemented in-house (no SDK, per the no-dependencies rule). |
| WebDAV (Nextcloud, NAS) | URL, user name, password; chunked `PUT`. |
| Google Drive / Dropbox | The owner must register a developer application with each provider to obtain sign-in credentials; OAuth flow in the app; resumable upload APIs. The most set-up work. |

Also needed: upload every download or only chosen categories or feeds? Keep or remove the local file after upload? Upload speed limit?

### 2.2 Device sync — which meaning?

| Option | What it would involve |
|---|---|
| Send links from iPhone | An Apple Shortcut in the iPhone share sheet that posts a link to MacDM over the home network. Requires the capture API to listen on the LAN, not only loopback. |
| Remote control page | A small password-protected web page served by MacDM on the home network to watch, add, pause, and resume from any device. |
| Sync between Macs | Two Macs running MacDM sharing one download list and handing jobs to each other. The largest of the three. |

Also needed: home network only, or reachable away from home (which would need a relay or the owner's own VPN)?

---

## 3. Security position if either is approved

These are constraints the future specification must keep:

1. The capture API stays loopback-only by default. Any LAN listener is a separate listener, off by default, on a different port, with its own credential, TLS, and an explicit toggle that states "Other devices on your network can add downloads to this Mac."
2. A LAN listener must not accept cookies or authorization headers for jobs, must not expose file paths outside the download folders, and must not offer any endpoint that reads files.
3. Cloud credentials live only in the secret store. Uploads never include a file the owner did not download with MacDM.
4. No third-party relay service. Nothing leaves the home network unless the owner configures their own endpoint.

---

## 4. Hooks already present in the design

| Hook | Where | Purpose |
|---|---|---|
| `PostProcessing` stage list is ordered and extensible | spec/09 section 1 | An "Upload" stage can be inserted after "Extract". |
| `JobOrigin` is an open enum | spec/02 section 1 | Add `.remote(device:)`. |
| Capture API is versioned under `/v1` and its request handling is independent of the listener | spec/07 section 2 | The same handlers can sit behind a second, LAN-facing listener with stricter rules. |
| App Intents (Add Download, Pause All, Resume All, Get Active Downloads) | spec/07 section 7.3 | Already usable from Shortcuts on this Mac; a "send from iPhone" shortcut would call the LAN listener. |
| `Settings` preserves unknown keys | spec/02 section 3 | New settings can be added without migration. |
| `import/hyperdm-unmapped.json` | spec/03 | Keeps HyperDM's cloud and pairing values (minus secrets) should a later import want them. |

---

## 5. Placement

If approved, both features belong after M3 as a fourth milestone, each as its own work package with an Opus-built network and security core and Sonnet-built UI.
