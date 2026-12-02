#!/usr/bin/env bash
# Builds the app and all package test targets once, then runs package tests on an iOS simulator.
# Usage: scripts/test-packages.sh [Package ...]   (no arguments: all packages)
#        scripts/test-packages.sh --build-only    (build the app and tests, run nothing)
# Set SIMULATOR_ID to pick a simulator; otherwise the first available iPhone is used.
# Set DERIVED_DATA to change where build products go (default: .build/DerivedData).
#
# Everything builds from the Liliree scheme, whose test plan (Liliree.xctestplan) holds every
# package's test target. One build shares Core and third-party dependencies between the app and
# the tests, and uses the app's Package.resolved.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
all=(Core CloudClient SyncEngine MoonImport LibraryUI ReaderUI)

packages=()
if [ "${1:-}" = "--build-only" ]; then
  shift
  if [ $# -gt 0 ]; then
    echo "error: --build-only takes no packages" >&2
    exit 2
  fi
elif [ $# -eq 0 ]; then
  packages=("${all[@]}")
else
  packages=("$@")
fi

for package in ${packages[@]+"${packages[@]}"}; do
  if [ ! -f "$root/Packages/$package/Package.swift" ]; then
    known=$(cd "$root/Packages" && ls -d -- */ | tr -d / | xargs)
    echo "error: unknown package '$package'. Known packages: $known" >&2
    exit 2
  fi
done

# Runs a command and prints how long it took as a GitHub Actions notice, even if it fails.
timed() {
  local name=$1 start=$SECONDS status=0
  shift
  "$@" || status=$?
  echo "::notice::$name took $((SECONDS - start))s"
  return "$status"
}

start=$SECONDS
sim="${SIMULATOR_ID:-$("$root/scripts/simulator-id.sh")}"
echo "::notice::Simulator pick took $((SECONDS - start))s"
derived_data="${DERIVED_DATA:-$root/.build/DerivedData}"
echo "Using simulator $sim"
echo "Using DerivedData $derived_data"

common=(
  -project "$root/Liliree.xcodeproj"
  -scheme Liliree
  -destination "platform=iOS Simulator,id=$sim"
  -derivedDataPath "$derived_data"
  -onlyUsePackageVersionsFromResolvedFile
  -skipPackagePluginValidation
  -quiet
)

echo "::group::Build app and tests"
timed "Build" xcodebuild build-for-testing "${common[@]}" \
  CODE_SIGNING_ALLOWED=NO \
  COMPILER_INDEX_STORE_ENABLE=NO
echo "::endgroup::"

if [ ${#packages[@]} -eq 0 ]; then
  echo "No packages to test."
  exit 0
fi

only=()
for package in "${packages[@]}"; do
  only+=("-only-testing:${package}Tests")
done

# Wait for the simulator to finish booting (CI starts it in the background), so the boot isn't
# counted as test time.
echo "::group::Wait for simulator"
timed "Simulator boot wait" xcrun simctl bootstatus "$sim" -b
echo "::endgroup::"

echo "::group::Test ${packages[*]}"
timed "Test" xcodebuild test-without-building "${common[@]}" "${only[@]}"
echo "::endgroup::"
