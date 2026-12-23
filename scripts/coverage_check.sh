#!/usr/bin/env bash
# Coverage gate for SudoCommander (adaptation of the Swift_Professional_Template
# to xcodebuild/xccov instead of SwiftPM/llvm-cov).
#
# A RATCHET model instead of the template's phase gates: SudoCommander is an
# existing project. Why the gate measures the WHOLE app target and not logic
# and UI separately is explained in docs/adr/0007-coverage-gate-stays-on-app-target.md
# (in short: the logic layer is measurably WORSE covered than the UI — a
# separate gate would add no insight).
#
# Baseline v0.7.055: 35.69 %. Raised to 37 % on 2026-08-08 and to 50 % on
# 2026-09-25 (measured at v0.7.122: 53.26 %).
# The gate may NEVER be lowered, only raised — changes to GATE need a code
# review.
#
# Usage:
#   ./scripts/coverage_check.sh            # checks against the gate
#   ./scripts/coverage_check.sh --report   # target overview
#   ./scripts/coverage_check.sh --files    # per file, largest gaps first
#
# Requires a previous test run with coverage:
#   just test-coverage
set -euo pipefail

GATE=50   # percent, ratchet — do NOT lower (see METHODOLOGY.md §3, ADR 0007)

cd "$(dirname "$0")/.."

XCRESULT=$(ls -td .DerivedData/Logs/Test/*.xcresult 2>/dev/null | head -1 || true)
if [ -z "$XCRESULT" ]; then
    echo "✗ No .xcresult found — run 'just test-coverage' first."
    exit 1
fi

REPORT=$(xcrun xccov view --report --only-targets "$XCRESULT")

if [ "${1:-}" = "--report" ]; then
    echo "$REPORT"
    exit 0
fi

# Per file, sorted by untested lines — shows where additional tests help
# most instead of starting anywhere (ADR 0007).
if [ "${1:-}" = "--files" ]; then
    printf "%8s  %8s  %s\n" "untested" "Coverage" "File"
    xcrun xccov view --report "$XCRESULT" \
        | grep -E "^    /.*/SudoCommander/.*\.swift " \
        | sed -E "s|^ +.*/([^/]+\.swift) +([0-9.]+)% \(([0-9]+)/([0-9]+)\).*|\3 \4 \2 \1|" \
        | awk "{printf \"%8d  %7.1f%%  %s\\n\", \$2-\$1, \$3, \$4}" \
        | sort -rn
    exit 0
fi

# The app target's line: "0  SudoCommander.app  30  35.69% (6513/18250)"
LINE=$(echo "$REPORT" | grep "SudoCommander.app" || true)
if [ -z "$LINE" ]; then
    echo "✗ App target not found in the coverage report:"
    echo "$REPORT"
    exit 1
fi

PCT=$(echo "$LINE" | grep -oE '[0-9]+\.[0-9]+%' | head -1 | tr -d '%')
PCT_INT=${PCT%%.*}

echo "Coverage SudoCommander.app: ${PCT}%  (Gate: ≥ ${GATE}%)"
if [ "$PCT_INT" -lt "$GATE" ]; then
    echo "✗ Coverage gate missed — write more tests, do NOT lower the gate."
    exit 1
fi
echo "✓ Coverage gate met."
