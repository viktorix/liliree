# Liliree

> [!WARNING]
> **Work in progress.** Liliree is in early development and nowhere near complete. Nothing here is ready for everyday use. Expect missing features, breaking changes, and rough edges.

Liliree is a minimalist ebook reader for iPhone and iPad, built for people who keep their books on their own Nextcloud server.

Your books and your reading progress stay on your server. No accounts, no backend, no tracking.

Liliree works with a standard Nextcloud server. You don't need to install any Nextcloud apps on the server.

## What it does (planned)

- **Reads EPUB and PDF**, in paged or scroll mode
- **Connects to Nextcloud** with a native login. Pick your library folders and browse your books as a cover grid
- **Keeps books offline** after the first download
- **Syncs your progress** across devices through your own Nextcloud, so you pick up where you left off on your iPhone or iPad
- **Imports progress from Moon+ Reader**, so switching from Android doesn't lose your place
- **Tracks reading progress**: pages, time left, and a Completed shelf for finished books
- **Opens books from other apps** through the share sheet and Files

Later: highlights and notes, end-to-end encrypted folders, other WebDAV servers, and other cloud storage providers, including private clouds.

## Design

Liliree follows Apple's own apps, with Apple Books as the reference. Standard system components, Dynamic Type, dark mode, and VoiceOver support from the start. If a setting or button doesn't earn its place, it's out.

## How sync works

Liliree stores its data as small JSON files in a hidden `.liliree` folder on your Nextcloud. That folder holds your progress, collections, and settings. Liliree never modifies your book files.

Connect a new device to the same Nextcloud account and it picks up your full setup.

Read [how sync works](docs/sync.md) for storage, conflict rules and recovery.

## Built with

- Swift 6 and SwiftUI, iOS 18+
- [Readium Swift Toolkit](https://github.com/readium/swift-toolkit) for EPUB and PDF
- [NextcloudKit](https://github.com/nextcloud/NextcloudKit) for login and file access
- SwiftData and Keychain
- No analytics and no third-party SDKs that phone home

## Project status

See [STATUS.md](STATUS.md) for what's done and what's in progress. Scope, design rules, and architecture are in [SPEC.md](SPEC.md).

## Build

Requires Xcode 16 or later and iOS 18.

- Open `Liliree.xcodeproj` and run the `Liliree` scheme.
- Run all package tests on a simulator: `scripts/test-packages.sh` (or name packages: `scripts/test-packages.sh Core ReaderUI`).
- To build for a device, copy `Local.xcconfig.example` to `Local.xcconfig` and set `DEVELOPMENT_TEAM`.

## Layout

```
App/          SwiftUI app target, composition root
Packages/
  Core/         Models, protocols, mocks (CoreMocks)
  CloudClient/  Nextcloud login, WebDAV listing, downloads
  SyncEngine/   Progress, marker and metadata sync
  MoonImport/   Moon+ Reader progress import
  LibraryUI/    Library screens
  ReaderUI/     Reader screen (Readium)
```

## Contributing

Contributions are welcome once the foundation is in place.

Before you start work on a pull request, check whether an issue already covers it. If not, open one first so we can agree on the details before you write code.

Sign off your commits with `git commit -s` ([Developer Certificate of Origin](https://developercertificate.org/)). See [CONTRIBUTING.md](CONTRIBUTING.md) for details.

### AI-assisted contributions

Liliree is built with help from AI coding tools (Claude Code and Codex). AI-assisted contributions are welcome too, with a few rules:

- Say in your pull request if you used AI tools, and which ones
- Review and understand every line you submit. You're responsible for it, not the tool
- Test your changes on a device or simulator before opening a pull request
- Your DCO sign-off still applies: you confirm you have the right to submit the code

Pull requests that look unreviewed or untested will be closed.

## Reporting security issues

Please don't report security vulnerabilities in public issues.

Report them privately through GitHub: go to the **Security** tab of this repo and select **Report a vulnerability**. Include steps to reproduce and the version or commit you tested.

You'll get a reply as soon as possible. This is a side project, so response times may vary. See [SECURITY.md](SECURITY.md) for details.

## License

Liliree is licensed under the [GNU Affero General Public License v3.0 or later](LICENSE), with an App Store exception (see [COPYING.iOS](COPYING.iOS)).

The Liliree name and icon aren't covered by the license. See [TRADEMARK.md](TRADEMARK.md).

Liliree is an independent project and isn't affiliated with or endorsed by Nextcloud GmbH.
