# How Liliree sync works

This describes the merged SyncEngine implementation, including conditional writes,
re-linking and local quarantine, as merged in [#39](https://github.com/viktorix/liliree/pull/39).
Since [#42](https://github.com/viktorix/liliree/pull/42), the App runs SyncEngine for reading
positions and per-book metadata: the launch, open, page-turn and flush calls, the "Go there?"
prompt and percent-only positions. [#43](https://github.com/viktorix/liliree/pull/43) added
the library folder list, typography sync and the sync folder choice in Settings. Phase 2's
third PR adds re-linking. QR setup and the Moon+ import screens come later. Where a section describes one of these, it is the integration contract, not a
connected screen. See [integration details](../Packages/SyncEngine/README.md).

---

## 1. Summary

- Liliree syncs your reading state between devices through small JSON files in a folder on your own storage (Nextcloud today, through WebDAV).
- **Local-first:** every change saves on your device right away, with no network. The server catches up later.
- **Data safety first:** when a trade-off is needed, Liliree keeps data over saving requests or storage.
- **Syncs:** reading progress, stop markers, metadata edits, reading stats, collections, the library folder list, the device list, book links, and reader settings (only with "Sync typography" on).
- Book files stay in your library folders; sync never edits them.
- **Never in the sync folder:** your password or any credential, book files, and per-device choices.

---

## 2. Where your data lives

### The sync folder

- Default: `/.liliree` at the root of your storage, for example on `https://cloud.example.com`. JSON is a plain text format for structured data.
- Each device can choose a different folder in Settings → Sync Folder. The choice belongs on the device, because the app needs it before it can read the sync folder. Rules for the sync folder:
  - not the top level (`/`)
  - not end-to-end encrypted, or inside such a folder (checked with `validateFolder` before it's used)
  - not a library folder, and not containing one ("Choose a folder that isn't a library folder and doesn't contain one.")
  - Inside a library folder is allowed, and so is a library folder that contains the sync folder, such as Home (`/`) with the default `/.liliree`. The library scan skips the sync folder by path, not only because the default one is hidden, so it never walks into the sync data.
  - The matching rule for library folders: not the sync folder, and not inside it ("Choose a folder that isn't your sync folder or inside it."). Books never sit among the sync data (`progress/`, `stats/`, …), where desktop clients syncing that folder would carry both.
  - Paths are compared by component, so `/Books2` isn't inside `/Books`.
  - A library folder that is the sync folder or inside it, set up before these rules, is kept, and Settings says so: "The library folder <path> is your sync folder or inside it. Choose a different sync folder, or remove that library folder."
- Changing it asks first ("Sync will use a different folder. Your data in the old folder stays there."). The current engine uploads what's pending, then a new engine with its own local store starts for the new folder. Nothing is copied between folders. If the new engine can't start, sync stays on the old folder.
- It can't be the storage root (`/`): sync data belongs in its own folder. It can't be an end-to-end encrypted folder, or inside one, because CloudClient does not support decrypting those folders.
- CloudClient restricts sync JSON reads and writes to this folder. Book downloads and library listings use your library folders separately.

### Files on the server

A book key is a SHA-256 hash, a fingerprint computed from the book's bytes. A locator describes a reading position inside that book. A
device ID identifies the installation that wrote a position or session. A heartbeat
is a device's occasional update to its name and last-seen time.

An etag is a version tag the server gives a file. Liliree uses it to detect changes
and protect uploads. A schema version is a number describing a JSON file's format.
A tombstone is a saved removal record: keeping it lets offline devices learn that
something was removed.

| Path | Holds | Written by |
|---|---|---|
| `library.json` | Library folder list and when it was saved (`devices` is empty on new writes; older files may contain legacy device entries) | Any device, when you change folders |
| `settings.json` | Reader settings (font, size, line spacing, margins, theme, default reading mode) and when they were saved | Devices with "Sync typography" on, when you change a setting |
| `collections.json` | All collections and their books, plus when the list was saved | Any device, when you change collections |
| `devices/<deviceID>.json` | One device's ID, name and last-seen time | Only that device |
| `progress/<bookKey>.json` | Reading position for one book | Any device |
| `markers/<bookKey>.json` | Stop marker for one book, or a record that it was removed (tombstone) | Any device |
| `metadata/<bookKey>.json` | Your edits to a book's title, author or similar | Any device |
| `links/<bookKey>.json` | Earlier keys this book continues from (see section 7) | Any device |
| `stats/<bookKey>/<deviceID>.json` | Reading sessions for one book on one device | Only that device |

- Per-book files (progress, markers, metadata, links, stats) and `collections.json` use an envelope, an outer JSON object with `schemaVersion`, `identity` and `value`. Collections have no book identity; their identity is null.
- `identity` records the book's Nextcloud file ID, EPUB identifier and file name, so a book whose file changes can be found again. It is null when no registered or cached identity is available, including older files; later per-book writes fill it when known.
- `library.json` and `settings.json` carry `schemaVersion` at the top level.
- Dates use ISO 8601, a standard date notation, in UTC (the common time reference) with milliseconds, for example `2026-12-01T12:34:56.125Z`.

### Files on each device

The App gives the engine a folder in Application Support, separate for each account, sync folder and device. The engine checks folder and device scope; the App isolates accounts.

| App path | Holds |
|---|---|
| `Application Support/Sync/<account hash>/<folder hash>/<device ID>/` | The engine's local store for a signed-in account (the table below) |
| `Application Support/Sync/<account hash>/configuration.json` | This device's sync folder and typography toggle for the account |
| `Application Support/Sync/local/<device ID>/` | The local-only store used while signed out |

- `<account hash>` is the SHA-256 hex of the provider, server address and login name; `<folder hash>` is the SHA-256 hex of the sync folder path. No server address, login name or folder name appears in a path.
- `Application Support/Sync/` is excluded from backup. The server holds the synced data, and the device ID in the path means a store restored onto another device is never used.
- The App creates one engine per account, sync folder and device, off the main thread, and flushes the old engine before it switches.

Inside each store:

| Path | Holds |
|---|---|
| `scope.json` | Which sync folder and device this local store belongs to; a mismatch is refused |
| `shared.json` | Library, settings, collections, the cached device list, change tracking for server files, a failed heartbeat waiting to retry, paths written without etag protection |
| `progress/<bookKey>.json` | Local position, last known server position, change tracking, and whether an upload is pending |
| `markers/<bookKey>.json` | Local marker or tombstone, and whether an upload is pending |
| `metadata/<bookKey>.json` | Local metadata edit, and whether an upload is pending |
| `identities/<bookKey>.json` | The book's identity, as the app registered it |
| `links/<bookKey>.json` | Earlier keys this book continues from, and whether an upload is pending |
| `stats/<bookKey>.json` | Cached sessions for that book from all devices |
| `quarantine/...` | Local files that couldn't be read, moved aside unchanged (section 9) |

- Each cache file is replaced atomically: a single replacement leaves the old or new complete file, rather than a half-written JSON file. This does not make changes across several files one transaction.
- Per-book files keep each change small: ending a reading session rewrites only that book's stats file.
- All per-book caches load when the engine starts; the App should create it off the main thread.

---

## 3. What syncs, and what stays on the device

| Data | Syncs? | Notes |
|---|---|---|
| Reading position | Yes | Per book |
| Stop marker | Yes | Per book; removals sync as tombstones |
| Metadata edits | Yes | Per book |
| Reading stats | Yes | Each device writes only its own sessions; totals add up across devices |
| Collections | Yes | The whole list syncs as one file |
| Library folder list | Yes | |
| Device list | Yes | Each device writes only its own entry |
| Book links | Yes | So every device knows a changed file continues an earlier one |
| Reader settings | Only with "Sync typography" on | The toggle is per device and off by default |
| Sync folder choice | No | Per device |
| "Sync typography" toggle | No | Per device |
| Device ID | No | A UUID the App generates once and keeps in the Keychain on this device only (readable after the first unlock, never synchronized), so it is never synced or restored to another device. Copies of the ID do appear in synced progress, sessions and device files |
| Downloaded books | No | Books stay in your library folders; the app downloads them on open |
| Account and app password | No | The account is stored locally. Each device gets its own app password through Login Flow v2 and keeps it in the Keychain on that device only. Signing out revokes that password on Nextcloud and removes it locally. |

**New-device setup:** Core defines a QR handoff payload with the provider, server URL (HTTPS only), login name, sync folder path and format version. It contains no app password or login token. The QR screens are not connected yet. A new device uses Login Flow v2 with the server prefilled. Reinstalling on the same device can restore sign-in if its Keychain item is still available.

---

## 4. When sync happens

| Moment | What happens | Network? |
|---|---|---|
| Every page turn | Position saved on the device and marked for upload | No |
| App launch | `pullOnLaunch`: fetch what changed on the server | Yes |
| Opening a book | `pullOnOpen`: one fresh read of that book's position | Yes |
| Pause, background, close | `flush`: upload everything marked | Yes |

### Launch

```mermaid
flowchart TD
    A[App calls pullOnLaunch] --> B[Retry unreadable local files]
    B --> C[List progress and read changed files]
    C --> D[Seed positions missing locally; cache others]
    D --> E[List root and refresh changed shared files]
    E --> F[Write heartbeat if due]
    F --> G[List devices, markers, metadata and links; read changes]
    G --> H[Refill quarantined data when needed]
    H --> I[Reconcile book links, including offline cached links]
```

The diagram shows a successful pull. A network failure can leave earlier successful
reads in the cache; it does not roll the entire launch back.

1. List `progress/`. Read only files whose etag changed since last time, falling back to modified date only when no usable etag is available. If the server gives neither, read every file, every launch.
2. For a book with no position on this device, take the server's position. This is how a new device restores your progress.
3. For a book that already has a local position, keep it, and remember the server's copy for the "Go there?" prompt.
4. List the sync folder root, and read `library.json`, `settings.json` and `collections.json` only if they changed.
5. Write this device's `devices/<deviceID>.json` if it's missing, more than 24 hours old, or the device name changed. A failed heartbeat stays queued across restarts and retries on launch or flush. Otherwise the heartbeat writes nothing.
6. List `devices/`, `markers/`, `metadata/` and `links/`, and read only changed files.
7. Finish any book links (section 7).
8. Offline: return without an offline error, keep cached data and queued work, and still finish book links from what's on the device.

After the launch refresh, `lastLaunchPull()` reports the server outcome and a
finish time. A pull with a server or remote-data error is `.incomplete`. Any
offline error takes precedence. `.completed` means the server checks finished,
and `localIssuePaths` separately lists active cache, link and copy failures by
path inside the local sync store. Quarantine archives remain available through
the engine's local diagnostics.

Call `retryLaunchPull()` on the current engine to refresh after a failed pull or
an unknown shared-file state. Concurrent launch refreshes await the same work.
A launch refresh waits for active book-open pulls, and book-open pulls that
arrive during a launch refresh wait for it to finish. A failed retry preserves
earlier successful reads. The App should read the new outcome before applying
shared state or settling a pending re-link check.

#### When the App retries

A launch pull that wasn't `.completed` (offline, incomplete, or not run yet) would
otherwise keep the App cautious until the next launch. The App calls
`retryLaunchPull()` on the account's engine when its last pull isn't `.completed`:

- **Back in the foreground.** Not at launch, which already pulls.
- **When the network comes back.** The path turns satisfied after it wasn't. Repeated
  satisfied updates don't count.
- **When you turn on Sync Typography** and the server state is `.unknown`. The App
  waits up to 3 seconds, as opening a book does, then checks again.

Limits:

- It never retries signed out, or with the signed-out engine standing in for an
  account whose engine couldn't start.
- Only one retry from the App runs at a time. Later requests join it.
- Automatic retries (foreground or network) run at most once every 30 seconds. The
  Sync Typography retry doesn't count toward that limit.
- Errors go to the Settings status line, as the launch pull's do. A retry never shows
  an alert.

A retry that ends `.completed` on the engine that's still the account's engine runs
the same steps as the launch pull, through the same code. Those steps are the folder
list, typography and pending re-link checks. If the sync folder or account changed
while it ran, its result applies nothing, because the new engine has its own pull.
A retry that doesn't complete settles nothing and publishes nothing.

#### Local sync issues in Settings

When the account engine's last launch pull or retry lists `localIssuePaths`, Settings →
Sync shows one row: "Some sync data couldn't be saved on this iPhone." Nothing appears
in the library or the reader, and there are no badges or alerts.

The row opens a list of what's affected, in plain words. It never shows a path or a key:

- A book's progress, marker, metadata, stats, identity or link file shows that book's
  title, when a book in this device's library has that key.
- Other book files show "Book data", once.
- `shared.json` and anything else shows "Sync settings".

**Try Again** runs `retryLaunchPull()` on the account's engine, even after a completed
pull, because the engine retries the failed local files first. It joins an automatic
retry already running. A completed Try Again runs the after-pull steps, like any
completed retry. The list updates with the result's `localIssuePaths`, whatever the
outcome. Nothing offers to delete or reset files. Quarantined files stay where they are.

The row is hidden while signed out and with a stand-in engine. It's cleared when the
account or sync folder changes, until the new engine's pull reports its own issues.

Reading stats normally stay on demand: `sessions(for:)` lists the book's stats
folder and reads each device file. Quarantined stats and identities can add recovery
reads during launch. See [request counts](#13-request-counts).

### Library folders and typography

After each launch pull (when the account's engine starts), and after each retry of it that completes (see [When the App retries](#when-the-app-retries)):

- **Library folders, the first sync on a device:** nothing set up on this device is lost because another device synced first. Each device remembers, per account and sync folder, whether it has joined that folder's list (`Sync/<account hash>/<folder hash>/folder-sync.json`). Each sync folder has its own `library.json`, so changing the sync folder is a first sync there: it merges with that folder's list, or publishes this device's list if it has none. A flag from an earlier build, kept per account, counts for the sync folder configured when it's first read.
  - The server has a list: this device uses the union of its own folders and the synced ones, and saves that union so the other devices get its folders too.
  - The server is known to have no `library.json`: the engine's last launch pull completed and didn't list it (`remoteState(ofSharedFile: .library)` is `.absent`). This device publishes its list.
  - Otherwise (`.unknown`: offline, an incomplete pull, no pull yet; or `.present` but unreadable): nothing happens, and the device joins after a later completed pull. A list stamped now could replace another device's list that this device just couldn't read. The App also treats `.absent` as unknown unless the last launch pull is `.completed`.
  - A device with no folders just takes the synced list.
- **Library folders, after joining:** the folder list from `library()` wins, including removals. Removing a folder removes its books from the library on this device and deletes this device's downloaded copies of them. The books stay on the server, and reading positions are in sync, not in those files. Applying the synced list is never saved back. Adding or removing a folder saves the new list.
- **A synced folder that is this device's sync folder or inside it** (another device chose it before these rules) is skipped on this device and stays in the synced list. Settings shows: "The library folder <path> isn't used on this device because it's the sync folder or inside it." Nothing is saved back.
- **Typography, when "Sync Typography" is on:** the synced settings are applied, and every change the user makes is saved. When it's off, `settings.json` is neither read nor written.
- **Turning "Sync Typography" on:** with no `settings.json` on the server, this device's settings become the synced ones. With synced settings that differ, the user chooses: "Use your synced reading settings, or keep this device's?" Cancel leaves both sides as they were. Whether the server has `settings.json` comes from the engine (`remoteState(ofSharedFile: .settings)`). If that's `.unknown`, the App retries the launch pull once and waits up to 3 seconds for it. If the state is still `.unknown`, or the file can't be read yet, the toggle stays off with a short message: "Couldn't check your server yet. Try again when you're online."

### Opening a book

```mermaid
flowchart TD
    A[App calls pullOnOpen] --> B[Read this book's progress]
    B --> C{Local position exists?}
    C -- No --> D[Store server position if present; no prompt]
    C -- Yes --> E{Other device, newer time and higher percent?}
    E -- Yes --> F[Return position for App to offer a resume prompt]
    E -- No --> G[Keep local position; no prompt]
    B -- Offline --> G
```

- One fresh read of `progress/<bookKey>.json`, unless its local path is blocked after a failed quarantine move.
- No position on this device: take the server's position, no prompt.
- The server's position is from another device, newer, and further into the book: show "You're on page 212 on iPad. Go there?"
- The engine returns a suggested position; the App shows the prompt at the bottom of the reader, with "page" when the position has a page number and "at 42%" otherwise. **Go There** moves to it, then saves it with a fresh timestamp and this device's ID. **Stay**, or turning the page, saves nothing extra. A legacy position without a device ID can also prompt.
- Declining isn't remembered: the prompt can return next time if you didn't read further.
- Offline: no prompt, and nothing changes.

What the reader does around these calls:

- It waits up to 3 seconds for the server, then opens from this device's position. A late "Go there?" can still appear when the server answers.
- While sync is still starting (for example, the app was launched before the iPhone's first unlock after a restart), reading the saved position waits at most another second. The book then opens at the start and moves to the saved position when it arrives, or offers it if you've already turned the page.
- Percent-only positions (from an import) are found with Readium. If one can't be found, the book opens at the start.
- Positions are saved only after the book settles and you move. Opening a book never saves its position again on its own, so opening and closing a book can't replace a newer position from another device.

### Flush

```mermaid
flowchart TD
    A[App calls flush] --> B{Flush already running?}
    B -- Yes --> C[Await the same flush]
    B -- No --> D[Wait two seconds from first call]
    D --> E[Upload pending progress]
    E --> F[Upload pending shared state and other book data]
    F --> G{Result for each item}
    G -- Offline --> H[Keep work queued; return quietly]
    G -- Other failure --> I[Keep failed work; report error after independent items]
    G -- Success --> J[Clear only the uploaded revision]
```

- Called on pause, going to the background, and close.
- Calls share one flush while its two-second wait and upload are running. Repeated calls do not restart the wait. One flush can upload several files and pick up saves made during uploads. The App runs it inside a background task, so iOS doesn't suspend the app mid-upload. The task ends when the flush returns or when iOS's time runs out.
- Uploads progress first, then shared state (heartbeat, library, settings, collections, markers, metadata, stats, links).
- Offline: returns quietly and keeps everything queued for the next flush.
- Other errors: the failed item stays queued, other items still upload, and the error is reported.

---

## 5. How conflicts are resolved

### Safe uploads

With usable etags, every upload follows this sequence:

1. Read the server's copy and its etag.
2. Decide what to write, using the rules below.
3. Write **only if the file hasn't changed since step 1** (or, for a new file, only if it still doesn't exist).
4. If another device wrote it in between, start again from step 1 with the fresh copy. After 3 tries, the change stays queued for the next sync.

With usable etags, a write based on a stale copy fails rather than replacing a concurrent edit. The retry then applies the conflict rule; last-write-wins can still discard one edit. If a provider explicitly rejects conditional writes, Liliree retains the queued change. If a provider returns an existing file without a usable etag, the engine makes an unconditional write and records its path in local `shared.json`. That write can race. The shipped provider is Nextcloud; live server checks of its conditional-write responses are still outstanding.

**Known server issue.** Nextcloud can keep the same ETag when a file is updated within the same server second ([nextcloud/server#63994](https://github.com/nextcloud/server/issues/63994)). CloudClient detects the unchanged tag on a conditional update and re-stamps the file after waiting 1.1 seconds. A stale write from another device can still be accepted during that roughly one-second window.

### Rules per file

| Data | Rule | Timestamp used | Tie |
|---|---|---|---|
| Progress | Last write wins per book | When the position was saved | Server copy kept |
| Stop marker | Newest of marker or removal wins | Marker creation time, or removal time (at least 1 ms after the previous state) | Server copy kept |
| Metadata edit | Last write wins per book | When the edit was saved | Server copy kept |
| Reading stats | Additive. Each device writes only its own file; sessions from all devices are combined on read. Exact duplicates count once. | n/a | n/a |
| Collections | The whole list: newest save wins | When the list was saved (at least 1 ms after the previous save), not the collections' own dates | Server kept |
| Library folder list | Last write wins | When the folder list was saved (at least 1 ms after the previous save) | Server kept |
| Reader settings | Last write wins | When the settings were saved (at least 1 ms after the previous save) | Server kept |
| Book links | Combined: every device's earlier keys are kept | n/a | n/a |
| Device entry | Each device writes only its own file; a newer server heartbeat wins if IDs coincide | `lastSeen`, when the heartbeat was queued | Local heartbeat wins the tie |

Library and settings files without `updatedAt` count as older than any dated value.
Other timestamp-based payloads require their timestamps. "Last write wins" means the
save time, rather than the time an upload reaches the server. The App supplies
progress, marker and metadata dates. The engine stamps library, settings and
collection saves and marker removals.

These rules select the value to keep on the server during upload. For progress, the engine caches
the winner and clears that queued revision, but keeps your local position for the
resume decision. It does not jump you to the winning server position. Collections
with a pending local edit are resolved on flush; launch does not replace that edit.
The App honors the typography toggle; the engine itself caches settings and accepts
explicit saves regardless of it. See "Library folders and typography" below.

### Examples

These examples assume the App calls the engine operations and displays its returned
resume suggestions.

- **Reading on two devices.** You read to page 212 on the iPad and close it, so it uploads. You open the book on the iPhone, which last saw page 150. The server position has a newer timestamp and a higher percent. The iPhone reads the server copy and asks "You're on page 212 on iPad. Go there?"
- **A newer position that's behind yours.** You flip back a chapter on the iPad. The iPhone sees a newer position, but it's behind its own, so there's no prompt and the iPhone keeps its place. With correctly set clocks, its next save becomes the newest. Liliree only offers to move you forward.
- **Two devices closing at the same moment.** Both upload the same book's position. One write lands first; the other device sees the file changed, re-reads it, and the newer position wins. The newer timestamp wins even if it represents an earlier page; the older edit is not kept as a separate history.
- **Removing a marker while another device is offline.** You remove a marker on the iPhone, which writes a tombstone. The iPad comes back online with the old marker. The tombstone is newer, so the iPad drops its copy.
- **Deleting a collection while another device is offline.** You delete a collection on the iPhone, so the list's save time moves forward. The iPad's older list loses. Catch: if you also edited collections on the iPad while it was offline, the newer of the two whole lists wins, and the other device's changes are lost.
- **Changing settings on two devices.** You change the font on the iPhone, then the theme on the iPad a minute later. The iPad's whole settings file is newer, so it wins on both devices, including the font it had then.
- **Reading the same book offline on two devices.** Both save locally. When each uploads, the newer position wins. Both sessions count in your stats, because each device writes its own stats file.

---

## 6. Offline

- You can read downloaded books offline. The engine saves positions, markers, metadata edits, sessions, collections, settings and explicit re-links without network access. The reader saves positions and per-book reading mode this way; the other screens still need the App integration described above. A book you have not downloaded needs a connection.
- Changes are queued on the device. The queue lives in the same files as the data, so it survives the app being closed or killed.
- Queued changes upload on the next flush with a connection.
- Launch and book-open checks skip quietly when offline.

### Signed out

- Books on This Device can be read while signed out. Their saves go to a local-only store (`Sync/local/<device ID>/`) whose storage is always offline: everything stays on this device, and nothing is uploaded.
- **Signing in** copies newer positions, markers and metadata from that store into the account, with their original timestamps, only if they're newer than what the account has. This device's reading sessions are appended; exact duplicates count once. The next flush uploads them. The local-only store is left as it is.
- **Signing out** first uploads what's pending, then gives books on This Device the account's newer positions, markers and metadata, so they reopen where you were.
- A small record per account remembers what was already copied, so a marker you removed on another device doesn't come back at the next sign-in.
- Known gap: a marker *removed* while signed out isn't carried to the account, because `ProgressSyncService` can't tell a removal from "no marker". There is no stop-marker screen yet, so this can't happen today.

---

## 7. When a book's file changes (re-linking)

A book's key comes from its file's contents. A changed file (a re-download with different contents, or a metadata edit in Calibre) gets a new key. Downloading identical bytes keeps the same key.

**Finding the earlier key.** The App registers each book's identity (Nextcloud file ID, EPUB identifier and file name) for every book with a key: when the library loads, after each launch pull, and whenever a key is computed. For a new key, Liliree looks for earlier keys with synced data and a matching identity, best match first: same file ID, then same EPUB identifier, then same file name.

**Automatic or ask.** A book gets a new key on its first download, when its file changed, or when it's opened from another app. The App then looks up candidates and continues automatically only when all of these are true:

- the best match is a file ID or EPUB identifier match
- no other candidate matches at that same level
- the new key has no synced data yet

Otherwise, with candidates, the App asks, with one row per candidate ("Continue from 42% (Earlier edition.epub)") and "Start Fresh". A book with no candidates is never asked about. An error from `hasSyncedData` counts as "has data", so it asks. If the candidates can't be looked up at all, it says so and offers "Try Again" or "Start Fresh"; it never continues automatically. The engine returns ranked candidates; the App applies the rule (`RelinkCoordinator`). EPUB identifiers aren't enough on their own: different editions can share one, and some tools write the same placeholder identifier into every book.

**When the question appears.** Before the book opens, as a sheet over the library:

1. A new key goes on a pending list and is checked right away, usually during the download that happens when you open the book. Automatic cases are settled then. A book without candidates settles only if the sync cache is current (see below).
2. The pending list is kept per account and sync folder (`Sync/<account hash>/<folder hash>/relink-pending.json`; signed out, `Sync/local/<device ID>.relink-pending.json`), so a key is only ever checked against the data it was computed for. A list from an earlier build moves into the one in use.
3. Opening a book with a pending key shows the question instead of the reader. The reader doesn't open, and so can't save a position for the new key, until you answer. A save would make the new key look like it has data and change the outcome.
4. **Start Fresh** calls nothing and opens the book. Choosing a candidate calls `relink(newKey, continuing:)`, then opens the book at `progress(for: newKey)`, which the engine has already copied forward. **Cancel** leaves the book closed, and the question comes back the next time you open it, including after a restart.

**When a lookup can settle.** For a signed-in account, an empty candidate list settles a key only after the engine's last launch pull reports `.completed`. This means the server checks finished. The same result reports local cache failures separately in `localIssuePaths`. The engine refuses to return candidates while an active failure in progress, markers, metadata, stats, identities, links, or `shared.json` could hide an earlier key. Settings share `shared.json` with sync bookkeeping, so a failure writing that file also blocks the lookup. Historical quarantine archives alone do not block it. When a lookup fails, the App asks and keeps the key pending until the lookup succeeds or you choose Start Fresh.

**Downloaded before the launch pull finishes.** Candidates come from the cache the launch pull fills. An empty list with `.offline`, `.incomplete` or `.notRun` leaves the key pending. Each new engine starts at `.notRun`.

1. You open a book on a new device, or while the pull is slow or offline. The download gives it a new key, and the check finds no candidates yet. The key stays pending.
2. Opening waits up to 3 seconds for the pull (as `pullOnOpen` does), then checks again. If the pull still hasn't finished, the book opens without asking, and the key stays pending.
3. When the next launch pull finishes, or a retry of it completes (back in the foreground or online again), pending keys are checked again in the background. A successful lookup with no candidates settles the key once the server checks are complete. A unique strong match continues automatically only if the new key still has no synced data. Anything else waits for the question at the next open.
4. If you read the book in the meantime, the new key has data, so it never continues automatically. The next open asks, and you choose between where you are now (Start Fresh) and the earlier copy.

Signed out, the same rules run against the signed-out engine. It never pulls, so its local candidates are final: only this device's earlier copies can match. Its `hasSyncedData` stays conservative without a launch scan, so matches there ask rather than continue automatically. When an account's engine couldn't start and the signed-out engine stands in, its results aren't final for that account.

**Checking "no synced data".** Liliree answers "no data" only when it's sure. Before the relevant launch scans finish, after a scan error, or while quarantine recovery is incomplete, it answers "has data". Unknown stats folders are checked on demand, once per distinct linked key per launch, with listings only. Any entry or listing error counts as possible data. Identity registration alone does not count. The App should ask when emptiness cannot be verified.

**What relinking does.**

1. Records the link first (`links/<newKey>.json`), so the intent survives a crash.
2. Copies the earlier key's position, stop marker and metadata to the new key, **only if they're newer** than what the new key has, with their original timestamps. Equal timestamps keep the destination. Marker removals copy too.
3. Links merge their earlier keys as a set: every distinct earlier key is kept. Chains and cycles are safe. Reading stats aren't copied. Each device's stats stay in its own files, and the new key's stats include the earlier key's sessions.
4. Never changes or deletes the earlier key's files.

**It finishes itself.** Copying runs again at every app start and launch, so an interrupted relink completes on its own. Other devices learn the link from `links/` and do the same.

**A link keeps working.** After a relink, newer values under the earlier key keep copying to the new key. Usually the earlier file is gone, so this never comes up. If you keep both files and read the old one on another device, the new book follows its position on the next launch.

**No undo yet.** If you relink the wrong book, its position may be copied over; save the correct spot to give it a newer timestamp. This corrects the position but does not remove the ongoing link.

---

## 8. Moon+ Reader import

MoonImport previews reading positions from the Moon+ WebDAV cache and newest backup. The importer reads those sources and hands selected entries to SyncEngine for apply.
Cache positions carry the file modification time. Backup positions have no import date because the backup time can be later than the reading session. Replacing an existing position with a backup entry requires explicit confirmation.

- The import contract calls for a preview: matched books, unmatched books, and books where your Liliree position is newer.
- Where your Liliree position is newer, the import is skipped unless you confirm that entry.
- A confirmed import gets a timestamp later than both your local and last cached server positions (at least 1 second), so it beats those known positions. Apply makes no fresh server read; an unseen newer server position can still win at flush.
- Imported positions carry the importing device's ID and the preview's source name, for example "Moon+ Reader", as the device name. Other devices then see "You're on page 212 on Moon+ Reader. Go there?"
- If an import supplies only a percent, apply stores a locator with total progression and no resolved chapter. ReaderUI resolves it to the exact spot on open with Readium; if it can't, the book opens at the start and the stored position isn't saved over until you turn a page.
- Applied entries use the same durable progress queue and flush as reading positions. Other devices receive them through launch or book-open reads and the same resume rules.

---

## 9. Safety guarantees

| Liliree never... | Why |
|---|---|
| Fails a local save because the server has a newer file format | The save persists and queues without checking the server schema. Upload waits. Disk failures or a blocked local path can still prevent saving. |
| Replaces a changed file using a stale etag | With a usable etag, each write is conditional; a conflict re-reads and decides again. Providers returning no etag are the exception described in section 5. |
| Falls back to a plain overwrite when conditional writes aren't supported | The change stays queued instead. |
| Erases local data because a server file is missing | Nothing in the app deletes these files, so a missing file means something went wrong. Library and collections are queued for restoration; settings need an explicit save to queue a new upload. Missing device entries may leave the display cache; your own missing entry is republished on the following launch. |
| Erases local data because a server file can't be read | Local data stays. Most read errors are reported; invalid remote links are skipped individually and retried. |
| Overwrites a newer file with an older restore | A restore of `library.json` writes only if the file is still missing; collections use their timestamp. |
| Discards an unreadable local cache file | It moves the original unchanged to `quarantine/`, then starts an empty, writable entry. Server data refills on a successful launch. Unsynced changes in the unreadable file may be unavailable. If the move fails, that original path stays blocked and launch retries; other books can still save. |
| Deletes quarantined files | They're kept for inspection. |
| Writes another device's stats or device file | Writes are restricted to this device's ID. Reusing the same ID for two installations breaks that separation; conflicts still re-read and merge stats or compare heartbeat time. The App keeps the ID in a this-device-only Keychain item, so a backup restored onto another device doesn't copy it. |
| Publishes server absence from a partial launch listing | Only a completed server check can publish a root listing. Root cache failures keep the affected file unknown. An active write or a write that overlapped the listing prevents that listing from superseding its state. |
| Returns a re-link candidate list when a local problem could hide an earlier key | A `.completed` launch records that the server checks finished. Local failures are reported separately, and candidate lookups fail while an affected cache or link could hide a match. The App keeps the key pending after a lookup error. |
| Saves a position under a stand-in device ID | Until the device ID can be read (before the first unlock after a restart), no engine runs and saves wait. They're stored with the real ID once it's readable. |
| Changes or deletes an earlier key's files when relinking | Relinking only copies forward. |
| Requires a guessed match to recover a changed book | Candidate ranking and conservative data checks let the App require confirmation whenever a match is uncertain. Automatic selection remains an App responsibility. |
| Deletes marker tombstones | A device that was offline for a long time could otherwise bring back a marker you removed. The cost is at most one small file per book. |
| Stores credentials in the sync folder | Each app password is stored in the Keychain on its own device. The setup QR code never includes credentials. |
| Modifies book contents to store reading state | The engine writes JSON state in the sync folder, so reading does not change the book's bytes or key. |

### Local quarantine

Quarantine preserves unreadable progress, marker, metadata, stats, identity, link
and shared cache files. It uses one move, without decoding or re-encoding the
original. Archives live at `quarantine/<kind>/<key>.<UTC timestamp>.json`; shared
state uses `quarantine/root/shared.<UTC timestamp>.json`. A timestamp collision
advances one millisecond rather than replacing an archive.

The affected entry starts empty with its server change tracking cleared. Launch
refills it without erasing fresh local saves; stats recovery merges new pending
sessions. Identities recover from server envelopes or App registration. A failed
move blocks the original path until launch can reload or quarantine it. `scope.json`
is separate: invalid scope still prevents initialization.

Diagnostics survive restarts because `unreadableLocalFiles()` lists quarantine
archives. They remain listed after recovery. The engine treats the affected book
as having possible data until its relevant launch scan succeeds, preventing the
App from treating it as safely empty. A failed link copy affects that link;
reconciliation retries on launch. Invalid remote links keep their cached value
and are read again next launch without advancing change tracking.

## 10. Versions and app updates

- Versioned files carry `schemaVersion`, a number identifying the JSON format the writer understands.
- From the first TestFlight build on, any new field or new value (a new font, say) in a synced file means a new schema version. Before that, no app version has shipped, so additive fields keep version 1.
- An older engine can read compatible fields from a newer file. If the payload cannot decode, the read fails and preserves local data. The upload guard reads the version header first, even if the rest cannot decode.
- An older engine refuses to replace a newer format with the error "Update Liliree to keep syncing." The change stays queued until the remote format is supported. Updating the app is the normal way to resolve this.
- Local saves still work in the older app; only uploads wait.
- Device files (`devices/<deviceID>.json`) have no schema version. They hold display identity and last-seen time, not reading state. The error text above is the current Core message for all versioned sync data; the App still needs to display it.

---

## 11. Known limitations

| Limitation | Impact | How likely |
|---|---|---|
| Collections, library folders and settings are whole files | Concurrent offline edits keep the newest whole value, losing the other list or preference changes. Settings use save time, not last flush time | Requires overlapping edits; frequency is not measured |
| Device clocks set wrong | A device with a clock far behind can lose last-write-wins it should win | Low: iOS sets the clock automatically |
| Providers returning no usable etag | Existing files can race and overwrite concurrent edits; paths are recorded locally | A fallback for provider integration; no frequency measured on live Nextcloud |
| Relinking can't be undone | A wrong link keeps copying newer old-key state forward. Saving the right position corrects that value, but does not remove the link | Depends on App confirmation and user choice; frequency is not measured |
| Quarantined files are never cleaned up | Archives consume disk space. After engine recreation, their history triggers refill tracking again, including extra stats/identity recovery reads | Requires an unreadable local file; frequency is not measured |
| A stop-marker removal made while signed out isn't copied at sign-in | The account's marker can come back | None today: there is no stop-marker screen yet (phase 3). Needs a Core way to read a removal |
| Changed modified-date tracking format in #36 | Files tracked by modified date are read once because the old ISO date fingerprint differs from the new numeric one. Unchanged etags still match | Once when migrating those caches; not every file or every update |

---

## 12. FAQ

**Why are removed stop markers never deleted from the sync folder?**
Removing a marker writes a small "removed" record (a tombstone) with the time of removal. A device that was offline and still has the old marker sees the removal is newer and drops its copy. If tombstones were deleted after a while, a device that came back later could push the old marker again. Data safety comes first, so tombstones stay. The cost is at most one small file per book.

**What happens if a sync file disappears from the server?**
Liliree never erases data on your device because a file is missing. It keeps the local copy and writes the library folder list and collections back on the next sync. Settings come back the next time you change them on a device with typography sync on. For library restoration, an existing server file is adopted even if it is older. Collections keep their original list timestamp, so a newer server list wins.

**What happens when a book's file changes?**
See section 7 for candidate ranking, the App's confirmation rules and durable copy-forward links. Nothing is deleted.

**What happens if a file on my device gets corrupted?**
The engine moves it unchanged to local `quarantine/` and refills from the server on a successful launch. Changes never uploaded may be unavailable. If the move fails, saves to that path wait; other books keep working. See section 9.

**What happens on a new device?**
After you sign in and pick the same sync folder, a successful first launch restores: positions, markers, metadata, links, collections, the library folder list, and cached settings for the App to apply if typography sync is on. Stats are fetched on demand, and book files download separately. This requires the App integration described at the start of this document.

**What happens if I change the sync folder?**
Integration must create a new engine with a separate local store for the new folder. The engine does not migrate, copy or delete data between folders. Other devices keep using their chosen folder until you change them too. Change it in Settings → Sync Folder.

**Can I edit the JSON files by hand?**
The files are plain text, but later sync can overwrite manual edits. Keep the expected structure, book/device IDs and timestamps. Do not lower `schemaVersion` to bypass protection. A bad remote file preserves local data; most read failures are reported, while invalid remote links are skipped and retried. Use the App's save operations for ordinary changes.

**How much data does sync use?**
An unchanged launch with usable change tags makes six listings and normally no file reads or writes within the heartbeat window. An upload first reads the existing file, then writes if needed. Actual bytes depend on your library and locators; stats files grow as sessions accumulate and are read in full on demand. Re-link checks and quarantine recovery can add requests. See the measured call counts below.

---

## 13. Request counts

Measured in `launchCountsIncludeHeartbeatAndSharedFiles`, with three progress
books, one marker, one metadata override, all three root JSON files, one link and
no device entries before the first launch:

| Launch | Folder listings | File reads | File writes |
|---|---:|---:|---:|
| First | 6 | 10 | 1 |
| Unchanged second, within 24 hours | 6 | 0 | 0 |

The ten reads are three progress, three root, one marker, one metadata, one link
and one versioned heartbeat read (a missing file counts as a read). The write is
this device's heartbeat. The six listings cover the root, progress, devices,
markers, metadata and links. These are `CloudFileService` calls, not exact HTTP
request counts: authentication and folder checks can add transport requests.
Missing change tags require repeated reads. A normal book open adds one progress
read. Stats reads, re-link emptiness checks and quarantine recovery are extra.

## Appendix: Rule → test name

Names below refer to tests in [SyncEngineTests](../Packages/SyncEngine/Tests/SyncEngineTests)
unless prefixed with `CoreTests`, `CloudClientTests`, `LibraryUITests` or `ReaderUITests`.
“No direct test” identifies a gap; related tests do not substitute for it.

| Rule | Test name |
|---|---|
| Page-turn save persists and queues without network | `EngineTests.saveFlushRestoresOnAnotherDevice`; `EngineTests.durableQueueAndOfflineRetry` |
| Launch lists progress, reads changes, and persists fingerprints across restart | `EngineTests.launchFingerprintsSurviveRestartAndReadOnlyChanges` |
| Etags take priority; modified dates are fallback; absent validators force reads | `AppendixTests.stableETagWinsOverChangedModifiedDate`; `EngineTests.modifiedDateFallbackAndMissingValidators`; `LaunchStateTests.emptyEtagsDoNotSkipSharedReads`; `LaunchStateTests.fallbackFingerprintKeepsSubmillisecondPrecision` |
| Launch restores absent local positions but preserves existing positions | `EngineTests.saveFlushRestoresOnAnotherDevice`; `EngineTests.lastWriteWinsBothDirectionsAndPreservesLocalForPrompt` |
| Root, device, marker, metadata and link reads track changes | `LaunchStateTests.sharedFingerprintsReadChangesAndPersistAfterUploads`; `SharedStateTests.launchCountsIncludeHeartbeatAndSharedFiles` |
| A partial network failure can retain earlier successful launch reads | `AppendixTests.partialLaunchKeepsSuccessfulReadsAcrossRestart` |
| A retry can complete after offline; partial root listings remain unpublished | `LaunchPullStatusTests.offlineInAnyLaunchStepIsRecordedEvenAfterRecovery`; `LaunchPullStatusTests.failedPullDoesNotPublishItsPartialRootListing` |
| A retry shares an active launch refresh and waits for an active book-open pull | `LaunchPullStatusTests.retryJoinsAnInFlightLaunch`; `LaunchPullStatusTests.retryWaitsForAnInFlightBookPull` |
| A local root-cache write failure leaves that file unknown until it can be cached | `LaunchPullStatusTests.rootCacheWriteFailureLeavesItsStateUnknown` |
| A retry cannot replace root state during a write, including its version check | `LaunchPullStatusTests.writeDuringPullCannotBeReplacedByEarlierAbsentListing`; `LaunchPullStatusTests.retryDuringWritePreflightKeepsRootUnknownUntilWriteFinishes` |
| Repeated local failures report their paths, preserve uncertainty for affected books, and allow server completion | `LaunchPullStatusTests.repeatingBlockedLocalFileDoesNotBlockServerCompletion`; `LaunchPullStatusTests.blockedCopyAndCacheWriteReportRelativePaths` |
| Heartbeat writes only its own file and throttles across restart until over 24 hours or a name change | `LaunchStateTests.concurrentLaunchesWriteIndependentDeviceFiles`; `LaunchStateTests.heartbeatThrottlesAcrossRestartAndRefreshesName` |
| Failed heartbeat persists and retries on launch or flush; newer server heartbeat wins | `SafetyTests.heartbeatConflictRetainsDurableQueueForFlushAndProtectsNewerDevice` |
| Book open makes a fresh progress read and prompts only for newer, further-ahead, other-device progress; declining is not persisted | `EngineTests.openRules` |
| Missing local position restores on open without a prompt; absent remote file preserves local position | `EngineTests.openRestoresOrHandlesMissingFile` |
| Legacy progress without a device ID can prompt | `EngineTests.openRules` |
| Accepting a prompt saves with a new timestamp and local device attribution | `ReaderUITests.ReadingPositionTests.goThereSavesAFreshPositionAsThisDevice`; `ReaderUITests.ReadingPositionTests.staySavesNothing` |
| Prompt text uses the page when known, otherwise the percent | `ReaderUITests.ReadingPositionTests.promptUsesPageWhenKnown`; `ReaderUITests.ReadingPositionTests.promptUsesPercentWithoutPage` |
| Opening waits a bounded time for the server and can offer a late result; offline opens without a prompt | `ReaderUITests.ReadingPositionTests.slowServerDoesNotHoldTheBookAndOffersLater`; `ReaderUITests.ReadingPositionTests.offlineOpensFromLocalWithoutPrompt`; `ReaderUITests.ReadingPositionTests.openOffersFurtherPositionAndStartsFromLocal` |
| Opening a book never saves its position again on its own; only a move saves | `ReaderUITests.ReadingPositionTests.openingPositionIsNotSavedUntilTheReaderMoves`; `ReaderUITests.ReadingPositionTests.reportsWhileTheBookSettlesAreNotSaved`; `ReaderUITests.ReadingPositionTests.lateReportOfTheOpeningPositionIsNotSaved`; `ReaderUITests.ReadingPositionTests.lateStartPositionIsNotSavedAgainWhenTheBookMovesToIt` |
| A further position from another device is offered on open (two production engines) | `LibraryUITests.TwoDeviceTests.furtherAheadPositionFromAnotherDeviceIsOffered` |
| App calls launch/open/page-turn/flush operations at the stated moments and provides background execution | `LibraryUITests.SyncControllerTests.backgroundFlushEndsItsTaskOnce`; `LibraryUITests.SyncControllerTests.offlineFlushIsQuiet`; `LibraryUITests.SyncControllerTests.newerSchemaOnServerAsksForAnUpdate`; no direct test that the scene-phase and close hooks call flush (checked in the simulator) |
| Device ID persists, is never empty, and is never replaced by a stand-in | `LibraryUITests.DeviceIdentityTests.sameIDAcrossLaunches`; `LibraryUITests.DeviceIdentityTests.newStoreGetsNewID`; `LibraryUITests.DeviceIdentityTests.unsavableIDThrowsInsteadOfUsingATemporaryOne`; `LibraryUITests.SyncControllerTests.noSaveCarriesAPlaceholderID` |
| Before the first unlock, saves wait and are stored with the real ID; opening doesn't hang; a real Keychain error is shown | `LibraryUITests.SyncControllerTests.saveMadeBeforeTheIDIsReadableIsPersistedOnceItIs`; `LibraryUITests.SyncControllerTests.readsWhileTheIDIsPendingFinishOnceItIsReadable`; `LibraryUITests.SyncControllerTests.realKeychainErrorShowsTheSettingsMessageAndRetries`; `ReaderUITests.ReadingPositionTests.pageTurnBeforeTheDeviceIsKnownIsSavedWithTheRealIDInOrder`; `ReaderUITests.ReadingPositionTests.openingWhileSyncIsStartingDoesNotHang` |
| Local stores are separate per account, folder and device, use hashes, and are excluded from backup | `LibraryUITests.SyncDirectoryTests.storePathUsesHashesAndDeviceID`; `LibraryUITests.SyncDirectoryTests.storesDifferByAccountFolderAndDevice`; `LibraryUITests.SyncDirectoryTests.rootIsExcludedFromBackup` |
| Signed-out saves persist and are copied into the account at sign-in with original timestamps, only if newer | `LibraryUITests.SignedOutCopyTests.signedOutSavesReachTheAccountAndUpload`; `LibraryUITests.SignedOutCopyTests.newerAccountPositionIsNotOverwritten`; `LibraryUITests.SyncControllerTests.signedOutSavesPersistAndMoveToTheAccountAtSignIn`; `LibraryUITests.SyncControllerTests.signedOutSaveForABookNoLongerInTheLibraryStillMovesToTheAccount` |
| A marker removed in the account isn't brought back at the next sign-in; signing out gives local books the account's state | `LibraryUITests.SignedOutCopyTests.removedMarkerDoesNotComeBackAtTheNextSignIn`; `LibraryUITests.SignedOutCopyTests.signingOutSeedsBooksOnThisDeviceWithoutCopyingBack`. A marker removed while signed out isn't carried to the account: no direct test, known gap |
| If the account's engine can't start, saves stay on this device and Settings says so | `LibraryUITests.SyncControllerTests.accountEngineFailureKeepsSavingAndSaysSo` |
| Concurrent flushes await the same upload | `EngineTests.serverFailureRetainsQueueAndConcurrentFlushesCoalesce` |
| Two-second window begins at the first flush; repeated calls do not reset it | `AppendixTests.firstFlushStartsTheCoalescingWindow` |
| Flush processes progress before heartbeat, library, settings, collections, markers, metadata, stats and links | `AppendixTests.flushWritesEachKindInOrder` |
| New saves during upload are not cleared by an older uploaded revision | `EngineTests.saveDuringUploadStaysQueued`; `SharedStateTests.sessionAppendedDuringUploadIsNotLost`; `LaunchStateTests.saveAndFlushDuringLaunchReadCannotRestoreOldSettings` |
| Offline pulls return normally and preserve cached state; offline flush leaves durable work for retry | `EngineTests.offlinePullsPreserveLocalAndCachedRemote`; `EngineTests.durableQueueAndOfflineRetry`; `SharedStateTests.metadataLastWriteWinsAndSharedQueueSurvivesOfflineRestart` |
| Non-offline failures retain work and report errors | `EngineTests.serverFailureRetainsQueueAndConcurrentFlushesCoalesce` |
| Independent pending items continue after another upload fails | `AppendixTests.failedUploadLeavesOnlyFailedItemQueued` |
| Conditional writes re-read and decide after creation or existing-file races | `SafetyTests.progressRaceRereadsAndKeepsNewerPosition`; `SafetyTests.sharedRaceAdoptsNewerWinner`; `SafetyTests.perBookRaceKeepsNewerValue`; `RelinkingTests.racingLinksMergeAsSetUnion` |
| Three failed conditional attempts retain work; unsupported conditions never fall back | `SafetyTests.threeConflictsRetainDurableQueueAndUnsupportedNeverWrites` (progress; no per-file matrix) |
| Missing etag on an existing file allows an unprotected write, recorded durably | `SafetyTests.missingEtagsAreRecordedAndNoWriteEtagClearsFingerprint` |
| Nextcloud sends exact conditional headers and handles precondition failures | `CloudClientTests.ifMatchSendsQuotedETagAndReturnsNewETag`; `CloudClientTests.preconditionFailureKeepsFolderCache`; `CloudClientTests.ifAbsentRecreatesMissingParentAndRetainsCondition`; live server verification outstanding |
| Successful upload etags avoid redundant launch reads | `SafetyTests.returnedEtagsAvoidReadsAfterRestart` |
| Progress uses timestamp last-write-wins; ties keep server, local position remains available | `EngineTests.lastWriteWinsBothDirectionsAndPreservesLocalForPrompt`; `EngineTests.equalTimestampDoesNotOverwrite` |
| Newer position behind local produces no resume prompt | `EngineTests.openRules` |
| Marker removal beats an offline older marker; a newer marker can replace the tombstone | `SharedStateTests.markerTombstoneBeatsOfflineMarkerAndNewMarkerCanWin` |
| Marker removal advances beyond known state; tombstone remains durable | `SharedStateTests.markerTombstoneBeatsOfflineMarkerAndNewMarkerCanWin`; `AppendixTests.removalAdvancesMarkerByOnePersistedMillisecond` |
| Metadata uses its edit timestamp and survives an offline restart | `SharedStateTests.metadataLastWriteWinsAndSharedQueueSurvivesOfflineRestart` |
| Equal marker/metadata timestamps keep server | `AppendixTests.equalMarkerAndMetadataTimestampsKeepServer` |
| Collections replace the whole list; deletion/removal advances list time independently of member dates | `SharedStateTests.collectionsReplaceWholeListWithNewestTimestampAndSyncDeletion`; `SharedStateTests.collectionDeletionAndBookRemovalUseSaveTime`; `SharedStateTests.rapidCollectionSavesAdvancePersistedMilliseconds` |
| Pending collections resolve on flush rather than being replaced on launch | `LaunchStateTests.unusableSharedValidatorsAlwaysReadAndPendingSavesSurvive` |
| Library/settings saves advance at least one persisted millisecond; undated files sort oldest | `SafetyTests.savesAdvanceLibraryAndSettingsByAtLeastMillisecond`; `SafetyTests.settingsLaunchUsesNilOldestTimestamps`; `CoreTests.SyncSafetyTests.timestampsRoundTripAndMissingDatesSortOldest` |
| Library, settings and collections ties keep server | `SafetyTests.equalPersistedSaveTimestampsKeepServer` |
| Settings use save time rather than upload order and only explicit saves queue writes | `SafetyTests.sharedRaceAdoptsNewerWinner`; `SharedStateTests.settingsWriteOnlyOnSaveRegardlessOfTypographyToggle` |
| Typography gating belongs to the App; engine does not enforce the toggle | `SharedStateTests.settingsWriteOnlyOnSaveRegardlessOfTypographyToggle`; `ReaderUITests.TypographySyncTests.offNeitherReadsNorWrites`; `ReaderUITests.TypographySyncTests.onAppliesAfterLaunchAndSavesChanges`; `ReaderUITests.TypographySyncTests.turningOffStopsSaving`; `ReaderUITests.TypographySyncTests.appliedSettingsAreNotSavedBack` |
| Typography maps to `settings.json` with the same raw values | `ReaderUITests.TypographySyncTests.mappingKeepsEveryValue` |
| Turning typography sync on with an unknown server state retries the launch pull once; still unknown, it stays off | `ReaderUITests.TypographySyncTests.aRetryThatFindsServerSettingsReadsThem`; `ReaderUITests.TypographySyncTests.aRetryThatFindsNoServerSettingsPublishesThisDevices`; `ReaderUITests.TypographySyncTests.aRetryThatStaysOfflineLeavesItOff`; `ReaderUITests.TypographySyncTests.aKnownServerStateDoesntRetry`; `LibraryUITests.LaunchPullRetryTests.theTypographyWaitEndsAfterItsLimit` |
| Turning typography sync on never overwrites either side without asking | `ReaderUITests.TypographySyncTests.turningOnWithNothingOnTheServerSyncsThisDevice`; `ReaderUITests.TypographySyncTests.turningOnWithDifferentServerSettingsAsks`; `ReaderUITests.TypographySyncTests.usingSyncedSettingsAppliesThem`; `ReaderUITests.TypographySyncTests.keepingThisDevicesSettingsSavesThem`; `ReaderUITests.TypographySyncTests.cancellingLeavesBothSides`; `ReaderUITests.TypographySyncTests.sameSettingsTurnOnWithoutAsking`; `ReaderUITests.TypographySyncTests.unknownServerStateStaysOff`; `ReaderUITests.TypographySyncTests.serverFileNotReadYetIsReadBeforeDeciding` |
| The first sync on a device merges its folders with the synced list and saves the union; no downloads are deleted | `LibraryUITests.LibraryFolderSyncTests.firstSyncMergesThisDevicesFoldersWithTheSyncedList`; `LibraryUITests.LibraryFolderSyncTests.joinedStateIsPerAccount` |
| The joined state is per sync folder: changing the sync folder merges with that folder's list, or publishes into an empty one; an earlier per-account flag migrates to the current folder | `LibraryUITests.LibraryFolderSyncTests.changingTheSyncFolderMergesWithThatFoldersList`; `LibraryUITests.LibraryFolderSyncTests.changingToAnEmptySyncFolderPublishesThisDevicesFolders`; `LibraryUITests.LibraryFolderSyncTests.existingAccountFlagMigratesToTheCurrentFolder` |
| An unknown server state doesn't join | `LibraryUITests.LibraryFolderSyncTests.unknownServerStateDoesNotJoin` |
| After joining, the synced library folder list wins (including removals), isn't saved back, and user edits are saved | `LibraryUITests.LibraryFolderSyncTests.afterJoiningTheSyncedListWinsIncludingRemovals`; `LibraryUITests.LibraryFolderSyncTests.folderListRoundTripsBetweenDevices`; `LibraryUITests.LibraryFolderSyncTests.syncedListWinsAndIsNotSavedBack`; `LibraryUITests.LibraryFolderSyncTests.signedOutFolderEditsAreNotSynced` |
| A library folder can't be the sync folder or inside it; one containing it (Home with `/.liliree`) is allowed; `/Books2` isn't inside `/Books` | `LibraryUITests.FolderOverlapTests.sameFolderOrLibraryInsideSyncConflicts`; `LibraryUITests.FolderOverlapTests.libraryContainingSyncIsAllowed`; `LibraryUITests.FolderOverlapTests.similarNamesDontConflict`; `LibraryUITests.LibraryFolderSyncTests.libraryFolderCantBeOrBeInsideTheSyncFolder`; `LibraryUITests.LibraryFolderSyncTests.homeCanBeALibraryFolderWithTheDefaultSyncFolder` |
| The sync folder can't be a library folder or contain one; inside one is allowed | `LibraryUITests.SyncFolderTests.rootEncryptedAndInvalidFoldersAreRejected`; `LibraryUITests.SyncFolderTests.syncFolderInsideALibraryFolderIsAllowed` |
| The library scan skips the sync folder by path | `LibraryUITests.LibraryFolderSyncTests.scanOfHomeSkipsTheSyncFolder`; `LibraryUITests.LibraryFolderSyncTests.libraryScanSkipsACustomSyncFolder` |
| A synced folder that is the sync folder or inside it is skipped with a status line and not saved back; an existing local one is kept with a status line | `LibraryUITests.LibraryFolderSyncTests.syncedFolderInsideTheSyncFolderIsSkippedWithAStatusLine`; `LibraryUITests.LibraryFolderSyncTests.existingEqualOverlapShowsAStatusLine` |
| This device's folders are published only when the server is known to have no `library.json` | `LibraryUITests.LibraryFolderSyncTests.nothingSyncedPublishesOnlyWhenTheServerIsKnownToHaveNone`; `LibraryUITests.LibraryFolderSyncTests.remoteStateComesFromTheEngine`; `LibraryUITests.LaunchPullStatusTests.aCompletedPullWithNoLibraryFilePublishes`; `LibraryUITests.LaunchPullStatusTests.aCompletedPullWithALibraryFileItCouldntReadWaits`; `LibraryUITests.LaunchPullStatusTests.aCompletedPullOnTheRealEnginePublishes` |
| The sync folder is validated (not `/`, not end-to-end encrypted, not a library folder or containing one), and changing it flushes, starts a fresh engine and copies nothing | `LibraryUITests.SyncFolderTests.rootEncryptedAndInvalidFoldersAreRejected`; `LibraryUITests.SyncFolderTests.changingTheFolderFlushesAndStartsAFreshEngine`; `LibraryUITests.SyncFolderTests.aRejectedFolderKeepsTheCurrentEngine`; `LibraryUITests.SyncFolderTests.typographyToggleIsStoredPerAccountOnThisDevice` |
| Stats combine sessions from all devices; only own-device appends and writes are allowed | `SharedStateTests.statsSumDevicesAndAppendOnlyOwnFileAcrossRestart` |
| Exact duplicate sessions count once at persisted millisecond precision, including retries | `SharedStateTests.fractionalSessionDatesRemainIdempotent`; `SafetyTests.sameDeviceStatsRaceMergesBothEnginesSessions` |
| Stats normally read on demand, return offline cache and retain missing-file history | `SharedStateTests.launchCountsIncludeHeartbeatAndSharedFiles`; `SharedStateTests.missingStatsAndOfflineCache`; `MissingFilesTests.missingOrUnreadableStatsKeepCachedSessions` |
| Equal heartbeat timestamps choose local heartbeat | `AppendixTests.equalHeartbeatTimestampUsesLocalDeviceName` |
| Device files supersede older legacy library entries; caller cannot rewrite other devices | `LaunchStateTests.legacyDevicesSurviveFolderSavesAndNewerDeviceFilesWin`; `SharedStateTests.libraryUpsertsOnlyThisDeviceAndKeepsFoldersOnLaunch` |
| Queue survives process recreation, including markers, metadata, stats, collections and re-link intent | `EngineTests.durableQueueAndOfflineRetry`; `SharedStateTests.metadataLastWriteWinsAndSharedQueueSurvivesOfflineRestart`; `SharedStateTests.statsSumDevicesAndAppendOnlyOwnFileAcrossRestart`; `RelinkRecoveryTests.relinkInterruptedAfterLinkCompletesAtInit` |
| Offline reading still requires an already downloaded book | `LibraryUITests.LibraryStoreTests.offlineDownloadExplainsWhy`; no direct test that a previously downloaded copy opens offline |
| Identical book bytes give identical keys; changed bytes determine a new identity | `CoreTests.BookKeyTests.hashesKnownValue`; `CoreTests.BookKeyTests.fileHashMatchesDataHash` |
| Registered identities persist and populate all per-book uploads; cached envelopes supply remote identities | `RelinkingTests.registeredIdentityPersistsAndFillsEveryWrittenBookEnvelope`; `RelinkingTests.candidatesUseRemoteIdentitiesRankAndSortByLatestProgress` |
| Re-link candidates rank file ID, EPUB identifier, then file name | `RelinkingTests.candidatesUseRemoteIdentitiesRankAndSortByLatestProgress` |
| Only a unique strongest file ID/EPUB match into verified empty state should auto-link; otherwise ask | `LibraryUITests.RelinkTests.singleStrongMatchIntoAnEmptyKeyContinuesAutomatically`; `LibraryUITests.RelinkTests.twoMatchesAtTheSameLevelAsk`; `LibraryUITests.RelinkTests.aFileNameOnlyMatchAsks`; `LibraryUITests.RelinkTests.existingDataOnTheNewKeyAsks`; `LibraryUITests.RelinkTests.aBookWithNoMatchesIsNeverAsked`; `CoreTests.SyncSafetyTests.ambiguousRelinkPreviewOffersTwoEPUBMatchesWithFileNames` |
| Errors count as "has data": ask, never auto-relink | `LibraryUITests.RelinkTests.aHasSyncedDataErrorAsks`; `LibraryUITests.RelinkTests.aCandidatesErrorAsksAndCanBeRetried` |
| Start Fresh calls nothing; choosing a candidate relinks and opens at the copied position | `LibraryUITests.RelinkTests.startFreshCallsNothing`; `LibraryUITests.RelinkTests.choosingACandidateRelinksAndOpensAtTheCopiedPosition` |
| No position is saved for the new key before the answer; an unanswered question comes back, also after a restart | `LibraryUITests.RelinkTests.noPositionIsSavedBeforeTheAnswer`; `LibraryUITests.RelinkTests.anUnansweredQuestionComesBackAfterARestart`; `LibraryUITests.RelinkTests.booksWithoutANewKeyOpenWithoutChecking` |
| A completed server pull can still leave candidates unknown until the affected cache recovers; historical archives alone allow lookup | `LaunchPullStatusTests.failedCandidateCacheWriteRefusesLookupUntilRetry`; `LaunchPullStatusTests.rootCacheWriteFailureLeavesItsStateUnknown`; `LaunchPullStatusTests.repeatingBlockedLocalFileDoesNotBlockServerCompletion` |
| "No candidates" settles only with a current cache; pending keys are checked again after the next pull | `LibraryUITests.RelinkTests.noMatchesBeforeTheLaunchPullStaysPending`; `LibraryUITests.RelinkTests.pendingKeyIsRecheckedAfterThePullAndAutoContinuesWhenStillEmpty`; `LibraryUITests.RelinkTests.readingBeforeThePullFinishesMakesTheNextOpenAsk` |
| Only a `.completed` launch pull makes the cache current; `.offline`, `.incomplete` and `.notRun` settle no re-link key and publish no folder list; signed out, local results are final; a stand-in engine isn't | `LibraryUITests.LaunchPullStatusTests.aPullThatDidntCompleteSettlesNothingAndPublishesNothing`; `LibraryUITests.LaunchPullStatusTests.aCompletedPullSettlesNoMatches`; `LibraryUITests.LaunchPullStatusTests.anOfflinePullOnTheRealEngineSettlesNothingAndPublishesNothing`; `LibraryUITests.LaunchPullStatusTests.aServerErrorDuringThePullOnTheRealEngineIsIncomplete`; `LibraryUITests.LaunchPullStatusTests.signedOutResultsAreFinalWithoutAPull`; `LibraryUITests.RelinkTests.offlinePullDoesNotSettleNoMatches`; `LibraryUITests.RelinkTests.onlinePullMakesTheCacheCurrent`; `LibraryUITests.RelinkTests.signedOutNoMatchesSettles`; `LibraryUITests.RelinkTests.aFallbackEngineIsNotACurrentCache` |
| The App's sync service forwards launch pull status and remote file state, answering `.notRun` / `.unknown` at once while no engine runs | `LibraryUITests.LaunchPullStatusTests.theProxyForwardsAndDoesntWaitWithoutAnEngine` |
| The App's sync service forwards retries, doing nothing while no engine runs; the stand-in for no engine keeps Core's default | `LibraryUITests.LaunchPullRetryTests.theProxyForwardsRetriesAndDoesntWaitWithoutAnEngine` |
| A retry that completes publishes the folder list and settles pending keys with no candidates, through the launch pull's steps | `LibraryUITests.LaunchPullRetryTests.aForegroundRetryThatCompletesPublishesAndSettles`; `LibraryUITests.LaunchPullRetryTests.anOfflineLaunchOnTheRealEnginePublishesAfterTheServerComesBack` |
| A retry that doesn't complete settles nothing and publishes nothing | `LibraryUITests.LaunchPullRetryTests.aRetryThatStaysOfflineSettlesNothingAndPublishesNothing` |
| A completed retry with local issues keeps a key whose lookup failed pending; the next open asks with Try Again | `LibraryUITests.LaunchPullRetryTests.aCompletedRetryWithLocalIssuesKeepsAKeyItCouldntCheckPending` |
| The App retries only for the account's engine after a pull that wasn't `.completed`: not signed out, not for a stand-in engine | `LibraryUITests.LaunchPullRetryTests.noRetryAfterACompletedPull`; `LibraryUITests.LaunchPullRetryTests.noRetrySignedOut`; `LibraryUITests.LaunchPullRetryTests.noRetryForTheSignedOutEngineStandingInForAnAccount` |
| One retry in flight; automatic retries at most every 30 seconds; the Sync Typography retry isn't limited and doesn't count | `LibraryUITests.LaunchPullRetryTests.oneRetryInFlightAndLaterRequestsJoinIt`; `LibraryUITests.LaunchPullRetryTests.automaticRetriesAreAtMostOneEvery30Seconds`; `LibraryUITests.LaunchPullRetryTests.turningOnTypographyRetriesEvenRightAfterAnAutomaticRetry` |
| Only a reconnection (satisfied after not satisfied) retries | `LibraryUITests.LaunchPullRetryTests.onlyAPathThatBecomesSatisfiedIsAReconnection` |
| A retry whose engine was replaced meanwhile applies nothing | `LibraryUITests.LaunchPullRetryTests.aSyncFolderChangeDuringARetryAppliesNothingFromTheOldEngine` |
| Settings shows local sync issues from the account engine's last pull, and hides them when they clear, signed out, with a stand-in engine, or after a sync folder change | `LibraryUITests.LocalSyncIssuesTests.theRowShowsWithIssuesAndHidesWhenTheyClear`; `LibraryUITests.LocalSyncIssuesTests.noIssuesNoRow`; `LibraryUITests.LocalSyncIssuesTests.signingOutHidesTheRow`; `LibraryUITests.LocalSyncIssuesTests.aStandInEngineShowsNoRow`; `LibraryUITests.LocalSyncIssuesTests.aNewSyncFolderStartsWithoutTheOldFoldersIssues` |
| Local issues show book titles by key, otherwise "Book data" or "Sync settings", never paths or keys | `LibraryUITests.LocalSyncIssuesTests.booksInTheLibraryShowByTitle`; `LibraryUITests.LocalSyncIssuesTests.otherPathsFallBackToGenericWords`; `LibraryUITests.LocalSyncIssuesTests.noPathOrKeyEverShows`; `LibraryUITests.LocalSyncIssuesTests.theSummaryIsPlain` |
| Try Again retries the account's engine even after a completed pull; a result that isn't completed only updates the list | `LibraryUITests.LocalSyncIssuesTests.tryAgainRetriesEvenAfterACompletedPull`; `LibraryUITests.LocalSyncIssuesTests.tryAgainThatStaysOfflineUpdatesTheIssuesButSettlesNothing`; `LibraryUITests.LocalSyncIssuesTests.tryAgainSignedOutDoesNothing` |
| The pending list is per account and sync folder; an earlier single list moves into the one in use | `LibraryUITests.RelinkTests.pendingListIsPerAccountAndFolder`; `LibraryUITests.RelinkTests.anEarlierSingleListMovesToTheFolderInUse` |
| A failed relink keeps the question, with a message | `LibraryUITests.RelinkTests.failedRelinkReenablesTheSheetWithAMessage` |
| The App registers identities for every book with a key, and checks each new key from a download or import | `LibraryUITests.RelinkTests.registersEveryBookWithAKey`; `LibraryUITests.RelinkTests.aDownloadReportsItsNewKeyOnce`; `LibraryUITests.RelinkTests.anImportedBookReportsItsKey` |
| All data kinds count toward occupied state; identity alone does not; incomplete scans stay conservative | `RelinkingTests.hasDataForEveryKindLocallyAndOnServer`; `RelinkingTests.emptyRegisteredKeyIsEmptyAfterCompleteLaunchAndUnknownIsConservative` |
| Unknown stats checked by listings only, cached per launch, including linked keys; errors count as data | `RelinkRecoveryTests.hasSyncedDataListsUnknownStatsOnDemand`; `RelinkRecoveryTests.hasSyncedDataListsEachLinkedStatsFolderOnce`; `RelinkRecoveryTests.hasSyncedDataOfflineStaysTrue` |
| Re-link records intent before copying and completes after interruption at init | `RelinkRecoveryTests.relinkInterruptedAfterLinkCompletesAtInit`; `RelinkRecoveryTests.relinkInterruptedAfterProgressCompletesMarkerAndMetadata` |
| Copy-forward preserves timestamps, originals, newer destination state and marker removals | `RelinkingTests.relinkCopiesForwardPreservesOriginalAndSessionsReachBothDevices`; `RelinkingTests.newerDestinationAndRemovalWinAndLinksHandleCycles`; `RelinkRecoveryTests.reconcileIsIdempotentAndNeverOverwritesNewer` |
| Equal re-link timestamps keep destination | `AppendixTests.equalRelinkTimestampsKeepDestinationValues` |
| Remote links reconcile on launch; continuing links copy later source changes | `RelinkRecoveryTests.linkLearnedFromOtherDeviceReconcilesOnLaunch` |
| Links merge as a set; transitive chains and cycles terminate; repeated re-link is a no-op | `RelinkingTests.racingLinksMergeAsSetUnion`; `RelinkRecoveryTests.reconciliationSettlesTransitiveLinksAtInit`; `RelinkingTests.newerDestinationAndRemovalWinAndLinksHandleCycles`; `RelinkingTests.relinkCopiesForwardPreservesOriginalAndSessionsReachBothDevices` |
| Linked sessions combine without copying or writing foreign device stats | `RelinkingTests.relinkCopiesForwardPreservesOriginalAndSessionsReachBothDevices` |
| Import preview/newer-local check is rechecked at apply; explicit confirmation allows overwrite | `EngineTests.approvedImportUsesCachedRemoteTimestampAndWins`; `CoreTests.Phase2MockTests.importRechecksLocalProgressAfterPreviewAndReportsFailures` (mock preview) |
| Import stamps beyond local/cached server time with applying device ID and source name | `EngineTests.approvedImportUsesCachedRemoteTimestampAndWins`; `CoreTests.SyncModelTests.progressForApplyUsesSourceNameAndDeviceID` |
| Percent-only import stores unresolved total progression; ReaderUI resolves it with Readium or opens at the start | `CoreTests.Phase2MockTests.confirmedOverwriteWinsAndResolvesPercentOnlyOnOpen`; `ReaderUITests.ReadingPositionTests.percentOnlyPositionResolvesWithReadium`; `ReaderUITests.ReadingPositionTests.unresolvablePercentOpensAtTheStart`; `ReaderUITests.ReadingPositionTests.fullLocatorsPassThrough` |
| Imported progress queues through ordinary sync and can prompt on another device | `AppendixTests.importedProgressCanPromptOnAnotherEngine` |
| Local saves remain writable with future remote schema; uploads guard the header even if payload cannot decode | `EngineTests.futureSchemaReadsAllowsLocalAndRefusesQueuedWrites`; `EngineTests.futureSchemaGuardWorksEvenWithUnreadablePayload`; `SharedStateTests.futureSchemaSavesLocallyThenUploadsAfterRecovery` |
| Library/settings compatible fields remain readable and future-schema writes are refused | `SharedStateTests.newerLibraryAndSettingsReadCompatibleFieldsAndRefuseUploads`; `SharedStateTests.newerSchemaRefusesSharedUploads` |
| Future-schema protection covers links too | `AppendixTests.queuedLinkCannotOverwriteFutureSchema` |
| Missing library/collections are restored without refreshing timestamps; settings need explicit save | `MissingFilesTests.missingLibraryFileKeepsLocalFoldersAndRestoresRemote`; `MissingFilesTests.missingCollectionsFileKeepsLocalListAndRestoresRemote`; `MissingFilesTests.missingSettingsFileKeepsLocalSettingsWithoutUpload` |
| Missing per-book files preserve data; missing device entries may leave display cache and own heartbeat returns next launch | `MissingFilesTests.missingPerBookFilesKeepLocalMarkersMetadataAndProgress`; `MissingFilesTests.missingOwnDeviceFileIsRestoredOnNextLaunch` |
| Unreadable remote roots and stats preserve local values rather than acting as deletions | `MissingFilesTests.unreadableRootFilesPreserveLocalData`; `MissingFilesTests.missingOrUnreadableStatsKeepCachedSessions` |
| Library restore adopts an existing file and uses create-only protection if absent; restore flag survives restart | `LibraryRestoreTests.libraryRestoreDoesNotOverwriteNewerRemote`; `LibraryRestoreTests.libraryRestoreFlagSurvivesRestart`; `SafetyTests.restoreRaceUsesIfAbsentAndAdoptsAppearedFile` |
| Quarantine preserves original bytes and permits fresh saves | `QuarantineTests.corruptProgressFileIsQuarantinedAndSavesContinue`; `QuarantineTests.corruptStatsFileIsQuarantinedAndAppendContinues`; `LocalFileSafetyTests.unreadablePerBookFilesDoNotBlockInit` |
| Quarantine never replaces an archive on timestamp collision | `AppendixTests.quarantineCollisionPreservesAllArchiveBytes` |
| Quarantine move failure blocks only the original path and retries on launch | `QuarantineTests.quarantineMoveFailureFallsBackToBlockingThatFileOnly` |
| Quarantine history survives restart and remains listed after successful recovery | `QuarantineTests.unreadableLocalFilesSurvivesRestart`; `QuarantineTests.quarantinedEmptyBookBecomesKnownEmptyAfterLaunch` |
| Recreating an engine rebuilds refill tracking from quarantine history | `AppendixTests.restartRebuildsQuarantineRefillRequests` |
| Quarantined stats merge fresh pending sessions; identities recover from envelopes; shared state refills | `QuarantineTests.corruptStatsFileIsQuarantinedAndAppendContinues`; `QuarantineTests.quarantinedIdentityRefillsFromRemoteEnvelope`; `QuarantineTests.corruptSharedJSONIsQuarantinedAndRefilledOnLaunch` |
| Quarantine keeps a book uncertain until successful recovery | `QuarantineTests.corruptMarkerFileIsQuarantinedAndHasSyncedDataStaysTrue`; `QuarantineTests.quarantinedEmptyBookBecomesKnownEmptyAfterLaunch` |
| Offline launch still reconciles cached links | `AppendixTests.offlineLaunchStillReconcilesCachedLink` |
| Link failures are isolated, retried, and explicit re-link throws if its intent cannot persist | `LocalFileSafetyTests.failedCopyWriteSkipsLinkAndRetriesNextLaunch`; `LocalFileSafetyTests.relinkStillThrowsWhenItsOwnLinkCannotBeSaved` |
| Invalid remote links keep cache and retry without advancing fingerprints | `LocalFileSafetyTests.invalidRemoteLinkFileIsSkippedAndRereadNextLaunch` |
| Scope mismatches refuse local-store reuse | `EngineTests.customScopeAndUnsafeKeys`; `AppendixTests.corruptScopeRefusesReuseWithoutChangingBytes` |
| Tombstones and quarantine archives are never automatically deleted | `AppendixTests.removalAdvancesMarkerByOnePersistedMillisecond`; `AppendixTests.restartRebuildsQuarantineRefillRequests`; `QuarantineTests.unreadableLocalFilesSurvivesRestart` |
| App passwords use device-only Keychain storage and setup handoff excludes passwords | `CloudClientTests.keychainWritesUseDeviceOnlyItems`; `CoreTests.SyncModelTests.setupPayloadOnlyEncodesHandoffFields` |
| Sync writes remain JSON inside configured folder; book bytes are never edited | `CloudClientTests.rejectsInvalidPathsAndLimitsMutationsToSyncJSON`; `CloudClientTests.syncJSONRejectsPathsOutsideConfiguredFolder`; `AppendixTests.progressAndRelinkLeaveBookBytesIntact` |
