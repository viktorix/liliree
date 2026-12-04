# Status

What's done and what's blocking, per phase and package. Scope and phases are in `SPEC.md` section 5.

**Rules for agents**
- At the end of each task, update the bullets for the packages you own (see `SPEC.md` section 6). Don't edit another agent's bullets.
- `Core` is shared. Whoever changes it updates its bullets.
- Update a phase's **Status** line when the phase changes state. When a phase starts, add a list for each package that has work in it.

---

## Phase 0: Contract

**Status:** Done. Merged in #1, CI green.

### App
- Xcode project (`Liliree.xcodeproj`, bundle ID `com.liliree.reader`) with six local packages.
- CI (`scripts/test-packages.sh`) builds the app and all package tests once, from the `Liliree` scheme and its test plan (`Liliree.xctestplan`), with the app's `Package.resolved`, then tests only the changed packages on an iOS simulator. `main` warms the DerivedData cache with a build-only job on every code merge (~3.5 min cold). PRs restore the key `main` saved and don't save their own. Cache keys include the Xcode version, dependency hash and commit SHA. Tests run on PRs only. A cached PR run takes ~7 min (6.6–8.6 min measured): ~45s build, 1.5–2.5 min simulator boot, 3–4 min test. The simulator boots after the build, because booting it during the build slowed the build to 5–6 min ([#34](https://github.com/viktorix/liliree/pull/34)). Each phase's time shows as a notice in the run summary. History and reasoning: [docs/ci.md](docs/ci.md).
- App icon is empty.
- Set the development team before building for a device.

### Core
- Models, protocols, `CoreMocks`.

### ReaderUI
- Readium 3.11.1 opens the sample EPUB and PDF in tests and in the app.

## Phase 1: Foundation

**Status:** In progress.

### App
- Open from other apps: EPUB/PDF document types in `App/Info.plist`. Files are copied into the library as "On This Device", deduped by book key.
- Settings: library folders, default reading mode.
- Signing: copy `Local.xcconfig.example` to `Local.xcconfig` and set `DEVELOPMENT_TEAM` to build for a device.
- Sign in: the empty library and Settings offer "Sign In". The account (server and login name, no password) is saved in `account.json`. Settings shows the account and "Sign Out", which removes the Keychain item, the library folders, and server books with their downloads. Books on This Device stay.
- The app runs on CloudClient (`NextcloudLoginService`, and `CloudClient` for the signed-in account). The library is rebuilt for the new account when you sign in or out. While signed out, leftover server books are cleared at launch.
- Progress is still saved on this device only, through `MockProgressSyncService`, until SyncEngine lands.
- The Core mocks remain for previews and tests. In DEBUG builds, `-LilireeUseMocks YES` runs the app on them for screenshots and automation.
- To do: sign in, list, download and fetch covers against a live Nextcloud server on a device.

### Core
- `CloudFileService.fetchCover(for:maxPixelSize:)` (#8). The default implementation returns `nil`; `MockCloudFileService` returns sample covers.

### LibraryUI
- Built against Core mocks.
- Library cover grid: sections per library folder + "On This Device", search, pull to refresh, download on open with progress, context menu to remove download / delete local book.
- Covers come from EPUB metadata or the first PDF page after download. Before that, server books load a cover lazily through `fetchCover` as their cell appears (#6). Covers are cached on disk in `RemoteCovers/` (excluded from backup), keyed by file ID (or path) plus etag, so a changed file gets a new cover. "No cover" is cached too. At most 4 fetches run at once; a fetch is cancelled when its cell scrolls off-screen. Offline keeps the placeholder and pauses fetches for 30 seconds.
- Debug launch arguments `-LilireeUseMocks YES -LilireeMockBooks 1500 -LilireeMockLatency 0.3` fill the mock server for checking the grid with a large library.
- Folder picker: E2EE folders shown but not choosable.
- Sign-in sheet (`SignInView`/`SignInModel`): server address, then Login Flow v2 through `CloudLoginService` in `ASWebAuthenticationSession`. The sheet closes itself once the server approves. Closing it early cancels quietly, after 5 seconds' grace for an approval already on its way. Errors are in plain language (offline, no server at that address, timed out). `AccountStore` keeps the signed-in account.
- The library cache is a JSON file (`LibraryUI/LibraryDirectory`), not SwiftData; `SPEC.md` section 3 says so. Easy to swap later.
- To do: check scrolling with a 1,000+ book library and covers on a device against a live server.

### ReaderUI
- Built against Core mocks.
- Paged/scroll via Readium. Center tap toggles controls.
- "Aa" sheet: theme (Auto/Light/Dark), font (System, New York, Georgia, Iowan), text size, line spacing, margins, per-book reading mode stored in `MetadataOverride`.
- Text size is a `Stepper` ("Text Size, 110%"), disabled at 70% and 250%. The two buttons it replaces both fired on one tap in the `Form` and cancelled out ([#20](https://github.com/viktorix/liliree/issues/20)). To do: check on an iPhone that one tap changes the size once. UI automation is off in MobileBuildMCP, so the simulator tap check wasn't run.
- Reopens at last position and saves progress on every page turn through `ProgressSyncService`.
- Follow-up: PDF cut off on the iPhone Duo simulator ([#5](https://github.com/viktorix/liliree/issues/5), low priority).

### CloudClient
- CloudClient implements the Core login and file services with NextcloudKit 7.6.5.
- It stores app passwords in the Keychain, lists WebDAV folders, downloads files, and identifies and rejects E2EE folders.
- App integration and verification against a live Nextcloud server are pending.
- Remote cover fetching ([#6](https://github.com/viktorix/liliree/issues/6)) uses the Core API from #8 and is implemented in #10. CloudClient tries authenticated Nextcloud previews first, then uses bounded WebDAV range reads for EPUBs. LibraryUI integration and live server verification are pending.

## Phase 2: Moon+ import and sync

**Status:** In progress

### Core
- Device identity and backward-compatible progress attribution. Shared `SyncedLibrary` and `SyncedReaderSettings` JSON models, with guards against replacing newer schemas.
- New persisted fields or enum values require a schema version bump. Older app versions refuse to write the newer file until updated.
- Local sync folder and typography configuration, including E2EE validation, and a credential-free QR setup payload.
- Sync lifecycle, cross-device resume prompts, and confirmed import apply contracts. Mocks cover the Settings screens and a sample EPUB with newer local import progress and an iPad further ahead.
- SyncEngine and MoonImport implementation start after the Core PR merges. Moon+ samples are available to the owner outside the repo.

### CloudClient
- Nextcloud app passwords are saved as synchronizable iCloud Keychain items. Existing device-only items still load and can be removed.
- Sync JSON reads and writes are scoped to the device's configured sync folder. Encrypted folders and their descendants are refused.
- Folder checks are cached per CloudClient session. A missing file keeps the cache. A failed folder check for a missing or encrypted folder, or a write into a missing folder, clears it.
- Cross-device setup and device verification are pending.

### SyncEngine
- PR #31 review: local progress/import saves stay durable with newer remote schemas; uploads remain guarded and retry when supported. Offline pulls preserve cached positions. Flush task cleanup runs before completion; README documents background initialization. MobileBuildMCP simulator tests pass.
- PR A: local-first progress actor, atomic per-book cache and durable pending pushes; offline retry, two-second flush coalescing, read-before-write last write wins, resume prompts, and confirmed imports.
- Launch lists progress once and reads only changed files, with persisted etag/modified-date fingerprints. Newer-schema per-book envelopes are readable and protected against writes; dates use UTC ISO 8601 with milliseconds.
- PR B also stops an offline launch before queuing the shared heartbeat, preserving shared state; the offline regression checks both caches.
- PR B is prepared locally on top of A: library device upserts and launch heartbeat, explicit settings saves, whole-list collection replacement, marker tombstones, metadata last write wins, and additive per-device stats. All saves use the durable queue; B will open only after A merges.
- Re-link identity is reserved as null: Core must later supply BookIdentity. CloudFileService has no conditional write API, so simultaneous remote read/write races cannot be transactional. App integration should wait for B.
- MobileBuildMCP simulator build and all 27 tests pass, including two-device shared-state conflicts, tombstones, stats, offline restart, newer-schema guards, timestamp precision, and concurrent saves. Complete launch with three progress books and no markers/metadata: first = 3 lists + 6 reads + 1 heartbeat write; unchanged second = 3 lists + 3 reads + 1 heartbeat write.

## Phase 3: Progress UX

**Status:** Not started.

## Phase 4: Polish

**Status:** Not started.

## Phase 5: Later

**Status:** Not started.
