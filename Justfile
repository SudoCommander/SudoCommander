# Justfile — canonical commands for SudoCommander, an Xcode app project
# (no SwiftPM: the app bundle, Info.plist and assets need xcodebuild).
# Installation: brew install just
# Usage: just <recipe>

# Shared Xcode settings: DerivedData inside the repo, so `just clean` removes
# it; signing happens only in the release scripts.
xcb := "xcodebuild -project SudoCommander.xcodeproj -scheme SudoCommander -derivedDataPath .DerivedData CODE_SIGNING_ALLOWED=NO"

# Default: list the available recipes
default:
    @just --list

# Setup after git clone: check the tools and install the pre-commit hooks
bootstrap:
    @./scripts/bootstrap.sh

# Install the local pre-commit hooks (once after cloning)
hooks:
    pre-commit install

# Run pre-commit over ALL files (not only the staged ones)
hooks-all:
    pre-commit run --all-files

# Auto-format with swift-format — deliberately NOT part of `check`/`prepush`,
# rationale in docs/adr/0002-no-swift-format-gate.md. Use it for new files:
#   just format SudoCommander/NewFile.swift
format +PATHS="SudoCommander SudoCommanderTests":
    xcrun swift-format format --in-place --recursive {{PATHS}}

# Format check — informational, NOT a gate (see ADR 0002). The leading `-`
# keeps findings from aborting just.
format-check +PATHS="SudoCommander SudoCommanderTests":
    -xcrun swift-format lint --strict --recursive {{PATHS}}

# Lint (swiftlint, configuration in .swiftlint.yml).
# No --strict: warnings are tolerated, only errors fail — identical to CI.
lint:
    swiftlint lint --quiet

# Auto-fix for lint-fixable violations
lint-fix:
    swiftlint --fix

# Debug build
build:
    {{xcb}} -configuration Debug build

# Tests (without coverage — the fastest way to a green check)
test:
    {{xcb}} test -destination 'platform=macOS'

# Tests WITH code coverage (input for coverage-report/-check)
test-coverage:
    {{xcb}} test -destination 'platform=macOS' -enableCodeCoverage YES

# Coverage report of the app target (needs a prior test-coverage run)
coverage-report +ARGS="--report":
    @./scripts/coverage_check.sh {{ARGS}}

# Check coverage against the ratchet gate — exit ≠ 0 below the threshold.
# The gate is HARD-CODED in scripts/coverage_check.sh (raise only, never lower —
# METHODOLOGY §3).
coverage-check:
    @./scripts/coverage_check.sh

# Full check chain — after every change / before every commit
check: lint test release-script-tests
    @echo "✓ All checks passed."

# Security scan: secrets in the repo (also runs in CI)
security:
    gitleaks detect --source . --verbose --no-banner --redact

# Before pushing — strict full check incl. coverage gate and secrets.
# (No osv-scanner: SudoCommander has no external dependencies.)
prepush: lint test-coverage coverage-check catalog-check docc-check release-script-tests security
    @echo "✓ Ready to push."

# DocC gate (ADR 0016): build the documentation; every DocC warning fails
# (broken ``Symbol`` links, misnamed parameters, malformed markup).
docc-check:
    ./scripts/docc_check.sh

# Catalog gate (ADR 0009): compiler-extracted keys vs. Localizable.xcstrings.
# Catches the silent error class "key without a catalog entry stays untranslated".
catalog-check:
    python3 scripts/catalog_check.py

# Failure-injection tests of release staging, signing and notarization gates.
release-script-tests:
    python3 -m unittest discover -s scripts/tests -v

# Build the release artifacts (Apple Silicon app + DMG)
release-build:
    ./build_release_app.sh && cat dist/build_status.txt
    ./build_dmg.sh

# Current app version (MARKETING_VERSION from the Xcode project)
version:
    @grep -m1 'MARKETING_VERSION' SudoCommander.xcodeproj/project.pbxproj | grep -oE '[0-9]+\.[0-9]+\.[0-9]+'

# Remove build artifacts
clean:
    rm -rf .DerivedData .ReleaseDerivedData dist
