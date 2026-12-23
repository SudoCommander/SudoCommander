#!/bin/bash
# Sourced by both packaging scripts. Never turn a private signing preference
# into permission to publish, or silently downgrade a configured test build.
configure_test_signing() {
  local project_dir="$1" parent="$1" pin status=0
  [ "${PUBLIC_RELEASE:-0}" != 1 ] || return 0
  # Standalone source archives have no local config. A Git error inside a
  # checkout, including a nested staging folder, must fail the build.
  while [ ! -e "$parent/.git" ] && [ ! -L "$parent/.git" ]; do
    parent="${parent%/*}"
    [ -n "$parent" ] || return 0
  done
  /usr/bin/git -C "$project_dir" rev-parse --is-inside-work-tree >/dev/null || return 1
  pin="$(/usr/bin/git -C "$project_dir" config --local --get-all sudocommander.testSigningIdentity)" || status=$?
  [ "$status" != 1 ] || return 0
  if [ "$status" != 0 ] || [[ ! "$pin" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "Expected a single Developer ID Application certificate fingerprint in local Git config."
    return 1
  fi
  if ! /usr/bin/security find-identity -v -p codesigning | /usr/bin/awk -v pin="$pin" '
    toupper($2) == toupper(pin) && /"Developer ID Application:/ { found++ }
    END { exit (found == 1 ? 0 : 1) }'; then
    echo "The configured Developer ID Application identity is unavailable or ambiguous."
    return 1
  fi
  DEVELOPER_ID_APPLICATION="$pin"
}

verify_developer_signature() {
  local requirement='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
  if [[ "$DEVELOPER_ID_APPLICATION" =~ ^[[:xdigit:]]{40}$ ]]; then
    requirement="$requirement and certificate leaf = H\"$DEVELOPER_ID_APPLICATION\""
  fi
  /usr/bin/codesign --verify --strict --verbose=2 "-R=$requirement" "$1"
}
