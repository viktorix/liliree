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

# Boot the simulator, or wait for a boot already in progress, so the boot isn't counted as test
# time.
echo "::group::Boot simulator"
timed "Simulator boot wait" xcrun simctl bootstatus "$sim" -b
echo "::endgroup::"

# -quiet hides assertion messages, so the run writes a result bundle; on failure, its failing
# tests are printed with their messages and source lines.
result_bundle="$derived_data/TestResults.xcresult"
# Reads `xcresulttool get test-results tests` JSON and prints each failing test with its messages.
read -r -d '' print_failures <<'PY' || true
import json
import sys


def location(node):
    source = node.get("sourceLocation") or {}
    path, line = source.get("filePath"), source.get("lineNumber")
    return f"{path}:{line}" if path and line is not None else None


def walk(node, path, failures):
    name = node.get("name", "")
    if node.get("nodeType") == "Test Case" and node.get("result") == "Failed":
        messages = []
        for child in node.get("children", []):
            if child.get("nodeType") == "Failure Message":
                where = location(child)
                messages.append(f"{where}: {child.get('name', '')}" if where else child.get("name", ""))
        failures.append((node.get("nodeIdentifier") or "/".join(path + [name]), messages))
    for child in node.get("children", []):
        walk(child, path + [name] if node.get("nodeType") in ("Test Suite", "Unit test bundle") else path, failures)


def main():
    report = json.load(sys.stdin)
    failures = []
    for node in report.get("testNodes", []):
        walk(node, [], failures)
    if not failures:
        print("The result bundle lists no failing tests.")
        return
    for test, messages in failures:
        print(f"✘ {test}")
        for message in messages or ["(no failure message)"]:
            for i, line in enumerate(message.splitlines() or [""]):
                print(("    " if i == 0 else "      ") + line)


if __name__ == "__main__":
    main()
PY
rm -rf "$result_bundle"

echo "::group::Test ${packages[*]}"
test_status=0
timed "Test" xcodebuild test-without-building "${common[@]}" "${only[@]}" \
  -resultBundlePath "$result_bundle" || test_status=$?
echo "::endgroup::"

if [ "$test_status" -ne 0 ]; then
  echo "::group::Failing tests"
  if [ -d "$result_bundle" ]; then
    xcrun xcresulttool get test-results tests --path "$result_bundle" --compact \
      | python3 -I -c "$print_failures" \
      || echo "Couldn't read the failures from $result_bundle."
  else
    echo "No result bundle at $result_bundle."
  fi
  echo "::endgroup::"
  exit "$test_status"
fi
