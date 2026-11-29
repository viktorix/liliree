# Instructions for Claude Code

Read `SPEC.md` first. It's the source of truth for scope, design rules, and architecture. Status is in `STATUS.md`.

## What you own

- `App`, `LibraryUI`, `ReaderUI`.
- Don't edit `CloudClient`, `SyncEngine` or `MoonImport`. Codex owns those.
- `Core` is shared. Change it only in a small, separate pull request, merged before dependent work.

**Phase 0 exception:** one agent sets up the whole project (project, all packages, CI, `Core` models, protocols and mocks, Readium check). The ownership split starts in phase 1.

## How to work

- Work on a feature branch, never directly on `main`. Open small pull requests.
- Commit with a DCO sign-off: `git commit -s`.
- Don't add Claude Code session links (`Claude-Session:` lines or `claude.ai/code/session_...` URLs) to commit messages or pull request descriptions.
- Open pull requests as drafts while you're still working. Mark them ready for review (`gh pr ready`) only when local builds and tests pass. CI doesn't run on drafts.
- Build and test before opening a pull request. Use MobileBuildMCP to build, run the simulator, and take screenshots to check UI work.
- Depend on `Core` protocols and mocks, not on other packages' implementations.
- Follow the design rules in `SPEC.md` section 2. Apple Books is the reference. When in doubt, leave it out.
- Changes to `Liliree.xcodeproj/project.pbxproj` go in their own small PR, merged before dependent work. Don't change the project file in a feature PR if the other agent has an open PR that touches it.

## When you finish a task

Update your packages' bullets in `STATUS.md` with what's done and anything blocking. Don't edit the other agent's bullets.
