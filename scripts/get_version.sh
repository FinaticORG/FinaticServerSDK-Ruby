#!/usr/bin/env bash
# Print the SDK version (source of truth: config/openapi-generator.yaml gemVersion -> lib/finatic_server/version.rb).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
sed -n "s/^  VERSION = '\(.*\)'$/\1/p" "$ROOT/lib/finatic_server/version.rb"
