//
//  CaptureHotkeySettingsSection.swift
//  Screendrop
//

import AppKit
import SwiftUI

/// A row of Settings › Shortcuts: a capture action's keys, or a window action's under Window Management.
enum ShortcutRow: Hashable {
    case capture(CaptureHotkeyAction)
    case window(WindowAction)

    var title: String {
        switch self {
        case .capture(let action): action.title
        case .window(let action): action.title
        }
    }

    var defaultShortcut: HotkeyShortcut {
        switch self {
        case .capture(let action): action.defaultShortcut
        case .window(let action): action.defaultShortcut
        }
    }

    /// Whether a modifier key on its own can be its keys: not for a window action, registered with macOS as keys, nor
    /// for the palette's menu shortcut.
    var takesTaps: Bool {
        if case .capture(let action) = self { action.isGlobal } else { false }
    }
}

/// Every capture shortcut in one place (design pass choice 12): click the
/// keys to record a new shortcut, Reset brings back one default, Clear
/// removes a shortcut, and Restore Defaults resets them all. Then Window
/// Management's switch, which opens into its own rows: one recorder serves
/// both, since two would each pause the shortcuts and catch the same keys.
struct CaptureHotkeySettingsSection: View {
    let actions: [CaptureHotkeyAction]
    /// The enclosing Form's, so a row's messages can be scrolled into view.
    var scroller: ScrollViewProxy? = nil

    @State private var shortcuts = CaptureHotkeyPreferences.shortcuts()
    @State private var windowShortcuts = WindowHotkeyPreferences.shortcuts()
    @AppStorage(ScreendropPreferences.windowManagementEnabledKey) private var windowManagementEnabled = false
    @State private var accessibilityGranted = false
    @State private var recorder = HotkeyShortcutRecorder()
    @State private var showsHeldKeyHint = false
    @State private var recordingAction: ShortcutRow?
    @State private var errorMessage: String?
    /// The row `errorMessage` is about; it shows under that row.
    @State private var errorAction: ShortcutRow?
    /// The row last recorded or changed, where the Input Monitoring notice goes when its shortcut needs it.
    @State private var lastAction: CaptureHotkeyAction?
    /// macOS's screenshot shortcuts that are on, by entry, read again whenever they could have changed.
    @State private var systemEntries: [Int: HotkeyShortcut] = [:]
    /// Every shortcut macOS has on, for Use Other Keys to stay clear of.
    @State private var systemAll: Set<HotkeyShortcut> = []
    /// macOS Dictation's shortcut, when it's a modifier key pressed twice.
    @State private var dictation: HotkeyShortcut?
    @Environment(\.overGlassPicture) private var overGlassPicture

    /// This section's shortcuts that macOS's screenshot shortcuts also use.
    private var clashes: [SystemScreenshotShortcuts.Clash] {
        actions.compactMap { action in
            shortcuts[action].flatMap { SystemScreenshotShortcuts.entry(for: $0, in: systemEntries) == nil ? nil : (action, $0) }
        }
    }

    var body: some View {
        Section {
            if !clashes.isEmpty { clashSummary }
            if let kept = SystemScreenshotShortcuts.keptKeysMessage(HotkeyManager.shared.keptKeys) {
                errorText(kept)
            }
            ForEach(actions) { action in
                shortcutRow(.capture(action))
                if clashes.contains(where: { $0.action == action }) {
                    warningLabel("Also macOS’s")
                        .accessibilityLabel("\(action.title)’s shortcut is also one of macOS’s")
                }
                if let warning = shortcuts[action]?.typingWarning {
                    warningLabel(warning)
                }
                if let dictation, shortcuts[action] == dictation {
                    warningLabel(SystemScreenshotShortcuts.dictationWarning(dictation))
                }
            }
        } header: {
            HStack {
                Text("Keyboard Shortcuts")
                Spacer()
                Button("Restore Defaults", action: restoreDefaults)
                    .controlSize(.small)
                    .disabled(actions.allSatisfy { isDefault(.capture($0)) })
            }
        }
        .onAppear {
            reloadShortcuts()
            configureRecorder()
        }
        .onDisappear {
            recorder.stop()
            recordingAction = nil
        }
        .onChange(of: recorder.rejection) {
            if let recordingAction { reveal(recordingAction) }
        }
        .task(id: recorder.keyIsHeld) {
            showsHeldKeyHint = false
            guard recorder.keyIsHeld else { return }
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { showsHeldKeyHint = true }
        }
        // Back from System Settings with macOS's shortcut turned off: the warning goes without a relaunch.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reloadClashes()
        }

        windowManagementSection
    }

    /// Off, only the switch; on, the Accessibility notice when it's needed and a row for each window action.
    private var windowManagementSection: some View {
        Section("Window Management") {
            Toggle("Window management", isOn: $windowManagementEnabled)
                .toggleStyle(.switch)
                .onChange(of: windowManagementEnabled) { _, on in
                    // Like any other change to the shortcuts, it ends a recording, and the rows it hides lose their errors.
                    recorder.stop()
                    recordingAction = nil
                    errorMessage = nil
                    if on {
                        accessibilityGranted = AccessibilityPermission.isGranted
                    } else {
                        WindowManager.shared.cancelPending()
                    }
                    HotkeyManager.shared.reloadHotkeys()
                }
            if windowManagementEnabled, !accessibilityGranted {
                HStack(alignment: .center, spacing: DS.Space.m) {
                    Label {
                        Text("Moving other apps’ windows uses Accessibility (the same permission clipboard paste and auto-scroll use).")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                    }
                    .font(.caption)
                    Spacer(minLength: 0)
                    Button("Open Accessibility…") { AccessibilityPermission.openSettings() }
                        .controlSize(.small)
                        .help("Allow Sukusho in Privacy & Security › Accessibility")
                }
            }
            if windowManagementEnabled {
                ForEach(WindowAction.allCases, id: \.self) { action in
                    shortcutRow(.window(action))
                    if let warning = windowShortcuts[action]?.typingWarning {
                        warningLabel(warning)
                    }
                }
            }
        }
        .onAppear {
            if windowManagementEnabled { accessibilityGranted = AccessibilityPermission.isGranted }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if windowManagementEnabled { accessibilityGranted = AccessibilityPermission.isGranted }
        }
    }

    /// The row itself, the same for capture and window actions: the keys, which record new ones when clicked, Reset and
    /// Clear, and its messages under it.
    @ViewBuilder
    private func shortcutRow(_ row: ShortcutRow) -> some View {
        LabeledContent {
            HStack(spacing: DS.Space.m) {
                shortcutField(for: row)

                // Hidden rather than removed while it has nothing to
                // undo, so the rows' buttons stay lined up.
                Button("Reset") { apply(row.defaultShortcut, to: row) }
                    .controlSize(.small)
                    .opacity(isDefault(row) ? 0 : 1)
                    .disabled(isDefault(row))
                    .accessibilityHidden(isDefault(row))
                    .help("Use the default shortcut, \(row.defaultShortcut.displayString)")

                Button("Clear") { apply(nil, to: row) }
                    .controlSize(.small)
                    .disabled(shortcut(for: row) == nil)
                    .help("Remove this shortcut")
            }
        } label: {
            HStack(spacing: 6) {
                Text(row.title)
                if case .capture(let action) = row, action.isBeta { BetaTag() }
            }
        }
        if hasNotes(row) {
            rowNotes(for: row).id(notesID(row))
        }
    }

    private func shortcut(for row: ShortcutRow) -> HotkeyShortcut? {
        switch row {
        case .capture(let action): shortcuts[action]
        case .window(let action): windowShortcuts[action]
        }
    }

    /// Why the row's keys don't work now, from registering them: the capture rows' errors, or a window action's issue.
    private func registrationError(_ row: ShortcutRow) -> String? {
        switch row {
        case .capture(let action): HotkeyManager.shared.registrationErrors[action]
        case .window(let action): HotkeyManager.shared.windowHotkeyIssue(for: action)
        }
    }

    /// Above the list while shortcuts clash (the owner's layout B and wording): the keys, and the two ways out. Use Other
    /// Keys moves them here, where the rows show the new keys to change if wanted; Open Keyboard Shortcuts… goes to
    /// macOS's settings, to turn macOS's off and keep Sukusho's keys.
    private var clashSummary: some View {
        let canMove = !SystemScreenshotShortcuts.otherKeys(for: clashes.map(\.action), shortcuts: shortcuts, system: systemAll).isEmpty
        return VStack(alignment: .leading, spacing: DS.Space.s) {
            warningLabel(SystemScreenshotShortcuts.warning(clashes, canUseOtherKeys: canMove))
            HStack(spacing: DS.Space.m) {
                Spacer(minLength: 0)
                if canMove {
                    Button("Use Other Keys") { useOtherKeys() }
                        .controlSize(.small)
                        .help("Move these to keys macOS doesn’t use; you can change them below")
                }
                Button("Open Keyboard Shortcuts…") { SystemScreenshotShortcuts.openKeyboardSettings() }
                    .controlSize(.small)
                    .help(SystemScreenshotShortcuts.keyboardShortcutsHint)
            }
            Text(SystemScreenshotShortcuts.keyboardShortcutsHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    /// A warning in the system's own colors: the multicolor triangle, the text as secondary labels are.
    private func warningLabel(_ text: String) -> some View {
        Label {
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
        }
        .font(.caption)
    }

    /// A shortcut that is a modifier key on its own works only with Input Monitoring, which macOS applies when Sukusho
    /// next opens: why, the way to it, and the relaunch. In the VM (27.2.1) macOS didn't always ask, so Sukusho wasn't in
    /// the list until added with +, and until a relaunch this run couldn't tell it had been turned on: the line is right
    /// either way.
    private var inputMonitoringNotice: some View {
        let need = HotkeyManager.shared.inputMonitoring
        let granted = need == .relaunch
        return VStack(alignment: .leading, spacing: DS.Space.s) {
            switch need {
            case .relaunch: warningLabel("Input Monitoring is on. macOS lets Sukusho use it once Sukusho opens again.")
            case .turnedOff: warningLabel("macOS turned off Sukusho’s watching for modifier keys. It stays off until Sukusho relaunches; if you turned off Input Monitoring for Sukusho, turn it on again first.")
            default: warningLabel("A modifier key on its own needs Input Monitoring, so Sukusho can notice it in other apps; it never records what you type. Turn on Sukusho there, or add it with + if it isn’t listed. If you’ve turned it on, relaunch Sukusho to start using modifier-key shortcuts.")
            }
            HStack(spacing: DS.Space.m) {
                Spacer(minLength: 0)
                Button("Relaunch Sukusho") { AppRelaunch.request() }
                    .controlSize(.small)
                    .help("Quit and open Sukusho again, so macOS applies Input Monitoring")
                if !granted {
                    Button("Open Input Monitoring…") {
                        ModifierTapMonitor.openInputMonitoringSettings()
                    }
                    .controlSize(.small)
                    .help("Turn on Sukusho in Privacy & Security › Input Monitoring")
                }
            }
        }
    }

    private func useOtherKeys() {
        errorMessage = nil
        SystemScreenshotShortcuts.useOtherKeys()
        reloadShortcuts()
    }

    /// The keys themselves are the control: a click records new ones.
    private func shortcutField(for action: ShortcutRow) -> some View {
        Button {
            toggleRecording(for: action)
        } label: {
            Group {
                if isRecording(action) {
                    Text("Type Shortcut…")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, DS.Space.s)
                        .frame(minHeight: 21)
                        .background(
                            overGlassPicture ? Color.primary.opacity(0.14) : Color.accentColor.opacity(0.18),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                } else if let shortcut = shortcut(for: action) {
                    HotkeyShortcutDisplay(shortcut: shortcut)
                } else {
                    Text("None")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DS.Space.s)
                        .frame(minHeight: 21)
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(.separator, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isRecording(action) ? "Type the new shortcut, or press Esc to cancel" : "Click to record a new shortcut")
        .accessibilityLabel("\(action.title) shortcut")
        .accessibilityValue(isRecording(action) ? "Recording" : shortcut(for: action)?.displayString ?? "None")
        .accessibilityHint("Records a new shortcut")
    }

    private static let recordingHint = "Type the new shortcut, or tap a modifier key such as right ⌥ once or twice. Press Esc to cancel."
    /// Until the recorder has seen the keyboard quiet, a tap isn't recorded; this says so instead of ignoring it.
    private static let waitingHint = "Type the new shortcut. To tap a modifier key such as right ⌥, wait a moment with no other key held. Press Esc to cancel."
    /// For a row that can't take a modifier key on its own (`ShortcutRow.takesTaps`).
    private static let keysHint = "Type the new shortcut. Press Esc to cancel."

    private func errorText(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
    }

    /// What's said right under a row: while it records, how to or why the keys were turned down; after a change to it
    /// failed, why.
    private func rowMessage(for row: ShortcutRow) -> (text: String, isError: Bool)? {
        if isRecording(row) {
            guard row.takesTaps else { return (recorder.rejection ?? Self.keysHint, recorder.rejection != nil) }
            if recorder.keyIsHeld && showsHeldKeyHint {
                return ("A key is held down. Release it to tap a modifier key.", false)
            }
            return (recorder.rejection ?? (recorder.canRecordTaps ? Self.recordingHint : Self.waitingHint), recorder.rejection != nil)
        }
        if errorAction == row, let errorMessage { return (errorMessage, true) }
        if case .capture(let action) = row, let owner = CaptureHotkeyPreferences.defaultTakenBy(action) {
            return ("\(action.defaultShortcut.displayString) is \(owner.title)’s, so \(action.title) has no keys yet: record some for it.", false)
        }
        return nil
    }

    /// The row the Input Monitoring notice sits under: the one last changed if its modifier-key shortcut waits for it,
    /// else the first that does.
    private var inputMonitoringAction: CaptureHotkeyAction? {
        guard HotkeyManager.shared.needsInputMonitoring else { return nil }
        let waiting = actions.filter { shortcuts[$0]?.taps != nil && HotkeyManager.shared.registrationErrors[$0] != nil }
        return waiting.first { $0 == lastAction } ?? waiting.first
    }

    private func hasNotes(_ row: ShortcutRow) -> Bool {
        rowMessage(for: row) != nil || registrationError(row) != nil || row == inputMonitoringAction.map(ShortcutRow.capture)
    }

    private func notesID(_ row: ShortcutRow) -> String {
        switch row {
        case .capture(let action): "shortcut-notes-\(action.rawValue)"
        case .window(let action): "window-shortcut-notes-\(action.rawValue)"
        }
    }

    /// A row's messages, under the row, where the user is looking: at the end of the list they were below the fold at
    /// the default Settings size (m1, 26.5.1).
    private func rowNotes(for row: ShortcutRow) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            if let message = rowMessage(for: row) {
                Text(message.text)
                    .font(.caption)
                    .foregroundStyle(message.isError ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failure = registrationError(row) { errorText(failure) }
            if row == inputMonitoringAction.map(ShortcutRow.capture) { inputMonitoringNotice }
        }
    }

    /// Scrolls a row's messages into view by the least needed: the last rows sit at the window's bottom edge.
    private func reveal(_ row: ShortcutRow) {
        if case .capture(let action) = row { lastAction = action }
        Task { @MainActor in
            // shortcut: a short wait for the messages row to be inserted; a Form row has no did-insert hook.
            try? await Task.sleep(for: .milliseconds(50))
            withAnimation { scroller?.scrollTo(notesID(row)) }
        }
    }

    private func isDefault(_ row: ShortcutRow) -> Bool {
        switch row {
        case .capture(let action):
            _ = shortcuts  // re-read after every change
            return CaptureHotkeyPreferences.isDefault(action)
        case .window(let action):
            return windowShortcuts[action] == action.defaultShortcut
        }
    }

    private func isRecording(_ action: ShortcutRow) -> Bool {
        recorder.isRecording && recordingAction == action
    }

    private func toggleRecording(for action: ShortcutRow) {
        errorMessage = nil
        HotkeyManager.shared.keptKeys = []

        if isRecording(action) {
            recorder.stop()
            recordingAction = nil
            return
        }

        recordingAction = action
        recorder.start(allowsTaps: action.takesTaps)
        reveal(action)
    }

    private func configureRecorder() {
        recorder.onShortcutRecorded = { shortcut in
            guard let recordingAction else { return }
            apply(shortcut, to: recordingAction)
        }

        recorder.onCancel = {
            recordingAction = nil
        }
    }

    /// Nil clears the row's keys.
    private func apply(_ shortcut: HotkeyShortcut?, to row: ShortcutRow) {
        switch row {
        case .capture(let action): apply(shortcut, to: action)
        case .window(let action): apply(shortcut, to: action)
        }
    }

    /// Nil clears the action.
    private func apply(_ shortcut: HotkeyShortcut?, to action: CaptureHotkeyAction) {
        HotkeyManager.shared.keptKeys = []
        let row = ShortcutRow.capture(action)
        if let shortcut, !action.isGlobal, !shortcut.isMenuShortcut {
            // A menu's shortcut: inside Sukusho a modifier key alone or a function key can't open it.
            return refuse("\(shortcut.displayString) can’t be \(action.title)’s shortcut: use a key with ⌘, ⌥, ⌃ or ⇧.", on: row)
        }
        if let shortcut, !action.isGlobal, let command = CaptureHotkeyPreferences.appCommand(using: shortcut) {
            // Inside Sukusho its menus and windows have these keys already.
            return refuse("\(shortcut.displayString) is \(command) in Sukusho: choose other keys for \(action.title).", on: row)
        }
        if let shortcut, let conflict = CaptureHotkeyPreferences.conflictingAction(for: shortcut, excluding: action) {
            if let theirs = CaptureHotkeyPreferences.shortcut(for: conflict), theirs != shortcut {
                return refuse("\(shortcut.displayString) can’t be a shortcut while \(conflict.title) is \(theirs.displayString): a double tap starts with a tap.", on: row)
            }
            return refuse("\(shortcut.displayString) is already assigned to \(conflict.title).", on: row)
        }
        // Only here: Use Other Keys and a launch still let a capture shortcut take a window action's keys, which says so.
        if let shortcut, let window = WindowHotkeyPreferences.action(using: shortcut) {
            return refuse("\(shortcut.displayString) is already assigned to \(window.title).", on: row)
        }
        // Every row, not this one alone: another's keys can change with it, as the palette's ⇧⌘P comes back once the row
        // that held it gives it up.
        commit(row) { try HotkeyManager.shared.setShortcut(shortcut, for: action) }
    }

    /// Nil clears the action.
    private func apply(_ shortcut: HotkeyShortcut?, to action: WindowAction) {
        let row = ShortcutRow.window(action)
        if let shortcut, shortcut.taps != nil {
            // Registered with macOS as keys: a modifier key on its own has nothing to register.
            return refuse("\(shortcut.displayString) can’t be \(action.title)’s shortcut: use a key with ⌘, ⌥, ⌃ or ⇧, or F1 to F20.", on: row)
        }
        if let shortcut, let owner = WindowHotkeyPreferences.conflict(for: shortcut, excluding: action) {
            return refuse("\(shortcut.displayString) is already assigned to \(owner).", on: row)
        }
        commit(row) { try HotkeyManager.shared.setWindowShortcut(shortcut, for: action) }
    }

    /// Turns the keys down and says why under the row.
    private func refuse(_ message: String, on row: ShortcutRow) {
        errorMessage = message
        errorAction = row
        NSSound.beep()
        recorder.stop()
        recordingAction = nil
        reveal(row)
    }

    /// Saves the change; refused, the old keys stay and the row says why.
    private func commit(_ row: ShortcutRow, _ change: () throws -> Void) {
        do {
            try change()
            reloadShortcuts()
            errorMessage = nil
        } catch {
            errorMessage = "\(error.localizedDescription) Your previous shortcut has been kept."
            errorAction = row
            NSSound.beep()
        }
        recordingAction = nil
        reveal(row)
    }

    private func restoreDefaults() {
        recorder.stop()
        recordingAction = nil
        errorMessage = nil
        HotkeyManager.shared.keptKeys = []
        HotkeyManager.shared.restoreDefaults(for: actions)
        reloadShortcuts()
    }

    private func reloadShortcuts() {
        shortcuts = CaptureHotkeyPreferences.shortcuts(for: actions)
        windowShortcuts = WindowHotkeyPreferences.shortcuts()
        reloadClashes()
    }

    private func reloadClashes() {
        systemEntries = SystemScreenshotShortcuts.currentEntries()
        systemAll = SystemScreenshotShortcuts.currentAllEnabled()
        dictation = SystemScreenshotShortcuts.currentDictationDoubleTap()
    }
}

private struct HotkeyShortcutDisplay: View {
    let shortcut: HotkeyShortcut

    /// ⌥ ⌥ is two keycaps of one token; tokens can repeat, so they're told apart by place.
    private var caps: [String] {
        shortcut.taps == 2 ? shortcut.displayTokens.flatMap { $0.split(separator: " ").map(String.init) } : shortcut.displayTokens
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(caps.enumerated()), id: \.offset) { _, token in
                HotkeyKeyCap(token: token)
            }
        }
        // One element that reads the whole shortcut. A label on the bare
        // stack made SwiftUI resolve it through its own keycaps and recurse
        // until the stack overflowed whenever an accessibility client
        // (VoiceOver, an automation tool) read Settings › Screenshots.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shortcut.displayString)
    }
}

private struct HotkeyKeyCap: View {
    let token: String

    var body: some View {
        Text(token)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.primary)
            .monospacedDigit()
            .frame(minWidth: 22, minHeight: 21)
            .padding(.horizontal, token.count > 1 ? 6 : 0)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(.separator.opacity(0.35))
            }
    }
}

/// A feature still in beta, beside its name: a small grey capsule, as System Settings marks one.
struct BetaTag: View {
    var body: some View {
        Text("Beta")
            .font(DS.TypeScale.badge)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
    }
}
