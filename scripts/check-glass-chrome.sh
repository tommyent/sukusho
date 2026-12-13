#!/bin/zsh
# The floating chrome (sd-11go): check-glass-chrome.swift, compiled with today's sources, checks the 34 pt height and
# the box measured around macOS's own buttons in real (never-shown) windows at three widths, the glass capsule under
# them while they float and none over an open sidebar pane, the toggles' glass over the picture and none inside a
# pane, a render of the in-pane toggle on a uniform grey that must show the icon and nothing else (no disc, ring or
# shadow), a toolbar toggle's icon drawn inside its glass rather than under it, and the shared Show and Hide controls. Then it holds each host to those shared controls and the Library's
# header to the measured height, by its source. Never launches the app.
# Usage: scripts/check-glass-chrome.sh <Dev DerivedData folder>
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=${1:?"usage: $0 <Dev DerivedData folder>"}
PRODUCTS="$DERIVED/Build/Products/Debug Dev"
SPARKLE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
[[ -f "$PRODUCTS/DockProgress.o" ]] || { echo "Glass chrome check: build the Screendrop Dev scheme into $DERIVED first"; exit 1; }

failed=0
guard() {   # file, pattern, what: the file must contain the pattern
    grep -qF -- "$2" "Screendrop/$1" || { echo "FAIL  source: $3 ($1 lacks: $2)"; failed=1; return 0; }
    echo "ok    source: $3"
}
refuse() {  # file, pattern, what: the file must not contain the pattern
    ! grep -qF -- "$2" "Screendrop/$1" || { echo "FAIL  source: $3 ($1 has: $2)"; failed=1; return 0; }
    echo "ok    source: $3"
}
guard CaptureLibraryView.swift 'let headerHeight = glassMetrics.diameter' "the Library's header is the measured height"
# The header's row has the same modifier, so the pill's is the one right before its capsule.
if grep -F -A1 '.frame(height: headerHeight)' Screendrop/CaptureLibraryView.swift | grep -qF '.background { CapsuleGlass()'; then
    echo "ok    source: the title pill takes the header's height"
else
    echo "FAIL  source: the title pill takes the header's height"; failed=1
fi
guard CaptureLibraryView.swift '.frame(height: onGlass ? glassMetrics.diameter : nil)' "the search pill takes the measured height"
for host in CaptureLibraryView.swift SettingsView.swift; do
    guard $host 'glassSidebarCollapseOverlay(' "$host: Hide Sidebar is the shared in-pane toggle"
    guard $host 'title: "Show Sidebar"' "$host: Show Sidebar is the shared toggle"
done
guard CaptureLibraryView.swift 'glassInspectorCollapseOverlay' "the Library: Hide Inspector is the shared in-pane toggle"
guard CaptureLibraryView.swift '.glassInspectorToggleOverlay(' "the Library: Show Inspector is the shared corner toggle"
for host in AnnotationEditorWindow.swift RecordingStudioWindow.swift; do
    guard $host '.glassInspectorCollapseOverlay(' "$host: Hide Inspector is the shared in-pane toggle"
    guard $host 'InspectorToolbarToggle(' "$host: Show Inspector is the shared toolbar toggle"
    refuse $host 'Label(isInspectorPresented ?' "$host: no toolbar inspector button of its own"
done
guard RecordingStudioTimelineDock.swift 'GlassCapsuleButton(title: title, systemImage: systemImage, matchesFloatingChrome: inBar' "Studio's labeled add buttons, opened in the bar, wear its shade"
guard RecordingStudioTimelineDock.swift 'GlassIconButton(systemImage: systemImage, help: help, matchesFloatingChrome: inBar' "Studio's add icons, opened in the bar, wear its shade"
# Toolbar toggles carry their icon inside the glass (a glass background there covers the icon, sd-q6eg).
guard SettingsView.swift 'inToolbar: true' "Settings: the toolbar's Show Sidebar puts its icon inside the glass"
guard AnnotationEditorChrome.swift 'diameter: diameter, inToolbar: true' "the editor's and Studio's toolbar toggle puts its icon inside the glass"

OUT=$(mktemp -d /private/tmp/glass-chrome.XXXXXX)
trap 'trash "$OUT"' EXIT
mkdir -p "$OUT/home" "$OUT/out"
ditto Screendrop "$OUT/Screendrop"
ditto scripts/check-glass-chrome.swift "$OUT/check-glass-chrome.swift"
{ find "$OUT/Screendrop" -name '*.swift' ! -name AppEntry.swift; print -r -- "$OUT/check-glass-chrome.swift"; } >| "$OUT/sources"
xcrun swiftc -parse-as-library -module-name Screendrop -target "$(uname -m)-apple-macos26.0" \
    -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -D DEBUG \
    -I "$PRODUCTS" -F "$SPARKLE" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE" \
    "$PRODUCTS/DockProgress.o" "@$OUT/sources" -o "$OUT/check" >| "$OUT/build.log" 2>&1 \
    || { echo "Glass chrome check: compiling failed"; tail -20 "$OUT/build.log"; exit 1; }
# A fresh home: no saved theme or preference reaches the check.
CFFIXED_USER_HOME="$OUT/home" "$OUT/check" "$OUT/out" || failed=1
if (( failed )); then
    keep=$(mktemp -d /private/tmp/glass-chrome-fail.XXXXXX)
    cp "$OUT"/out/*.png "$keep/" 2>/dev/null || true
    echo "Glass chrome check FAILED; renders kept in $keep"
    exit 1
fi
echo "Glass chrome check passed"
