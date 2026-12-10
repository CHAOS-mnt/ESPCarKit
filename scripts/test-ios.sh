#!/usr/bin/env bash
# Run the Linux (WSL) unit tests of every package under ios/Packages that has a Tests directory.
# Apple-only code (CryptoKit / Security / CommonCrypto) and its tests are compiled out on Linux;
# they only build as part of the iOS app.
#
#   scripts/test-ios.sh                          all packages
#   scripts/test-ios.sh --package ESPBridge      one package (directory name under ios/Packages)
#   scripts/test-ios.sh --filter IAP2            other arguments are passed to every `swift test`
#
# Exits non-zero if any package fails; all selected packages are run regardless.
set -uo pipefail
. "$(dirname "$0")/env.sh"

PACKAGES_DIR="$IOS_DIR/Packages"
only=""
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --package) only="${2:-}"; shift 2 ;;
    --package=*) only="${1#--package=}"; shift ;;
    *) args+=("$1"); shift ;;
  esac
done

packages=()
for dir in "$PACKAGES_DIR"/*/; do
  name="$(basename "$dir")"
  [ -f "$dir/Package.swift" ] && [ -d "$dir/Tests" ] || continue
  [ -z "$only" ] || [ "$name" = "$only" ] || continue
  packages+=("$name")
done
if [ ${#packages[@]} -eq 0 ]; then
  echo "error: no package with a Tests directory${only:+ named '$only'} under $PACKAGES_DIR" >&2
  exit 2
fi

failed=()
for name in "${packages[@]}"; do
  echo "=== swift test: ios/Packages/$name ==="
  if ! swift test --package-path "$PACKAGES_DIR/$name" ${args[@]+"${args[@]}"}; then
    failed+=("$name")
  fi
done

if [ ${#failed[@]} -ne 0 ]; then
  echo "FAILED: ${failed[*]}" >&2
  exit 1
fi
echo "OK: ${packages[*]}"
