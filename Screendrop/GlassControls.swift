//
//  GlassControls.swift
//  Screendrop
//
//  Liquid Glass building blocks, ported from upstream v0.35 (CC0). Only the
//  capsule button the inspector's popovers use is here so far; upstream's
//  icon, menu and action capsules come over when something needs them.
//  Each control is one glass shape; callers group them in a
//  `GlassEffectContainer` and give each a `glassEffectID` so controls that
//  appear or leave are born out of, and melt back into, their neighbours
//  instead of fading in place.
//
//  The container's spacing must stay below the resting gap between shapes:
//  glass closer than the container spacing merges, so a wider resting gap is
//  what lets a shape settle as its own clean capsule after the morph.
//
//  A selected or prominent control is filled with the system accent
//  (`Palette.accent`, called "inked" below); every other control is clear
//  glass with label-colored glyphs.
//

import AppKit
import SwiftUI

enum GlassMetrics {
    /// Glass closer than this melts together while shapes move.
    static let containerSpacing: CGFloat = 6
    /// Resting gap between neighbouring glass shapes; wider than
    /// `containerSpacing` so settled shapes stand apart.
    static let gap: CGFloat = 8
    /// Small icon buttons in docks and floating bars.
    static let buttonSize: CGFloat = 30
    /// Compact buttons inside forms and lists.
    static let compactHeight: CGFloat = 26
    /// Primary actions, such as an inspector footer's export capsule.
    static let actionHeight: CGFloat = 34
    /// Glyph size inside a `buttonSize` control.
    static let symbolSize: CGFloat = 12
    /// Smoked dark tint opacity in Dark mode so floating chrome (capsules, chips,
    /// empty-state plates, editor/Studio docks) matches the floating sidebar panes.
    static let darkTintOpacity: Double = 0.30
}

extension Glass {
    /// Regular Liquid Glass tinted in Dark mode to match the floating sidebar and inspector panes,
    /// and untinted in Light mode.
    static func floating(dark: Bool) -> Glass {
        dark ? .regular.tint(.black.opacity(GlassMetrics.darkTintOpacity)) : .regular
    }
}

private extension Glass {
    /// Clear glass (or floating chrome glass when requested), accent glass when selected or prominent,
    /// or a functional tint.
    static func screendrop(isInked: Bool, tint: Color?, isEnabled: Bool, darkFloating: Bool) -> Glass {
        var glass = darkFloating ? Glass.floating(dark: true) : Glass.regular
        if let tint {
            glass = Glass.regular.tint(tint)
        } else if isInked {
            glass = Glass.regular.tint(Palette.accent.opacity(isEnabled ? 1 : 0.35))
        }
        return glass.interactive(isEnabled)
    }
}

private func glassForeground(isInked: Bool, tint: Color?, isEnabled: Bool) -> Color {
    if tint != nil { return .white.opacity(isEnabled ? 1 : 0.5) }
    if isInked { return Palette.onAccent.opacity(isEnabled ? 1 : 0.5) }
    return isEnabled ? Palette.label : Palette.disabledLabel
}

// MARK: - Buttons

/// A round glass icon button. `isOn` inks it solid, for the selected tool in
/// a dock. Disabled buttons keep their glass but drop the interactive press
/// response and dim their glyph.
struct GlassIconButton: View {
    let systemImage: String
    let help: String
    var size: CGFloat = GlassMetrics.buttonSize
    var symbolSize: CGFloat = GlassMetrics.symbolSize
    var isOn = false
    /// A functional color such as `Palette.record`; wins over `isOn`.
    var tint: Color? = nil
    /// Set true for buttons floating directly over the workspace picture (Library, Studio dock)
    /// so they wear the same Dark mode tint as the surrounding chrome.
    var matchesFloatingChrome = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: symbolSize, weight: .semibold))
                .foregroundStyle(glassForeground(isInked: isOn, tint: tint, isEnabled: isEnabled))
                .contentTransition(.symbolEffect(.replace.downUp))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.screendrop(isInked: isOn, tint: tint, isEnabled: isEnabled,
                                 darkFloating: matchesFloatingChrome && colorScheme == .dark), in: .circle)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A glass capsule holding an optional icon and a title. `isProminent` inks
/// it solid for the one primary action of a surface.
struct GlassCapsuleButton: View {
    let title: String
    var systemImage: String? = nil
    var height: CGFloat = GlassMetrics.buttonSize
    var isProminent = false
    /// A functional color such as `Palette.record`; wins over `isProminent`.
    var tint: Color? = nil
    /// Set true for buttons floating directly over the workspace picture.
    var matchesFloatingChrome = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: height < 28 ? 10.5 : GlassMetrics.symbolSize - 1, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                }
                Text(title)
                    .font(.system(size: height < 28 ? 11.5 : 12, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                    .contentTransition(.interpolate)
            }
            .foregroundStyle(glassForeground(isInked: isProminent, tint: tint, isEnabled: isEnabled))
            .padding(.horizontal, height < 28 ? 11 : 13)
            .frame(height: height)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.screendrop(isInked: isProminent, tint: tint, isEnabled: isEnabled,
                                 darkFloating: matchesFloatingChrome && colorScheme == .dark), in: .capsule)
    }
}

/// A glass circle holding one symbol, for an action that floats over content.
struct GlassCircleButton: View {
    let title: String
    let systemImage: String
    var size: CGFloat = GlassMetrics.buttonSize
    /// Set true for buttons floating directly over the workspace picture.
    var matchesFloatingChrome = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(glassForeground(isInked: false, tint: nil, isEnabled: isEnabled))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.screendrop(isInked: false, tint: nil, isEnabled: isEnabled,
                                 darkFloating: matchesFloatingChrome && colorScheme == .dark), in: .circle)
        .help(title)
        .accessibilityLabel(title)
    }
}
