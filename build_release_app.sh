#!/bin/bash
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR" || exit 1

DERIVED="$PROJECT_DIR/.ReleaseDerivedData"
DIST="$PROJECT_DIR/dist"
APP_SOURCE="$DERIVED/Build/Products/Release/SudoCommander.app"
DSYM_SOURCE="$APP_SOURCE.dSYM"
APP_TARGET="$DIST/SudoCommander.app"
LOG="$DIST/build.log"
STATUS_FILE="$DIST/build_status.txt"

test ! -L "$DIST"
mkdir -p "$DIST"
rm -f "$STATUS_FILE" "$LOG"
# A failed staging/verification step must never be turned into an OK build.
trap 'result=$?; printf "FAILED:command-%s-line-%s\n" "$result" "$LINENO" > "$STATUS_FILE"; exit "$result"' ERR

{
  echo "SudoCommander release build"
  echo "Project: $PROJECT_DIR"
  echo "Start: $(date)"
  echo

  source "$PROJECT_DIR/scripts/signing.sh"
  if ! configure_test_signing "$PROJECT_DIR"; then
    echo "FAILED:test-signing-identity" > "$STATUS_FILE"
    exit 4
  fi

  # Only replace the staging outputs. Keep numbered packages, test reports
  # and the active private app in dist/private-tests intact.
  rm -rf "$DERIVED" "$APP_TARGET" "$APP_TARGET.dSYM" "$DIST/dmg-stage"
  rm -f "$DIST/SudoCommander.dmg" "$DIST/dmg_status.txt" "$DIST/dmg-build.log" \
    "$DIST/SudoCommander-notarization.zip" "$DIST/notarization-app.json" "$DIST/notarization.json"

  # Product support policy: distribute and test only native Apple Silicon.
  xcodebuild \
    -project SudoCommander.xcodeproj \
    -scheme SudoCommander \
    -configuration Release \
    -derivedDataPath "$DERIVED" \
    -destination 'generic/platform=macOS' \
    ARCHS="arm64" \
    ENABLE_CODE_COVERAGE=NO \
    CLANG_ENABLE_CODE_COVERAGE=NO \
    CODE_SIGNING_ALLOWED=NO \
    build
  BUILD_STATUS=$?

  if [ "$BUILD_STATUS" -ne 0 ]; then
    echo
    echo "xcodebuild failed with status $BUILD_STATUS"
    echo "FAILED:$BUILD_STATUS" > "$STATUS_FILE"
    exit "$BUILD_STATUS"
  fi

  if [ ! -d "$APP_SOURCE" ]; then
    echo "App bundle not found: $APP_SOURCE"
    echo "FAILED:app-missing" > "$STATUS_FILE"
    exit 3
  fi

  cp -R "$APP_SOURCE" "$APP_TARGET"
  BINARY="$APP_TARGET/Contents/MacOS/SudoCommander"

  # The linker leaves a debug map in the symbol table: the absolute path of
  # every object file and source folder on the build machine. Remove it before
  # signing. The function names stay, and the dSYM keeps the full debug
  # information for crash reports; it is kept next to the app in dist/.
  /usr/bin/strip -S "$BINARY"
  if [ -d "$DSYM_SOURCE" ]; then
    cp -R "$DSYM_SOURCE" "$DIST/SudoCommander.app.dSYM"
  elif [ "${PUBLIC_RELEASE:-0}" = "1" ]; then
    echo "dSYM not found: $DSYM_SOURCE"
    echo "FAILED:dsym-missing" > "$STATUS_FILE"
    exit 12
  fi

  # Private builds use the configured Developer ID or ad-hoc signing.
  # A public release (PUBLIC_RELEASE=1)
  # needs DEVELOPER_ID_APPLICATION and NOTARY_KEYCHAIN_PROFILE: this script
  # signs, notarizes and staples the app, build_dmg.sh does the same for the DMG.
  # The hardened runtime is enabled in both modes, so the same bundle is used
  # by the notarization path instead of a separately built artifact.
  if [ "${PUBLIC_RELEASE:-0}" = "1" ] && [ -z "${DEVELOPER_ID_APPLICATION:-}" ]; then
    echo "PUBLIC_RELEASE=1 requires DEVELOPER_ID_APPLICATION"
    echo "FAILED:developer-id-missing" > "$STATUS_FILE"
    exit 4
  fi
  if [ "${PUBLIC_RELEASE:-0}" = "1" ] && [ -z "${NOTARY_KEYCHAIN_PROFILE:-}" ]; then
    echo "PUBLIC_RELEASE=1 requires NOTARY_KEYCHAIN_PROFILE"
    echo "FAILED:notary-profile-missing" > "$STATUS_FILE"
    exit 9
  fi

  if [ -n "${DEVELOPER_ID_APPLICATION:-}" ]; then
    /usr/bin/codesign --force --deep --options runtime --timestamp \
      --entitlements "$PROJECT_DIR/SudoCommander/SudoCommander.entitlements" \
      --sign "$DEVELOPER_ID_APPLICATION" "$APP_TARGET"
  else
    /usr/bin/codesign --force --deep --options runtime \
      --entitlements "$PROJECT_DIR/SudoCommander/SudoCommander.entitlements" --sign - "$APP_TARGET"
  fi
  SIGN_STATUS=$?
  if [ "$SIGN_STATUS" -ne 0 ]; then
    echo "Code signing failed with status $SIGN_STATUS"
    echo "FAILED:codesign-$SIGN_STATUS" > "$STATUS_FILE"
    exit "$SIGN_STATUS"
  fi

  /usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_TARGET"
  VERIFY_STATUS=$?
  if [ "$VERIFY_STATUS" -ne 0 ]; then
    echo "Code signature verification failed with status $VERIFY_STATUS"
    echo "FAILED:codesign-verify-$VERIFY_STATUS" > "$STATUS_FILE"
    exit "$VERIFY_STATUS"
  fi

  if [ -n "${DEVELOPER_ID_APPLICATION:-}" ]; then
    verify_developer_signature "$APP_TARGET"
  fi

  BUILT_ARCHS="$(/usr/bin/lipo -archs "$BINARY")"
  if [ "$BUILT_ARCHS" != "arm64" ]; then
    echo "Unexpected architecture: $BUILT_ARCHS (expected: arm64)"
    echo "FAILED:architecture-$BUILT_ARCHS" > "$STATUS_FILE"
    exit 5
  fi

  MINIMUM_SYSTEM_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP_TARGET/Contents/Info.plist")"
  if [ "$MINIMUM_SYSTEM_VERSION" != "14.0" ]; then
    echo "Unexpected minimum version: $MINIMUM_SYSTEM_VERSION (expected: 14.0)"
    echo "FAILED:min-macos-$MINIMUM_SYSTEM_VERSION" > "$STATUS_FILE"
    exit 6
  fi

  if /usr/bin/nm -a "$BINARY" 2>/dev/null | /usr/bin/grep '__llvm_profile' > /dev/null; then
    echo "Release binary contains unexpected coverage instrumentation"
    echo "FAILED:coverage-instrumentation" > "$STATUS_FILE"
    exit 7
  fi
  if /usr/bin/strings "$BINARY" | /usr/bin/grep -E '__llvm_profile|LLVM_PROFILE_FILE|default\.profraw' > /dev/null; then
    echo "Release binary contains unexpected coverage runtime references"
    echo "FAILED:coverage-runtime" > "$STATUS_FILE"
    exit 7
  fi
  if /usr/bin/find "$APP_TARGET" -name 'default.profraw' -print -quit | /usr/bin/grep -q .; then
    echo "Release app contains default.profraw"
    echo "FAILED:coverage-artifact" > "$STATUS_FILE"
    exit 8
  fi

  # No path of the build machine may ship: neither the home folder nor the
  # project folder, in any file of the signed bundle. This runs before the
  # notarization, so a failing build is never uploaded.
  for LOCAL_PATH in "${HOME:-}" "$PROJECT_DIR" "$(pwd -P)"; do
    if [ "${#LOCAL_PATH}" -lt 2 ]; then
      continue
    fi
    # grep: 0 = found, 1 = not found, anything else = the search itself failed.
    SEARCH_STATUS=0
    /usr/bin/grep -rqaF -- "$LOCAL_PATH" "$APP_TARGET" || SEARCH_STATUS=$?
    if [ "$SEARCH_STATUS" -eq 0 ]; then
      echo "Release app contains a path of the build machine: $LOCAL_PATH"
      echo "FAILED:local-path-in-app" > "$STATUS_FILE"
      exit 11
    elif [ "$SEARCH_STATUS" -ne 1 ]; then
      echo "Search for build-machine paths failed with status $SEARCH_STATUS"
      echo "FAILED:local-path-search-$SEARCH_STATUS" > "$STATUS_FILE"
      exit 11
    fi
  done

  # Public release: the app gets its own notarization ticket, so the copy
  # dragged out of the DMG opens without an online check.
  # notarytool can exit 0 for a rejected upload, hence the status check.
  if [ "${PUBLIC_RELEASE:-0}" = "1" ]; then
    APP_ZIP="$DIST/SudoCommander-notarization.zip"
    /usr/bin/ditto -c -k --keepParent "$APP_TARGET" "$APP_ZIP"
    xcrun notarytool submit "$APP_ZIP" \
      --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait --output-format json \
      > "$DIST/notarization-app.json"
    NOTARY_RESULT="$(/usr/bin/plutil -extract status raw -o - "$DIST/notarization-app.json")"
    if [ "$NOTARY_RESULT" != Accepted ]; then
      echo "App notarization not accepted: $NOTARY_RESULT"
      echo "FAILED:app-notarization-rejected" > "$STATUS_FILE"
      exit 10
    fi
    rm -f "${APP_ZIP:?}"
    xcrun stapler staple "$APP_TARGET"
    xcrun stapler validate "$APP_TARGET"
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_TARGET"
    /usr/sbin/spctl --assess --type execute --verbose=2 "$APP_TARGET"
  fi

  echo
  echo "Architecture: $BUILT_ARCHS"
  echo "Minimum macOS version: $MINIMUM_SYSTEM_VERSION"
  if [ -n "${DEVELOPER_ID_APPLICATION:-}" ]; then
    echo "Signature: Developer ID"
  else
    echo "Signature: ad hoc"
  fi
  if [ "${PUBLIC_RELEASE:-0}" = "1" ]; then
    echo "Notarization: app notarized and stapled"
  fi
  echo "Done: $APP_TARGET"
  echo "End: $(date)"
  echo "OK" > "$STATUS_FILE"
  exit 0
} > "$LOG" 2>&1
