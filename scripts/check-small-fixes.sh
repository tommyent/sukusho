#!/bin/zsh
# Small fixes (check-small-fixes.swift): Undo for the Library's Move to Trash, Edit on a clip of an edited screenshot,
# and Trash from a preview card, with the Edit menu and a like on a shared file drawn in Glass dark and Glass light.
# Compiled with the app's sources as check-one-star.sh compiles them, run in a fresh home with harness-guard.c loaded.
# Every Trash goes to a folder in that home (CaptureLibraryFiles.moveToTrash), never the Trash. Never launches the
# app and never writes the pasteboard.
# Usage: scripts/check-small-fixes.sh <Dev DerivedData folder> <output folder>
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${1:?"usage: $0 <Dev DerivedData folder> <output folder>"}
OUTPUT=${2:?"usage: $0 <Dev DerivedData folder> <output folder>"}
PRODUCTS="$DERIVED/Build/Products/Debug Dev"
SPARKLE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
[[ -f "$PRODUCTS/DockProgress.o" ]] || { echo "Small fixes check: build the Screendrop Dev scheme into $DERIVED first"; exit 1; }
WORK=$(mktemp -d /private/tmp/small-fixes-check.XXXXXX)
# The binary's own preferences live in the real home whatever the fresh one says: a name of its own for each run keeps
# them apart from any file already there, and this removes them.
NAME="small-fixes-check-${WORK:e}"
PLIST=~/Library/Preferences/$NAME.plist
[[ -e $PLIST ]] && { echo "Small fixes check: $PLIST is already there; not running"; trash "$WORK"; exit 1; }
# cfprefsd writes the binary's preferences after it exits, and again, empty, after the run empties them, seconds
# later: keep removing them for a while.
cleanup() {
    trash "$WORK"
    for _ in {1..30}; do
        [[ -e $PLIST ]] && trash $PLIST
        sleep 0.5
    done
    return 0
}
trap cleanup EXIT
mkdir -p "$WORK/home/tmp" "$OUTPUT"
xcrun clang -dynamiclib -framework Security -framework CoreGraphics -framework ApplicationServices \
    -Wno-deprecated-declarations -o "$WORK/harness-guard.dylib" scripts/harness-guard.c
{ find Screendrop -name '*.swift' ! -name AppEntry.swift; print -r -- scripts/check-small-fixes.swift; } >| "$WORK/sources"
xcrun swiftc -j "$(sysctl -n hw.ncpu)" -parse-as-library -module-name Screendrop -target "$(uname -m)-apple-macos26.0" \
    -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -D DEBUG \
    -I "$PRODUCTS" -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE" \
    "$PRODUCTS/DockProgress.o" "@$WORK/sources" -o "$WORK/$NAME" >| "$WORK/build.log" 2>&1 \
    || { echo "Small fixes check: compiling failed"; grep -E 'error:' "$WORK/build.log" | head -20; exit 1; }
CFFIXED_USER_HOME="$WORK/home" SMALL_FIXES_HOME="$WORK/home" HARNESS_TEMP_DIR="$WORK/home/tmp/" DYLD_INSERT_LIBRARIES="$WORK/harness-guard.dylib" \
    "$WORK/$NAME" "$OUTPUT"
