#!/bin/zsh
# Measures and lays out the real ShakeShelfView Drop Grid in never-shown panels (local-only and
# Cloud + Gallery configurations) so a width-expansion regression (e.g. 2000 pt panel) fails
# immediately without launching the app.
# Usage: scripts/check-drop-grid.sh <Dev DerivedData folder>
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${1:?"usage: $0 <Dev DerivedData folder>"}
PRODUCTS="$DERIVED/Build/Products/Debug Dev"
SPARKLE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
[[ -f "$PRODUCTS/DockProgress.o" ]] || { echo "Drop grid check: build the Screendrop Dev scheme into $DERIVED first"; exit 1; }

WORK=$(mktemp -d /private/tmp/drop-grid-check.XXXXXX)
trap 'trash "$WORK"' EXIT
mkdir -p "$WORK/home"
{ find Screendrop -name '*.swift' ! -name AppEntry.swift; print -r -- scripts/check-drop-grid.swift; } >| "$WORK/sources"
xcrun swiftc -parse-as-library -wmo -Onone -module-name Screendrop -target "$(uname -m)-apple-macos26.0" \
    -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -D DEBUG \
    -I "$PRODUCTS" -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE" \
    "$PRODUCTS/DockProgress.o" "@$WORK/sources" -o "$WORK/check" >| "$WORK/build.log" 2>&1 \
    || { echo "Drop grid check: compiling failed"; grep -E 'error:' "$WORK/build.log" | head -20; exit 1; }
CFFIXED_USER_HOME="$WORK/home" "$WORK/check"
