#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
WORKSPACE="$PROJECT_DIR/Backtrace.xcworkspace"
BACKTRACE_VERSION="${BACKTRACE_VERSION:-$("$PROJECT_DIR/scripts/current-release-version.sh")}"
"$PROJECT_DIR/scripts/validate-release-version.sh" "$BACKTRACE_VERSION"

BUILD_PATH="$(mktemp -d "${TMPDIR:-/tmp}/backtrace-archives.XXXXXXXX")"
trap 'rm -rf "$BUILD_PATH"' EXIT
WORKFLOW_XC_PATH="$BUILD_PATH/frameworks"
UNITY_WORKFLOW_XC_PATH="$BUILD_PATH/frameworks-unity/frameworks"
mkdir -p "$WORKFLOW_XC_PATH" "$UNITY_WORKFLOW_XC_PATH"

# Xcode compiles the package from source. Binary consumers also need Microsoft's
# static XCFramework at the same version. Update its checksum when changing the pin.
PLCRASH_VERSION="$(ruby -rjson -e '
  pins = JSON.parse(File.read(ARGV.fetch(0))).fetch("pins")
  version = pins.find { |pin| pin["identity"] == "plcrashreporter" }&.dig("state", "version")
  abort "Expected a PLCrashReporter version in Package.resolved" unless version&.match?(/\A\d+\.\d+\.\d+\z/)
  puts version
' "$WORKSPACE/xcshareddata/swiftpm/Package.resolved")"
PLCRASH_SHA256=9e7124d63316a5e354fdeec631a3d669b1eaa533d3767a0089a05ab0eedc02b5
PLCRASH_ZIP="$BUILD_PATH/PLCrashReporter.zip"
curl --fail --silent --show-error --location --retry 3 --output "$PLCRASH_ZIP" \
    "https://github.com/microsoft/plcrashreporter/releases/download/$PLCRASH_VERSION/PLCrashReporter-Static-$PLCRASH_VERSION.xcframework.zip"
printf '%s  %s\n' "$PLCRASH_SHA256" "$PLCRASH_ZIP" | shasum -a 256 -c -
unzip -q "$PLCRASH_ZIP" 'PLCrashReporter/CrashReporter.xcframework/*' 'PLCrashReporter/LICENSE.txt' -d "$WORKFLOW_XC_PATH"
cp -RP "$WORKFLOW_XC_PATH/PLCrashReporter" "$UNITY_WORKFLOW_XC_PATH/"

archive() {
    local platform="$1" name="$2" destination="$3"
    local archive_path="$BUILD_PATH/Backtrace-$name-lib.xcarchive"
    shift 3
    xcodebuild archive \
        -workspace "$WORKSPACE" \
        -onlyUsePackageVersionsFromResolvedFile \
        -scheme "Backtrace-$platform-lib" \
        -destination "$destination" \
        -archivePath "$archive_path" \
        -derivedDataPath "$BUILD_PATH/DerivedData" \
        -configuration Release \
        MARKETING_VERSION="$BACKTRACE_VERSION" \
        DEBUG_INFORMATION_FORMAT="dwarf-with-dsym" GCC_GENERATE_DEBUGGING_SYMBOLS=YES \
        BUILD_LIBRARY_FOR_DISTRIBUTION=YES SKIP_INSTALL=NO "$@"

    # Unlike a test build, the shipped framework must not rely on an Xcode-generated
    # dynamic package framework. The accompanying CrashReporter binary is static.
    local links
    links="$(otool -L "$archive_path/Products/Library/Frameworks/Backtrace.framework/Backtrace")"
    if grep -Eq '@rpath/CrashReporter|_PackageProduct\.framework/' <<< "$links"; then
        echo "Error: $name links a dynamic package framework that is absent from the archive" >&2
        exit 1
    fi
}

archive iOS iOS "generic/platform=iOS"
archive iOS iOS-Simulator "generic/platform=iOS Simulator"
archive iOS iOS-MacCatalyst "platform=macOS,variant=Mac Catalyst" SUPPORTS_MACCATALYST=YES
archive macOS macOS "platform=macOS"
archive tvOS tvOS "generic/platform=tvOS"
archive tvOS tvOS-Simulator "generic/platform=tvOS Simulator"

xcodebuild -create-xcframework \
    -archive "$BUILD_PATH/Backtrace-iOS-lib.xcarchive" -framework Backtrace.framework \
    -archive "$BUILD_PATH/Backtrace-iOS-Simulator-lib.xcarchive" -framework Backtrace.framework \
    -archive "$BUILD_PATH/Backtrace-iOS-MacCatalyst-lib.xcarchive" -framework Backtrace.framework \
    -archive "$BUILD_PATH/Backtrace-macOS-lib.xcarchive" -framework Backtrace.framework \
    -archive "$BUILD_PATH/Backtrace-tvOS-lib.xcarchive" -framework Backtrace.framework \
    -archive "$BUILD_PATH/Backtrace-tvOS-Simulator-lib.xcarchive" -framework Backtrace.framework \
    -output "$WORKFLOW_XC_PATH/Backtrace.xcframework"

# Both packages use identical iOS binaries.
xcodebuild -create-xcframework \
    -archive "$BUILD_PATH/Backtrace-iOS-lib.xcarchive" -framework Backtrace.framework \
    -archive "$BUILD_PATH/Backtrace-iOS-Simulator-lib.xcarchive" -framework Backtrace.framework \
    -output "$UNITY_WORKFLOW_XC_PATH/Backtrace.xcframework"

for framework_path in "$WORKFLOW_XC_PATH" "$UNITY_WORKFLOW_XC_PATH"; do
  if [ ! -d "$framework_path/Backtrace.xcframework" ]; then
    echo "Error: xcframework failed: $framework_path" >&2
    exit 1
  fi
done

# Trim only the Unity copy. The release job signs both XCFrameworks after this step.
python3 - "$UNITY_WORKFLOW_XC_PATH/PLCrashReporter/CrashReporter.xcframework" <<'PY'
import plistlib
import shutil
import sys
from pathlib import Path

xcframework = Path(sys.argv[1])
manifest_path = xcframework / "Info.plist"
with manifest_path.open("rb") as manifest_file:
    manifest = plistlib.load(manifest_file)

libraries = manifest["AvailableLibraries"]
unity_libraries = [
    library for library in libraries
    if library["SupportedPlatform"] == "ios"
    and library.get("SupportedPlatformVariant", "") in ("", "simulator")
]
if {library.get("SupportedPlatformVariant", "") for library in unity_libraries} != {"", "simulator"}:
    sys.exit("Error: Unity CrashReporter XCFramework requires iOS device and simulator slices")

for library in libraries:
    slice_path = xcframework / library["LibraryIdentifier"]
    if library not in unity_libraries:
        shutil.rmtree(slice_path)
    elif not (slice_path / library["LibraryPath"]).is_dir():
        sys.exit(f"Error: missing Unity CrashReporter framework: {slice_path}")

signature_path = xcframework / "_CodeSignature"
if signature_path.exists():
    shutil.rmtree(signature_path)
manifest["AvailableLibraries"] = unity_libraries
with manifest_path.open("wb") as manifest_file:
    plistlib.dump(manifest, manifest_file, sort_keys=False)
PY

# Replace only generated products once both packages have built successfully.
for folder in frameworks frameworks-unity/frameworks; do
    mkdir -p "$PROJECT_DIR/$folder"
    for product in Backtrace.xcframework PLCrashReporter; do
        rm -rf "$PROJECT_DIR/$folder/$product"
        mv "$BUILD_PATH/$folder/$product" "$PROJECT_DIR/$folder/"
    done
done
