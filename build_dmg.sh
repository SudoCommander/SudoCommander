#!/bin/bash
set -Eeuo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$PROJECT_DIR/dist/SudoCommander.app"
DMG="$PROJECT_DIR/dist/SudoCommander.dmg"
STAGE="$PROJECT_DIR/dist/dmg-stage"
LOG="$PROJECT_DIR/dist/dmg-build.log"
STATUS="$PROJECT_DIR/dist/dmg_status.txt"

test ! -L "$PROJECT_DIR/dist"
mkdir -p "$PROJECT_DIR/dist"
rm -f "$STATUS" "$LOG"
trap 'result=$?; printf "FAILED:command-%s-line-%s\n" "$result" "$LINENO" > "$STATUS"; exit "$result"' ERR
{
  echo "SudoCommander DMG build"
  echo "Start: $(date)"
  echo "App: $APP"
  echo "DMG: $DMG"

  source "$PROJECT_DIR/scripts/signing.sh"
  if ! configure_test_signing "$PROJECT_DIR"; then
    echo "FAILED:test-signing-identity" > "$STATUS"
    exit 4
  fi

  if [ ! -d "$APP" ]; then
    echo "App not found: $APP"
    echo "FAILED:app-missing" > "$STATUS"
    exit 2
  fi

  rm -rf "$STAGE" "$DMG"
  mkdir -p "$STAGE"
  cp -R "$APP" "$STAGE/SudoCommander.app"
  ln -s /Applications "$STAGE/Applications"
  /usr/bin/codesign --verify --deep --strict --verbose=2 "$STAGE/SudoCommander.app"
  if [ -n "${DEVELOPER_ID_APPLICATION:-}" ]; then
    verify_developer_signature "$STAGE/SudoCommander.app"
  fi
  # A public DMG packs only an app with its own stapled ticket, which
  # build_release_app.sh adds with PUBLIC_RELEASE=1.
  if [ "${PUBLIC_RELEASE:-0}" = "1" ]; then
    xcrun stapler validate "$STAGE/SudoCommander.app"
  fi

  hdiutil create \
    -volname "SudoCommander" \
    -srcfolder "$STAGE" \
    -ov \
    -format UDZO \
    "$DMG"
  CREATE_STATUS=$?

  rm -rf "$STAGE"

  if [ "$CREATE_STATUS" -ne 0 ]; then
    echo "hdiutil failed with status $CREATE_STATUS"
    echo "FAILED:hdiutil-$CREATE_STATUS" > "$STATUS"
    exit "$CREATE_STATUS"
  fi

  hdiutil verify "$DMG"
  VERIFY_STATUS=$?
  if [ "$VERIFY_STATUS" -ne 0 ]; then
    echo "DMG verification failed with status $VERIFY_STATUS"
    echo "FAILED:dmg-verify-$VERIFY_STATUS" > "$STATUS"
    exit "$VERIFY_STATUS"
  fi

  # Only an explicit public build may submit anything for notarization.
  if [ "${PUBLIC_RELEASE:-0}" = "1" ]; then
    if [ -z "${DEVELOPER_ID_APPLICATION:-}" ]; then
      echo "PUBLIC_RELEASE=1 requires DEVELOPER_ID_APPLICATION"
      echo "FAILED:developer-id-missing" > "$STATUS"
      exit 4
    fi
    if [ -z "${NOTARY_KEYCHAIN_PROFILE:-}" ]; then
      echo "PUBLIC_RELEASE=1 requires NOTARY_KEYCHAIN_PROFILE"
      echo "FAILED:notary-profile-missing" > "$STATUS"
      exit 5
    fi
  fi
  if [ -n "${DEVELOPER_ID_APPLICATION:-}" ]; then
    /usr/bin/codesign --force --timestamp --identifier io.github.sudocommander.SudoCommander.dmg \
      --sign "$DEVELOPER_ID_APPLICATION" "$DMG"
    SIGN_STATUS=$?
    if [ "$SIGN_STATUS" -ne 0 ]; then
      echo "DMG code signing failed with status $SIGN_STATUS"
      echo "FAILED:dmg-codesign-$SIGN_STATUS" > "$STATUS"
      exit "$SIGN_STATUS"
    fi

    verify_developer_signature "$DMG"
    echo "Signature: Developer ID"
  fi

  if [ "${PUBLIC_RELEASE:-0}" = "1" ]; then
    xcrun notarytool submit "$DMG" \
      --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait --output-format json \
      > "$PROJECT_DIR/dist/notarization.json"
    NOTARY_STATUS=$?
    if [ "$NOTARY_STATUS" -ne 0 ]; then
      echo "Notarization failed with status $NOTARY_STATUS"
      echo "FAILED:notarization-$NOTARY_STATUS" > "$STATUS"
      exit "$NOTARY_STATUS"
    fi
    NOTARY_RESULT="$(/usr/bin/plutil -extract status raw -o - "$PROJECT_DIR/dist/notarization.json")"
    if [ "$NOTARY_RESULT" != Accepted ]; then
      echo "Notarization not accepted: $NOTARY_RESULT"
      echo "FAILED:notarization-rejected" > "$STATUS"
      exit 6
    fi

    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
    ASSESS_STATUS=$?
    if [ "$ASSESS_STATUS" -ne 0 ]; then
      echo "Gatekeeper assessment failed with status $ASSESS_STATUS"
      echo "FAILED:gatekeeper-$ASSESS_STATUS" > "$STATUS"
      exit "$ASSESS_STATUS"
    fi
    echo "Developer ID signed, notarized and stapled"
  else
    echo "Private build: notarization skipped"
  fi

  ls -lh "$DMG"
  echo "OK" > "$STATUS"
  echo "End: $(date)"
} > "$LOG" 2>&1
