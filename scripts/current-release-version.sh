#!/usr/bin/env bash
set -euo pipefail

readonly ROOT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

ruby - "$ROOT_DIRECTORY/Sources/Features/Attributes/DefaultAttributes.swift" <<'RUBY'
text = File.read(ARGV.fetch(0))
lib_info = text[/^struct LibInfo\b.*?^}/m]
match = lib_info&.match(/^\s*(?:let|var)\s+backtraceVersion\s*=\s*"([^"]+)"/)
abort "LibInfo.backtraceVersion not found" unless match
puts match[1]
RUBY
