#!/usr/bin/env bash
# Build, sign with the existing `xtool auth` session, install on the iPad over USB, then launch.
#
#   scripts/deploy-ios.sh [debug|release]
#   DEVICE_UDID=<udid> scripts/deploy-ios.sh    override the device (default: .local/device.env, see env.sh)
#   ALLOW_NON_IPAD=1 scripts/deploy-ios.sh      allow a target whose DeviceClass is not iPad
#   SKIP_BUILD=1 scripts/deploy-ios.sh          reuse ios/xtool/ESPCarKit.ipa
#   NO_LAUNCH=1 scripts/deploy-ios.sh           install only
#
# `xtool install` provisions (registers the device / App ID, fetches a profile), signs and installs
# the unsigned .ipa from build-ios.sh. Nothing here logs in to Apple: an expired session must be renewed
# by the user with `xtool auth login`.
set -euo pipefail
. "$(dirname "$0")/env.sh"

CONFIG="${1:-debug}"
require_device

auth="$(xtool auth status 2>&1 || true)"
if ! grep -q "Logged in" <<<"$auth"; then
  echo "error: xtool has no Apple ID session. Run 'xtool auth login' yourself, then re-run." >&2
  echo "$auth" >&2
  exit 1
fi
TEAM_ID="$(sed -n 's/.*Team ID: *//p' <<<"$auth" | head -n 1)"

if ! idevice_id -l 2>/dev/null | grep -qx "$DEVICE_UDID"; then
  echo "error: device $DEVICE_UDID is not visible through usbmuxd at $USBMUXD_SOCKET_ADDRESS." >&2
  echo "       Connect it by USB to Windows, unlock it and trust this computer. Visible: $(idevice_id -l | tr '\n' ' ')" >&2
  exit 1
fi

class="$(ideviceinfo -u "$DEVICE_UDID" -k DeviceClass 2>/dev/null || true)"
if [ "$class" != "iPad" ] && [ "${ALLOW_NON_IPAD:-0}" != 1 ]; then
  echo "error: $DEVICE_UDID is '$class', not an iPad (set ALLOW_NON_IPAD=1 to override)" >&2
  exit 1
fi

if [ "${SKIP_BUILD:-0}" != 1 ]; then
  "$SCRIPTS_DIR/build-ios.sh" "$CONFIG"
fi
[ -f "$IPA_PATH" ] || { echo "error: $IPA_PATH not found (run scripts/build-ios.sh)" >&2; exit 1; }

echo "Installing $IPA_PATH on $DEVICE_UDID ..."
set +e
timeout "${INSTALL_TIMEOUT:-600}" xtool install --usb --udid "$DEVICE_UDID" "$IPA_PATH"
status=$?
set -e
if [ "$status" -eq 124 ]; then
  echo "error: install timed out. If it stopped at [Installing] 100%, the app was open in the foreground:" >&2
  echo "       swipe it away in the iPad's app switcher, then run: SKIP_BUILD=1 $0" >&2
  exit 1
elif [ "$status" -ne 0 ]; then
  echo "error: xtool install failed ($status). A free Apple ID allows 3 sideloaded apps per device and" >&2
  echo "       10 new App IDs per 7 days; a locked device also fails here." >&2
  exit "$status"
fi

[ "${NO_LAUNCH:-0}" = 1 ] && exit 0

# A free Apple ID installs the app as XTL-<TeamID>.<bundleID>. Ask the device which one exists:
# `xtool launch` looks the bundle ID up first and only prints "Launching <name>" when it is installed.
for bundle_id in ${TEAM_ID:+"XTL-$TEAM_ID.$APP_BUNDLE_ID"} "$APP_BUNDLE_ID"; do
  set +e
  output="$(timeout 120 xtool launch --usb --udid "$DEVICE_UDID" "$bundle_id" 2>&1)"
  status=$?
  set -e
  if grep -q "Could not find an installed app" <<<"$output"; then continue; fi
  echo "Installed bundle ID: $bundle_id"
  echo "$output"
  if [ "$status" -ne 0 ]; then
    # On this iPad (iPadOS 26) `xtool launch` always fails with DebugserverClient.Error.unknown, even when
    # unlocked: remote launch is unavailable. The install already succeeded, so this is not an error.
    echo "Installed. Remote launch is not available on this device/OS — open the app manually on the iPad."
    exit 0
  fi
  echo "Launched. Follow the log with: scripts/log-ios.sh"
  exit 0
done
echo "error: the app was installed but neither XTL-$TEAM_ID.$APP_BUNDLE_ID nor $APP_BUNDLE_ID was found on the device" >&2
exit 1
