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
- CI (`scripts/test-packages.sh`) builds the app and all package tests once, from the `Liliree` scheme and its test plan (`Liliree.xctestplan`), with the app's `Package.resolved`, then tests only the changed packages on an iOS simulator. `main` warms the DerivedData cache with a build-only job on every code merge (~3.5 min cold). PRs restore the key `main` saved and don't save their own. Cache keys include the Xcode version, dependency hash and commit SHA. Tests run on PRs only. A cached PR run takes ~7 min (6.6–8.6 min measured): ~45s build, 1.5–2.5 min simulator boot, 3–4 min test. The simulator boots after the build, because booting it during the build slowed the build to 5–6 min ([#34](https://github.com/viktorix/liliree/pull/34)). Each phase's time shows as a notice in the run summary. The test step writes a result bundle under DerivedData; when it fails, a "Failing tests" group lists each failing test with its file, line and assertion message (`xcresulttool get test-results tests`), since `-quiet` hides them. History and reasoning: [docs/ci.md](docs/ci.md).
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
- The Core mocks remain for previews and tests. In DEBUG builds, `-LilireeUseMocks YES` runs the app on `MockCloudFileService` for screenshots and automation, with the real SyncEngine (see phase 2).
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
- Launch pull contract: `LaunchPullStatus`, `SharedSyncFile` and `RemoteFileState`; `ProgressSyncService` defaults return `.notRun` / `.unknown` so existing conformers compile. Only `.completed` establishes a current cache; other outcomes and `.unknown` cannot settle absence. CoreMocks supports independently configured status and per-file states. MobileBuildMCP simulator build and all 50 Core tests pass, including three new default/mock tests. Engine implementation and App adoption remain for the next two PRs.
- Device identity and backward-compatible progress attribution. Shared `SyncedLibrary` and `SyncedReaderSettings` JSON models, with guards against replacing newer schemas.
- New persisted fields or enum values require a schema version bump from the first TestFlight build onward. Before that first build, additive fields retain schema 1 because no app has shipped.
- Sync safety contracts: versioned reads and conditional writes fail closed on unsupported providers; mock etags enforce conditions and support a racing-writer hook. Library/settings have optional save timestamps and nil-oldest comparisons.
- Validation: MobileBuildMCP app simulator build and all 179 package tests pass, including eight Core sync safety tests.
- Book identity registration, ranked re-link candidates (including registered file names) and copy-forward re-link contracts cover progress, marker removals, metadata and additive sessions. Automatic relinking requires a unique top file ID/EPUB match and an empty destination verified by `hasSyncedData`; otherwise the App offers each candidate or none. CoreMocks covers all data kinds and supplies unique-match and ambiguous two-EPUB-match previews. Production storage protection and durable re-linking remain follow-up work after this Core PR merges.
- Local sync folder and typography configuration, including E2EE validation, and a credential-free QR setup payload.
- Device setup can ask `CloudLoginService.restoreSignIn` to validate an existing app password. The default returns `nil` for Login Flow v2 fallback. `MockCloudLoginService` records requests and can return an account, return `nil`, or report offline. The simulator build and all 56 Core tests passed. CloudClient implementation and UI integration follow after this Core PR merges.
- Sync lifecycle, cross-device resume prompts, and confirmed import apply contracts. Mocks cover the Settings screens and a sample EPUB with newer local import progress and an iPad further ahead.
- SyncEngine and MoonImport implementation start after the Core PR merges. Moon+ samples are available to the owner outside the repo.

### App
- Runs SyncEngine (PR 1: engine and reading position). `MockProgressSyncService` is left for previews and unit tests only.
- One engine per signed-in account, sync folder and device, created off the main thread. While signed out, a signed-out engine (storage that is always offline) keeps saves on this device.
- Lifecycle: `pullOnLaunch` when an engine starts; `flush` when a book closes and when the scene goes inactive or to the background, inside a background task.
- Sign out uploads pending changes before the app password is removed.
- If revocation fails, Settings → Account shows which server to visit to remove this device's app password under Settings → Security. Checked with `-LilireeUseMocks YES -LilireeMockSignedIn YES -LilireeMockRevokeFails YES` on the iPhone simulator: the notice appears after sign-out, survives relaunch, and disappears when dismissed. Omit `-LilireeMockSignedIn YES` on relaunch to stay signed out.
- Settings shows sync problems as a footer under Account: "Sync isn't available: …", "Update Liliree to keep syncing.", or the last failed sync. Offline shows nothing. No alerts.
- Debug: `-LilireeUseMocks YES` runs SyncEngine over `MockCloudFileService`, with stores under `tmp/LilireeMockSync/`. Add `-LilireeMockSignedIn YES` to sign in to the mock server.
- Checked in the simulator with mocks: a page turn saves, going to the background uploads, and a relaunch reopens at the saved page without saving again.
- Shared settings (PR 2): after each launch pull the synced library folder list is applied, and Settings has a Sync section with "Sync Typography" and "Sync Folder". `App/SyncSettings.swift` is new (synchronized group, no project change).
- Checked in the simulator with mocks: turning on Sync Typography, choosing a sync folder (top level and encrypted folders blocked, confirmation shown, new store created, toggle kept), and a library folder edit reaching the engine.
- Re-linking (PR 3): every book opening, from the library or from another app, goes through `RelinkCoordinator.prepareToOpen`. The question is a sheet over the library, before the reader opens. Identities are registered after each engine start and launch pull. Debug: `-LilireeMockRelink YES` adds earlier copies of both samples with positions.
- Checked in the simulator with mocks: a first download of the sample PDF asked "Continue from 60% (A Small Sample PDF.pdf)" before opening; choosing it opened on page 2 and recorded the link. A re-download of identical bytes asked nothing.
- Launch pull retry (#49): a launch pull that didn't complete is retried when the app comes back to the foreground (not at launch), when the network comes back (`NetworkWatcher`, `NWPathMonitor`), and once when turning on Sync Typography with an unknown server state. A completed retry runs the same after-pull steps through `accountPulls`. Checked in the simulator with mocks: turning Sync Typography off and on still works.
- Local sync issues (#47): Settings → Sync shows "Some sync data couldn't be saved on this iPhone." when the account engine's last pull has `localIssuePaths`. Its detail view lists the affected books by title, or "Book data" / "Sync settings", with Try Again. There are no badges or alerts, and nothing in the library or reader. Debug: `-LilireeMockLocalIssues YES` (with `-LilireeImportSample epub` once, so the sample has its key). Checked in the simulator with mocks: the row, the detail view, and Try Again clearing them.
- Moon+ import: Settings → Library → "Import from Moon+ Reader", signed in only, in all builds, on the real `MoonProgressImporter`. The importer is made each time the screen opens, from the signed-in account's general storage (paths from the WebDAV root, not the sync folder) and the account's sync service. Debug: `-LilireeMockMoon YES` (with `-LilireeUseMocks YES`) adds `/Apps/Books/.Moon+` to the mock server with positions for both samples (EPUB 42%, PDF page 2), a cache-only position for a book with no file (MoonImport #69 leaves it out of the preview), and an empty `Backup` folder. `-LilireeMoonImportDemo server|downloading|nothing` shows the import screen with invented books instead of the app, for screenshots.
- Checked in the simulator with `-LilireeUseMocks YES -LilireeMockSignedIn YES -LilireeMockMoon YES` and both samples downloaded: the folder is found with both samples in "Ready to import" and one book in "Not in your library"; Import shows 2 imported; the PDF opens on page 2 and the EPUB past its start; opening the screen again lists both samples in "Already read in Liliree", unselected.
- Checked again with the server-books screen (before MoonImport #69): both samples in "Ready to import" under "Choose the books to import, then tap Import." and "Couldn't use a Moon+ backup. Using recent positions only."; Import shows 2 imported. Download All against the real `LibraryStore` wasn't run in the simulator, because the samples there already have keys; model tests cover it with fakes.
- Settings → Account → Set Up Another Device shows a QR code while signed in. Camera opens the `liliree://setup` link. Scan Setup Code in the empty library and sign-in sheet opens the in-app scanner. After sign-in, the existing launch pull restores the library and progress.
- Debug: `-LilireeUseMocks YES -LilireeMockRestore YES` restores `reader` at `https://cloud.example` from a setup code. Add `-LilireeMockRestoreDelay 24` to keep the Connecting screen visible for a screenshot. On a signed-out iPhone 17e simulator, opening the link signed in via the mock restore and started the first engine in `/Reading/.liliree` with typography sync off. Settings showed the same folder and a readable QR code. The simulator showed the manual-entry fallback when scanning was unavailable.
- Checked on the iPhone 17e simulator with mocks. A different-folder link replaced the already-set-up message with the folder question. A link for a different login on the same server then replaced that question with a sign-out prompt naming both logins.
- Next: Viktor's two-device test (iPhone → iPad) with the QR code, including scanning on the iPad, restoring the library and checking that reading progress follows between devices.

### LibraryUI
- `DeviceSetupLink` encodes the credential-free setup payload as a versioned URL. `DeviceSetupModel` handles the account and folder confirmations, Keychain restore through `CloudLoginService`, and automatic Login Flow v2 with the server prefilled when restore returns no account. It saves the setup configuration before publishing the account, with typography sync off. A different login name uses the default folder. Account checks normalize Nextcloud server addresses and compare login names exactly. Sign-out confirmation identifies both accounts by login name and server. Tests cover link validation, both sign-in paths, restore failures, confirmations, and first-engine configuration.
- `AccountStore` saves only the server host in `failed-revocation.json` beside `account.json` when sign-out revocation throws, including cancellation. The notice survives sign-in and relaunch. Another failed revocation replaces it, and Dismiss deletes it. Account changes during device setup use the same path. Tests cover those cases and the library and sync transition before revocation.
- `DeviceSetupRouter` accepts a fresh link while setup is idle, showing a result, or asking for confirmation. During restore, sign-out, a folder change, or Login Flow, it drops the link. Tests also cover routing after a re-link question and returning from the scanner.
- `SyncController` owns the engines and switches them when the account changes, flushing the old one first. `SyncServiceProxy` is what screens use; calls wait while an engine starts.
- Device ID: a UUID in the Keychain (`AfterFirstUnlockThisDeviceOnly`, not synchronizable), so a backup restored onto another iPhone doesn't bring it. It's read lazily: when iOS launches the app before the first unlock after a restart, sync waits (saves wait too) and starts when protected data becomes available or the app becomes active. Only a real Keychain error shows "Sync isn't available" in Settings, and it's retried at the next activation. No stand-in ID is ever used.
- Local stores: `Application Support/Sync/<account hash>/<folder hash>/<deviceID>/` and `Sync/local/<deviceID>/` when signed out. Hashes are SHA-256 hex; no server address, login name or folder name appears in a path. `Sync/` is excluded from backup. The per-account sync configuration is `Sync/<account hash>/configuration.json` (default `/.liliree`, typography sync off).
- Signing in copies positions, markers, metadata and sessions saved while signed out into the account, with their original timestamps, only if newer. A record per account stops a marker removed elsewhere from coming back. Signing out gives books on This Device the account's newer state.
- Library folders: the first sync on a device (per account and sync folder, `Sync/<account hash>/<folder hash>/folder-sync.json`; an earlier per-account flag migrates to the configured folder) merges its folders with the synced list and saves the union, or publishes its list when the server is known to have none; an unknown server state waits. After joining, `library()` wins, including removals (`LibraryStore.applySyncedFolders`, never saved back). User edits save `SyncedLibrary` through `onFoldersEdited`.
- Server state comes from the engine (Core #45, SyncEngine #46): "is the cache current" is the account engine's `lastLaunchPull().outcome == .completed`, and "is `library.json` / `settings.json` there" is `remoteState(ofSharedFile:)` (`.absent` counts only with a completed pull). The App no longer lists the sync folder for these. `serverHasFile` and the before-and-after reachability check are gone. `SyncServiceProxy` forwards both calls and answers `.notRun` / `.unknown` at once while no engine runs.
- Sync and library folders (`FolderOverlap`, by path component): a library folder can't be the sync folder or inside it; one that contains it is fine, including Home `/` with `/.liliree`, because the scan skips the sync folder by path. Both pickers, `addFolder` and `validateSyncFolder` apply this. A synced folder that is this device's sync folder or inside it is skipped with a Settings status line.
- Known gap: a library folder that is the sync folder or inside it, set up before this rule (for example `/Books` as both), is kept on that device. Settings shows "The library folder /Books is your sync folder or inside it. Choose a different sync folder, or remove that library folder."
- Sync folder: `SyncController.changeSyncFolder` validates (not `/`, not end-to-end encrypted), flushes the old engine, then starts a new engine and store for the new folder. Nothing is copied between folders. If the new engine can't start, sync stays on the old folder. `FolderPicker` has a sync purpose.
- Typography toggle stored in the account's `configuration.json` (per device, off by default).
- Re-linking: `LibraryStore.onNewKey` reports a book's new key (first download, changed file, import). `RelinkCoordinator` registers identities and continues automatically only for a unique file ID/EPUB match into a key with no synced data. Otherwise it asks before the book opens ("Continue from 42% (Earlier edition.epub)" rows and "Start Fresh"). Errors ask. Unanswered checks are kept per account and sync folder (`Sync/<account hash>/<folder hash>/relink-pending.json`, or the signed-out store's own list), so the question comes back at the next open. "No candidates" settles only once the account engine's `lastLaunchPull()` is `.completed` (`SyncController.isCacheCurrent()`). Before that, opening waits up to 3 seconds, then opens without asking, and pending keys are checked again after the next pull. A failed relink keeps the question with "Couldn't continue from that copy. Try again, or start fresh." Signed out, it runs against the signed-out engine, whose local results are final.
- Launch pull retry (`SyncController`): only the account's engine retries, and only when its `lastLaunchPull()` isn't `.completed`. It never retries signed out or with a stand-in engine. One retry is in flight at a time, and later requests join it. Automatic retries (`sceneBecameActive`, `networkBecameAvailable`) run at most once every 30 seconds. `retryLaunchPull(waitingUpTo:)` (Sync Typography, 3 seconds) isn't limited. Its wait races the retry against the limit (no polling) and returns when either ends; cancelling the caller ends the wait at once. The retry itself always carries on. Its tests don't assert on wall-clock time (a loaded CI simulator failed a 2-second bound on #67); they use `.timeLimit` instead. A retry counts as a launch pull (`accountPulls`) only if it completed on the engine that's still the account's. Errors go to the status line, never an alert. `SyncServiceProxy` forwards `retryLaunchPull()`, doing nothing while no engine runs.
- Local sync issues: `SyncController.localIssuePaths` is updated after each launch pull and retry of the account's engine, whatever the outcome, and cleared when the account or sync folder changes. `retryLocalIssues()` (Try Again) retries even after a completed pull. `LocalSyncIssues.items` maps paths to plain words; `LocalSyncIssuesView` shows them. `NetworkWatcher.start()` does nothing after the first call.
- Moon+ import (`MoonImportView`, `MoonImportModel`): takes an importer factory (or an importer), `LibraryStore` and `any ProgressSyncService`. The model calls the factory once, on first use (`start()`, `choose(folder:)` or `apply()`), so each visit builds one importer and a model SwiftUI rebuilds and drops builds none. One pushed screen: the Moon+ folder (found, or "Choose Folder…"), then sections "Ready to import" (selected), "Already read in Liliree" (not selected; choosing one sends `overwriteNewerLocal` and asks "Replace your Liliree position in N books?"), "Download to import" (no key, can't be selected; "Download All (N)") and "On your server, not in your library". "Import (N)" applies once; the results show imported, skipped and failed counts and each failure's message. Errors show with Try Again and keep a preview on screen; leaving the screen cancels a load. After an Import that applied at least one book, the model calls `flush()` once without waiting for it (errors ignored: the queue is durable and retried).
- Moon+ server books: "On your server, not in your library" lists `preview.unmatched` (file name, "Moon+ 42%", not selectable), then one "Add “/Apps/Books” to Library" button per distinct parent folder of `serverPath` (`serverFolders`: sorted, without library folders or folders inside one). A tap checks `canAddFolder` (its reason shows in the section), then adds the folder, waits for its books to be listed (and lists again if a refresh was already running) and reloads the preview. "Download All (N)" downloads "Download to import" books through `prepareForReading`, 3 at a time, with each row's progress from `downloadProgress`, a failure on its row, and one reload at the end. The library has no cellular rule to follow. `reload()` keeps the choice for rows that were selectable before; new ones get the default. Import is disabled while a folder is added, downloads run or a preview loads. The model takes its library operations as `MoonImportModel.Library` (`LibraryStore` in the app, fakes in tests).
- Texts: the unreadable notice ("N Moon+ positions couldn't be read." with Try Again) comes first; the source line ("From your Moon+ backup of Dec 3, 2026. …" or "Couldn't use a Moon+ backup. Using recent positions only.") is under the folder row; then one intro line: "Choose the books to import, then tap Import.", "Your Moon+ books aren't in your Liliree library yet. Add their folder below." or "No Moon+ reading positions match books on your server." Texts with a count are built as attributed strings, so "^[N books](inflect: true)" reads "1 book" or "2 books", never the markup (the replace confirmation used to show it raw). 31 model tests.
- `FolderPicker` has a `.sourceFolder` purpose that lists Moon+'s hidden `.Moon+` folder (exact name, any case). Other hidden folders stay hidden, and the library and sync pickers are unchanged.
- If the account's engine can't start, saves go to the signed-out store and Settings says sync isn't available; the next launch tries again and copies them forward.

### ReaderUI
- `ReaderView` takes a device provider that waits until the device ID is known; saved positions carry its ID and name, timestamped at the page turn. Saves run in order.
- Open: `pullOnOpen` first (waits at most 3 seconds, then opens from this device and can still offer a late result), then the saved position (at most 1 more second while sync is starting; a late position is moved to, or offered if the reader already turned the page). The metadata read is bounded the same way. Percent-only positions are resolved with Readium. So is a locator whose `href` isn't in the publication's reading order (or that Readium can't read), by its total progression when it has one in 0...1; imported `href`s may not match. If that fails the book opens at the start.
- Imported positions (tests build them by hand; ReaderUI doesn't depend on MoonImport): the importer's PDF href `publication.pdf` is in Readium's reading order for the sample PDF, so a page locator opens on its page directly, not through the fallback. A percent-only EPUB position resolves within 0.05 of its total progression.
- "You're on page 212 on iPad. Go there?" (or "at 42%" without a page) appears at the bottom after the book opens. Go There moves, then saves that position as this device's, newest. Stay, or turning the page, saves nothing extra.
- The opening position is never saved again by itself, so opening a book and leaving can't replace a newer position from another device. Only a page turn saves.
- Typography sync (`TypographySync`): off, `settings.json` is neither read nor written. On, synced settings are applied after each launch pull and user changes are saved (`ReaderSettings.onUserChange`; `applySynced` doesn't report back). Turning it on asks "Use your synced reading settings, or keep this device's?" when the server's differ. If the server state is unknown, it retries the launch pull once (`retryPull`) and stays off if the state is still unknown.
- Known gap: a stop marker removed while signed out isn't carried to the account at sign-in, because `ProgressSyncService` can't tell "removed" from "no marker", so the account's marker can come back. There's no marker screen yet (phase 3). When it starts, Core needs a way to read a removal, such as `markerRemovedAt(for:)`.

### CloudClient
- Nextcloud app passwords are saved as synchronizable iCloud Keychain items. Existing device-only items still load and can be removed.
- Sync JSON reads and writes are scoped to the device's configured sync folder. Encrypted folders and their descendants are refused.
- Folder checks are cached per CloudClient session. A missing file keeps the cache. A failed folder check for a missing or encrypted folder, or a write into a missing folder, clears it.
- Versioned JSON reads request `Accept-Encoding: identity` and return a strong, unmodified `ETag` or `OC-ETag` in that order. Reads return nil when both headers lack a usable tag. Conditional PUTs use NextcloudKit 7.7.0 `uploadAsync` with `NKRequestOptions(customHeader:)` for `If-Match` and `If-None-Match: *`, and return the raw `ETag` or `OC-ETag`.
- HTTP 412 throws `preconditionFailed` and keeps folder checks cached. Missing parents invalidate checks; `.always` and `.ifAbsent` recreate and retry once, while `.ifMatch` fails without recreation.
- The opt-in live suite from PR #55 now also checks that a GET ETag works in a conditional PUT and that versioned reads return a strong ETag without a compression suffix, or nil. All 37 CloudClient unit tests passed on macOS and on the iOS simulator. The expanded suite passed against a live Nextcloud server. See [docs/live-checks.md](docs/live-checks.md).
- CloudClient restores a Nextcloud sign-in with one authenticated profile request when a stored app password is available. HTTP 401 and 403 fall back to Login Flow v2 and preserve the synced Keychain item. All 45 CloudClient unit tests passed on the iOS simulator, including tests that verify TLS failures and HTTP 200 responses with no user ID throw after one request and preserve the stored item. The opt-in live restore check and cross-device verification are pending.

### SyncEngine
- PR #52 fills the sync appendix test gaps, including partial offline launches, queue behavior, timestamp ties and quarantine. The simulator build and all 125 SyncEngine tests passed.
- Draft PR #54 adds on-demand launch pull retry and reports local cache and re-link failures separately from server completion. It depends on Core PR #53. The simulator build and all 165 Core and SyncEngine tests passed on the stack. App retry adoption follows Core and SyncEngine review.
- Launch pull status implements Core #45: each engine starts `.notRun`; all launch listings/reads, heartbeat/throttle, quarantine refills and link reconciliation contribute to `.completed` / `.offline` / `.incomplete`, with any offline error taking precedence and `finishedAt` set on return. Shared file states publish only completed root listings; successful writes report `.present`, in-flight/failed uploads report `.unknown`, and concurrent writes cannot be overwritten by an earlier listing. All status stays in memory. README documents the contract. MobileBuildMCP simulator build and all 109 SyncEngine tests pass, including 11 new launch status tests with failures at all 16 launch operations, restart/throttle, per-file write and concurrency coverage. The App consumes the original status contract for folder sync and re-linking.
- PR A merged in #31: durable local-first progress, offline pulls/flushes, schema-guarded uploads, resume prompts and confirmed imports.
- PR B: per-device launch heartbeats, explicit settings saves, whole-list collections, marker tombstones, metadata last write wins and additive per-device stats.
- All shared saves persist and queue despite newer remote schemas; upload guards retain pending work. Collections advance the list save timestamp by at least one millisecond so deletions sync.
- Local marker, metadata and stats caches use atomic per-book files, eagerly loaded at init. shared.json holds only library, settings, collections, cached/legacy devices, lastSeen and fingerprints. App should initialize off the main thread.
- Versioned reads and conditional writes now cover progress, marker/removal, metadata, collections, library/settings, device heartbeats, stats and links. Three failed conditional attempts retain queued work and report the conflict; unsupported conditions never fall back. Successful write etags persist as fingerprints; missing-etag existing-file writes are recorded in `shared.json`.
- Library/settings saves stamp `updatedAt` at least one millisecond past the previous value. Uploads and launch pulls use nil-oldest last write wins. Restore-only libraries use `ifAbsent` and adopt files that appeared; settings still queue only on explicit App saves.
- Registered identities persist in `identities/<key>.json` and fill written per-book envelopes. Cached local/server identities supply ranked file ID, EPUB and file name candidates without extra listings. `hasSyncedData` includes all data kinds, conservatively treats incomplete scans/errors as occupied, and lists unknown stats folders on demand for the requested key and its linked history. Empty and nonempty results are cached per launch; worst case is one listing per unchecked distinct key, with no reads/writes.
- Durable copy-forward relinking persists the link intent before any copies, then reconciles newer progress, marker/removal and metadata with original timestamps. Reconciliation runs synchronously at init, after relink, and after launch pulls, so interrupted and remotely learned links complete without another App call. Original files remain intact. `links/<newKey>.json` merges previous keys as a set union through conditional writes; launch fingerprints links, and sessions follow links transitively without writing foreign device stats. Repeated relinking is a no-op.
- Unreadable progress, markers, metadata, stats, identities, links and `shared.json` move unchanged to `quarantine/<kind>/<key>.<UTC timestamp>.json` (`root/shared` for shared state), using one move. The affected entry starts empty/writable; cleared fingerprints force server refill. Quarantined stats refill/merge during launch and identities recover from envelopes. Quarantine diagnostics survive restart by listing the folder; the book remains uncertain until its launch pull succeeds. Only a failed move blocks its original path and retries on launch; other books keep saving. Per-link reconciliation isolation remains, and invalid remote links retry without advancing fingerprints. README documents ongoing links, quarantine recovery and the lack of relink undo.
- MobileBuildMCP app simulator build and all 98 SyncEngine tests pass (#39). Coverage includes absent/existing-file races, retry exhaustion, unsupported conditions, restore races, saved etags, nil-oldest timestamps, relinking/restarts/second devices, same-device stats/heartbeat conflicts, crash recovery after link/progress, remote-link reconciliation, idempotence, and on-demand/offline stats checks. Failed heartbeats persist across restart and retry on launch/flush.
- Missing root files preserve local values: library/collections queue restoration with unchanged list timestamps; settings upload only on explicit saves. Missing per-book files retain local data; permanent marker tombstones remain forever.
- With 3 progress books, 1 marker, 1 metadata override, all root files and 1 link: first launch = 6 lists + 10 reads + 1 heartbeat write; unchanged second within 24h = 6 lists + 0 reads + 0 writes. Stats remain on demand.

### MoonImport
- `MoonProgressImporter` links positions in the newest Moon+ backup to catalog rows, matches by server path first, and verifies files before listing them as outside the library. Newer cache positions overlay the backup. The preview reports its backup date and cache files still unreadable after a retry. Backup positions have no per-book date, so replacing existing progress requires confirmation.
- PDF imports use a Readium page locator. EPUB imports use total progression. The private smoke run resolved one of two sample EPUBs at the selected offset and confirmed neither against all recorded excerpts, so chapter and offset mapping is disabled.
- Backup catalogs and annotations can be parsed. App integration and an annotation import contract are pending.

## Phase 3: Progress UX

**Status:** Not started.

## Phase 4: Polish

**Status:** Not started.

## Phase 5: Later

**Status:** Not started.
