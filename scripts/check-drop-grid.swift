// Built by check-drop-grid.sh with today's sources: measures and lays out the real
// ShakeShelfView inside never-shown panels (both local-only and Cloud + Gallery layouts)
// so a regression that expands the grid to the 2000 pt proposal width fails immediately.
import AppKit
import SwiftUI

@main enum DropGridCheck {
    static var failures = 0

    static func expect(_ ok: Bool, _ what: String) {
        print((ok ? "ok    " : "FAIL  ") + what)
        if !ok { failures += 1 }
    }

    static func main() {
        _ = NSApplication.shared
        let sampleFiles = [URL(fileURLWithPath: "/tmp/sample-screenshot.png")]

        checkLayout(
            name: "local-only (2 quick + 3 chains + Stage Tray)",
            tiles: [.optimize, .webP],
            chains: Array(DropPipeline.builtInPresets.filter { !$0.requiresCloud }.prefix(3)),
            files: sampleFiles,
            expectedTileCount: 6,
            maxWidth: 500
        )

        checkLayout(
            name: "cloud + gallery (5 quick + 3 chains + Stage Tray)",
            tiles: ShakeToUpload.Tile.allCases,
            chains: Array(DropPipeline.builtInPresets.prefix(3)),
            files: sampleFiles,
            expectedTileCount: 9,
            maxWidth: 600
        )

        checkMenuBarDropAnchors()

        print(failures == 0 ? "Drop grid check passed" : "Drop grid check FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    static func checkMenuBarDropAnchors() {
        let left = CGRect(x: -418, y: 1050, width: 38, height: 30)
        let right = CGRect(x: 1502, y: 1050, width: 38, height: 30)
        let frames = [left, right]
        for frame in frames {
            let pointer = CGPoint(x: frame.midX, y: frame.minY - 7)
            expect(MenuBarDropMonitor.dropAnchor(at: pointer, in: frames) == frame,
                   "menu-bar drag opens under the icon at x=\(Int(frame.midX))")
        }
        expect(MenuBarDropMonitor.dropAnchor(at: .zero, in: frames) == nil,
               "menu-bar drag outside every icon opens no shelf")

        let secondary = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        expect(MenuBarDropMonitor.resultAnchor(usedDisplay: secondary, mainDisplay: main, in: frames) == left,
               "clicking the secondary menu bar anchors results under its icon")
        expect(MenuBarDropMonitor.resultAnchor(usedDisplay: nil, mainDisplay: main, in: frames) == right,
               "opening results without a pointer event uses the main display's icon")
        expect(MenuBarDropMonitor.resultAnchor(usedDisplay: secondary, mainDisplay: main, in: [right]) == right,
               "results fall back to the main display if the used display no longer has an icon")
    }

    static func checkLayout(
        name: String,
        tiles: [ShakeToUpload.Tile],
        chains: [DropPipeline],
        files: [URL],
        expectedTileCount: Int,
        maxWidth: CGFloat
    ) {
        let view = ShakeShelfView(tiles: tiles, chains: chains, files: files, isUploading: false)
        let measured = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        expect(measured.width >= 300 && measured.width <= maxWidth,
               "\(name): measured width \(Int(measured.width.rounded())) pt is within 300...\(Int(maxWidth)) pt")
        expect(measured.height >= 180 && measured.height <= 360,
               "\(name): measured height \(Int(measured.height.rounded())) pt is within 180...360 pt")

        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: measured),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        let container = NSView(frame: CGRect(origin: .zero, size: measured))
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.frame = container.bounds
        container.addSubview(host)
        panel.contentView = container
        container.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        container.layoutSubtreeIfNeeded()

        let pill = ShakeShelfDrop.pillFrame(in: container.bounds, margin: ShakeShelfView.margin)
        let markers = ShelfTileMarker.MarkerView.all(under: container)
        expect(markers.count == expectedTileCount,
               "\(name): found \(markers.count) tile markers (expected \(expectedTileCount))")

        let rects = markers.map { $0.convert($0.bounds, to: container) }
        let allInsidePill = rects.allSatisfy { rect in
            rect.width >= 80 && rect.height >= 56 && pill.insetBy(dx: -1, dy: -1).contains(rect)
        }
        expect(allInsidePill, "\(name): every tile marker fits inside pill \(NSStringFromRect(pill)): \(rects.map(NSStringFromRect).joined(separator: " "))")

        var anyOverlap = false
        for i in rects.indices {
            for j in (i + 1)..<rects.count {
                if rects[i].insetBy(dx: 1, dy: 1).intersects(rects[j].insetBy(dx: 1, dy: 1)) {
                    anyOverlap = true
                }
            }
        }
        expect(!anyOverlap, "\(name): no tile markers overlap")
    }
}
