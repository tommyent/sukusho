//
//  InspectorFieldChrome.swift
//  Screendrop
//
//  Shared inspector tokens and pill field chrome used across the editors,
//  Library inspector, and Settings.
//

import AppKit
import SwiftUI

// MARK: - Tokens

/// The inspector's layout, built on the app-wide `DS` scale.
enum InspectorMetrics {
    /// Horizontal inset applied to every section's content.
    static let horizontalPadding: CGFloat = DS.Space.l
    /// Vertical padding above/below each section's content. Sections are
    /// separated by this whitespace alone - no rules - so it stays generous.
    /// Off the `DS` scale on purpose: the user tuned the editor's air (sd-yec).
    static let sectionVerticalPadding: CGFloat = 14
    /// Gap between a section header and its content.
    static let headerSpacing: CGFloat = DS.Space.ml
    /// Gap between stacked rows inside a section.
    static let rowSpacing: CGFloat = DS.Space.m
    /// Gap between a group sub-label and its content.
    static let groupLabelSpacing: CGFloat = DS.Space.s
    /// Gap between labelled groups inside one section.
    static let groupSpacing: CGFloat = DS.Space.xl

    /// The one true height for every interactive field (scrub fields, menus,
    /// steppers, pickers, segmented controls).
    static let controlHeight: CGFloat = 28
    static let sliderHeight: CGFloat = controlHeight
    /// Corner radius for fields and segmented tracks: half the control
    /// height, so every field is a pill like the segmented controls.
    static let fieldRadius: CGFloat = controlHeight / 2
    /// Room inside a pill field at each end, so labels and values clear its
    /// rounded ends.
    static let fieldInset: CGFloat = 12
    static let sliderRadius: CGFloat = fieldRadius
    /// Shared inner inset for compound controls such as segmented pickers,
    /// tool grids, and placement surfaces.
    static let controlInset: CGFloat = 2
    /// Corner radius for square tiles (swatches, tool cells, wallpapers).
    static let tileRadius: CGFloat = DS.Radius.s

    /// Fixed width for left-aligned row labels so values line up.
    static let labelColumnWidth: CGFloat = 58
    /// Radius for inset list surfaces (subtitle list, transcript).
    static let listRadius: CGFloat = DS.Radius.m

    /// Inspector column widths shared by every editor.
    static let columnMinWidth: CGFloat = 260
    static let columnIdealWidth: CGFloat = 280
    static let columnMaxWidth: CGFloat = 440
}

enum InspectorControlPalette {
    /// The opaque surface every fill below is tuned against. Track and
    /// selection fills sit at 4–10% opacity, so they only read as a control
    /// when something solid is behind them - over a popover's vibrancy they
    /// wash out to nothing. Any presentation hosting these controls has to
    /// paint this itself.
    static func panelBackground(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(nsColor: .windowBackgroundColor) : .white
    }

    static func trackFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.04)
    }

    static func selectionFill(for colorScheme: ColorScheme) -> Color {
        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.075)
    }

    /// A selected segment or tool: a raised white chip in light mode, a
    /// brighter fill in dark mode. No outline in either.
    static func selectedChipFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.13) : .white
    }

    static func selectedChipShadow(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? .clear : Color.black.opacity(0.14)
    }

    /// Every inspector sub-label and hint, one step below the black section
    /// headers. macOS's secondary label in dark mode (6.9:1 on the panel);
    /// in light mode that measures 3.1:1 against white, under AA's 4.5:1,
    /// so it's 60% black there: #666666, 5.7:1 on the inspector's white.
    static let label = Color(nsColor: NSColor(name: "InspectorLabel") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .secondaryLabelColor
            : NSColor.black.withAlphaComponent(0.6)
    })

    static var hoverFill: Color { Color.primary.opacity(0.04) }
    static var border: Color { Color.primary.opacity(0.10) }
    static var selectedForeground: Color { Color.primary.opacity(0.92) }
}

// MARK: - Typography

extension Font {
    /// Section title, e.g. "Background". Title-case, quietly prominent.
    static let inspectorSectionHeader = DS.TypeScale.labelSemibold
    /// Field / row label, e.g. "Color".
    static let inspectorLabel = DS.TypeScale.label
    /// Value text rendered inside or beside a field.
    static let inspectorValue = DS.TypeScale.labelMedium
    /// Numeric readout for sliders/steppers.
    static let inspectorNumeric = DS.TypeScale.labelMedium.monospacedDigit()
    /// Text labels inside segmented controls.
    static let inspectorSegment = DS.TypeScale.labelMedium
}

// MARK: - Field chrome

/// The uniform "field" background - a subtly filled, borderless rounded
/// rectangle at the standard control height. Used by every input affordance so
/// menus, steppers and pickers share one silhouette.
private struct InspectorFieldChrome: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var height: CGFloat?
    var cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(height: height)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(InspectorControlPalette.trackFill(for: colorScheme))
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

extension View {
    /// Applies the standard inspector field chrome.
    func inspectorField(
        height: CGFloat? = InspectorMetrics.controlHeight,
        cornerRadius: CGFloat = InspectorMetrics.fieldRadius
    ) -> some View {
        modifier(InspectorFieldChrome(height: height, cornerRadius: cornerRadius))
    }
}
