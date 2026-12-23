#!/bin/zsh
# The Stage Tray's own views, laid out in never-shown panels (check-stage-tray.swift): the first press on a card
# counts while another app is in front, Run stays blue then, and the sheet's sizes, × and dimmed places are right.
# Compiled with the app's sources, run in a fresh home with harness-guard.c loaded and the Keychain a dictionary
# (CloudCheckSeam). Never launches the app.
# The keys coming back after Quick Look, and every drag, need the live app.
# Usage: scripts/check-stage-tray.sh <Dev DerivedData folder>
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${1:?"usage: $0 <Dev DerivedData folder>"}
PRODUCTS="$DERIVED/Build/Products/Debug Dev"
SPARKLE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
[[ -f "$PRODUCTS/DockProgress.o" ]] || { echo "Stage Tray check: build the Screendrop Dev scheme into $DERIVED first"; exit 1; }

WORK=$(mktemp -d /private/tmp/stage-tray-check.XXXXXX)
# The binary's own preferences live in the real home whatever the fresh one says: a name of its own for each run.
NAME="stage-tray-check-${WORK:e}"
cleanup() {
    trash "$WORK"
    for _ in {1..6}; do
        [[ -e ~/Library/Preferences/$NAME.plist ]] && trash ~/Library/Preferences/$NAME.plist
        sleep 0.5
    done
    return 0
}
trap cleanup EXIT
mkdir -p "$WORK/home/tmp"
xcrun clang -dynamiclib -framework Security -framework CoreGraphics -framework ApplicationServices \
    -Wno-deprecated-declarations -o "$WORK/harness-guard.dylib" scripts/harness-guard.c
{ find Screendrop -name '*.swift' ! -name AppEntry.swift; print -r -- scripts/check-stage-tray.swift; } >| "$WORK/sources"
# One module at a time and whole: a frontend for each of the app's files takes many times as long.
xcrun swiftc -parse-as-library -wmo -Onone -module-name Screendrop -target "$(uname -m)-apple-macos26.0" \
    -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -D DEBUG \
    -I "$PRODUCTS" -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE" \
    "$PRODUCTS/DockProgress.o" "@$WORK/sources" -o "$WORK/$NAME" >| "$WORK/build.log" 2>&1 \
    || { echo "Stage Tray check: compiling failed"; grep -E 'error:' "$WORK/build.log" | head -20; exit 1; }
CFFIXED_USER_HOME="$WORK/home" TRAY_CHECK_HOME="$WORK/home" SUKUSHO_CLOUD_CHECK_HOME="$WORK/home" HARNESS_TEMP_DIR="$WORK/home/tmp/" \
    DYLD_INSERT_LIBRARIES="$WORK/harness-guard.dylib" "$WORK/$NAME"
