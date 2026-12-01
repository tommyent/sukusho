import AppKit
import Carbon

// Compile with the app sources in place of AppEntry.swift, then run on a test Mac's desktop.
// The real panels answer local callbacks. No app services or Cloud actions are started.
@main
struct AgentApprovalPanelCheck {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do {
                try await run()
                exit(0)
            } catch {
                print("FAIL: \(error)")
                exit(1)
            }
        }
        app.run()
    }

    static func run() async throws {
        let presenter = AgentApprovalPresenter()
        let agent = AgentIdentity(signerName: "Example signer", clientName: "Example\nclient")
        if CommandLine.arguments.contains("--show") {
            let ask = AgentAsk(agent: agent, group: .capture, action: "capture the screen")
            let close = presenter.ask(ask) { decision in
                print(decision == nil ? "Denied" : "Allowed")
                exit(0)
            }
            try await Task.sleep(for: .seconds(45))
            close()
            return
        }
        var failures: [String] = []
        let actions: [(AgentGroup, String)] = [
            (.capture, "capture the screen"),
            (.linkDelete, "delete a received file from Cloud"),
            (.share, "share an image"),
            (.fileRequestCreate, "make a file request link"),
        ]
        for (group, action) in actions {
            let ask = AgentAsk(agent: agent, group: group, action: action)
            let kind = group.title
            var answered = false
            var allowed = false
            func reply(_ decision: AgentDecision?) {
                answered = true
                allowed = decision != nil
            }
            let close: () -> Void
            switch group {
            case .share:
                close = presenter.askShare(ask, settings: .init(title: "Draft\nnotes", expiry: .never,
                    comments: false, anonymousComments: false)) { reply($0?.decision) }
            case .fileRequestCreate:
                var draft = CloudFileRequestDraft()
                draft.message = "Review\nimages"
                close = presenter.askFileRequest(ask, draft: draft) { reply($0?.decision) }
            default:
                close = presenter.ask(ask, answer: reply)
            }
            defer { close() }
            try await Task.sleep(for: .milliseconds(450))
            guard let window = NSApp.keyWindow as? AgentPanel else {
                throw Failure(description: "\(kind) was not the key panel")
            }
            try key(kVK_Return, text: "\r", in: window)
            try await Task.sleep(for: .milliseconds(300))
            if answered {
                failures.append("\(kind) answered Return (allowed: \(allowed))")
                continue
            }
            try key(kVK_Escape, text: "\u{1b}", in: window)
            try await Task.sleep(for: .milliseconds(300))
            if !answered || allowed { failures.append("\(kind) Escape did not deny") }
            else { print("PASS: \(kind) ignored Return and denied on Escape") }
        }
        if !failures.isEmpty { throw Failure(description: failures.joined(separator: "\n")) }
    }

    static func key(_ code: Int, text: String, in window: NSWindow) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: UInt16(code)) else {
                throw Failure(description: "Could not create a key event")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }
}
