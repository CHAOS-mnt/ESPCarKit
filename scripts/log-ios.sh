#!/usr/bin/env bash
# Follow the device syslog for the app (idevicesyslog through the Windows usbmuxd).
#
#   scripts/log-ios.sh               every line from the ESPCarKit process (incl. UIKit/system frameworks)
#                                    plus ReportCrash, which writes the crash summary when the app dies
#   scripts/log-ios.sh --tag         only the app's own activity-log lines ("ESPCK ...", see DeviceLog.swift)
#   scripts/log-ios.sh [--tag] 15    stop after 15 seconds
set -euo pipefail
. "$(dirname "$0")/env.sh"

filter=(-p "$APP_PRODUCT|ReportCrash")
seconds=""
for arg in "$@"; do
  case "$arg" in
    --tag) filter=(-p "$APP_PRODUCT" -m "$LOG_TAG") ;;
    ''|*[!0-9]*) echo "error: unknown argument '$arg' (usage: log-ios.sh [--tag] [seconds])" >&2; exit 2 ;;
    *) seconds="$arg" ;;
  esac
done
require_device
cmd=(idevicesyslog -u "$DEVICE_UDID" --no-colors "${filter[@]}")

if [ -n "$seconds" ]; then
  status=0
  timeout "$seconds" "${cmd[@]}" || status=$?
  [ "$status" -eq 124 ] || exit "$status"   # 124 = stopped by the timeout, as requested
else
  exec "${cmd[@]}"
fi
