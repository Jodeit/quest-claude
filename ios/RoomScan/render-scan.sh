#!/bin/sh
# Renders a scan's 3D model from the phone's own data, in the simulator: tune the model without scanning
# again. Pulls the app's scans off the plugged-in phone (unless --no-pull), builds the model exactly as the
# app does (Tests/RenderScan.swift) and writes PNGs from ten viewpoints.
#
#   ./render-scan.sh [--no-pull] [scan-id] [out-dir]
# Needs: Xcode, xcodegen; the phone's id in ROOMSCAN_DEVICE (xcrun devicectl list devices) to pull.
set -e
cd "$(dirname "$0")"
pull=1
if [ "$1" = "--no-pull" ]; then pull=0; shift; fi
scans="${ROOMSCAN_SCANS:-$HOME/.roomscan-scans}"
out="${2:-$PWD/renders}"
if [ $pull = 1 ]; then
  : "${ROOMSCAN_DEVICE:?set ROOMSCAN_DEVICE to the phone's id (xcrun devicectl list devices)}"
  mkdir -p "$scans"
  xcrun devicectl device copy from --device "$ROOMSCAN_DEVICE" --domain-type appDataContainer \
    --domain-identifier dev.ai.roomscan --source Documents/Scans --destination "$scans"
fi
xcodegen generate >/dev/null  # the test target is new: an older project lacks it
sim="${ROOMSCAN_SIM:-$(xcrun simctl list devices available | grep -m1 -o 'iPhone [^(]*' | sed 's/ *$//')}"
TEST_RUNNER_SCAN_DIR="$scans" TEST_RUNNER_SCAN_ID="${1:-}" TEST_RUNNER_OUT_DIR="$out" \
  xcodebuild test -project RoomScan.xcodeproj -scheme RoomScan -destination "platform=iOS Simulator,name=$sim" \
  -only-testing:RoomScanTests/RenderScan -quiet
cat "$out/info.txt"
echo "PNGs in $out"
