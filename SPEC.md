# Liliree: kickoff spec

App name: **Liliree**. Bundle ID: TBD (suggested `com.liliree.reader`).

- **App Store listing:** "Liliree" with the subtitle "EPUB & PDF reader" (exact wording to confirm in App Store Connect).
- **Domain:** liliree.com (registered November 2026). liliree.app not registered for now.

This is the shared spec for Claude Code and Codex. Put it in the repo root as `SPEC.md`. Point `CLAUDE.md` and `AGENTS.md` at it, and keep it updated as decisions change.

---

## 1. What we're building

A minimalist iOS ebook reader for people who keep their books on their own Nextcloud server.

- Reads EPUB and PDF.
- Logs in to Nextcloud natively and syncs reading progress through Nextcloud. No backend, no accounts, no subscription.
- Imports reading progress from Moon+ Reader, so switching from Android doesn't lose your place.

**Pitch:** your books and your progress stay on your own server. Open source, one-time price on the App Store.

### Non-goals (for now)

- Rebuilding Moon+ Reader's feature set. We ship the 5% people use.
- Subscriptions, our own backend, user accounts, analytics or tracking.
- A store, DRM, social features.
- Generic third-party WebDAV (planned later, see phase 5).

---

## 2. Design principles

Simple and minimalist, like Apple's own apps. **Apple Books is the reference app.**

**Rules for both agents:**

- Use standard SwiftUI components and system styles. No custom colors, fonts, or controls unless a feature requires it.
- Use system fonts, Dynamic Type text styles, semantic colors, and SF Symbols.
- Support light and dark mode, Dynamic Type, and VoiceOver from the first screen.
- Follow Apple's Human Interface Guidelines.
- Use native interactions: context menus, swipe actions, pull to refresh, `.searchable`, sheets, `ShareLink`.
- When in doubt, remove it. Every setting and button has to earn its place.
- The reader screen is content only. Controls appear on tap and hide again.

**Where custom UI is allowed:** the reader screen, the cover grid (progress overlay), and the stop marker. Keep these minimal too.

**Where a custom font is allowed:** book text in the reader. Liliree bundles Literata for it (see phase 1, "Typography"). Everything else in the app uses system fonts.

---

## 3. Tech stack

| Area | Choice |
|---|---|
| Language | Swift 6, strict concurrency |
| UI | SwiftUI |
| Minimum OS | iOS 18 (iPhone first, iPad via adaptive layout) |
| EPUB and PDF | [Readium Swift Toolkit](https://github.com/readium/swift-toolkit) (BSD license, Swift Package Manager). Uses PDFKit under the hood for PDF |
| Persistence | Local JSON cache on device (`LibraryUI`'s `LibraryDirectory`: library folders, books, paths to downloads and covers). Replaceable later (e.g. SwiftData) without touching other modules. The sync folder stays the source of truth for app state |
| Credentials | Keychain |
| Nextcloud | [NextcloudKit](https://github.com/nextcloud/NextcloudKit) for login, WebDAV listing and downloads |
| Reader font | [Literata](https://github.com/googlefonts/literata) variable font (SIL Open Font License 1.1), bundled in `ReaderUI`. Book text only |
| Dictionary | System "Look Up" (`UIReferenceLibraryViewController` / text selection menu) |
| Dependencies | Swift Package Manager only. Keep third-party packages to a minimum |
| License | AGPLv3 or later, with App Store exception (see section 7) |

**NextcloudKit:** use it behind the `CloudFileService` protocol. Only `CloudClient` imports it. The rest of the app never touches NextcloudKit types directly, so it stays swappable.

---

## 4. Architecture

One Xcode project with local Swift packages, so the agents can work in parallel without touching the same files.

```
App/                   SwiftUI app target, composition root
Packages/
  Core/                Models, protocols, shared types (contract between modules)
  CloudClient/         NextcloudKit wrapper: login, WebDAV listing, downloads
  SyncEngine/          Progress, marker, and metadata sync via Nextcloud
  MoonImport/          Moon+ Reader progress parser and matcher
  LibraryUI/           Library grid, shelves, book details, metadata editor
  ReaderUI/            Reader screen, typography, marker, look up
```

### Core concepts (in `Core`)

- **Book:** book key, source (provider + path), Nextcloud file ID (optional), file name, format, title, author, EPUB identifier (optional), cover, local file URL (if downloaded), status (`reading`, `finished`).
- **Book identity (provider-agnostic):**
  - **Book key:** SHA-256 of the file contents, computed on download. Same on every server and device, survives renames and moves. Used as the sync key.
  - **Nextcloud file ID** (`oc:fileid`), when available: fast lookup, and re-links a book whose file changed (e.g. Calibre edited its metadata, so the hash changed). Not required, so generic WebDAV and other sources work.
  - **Fallback match:** EPUB identifier (ISBN/UUID) + file name, when hash and file ID both miss.
  - **Moon+ import:** matches by server path first, then by file name.
  - Before download, the library tracks books by source path only.
- **ReadingProgress:** book ID, Readium locator, percent, position index, updated-at timestamp, device name.
- **StopMarker:** book ID, Readium locator, created-at timestamp.
- **MetadataOverride:** book ID, title, author, series, series index, custom cover, reading mode override (optional).
- **Collection:** ID, name, ordered list of book keys, updated-at timestamp.
- **ReadingSession:** book key, device ID, start time, active duration (idle excluded), pages read, start and end locators.
- **BookStats** (derived from all devices' sessions): total reading time, started date, finished date, days to finish, average time per page.
- **Reading speed** for time-left estimates comes from all sessions across all books and devices.
- **Protocols:** `CloudFileService`, `ProgressSyncService`, `ProgressImporter`. UI depends on protocols, not implementations, so UI work can start against mocks.
- **As built in phase 0:**
  - Models are plain `Codable`, `Sendable` value types. SwiftData persistence lives in the app layer, not in `Core`.
  - `Collection` is named `BookCollection` (avoids clashing with `Swift.Collection`).
  - Readium locators are stored as `BookLocator`, which has the same JSON shape as Readium's `Locator`. `Core` doesn't depend on Readium; `ReaderUI` converts between the two.
  - `BookIdentity` holds the re-link fields (book key, Nextcloud file ID, EPUB identifier, file name).
  - One extra protocol, `CloudLoginService` (Login Flow v2), so the login UI can also be built against a mock.
  - `CloudError` carries the plain-language error messages.
  - Mocks and two sample books (an original EPUB and PDF) are in the `CoreMocks` product of the `Core` package.

### Sync storage (provider-agnostic)

**Principle:** the sync folder is the source of truth for all app state. Nothing that matters lives only on one device. A new device that connects to the same storage account gets the full setup. This must work for any storage provider (Nextcloud today, generic WebDAV later), so it relies only on reading and writing files.

Store app data as small JSON files in a hidden folder on the user's storage:

```
/.liliree/
  library.json            Library folder list
  devices/<deviceID>.json  Device identity and last seen
  settings.json           Reader preferences; typography only if sync is on
  collections.json        Collections and their book keys
  progress/<bookKey>.json
  markers/<bookKey>.json
  metadata/<bookKey>.json
  stats/<bookKey>/<deviceId>.json   Reading sessions, one file per device
```

**Stats sync:** stats are additive, so last-write-wins would lose data. Each device writes only its own file per book (append sessions), and the app sums all device files on read. No write conflicts on any storage.

**Future note (not now):** session files grow over time. If sync or reads slow down, compact old sessions into a per-book summary (e.g. sessions older than a year → one totals record per device file). Each device compacts only its own files, so this stays conflict-free.

Each JSON file also stores the Nextcloud file ID (if any), EPUB identifier and file name, so a book can be re-linked if its hash changes.

- Never modify the book files themselves.
- Conflicts: last write wins per book, by timestamp.
- If another device is further ahead on open, show a simple prompt: "You're on page 212 on [device]. Go there?"

---

## 5. Features and phases

Each phase ends with a build on a real device via TestFlight.

### Phase 0: contract (one agent, one session, before splitting)

- Create the project, packages, and CI (build + tests on every push).
- Add `LICENSE` and `CONTRIBUTING.md` (see section 7).
- Write `Core` models and protocols, plus mock implementations.
- Add the Readium package and confirm an EPUB and a PDF open.

**Done when:** project builds, CI passes, both agents can work against `Core` and mocks.

### Phase 1: foundation

**Nextcloud login (Login Flow v2 via NextcloudKit)**
1. User enters the server URL.
2. App starts Login Flow v2 and opens the login URL in `ASWebAuthenticationSession`.
3. App polls until it gets server, login name, and app password.
4. Store the app password in the Keychain. Never ask for the user's real password.

**Library**
- User picks one or more library folders on their Nextcloud.
- App lists EPUB and PDF files via NextcloudKit's WebDAV calls.
- Cover grid with titles. Covers come from EPUB metadata or the first PDF page.
- Download on open, keep offline. Swipe or context menu to remove the download.
- Pull to refresh. Search by title and author.
- **Encryption:**
  - **Server-side encryption (SSE):** works as-is. The server decrypts files before WebDAV serves them. No special handling.
  - **End-to-end encrypted (E2EE) folders:** not supported in v1. Detect them from the encrypted flag in the WebDAV listing (`nc:is-encrypted`). Show "This folder is end-to-end encrypted and isn't supported yet" instead of listing unreadable files. Don't allow choosing an E2EE folder as a library folder or for the app's sync folder.

**Reader**
- EPUB and PDF via Readium.
- Tap the center to show or hide controls.
- **Reading mode: paged or scroll.**
  - **Paged (default):** tap or swipe the left and right edges to go back or forward.
  - **Scroll:** continuous vertical scrolling. Edge taps do nothing; center tap still shows controls. Use Readium's built-in scroll mode for EPUB and PDF.
  - **Global default** in Settings. **Per-book override** in the reader controls ("Use default" / "Paged" / "Scroll").
  - The per-book override is stored in `metadata/<bookKey>.json`, so it follows the book across devices. The global default is stored with typography and follows the typography sync toggle.
  - Progress, pages, time left, and the stop marker work the same in both modes.
- Theme: light, dark, or match system.

**Typography**
- **Typography sheet ("Aa"), EPUB only:** text size, font, weight, line spacing, margins. PDFs have fixed layout, so they get theme and reading mode only.
- **Fonts:** Literata (default), System, New York, Georgia, Iowan. Each name shows in its own typeface in the picker.
- **Literata:** bundled variable font. Axes: weight (`wght`, 200–900) and optical size (`opsz`, 7–72).
  - Two files in `ReaderUI` resources, roman and italic (`Literata[opsz,wght].ttf`, `Literata-Italic[opsz,wght].ttf`), with the font's `OFL.txt` next to them.
  - Declare it to Readium in `EPUBNavigatorViewController.Configuration.fontFamilyDeclarations`: one `CSSFontFamilyDeclaration` with two `CSSFontFace`s (normal and italic), each with weight `.variable(200...900)`.
  - Register the files with Core Text (`CTFontManagerRegisterFontsForURL`, process scope), so the picker can show the name in Literata.
- **Weight:** a slider, with a light "A" at the low end and a bold "A" at the high end.
  - Maps to Readium's `fontWeight` preference. Readium sets the CSS weight to 400 × the value.
  - Range 0.75–1.5 (weights 300–600), step 0.125 (50 units), default 1.0. Literata's full 200–900 range is too thin or too heavy for body text.
  - Shown only for fonts with a weight axis: Literata, System and New York. Georgia and Iowan have only regular and bold, so the slider hides for them. The saved weight stays and applies again when the reader switches back.
  - When iOS Bold Text is on, the applied weight is 0.25 higher, up to 1.75. The saved value doesn't change.
- **Optical size:** automatic, with no setting. WebKit sets Literata's `opsz` from the rendered text size (`font-optical-sizing: auto`), so letterforms adjust when the reader changes text size: sturdier when small, finer when large. A manual control would conflict with text size. Add one only if device testing shows a need.
- **Default:** new installs start on Literata. A device that already saved a font keeps it.

**Open from other apps**
- Register EPUB (`org.idpf.epub-container`) and PDF (`com.adobe.pdf`) as supported document types, so the app appears in the share sheet ("Open in Liliree") and in the Files app's "Open With".
- Files opened this way are copied into the app and shown in the library under an "On this device" source.
- Book identity, progress sync, markers, and collections work the same, because they use the book key, not the storage location.
- No Share Extension needed for this. Declaring document types is enough.

**Done when:** you can log in to your server, see your books, read an EPUB and a PDF offline, and open a book from Files or another app's share sheet.

### Phase 2: Moon+ import and progress sync (top priority after phase 1)

**Moon+ progress import**
- Settings → "Import from Moon+ Reader".
- App looks for Moon+'s WebDAV sync folder on the user's Nextcloud (or lets the user pick it).
- Parse Moon+ progress files and match them to library books by file name.
- Show a preview: matched books, unmatched files, and any book where local progress is newer.
- Apply on confirm. Never overwrite newer progress without asking.

**Format note:** Moon+ stores per-book position files (believed to be `.po` files in a hidden Moon+ folder). The format is undocumented. **First task: reverse-engineer it from real sample files from the owner's server.** Put anonymized samples in `Packages/MoonImport/Tests/MoonImportTests/Fixtures`. Map Moon+ positions to Readium locators (chapter + offset or percent, whichever proves reliable).

**Progress and state sync**
- Save progress locally on every page turn. Push to storage on pause, background, and close (debounced).
- Pull on app launch and on book open.
- Sync `library.json` and `settings.json` the same way, so library folders and reader settings follow the user.
- **Typography sync (off by default):** font, size, weight, line spacing, margins, theme, and default reading mode stay per device unless the user turns on Settings → "Sync typography across devices". The toggle itself is per device. When on, the device reads and writes typography in `settings.json`; when off, it ignores those keys.
  - `settings.json` stores the font as `literata`, `system`, `newYork`, `georgia` or `iowan`, and the weight as `fontWeight` (a number, default 1.0, clamped to the weight range).
  - Core change first, in its own PR: add `literata` and `fontWeight` to `SyncedReaderSettings`. Both are additive and land before the first TestFlight build, so the schema stays at version 1.

**Device setup (adding a second device)**
- **App passwords:** each device gets its own app password through Login Flow v2, stored in the Keychain on that device only. Signing out revokes this device's app password on the server and removes it; other devices stay signed in.
- **QR handoff:** Settings → "Set up another device" shows a QR code with provider type, server URL, username, and sync folder path. **Never credentials.** The new device scans it, then runs the normal login with everything prefilled.
- After connecting, the new device reads the sync folder and restores library, collections, settings, and progress. No other setup.

**Done when:** your Moon+ progress shows up in the app, and setting up a second device (iPhone → iPad) restores everything, with progress following you between them.

### Phase 3: progress UX

- **Progress display:** "Page 212 of 480 · 3 h 10 min left" in the reader controls. Percent on the cover grid as a thin bar or small badge.
- **Pages:** real pages for PDF. Readium positions for EPUB, presented as pages.
- **Time left:** remaining pages × the user's measured average time per page. Use a sensible default until there's enough reading data. Ignore idle time (no page turn for several minutes).
- **Stats are synced:** all reading sessions sync via `stats/` (see sync storage), so time left, total reading time, and finish stats are the same on every device. Finished date and status also sync with progress.
- **Finished sheet:** on reaching the last page, show a short sheet congratulating the user: "You finished [Title]", with cover and simple stats (total reading time, days to finish). Keep it understated, like Apple Books, with a light haptic. Options:
  - **Mark as finished** (primary): moves the book to Completed and offloads it.
  - **Finish and keep offline:** moves it to Completed, sets Keep offline.
  - **Not yet:** dismisses. The sheet doesn't reappear unless the user leaves and reaches the last page again.
- **Completed shelf:** finished books live here. A context menu can mark a book as finished or unfinished manually. Marking finished manually also offloads, unless Keep offline is set.
- **Offload finished books:** once a book is marked finished and closed, delete its local file. Keep cover, metadata, progress, and collections, so the book still shows on the Completed shelf. Opening it downloads it again.
  - **Keep offline:** a per-book toggle (context menu and book details) that stops offloading for that book.
  - **Never offload a book that exists only on this device** (opened from another app and not uploaded). Show it with a prompt to upload instead.
- **Stop marker:** "Mark where I stopped" from the reader controls places a subtle marker at the current spot (a small line or icon in the margin via Readium decorations). Opening the book jumps to the marker. Double-tap the marker to dismiss it. Markers sync like progress.
  - Test early: double-tap must not conflict with page-turn taps or text selection.

**Done when:** covers show progress, finished books move to Completed, and the marker works and syncs.

### Phase 4: polish

- **Metadata editing:** edit title, author, series, and cover from book details. Stored as overrides and synced. Never written back into the file.
- **Dictionary:** "Look Up" in the text selection menu using the system dictionary.
- **Upload to library:** for books opened from other apps, an "Upload to library" action copies the file to a chosen library folder on the user's storage, so it's available on other devices.
- **Collections:** create, rename, and delete collections. Add books from the context menu or book details. A book can be in several collections. Stored in `collections.json` in the sync folder, keyed by book key, so they work on any storage and device.

### Phase 5: later

- Highlights and notes, plus import from Moon+ (likely from Moon+ backup files; format to investigate).
- Generic third-party WebDAV servers.
- **E2EE folder support:** implement Nextcloud's end-to-end encryption protocol (key setup with recovery phrase, encrypted metadata, folder locking). Our AGPLv3 license can combine with GPLv3 code, so reuse the E2EE implementation from Nextcloud's official iOS app where possible.
- Possible future: a custom reading font ("Liliree Serif"), modified from Literata. Not committed. The OFL allows changes; the modified font ships under its own name.
- Possible future: Markdown support. Not committed. Don't build anything for it yet, and don't add structure that only exists to support it.
- Business model (paid upfront vs. free with a one-time purchase) and App Store submission.
- Open questions: self-signed certificate support, HTTP on local networks, iPad-specific layout.

---

## 6. Work split

Split by package. Never edit the same package in parallel.

| Agent | Owns | Why |
|---|---|---|
| Claude Code | `App`, `LibraryUI`, `ReaderUI` | UI, Readium integration, interaction details |
| Codex | `CloudClient`, `SyncEngine`, `MoonImport` | Pure logic with clear inputs and outputs, easy to test |
| Both (one at a time) | `Core` | Contract changes go through a small PR, merged before dependent work |

**Workflow**
- One branch per task, small PRs, CI must pass before merge.
- Changes to `Core` protocols: open a PR first, merge, then both agents rebase.
- Each agent updates its own packages in `STATUS.md` at the end of a task.

---

## 7. License and contributions

- **License:** AGPLv3 or later for Liliree's own code. NextcloudKit stays GPLv3 with its own App Store exception; section 13 of GPLv3 and AGPLv3 allows combining the two. Readium (BSD) is compatible. Literata (SIL Open Font License 1.1) can be bundled with the app; keep its `OFL.txt` with the font files and don't sell the font on its own.
- **App Store exception:** in `COPYING.iOS`, using the same wording NextcloudKit uses (adapted to AGPL), covering Liliree's own code.
- **Contributions:** `CONTRIBUTING.md` states that contributions are accepted under AGPLv3 or later including the App Store exception. Contributors confirm with a DCO sign-off (`git commit -s`). No CLA.
- **Repo files:** `LICENSE` (AGPLv3 text), `COPYING.iOS` (App Store exception), `CONTRIBUTING.md`, `TRADEMARK.md`, `SECURITY.md`, and a third-party licenses screen in Settings (NextcloudKit, Readium, Literata, and their dependencies).
- **Trademark:** the license doesn't cover the "Liliree" name or icon. Forks must use a different name and icon (`TRADEMARK.md`).
- **Paid distribution:** the App Store build is paid. Source stays public.

---

## 8. Quality bar

- **Tests:** unit tests for `CloudClient` (mock `CloudFileService` for consumers, light integration tests against a test Nextcloud server), `SyncEngine` (conflict cases), and `MoonImport` (real fixtures). UI tested manually on a device.
- **Privacy:** no analytics, no third-party SDKs that phone home. Credentials only in the Keychain.
- **Errors:** plain-language messages. Offline is a normal state, not an error.
- **Performance:** library with 1,000+ books scrolls smoothly. Covers load lazily and get cached.
- **Accessibility:** Dynamic Type, VoiceOver labels on every control, minimum tap sizes.

---

## 9. Status

Status is tracked per phase and package in [`STATUS.md`](STATUS.md).
