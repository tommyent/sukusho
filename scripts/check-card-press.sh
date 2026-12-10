#!/bin/zsh
# A click on a Library card moves its face (check-card-press.swift): pressed sinks it without shading the picture,
# selected raises it, Classic and Chip, light and dark. Compiled with the app's sources as check-one-star.sh compiles
# them, run in a fresh home with harness-guard.c loaded. Never launches the app. The motion between the states
# (springs, no layer added or removed) is held by LibraryLogicTests; its feel needs the live app.
# Usage: scripts/check-card-press.sh <Dev DerivedData folder> [base revision]
#   With a base revision, it also renders that revision's sources and expects them to fail (proof the check bites).
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${1:?"usage: $0 <Dev DerivedData folder> [base revision]"}
BASE=${2:-}
PRODUCTS="$DERIVED/Build/Products/Debug Dev"
SPARKLE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
[[ -f "$PRODUCTS/DockProgress.o" ]] || { echo "Card press check: build the Screendrop Dev scheme into $DERIVED first"; exit 1; }
WORK=$(mktemp -d /private/tmp/card-press-check.XXXXXX)
# The binary's own preferences live in the real home whatever the fresh one says: a name of its own for each run keeps
# them apart from any file already there, and this removes them.
NAME="card-press-check-${WORK:e}"
PLIST=~/Library/Preferences/$NAME.plist
[[ -e $PLIST ]] && { echo "Card press check: $PLIST is already there; not running"; trash "$WORK"; exit 1; }
cleanup() {
    trash "$WORK"
    for _ in {1..30}; do
        [[ -e $PLIST ]] && trash $PLIST
        sleep 0.5
    done
    return 0
}
trap cleanup EXIT
mkdir -p "$WORK/home/tmp" "$WORK/head-out" "$WORK/base-out"
xcrun clang -dynamiclib -framework Security -framework CoreGraphics -framework ApplicationServices \
    -Wno-deprecated-declarations -o "$WORK/harness-guard.dylib" scripts/harness-guard.c
# The sources as they are now, so edits made while it compiles can't mix in.
ditto Screendrop "$WORK/head/Screendrop"
ditto scripts/check-card-press.swift "$WORK/check-card-press.swift"
[[ -n $BASE ]] && { git archive "$BASE" Screendrop | (mkdir -p "$WORK/base" && tar -x -C "$WORK/base"); }

build() {   # sources folder, output binary
    { find "$1" -name '*.swift' ! -name AppEntry.swift; print -r -- "$WORK/check-card-press.swift"; } >| "$2.sources"
    xcrun swiftc -parse-as-library -module-name Screendrop -target "$(uname -m)-apple-macos26.0" \
        -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
        -enable-upcoming-feature NonisolatedNonsendingByDefault -D DEBUG \
        -I "$PRODUCTS" -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE" \
        "$PRODUCTS/DockProgress.o" "@$2.sources" -o "$2" >| "$2.log" 2>&1 \
        || { echo "Card press check: compiling $1 failed"; grep -E 'error:' "$2.log" | head -20; return 1; }
}
run() {   # binary, output folder
    CFFIXED_USER_HOME="$WORK/home" HARNESS_TEMP_DIR="$WORK/home/tmp/" DYLD_INSERT_LIBRARIES="$WORK/harness-guard.dylib" \
        "$1" "$2"
}
build "$WORK/head/Screendrop" "$WORK/$NAME" & head=$!
[[ -n $BASE ]] && { build "$WORK/base/Screendrop" "$WORK/$NAME-base" & base=$!; }
compiled=1
wait $head || compiled=0
[[ -n $BASE ]] && { wait $base || compiled=0; }
(( compiled )) || exit 1
if [[ -n $BASE ]]; then
    echo "--- $BASE (expected to fail):"
    if run "$WORK/$NAME-base" "$WORK/base-out"; then echo "Card press check: $BASE passed too, so the check doesn't bite"; exit 1; fi
    echo "--- today's sources:"
fi
run "$WORK/$NAME" "$WORK/head-out"
