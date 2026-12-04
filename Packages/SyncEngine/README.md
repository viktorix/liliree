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
on every launch. These are the progress-only counts.

The complete launch lists the sync root, `progress/`, `devices/`, `markers/` and
`metadata/` once each. Root library/settings/collections and all listed device,
marker and metadata files are read only when their fingerprints change or are
missing/unusable. Etags take priority over full-precision modified dates; empty
etags are unusable. Missing files/folders never erase local values. Library folders and collections
are queued for restoration without changing the collection timestamp; settings
remain local and are uploaded only on an explicit App save. Failed listings or
reads are errors (offline returns normally), never evidence that a file is absent.
Pending local library, settings and collections saves are preserved during pulls.
A save or upload during a root read invalidates its result. Uploads clear root
fingerprints because the provider does not return the new etag, so the next launch
reads each uploaded root file once.

For three progress books, one marker, one metadata override, all three root JSON
files present, and no device files before this device's first launch:

| Launch | Listings | Reads | Writes |
| --- | ---: | ---: | ---: |
| First | 5 | 9 | 1 |
| Second, unchanged (within 24 hours) | 5 | 0 | 0 |

The first launch reads 3 progress + 3 root + 1 marker + 1 metadata + its own device
file. If the three root JSON files are absent, the first launch has 6 reads.
The heartbeat is written before listing devices, allowing its new fingerprint to
be cached during the same launch. Missing/unusable validators cause reads every
launch; data safety takes priority over these counts.

These counts are CloudFileService calls;
provider authentication or folder validation can add transport requests. Open
always makes one fresh progress read. Shared getters read the local cache; await
`pullOnLaunch` before using it to restore the setup on a new device. Stats are read
on demand by `sessions(for:)`, rather than during launch.

Uploads read before writing and compare timestamps; equal timestamps keep remote.
`CloudFileService` has no conditional write API, so a simultaneous read/write race
between devices cannot be made transactional. This limitation also applies to the
folder list in library.json. Device heartbeats use separate files and cannot
drop another device entry. No Core files are changed here.

`save(_ library:)` queues folder changes; caller-supplied entries for other devices
are ignored. Uploads guard the remote schema and write the folder list with an
empty `devices` array. `library()` assembles the device list from the cached
`devices/` files plus legacy entries read from library.json; newer device files
replace older legacy entries. Legacy entries already learned are retained locally
even after library.json stops containing them.

Each device writes only `devices/<deviceID>.json`, a plain `SyncedDevice`, with no
read-before-write. It writes at launch only when no entry is known, the stored
lastSeen is more than 24 hours old, or its name changed. The successful heartbeat
is cached durably, so a restart retains the throttle. Device files are fingerprinted
and checked against their filename IDs on read. A missing devices folder means no
device files (legacy library entries still apply).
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
rule. Launch refreshes both using etags/modified dates. Marker tombstones are kept
forever: an offline device must always be able to learn that its marker was
removed. There is no tombstone cleanup; the cost is at most one small file per book.

`append(_ session:)` queues this device's `stats/<bookKey>/<deviceId>.json` and
rejects sessions attributed to another device. Upload merges with this device's
existing remote sessions, deduplicating exact values at the persisted millisecond
date precision so retries do not double-count. `sessions(for:)` lists the book's
stats directory and reads every device file, returning their sessions plus local
pending sessions. Missing folders mean no remote sessions; offline returns the
local cache. Missing remote session files never prune cached reading history.
Unreadable files throw and preserve the cached sessions. No operation writes another device's file. Every per-book file,
including stats, reserves `identity` and guards newer schemas.


Local storage under `localDirectory`:

```text
scope.json                  Sync folder/device scope (App isolates accounts)
shared.json                 Library, settings, collections, cached/legacy devices, lastSeen, fingerprints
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


Remote storage under the configured sync folder:

```text
library.json                       Folder list; devices array empty on writes
settings.json                      Reader settings
collections.json                   Collection list and save timestamp
devices/<deviceID>.json             Device identity and lastSeen
progress/<bookKey>.json             Progress envelope
markers/<bookKey>.json              Marker or permanent tombstone
metadata/<bookKey>.json             Metadata envelope
stats/<bookKey>/<deviceID>.json     Sessions owned by that device
```

## FAQ

**Why are removed stop markers never deleted from the sync folder?**

Removing a marker writes a small "removed" record (a tombstone) instead of deleting
the file. The tombstone carries the time of removal, so a device that was offline
and still has the old marker sees that the removal is newer and drops its copy.
If tombstones were deleted after a while, a device that came back online later
could push its old marker again, and a marker you removed would reappear. Data
safety comes first in Liliree's sync, so tombstones are kept. The cost is at most
one small file per book.


**What happens if a sync file disappears from the server?**

Liliree never erases data on your device because a file is missing from the sync
folder. It keeps the local copy and, for the library folder list and collections,
writes the file back on the next sync. Settings come back the next time you change
them on a device with typography sync on.
If another device restores or changes library.json first, Liliree keeps that
version instead of writing its own copy over it.

A library restoration is durably marked restore-only. Flush reads the remote
file first: it adopts an existing version without writing, or restores the local
copy if the file is still absent. An explicit library save clears restore-only
and keeps the usual last-flush-wins behavior. Collection restoration keeps its original timestamp so a newer list from another
device still wins. Local markers, permanent tombstones, metadata, progress and
cached reading sessions are also retained when their files disappear. Unreadable
files preserve local data and surface an error rather than acting as deletions.
Device entries are display data: missing entries can leave the cache; this device
publishes its own missing entry through the heartbeat on the following launch.
