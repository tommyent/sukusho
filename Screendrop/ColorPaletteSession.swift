import Foundation

/// The floating palette's colours, uppercase `#RRGGBB` in the order picked, and what was last copied of them: the end
/// of picking copies the whole palette once, and only when it changed since that copy (`ColorPalettePanel`).
nonisolated struct ColorPaletteSession: Equatable, Sendable {
    private(set) var colors: [String] = []
    private(set) var lastCopiedColors: [String] = []

    enum AddResult: Equatable, Sendable {
        case added(Int)
        /// Already in the palette at this index: nothing is added, its stripe pulses.
        case duplicate(Int)
    }

    @discardableResult
    mutating func add(_ hex: String) -> AddResult {
        let hex = hex.uppercased()
        if let index = colors.firstIndex(of: hex) { return .duplicate(index) }
        colors.append(hex)
        return .added(colors.count - 1)
    }

    mutating func removeLast() -> String? {
        colors.popLast()
    }

    mutating func remove(at index: Int) -> String? {
        colors.indices.contains(index) ? colors.remove(at: index) : nil
    }

    /// What the end of picking copies: nil when there's nothing, or nothing new since the last copy.
    mutating func clipboardPayloadIfChanged() -> String? {
        guard colors != lastCopiedColors else { return nil }
        return copyAllPayload()
    }

    /// Copy All: one colour as `#FEAA09`, several one per line with no trailing newline; nil when empty.
    mutating func copyAllPayload() -> String? {
        guard !colors.isEmpty else { return nil }
        lastCopiedColors = colors
        return colors.joined(separator: "\n")
    }
}
