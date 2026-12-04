# SyncEngine

```swift
let engine = try SyncEngine(
    storage: cloudFileService,
    configuration: syncConfiguration,
    device: deviceIdentity,
    localDirectory: applicationSupport.appendingPathComponent("Sync/account-and-folder-id")
)
```

Persist the device ID in the App. Use a separate Application Support directory for
each account, sync folder, and device. Create a new engine when the account or sync
folder changes. Do not run two engines against the same local directory. The local
scope check detects changed folder/device IDs; account isolation belongs to the App
because `CloudFileService` does not expose an account identifier.

Create the engine off the main thread: initialization synchronously reads every
per-book record from disk (1,000+ files in a large library).

Call `pullOnLaunch()` at launch, `pullOnOpen(for:)` before opening a book, and
`save(_ progress:)` on every page turn. Launch only seeds missing local positions;
existing positions stay in place for the resume prompt on open. Accepting a prompt
means saving the selected remote position with a fresh timestamp. Declining does
not persist a dismissal. Same-device positions do not prompt.

Await `flush()` on pause, background, and close (with the App's background execution
time if needed). Calls share a **two-second bounded coalescing window**, including
its awaited upload; repeated calls do not reset the deadline. `flush`, `pullOnLaunch`, and `pullOnOpen` treat offline as normal: pulls
leave cached state untouched and open returns nil; flush keeps pending work on disk. Retry by calling `flush` again after
connectivity returns. Other errors throw and keep failed entries queued, while
independent books can still upload. A process killed before flushing loses no saved
position or pending flag. Each book's local position, remote cache, listing
fingerprint, and queue revision live in one atomically replaced JSON record. Shared
state uses the atomic local files described below.

Remote progress is `<syncFolder>/progress/<bookKey>.json`:

```json
{"schemaVersion":1,"identity":null,"value":{"bookKey":"…","locator":{},"percent":0.5,"updatedAt":"2026-12-01T12:34:56.125Z","deviceName":"iPhone","deviceID":"…"}}
```

All dates use UTC ISO 8601 with milliseconds. Reads also accept whole-second ISO
8601. The reserved `identity` field needs a later small Core PR supplying
`BookIdentity` to the engine; today's protocol supplies only `BookKey`. Compatible
fields from newer-schema envelopes can be read, while local saves and imports always persist and queue progress. Uploads refuse
to replace newer schemas with `SyncSchemaError`, leaving the entry queued. Uploads guard the latest remote header even
when a future payload cannot decode.

Launch lists `progress/` once and reads only new/changed files, using etag first,
modified date second. Fingerprints survive engine recreation. With three remote
books, a new device makes **one listing + three reads** on its first launch, then
**one listing + zero reads** on an unchanged second launch. One changed book adds
one read. A missing folder is empty. Providers with neither validator require reads
on every launch. These are the progress-only counts. The complete launch also reads
`library.json`, `settings.json`, and `collections.json`, lists `markers/` and
`metadata/`, and reads any new/changed per-book files there. It writes one library
heartbeat with this device's current `lastSeen`, preserving remote folders unless
`save(_ library:)` explicitly queued a folder change. For three progress books and
one marker and one metadata override:

| Launch | Listings | Reads | Writes |
| --- | ---: | ---: | ---: |
| First | 3 | 8 | 1 |
| Second, unchanged | 3 | 3 | 1 |

These counts are CloudFileService calls (including reads of absent JSON files);
provider authentication or folder validation can add transport requests. Open
always makes one fresh progress read. Shared getters read the local cache; await
`pullOnLaunch` before using it to restore the setup on a new device. Stats are read
on demand by `sessions(for:)`, rather than during launch.

Uploads read before writing and compare timestamps; equal timestamps keep remote.
`CloudFileService` has no conditional write API, so a simultaneous read/write race
between devices cannot be made transactional. This limitation also applies to the
shared library read/modify/write file. No Core files are changed here.

`save(_ library:)` queues folder changes; caller-supplied entries for other devices
are ignored. Each upload re-reads the library and upserts only this device's entry.
`save(_ settings:)` is the only way settings become pending. The engine never
consults `syncTypography`; the App decides when to read/apply/save preferences.
Settings have no timestamp: the last device to flush wins in phase 2.

Collections use an envelope whose value contains `collections` and `updatedAt`.
Each save stamps the list with the later of the current time or the previous list
timestamp plus one millisecond, independent of member timestamps. Deleting a
collection or removing a book therefore advances the list timestamp automatically.
The whole list replaces the remote list when newer; two devices
editing collections offline at the same time lose one side. There is no union
merge, so deletions are preserved.

Markers use an envelope value containing either `marker` or `removedAt`. Removal
queues a durable tombstone and never deletes the remote file. The later marker
creation/removal timestamp wins; a removal advances past a known marker timestamp
if needed. Metadata overrides use their own `updatedAt` with the same last-write
rule. Launch refreshes both using etags/modified dates.

`append(_ session:)` queues this device's `stats/<bookKey>/<deviceId>.json` and
rejects sessions attributed to another device. Upload merges with this device's
existing remote sessions, deduplicating exact values at the persisted millisecond
date precision so retries do not double-count. `sessions(for:)` lists the book's
stats directory and reads every device file, returning their sessions plus local
pending sessions. Missing folders mean no remote sessions; offline returns the
local cache. No operation writes another device's file. Every per-book file,
including stats, reserves `identity` and guards newer schemas.


Local storage under `localDirectory`:

```text
scope.json                  Sync folder/device scope (App isolates accounts)
shared.json                 Library, settings, collections, lastSeen, fingerprints
progress/<bookKey>.json      Local position, remote cache, fingerprint, queue revision
markers/<bookKey>.json       Marker/tombstone, remote schema, queue revision
metadata/<bookKey>.json      Metadata override, remote schema, queue revision
stats/<bookKey>.json         Cached session records by book/device, queue revisions
```

Initialization eagerly loads all these per-book JSON records. Construct the engine
off the main thread. Per-book writes replace only the affected book's file
atomically; session appends do not rewrite another book or serialize all sessions
into `shared.json`. Stats files contain cached records for all known devices for
that book; remote stats remain one file per device. This is PR B's initial local
layout; no released shared-state cache requires migration.

Every shared-state save persists locally and queues without checking the remote
schema. Uploads check the latest remote header, throw `SyncSchemaError` for a
newer schema and leave the record pending until a supported remote file is
available. This applies to library, settings, collections, markers, metadata and
sessions, including marker removal.
