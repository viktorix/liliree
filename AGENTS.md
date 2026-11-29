# Instructions for Codex

Read `SPEC.md` first. It's the source of truth for scope, design rules, and architecture. Status is in `STATUS.md`.

## What you own

- `CloudClient`, `SyncEngine`, `MoonImport`.
- Don't edit `App`, `LibraryUI` or `ReaderUI`. Claude Code owns those.
- `Core` is shared. Change it only in a small, separate pull request, merged before dependent work.
- Only `CloudClient` imports NextcloudKit. Everything else uses the `Core` protocols.

**Phase 0 exception:** one agent sets up the whole project (project, all packages, CI, `Core` models, protocols and mocks, Readium check). The ownership split starts in phase 1.

## How to work

- Work on a feature branch, never directly on `main`. Open small pull requests.
- Commit with a DCO sign-off: `git commit -s`.
- Open pull requests as drafts while you're still working. Mark them ready for review (`gh pr ready`) only when local builds and tests pass. CI doesn't run on drafts.
- Build and run the package tests before opening a pull request. Use MobileBuildMCP for builds and tests.
- Write unit tests for every package you own (see `SPEC.md` section 8). `MoonImport` tests use the real fixtures in `Packages/MoonImport/Tests/MoonImportTests/Fixtures`.
- Never modify book files. All app state goes in the sync folder as JSON (see `SPEC.md` section 4).
- Changes to `Liliree.xcodeproj/project.pbxproj` go in their own small PR, merged before dependent work. Don't change the project file in a feature PR if the other agent has an open PR that touches it.

## When you finish a task

Update your packages' bullets in `STATUS.md` with what's done and anything blocking. Don't edit the other agent's bullets.
