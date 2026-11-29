#!/usr/bin/env bash
# Runs package tests on an iOS simulator.
# Usage: scripts/test-packages.sh [Package ...]   (no arguments: all packages)
# Set SIMULATOR_ID to pick a simulator; otherwise the first available iPhone is used.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
packages=("$@")
if [ ${#packages[@]} -eq 0 ]; then
  packages=(Core CloudClient SyncEngine MoonImport LibraryUI ReaderUI)
fi

for package in "${packages[@]}"; do
  if [ ! -f "$root/Packages/$package/Package.swift" ]; then
    known=$(cd "$root/Packages" && ls -d -- */ | tr -d / | xargs)
    echo "error: unknown package '$package'. Known packages: $known" >&2
    exit 2
  fi
done

sim="${SIMULATOR_ID:-$("$root/scripts/simulator-id.sh")}"
echo "Using simulator $sim"

for package in "${packages[@]}"; do
  cd "$root/Packages/$package"
  scheme="$package"
  if xcodebuild -list 2>/dev/null | grep -qx "        $package-Package"; then
    scheme="$package-Package"
  fi
  echo "::group::Test $package ($scheme)"
  xcodebuild test \
    -scheme "$scheme" \
    -destination "platform=iOS Simulator,id=$sim" \
    -skipPackagePluginValidation \
    -quiet
  echo "::endgroup::"
done
