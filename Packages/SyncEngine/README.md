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
fingerprint, and queue revision live in one atomically replaced JSON record.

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
on every launch. These counts are CloudFileService calls; provider authentication
or folder validation can add transport requests. Open always makes one fresh read.

Uploads read before writing and compare timestamps; equal timestamps keep remote.
`CloudFileService` has no conditional write API, so a simultaneous read/write race
between devices cannot be made transactional. This limitation also applies to the
shared read/modify/write files planned for PR B.

PR A implements progress and imports. The remaining `ProgressSyncService` methods
throw `SyncEngineError.sharedStateNotImplemented` until PR B; wait for PR B before
replacing the App's mock for the entire protocol.
