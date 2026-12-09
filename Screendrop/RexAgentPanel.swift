//
//  RexAgentPanel.swift
//  Screendrop
//
//  Send to Rex's list of agents in a borderless panel of its own, drawn on the theme's surface as the command palette is,
//  in every place it opens: a card's right-click menu, the inspector's and the editor's Rex buttons, the toolbar's end
//  and the Agent Prompt circle (sd-b5n1). A popover drew the system's frame and dark border round it in every theme.
//

import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Shows the list against what was clicked, one at a time. A click elsewhere, Esc, or its window closing closes it;
/// Return in its field sends, which closes it too.
@MainActor
final class RexAgentPanel {
    static let shared = RexAgentPanel()

    private var panel: CommandPalettePanel?
    private weak var anchor: NSView?
    private var keyMonitor: Any?
    /// The panel's size and place, set a turn after whatever asked: never inside a layout pass (`PaletteDeferredUpdate`).
    private lazy var placement = PaletteDeferredUpdate { [weak self] in self?.place() }
    private var size = CGSize(width: 1, height: 1)

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            let closing = note.object as AnyObject?
            MainActor.assumeIsolated {
                guard let self, let closing, closing === self.anchor?.window || closing === self.panel else { return }
                self.close(refocus: false)
            }
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let moved = note.object as AnyObject?
                MainActor.assumeIsolated {
                    guard let self, let moved, moved === self.anchor?.window else { return }
                    self.placement.request()
                }
            }
        }
    }

    var isVisible: Bool { panel?.isVisible == true }

    /// Opens `content` under `anchor` (over it where the screen has no room below), in the theme of `destination`'s
    /// windows. `anchor` nil, or not in a window, opens nothing.
    func show(on anchor: NSView?, destination: BackgroundDestination, @ViewBuilder content: () -> some View) {
        close(refocus: false)
        guard let anchor, let window = anchor.window else { return }
        self.anchor = anchor
        let panel = CommandPalettePanel(accessibilityLabel: "Send to Rex")
        let hosting = NSHostingView(rootView: content()
            .themedPanelSurface()
            .onGeometryChange(for: CGSize.self, of: \.size) { [weak self] size in self?.fit(size) }
            .windowAppearance(destination, usesWorkspace: false))
        // Measured with its intrinsic size (with none, `fittingSize` is 0 × 0), then sized by `fit` as it changes.
        hosting.sizingOptions = [.intrinsicContentSize]
        size = hosting.fittingSize
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.onResign = { [weak self, weak panel] in
            // A click elsewhere leaves the keyboard where the click put it.
            guard let self, let panel, self.panel === panel else { return }
            self.close(refocus: false)
        }
        self.panel = panel
        if let frame = frame() { panel.setFrame(frame, display: false) }
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
        focusField()
        DispatchQueue.main.async { [weak self] in self?.focusField() }
    }

    /// Closes it, once however often it's asked. `refocus` gives the window it opened over the keyboard back, as the
    /// command palette does: after Esc or a send, not after a click elsewhere or its window closing.
    func close(refocus: Bool = true) {
        guard let panel else { return }
        let parent = anchor?.window
        self.panel = nil
        panel.onResign = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentView = nil
        anchor = nil
        if refocus, let parent, parent.isVisible, NSApp.isActive, NSApp.modalWindow == nil { parent.makeKeyAndOrderFront(nil) }
    }

    private func fit(_ size: CGSize) {
        guard size.height > 0 else { return }
        self.size = size
        placement.request()
    }

    /// Only from `placement`, outside any layout pass. An anchor gone from its window, as a card scrolled away and
    /// reused, closes it.
    private func place() {
        guard let panel else { return }
        guard let frame = frame() else { return close(refocus: false) }
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }

    private func frame() -> NSRect? {
        guard let anchor, let window = anchor.window, !anchor.isHiddenOrHasHiddenAncestor else { return nil }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        return CommandPalettePanel.place(size: size, under: rect, visible: (window.screen ?? NSScreen.main)?.visibleFrame)
    }

    private func focusField() {
        guard let panel, panel.isKeyWindow, let field = CommandPalettePresenter.field(in: panel.contentView) else { return }
        if let editor = field.currentEditor(), panel.firstResponder === editor { return }
        panel.makeFirstResponder(field)
    }

    /// Esc closes it, unless an input method is mid-composition.
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel, event.window === panel, Int(event.keyCode) == kVK_Escape,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  (panel.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
            self.close()
            return nil
        }
    }
}

/// Why a host's list can't send just now, kept current by the host while its list is open: the panel's list is drawn
/// apart from the host's own views, which a popover's wasn't, so a reason read once would go stale.
@Observable
final class RexBusyReason {
    var text: String?
}

/// The list, reading its host's `RexBusyReason` as it changes.
struct RexAgentPickerWithBusy: View {
    @Binding var message: String
    let busy: RexBusyReason
    let onSend: (RexAgent) -> Void

    var body: some View {
        RexAgentPicker(message: $message, busy: busy.text, onSend: onSend)
    }
}

/// Send to Rex's Send: the theme's accent, darkened until its white word reads at 4.5:1, as the command palette's
/// chosen row is, never the system's bordered button.
struct RexSendButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DS.TypeScale.labelSemibold)
            .foregroundStyle(.white)
            .padding(.horizontal, DS.Space.ml)
            .frame(height: InspectorMetrics.controlHeight)
            .background(ThemedPanelSurface.liftedAccent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Where a view is drawn, to open Send to Rex's list against it, and to tell whether a toolbar button is on screen:
/// one the toolbar had no room for sits in its overflow (») menu, with nothing to open against.
final class RexAnchor {
    fileprivate(set) weak var view: NSView?

    var isOnScreen: Bool {
        guard let view, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return false }
        return !view.visibleRect.isEmpty
    }
}

/// Put behind a view, to keep its `RexAnchor`.
struct RexAnchorProbe: NSViewRepresentable {
    let anchor: RexAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}
