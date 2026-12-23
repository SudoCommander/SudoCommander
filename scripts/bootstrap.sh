#!/usr/bin/env bash
# Setup after `git clone` — checks the tools and installs the pre-commit hooks.
# Idempotent: running it repeatedly is harmless.
# Exits with 1 if a REQUIRED tool is missing or unusable.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "→ SudoCommander — setting up the development environment"
echo

fail=0

check_xcode() {
    # `xcode-select -p` alone is NOT enough: it also succeeds when only the
    # Command Line Tools are installed. Building the app targets needs the
    # full Xcode — so actually run xcodebuild.
    if ! xcodebuild -version >/dev/null 2>&1; then
        echo "✗ xcodebuild is not usable."
        if [ "$(xcode-select -p 2>/dev/null || true)" = "/Library/Developer/CommandLineTools" ]; then
            echo "  Only the Command Line Tools are active. The full Xcode is needed:"
            echo "    sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
        else
            echo "  Install Xcode from the App Store and launch it once."
        fi
        fail=1
        return
    fi
    echo "✓ $(xcodebuild -version | head -1) ($(xcode-select -p))"
}

check_tool() {   # $1 = command, $2 = brew formula, $3 = required|optional
    if command -v "$1" >/dev/null 2>&1; then
        echo "✓ $1"
        return
    fi
    if [ "$3" = "required" ]; then
        echo "✗ $1 is missing — install with: brew install $2"
        fail=1
    else
        echo "· $1 is missing (optional) — brew install $2"
    fi
}

check_xcode
check_tool just just required
check_tool swiftlint swiftlint required
check_tool gitleaks gitleaks required
check_tool pre-commit pre-commit required
check_tool gh gh optional

echo
if command -v pre-commit >/dev/null 2>&1; then
    if pre-commit install >/dev/null 2>&1; then
        echo "✓ pre-commit hooks installed"
    else
        echo "✗ 'pre-commit install' failed — the hooks are NOT active."
        fail=1
    fi
fi

echo
if [ "$fail" -ne 0 ]; then
    echo "✗ Setup incomplete — see the items above."
    exit 1
fi

echo "✓ Ready. Next steps:"
echo "    just check     # SwiftLint + tests"
echo "    just prepush   # additionally coverage gate + gitleaks"
