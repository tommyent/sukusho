//
//  AnnotationKeyboard.swift
//  Screendrop
//

import AppKit
import SwiftUI

struct AnnotationKeyCommandHandler: NSViewRepresentable {
    let isEnabled: () -> Bool
    let onDelete: () -> Void
    let onSave: () -> Void
    let onCopy: () -> Void
    /// ⇧⌘C: the image as it is, not optimized.
    var onCopyOriginal: (() -> Void)? = nil
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onSelectAll: () -> Void
    let onSelectTool: (AnnotationTool) -> Void
    let onZoomIn: () -> Void
    let onZoomOut: () -> Void
    /// ⌘⌥+ (1) and ⌘⌥− (-1): the selected or next text one size step bigger or smaller.
    let onStepTextSize: (Int) -> Void
    let onFitCanvas: () -> Void
    let onActualSize: () -> Void
    let onToggleCrop: () -> Void
    let onApplyCrop: () -> Void
    let onCancelCrop: () -> Void
    let onNudgeCrop: (CGSize) -> Void
    let isCropping: () -> Bool
    /// Tab: copies the colour under the pointer; false when it isn't over the image.
    let onCopyColor: () -> Bool
    /// Cmd-V: pastes annotations or a picture; false without either so the key passes on.
    let onPaste: () -> Bool
    /// A held arrow key measures (an axis); its release, or the window
    /// losing focus, ends that (nil). Returns whether the key was used.
    let onMeasure: (PixelMeasureAxis?) -> Bool
    /// Live modifier state for the ruler (Option for sensitive edges, Shift for outer size).
    let onMeasureModifiers: (NSEvent.ModifierFlags, Bool) -> Void
    /// An arrow key with annotations selected: moves them by this many
    /// points. Returns false with nothing selected.
    let onNudge: (CGVector) -> Bool
    let onEscape: () -> Void

    func makeNSView(context: Context) -> AnnotationKeyCommandHandlerView {
        let view = AnnotationKeyCommandHandlerView()
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: AnnotationKeyCommandHandlerView, context: Context) {
        apply(to: nsView)
    }

    static func dismantleNSView(_ nsView: AnnotationKeyCommandHandlerView, coordinator: ()) {
        nsView.detach()
    }

    private func apply(to view: AnnotationKeyCommandHandlerView) {
        view.isEnabled = isEnabled
        view.onDelete = onDelete
        view.onSave = onSave
        view.onCopy = onCopy
        view.onCopyOriginal = onCopyOriginal
        view.onUndo = onUndo
        view.onRedo = onRedo
        view.onSelectAll = onSelectAll
        view.onSelectTool = onSelectTool
        view.onZoomIn = onZoomIn
        view.onZoomOut = onZoomOut
        view.onStepTextSize = onStepTextSize
        view.onFitCanvas = onFitCanvas
        view.onActualSize = onActualSize
        view.onToggleCrop = onToggleCrop
        view.onApplyCrop = onApplyCrop
        view.onCancelCrop = onCancelCrop
        view.onNudgeCrop = onNudgeCrop
        view.isCropping = isCropping
        view.onCopyColor = onCopyColor
        view.onPaste = onPaste
        view.onMeasure = onMeasure
        view.onMeasureModifiers = onMeasureModifiers
        view.onNudge = onNudge
        view.onEscape = onEscape
    }
}

final class AnnotationKeyCommandHandlerView: NSView {
    var isEnabled: (() -> Bool)?
    var onDelete: (() -> Void)?
    var onSave: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCopyOriginal: (() -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onSelectAll: (() -> Void)?
    var onSelectTool: ((AnnotationTool) -> Void)?
    var onZoomIn: (() -> Void)?
    var onZoomOut: (() -> Void)?
    var onStepTextSize: ((Int) -> Void)?
    var onFitCanvas: (() -> Void)?
    var onActualSize: (() -> Void)?
    var onToggleCrop: (() -> Void)?
    var onApplyCrop: (() -> Void)?
    var onCancelCrop: (() -> Void)?
    var onNudgeCrop: ((CGSize) -> Void)?
    var isCropping: (() -> Bool)?
    var onCopyColor: (() -> Bool)?
    var onPaste: (() -> Bool)?
    var onMeasure: ((PixelMeasureAxis?) -> Bool)?
    var onMeasureModifiers: ((NSEvent.ModifierFlags, Bool) -> Void)?
    var onNudge: ((CGVector) -> Bool)?
    var onEscape: (() -> Void)?

    /// An arrow key went down to measure and hasn't come up: its repeats keep
    /// measuring even once something is selected, never nudging (sd-xoh).
    private var isMeasuringHold = false
    private var localKeyMonitor: Any?
    private var localKeyUpMonitor: Any?
    private var localFlagsMonitor: Any?
    private var becomeKeyObserver: NSObjectProtocol?
    private var resignKeyObserver: NSObjectProtocol?
    private let clipboardResponder = AnnotationClipboardResponder()
    private weak var clipboardWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detachClipboardResponder()
        if let becomeKeyObserver {
            NotificationCenter.default.removeObserver(becomeKeyObserver)
            self.becomeKeyObserver = nil
        }
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
        guard let window else {
            removeEventMonitors()
            return
        }
        clipboardResponder.owner = self
        clipboardResponder.nextResponder = window.nextResponder
        window.nextResponder = clipboardResponder
        clipboardWindow = window
        updateLocalKeyMonitor()
        becomeKeyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onMeasureModifiers?(NSEvent.modifierFlags, false) }
        }
        // A key released while another window has focus never reaches us.
        resignKeyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endMeasuring()
                self?.onMeasureModifiers?([], false)
            }
        }
        if window.isKeyWindow {
            onMeasureModifiers?(NSEvent.modifierFlags, false)
        }
    }

    func detach() {
        detachClipboardResponder()
        removeEventMonitors()
        if let becomeKeyObserver {
            NotificationCenter.default.removeObserver(becomeKeyObserver)
            self.becomeKeyObserver = nil
        }
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
        isEnabled = nil
        onDelete = nil
        onSave = nil
        onCopy = nil
        onCopyOriginal = nil
        onUndo = nil
        onRedo = nil
        onSelectAll = nil
        onSelectTool = nil
        onZoomIn = nil
        onZoomOut = nil
        onStepTextSize = nil
        onFitCanvas = nil
        onActualSize = nil
        onToggleCrop = nil
        onApplyCrop = nil
        onCancelCrop = nil
        onNudgeCrop = nil
        isCropping = nil
        onCopyColor = nil
        onPaste = nil
        onMeasure = nil
        onMeasureModifiers = nil
        onNudge = nil
        onEscape = nil
    }

    private func removeEventMonitors() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let localKeyUpMonitor {
            NSEvent.removeMonitor(localKeyUpMonitor)
            self.localKeyUpMonitor = nil
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
            self.localFlagsMonitor = nil
        }
    }

    func detachClipboardResponder() {
        var previous: NSResponder? = clipboardWindow
        while let next = previous?.nextResponder {
            if next === clipboardResponder {
                previous?.nextResponder = clipboardResponder.nextResponder
                break
            }
            previous = next
        }
        clipboardResponder.nextResponder = nil
        clipboardWindow = nil
    }

    private func endMeasuring() {
        isMeasuringHold = false
        _ = onMeasure?(nil)
    }

    deinit {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        if let localKeyUpMonitor {
            NSEvent.removeMonitor(localKeyUpMonitor)
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
        }
        if let becomeKeyObserver {
            NotificationCenter.default.removeObserver(becomeKeyObserver)
        }
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
        }
    }

    private func updateLocalKeyMonitor() {
        guard localKeyMonitor == nil else { return }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window?.isKeyWindow == true else {
                return event
            }

            guard self.isEnabled?() != false else { return nil }

            if Self.isSave(event) {
                self.onSave?()
                return nil
            }

            // This plain text view keeps its undo in the annotation document.
            if let text = self.window?.firstResponder as? AnnoTextEditorOverlay, !text.hasMarkedText() {
                if Self.isUndo(event) { self.onUndo?(); return nil }
                if Self.isRedo(event) { self.onRedo?(); return nil }
            }
            if Self.isEditingText(in: self.window) {
                return event
            }

            // Crop mode is modal: Return applies, Escape cancels, arrows nudge
            // the selection, and all other editing shortcuts are swallowed so
            // they can't act on the hidden annotation layer.
            if self.isCropping?() == true {
                if Self.isReturn(event) {
                    self.onApplyCrop?()
                    return nil
                }
                if Self.isEscape(event) {
                    self.onCancelCrop?()
                    return nil
                }
                if let delta = Self.arrowNudge(event) {
                    self.onNudgeCrop?(delta)
                    return nil
                }
                if Self.isUndo(event) || Self.isRedo(event) {
                    return event
                }
                return nil
            }

            // Tab and the arrow keys belong to whichever inspector control
            // has keyboard focus, held repeats included (a slider steps its
            // value with them). Only with nothing focused do they act on the
            // pixels under the pointer.
            let nothingFocused = self.window?.firstResponder === self.window

            // Tab copies the colour under the pointer, as in Shottr. Off the
            // image it keeps moving the keyboard focus.
            if nothingFocused, Self.isPlainTab(event), self.onCopyColor?() == true {
                return nil
            }

            // With annotations selected the arrows nudge them, 1 pt or 10
            // with Shift, unless this hold began as a measurement. Otherwise
            // they measure, below.
            if nothingFocused, !self.isMeasuringHold, let step = Self.nudgeStep(event), self.onNudge?(step) == true {
                return nil
            }

            // Holding 1, 2 or an arrow key over the image measures, as in Shottr:
            // 1 or up/down the height under the pointer, 2 or left/right the
            // width. Shift includes the border; Option switches to sensitive edges.
            if nothingFocused, let axis = Self.measureAxis(event) {
                self.onMeasureModifiers?(event.modifierFlags, false)
                if self.onMeasure?(axis) == true {
                    self.isMeasuringHold = true
                    return nil
                }
            }

            if Self.isEscape(event) {
                self.onEscape?()
                return nil
            }

            if Self.isCopy(event) {
                self.onCopy?()
                return nil
            }

            if Self.isCopyOriginal(event), let onCopyOriginal = self.onCopyOriginal {
                onCopyOriginal()
                return nil
            }

            if Self.isPaste(event), self.onPaste?() == true {
                return nil
            }

            if Self.isCropToggle(event) {
                self.onToggleCrop?()
                return nil
            }

            if Self.isPlainDelete(event) {
                self.onDelete?()
                return nil
            }

            if Self.isUndo(event) {
                self.onUndo?()
                return nil
            }

            if Self.isRedo(event) {
                self.onRedo?()
                return nil
            }

            if Self.isSelectAll(event) {
                self.onSelectAll?()
                return nil
            }

            // Before zoom, which is the same keys without Option.
            if let direction = Self.textSizeStep(event) {
                self.onStepTextSize?(direction)
                return nil
            }

            if Self.isZoomIn(event) {
                self.onZoomIn?()
                return nil
            }

            if Self.isZoomOut(event) {
                self.onZoomOut?()
                return nil
            }

            if Self.isFitCanvas(event) {
                self.onFitCanvas?()
                return nil
            }

            if Self.isActualSize(event) {
                self.onActualSize?()
                return nil
            }

            if let tool = Self.toolShortcut(for: event) {
                self.onSelectTool?(tool)
                return nil
            }

            return event
        }

        localKeyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            // Releasing 1, 2 or an arrow ends a measurement, even with a
            // modifier pressed since it went down.
            if Self.isMeasureKey(event), self?.window?.isKeyWindow == true {
                self?.endMeasuring()
            }
            return event
        }

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            // Also during a blocking save: recording Option and Shift does nothing else, and a
            // release missed then would leave the ruler sensitive.
            guard let self, self.window?.isKeyWindow == true else { return event }
            self.onMeasureModifiers?(event.modifierFlags, !Self.isEditingText(in: self.window))
            return event
        }
    }

    private static func isMeasureKey(_ event: NSEvent) -> Bool {
        [18, 19, 123, 124, 125, 126].contains(event.keyCode)
    }

    /// An arrow key as a pixel offset: one pixel, ten with Shift.
    static func arrowNudge(_ event: NSEvent) -> CGSize? {
        nudgeStep(event).map { CGSize(width: $0.dx, height: $0.dy) }
    }

    /// An arrow's nudge in points: 1, or 10 with Shift; nil for other keys
    /// or with Command, Option or Control held.
    private static func nudgeStep(_ event: NSEvent) -> CGVector? {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return nil }
        let distance: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 123: return CGVector(dx: -distance, dy: 0)
        case 124: return CGVector(dx: distance, dy: 0)
        case 125: return CGVector(dx: 0, dy: distance)
        case 126: return CGVector(dx: 0, dy: -distance)
        default: return nil
        }
    }

    /// 1 measures down and 2 across, as in Shottr, so the left hand can hold
    /// them while the right one is on the mouse; ↑/↓ and ←/→ do the same.
    /// Shift and Option modify the ruler; Command or Control leave it alone.
    private static func measureAxis(_ event: NSEvent) -> PixelMeasureAxis? {
        EditorKeyChords.measureAxis(keyCode: event.keyCode, modifiers: event.modifierFlags)
    }

    private static func isPlainDelete(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            && (event.keyCode == 51 || event.keyCode == 117)
    }

    private static func isReturn(_ event: NSEvent) -> Bool {
        event.keyCode == 36 || event.keyCode == 76
    }

    private static func isEscape(_ event: NSEvent) -> Bool {
        event.keyCode == 53
    }

    private static func isPlainTab(_ event: NSEvent) -> Bool {
        event.keyCode == 48 && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
    }

    private static func isCropToggle(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            && event.charactersIgnoringModifiers?.lowercased() == "c"
    }

    private static func isEditingText(in window: NSWindow?) -> Bool {
        window?.firstResponder is NSTextView
    }

    /// Save stays live even while a text field has focus: losing annotations
    /// because the caret happened to be in the inspector is exactly what this
    /// shortcut exists to prevent.
    private static func isSave(_ event: NSEvent) -> Bool {
        EditorKeyChords.isSave(event.modifierFlags, characters: event.charactersIgnoringModifiers)
    }

    /// Only reached when no text is being edited, so Cmd-C in a text
    /// annotation or an inspector field still copies the text.
    private static func isCopy(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command)
            && event.modifierFlags.intersection([.shift, .option, .control]).isEmpty
            && event.charactersIgnoringModifiers?.lowercased() == "c"
    }

    private static func isCopyOriginal(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift]
            && event.charactersIgnoringModifiers?.lowercased() == "c"
    }

    /// Reached only when no text is being edited, like Cmd-C, so text still pastes into text.
    private static func isPaste(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command)
            && event.modifierFlags.intersection([.shift, .option, .control]).isEmpty
            && event.charactersIgnoringModifiers?.lowercased() == "v"
    }

    private static func isUndo(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command)
            && !event.modifierFlags.contains(.shift)
            && event.charactersIgnoringModifiers?.lowercased() == "z"
    }

    private static func isRedo(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command)
            && event.modifierFlags.contains(.shift)
            && event.charactersIgnoringModifiers?.lowercased() == "z"
    }

    private static func isSelectAll(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command)
            && !event.modifierFlags.contains(.shift)
            && event.charactersIgnoringModifiers?.lowercased() == "a"
    }

    private static func isZoomIn(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), !event.modifierFlags.contains(.option) else { return false }
        let character = event.charactersIgnoringModifiers
        return character == "+" || character == "="
    }

    private static func isZoomOut(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.option)
            && (event.charactersIgnoringModifiers == "-" || event.charactersIgnoringModifiers == "_")
    }

    /// ⌘⌥+ or ⌘⌥=, and ⌘⌥− or ⌘⌥_: one text size step up or down.
    private static func textSizeStep(_ event: NSEvent) -> Int? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains([.command, .option]), !flags.contains(.control) else { return nil }
        switch event.charactersIgnoringModifiers {
        case "+", "=": return 1
        case "-", "_": return -1
        default: return nil
        }
    }

    private static func isFitCanvas(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command)
            && !event.modifierFlags.contains(.shift)
            && event.charactersIgnoringModifiers == "1"
    }

    private static func isActualSize(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command)
            && !event.modifierFlags.contains(.shift)
            && event.charactersIgnoringModifiers == "0"
    }

    private static func toolShortcut(for event: NSEvent) -> AnnotationTool? {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              let character = event.charactersIgnoringModifiers?.lowercased(),
              character.count == 1 else {
            return nil
        }

        return AnnotationTool.allCases.first { $0.shortcutKey.map(String.init) == character }
    }
}

/// Native Edit-menu actions arrive after the window's text responders have had first refusal.
final class AnnotationClipboardResponder: NSResponder, NSUserInterfaceValidations {
    weak var owner: AnnotationKeyCommandHandlerView?

    private var isEnabled: Bool {
        owner?.window?.isKeyWindow == true && owner?.isEnabled?() != false && owner?.isCropping?() != true
    }

    @objc func copy(_ sender: Any?) {
        if isEnabled { owner?.onCopy?() }
    }

    @objc func paste(_ sender: Any?) {
        if isEnabled { _ = owner?.onPaste?() }
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        isEnabled
    }
}
