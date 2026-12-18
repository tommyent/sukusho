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
    /// Clicking a stripe; nil leaves the stripes inert.
    var onCopy: ((Int, String) -> Void)?
    var onRemove: ((Int, String) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let labelFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)

    var body: some View {
        GeometryReader { proxy in
            // Labels turn upright once a stripe is narrower than "#RRGGBB" across.
            let upright = proxy.size.width / CGFloat(max(hexes.count, 1)) < 58
            HStack(spacing: 0) {
                ForEach(Array(hexes.enumerated()), id: \.offset) { index, hex in
                    stripe(index, hex, upright: upright)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: copiedIndex)
    }

    @ViewBuilder private func stripe(_ index: Int, _ hex: String, upright: Bool) -> some View {
        let ink: Color = PaletteColorContrast.labelIsDark(hex: hex) ? .black.opacity(0.85) : .white
        let face = Rectangle()
            .fill(Color(clipboardHex: hex) ?? .clear)
            .overlay(alignment: .bottom) {
                if showsLabels { label(copiedIndex == index ? "Copied" : hex, ink: ink, upright: upright) }
            }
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
            .contentShape(Rectangle())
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
