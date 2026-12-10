#!/usr/bin/env bash
# Cross-compile the iOS app on Linux with xtool + the Darwin Swift SDK and package an unsigned .ipa.
#
#   scripts/build-ios.sh [debug|release]      (default: debug; upstream recommends release for streaming)
#
# Accessory identity: if $IDENTITY_DIR (default <repo>/.local/Identity) holds all of certificate.p7b,
# leaf.cer and private.x963, they are added to the .ipa as <app>/Identity/ (upstream's bundle location).
# They are copied straight into the build artifact under ios/xtool/ (gitignored), never into the source
# tree. Without them the app still builds and looks in its Documents/Identity folder at runtime.
# xtool.yml `resources` cannot be used for this: xtool fails the build when a listed path is missing.
set -euo pipefail
. "$(dirname "$0")/env.sh"

CONFIG="${1:-debug}"
case "$CONFIG" in debug|release) ;; *) echo "usage: $0 [debug|release]" >&2; exit 2 ;; esac
IDENTITY_FILES=(certificate.p7b leaf.cer private.x963)

found=0
for name in "${IDENTITY_FILES[@]}"; do [ -f "$IDENTITY_DIR/$name" ] && found=$((found + 1)); done
if [ "$found" -ne 0 ] && [ "$found" -ne "${#IDENTITY_FILES[@]}" ]; then
  echo "error: $IDENTITY_DIR must contain all of: ${IDENTITY_FILES[*]} (or none of them)" >&2
  exit 1
fi

# Needed for the SDK stamp check after the build; checked first so a missing tool does not cost a build.
if ! command -v llvm-objdump >/dev/null 2>&1; then
  echo "error: llvm-objdump not found on PATH (it comes with the Swift toolchain loaded by scripts/env.sh);" \
    "the SDK stamp of the build could not be checked" >&2
  exit 1
fi

cd "$IOS_DIR"
rm -f "$IPA_PATH"   # a failed packaging step leaves the previous .ipa behind; never report a stale one
xtool dev build --ipa --configuration "$CONFIG"
if [ ! -f "$IPA_PATH" ]; then
  echo "error: xtool did not produce $IPA_PATH" >&2
  exit 1
fi

# The SDK version in LC_BUILD_VERSION decides whether iOS gives the app the iOS 26 design (Liquid
# Glass). The Linux link stamps the deployment target unless ios/Package.swift overrides it
# (-platform_version); fail loudly instead of shipping an app that silently looks like iOS 16.
mkdir -p "$WORK_DIR"
binary="$WORK_DIR/$APP_PRODUCT.bin"
cleanup_paths=("$binary")
trap 'rm -rf "${cleanup_paths[@]}"' EXIT
# A stamp check that cannot run must not let an unchecked .ipa stand (it could be deployed with SKIP_BUILD=1).
stamp_failed() {
  for line in "$@"; do echo "$line" >&2; done
  rm -f "$IPA_PATH"
  exit 1
}
unzip -p "$IPA_PATH" "Payload/$APP_PRODUCT.app/$APP_PRODUCT" > "$binary" \
  || stamp_failed "error: could not extract $APP_PRODUCT from $IPA_PATH; removed it"
stamped_sdk="$(llvm-objdump --macho --private-headers "$binary" | awk '$1 == "sdk" && !s { s = $2 } END { print s }')" \
  || stamped_sdk=""
rm -f "$binary"
sdk_root="$(swift sdk configure --show-configuration darwin arm64-apple-ios 2>/dev/null \
  | awk -F': ' '$1 == "sdkRootPath" { print $2 }')" || sdk_root=""
sdk_version=""
if [ -n "$sdk_root" ]; then
  sdk_version="$(sed -n 's/.*"Version" *: *"\([0-9.]*\)".*/\1/p' "$sdk_root/SDKSettings.json" 2>/dev/null \
    | head -1)" || sdk_version=""
fi
stamped_major="${stamped_sdk%%.*}"
case "$stamped_major" in ''|*[!0-9]*) stamped_major=0 ;; esac
if [ "$stamped_major" -lt 26 ]; then
  stamp_failed "error: binary is stamped with SDK '${stamped_sdk:-?}' (LC_BUILD_VERSION); iOS would run it in" \
    "       compatibility mode without Liquid Glass. Check -platform_version in ios/Package.swift." \
    "       Removed $IPA_PATH."
fi
if [ -n "$sdk_version" ] && [ "$stamped_sdk" != "$sdk_version" ]; then
  echo "warning: binary stamped with SDK $stamped_sdk but the Darwin SDK is $sdk_version;" \
    "update -platform_version in ios/Package.swift" >&2
fi
echo "SDK stamp: $stamped_sdk (Darwin SDK ${sdk_version:-unknown})"

if [ "$found" -eq "${#IDENTITY_FILES[@]}" ]; then
  stage="$(mktemp -d "$WORK_DIR/identity.XXXXXX")"
  cleanup_paths+=("$stage")
  target="Payload/$APP_PRODUCT.app/Identity"
  mkdir -p "$stage/$target"
  for name in "${IDENTITY_FILES[@]}"; do install -m 0644 "$IDENTITY_DIR/$name" "$stage/$target/$name"; done
  (cd "$stage" && zip -q -r "$IPA_PATH" "$target")
  echo "Identity: added ${IDENTITY_FILES[*]} from $IDENTITY_DIR to $APP_PRODUCT.app/Identity/"
else
  echo "Identity: none in $IDENTITY_DIR; the app will look in Documents/Identity at runtime"
fi

echo "Built ($CONFIG, unsigned): $IPA_PATH"
