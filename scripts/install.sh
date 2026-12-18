#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if ! command -v swiftlint >/dev/null || ! command -v fastlane >/dev/null; then
    brew bundle --no-upgrade
fi

xcodebuild -resolvePackageDependencies \
    -workspace Backtrace.xcworkspace \
    -scheme Backtrace-iOS-lib \
    -onlyUsePackageVersionsFromResolvedFile
