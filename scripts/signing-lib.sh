# shellcheck shell=bash
# Shared by the scripts that create, use and remove the local signing identity.
# Sourced, never run.

# These are read by the scripts that source this file.
# shellcheck disable=SC2034
SIGN_IDENTITY="HyperDock Local Signing"
# shellcheck disable=SC2034
SIGN_KEYCHAIN_REF="hyperdock-signing.keychain"
# shellcheck disable=SC2034
SIGN_KEYCHAIN="$HOME/Library/Keychains/hyperdock-signing.keychain-db"
SIGN_PASSWORD_FILE="$HOME/Library/Keychains/hyperdock-signing.password"

# Appends a keychain to the user's search list, keeping every entry already there.
#
# `security list-keychains -s` replaces the whole list, so the current one has to be read
# first. A failed read aborts: writing back a list built from nothing would hide every
# other identity the user has.
add_to_keychain_search_list() {
  local added="$1" listing line
  local -a keychains=()
  listing="$(security list-keychains -d user)" || {
    echo "!! Could not read the keychain search list; leaving it alone." >&2
    return 1
  }
  while IFS= read -r line; do
    line="${line#*\"}"
    line="${line%\"*}"
    if [ -n "$line" ] && [ "$line" != "$added" ]; then keychains+=("$line"); fi
  done <<<"$listing"
  if [ "${#keychains[@]}" -eq 0 ]; then
    keychains=("$HOME/Library/Keychains/login.keychain-db")
  fi
  security list-keychains -d user -s "${keychains[@]}" "$added"
}

# Unlocks the signing keychain so codesign does not stop to ask for a password nobody has
# seen. A keychain made before the password was stored has no file, and is left as it is.
unlock_signing_keychain() {
  [ -f "$SIGN_PASSWORD_FILE" ] || return 0
  security unlock-keychain -p "$(cat "$SIGN_PASSWORD_FILE")" "$SIGN_KEYCHAIN"
}

# sign_bundle <bundle> <identity> [codesign options...]
#
# No --deep: the bundle holds no nested code, and --deep would stamp the app's
# entitlements onto any that appeared.
sign_bundle() {
  local bundle="$1" identity="$2" output
  shift 2
  if ! output="$(codesign --force --sign "$identity" --options runtime \
      --entitlements Sources/HyperDock/Resources/HyperDock.entitlements \
      "$@" "$bundle" 2>&1)"; then
    echo "==> SIGNING FAILED ($identity)"
    printf '%s\n' "$output" | sed 's/^/    /'
    return 1
  fi
}

# Whether a Release bundle carries anything only a development build should.
#
# Matches are collected rather than tested with `grep -q`: under pipefail, grep leaving at
# the first match kills its producer, the pipeline reports failure, and a check written as
# `if producer | grep -q` passes exactly when it should refuse.
release_contamination() {
  local bundle="$1" executable="$1/Contents/MacOS/HyperDock"
  find "$bundle/Contents/MacOS" -maxdepth 1 -type f \
    \( -name '*.debug.dylib' -o -name '__preview.dylib' \)
  { otool -l "$executable"; nm -a "$executable" 2>/dev/null; } \
    | { grep -E '__llvm_(prf|cov|profile)' || true; }
}
