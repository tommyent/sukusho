// Send to Rex without Rex: a stand-in `rex` (a shell script that answers with Rex's own JSON, as rex
// 1.0.2-preview.2 printed it, and writes down how it was called) stands where the real command would.
import Foundation
import Testing

@Suite struct RexPanesTests {
    private static let session = "session:01a00000-0000-7000-8000-000000000001"
    private static let claude = "block:01a00000-0000-7000-8000-00000000000a"
    private static let codex = "block:01a00000-0000-7000-8000-00000000000b"
    private static let shell = "block:01a00000-0000-7000-8000-00000000000c"
    private static let closed = "block:01a00000-0000-7000-8000-00000000000d"
    /// A pane of Rex 1.0.1, which has no `input` call.
    private static let old = "block:01a00000-0000-7000-8000-00000000000e"

    /// A folder with the stand-in `rex`; `calls` in it gets one line per call, the arguments joined by tabs.
    private static func standIn() throws -> (rex: Rex, calls: () throws -> [[String]], folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rex-panes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("rex")
        try """
        #!/bin/sh
        # One write a call: panes are asked at the same time, and two writes would mix their lines.
        line=$(printf '%s\\t' "$@")
        printf '%s\\n' "$line" >> "$(dirname "$0")/calls"
        case "$*" in
        *"hosts --json") echo '{"home":{"label":"","this_machine":true},"hosts":[{"host":{"id":"host:01","label":"mini","endpoints":["https://mini.example.ts.net"]},"from":"home","held":false}],"warnings":[]}';;
        *"ls --json") echo '{"sessions":[{"session_id":"\(session)","label":"quiet-harbor"}]}';;
        *"block ls -s "*) echo '{"blocks":[{"block_id":"\(claude)","label":"shell","flavor":"com.superlogical.terminal.shell"},{"block_id":"block:01a00000-0000-7000-8000-00000000000f","label":"files","flavor":"com.superlogical.fs"},{"block_id":"\(shell)","label":"shell","flavor":"com.superlogical.terminal.shell"},{"block_id":"\(closed)","label":"shell","flavor":"com.superlogical.terminal.shell"},{"block_id":"\(codex)","label":"reviewer","flavor":"com.superlogical.terminal.shell"}]}';;
        *"\(claude) program_status") echo '{"records":[{"state":"working","app":"claude-code","effective_app":"claude-code","msg":"1 shell still running","updated_at":"2026-12-08T20:44:03.006111-05:00","owner":{"pid":4242,"name":"2.1.339"}},{"id":"bo3lsm9o1","state":"done","app":"claude-code","title":"Run the full check script","updated_at":"2026-12-08T20:42:31.707156-05:00"}]}';;
        *"\(claude) title") echo '{"title":"site-lead","owner":{"pid":4242,"name":"2.1.339"}}';;
        *"\(codex) program_status") echo '{"records":[{"state":"thinking","app":"codex","updated_at":"2026-12-08T20:44:03-05:00"}]}';;
        *"\(codex) title") echo '{"title":"⠴ Read brief and write report | r12-fix-bugs"}';;
        *"\(shell) program_status") echo '{"records":[]}';;
        *"\(closed) "*) echo 'Error: block target "\(closed)" not found' >&2; exit 3;;
        *"\(old) input "*) echo 'Error: block 00000e has no method "input"; methods: blob_read, clear, title, write' >&2; exit 1;;
        *" input "*) echo '{"bytes_written":80}';;
        *" write "*) echo '{"bytes_written":66}';;
        *" cp "*) ;;
        *) echo "Error: unknown command" >&2; exit 2;;
        esac

        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let calls = {
            try String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)
                .split(whereSeparator: \.isNewline).map { $0.split(separator: "\t").map(String.init) }
        }
        return (Rex(command: script), calls, folder)
    }

    @Test func listsTheAgentsOfAHostInRexsOrder() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(try await rex.hosts() == ["mini"])
        // The files pane, the shell with no agent and the pane closed since it was listed are left out; the
        // root record is the agent's, not its background task's; a state Rex doesn't define reads as idle.
        #expect(try await rex.agents(on: "mini") == [
            RexAgent(host: "mini", session: Self.session, block: Self.claude, title: "site-lead",
                     app: "claude-code", state: "working"),
            RexAgent(host: "mini", session: Self.session, block: Self.codex,
                     title: "⠴ Read brief and write report | r12-fix-bugs", app: "codex", state: "idle"),
        ])
        let made = try calls()
        #expect(made.contains(["--autostart=false", "hosts", "--json"]))
        #expect(made.contains(["--autostart=false", "-S", "mini", "ls", "--json"]))
        #expect(made.contains(["--autostart=false", "-S", "mini", "block", "ls", "-s", Self.session, "--json"]))
        #expect(made.contains(["--autostart=false", "-S", "mini", "block", "call", "-s", Self.session, "-b", Self.claude,
                               "program_status"]))
        // A title is asked only of a pane with an agent.
        #expect(!made.contains { $0.contains(Self.shell) && $0.last == "title" })
    }

    @Test func pastesAPathAndNeverPressesReturn() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let here = RexAgent(host: nil, session: Self.session, block: Self.claude, title: "", app: "claude-code", state: "idle")
        let file = URL(fileURLWithPath: "/tmp/Sukusho Dev/shot \"1\".png")

        let path = try await rex.place(file, for: here)
        #expect(path == file.path)
        try await rex.paste(path, to: here)
        let made = try calls()
        // On this Mac nothing is copied: one call, to that pane of that session, with the path as one paste.
        #expect(made == [["--autostart=false", "block", "call", "-s", Self.session, "-b", Self.claude, "input",
                          #"{"parts":[{"paste":"\/tmp\/Sukusho Dev\/shot \"1\".png"}]}"#]])
        let parts = try #require(JSONSerialization.jsonObject(with: Data(made[0].last!.utf8)) as? [String: [[String: String]]])
        #expect(parts == ["parts": [["paste": file.path]]])
    }

    @Test func anOlderRexGetsThePasteTypedBetweenPasteMarkers() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let there = RexAgent(host: "mini", session: Self.session, block: Self.old, title: "", app: "claude-code", state: "idle")

        // A Return, an Escape or the end-of-paste marker inside the text would press a key in the pane.
        try await rex.paste("/tmp/a b.png\r\u{1B}[201~\u{03}", to: there)
        let made = try calls()
        #expect(made.count == 2 && made[0].contains("input"))
        #expect(Array(made[1].dropLast()) == ["--autostart=false", "-S", "mini", "block", "call", "-s", Self.session, "-b", Self.old, "write"])
        let typed = try #require(try JSONSerialization.jsonObject(with: Data(made[1].last!.utf8)) as? [String: String])
        #expect(typed == ["data": "\u{1B}[200~/tmp/a b.png  [201~ \u{1B}[201~"])
    }

    @Test func copiesToAnotherMacUnderANameOfItsOwn() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let there = RexAgent(host: "mini", session: Self.session, block: Self.codex, title: "", app: "codex", state: "done")
        let file = folder.appendingPathComponent("shot.png")
        try Data().write(to: file)

        let path = try await rex.place(file, for: there)
        #expect(path.hasPrefix("/tmp/sukusho-") && path.hasSuffix("-shot.png"))
        #expect(try await rex.place(file, for: there) != path)
        // A folder (an Agent Prompt) needs -r; the pane's session carries the copy.
        let prompt = try await rex.place(folder, for: there)
        let made = try calls()
        #expect(made.contains(["--autostart=false", "-S", "mini", "cp", "-s", Self.session, file.path, ":" + path]))
        #expect(made.contains(["--autostart=false", "-S", "mini", "cp", "-s", Self.session, "-r", folder.path, ":" + prompt]))
        #expect(Rex.destination(for: file, id: "1a2b3c4d") == "/tmp/sukusho-1a2b3c4d-shot.png")
    }

    @Test func aPaneWithoutItsIDsIsNeverCalled() async throws {
        let (rex, _, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        // With an empty -b or -s, rex acts on another pane.
        for (session, block) in [(Self.session, ""), ("", Self.claude)] {
            let agent = RexAgent(host: nil, session: session, block: block, title: "", app: "codex", state: "idle")
            await #expect(throws: Rex.Failure("That pane is gone.")) { try await rex.paste("/tmp/shot.png", to: agent) }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("calls").path))
    }

    @Test func aFailureSaysWhy() async throws {
        let (rex, _, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gone = RexAgent(host: nil, session: Self.session, block: Self.closed, title: "", app: "codex", state: "idle")
        await #expect(throws: Rex.Failure("That pane is closed.")) { try await rex.paste("/tmp/shot.png", to: gone) }
        // Anything else is rex's own first line.
        #expect(Rex.failure("Error: unknown command\nUsage: rex", status: 2) == Rex.Failure("unknown command"))

        let noAnswer = "Error: connecting to Rex server: probing https://mini: connecting to API control: failed\nprobing https://mini:7297: failed"
        #expect(Rex.failure(noAnswer, status: 4) == Rex.Failure("Rex didn't answer."))
        #expect(Rex.failure("", status: 9) == Rex.Failure("Rex stopped with status 9."))
        let missing = Rex(command: folder.appendingPathComponent("no-rex"))
        await #expect(throws: Rex.Failure("Rex couldn't be started.")) { _ = try await missing.hosts() }
    }
}
