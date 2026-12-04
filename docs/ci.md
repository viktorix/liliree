# CI speedup: what changed and why

A record of the December 2026 CI work on Liliree: what was slow, what we changed, why, and the results. Read this before changing `.github/workflows/`, `.github/actions/setup-build` or `scripts/test-packages.sh`.

## Summary

| | Before | After |
|---|---|---|
| PR run, all packages | 21.8 min | 6.6–8.6 min (with the `main` cache) |
| PR run, cold | 21.8 min | 11.8 min |
| Build app and all tests | — | ~45s cached, 2m25s cold |
| `xcodebuild` calls per run | 7 | 1 build, 1 test |
| Times Core compiles | 7 | 1 |
| Times Readium and NextcloudKit compile | 2 each | 1 each |
| Test dependency versions | Could differ from the app | Same as the app |

Three PRs: #30 (build once), #32 (warm the cache on `main`) and #34 (boot the simulator after the build). Runner variance is large: the same commit has varied by up to 2 min between runs.

## Starting point

CI ran on PRs only, on a GitHub-hosted macOS runner with a 25 min timeout. A `changes` job picked the packages to test. Changes to Core, the Xcode project, `Package.resolved`, workflows or scripts tested all six packages.

A full run took 17–22 min and came close to the timeout. The handoff doc said package tests were most of it. That turned out to be wrong: the packages have about 117 unit tests, and they run in seconds. Compiling was almost all of the time.

## What the audit found

### 1. Seven separate builds, no reuse

CI called `xcodebuild` once to build the app, then once per package in `scripts/test-packages.sh`. Each call got its own DerivedData folder, so nothing compiled in one call was reused by the next:

- Core compiled 7 times: the app and all six packages depend on it.
- Readium (`swift-toolkit`) and its dependencies (SwiftSoup, Fuzi, GCDWebServer, ZIPFoundation, CryptoSwift, SQLite.swift, DifferenceKit) compiled twice: once for the app, once for ReaderUI.
- NextcloudKit, Alamofire and the other dependencies of CloudClient compiled twice: once for the app, once for CloudClient.
- Dependencies resolved 7 times.

### 2. The cache didn't cover the expensive part

CI cached `~/Library/Caches/org.swift.swiftpm`, which only holds git clones. Each package still resolved and compiled from scratch inside its own DerivedData folder.

### 3. Tests could use different dependency versions than the app

`-onlyUsePackageVersionsFromResolvedFile` applied only to the app build. The packages have no `Package.resolved` of their own (it's gitignored), and ReaderUI asks for Readium `from: "3.11.1"`. So the ReaderUI tests could resolve a newer Readium than the app ships with.

### 4. Smaller items

- `xcode-version: latest-stable` meant a runner image update could change Xcode without notice.
- The simulator booted on the first test call, not in parallel with the build.
- The build also generated a code index, which CI doesn't need.

## Change 1: build once (#30)

**What changed**

- **`Liliree.xctestplan`** holds all six package test targets. The `Liliree` scheme's Test action points at it. `project.pbxproj` was not changed.
- **`scripts/test-packages.sh`** runs one `xcodebuild build-for-testing` on the `Liliree` scheme, then `test-without-building` with `-only-testing:<Package>Tests` for each requested package.
  - It builds with `-onlyUsePackageVersionsFromResolvedFile`, no signing and no index store.
  - The interface stayed the same: no arguments still means all packages.
  - It added `--build-only`, used when no package changed. An empty argument list already meant "all packages".
- **`ci.yml`**:
  - Removed the separate "Build app" step, because `build-for-testing` builds the app.
  - Pinned Xcode to 26.6, the version the `macos-26` image provides.
  - Cached DerivedData, about 580 MB, keyed on the Xcode version and a hash of `Package.resolved` and the `Package.swift` files.
  - Booted the simulator in the background before the build.

**Why this approach**

- One build compiles every module once, and tests reuse it.
- The test plan lives in the scheme file, so `project.pbxproj` didn't need to change. Under the agent rules, a `project.pbxproj` change would have needed its own PR.
- Building through the app scheme makes tests use the app's resolved versions, which fixed finding 3 without extra work.

**Results**

| Run | Job total |
|---|---|
| Before, all packages | 21.8 min |
| After, cold | 11.9 min |
| After, with cache (three runs) | 6.9, 10.7 and 6.5 min |

The 10.7 min run was most likely macOS runner variance. It hasn't repeated.

**What it left open:** GitHub only lets a PR read caches saved on its own branch or on `main`. CI never ran on `main`, so every new PR started cold, at about 12 min. And each PR saved its own 580 MB cache that no other PR could use.

## Change 2: warm the cache on `main` (#32)

**What changed**

- **`.github/actions/setup-build`** is a composite action that both workflows use. It:
  - pins Xcode
  - prints the toolchain
  - computes the cache keys
  - restores DerivedData
- **Cache keys** are built in three layers, and a restore uses the newest match:
  - `deriveddata-<os>-xcode<version>-` (prefix)
  - prefix + dependency hash
  - prefix + dependency hash + commit SHA (full key)
- **`warm-cache.yml`** runs on pushes to `main`, plus a manual trigger. It:
  - skips docs-only merges
  - cancels an older run when merges come back to back
  - builds only, then saves the cache under the full key
- **`ci.yml`**:
  - PRs restore only, and never save.
  - The log shows which key was restored.

**Why this approach**

- **Commit SHA in the key:** `actions/cache` saves only when the key misses. With a key based only on dependencies, the first cache would never be refreshed as app and package code moved on. With the SHA, every merge saves a fresh cache.
- **PRs don't save:** a PR's cache can't be used by any other PR, and it counts toward the repo's 10 GB cache limit. Old `main` entries get evicted on their own.
- **One shared action:** the Xcode version and cache key are defined once, so the two workflows can't drift apart. Mismatched keys or paths would silently break restores.
- **Build-only on `main`:** tests still run on PRs only. The `main` job compiles and caches, so the rule became "tests run on PRs only" rather than "CI runs on PRs only".

**Results**

| Run | Time |
|---|---|
| #32's own PR run, cold (no `main` cache yet) | 11m47s |
| Warm-cache job on `main`, cold (no cache existed) | 3m35s, of which `xcodebuild build-for-testing` took 2m25s |
| PR run restoring the `main` cache | 6m52s |

- The PR run restored the exact key the `main` job saved, so cache selection works as designed.
- The Xcode part of the key reads `xcode26.6.0`: `setup-xcode` reports the full version, and bumping Xcode starts a fresh cache as intended.
- #30's PR cache (576 MiB) was deleted. #32 never saved one. The only DerivedData cache is the one on `main` (~531 MiB).

**What the timing showed:** the `main` job built everything cold in 2m25s, but PR builds took 3.5 min with the cache and 7.8 min without it. The difference: PR runs booted the simulator in the background during the build, and the `main` job didn't. #34 confirmed that the boot was slowing the build.

## Change 3: boot the simulator after the build (#34)

**What we measured first**

- The test plan sets no parallelization, and all tests use Swift Testing, so Xcode wasn't cloning simulators. Turning parallel testing off was dropped from the experiment.
- In the existing PR runs, the test phase took 2.5–3 min, and the tests themselves took seconds. Most of it was waiting for the simulator, installing and launching.

**Experiment:** three commits on one PR, each run twice, all restoring the same `main` cache.

| Commit | Total | Build | Boot wait | Test |
|---|---|---|---|---|
| 1: phase timings only | 8m59s, 8m37s | 300s, 290s | not timed | 162s, 156s |
| 2: wait for the boot before testing | 9m22s, 11m13s | 349s, 322s | 14s, 15s | 130s, 224s |
| 3: no background boot; boot after the build | 8m37s, 6m37s | 51s, 41s | 146s, 95s | 244s, 193s |

**What changed**

- `ci.yml` no longer boots the simulator in the background.
- `scripts/test-packages.sh` boots it after the build with `xcrun simctl bootstatus -b`.
- The script prints each phase's time (simulator pick, build, boot wait, test) as a notice in the run summary.

**Why:** with the boot running alongside it, a cached build took about 5 min. Without it, the same build took under 1 min. The cache had been working all along; the boot was hiding it. Booting after the build adds 1.5–2.5 min of its own, but the total still dropped by about 2 min on average compared with commit 2.

**What's left in a ~7 min run:** about 45s of build, 1.5–2.5 min of simulator boot, 3–4 min of test step (mostly installing and launching, not the tests) and about 1 min of setup, including a 40–55s simulator pick.

## Options considered and not taken

| Option | Why not |
|---|---|
| Run logic-only packages (Core, SyncEngine, MoonImport, CloudClient) with `swift test` on the macOS host | Building once removed most of the gain. It would also mean testing those packages in two different ways |
| Keep one test step per package, sharing one DerivedData path | Separate package builds don't reuse each other's outputs reliably. The test plan is simpler |
| Cache DerivedData keyed on dependencies only | It never refreshes once the key exists (see #32) |
| Let PRs keep saving caches | Other PRs can't use them, and they take up the 10 GB limit |
| Turn parallel testing off (`-parallel-testing-enabled NO`) | No clones to avoid: the test plan sets no parallelization and the tests use Swift Testing |
| Boot the simulator during the build | It competes with the build for CPU. Measured in #34 |
| Xcode Cloud | GitHub Actions keeps CI next to the repo, and macOS runners are free for public repos |

## How to maintain it

- **Bumping Xcode:** change the version in `.github/actions/setup-build` only. The next run on `main` builds cold (about 3.5 min) and saves a new cache.
- **Job names:** branch protection requires `Detect changes` and `Build app and test packages` by name. Renaming either job blocks every PR.
- **Cache paths:** the path list in `setup-build` must match the save step in `warm-cache.yml` exactly. Otherwise restores silently miss.
- **A slow PR run:** check the phase notices in the run summary first. Then check the "Show restored cache" line. "Nothing, cold build" means `main` has no cache for that Xcode version, or the warm-cache job failed or hasn't run since the last cache was evicted.
- **Cache size:** about 580 MB per entry. That leaves room for about 15 entries under the 10 GB limit before GitHub evicts the oldest.

## Open items

- **Test step overhead (3–4 min):** not explained yet. A result bundle (`-resultBundlePath`) would show time per test target. Worth doing only if CI time becomes a problem again.
- **Simulator boot (1.5–2.5 min):** a simulator the runner image already booted would remove it, if the image ships one. Not checked.
- **Xcode gap:** CI builds with Xcode 26.6, and the Mac builds with 27.2. Code that builds locally can fail in CI if it uses something only Xcode 27 has. Move CI to Xcode 27 once a runner image offers it.
