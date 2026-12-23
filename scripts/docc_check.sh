#!/bin/bash
# DocC gate (ADR 0016): builds the documentation of the app target and fails
# on any DocC warning — broken ``Symbol`` links, documented parameters that
# do not exist, malformed markup. Coverage and style are NOT checked.
#
# Usage: scripts/docc_check.sh [derivedDataPath]   (default: .DocCDerivedData)
set -euo pipefail
cd "$(dirname "$0")/.."

DERIVED="${1:-.DocCDerivedData}"
LOG="$(mktemp -t docc-check)"
trap 'rm -f "$LOG"' EXIT

if xcodebuild docbuild \
    -project SudoCommander.xcodeproj \
    -scheme SudoCommander \
    -configuration Debug \
    -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO \
    OTHER_DOCC_FLAGS="--warnings-as-errors" >"$LOG" 2>&1; then
    echo "docc_check: OK — documentation builds without warnings."
else
    echo "docc_check: FAILED — DocC reported problems:" >&2
    # With --warnings-as-errors every DocC finding is an "error:" line; compiler
    # warnings of the same build stay out of the report.
    grep -E " error: " "$LOG" | grep -vE "^\s*\|" | sort -u | head -40 >&2 || true
    echo "(full log: rerun xcodebuild docbuild without the gate)" >&2
    exit 1
fi
