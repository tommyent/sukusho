import AppKit
import Carbon.HIToolbox

/// Puts a snippet in place of its keyword as it's typed in any app. A listen-only event tap, which can't delay or change
/// what's typed, runs only while some snippet has a keyword and Sukusho has Accessibility, which typing needs too.
/// Nothing typed is logged or kept: `SnippetKeywordMatcher` holds the last few characters in memory. macOS withholds
/// password fields from it.
@MainActor
final class SnippetExpander {
    static let shared = SnippetExpander()

    /// On the events typed here, so they aren't read as the user's.
    private static let mark: Int64 = 0x5355_4B55
    /// Longer than this, or on several lines, a snippet is pasted: a typed line break sends a message in chat apps.
    private static let longestTyped = 200
    /// A key read this late may have others after it, which the backspaces would delete instead.
    private static let staleAfter: TimeInterval = 0.2

    private var snippets: [ClipboardEntry] = []
    private var matcher = SnippetKeywordMatcher()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var activationObserver: NSObjectProtocol?

    private init() {}

    /// Called with history each time it's read, so a keyword works as soon as it's saved.
    func update(_ all: [ClipboardEntry]) {
        let snippets = all.filter {
            $0.kind == .snippet && ($0.keyword ?? "").count >= SnippetKeywordMatcher.minimumLength && $0.text?.isEmpty == false
        }
        if snippets != self.snippets {
            self.snippets = snippets
            matcher = SnippetKeywordMatcher(snippets.map { ($0.keyword ?? "", $0.id) })
        }
        snippets.isEmpty ? stop() : start()
    }

    private func start() {
        if activationObserver == nil {
            // Back from System Settings with Accessibility on.
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    let expander = SnippetExpander.shared
                    if !expander.snippets.isEmpty { expander.start() }
                }
            }
        }
        guard tap == nil, AXIsProcessTrusted() else { return }
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let callback: CGEventTapCallBack = { _, type, event, _ in
            MainActor.assumeIsolated { SnippetExpander.shared.handle(type, event) }
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: types.reduce(0) { $0 | (1 << $1.rawValue) }, callback: callback, userInfo: nil
        ) else { return }
        guard CGEvent.tapIsEnabled(tap: port) else { return CFMachPortInvalidate(port) }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        tap = port
        self.source = source
        matcher.reset()
    }

    private func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        tap = nil
        source = nil
        matcher.reset()
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout:
            matcher.reset()
            if let tap, AXIsProcessTrusted() { CGEvent.tapEnable(tap: tap, enable: true) }
        case .tapDisabledByUserInput:
            // Turned off on the user's behalf: it starts again when Sukusho next comes forward.
            stop()
        case .keyDown:
            guard event.getIntegerValueField(.eventSourceUserData) != Self.mark else { return }
            // In Sukusho's own windows a keyword is being written or searched for.
            guard NSApp.keyWindow == nil, event.flags.intersection([.maskCommand, .maskControl]).isEmpty else { return matcher.reset() }
            if event.getIntegerValueField(.keyboardEventKeycode) == kVK_Delete {
                return matcher.deleteBackward(byWord: event.flags.contains(.maskAlternate))
            }
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            event.keyboardGetUnicodeString(maxStringLength: characters.count, actualStringLength: &length, unicodeString: &characters)
            // A dead key, waiting for its letter, types nothing yet.
            guard length > 0, let match = matcher.type(String(decoding: characters.prefix(length), as: UTF16.self)),
                  let snippet = snippets.first(where: { $0.id == match.id }),
                  let time = NSEvent(cgEvent: event)?.timestamp,
                  ProcessInfo.processInfo.systemUptime - time < Self.staleAfter else { return }
            // After the callback returns, so the tap isn't held up.
            Task { await expand(snippet, deleting: match.length) }
        default:
            matcher.reset()
        }
    }

    private func expand(_ snippet: ClipboardEntry, deleting count: Int) async {
        let text = snippet.text ?? ""
        for _ in 0..<count { post(CGKeyCode(kVK_Delete)) }
        guard text.contains(where: \.isNewline) || text.utf16.count > Self.longestTyped else { return type(text) }
        await paste(snippet)
    }

    /// As keys, so the clipboard isn't touched. An event carries about 20 UTF-16 units.
    private func type(_ text: String) {
        var chunk = ""
        for character in text {
            if chunk.utf16.count + character.utf16.count > 20 {
                post(0, typing: chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { post(0, typing: chunk) }
    }

    /// Through the clipboard, which gets back what it held.
    private func paste(_ snippet: ClipboardEntry) async {
        // History may be reading the last copy on another thread, and two reads at once crash (sd-ab5f).
        while ClipboardMonitor.shared.isReading { try? await Task.sleep(for: .milliseconds(20)) }
        let pasteboard = NSPasteboard.general
        // shortcut: a very large copy is read in full here; put history's own entry back instead if that's ever slow.
        let held = (pasteboard.pasteboardItems ?? []).map(OptimizedImageCopy.unwritten)
        guard ClipboardWriter.write(snippet, richText: [:], plain: true) else { return }
        let count = pasteboard.changeCount
        ClipboardWriter.typeCommandV()
        // The app reads the clipboard when it gets the keys; nothing says when it has.
        try? await Task.sleep(for: .milliseconds(600))
        guard pasteboard.changeCount == count else { return }
        // History has it already.
        held.first?.setData(Data(), forType: .init(ClipboardCapturePolicy.ownType))
        pasteboard.clearContents()
        if !held.isEmpty { pasteboard.writeObjects(held) }
    }

    private func post(_ key: CGKeyCode, typing text: String? = nil) {
        let source = CGEventSource(stateID: .privateState)
        source?.userData = Self.mark
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown) else { continue }
            // Shift may still be down from the keyword's last character.
            event.flags = []
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.post(tap: .cghidEventTap)
        }
    }
}
