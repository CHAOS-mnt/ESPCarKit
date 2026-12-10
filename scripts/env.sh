# shellcheck shell=bash
# Common settings for the ios scripts. Sourced, not executed:  . "$(dirname "$0")/env.sh"
# Every value below can be overridden from the environment before calling a script.

# Toolchain: swiftly's Swift and xtool. Only this script's process environment is changed.
if ! command -v swift >/dev/null 2>&1 && [ -f "$HOME/.local/share/swiftly/env.sh" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.local/share/swiftly/env.sh"
fi
if ! command -v xtool >/dev/null 2>&1 && [ -x "$HOME/.local/bin/xtool" ]; then
  PATH="$HOME/.local/bin:$PATH"
fi

# Devices are reached through the Windows Apple Mobile Device Service (WSL mirrored networking).
export USBMUXD_SOCKET_ADDRESS="${USBMUXD_SOCKET_ADDRESS:-127.0.0.1:27015}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="$REPO_ROOT/scripts"
IOS_DIR="$REPO_ROOT/ios"                           # xtool app package (Package.swift, xtool.yml)
CORE_PACKAGE_DIR="$IOS_DIR/Packages/TDSCarKit"     # Linux-testable protocol library
APP_PRODUCT="ESPCarKit"                            # library product = executable = process name
APP_BUNDLE_ID="io.github.chaos-mnt.espcarkit"      # xtool.yml; installed as XTL-<TeamID>.<this> with a free Apple ID
IPA_PATH="$IOS_DIR/xtool/$APP_PRODUCT.ipa"
IDENTITY_DIR="${IDENTITY_DIR:-$REPO_ROOT/.local/Identity}"  # certificate.p7b, leaf.cer, private.x963 (gitignored)
LOG_TAG="ESPCK"                                    # tag of the app's own syslog lines (DeviceLog.swift)
WORK_DIR="$REPO_ROOT/.build/ios-scripts"           # scratch space inside the repo (gitignored)

# Deploy target: the iPad. Not committed: put `DEVICE_UDID=<iPad UDID>` in .local/device.env (gitignored).
# A DEVICE_UDID already set in the environment takes precedence over the file. Only deploy-ios.sh and
# log-ios.sh call require_device; build and test do not need a device.
_env_udid="${DEVICE_UDID:-}"
if [ -f "$REPO_ROOT/.local/device.env" ]; then
  # shellcheck disable=SC1091
  . "$REPO_ROOT/.local/device.env"
fi
DEVICE_UDID="${_env_udid:-${DEVICE_UDID:-}}"
unset _env_udid

require_device() {
  if [ -z "${DEVICE_UDID:-}" ]; then
    echo "error: DEVICE_UDID is not set. Create $REPO_ROOT/.local/device.env containing" >&2
    echo "       DEVICE_UDID=<iPad UDID from \"xtool devices --usb\">" >&2
    exit 1
  fi
}
