import AppKit
import SwiftUI

/// A palette as equal vertical stripes, edge to edge: a palette card's face and tiles without labels, the preview
/// with each hex near the bottom of its stripe in whichever of black or white reads better on it.
struct PaletteStripes: View {
    let hexes: [String]
    var showsLabels = false
    /// The stripe whose label says "Copied" for a moment.
    var copiedIndex: Int?
    /// The stripe that shows the remove handle.
    var hoveredIndex: Int?
    /// The stripe that flashes, for a colour picked again.
    var pulsedIndex: Int?
    /// The hovered stripe grows a little at its neighbours' expense (the floating palette), unless Reduce Motion is on.
    var widensHovered = false
    /// Clicking a stripe; nil leaves the stripes inert.
    var onCopy: ((Int, String) -> Void)?
    var onRemove: ((Int, String) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let labelFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)

    var body: some View {
        GeometryReader { proxy in
            let widths = Self.widths(count: hexes.count, total: proxy.size.width,
                                     widened: widensHovered && !reduceMotion ? hoveredIndex : nil)
            // Labels turn upright once a stripe is narrower than "#RRGGBB" across; all of them, hovered or not.
            let upright = proxy.size.width / CGFloat(max(hexes.count, 1)) < 58
            HStack(spacing: 0) {
                ForEach(Array(hexes.enumerated()), id: \.offset) { index, hex in
                    stripe(index, hex, upright: upright)
                        .frame(width: widths[index])
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: copiedIndex)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hoveredIndex)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: pulsedIndex)
    }

    /// Equal shares of `total`; a `widened` stripe takes a quarter more, which its neighbours give up evenly, so the
    /// stripe under the pointer always still covers its own equal share.
    static func widths(count: Int, total: CGFloat, widened: Int?) -> [CGFloat] {
        guard count > 0 else { return [] }
        let base = total / CGFloat(count)
        guard count > 1, let widened, (0..<count).contains(widened) else { return Array(repeating: base, count: count) }
        let extra = base / 4
        return (0..<count).map { $0 == widened ? base + extra : base - extra / CGFloat(count - 1) }
    }

    @ViewBuilder private func stripe(_ index: Int, _ hex: String, upright: Bool) -> some View {
        let ink: Color = PaletteColorContrast.labelIsDark(hex: hex) ? .black.opacity(0.85) : .white
        let face = Rectangle()
            .fill(Color(clipboardHex: hex) ?? .clear)
            .overlay { Rectangle().fill(.white.opacity(pulsedIndex == index ? 0.45 : 0)) }
            .overlay(alignment: .bottom) {
                if showsLabels { label(copiedIndex == index ? "Copied" : hex, ink: ink, upright: upright) }
            }
            .contentShape(Rectangle())
        Group {
            if let onCopy {
                Button { onCopy(index, hex) } label: { face }
                    .buttonStyle(.plain)
                    .help("Copy \(hex)")
                    .accessibilityLabel("\(hex), color \(index + 1) of \(hexes.count)")
                    .accessibilityHint("Copies this color.")
            } else {
                face.accessibilityElement().accessibilityLabel(hex)
            }
        }
        // Beside the copy button, not in its label: a button inside another's label doesn't reliably get the click.
        .overlay(alignment: .top) {
            if let onRemove, hoveredIndex == index {
                Button { onRemove(index, hex) } label: {
                    Capsule().fill(ink).frame(width: 16, height: 3).padding(DS.Space.m).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Remove \(hex)")
                .accessibilityLabel("Remove \(hex)")
            }
        }
        .contextMenu {
            if let onRemove {
                if let onCopy { Button("Copy") { onCopy(index, hex) } }
                Button("Remove") { onRemove(index, hex) }
            }
        }
        .accessibilityActions {
            if let onRemove { Button("Remove") { onRemove(index, hex) } }
        }
    }

    private func label(_ text: String, ink: Color, upright: Bool) -> some View {
        let width = ceil((text as NSString).size(withAttributes: [.font: Self.labelFont]).width)
        return Text(text)
            .font(Font(Self.labelFont))
            .foregroundStyle(ink)
            .fixedSize()
            .rotationEffect(.degrees(upright ? -90 : 0))
            // The rotated label's own footprint, so it sits on the bottom edge.
            .frame(width: upright ? 16 : width, height: upright ? width : 16)
            .padding(.bottom, DS.Space.l)
    }
}
