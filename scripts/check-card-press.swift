// A click on a Library card moves its face, in every recipe ImageRenderer can draw (Classic and Chip, light and
// dark; Glass's frost needs the live app but takes the same offset): built by check-card-press.sh with the app's
// sources. Each card's picture is one flat colour, rendered at 2x at rest, pressed and selected, and:
// - pressed sinks the face (the picture's top edge 1 px lower or more) and leaves the picture's colour alone, where
//   Chip used to stay put under a black fill;
// - selected raises it (3 px higher or more), the owner's "raised look" (2026-12-10).
//   check-card-press <output folder>
// Exits 2 when a card fails, 5 when Sukusho's folders aren't in the check's own home, 1 on any other error, so a
// base revision that is meant to fail can't pass the proof by crashing.
import AppKit
import SwiftUI

@main enum CheckCardPress {
    static let themes = ["chip-light", "chip-dark", "classic-light", "classic-dark"]
    static let width: CGFloat = 220
    static let blue = (r: 0.35, g: 0.55, b: 0.75)

    enum State: String, CaseIterable { case rest, pressed, selected }

    @MainActor static func main() throws {
        let home = ProcessInfo.processInfo.environment["CARD_PRESS_HOME"] ?? ""
        let support = ScreendropStorage.applicationSupportDirectory.resolvingSymlinksInPath().path
        let isolated = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard home.hasPrefix("/private/tmp/"), support.hasPrefix(isolated + "/"), temporary.hasPrefix(isolated + "/") else {
            print("ABORT: Sukusho's storage or temporary folder isn't in the check's own home: \(support), \(temporary)")
            exit(5)
        }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        var failures: [String] = []
        for theme in themes {
            let dark = theme.hasSuffix("dark")
            var top: [State: Int] = [:], centre: [State: [UInt8]] = [:]
            for state in State.allCases {
                let (pixels, columns) = try render(theme: theme, dark: dark, state: state)
                try Data(pixels).write(to: folder.appending(path: "\(theme)-\(state.rawValue).rgba"))
                // Down the middle column: the first pixel of the picture's blue, then the colour halfway down it.
                let x = columns / 2
                func pixel(_ y: Int) -> [UInt8] { Array(pixels[(y * columns + x) * 4 ..< (y * columns + x) * 4 + 3]) }
                func isBlue(_ p: [UInt8]) -> Bool {
                    abs(Int(p[0]) - Int(blue.r * 255)) < 12 && abs(Int(p[1]) - Int(blue.g * 255)) < 12 && abs(Int(p[2]) - Int(blue.b * 255)) < 12
                }
                guard let edge = (0 ..< pixels.count / 4 / columns).first(where: { isBlue(pixel($0)) }) else {
                    failures.append("\(theme) \(state.rawValue): no picture found"); continue
                }
                top[state] = edge
                centre[state] = pixel(edge + 40)
            }
            guard let rest = top[.rest], let pressed = top[.pressed], let selected = top[.selected],
                  let restColour = centre[.rest], let pressedColour = centre[.pressed] else { continue }
            // 0.5 pt down and 2 pt up at 2x: exactly, so a press that travels too far fails too.
            if pressed - rest != 1 { failures.append("\(theme): a press should sink the face 1 px (picture top \(rest) → \(pressed) px)") }
            if rest - selected != 4 { failures.append("\(theme): selected should rise 4 px (picture top \(rest) → \(selected) px)") }
            if zip(restColour, pressedColour).contains(where: { abs(Int($0) - Int($1)) > 3 }) {
                failures.append("\(theme): a press shades the picture (\(restColour) → \(pressedColour))")
            }
            print("\(theme): picture top rest \(rest), pressed \(pressed), selected \(selected) px; centre \(restColour) → \(pressedColour) pressed")
        }
        if failures.isEmpty {
            print("Card press check passed: pressing sinks the face without shading it and selecting raises it, Classic and Chip, light and dark")
        } else {
            failures.forEach { print("Card press check FAILED: \($0)") }
            exit(2)
        }
    }

    @MainActor static func render(theme: String, dark: Bool, state: State) throws -> ([UInt8], Int) {
        let height = LibraryGridMetrics(width: width + 2 * LibraryGridMetrics.edgeMargin, cardWidth: width).cardHeight
        let card = LibraryGridCard(marks: LibraryCardMarks(cloud: nil, upload: nil, tall: false), cloudAction: {}) {
            Color(red: blue.r, green: blue.g, blue: blue.b)
        } caption: {
            LibraryGridCaption(date: Date(timeIntervalSinceReferenceDate: 816_000_000), saveAction: {}) { Text("Card") }
        }
        .modifier(LibraryCardSurface(layout: .grid, selected: state == .selected, hovering: false))
        .environment(\.libraryCellPressed, state == .pressed)
        .frame(width: width, height: height)
        // Room above and below, so a raised or sunk face stays inside the render.
        .padding(.vertical, 8)
        // The theme through the environment, as a window supplies it: nothing is written to preferences.
        .environment(\.appearanceThemeID, theme)
        .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 2
        var image: CGImage?
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance { image = renderer.cgImage }
        guard let image else { throw CocoaError(.fileWriteUnknown) }
        let flags = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: flags)!
        // A bitmap context's memory starts at the image's top row.
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: image.width * image.height * 4)), image.width)
    }
}
