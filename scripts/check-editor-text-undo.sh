#!/bin/zsh
# Checks annotator text click-outside commit and Command-Z history against the real AnnotationEditorModel.
# Compiled with the app's sources and run in a fresh home with harness-guard.c loaded.
# Usage: scripts/check-editor-text-undo.sh <Dev DerivedData folder>
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${1:?"usage: $0 <Dev DerivedData folder>"}
PRODUCTS="$DERIVED/Build/Products/Debug Dev"
SPARKLE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
[[ -f "$PRODUCTS/DockProgress.o" ]] || { echo "Text undo check: build the Screendrop Dev scheme into $DERIVED first"; exit 1; }
WORK=$(mktemp -d /private/tmp/text-undo-check.XXXXXX)
NAME="text-undo-check-${WORK:e}"
PLIST=~/Library/Preferences/$NAME.plist
[[ -e $PLIST ]] && { echo "Text undo check: $PLIST is already there; not running"; trash "$WORK"; exit 1; }
cleanup() {
    trash "$WORK"
    for _ in {1..10}; do
        [[ -e $PLIST ]] && trash "$PLIST"
        sleep 0.2
    done
    return 0
}
trap cleanup EXIT
mkdir -p "$WORK/home/tmp"
xcrun clang -dynamiclib -framework Security -framework CoreGraphics -framework ApplicationServices \
    -Wno-deprecated-declarations -o "$WORK/harness-guard.dylib" scripts/harness-guard.c
{ find Screendrop -name '*.swift' ! -name AppEntry.swift; print -r -- scripts/check-editor-text-undo.swift; } >| "$WORK/sources"
xcrun swiftc -j "$(sysctl -n hw.ncpu)" -parse-as-library -module-name Screendrop -target "$(uname -m)-apple-macos26.0" \
    -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -D DEBUG \
    -I "$PRODUCTS" -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE" \
    "$PRODUCTS/DockProgress.o" "@$WORK/sources" -o "$WORK/$NAME" >| "$WORK/build.log" 2>&1 \
    || { echo "Text undo check: compiling failed"; grep -E 'error:' "$WORK/build.log" | head -20; exit 1; }
CFFIXED_USER_HOME="$WORK/home" TEXT_UNDO_HOME="$WORK/home" HARNESS_TEMP_DIR="$WORK/home/tmp/" DYLD_INSERT_LIBRARIES="$WORK/harness-guard.dylib" \
    "$WORK/$NAME"
