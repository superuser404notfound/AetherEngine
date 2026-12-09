#!/usr/bin/env bash
# floor-smoke.sh - play two clips through the engine on the oldest simulator runtime it supports.
#
# Usage: Scripts/floor-smoke.sh <ios|tvos> [runtime version, default 17.5]
#
# The package's floor is iOS / tvOS 17.4, and every build checks the code against it. Nothing else
# runs the code paths below 18 (BlockingWork without a task executor, the renderer on 17). This
# builds Probes/FloorSmoke, installs it on a fresh simulator of that runtime, copies a VP9 and an
# H.264 clip into it and passes when both reach .playing with their clock moving.
#
# Xcode 27 no longer downloads 17.x runtimes (`xcodebuild -downloadPlatform` says "not available"),
# so a missing runtime comes through `xcodes` (Homebrew), which needs no Apple ID. 17.5 is the
# oldest runtime xcodes lists at or above the floor.
#
# Needs: Xcode 27, ffmpeg, and xcodes when the runtime is not installed yet.
# Work files: .build/floor-smoke-<platform>/ (clips, derived data, logs, the runtime image).

set -euo pipefail

PLATFORM="${1:?usage: $0 <ios|tvos> [runtime version]}"
VERSION="${2:-17.5}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$ROOT/.build/floor-smoke-$PLATFORM"
mkdir -p "$WORK"

case "$PLATFORM" in
ios)  OS=iOS;  SCHEME=FloorSmoke-iOS;  DEST="iOS Simulator";  PRODUCTS=Debug-iphonesimulator
      DEVICE=com.apple.CoreSimulator.SimDeviceType.iPhone-15 ;;
tvos) OS=tvOS; SCHEME=FloorSmoke-tvOS; DEST="tvOS Simulator"; PRODUCTS=Debug-appletvsimulator
      DEVICE=com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K-3rd-generation-1080p ;;
*) echo "unknown platform $PLATFORM" >&2; exit 2 ;;
esac
RUNTIME="com.apple.CoreSimulator.SimRuntime.$OS-${VERSION//./-}"
BUNDLE=dev.aetherengine.floorsmoke

echo "==> runtime $OS $VERSION"
# Read the list first: under pipefail a `| grep -q` that stops early can turn into a SIGPIPE failure.
if ! grep -q "$RUNTIME" <<<"$(xcrun simctl list runtimes)"; then
    command -v xcodes >/dev/null || { echo "ERROR: $OS $VERSION is not installed and xcodes is missing (brew install xcodes)" >&2; exit 1; }
    # A download that landed before a failed add (a full disk) is used again.
    ls "$WORK"/*Simulator_Runtime*.dmg >/dev/null 2>&1 || xcodes runtimes download "$OS $VERSION" --directory "$WORK"
    xcrun simctl runtime add "$(ls "$WORK"/*Simulator_Runtime*.dmg | head -1)"
    rm -f "$WORK"/*Simulator_Runtime*.dmg
fi
xcrun simctl list runtimes | grep "$RUNTIME"

echo "==> clips"
for spec in "vp9.webm libvpx-vp9 libopus" "h264.mkv libx264 aac"; do
    set -- $spec
    [ -f "$WORK/clips/$1" ] && continue
    mkdir -p "$WORK/clips"
    ffmpeg -hide_banner -loglevel error -y -f lavfi -i testsrc2=size=640x360:rate=24 \
        -f lavfi -i sine=frequency=440:sample_rate=48000 -t 8 -c:v "$2" -pix_fmt yuv420p -c:a "$3" "$WORK/clips/$1"
done

echo "==> build $SCHEME"
# arm64 only: LibDovi has no x86_64 tvOS simulator slice, and the runners are Apple silicon.
# Resolving the engine as a local package rewrites the root Package.resolved without the pins only
# a trait needs (LibTrueHD), so it is put back afterwards.
cp "$ROOT/Package.resolved" "$WORK/Package.resolved.keep"
restore_resolved() { [ -f "$WORK/Package.resolved.keep" ] && mv "$WORK/Package.resolved.keep" "$ROOT/Package.resolved"; true; }
trap restore_resolved EXIT
status=0
xcodebuild build -project "$ROOT/Probes/FloorSmoke/FloorSmoke.xcodeproj" -scheme "$SCHEME" \
    -destination "generic/platform=$DEST" -derivedDataPath "$WORK/dd" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO > "$WORK/build.log" 2>&1 || status=$?
restore_resolved
[ "$status" = 0 ] || { tail -40 "$WORK/build.log"; exit 1; }
APP="$WORK/dd/Build/Products/$PRODUCTS/$SCHEME.app"

echo "==> run"
UDID=$(xcrun simctl create "floor-smoke-$PLATFORM" "$DEVICE" "$RUNTIME")
cleanup() { restore_resolved; xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true; xcrun simctl delete "$UDID" >/dev/null 2>&1 || true; }
trap cleanup EXIT
xcrun simctl boot "$UDID"
# `simctl bootstatus` never returns on the 17.5 runtimes under Xcode 27, although the device runs.
for _ in $(seq 1 90); do xcrun simctl spawn "$UDID" launchctl list >/dev/null 2>&1 && break; sleep 2; done
sleep 10
xcrun simctl install "$UDID" "$APP"
DATA=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" data)
mkdir -p "$DATA/Documents"
cp "$WORK"/clips/* "$DATA/Documents/"

LOG="$WORK/app.log"
: > "$LOG"
xcrun simctl launch --stdout=/dev/null --stderr="$LOG" "$UDID" "$BUNDLE" >/dev/null
for _ in $(seq 1 120); do grep -q '^SMOKE RESULT' "$LOG" && break; sleep 1; done
grep '^SMOKE' "$LOG" || true
grep -q '^SMOKE RESULT PASS' "$LOG" || { echo "FAIL: see $LOG"; exit 1; }
echo "PASS: $OS $VERSION"
