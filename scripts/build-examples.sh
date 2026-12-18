#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
case "${1:-}" in
    ios)  destination="generic/platform=iOS Simulator"; schemes=(Example-iOS Example-iOS-ObjC) ;;
    mac)  destination="platform=macOS"; schemes=(Example-macOS-ObjC) ;;
    tvos) destination="generic/platform=tvOS Simulator"; schemes=(Example-tvOS) ;;
    *) echo "Usage: $0 ios|mac|tvos" >&2; exit 64 ;;
esac

for scheme in "${schemes[@]}"; do
    xcodebuild -workspace Backtrace.xcworkspace -scheme "$scheme" \
        -onlyUsePackageVersionsFromResolvedFile -destination "$destination" \
        CODE_SIGNING_ALLOWED=NO build
done
