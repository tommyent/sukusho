#!/bin/zsh
# Draws Send to Rex's list to PNGs, light and dark, with made-up agents (render-rex-agents.swift), compiled with the
# app's sources as render-command-palette.sh compiles them. Never launches the app and never asks Rex; a fresh home
# keeps the renders' theme choice out of yours.
# Usage: scripts/render-rex-agents.sh <Dev DerivedData folder> <output folder> [--cards | --themes]
# --cards draws the waiting sends' cards and the Library inspector's top (and, after the list, stops there) in place
# of the toolbars. --themes draws the list in Glass, Classic and Chip, light and dark, alone and against what opens it.
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${1:?"usage: $0 <Dev DerivedData folder> <output folder>"}
OUTPUT=${2:?"usage: $0 <Dev DerivedData folder> <output folder>"}
PRODUCTS="$DERIVED/Build/Products/Debug Dev"
SPARKLE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
[[ -f "$PRODUCTS/DockProgress.o" ]] || { echo "Rex agents render: build the Screendrop Dev scheme into $DERIVED first"; exit 1; }
WORK=$(mktemp -d /private/tmp/rex-agents-render.XXXXXX)
trap 'trash "$WORK"' EXIT
mkdir -p "$WORK/home" "$OUTPUT"
{ find Screendrop -name '*.swift' ! -name AppEntry.swift; print -r -- scripts/render-rex-agents.swift; } >| "$WORK/sources"
xcrun swiftc -parse-as-library -module-name Screendrop -target "$(uname -m)-apple-macos26.0" \
    -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -D DEBUG \
    -I "$PRODUCTS" -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE" \
    "$PRODUCTS/DockProgress.o" "@$WORK/sources" -o "$WORK/render" >| "$WORK/build.log" 2>&1 \
    || { echo "Rex agents render: compiling failed"; grep -E 'error:' "$WORK/build.log" | head -20; exit 1; }
CFFIXED_USER_HOME="$WORK/home" "$WORK/render" "$OUTPUT" "${@:3}"
