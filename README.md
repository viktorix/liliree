# Liliree

Minimalist iOS ebook reader (EPUB and PDF) for people who keep their books on their own Nextcloud server.

See [SPEC.md](SPEC.md) for scope, design rules and architecture, and [CONTRIBUTING.md](CONTRIBUTING.md) to contribute.

## Build

Requires Xcode 16 or later and iOS 18.

- Open `Liliree.xcodeproj` and run the `Liliree` scheme.
- Run all package tests on a simulator: `scripts/test-packages.sh` (or name packages: `scripts/test-packages.sh Core ReaderUI`).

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

## License

GPLv3 or later, with an App Store exception. See [LICENSE](LICENSE) and [COPYING.iOS](COPYING.iOS).
