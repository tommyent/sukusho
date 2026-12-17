//
//  HotkeyManager.swift
//  Screendrop
//
//  Created by Fayaz Ahmed Aralikatti on 26/04/26.
//

import AppKit
import Observation
import Carbon.HIToolbox
import OSLog

/// Registers system-wide global keyboard shortcuts for capture actions.
@Observable
final class HotkeyManager {
    
    static let shared = HotkeyManager()
    
    private static let hotKeySignature = OSType(0x4F53_4854)

    private var eventHandlerRef: EventHandlerRef?
    /// Each with the Carbon ID of its own registration (`newHotKeyID`).
    private var hotKeyRefs: [CaptureHotkeyAction: (ref: EventHotKeyRef, id: UInt32)] = [:]
    private(set) var registrationErrors: [CaptureHotkeyAction: String] = [:]
    /// Keys that exist only while something is on screen, such as the
    /// recording pen's Esc and ⌘Z. Their IDs start above the actions'.
    /// No ref while Settings records a shortcut: they're suspended too. Keyed by the handle the caller keeps; each
    /// registration has its own Carbon ID.
    @ObservationIgnored private var temporaryHotKeys: [UInt32: (ref: EventHotKeyRef?, carbonID: UInt32, shortcut: HotkeyShortcut,
                                                                action: () -> Void)] = [:]
    /// A new Carbon ID for every registration, so a press macOS queued for an older one (before a pause, a resume or a
    /// rebind) matches nothing registered now (Sol's round 7 re-review).
    @ObservationIgnored private var nextHotKeyID: UInt32 = 1
    /// Bumped whenever a shortcut changes, so the menu shows the current ones.
    private(set) var revision = 0
    /// What an action on a modifier key alone still needs from macOS: Input Monitoring, or a relaunch once it's on.
    private(set) var inputMonitoring = InputMonitoringNeed.none
    var needsInputMonitoring: Bool { inputMonitoring != .none }
    /// macOS turned the event tap off and it couldn't come back on: modifier-key shortcuts wait for the next reload.
    @ObservationIgnored private var modifierTapsStopped = false
    /// Capture actions whose key another app holds (`registerCarbonHotKey`).
    @ObservationIgnored private var capturesHeldElsewhere: Set<CaptureHotkeyAction> = []
    @ObservationIgnored private let logger = Logger(subsystem: "com.tommyent.Sukusho", category: "Hotkeys")
    /// Switching to Sukusho checks these keys again, so Settings stops naming them once the other app lets go.
    private var keysHeldElsewhere: Bool {
        !capturesHeldElsewhere.isEmpty || windowHotkeyStatuses.values.contains(.heldElsewhere)
    }
    /// The clashing actions Use Other Keys left on their keys, because another app holds the new ones: Settings names
    /// them, whether Use Other Keys ran there or from the launch notice.
    var keptKeys: [CaptureHotkeyAction] = []
    /// While Settings records a shortcut nothing fires, so keys that are already Sukusho's reach the recorder.
    @ObservationIgnored private var isPaused = false
    /// Ends that recording: any other change to a shortcut ends it first, so nothing stays paused.
    @ObservationIgnored private var endRecording: (() -> Void)?
    /// Actions on a modifier key alone, which the event tap watches for instead of Carbon.
    @ObservationIgnored private var tapActions: [HotkeyShortcut: CaptureHotkeyAction] = [:]
    @ObservationIgnored private let modifierTaps = ModifierTapMonitor()
    /// Registered Carbon hotkeys for Window Management (empty while the setting is off).
    @ObservationIgnored private let windowHotkeys = WindowHotkeyRegistry<EventHotKeyRef>()
    /// Observed registration state for each window shortcut, and its keys, so Settings and Apps reflect reality.
    private(set) var windowHotkeyStatuses: [WindowAction: WindowHotkeyStatus] = [:]
    private(set) var windowHotkeyKeys: [WindowAction: HotkeyShortcut] = [:]

    func activeWindowShortcutLabel(for action: WindowAction) -> String? {
        WindowHotkeyRegistry<EventHotKeyRef>.activeLabel(windowHotkeyStatuses[action], keys: windowHotkeyKeys[action])
    }

    /// Under the action's row in Settings.
    func windowHotkeyIssue(for action: WindowAction) -> String? {
        WindowHotkeyRegistry<EventHotKeyRef>.issueMessage(windowHotkeyStatuses[action], keys: windowHotkeyKeys[action])
    }
    
    private init() {}

    deinit {
        unregisterHotkeys()

        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }
    
    func registerHotkeys() {
        installEventHandlerIfNeeded()
        CaptureHotkeyPreferences.dropStoredDefaults()
        reloadHotkeys()
        // Back from System Settings with Input Monitoring on: the waiting shortcuts start working.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let manager = HotkeyManager.shared
                if manager.needsInputMonitoring || manager.modifierTapsStopped || manager.keysHeldElsewhere {
                    manager.reloadHotkeys()
                }
            }
        }
    }

    func reloadHotkeys() {
        defer { revision += 1 }
        unregisterHotkeys()
        registrationErrors.removeAll()
        capturesHeldElsewhere.removeAll()
        modifierTapsStopped = false
        guard !isPaused else { return }

        var registeredShortcuts: [HotkeyShortcut] = []
        var registeredClaims: [WindowHotkeyRegistry<EventHotKeyRef>.Claim] = []
        for action in CaptureHotkeyAction.allCases {
            guard let shortcut = CaptureHotkeyPreferences.shortcut(for: action) else { continue }
            // An off feature mustn't take ⌃⌘V from other apps.
            if action == .drawing, ScreenRecordingManager.shared.state != .recording { continue }
            if action == .clipboardHistory, !ScreendropPreferences.clipboardHistoryEnabled, !ScreendropPreferences.clipboardLauncherEnabled { continue }
            // A menu's shortcut (the palette inside Sukusho): macOS mustn't take it from every app, but Window
            // Management's keys stay off it.
            guard action.isGlobal else {
                registeredClaims.append(.init(shortcut: shortcut, owner: action.title))
                continue
            }
            guard !registeredShortcuts.contains(where: shortcut.overlaps) else {
                registrationErrors[action] = "\(shortcut.displayString) is already used by another action."
                continue
            }
            registeredShortcuts.append(shortcut)
            registeredClaims.append(.init(shortcut: shortcut, owner: action.title))
            if shortcut.taps != nil {
                tapActions[shortcut] = action
                continue
            }

            do {
                let registered = try registerHotKey(action: action, shortcut: shortcut)
                hotKeyRefs[action] = (registered.ref, registered.id)
                if registered.heldElsewhere {
                    registrationErrors[action] = Self.heldElsewhereMessage(shortcut)
                    capturesHeldElsewhere.insert(action)
                }
            } catch {
                registrationErrors[action] = error.localizedDescription
            }
        }
        syncWindowHotkeys(excluding: registeredClaims)
        watchModifierTaps()
    }

    private func syncWindowHotkeys(excluding claims: [WindowHotkeyRegistry<EventHotKeyRef>.Claim]) {
        let enabled = ScreendropPreferences.windowManagementEnabled
        windowHotkeys.sync(
            enabled: enabled && !isPaused,
            excluding: claims,
            shortcut: { WindowHotkeyPreferences.shortcut(for: $0) },
            nextID: newHotKeyID,
            register: { [self] shortcut, id in
                guard eventHandlerRef != nil, let registered = registerCarbonHotKey(shortcut, id: id) else { return nil }
                return (registered.ref, registered.heldElsewhere)
            },
            unregister: { _ = UnregisterEventHotKey($0) }
        )
        if !enabled {
            windowHotkeyStatuses = [:]
            windowHotkeyKeys = [:]
        } else if !isPaused {
            windowHotkeyStatuses = windowHotkeys.statuses
            windowHotkeyKeys = windowHotkeys.shortcuts
        }
    }

    /// Nil clears the window action's keys. As for a capture action, new keys another app holds would do nothing, so
    /// they're refused and the old ones kept.
    func setWindowShortcut(_ shortcut: HotkeyShortcut?, for action: WindowAction) throws {
        endRecording?()
        defer { revision += 1 }
        let previous = UserDefaults.standard.object(forKey: action.preferencesKey)
        WindowHotkeyPreferences.save(shortcut, for: action)
        syncWindowHotkeys(excluding: activeCaptureClaims())
        guard let shortcut, windowHotkeyStatuses[action] == .heldElsewhere else { return }
        UserDefaults.standard.set(previous, forKey: action.preferencesKey)
        syncWindowHotkeys(excluding: activeCaptureClaims())
        throw NSError(domain: "Screendrop.Hotkeys", code: 3, userInfo: [
            NSLocalizedDescriptionKey: Self.heldElsewhereMessage(shortcut)
        ])
    }

    private func activeCaptureClaims() -> [WindowHotkeyRegistry<EventHotKeyRef>.Claim] {
        CaptureHotkeyAction.allCases.compactMap { action in
            if action == .drawing, ScreenRecordingManager.shared.state != .recording { return nil }
            if action == .clipboardHistory, !ScreendropPreferences.clipboardHistoryEnabled, !ScreendropPreferences.clipboardLauncherEnabled { return nil }
            guard let shortcut = CaptureHotkeyPreferences.shortcut(for: action) else { return nil }
            return .init(shortcut: shortcut, owner: action.title)
        }
    }

    /// Runs the event tap while some action is a modifier key on its own; without Input Monitoring those actions say so.
    private func watchModifierTaps() {
        guard !tapActions.isEmpty else {
            modifierTaps.stop()
            inputMonitoring = .none
            return
        }
        // macOS turned it off on the user's behalf: the monitor won't start again this run.
        guard !modifierTaps.isTurnedOff else {
            inputMonitoring = .turnedOff
            for (shortcut, action) in tapActions {
                registrationErrors[action] = "\(shortcut.displayString) is off until Sukusho relaunches: macOS turned off its watching."
            }
            return
        }
        let watching = modifierTaps.start(onTap: { [weak self] tap in
            self?.tapActions[HotkeyShortcut(tap)]?.perform()
        }, onStop: { [weak self] retryable in
            self?.modifierTapsDidStop(retryable: retryable)
        })
        // macOS applies a new Input Monitoring grant only when the app next opens (it says so, and taps stay silent
        // until then: VM, 27.2.1), so a grant this run can see but not use means a relaunch.
        let granted = CGPreflightListenEventAccess()
        inputMonitoring = .of(hasTapShortcuts: true, watching: watching, granted: granted)
        guard !watching else { return }
        NSLog("[Sukusho] Modifier-key shortcuts wait for Input Monitoring: preflight %@, Accessibility %@",
              granted ? "granted" : "not granted", AXIsProcessTrusted() ? "trusted" : "not trusted")
        for (shortcut, action) in tapActions {
            // Before a relaunch this run may not see a grant at all (VM, 27.2.1), so the row says what is true either way.
            registrationErrors[action] = inputMonitoring == .relaunch
                ? "\(shortcut.displayString) works once Sukusho relaunches."
                : "\(shortcut.displayString) is off until Sukusho has Input Monitoring and relaunches."
        }
    }

    /// Settings says so under each modifier-key shortcut. After a timeout, switching to Sukusho starts the tap again;
    /// turned off for the user, it stays off until Sukusho relaunches.
    private func modifierTapsDidStop(retryable: Bool) {
        NSLog("[Sukusho] macOS turned off the modifier-key shortcuts' event tap (%@)", retryable ? "timeout" : "user input")
        // Already latched in the monitor; this only brings Settings up to date.
        guard retryable else { return reloadHotkeys() }
        modifierTapsStopped = true
        for (shortcut, action) in tapActions {
            registrationErrors[action] = "macOS stopped Sukusho noticing \(shortcut.displayString). It starts again when you next switch to Sukusho."
        }
        revision += 1
    }

    /// Settings records a shortcut: nothing fires, not even a temporary key such as Scrolling Capture's Space, until
    /// `resumeAfterRecording`. `end` stops that recording.
    func pauseForRecording(until end: @escaping () -> Void) {
        endRecording = end
        isPaused = true
        unregisterHotkeys()
        for (id, entry) in temporaryHotKeys {
            entry.ref.map { _ = UnregisterEventHotKey($0) }
            temporaryHotKeys[id]?.ref = nil
        }
    }

    func resumeAfterRecording() {
        guard isPaused else { return }
        isPaused = false
        endRecording = nil
        for (handle, entry) in temporaryHotKeys where entry.ref == nil {
            let id = newHotKeyID()
            temporaryHotKeys[handle]?.carbonID = id
            temporaryHotKeys[handle]?.ref = registerCarbonHotKey(entry.shortcut, id: id, exclusive: false)?.ref
        }
        reloadHotkeys()
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        
        var handlerRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyHandler,
            1,
            &eventType,
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            &handlerRef
        )

        if status == noErr {
            eventHandlerRef = handlerRef
        } else {
            print("Failed to install hotkey handler, status=\(status)")
        }
    }
    
    /// Register the replacement before releasing the working shortcut. A
    /// rejected shortcut never changes either the preference or old binding.
    /// Puts every given action back on its default and registers again,
    /// all at once, so defaults never collide with each other mid-way.
    func restoreDefaults(for actions: [CaptureHotkeyAction]) {
        endRecording?()
        actions.forEach { CaptureHotkeyPreferences.resetToDefault($0) }
        reloadHotkeys()
    }

    /// Nil clears the action's shortcut and releases its binding.
    func setShortcut(_ shortcut: HotkeyShortcut?, for action: CaptureHotkeyAction) throws {
        endRecording?()
        defer { revision += 1 }
        guard let shortcut else {
            if let old = hotKeyRefs.removeValue(forKey: action) { UnregisterEventHotKey(old.ref) }
            CaptureHotkeyPreferences.saveShortcut(nil, for: action)
            registrationErrors[action] = nil
            capturesHeldElsewhere.remove(action)
            stopWatchingTap(for: action)
            syncWindowHotkeys(excluding: activeCaptureClaims())
            return
        }
        if action == .drawing, ScreenRecordingManager.shared.state != .recording {
            CaptureHotkeyPreferences.saveShortcut(shortcut, for: action)
            registrationErrors[action] = nil
            return
        }
        if !action.isGlobal {
            // A menu's shortcut: saved for the menu to read, never registered for every app. Window Management's keys
            // move off it.
            CaptureHotkeyPreferences.saveShortcut(shortcut, for: action)
            registrationErrors[action] = nil
            syncWindowHotkeys(excluding: activeCaptureClaims())
            return
        }
        if shortcut.taps != nil {
            // Nothing to register with macOS: saved, then watched for by the event tap.
            CaptureHotkeyPreferences.saveShortcut(shortcut, for: action)
            reloadHotkeys()
            // macOS's own prompt, once per app, only when a recorded tap needs it: its action is watched for (not an off
            // Clipboard History, not one that clashes). Settings offers the pane after that.
            if tapActions.values.contains(action), !CGPreflightListenEventAccess(), !AXIsProcessTrusted() {
                _ = CGRequestListenEventAccess()
            }
            return
        }
        if shortcut == CaptureHotkeyPreferences.shortcut(for: action), hotKeyRefs[action] != nil { return }
        installEventHandlerIfNeeded()
        let overlappingWindow = windowHotkeys.entries.contains { $0.shortcut.overlaps(shortcut) }
        if overlappingWindow { windowHotkeys.unregisterAll { _ = UnregisterEventHotKey($0) } }
        defer {
            // Some window keys yielded or were refused (cleared ones have no status): this change may free them.
            if overlappingWindow || (ScreendropPreferences.windowManagementEnabled && windowHotkeys.entries.count < windowHotkeys.statuses.count) {
                syncWindowHotkeys(excluding: activeCaptureClaims())
            }
        }
        let registered = try registerHotKey(action: action, shortcut: shortcut)
        // A new key another app holds would do nothing: the action keeps its old one (Use Other Keys relies on this).
        guard !registered.heldElsewhere else {
            UnregisterEventHotKey(registered.ref)
            throw NSError(domain: "Screendrop.Hotkeys", code: 3, userInfo: [
                NSLocalizedDescriptionKey: Self.heldElsewhereMessage(shortcut)
            ])
        }
        if let old = hotKeyRefs[action] { UnregisterEventHotKey(old.ref) }
        hotKeyRefs[action] = (registered.ref, registered.id)
        CaptureHotkeyPreferences.saveShortcut(shortcut, for: action)
        registrationErrors[action] = nil
        capturesHeldElsewhere.remove(action)
        stopWatchingTap(for: action)
    }

    /// The action's shortcut is no longer a modifier tap.
    private func stopWatchingTap(for action: CaptureHotkeyAction) {
        guard let old = tapActions.first(where: { $0.value == action })?.key else { return }
        tapActions[old] = nil
        watchModifierTaps()
    }

    private func newHotKeyID() -> UInt32 {
        defer { nextHotKeyID &+= 1 }
        return nextHotKeyID
    }

    private func registerHotKey(
        action: CaptureHotkeyAction, shortcut: HotkeyShortcut
    ) throws -> (ref: EventHotKeyRef, id: UInt32, heldElsewhere: Bool) {
        guard eventHandlerRef != nil else {
            throw NSError(domain: "Screendrop.Hotkeys", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Keyboard shortcuts could not be initialized. Try reopening Sukusho."
            ])
        }
        let id = newHotKeyID()
        guard let registered = registerCarbonHotKey(shortcut, id: id) else {
            throw NSError(domain: "Screendrop.Hotkeys", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "\(shortcut.displayString) could not be registered. It may be used by another app. Choose a different shortcut."
            ])
        }
        return (registered.ref, id, registered.heldElsewhere)
    }

    private func unregisterHotkeys() {
        for entry in hotKeyRefs.values {
            UnregisterEventHotKey(entry.ref)
        }

        hotKeyRefs.removeAll()
        tapActions.removeAll()
        modifierTaps.stop()
        windowHotkeys.unregisterAll { _ = UnregisterEventHotKey($0) }
    }
    
    /// Nil when the key is taken; the caller goes on without it. While Settings records a shortcut, it's registered when
    /// the recording ends.
    func registerTemporaryHotKey(_ shortcut: HotkeyShortcut, action: @escaping () -> Void) -> UInt32? {
        installEventHandlerIfNeeded()
        let handle = newHotKeyID()
        let id = newHotKeyID()
        let ref = isPaused ? nil : registerCarbonHotKey(shortcut, id: id, exclusive: false)?.ref
        guard isPaused || ref != nil else { return nil }
        temporaryHotKeys[handle] = (ref, id, shortcut, action)
        return handle
    }

    /// Exclusive by default, so an app that asks for the key later gets an error instead of the key. macOS still accepts
    /// a shared registration of a key another app holds exclusively, then gives every press to that app until it lets
    /// go (Meantime's ⌃⌥⌘M on the Air, 2026-12-17): that one is kept, so the key works once the app lets go, and
    /// `heldElsewhere` says why it does nothing until then.
    private func registerCarbonHotKey(
        _ shortcut: HotkeyShortcut, id: UInt32, exclusive: Bool = true
    ) -> (ref: EventHotKeyRef, heldElsewhere: Bool)? {
        func register(_ options: OptionBits) -> (status: OSStatus, ref: EventHotKeyRef?) {
            var hotKeyRef: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(shortcut.keyCode), shortcut.modifiers.carbonEventModifiers,
                EventHotKeyID(signature: Self.hotKeySignature, id: id), GetApplicationEventTarget(), options, &hotKeyRef
            )
            return (status, hotKeyRef)
        }
        var heldElsewhere = false
        if exclusive {
            let first = register(OptionBits(kEventHotKeyExclusive))
            if first.status == noErr, let ref = first.ref { return (ref, false) }
            guard first.status == eventHotKeyExistsErr else { return nil }
            heldElsewhere = true
            logger.notice("\(shortcut.displayString, privacy: .public) is held by another app, which gets every press of it")
        }
        let shared = register(0)
        guard shared.status == noErr, let ref = shared.ref else { return nil }
        return (ref, heldElsewhere)
    }

    private static func heldElsewhereMessage(_ shortcut: HotkeyShortcut) -> String {
        "\(shortcut.displayString) is held by another app, which gets every press of it. Change it in that app, or choose a different shortcut."
    }

    func unregisterTemporaryHotKey(_ id: UInt32) {
        guard let entry = temporaryHotKeys.removeValue(forKey: id) else { return }
        entry.ref.map { _ = UnregisterEventHotKey($0) }
        // A capture shortcut set to this key while it was taken failed to
        // register; with the key free again, try once more.
        if !registrationErrors.isEmpty { reloadHotkeys() }
    }

    func handleHotKey(id: UInt32) {
        // The key went to this shortcut, so the modifier held for it isn't a tap, whether or not the tap saw the key.
        modifierTaps.interrupt()
        // A press macOS queued before Settings started recording, or before this key was let go of, isn't Sukusho's now:
        // only what's registered at this moment runs.
        guard !isPaused else { return }
        if let entry = temporaryHotKeys.values.first(where: { $0.ref != nil && $0.carbonID == id }) { return entry.action() }
        if let action = windowHotkeys.action(for: id) {
            WindowManager.shared.perform(action)
            return
        }
        hotKeyRefs.first { $0.value.id == id }?.key.perform()
    }
}

// MARK: - Carbon Event Handler

private func hotKeyHandler(
    nextHandler: EventHandlerCallRef?,
    event: EventRef?,
    userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else {
        return OSStatus(eventNotHandledErr)
    }
    
    var hotKeyID = EventHotKeyID()
    GetEventParameter(
        event,
        UInt32(kEventParamDirectObject),
        UInt32(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
    manager.handleHotKey(id: hotKeyID.id)
    
    return noErr
}
