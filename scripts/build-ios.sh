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
#
# Version: the release version is CFBundleShortVersionString in ios/Info.plist (edited by hand). The built app's
# Info.plist gets CFBundleVersion = the number of commits of the repository being built (`git rev-list --count HEAD`)
# and ESPCarKitCommit = the short commit, with "-dirty" when tracked files differ from HEAD (untracked files do not
# count). The build number is the commit count of the repository the build was made from: it is comparable only
# within one history and grows as that history moves forward; a repository with another history gives other numbers
# and a shallow clone a smaller one (a warning is printed on stderr). To tell which source an artifact was built
# from, use the commit. Outside a git checkout (a source archive)
# CFBundleVersion keeps the placeholder from ios/Info.plist and the commit is "unknown"; the build still succeeds.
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
# Needed to write the version into the built Info.plist.
if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 not found on PATH; the version could not be written into the build" >&2
  exit 1
fi

# The source revision, read before the build so the .ipa describes the tree it was built from.
build_number=""
commit="unknown"
if command -v git >/dev/null 2>&1 \
  && top="$(git -C "$REPO_ROOT" rev-parse --show-toplevel 2>/dev/null)" \
  && [ "$(cd "$top" && pwd -P)" = "$(cd "$REPO_ROOT" && pwd -P)" ] \
  && head="$(git -C "$REPO_ROOT" rev-parse --short=7 HEAD 2>/dev/null)"; then
  # (The checkout must be this repository itself, not an enclosing one that a source archive was unpacked into.)
  build_number="$(git -C "$REPO_ROOT" rev-list --count HEAD)" || build_number=""
  commit="$head"
  # --no-optional-locks: status refreshes the index in memory only, so a build never writes it. A status that
  # cannot be read counts as dirty.
  changes="$(git -C "$REPO_ROOT" --no-optional-locks status --porcelain --untracked-files=no)" || changes="?"
  [ -z "$changes" ] || commit="$commit-dirty"
  if [ "$(git -C "$REPO_ROOT" rev-parse --is-shallow-repository 2>/dev/null)" = true ]; then
    echo "warning: shallow clone; the build number counts only the fetched commits" >&2
  fi
elif [ -e "$REPO_ROOT/.git" ]; then
  echo "warning: $REPO_ROOT has a .git but the commit could not be read (for example safe.directory refused access);" \
    "the commit is unknown" >&2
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
# Any failure after the build (including steps without their own check) removes the .ipa: only a run that reaches the
# end (built=1) leaves one.
built=0
cleanup() {
  rm -rf "${cleanup_paths[@]}"
  [ "$built" -eq 1 ] || rm -f "$IPA_PATH"
}
trap cleanup EXIT
# A check or stamp that cannot run must not let an unchecked or unstamped .ipa stand (it could be deployed with
# SKIP_BUILD=1).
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

# Everything added to the .ipa is staged under one directory and written with a single zip update: the built
# Info.plist with the version (see the top of this file) and, when present, the identity files.
app_dir="Payload/$APP_PRODUCT.app"
stage="$(mktemp -d "$WORK_DIR/package.XXXXXX")"
cleanup_paths+=("$stage")
mkdir -p "$stage/$app_dir"
entries=("$app_dir/Info.plist")
unzip -p "$IPA_PATH" "$app_dir/Info.plist" > "$stage/$app_dir/Info.plist" \
  || stamp_failed "error: could not extract Info.plist from $IPA_PATH; removed it"
version_line="$(python3 -I - "$stage/$app_dir/Info.plist" "$build_number" "$commit" <<'PY'
import plistlib
import sys

path, build, commit = sys.argv[1:4]
with open(path, "rb") as f:
    data = f.read()
info = plistlib.loads(data)
if build:
    info["CFBundleVersion"] = build
info["ESPCarKitCommit"] = commit
fmt = plistlib.FMT_BINARY if data.startswith(b"bplist00") else plistlib.FMT_XML
with open(path, "wb") as f:
    plistlib.dump(info, f, fmt=fmt)
print(f"{info.get('CFBundleShortVersionString', '?')} ({info.get('CFBundleVersion', '?')}, {commit})")
PY
)" || stamp_failed "error: could not write the version into $APP_PRODUCT.app/Info.plist; removed $IPA_PATH"
chmod 0644 "$stage/$app_dir/Info.plist"

if [ "$found" -eq "${#IDENTITY_FILES[@]}" ]; then
  mkdir -p "$stage/$app_dir/Identity"
  for name in "${IDENTITY_FILES[@]}"; do install -m 0644 "$IDENTITY_DIR/$name" "$stage/$app_dir/Identity/$name"; done
  entries+=("$app_dir/Identity")
fi
(cd "$stage" && zip -q -r "$IPA_PATH" "${entries[@]}") \
  || stamp_failed "error: could not update $IPA_PATH; removed it"
if [ "$found" -eq "${#IDENTITY_FILES[@]}" ]; then
  echo "Identity: added ${IDENTITY_FILES[*]} from $IDENTITY_DIR to $APP_PRODUCT.app/Identity/"
else
  echo "Identity: none in $IDENTITY_DIR; the app will look in Documents/Identity at runtime"
fi
echo "Version: $version_line"

built=1
echo "Built ($CONFIG, unsigned): $IPA_PATH"
