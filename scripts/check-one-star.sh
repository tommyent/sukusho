#!/bin/zsh
# One star, kept by the capture (check-one-star.swift): a clip's star reaching its screenshot with one Undo step, the
# popup's ★ Saved, the Clipboard page, the clip inspector and Library › Saved's chips drawn in Glass dark, Glass light
# and Classic dark, and the Library's scan timed on about 550 captures. Compiled with the app's sources as
# check-command-palette.sh compiles them, run in a fresh home with harness-guard.c loaded. Never launches the app and
# never writes the pasteboard. Glass's frost and its picture need the live app.
# Usage: scripts/check-one-star.sh <Dev DerivedData folder> <output folder>
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${1:?"usage: $0 <Dev DerivedData folder> <output folder>"}
OUTPUT=${2:?"usage: $0 <Dev DerivedData folder> <output folder>"}
PRODUCTS="$DERIVED/Build/Products/Debug Dev"
SPARKLE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
[[ -f "$PRODUCTS/DockProgress.o" ]] || { echo "One star check: build the Screendrop Dev scheme into $DERIVED first"; exit 1; }
WORK=$(mktemp -d /private/tmp/one-star-check.XXXXXX)
# The binary's own preferences live in the real home whatever the fresh one says: a name of its own for each run keeps
# them apart from any file already there, and this removes them.
NAME="one-star-check-${WORK:e}"
PLIST=~/Library/Preferences/$NAME.plist
[[ -e $PLIST ]] && { echo "One star check: $PLIST is already there; not running"; trash "$WORK"; exit 1; }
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
{ find Screendrop -name '*.swift' ! -name AppEntry.swift; print -r -- scripts/check-one-star.swift; } >| "$WORK/sources"
xcrun swiftc -parse-as-library -module-name Screendrop -target "$(uname -m)-apple-macos26.0" \
    -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -D DEBUG \
    -I "$PRODUCTS" -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE" \
    "$PRODUCTS/DockProgress.o" "@$WORK/sources" -o "$WORK/$NAME" >| "$WORK/build.log" 2>&1 \
    || { echo "One star check: compiling failed"; grep -E 'error:' "$WORK/build.log" | head -20; exit 1; }
CFFIXED_USER_HOME="$WORK/home" ONE_STAR_HOME="$WORK/home" HARNESS_TEMP_DIR="$WORK/home/tmp/" DYLD_INSERT_LIBRARIES="$WORK/harness-guard.dylib" \
    "$WORK/$NAME" "$OUTPUT"
