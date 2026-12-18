#!/usr/bin/env bash
set -euo pipefail

readonly VERSION="${1:?usage: $0 N.N.N}"
readonly SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SOURCE_ROOT="$(cd "$SCRIPT_DIRECTORY/.." && pwd -P)"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "invalid release version: $VERSION" >&2
  exit 1
fi

AGENT_VERSION="$("$SCRIPT_DIRECTORY/current-release-version.sh")"
CHANGELOG_VERSION="$(
  ruby -e '
    text = File.read(ARGV.fetch(0))
    version = text[/^## Version (\S+)\s*$/, 1]
    abort "CHANGELOG.md has no current Version heading" unless version
    puts version
  ' "$SOURCE_ROOT/CHANGELOG.md"
)"
XCODE_MARKETING_VERSIONS="$(
  ruby -e '
    text = File.read(ARGV.fetch(0))
    versions = text.scan(/MARKETING_VERSION\s*=\s*([^;\s]+)\s*;/).flatten.uniq.sort
    abort "Xcode MARKETING_VERSION not found" if versions.empty?
    puts versions.join(",")
  ' "$SOURCE_ROOT/Backtrace.xcodeproj/project.pbxproj"
)"

for source_and_value in \
  "LibInfo.backtraceVersion:$AGENT_VERSION" \
  "CHANGELOG.md:$CHANGELOG_VERSION" \
  "Xcode MARKETING_VERSION:$XCODE_MARKETING_VERSIONS"; do
  source="${source_and_value%%:*}"
  value="${source_and_value#*:}"
  if [[ "$value" != "$VERSION" ]]; then
    echo "release version mismatch: tag=$VERSION source=$source value=$value" >&2
    exit 1
  fi
done

echo "validated release version $VERSION"
