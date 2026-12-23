# Sourced ONLY by test_release_scripts.py via BASH_ENV in a temporary fixture.
# Real signing, builds, disk images and network requests never run in these tests.
# FAIL_STEP "localpath" leaves a source path of the build folder in the binary;
# "nodsym" builds without a dSYM.
function xcodebuild() {
    local products=.ReleaseDerivedData/Build/Products/Release
    mkdir -p "$products/SudoCommander.app/Contents/MacOS"
    touch "$products/SudoCommander.app/Contents/MacOS/SudoCommander"
    if [[ "${FAIL_STEP:-}" == localpath ]]; then
        printf '%s/SudoCommander/App.swift' "$PWD" > "$products/SudoCommander.app/Contents/MacOS/SudoCommander"
    fi
    [[ "${FAIL_STEP:-}" == nodsym ]] || mkdir -p "$products/SudoCommander.app.dSYM"
}
function /usr/bin/strip() {
    printf '%s\n' "strip $*" >> "$TEST_COMMAND_LOG"
}
function cp() {
    [[ "${FAIL_STEP:-}" != copy ]] || return 17
    command cp "$@"
}
function ln() {
    [[ "${FAIL_STEP:-}" != link ]] || return 17
    command ln "$@"
}
function /usr/bin/codesign() {
    printf '%s\n' "$*" >> "$TEST_COMMAND_LOG"
    [[ "${FAIL_STEP:-}" != verify || "$1" != --verify ]] || return 17
    [[ "${FAIL_STEP:-}" != requirement || "$*" != *"-R="* ]] || return 17
    [[ "${FAIL_STEP:-}" != sign || "$*" != *"--sign "* ]] || return 17
}
function /usr/bin/git() {
    [[ "${FAIL_STEP:-}" != git-error ]] || return 128
    if [[ "$*" == *"config --local --get-all sudocommander.testSigningIdentity"* ]]; then
        [[ -n "$TEST_SIGNING_ID" ]] || return 1
        echo "$TEST_SIGNING_ID"
    else
        echo true
    fi
}
function /usr/bin/security() {
    printf '%s\n' "$*" >> "$TEST_COMMAND_LOG"
    [[ "${FAIL_STEP:-}" != missing-identity ]] || return 0
    printf '  1) %s "Developer ID Application: Example (TEST)"\n' "$TEST_SIGNING_ID"
}
function /usr/bin/ditto() {
    printf '%s\n' "ditto $*" >> "$TEST_COMMAND_LOG"
    touch "${@: -1}"
}
function /usr/bin/lipo() { echo arm64; }
function /usr/libexec/PlistBuddy() { echo 14.0; }
function /usr/bin/nm() { return 0; }
function /usr/bin/strings() { return 0; }
function hdiutil() {
    printf '%s\n' "hdiutil $*" >> "$TEST_COMMAND_LOG"
    if [[ "$1" == create ]]; then touch "${@: -1}"; fi
}
function xcrun() {
    printf '%s\n' "xcrun $*" >> "$TEST_COMMAND_LOG"
    if [[ "$1" == notarytool ]]; then
        if [[ "${FAIL_STEP:-}" == rejected ]]; then
            echo '{"status":"Invalid"}'
        else
            echo '{"status":"Accepted"}'
        fi
    fi
    # FAIL_STEP "staple" fails every `stapler staple`; "staple:SudoCommander.dmg"
    # fails only the call whose last argument has that file name.
    local target="${*: -1}"
    [[ "${FAIL_STEP:-}" != "${2:-}" ]] || return 17
    [[ "${FAIL_STEP:-}" != "${2:-}:${target##*/}" ]] || return 17
}
function /usr/sbin/spctl() {
    printf '%s\n' "spctl $*" >> "$TEST_COMMAND_LOG"
    return 0
}
