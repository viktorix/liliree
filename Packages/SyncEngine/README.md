# SyncEngine

How sync works for users and contributors: [docs/sync.md](../../docs/sync.md).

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
per-book record from disk and reconciles persisted links (1,000+ files in a large library).

Call `pullOnLaunch()` at launch, `pullOnOpen(for:)` before opening a book, and
`save(_ progress:)` on every page turn. Launch only seeds missing local positions;
existing positions stay in place for the resume prompt on open. Accepting a prompt
means saving the selected remote position with a fresh timestamp. Declining does
not persist a dismissal. Same-device positions do not prompt.

After awaiting `pullOnLaunch()`, ask `lastLaunchPull()` whether this engine's last
launch pull completed. Returning normally alone does not establish that the cache
is current. `.completed` is the only outcome that means the cache matches the
server as of `finishedAt`. Every other outcome means callers must not treat absence
as final. The status starts at `.notRun` with a nil finish date, lives only in
memory, and records a finish date on both normal and throwing returns.

Completion covers the progress listing and its triggered reads; the root listing
and library/settings/collections reads; the device heartbeat (versioned read and
write, or its throttle decision); and the `devices/`, `markers/`, `metadata/` and
`links/` listings and triggered reads. Fingerprint hits and server-confirmed
missing paths count as successful steps. Any offline error makes the outcome
`.offline`, even after another error or if connectivity recovers before return.
Other failures make it `.incomplete`, including isolated unreadable links and
blocked local files. Quarantine refill reads and link reconciliation also count
when needed. Existing error behavior remains: offline is handled normally,
independent link failures are isolated, and other errors still throw.

`remoteState(ofSharedFile:)` reports `.present` or `.absent` from the root listing
of the last **completed** launch pull. Before one completes, every file is
`.unknown`. Failed pulls never publish their partial listings; an earlier completed
listing remains the source of file states, so use `lastLaunchPull()` to establish
whether the latest pull was current. Cached values and queued local saves do not
prove server presence. A successful shared-file PUT sets that file to `.present`;
an in-flight or failed upload (including a failed read before writing) makes it
`.unknown`. Each file is independent. A concurrent upload's answer cannot be
replaced by an earlier root listing. These answers are also memory-only and add no
network requests. A write alone never changes the launch pull status.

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
8601. Call `register(_:)` with computed book identities on library load. Each per-book
envelope this device writes includes its registered `BookIdentity`; older files
keep `identity: null` until rewritten. Identities are persisted per book locally,
and cached remote envelopes provide identities written by other devices. Compatible
fields from newer-schema envelopes can be read, while local saves and imports always persist and queue progress. Uploads refuse
to replace newer schemas with `SyncSchemaError`, leaving the entry queued. Uploads guard the latest remote header even
when a future payload cannot decode.

Launch lists `progress/` once and reads only new/changed files, using etag first,
modified date second. Fingerprints survive engine recreation. With three remote
books, a new device makes **one listing + three reads** on its first launch, then
**one listing + zero reads** on an unchanged second launch. One changed book adds
one read. A missing folder is empty. Providers with neither validator require reads
on every launch. These are the progress-only counts.

The complete launch lists the sync root, `progress/`, `devices/`, `markers/`,
`metadata/` and `links/` once each. Root library/settings/collections and all listed device,
marker and metadata files are read only when their fingerprints change or are
missing/unusable. Etags take priority over full-precision modified dates; empty
etags are unusable. Missing files/folders never erase local values. Library folders and collections
are queued for restoration without changing the collection timestamp; settings
remain local and are uploaded only on an explicit App save. Failed listings or
reads are errors (offline returns normally), never evidence that a file is absent.
Pending library/settings saves are compared by `updatedAt`: a server value at
least as new wins and clears the queue; an older value leaves the local save pending.
Undated values are older than every dated value. Collections retain their existing
whole-list conflict rules.
A save or upload during a root read invalidates its result. Successful writes store the returned etag as the fingerprint, avoiding a redundant
read on the next launch. Missing write etags clear the fingerprint.

For three progress books, one marker, one metadata override, all three root JSON
files present, one link, and no device files before this device's first launch:

| Launch | Listings | Reads | Writes |
| --- | ---: | ---: | ---: |
| First | 6 | 10 | 1 |
| Second, unchanged (within 24 hours) | 6 | 0 | 0 |

The first launch reads 3 progress + 3 root + 1 marker + 1 metadata + 1 link,
plus one versioned read for its heartbeat (notFound counts as a read). The returned
heartbeat etag avoids reading it again in the device listing. Without root JSON
files, the first launch has 7 reads. Missing/unusable validators require reads on
every launch. Stats remain on demand; no stats listing is added to launch.

These counts are CloudFileService calls;
provider authentication or folder validation can add transport requests. Open
always makes one fresh progress read. Shared getters read the local cache; await
`pullOnLaunch` before using it to restore the setup on a new device. Stats are read
on demand by `sessions(for:)`, rather than during launch.

Every upload reads bytes and their etag together, decides again against that copy,
and writes with `ifMatch(etag)` or `ifAbsent`. A failed precondition triggers a fresh
read and decision, with **three total conditional attempts**. Exhaustion throws
`preconditionFailed` and keeps the item queued. `conditionalWriteUnsupported` stops
immediately, keeps work queued and never falls back to an unconditional write.
Library restore uses `ifAbsent`; a racing creation is adopted on retry.

Nextcloud supplies etags and protects these writes atomically. For a provider that
returns no etag for an existing file, the engine uses `.always` and durably records
the affected paths in `shared.json`'s `unprotectedWrites`. No such provider is
currently shipped; inspect those records when integrating a provider. This fallback
can race and overwrite concurrent edits. Absent files still require `ifAbsent`.

`save(_ library:)` queues folder changes; caller-supplied entries for other devices
are ignored. Uploads guard the remote schema and write the folder list with an
empty `devices` array. `library()` assembles the device list from the cached
`devices/` files plus legacy entries read from library.json; newer device files
replace older legacy entries. Legacy entries already learned are retained locally
even after library.json stops containing them.

Each device writes only `devices/<deviceID>.json`, a plain `SyncedDevice`, with a versioned
read and conditional write. A newer server heartbeat wins when device IDs coincide. It writes at launch only when no entry is known, the stored
lastSeen is more than 24 hours old, or its name changed. The successful heartbeat
is cached durably, so a restart retains the throttle. Failed heartbeat writes
remain queued in `shared.json` across restart and retry on launch or flush. Device files are fingerprinted
and checked against their filename IDs on read. A missing devices folder means no
device files (legacy library entries still apply).
`save(_ settings:)` is the only way settings become pending. The engine never
consults `syncTypography`; the App decides when to read/apply/save preferences.
Library and settings saves stamp `updatedAt` with the save time, advancing at least
one millisecond past the previous local value. Uploads use timestamp last write wins;
timestamps use persisted millisecond precision so ties keep the server even before
a restart. A stale pending settings save cannot replace newer
server preferences, even during launch.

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
including stats and links, carries registered `identity` and guards newer schemas.


**Local data safety:** if a file in Liliree's local sync store can't be read, Liliree
moves it to a `quarantine` folder unchanged, and keeps working: the book saves
normally, and its synced data comes back from the server on the next launch. Only
changes that were queued in the unreadable file and never uploaded can be missing,
and the original bytes are kept for inspection. Liliree never deletes these files.

Quarantine uses a single `FileManager.moveItem`, with no decoding, copying or
re-encoding of the original bytes. Paths are
`quarantine/<kind>/<key>.<UTC ISO 8601 timestamp>.json`; shared state uses
`quarantine/root/shared.<UTC ISO 8601 timestamp>.json`. Timestamp collisions advance
by one millisecond without replacing an archive. `unreadableLocalFiles()` lists
these relative paths by scanning the quarantine folder, so diagnostics survive
restarts. There is no automatic deletion or cleanup.

The affected cache entry starts empty and writable, with its fingerprint cleared.
Launch refills progress, markers, metadata and links normally; quarantined stats
also get a stats-folder read and merge with new pending sessions. Identities can be
recovered from server envelopes, or registered again by the App. An unreadable
`shared.json` starts an empty shared cache and refills library, settings, collections
and device files on launch. Account/folder scope validation remains enforced.
`hasSyncedData` stays conservative until the relevant launch scan succeeds; offline
or failed pulls do not clear that uncertainty. Quarantine history remains listed
even after the book recovers.

If moving a file fails, that original path alone stays blocked and uncertain, and
launch retries the move. Other books keep saving. Reconciliation still isolates
failures per link and retries on launch. An explicit `relink` still throws if its
own link intent cannot be saved. Invalid remote links are skipped individually
without advancing their fingerprints, so the next launch reads them again.

Local storage under `localDirectory`:

```text
scope.json                  Sync folder/device scope (App isolates accounts)
quarantine/<kind>/<key>.<UTC timestamp>.json   Unreadable original, unchanged
quarantine/root/shared.<UTC timestamp>.json   Unreadable shared state, unchanged
shared.json                 Library, settings, collections, devices, fingerprints, pendingHeartbeat, unprotectedWrites
identities/<bookKey>.json    Registered per-book identity
links/<bookKey>.json         Previous keys, remote schema, pending queue revision
progress/<bookKey>.json      Local position, remote cache, fingerprint, queue revision
markers/<bookKey>.json       Marker/tombstone, remote schema, queue revision
metadata/<bookKey>.json      Metadata override, remote schema, queue revision
stats/<bookKey>.json         Cached session records by book/device, queue revisions
```

Initialization eagerly loads all these per-book JSON records. Construct the engine
off the main thread. Per-book writes replace only the affected book's file
atomically; session appends do not rewrite another book or serialize all sessions
into `shared.json`. Stats files contain cached records for all known devices for
that book; remote stats remain one file per device. Older caches without identities, links or missing-etag diagnostics remain readable.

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
links/<bookKey>.json                Identity envelope; value contains previousKeys
stats/<bookKey>/<deviceID>.json     Sessions owned by that device
```

Re-linking first atomically persists `links/<newKey>.json` locally with its pending
upload revision. This record is the durable intent, written before any copies.
It then reconciles every local link: newer previous-key progress, marker/removal
and metadata are copied forward as queued local saves with their original
timestamps. Equal timestamps keep the new key's value. The previous key's files
stay unchanged. Reconciliation runs at the end of `relink`, synchronously at init
after loading every cached record, and at the end of `pullOnLaunch`, including
cached-link reconciliation when offline. Links learned from another device trigger
the same copy-forward on launch. An interruption after recording the link or after
any copy completes automatically on the next init; the App need not relink again.
Chains reconcile in one pass and cycles terminate. Repeated reconciliation makes
no new saves unless a source value has become newer. `links/<newKey>.json` contains an envelope such as:

```json
{"schemaVersion":1,"identity":null,"value":{"previousKeys":["previous-key"]}}
```

**A link keeps working after the relink.** Relinking tells Liliree that the new
file continues the old one. On every launch, Liliree copies the old key's position,
stop marker and metadata to the new key **if they're newer** than what the new key
has, with their original timestamps. Reading stats from both keys show up together.

Usually the old file is gone (you replaced or edited the book), so nothing new
arrives under the old key, and this never comes up. If you keep both files and read
the old one on another device, the new book follows its position on the next
launch. Nothing is ever deleted, and the old key's files stay as they were.

Relinking can't be undone yet. If you relink the wrong book, its position may be
copied over; read to the right spot and the newest position wins again.

Links merge as a set union through conditional writes. Launch fingerprints `links/`
like markers/metadata. `sessions(for:)` follows links transitively, reads every linked
key's stats, deduplicates sessions and returns them with the requested key. Cycles
are safe. No other device's stats files are copied or written. Locally cached
identities take priority over cached server envelopes for candidates; matches rank
by nonempty file ID, EPUB identifier, then file name, newest progress first within
each level, and key order for ties. Candidate lookup adds no network requests.

`hasSyncedData` includes progress, markers/removals, metadata and sessions, including
cached remote values. Before a complete launch scan or after state-scan errors,
it conservatively returns true. When only unknown stats remain, it lists
`stats/<key>/` for the key and each linked key, recording successful and missing
folders in `knownStatsBooks`. An empty/missing folder permits checking the next key;
any entry is evidence of data, and any other error (including offline) returns true.
Nonempty results stay remembered even without reading the files. Empty results are
reused until the next launch. Local state and links are checked again after each
await, so a concurrent save cannot become a false "no data".

Worst case: one listing per previously unchecked distinct key in the transitive
link set, including the requested key (`1 + linked key count`), and **zero reads or
writes**. It stops on data or error; a known-absent stats root needs no listing.
Launch request counts above are unchanged because these checks are on demand.
Identity registration alone does not count. The App can auto-relink only a unique top file
ID/EPUB match into a verified empty key; otherwise it offers confirmation.

## FAQ

**What happens when a book's file changes?**

A changed file (a re-download with different contents, or a metadata edit in
Calibre) gets a new key. Downloading identical bytes keeps the same key. Liliree
looks for an earlier key with the same Nextcloud file ID, EPUB identifier or file
name. It continues automatically only when there's exactly one strong match (file
ID or EPUB identifier) and the new key has no synced data yet. Otherwise it asks
you, showing the file name and position. After that, the old key's progress, marker
and metadata follow to the new key, and stats from both are combined. Nothing is
deleted.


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
and uses timestamp last write wins. Collection restoration keeps its original timestamp so a newer list from another
device still wins. Local markers, permanent tombstones, metadata, progress and
cached reading sessions are also retained when their files disappear. Unreadable
files preserve local data and surface an error rather than acting as deletions.
Device entries are display data: missing entries can leave the cache; this device
publishes its own missing entry through the heartbeat on the following launch.
