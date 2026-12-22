// Send to Rex without Rex: a stand-in `rex` (a shell script that answers with Rex's own JSON, as rex
// 1.0.2-preview.2 printed it, and writes down how it was called) stands where the real command would.
import CoreGraphics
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
    private static let asking = "block:01a00000-0000-7000-8000-000000000010"
    private static let failed = "block:01a00000-0000-7000-8000-000000000011"
    /// At work when first asked, waiting for an answer from then on.
    private static let turning = "block:01a00000-0000-7000-8000-000000000012"
    /// A pane whose title is only its agent's name.
    private static let untitled = "block:01a00000-0000-7000-8000-000000000013"
    /// An Antigravity pane whose terminal title is only the `agy` binary name.
    private static let agy = "block:01a00000-0000-7000-8000-000000000015"
    /// A pane whose state each test sets with `set`.
    private static let ready = "block:01a00000-0000-7000-8000-000000000014"

    /// A folder with the stand-in `rex`; `calls` in it gets one line per call, the arguments joined by tabs.
    /// The Claude pane's prompt shows the first picture pasted, one read late, and never a second one.
    private static func standIn() throws -> (rex: Rex, calls: () throws -> [[String]], folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rex-panes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("rex")
        try """
        #!/bin/sh
        here=$(dirname "$0")
        # One write a call: panes are asked at the same time, and two writes would mix their lines.
        line=$(printf '%s\\t' "$@")
        printf '%s\\n' "$line" >> "$here/calls"
        # A file named mini-down beside the script: the host has stopped answering.
        if [ -e "$here/mini-down" ]; then case "$*" in *"-S mini "*)
            echo 'Error: connecting to Rex server: probing https://mini: connecting to API control: failed' >&2; exit 4;;
        esac; fi
        # The pane called: a file named gone-<the last part of its ID> closes it, and one named status-<that part>
        # holds its state record, which a test changes as its agent would; one named slow-<that part> makes the
        # next call to that pane take a second, as a Mac far away may.
        b=; prev=; for a in "$@"; do [ "$prev" = "-b" ] && b=$a; prev=$a; done
        if [ -n "$b" ]; then
            [ -e "$here/slow-${b##*-}" ] && { mv "$here/slow-${b##*-}" "$here/slowed-${b##*-}"; sleep 1; }
            [ -e "$here/gone-${b##*-}" ] && { echo "Error: block target $b not found" >&2; exit 3; }
            case "$*" in *" program_status") [ -e "$here/status-${b##*-}" ] && { cat "$here/status-${b##*-}"; exit 0; };; esac
        fi
        case "$*" in
        *"hosts --json") echo '{"home":{"label":"","this_machine":true},"hosts":[{"host":{"id":"host:01","label":"mini","endpoints":["https://mini.example.ts.net"]},"from":"home","held":false}],"warnings":[]}';;
        *"ls --json") echo '{"sessions":[{"session_id":"\(session)","label":"quiet-harbor"}]}';;
        *"block ls -s "*) echo '{"blocks":[{"block_id":"\(claude)","label":"shell","flavor":"com.superlogical.terminal.shell"},{"block_id":"block:01a00000-0000-7000-8000-00000000000f","label":"files","flavor":"com.superlogical.fs"},{"block_id":"\(shell)","label":"shell","flavor":"com.superlogical.terminal.shell"},{"block_id":"\(closed)","label":"shell","flavor":"com.superlogical.terminal.shell"},{"block_id":"\(codex)","label":"reviewer","flavor":"com.superlogical.terminal.shell"},{"block_id":"\(untitled)","label":"shell","flavor":"com.superlogical.terminal.shell"},{"block_id":"\(agy)","label":"shell","flavor":"com.superlogical.terminal.shell"}]}';;
        *"\(claude) program_status") echo '{"records":[{"state":"working","app":"claude-code","effective_app":"claude-code","msg":"1 shell still running","updated_at":"2026-12-08T20:44:03.006111-05:00","owner":{"pid":4242,"name":"2.1.339"}},{"id":"bo3lsm9o1","state":"done","app":"claude-code","title":"Run the full check script","updated_at":"2026-12-08T20:42:31.707156-05:00"}]}';;
        *"\(claude) title") echo '{"title":"site-lead","owner":{"pid":4242,"name":"2.1.339"}}';;
        *"\(claude) process") echo '{"last_exit":null,"foreground":{"pid":4242,"name":"2.1.339","cwd":"/Volumes/Work/site"}}';;
        # Rex 1.0.1 takes no cursor: up to it or from it, the answer is the whole screen, down to the agent's status line.
        *"\(old) format "*) echo '{"content":"❯ Try this  auto mode on (shift+tab to cycle)","eof":true}';;
        # From the cursor: nothing, or a failure after a file named broken-from. Styled, what a file named after
        # holds (JSON-escaped), or a failure after one named broken-after.
        *' format {"format":"text","area":{"from":"cursor"}}')
            [ -e "$here/broken-from" ] && { echo 'Error: reading the screen failed' >&2; exit 4; }
            echo '{"content":" ","eof":true}';;
        *' format {"format":"vt","area":{"from":"cursor"}}')
            [ -e "$here/broken-after" ] && { echo 'Error: reading the screen failed' >&2; exit 4; }
            printf '{"content":"%s","eof":true}\\n' "$(cat "$here/after" 2>/dev/null)";;
        # The prompt up to the cursor: the agent's mark, then what a file named draft holds, a draft the owner left.
        # The Claude pane's also shows the first picture pasted, one read late, and never a second: an agent
        # that takes one picture a message.
        *' format {"format":"text","area":{"to":"cursor"}}')
            draft=; [ -e "$here/draft" ] && draft=$(cat "$here/draft")
            mark=
            case "$*" in *"\(claude) "*)
                pasted=$(grep -F '\(claude)' "$here/calls" | grep -c -F '.png')
                seen=$(cat "$here/seen" 2>/dev/null || echo 0); echo "$pasted" > "$here/seen"
                [ "$pasted" -gt 0 ] && [ "$seen" -gt 0 ] && mark='[Image #1] ';;
            esac
            printf '{"content":"❯ %s%s","eof":true}\\n' "$draft" "$mark";;
        *"\(codex) program_status") echo '{"records":[{"state":"thinking","app":"codex","updated_at":"2026-12-08T20:44:03-05:00"}]}';;
        *"\(codex) title") echo '{"title":"⠴ Read brief and write report | r12-fix-bugs"}';;
        *"\(codex) process") echo '{"last_exit":null,"foreground":{"pid":4300,"name":"codex","cwd":"/Volumes/Work/sukusho/app"}}';;
        *"\(codex) format "*) echo '{"content":"› shot.png","eof":true}';;
        *"\(shell) program_status") echo '{"records":[]}';;
        *"\(untitled) program_status") echo '{"records":[{"state":"done","app":"claude-code"}]}';;
        *"\(untitled) title") echo '{"title":"Claude Code"}';;
        *"\(untitled) process") echo '{"last_exit":null,"child":{"pid":41,"name":"zsh","cwd":"/Volumes/Work"},"foreground":{"pid":42,"name":"2.1.340","cwd":"/Volumes/Work/site"}}';;
        *"\(agy) program_status") echo '{"records":[{"state":"working","app":"antigravity","effective_app":"antigravity","msg":"Annotator Undo Bug Behavior","owner":{"pid":702,"name":"agy"}}]}';;
        *"\(agy) title") echo '{"title":"agy","owner":{"pid":701,"name":"zsh"}}';;
        *"\(agy) process") echo '{"last_exit":null,"foreground":{"pid":702,"name":"agy","cwd":"/Volumes/Work/sukusho/app"}}';;
        *"\(asking) program_status") echo '{"records":[{"state":"blocked","kind":"permission","app":"claude-code","updated_at":"2026-12-08T20:44:03-05:00"}]}';;
        *"\(failed) program_status") echo '{"records":[{"state":"error","app":"grok","updated_at":"2026-12-08T20:44:03-05:00"}]}';;
        *"\(turning) program_status")
            if [ -e "$here/turned" ]; then echo '{"records":[{"state":"blocked","kind":"permission","app":"codex"}]}'
            else : > "$here/turned"; echo '{"records":[{"state":"working","app":"codex"}]}'; fi;;
        *"\(closed) "*) echo 'Error: block target "\(closed)" not found' >&2; exit 3;;
        *"\(old) program_status") echo '{"records":[{"state":"idle","app":"claude-code","updated_at":"2026-12-08T20:44:03-05:00"}]}';;
        *"\(old) input "*) echo 'Error: block 00000e has no method "input"; methods: blob_read, clear, title, write' >&2; exit 1;;
        *" input "*) echo '{"bytes_written":80}';;
        *" write "*) echo '{"bytes_written":66}';;
        # A file named slow-cp makes the next copy to another Mac take a second, as a big picture may.
        *" cp "*) if [ -e "$here/slow-cp" ]; then mv "$here/slow-cp" "$here/slowed-cp"; sleep 1; fi;;
        *) echo "Error: unknown command" >&2; exit 2;;
        esac

        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let calls = {
            try String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)
                .split(whereSeparator: \.isNewline).map { $0.split(separator: "\t").map(String.init) }
        }
        return (Rex(command: script, pictureWait: .milliseconds(400)), calls, folder)
    }

    /// The pane's agent as the list gives it: the program its pane reports.
    private static func agent(_ block: String, host: String? = nil, state: String = "idle") -> RexAgent {
        let app = [codex: "codex", turning: "codex", failed: "grok"][block] ?? "claude-code"
        return RexAgent(host: host, session: session, block: block, title: "", app: app, state: state)
    }

    /// What each call to a pane was: its method and, for input and write, what it carried.
    private static func steps(_ calls: [[String]]) throws -> [String] {
        try calls.map { call in
            let method = call[call.firstIndex(of: "-b")! + 2]
            // The reads at the cursor are named for what they ask: the prompt up to it, whether Rex takes one, and
            // what is drawn after it.
            guard method == "input" || method == "write" else {
                let asked = call.last!
                return asked.contains(#""vt""#) ? "after" : asked.contains(#""to":"cursor""#) ? "prompt"
                    : asked.contains("cursor") ? "cursor?" : method
            }
            let json = try #require(try JSONSerialization.jsonObject(with: Data(call.last!.utf8)) as? [String: Any])
            if let data = json["data"] as? String { return "write \(data.debugDescription)" }
            let parts = try #require(json["parts"] as? [[String: String]])
            return "input " + parts.map { "\($0.keys.first!) \($0.values.first!.debugDescription)" }.joined(separator: ", ")
        }
    }

    @Test func listsTheAgentsOfAHostInRexsOrder() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(try await rex.hosts() == ["mini"])
        // The files pane, the shell with no agent and the pane closed since it was listed are left out; the
        // root record is the agent's, not its background task's; a state Rex doesn't define reads as idle.
        #expect(try await rex.agents(on: "mini") == [
            RexAgent(host: "mini", session: Self.session, block: Self.claude, title: "site-lead",
                     app: "claude-code", state: "working", folder: "/Volumes/Work/site", label: "shell",
                     statusTitle: "1 shell still running", ownerName: "2.1.339"),
            RexAgent(host: "mini", session: Self.session, block: Self.codex,
                     title: "⠴ Read brief and write report | r12-fix-bugs", app: "codex", state: "idle",
                     folder: "/Volumes/Work/sukusho/app", label: "reviewer"),
            RexAgent(host: "mini", session: Self.session, block: Self.untitled, title: "Claude Code",
                     app: "claude-code", state: "done", folder: "/Volumes/Work/site", label: "shell"),
            RexAgent(host: "mini", session: Self.session, block: Self.agy, title: "agy",
                     app: "antigravity", state: "working", folder: "/Volumes/Work/sukusho/app", label: "shell",
                     statusTitle: "Annotator Undo Bug Behavior", ownerName: "agy"),
        ])
        let made = try calls()
        #expect(made.contains(["--autostart=false", "hosts", "--json"]))
        #expect(made.contains(["--autostart=false", "-S", "mini", "ls", "--json"]))
        #expect(made.contains(["--autostart=false", "-S", "mini", "block", "ls", "-s", Self.session, "--json"]))
        #expect(made.contains(["--autostart=false", "-S", "mini", "block", "call", "-s", Self.session, "-b", Self.claude,
                               "program_status"]))
        // Title and folder are asked only of panes with an agent.
        #expect(!made.contains { $0.contains(Self.shell) && ($0.last == "title" || $0.last == "process") })
        #expect(Set(made.filter { $0.last == "process" }.map { $0[$0.count - 2] })
            == Set([Self.claude, Self.codex, Self.untitled, Self.agy]))
    }

    @Test func anAgentIsCalledByItsTitleElseItsFolderElseItsName() throws {
        func agent(_ title: String, app: String = "claude-code", state: String = "idle", folder: String = "",
                   label: String = "", statusTitle: String = "", ownerName: String = "") -> RexAgent {
            RexAgent(host: nil, session: Self.session, block: Self.claude, title: title, app: app, state: state,
                     folder: folder, label: label, statusTitle: statusTitle, ownerName: ownerName)
        }
        func name(_ title: String, app: String = "claude-code", folder: String = "", label: String = "",
                  statusTitle: String = "", ownerName: String = "") -> String {
            agent(title, app: app, folder: folder, label: label, statusTitle: statusTitle, ownerName: ownerName).name
        }
        // Codex's spinner frame, stale as soon as it is listed, and the space after it are left out.
        #expect(name("⠴ Read brief and write report | r12-fix-bugs", app: "codex")
            == "Read brief and write report | r12-fix-bugs")
        #expect(name("⠋⠙ ") == "Claude Code")
        #expect(name("site-lead", folder: "/Volumes/Work/site") == "site-lead")
        // A title that is only the agent's name would show that name twice: the folder it works in says more.
        #expect(name("Claude Code", folder: "/Volumes/Work/site") == "site")
        #expect(name("", folder: "/Volumes/Work/site/") == "site")
        #expect(name("codex", app: "codex", folder: "/Volumes/Work/My App") == "My App")
        #expect(name("⠴ Codex", app: "codex", folder: "/Volumes/Work/site") == "site")
        #expect(name("") == "Claude Code")
        #expect(name("", app: "pi") == "pi")

        // Antigravity: terminal title is just "agy" (its binary name), so conversation title or folder identifies it,
        // and generic leaf folders like `app` keep their parent (`sukusho/app`).
        let agyWorking = agent("agy", app: "antigravity", state: "working",
                               folder: "/Volumes/Work/sukusho/app", label: "shell",
                               statusTitle: "Annotator Undo Bug Behavior", ownerName: "agy")
        #expect(agyWorking.ownTitle == nil)
        #expect(agyWorking.name == "Annotator Undo Bug Behavior")
        #expect(agyWorking.pickerSubtitle == "Antigravity · sukusho/app · Working")

        let agyIdle = agent("agy", app: "antigravity", state: "idle",
                            folder: "/Volumes/Work/dev/mailpane", label: "shell", ownerName: "agy")
        #expect(agyIdle.name == "mailpane")
        #expect(agyIdle.pickerSubtitle == "Antigravity · Idle")

        let agyGenericFolder = agent("agy", app: "antigravity", state: "idle",
                                     folder: "/Volumes/Work/sukusho/app", ownerName: "agy")
        #expect(agyGenericFolder.name == "sukusho/app")
        #expect(agyGenericFolder.pickerSubtitle == "Antigravity · Idle")

        // A custom Rex block label identifies an otherwise untitled pane; default "shell" is ignored.
        let labeled = agent("agy", app: "antigravity", state: "working",
                            folder: "/Volumes/Work/sukusho/app", label: "reviewer", ownerName: "agy")
        #expect(labeled.name == "reviewer")
        #expect(labeled.pickerSubtitle == "Antigravity · sukusho/app · Working")

        // Claude Code's `msg` is background task status, not a pane title.
        let claudeMsg = agent("Claude Code", app: "claude-code", folder: "/Volumes/Work/site",
                              statusTitle: "1 shell still running")
        #expect(claudeMsg.name == "site")

        // Older outbox records on disk lack `label`, `statusTitle` and `ownerName` and must still decode.
        let legacyJSON = Data(#"{"session":"s","block":"b","title":"agy","app":"antigravity","state":"idle","folder":"/Volumes/Work/mailpane"}"#.utf8)
        let decoded = try JSONDecoder().decode(RexAgent.self, from: legacyJSON)
        #expect(decoded.name == "mailpane" && decoded.label.isEmpty && decoded.statusTitle.isEmpty && decoded.ownerName.isEmpty)
    }

    @Test func theListShowsAllItCanAndNeverHalfAHeading() {
        typealias Row = RexAgentList.Row
        let heading = Row.heading.height, agent = Row.agent.height
        // The owner's two Macs, six agents and seven: all of it.
        let two = [Row.heading] + Array(repeating: .agent, count: 6) + [.heading] + Array(repeating: .agent, count: 7)
        #expect(RexAgentList.shownHeight(of: two, limit: 636) == 2 * heading + 13 * agent)
        #expect(RexAgentList.shownHeight(of: [], limit: 636) == 0)
        #expect(RexAgentList.shownHeight(of: [.heading, .failure], limit: 636) == heading + Row.failure.height)
        // Too many: down to the middle of the last agent that reaches, so half a row shows there is more.
        #expect(RexAgentList.shownHeight(of: two, limit: 400) == 2 * heading + 7.5 * agent)
        // The old 320 points ended inside the second Mac's heading; the cut moves up into the agent before it.
        let old = heading + 6 * agent + heading / 2
        #expect(RexAgentList.shownHeight(of: two, limit: old) == heading + 5.5 * agent)
        // Exactly the whole list is still the whole list, and a limit under any agent is kept as it is.
        #expect(RexAgentList.shownHeight(of: two, limit: 2 * heading + 13 * agent) == 2 * heading + 13 * agent)
        #expect(RexAgentList.shownHeight(of: two, limit: 30) == 30)
    }

    @Test @MainActor func theListKeepsEachHostsAgentsAndSaysWhichDidntAnswer() async throws {
        let (rex, _, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = RexAgentList(rex: { rex })

        await list.refresh()
        #expect(list.hosts.map(\.name) == ["This Mac", "mini"])
        #expect(list.hosts.map { $0.agents.map(\.name) } == Array(repeating: [
            "site-lead", "Read brief and write report | r12-fix-bugs", "site", "Annotator Undo Bug Behavior",
        ], count: 2))
        #expect(list.hosts.map { $0.agents.map(\.appName) } == Array(repeating: ["Claude Code", "Codex", "Claude Code", "Antigravity"], count: 2))
        #expect(list.hosts.map { $0.agents.map(\.stateName) } == Array(repeating: ["Working", "Idle", "Done", "Working"], count: 2))
        #expect(list.rows == Array(repeating: [.heading, .agent, .agent, .agent, .agent], count: 2).flatMap { $0 })
        #expect(list.hosts.allSatisfy { $0.failure == nil } && !list.isRefreshing)

        // A host that stops answering says so and loses the agents it had; this Mac keeps its own.
        try Data().write(to: folder.appendingPathComponent("mini-down"))
        await list.refresh()
        #expect(list.hosts.map(\.agents.count) == [4, 0])
        #expect(list.hosts.map(\.failure) == [nil, "Rex didn't answer."])
        #expect(list.rows == [.heading, .agent, .agent, .agent, .agent, .heading, .failure])
        // Without Rex there is nothing to ask, and a list stays as it is.
        let kept = RexAgentList(rex: { nil }, hosts: list.hosts)
        await kept.refresh()
        #expect(kept.hosts == list.hosts)
    }

    @Test func sendsThePictureThenTheMessageThenReturn() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let here = Self.agent(Self.claude)
        let file = URL(fileURLWithPath: "/tmp/Sukusho Dev/shot \"1\".png")

        // On this Mac nothing is copied.
        let path = try await rex.place(file, for: here)
        #expect(path == file.path)
        try await rex.send(pictures: [path], text: "What is wrong here?\nLook at the arrow.", to: here)
        let made = try calls()
        #expect(made.allSatisfy { Array($0.prefix(7)) == ["--autostart=false", "block", "call", "-s", Self.session, "-b", Self.claude] })
        // The state is read again first, then the prompt up to the cursor and whether Rex takes a cursor at all.
        // The path goes as a terminal types a dropped file (Codex reads one with a space only that way); the
        // message waits until the prompt shows one more picture, and Return is a call of its own after it.
        let steps = try Self.steps(made)
        #expect(steps == [
            "program_status", "prompt", "cursor?", "after", "prompt",
            #"input paste "/tmp/Sukusho\\ Dev/shot\\ \\\"1\\\".png""#,
            "prompt", "prompt",
            #"input paste " What is wrong here?\nLook at the arrow.""#,
            "program_status", #"input key "enter""#,
        ])
        #expect(Rex.dropped("/tmp/a-b_c.d+e@f%g:h,i=j/Füße 1 (2)'s $x;&.png") == #"/tmp/a-b_c.d+e@f%g:h,i=j/Füße\ 1\ \(2\)\'s\ \$x\;\&.png"#)
        #expect(Rex.pictures(onScreen: Data(#"{"content":"[Image #9] [Image #12]\n❯ [Image #3]"}"#.utf8)) == [9, 12, 3])
        #expect(Rex.pictures(onScreen: Data("not json".utf8)) == [])
        // Grok folds the message before to its first picture once the prompt holds one: its whole screen then
        // shows fewer pictures than before the paste. Only the prompt's own lines, the last two, tell.
        let before = Data(#"{"content":"❯ [Image #1] [Image #2] [Image #3] Compare them.\n● Done.\n╭────╮\n│ ❯ "}"#.utf8)
        let after = Data(#"{"content":"❯ [Image #1] …\n● Done.\n╭────╮\n│ ❯ [Image #1] "}"#.utf8)
        #expect(!Rex.showsNewPicture(Rex.pictures(onScreen: after), since: Rex.pictures(onScreen: before)))
        #expect(Rex.pictures(onScreen: before, inPrompt: true) == [] && Rex.pictures(onScreen: after, inPrompt: true) == [1])
        // A prompt that wrapped keeps the line before its last, and one line is all of itself.
        #expect(Rex.pictures(onScreen: Data(#"{"content":"[Image #7]\n│ ❯ [Image #8] [Image #9]\n│   [Image #10] "}"#.utf8), inPrompt: true) == [8, 9, 10])
        #expect(Rex.pictures(onScreen: Data(#"{"content":"❯ [Image #4] "}"#.utf8), inPrompt: true) == [4])
        // Codex numbers each message's pictures from 1, so one more counts; so does a higher number alone.
        #expect(Rex.showsNewPicture([1, 1], since: [1]) && Rex.showsNewPicture([2], since: [1, 1]))
        #expect(!Rex.showsNewPicture([1], since: [1]) && !Rex.showsNewPicture([1], since: [1, 2]))
    }

    @Test func aPictureThatNeverShowsStillGetsItsMessageAndReturn() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }

        // An agent that keeps the path as text: after the wait the rest follows, and the path is still readable.
        let start = ContinuousClock.now
        try await rex.send(pictures: ["/tmp/shot.png"], text: "", to: Self.agent(Self.codex))
        #expect(ContinuousClock.now - start >= .milliseconds(400))
        let steps = try Self.steps(try calls())
        #expect(steps.prefix(6) == ["program_status", "prompt", "cursor?", "after", "prompt", #"input paste "/tmp/shot.png""#])
        // With no message the picture goes alone, and Return is still pressed.
        #expect(steps.last == #"input key "enter""# && steps.filter { $0.hasPrefix("input") }.count == 2)
    }

    @Test func severalPicturesGoOneByOneInTheirOrder() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }

        // An agent that leaves a path as text (the stand-in's Codex pane never shows a picture): each path is a
        // paste of its own, in the order given, every one after the first with a space before it to keep them
        // apart, then the message and Return.
        try await rex.send(pictures: ["/tmp/a 1.png", "/tmp/b.png", "/tmp/c.png"], text: "Compare them.", to: Self.agent(Self.codex))
        let steps = try Self.steps(try calls())
        #expect(steps.filter { $0.hasPrefix("input") } == [
            #"input paste "/tmp/a\\ 1.png""#, #"input paste " /tmp/b.png""#, #"input paste " /tmp/c.png""#,
            #"input paste " Compare them.""#, #"input key "enter""#,
        ])
        // Only the first is waited for: it didn't show, so the rest follow at once.
        let first = try #require(steps.firstIndex(of: #"input paste "/tmp/a\\ 1.png""#))
        let second = try #require(steps.firstIndex(of: #"input paste " /tmp/b.png""#))
        #expect(steps[first..<second].contains("prompt"))
        #expect(steps[second...] == [
            #"input paste " /tmp/b.png""#, #"input paste " /tmp/c.png""#, #"input paste " Compare them.""#,
            "program_status", #"input key "enter""#,
        ])

        // An agent that showed the first and not the second has stopped taking pictures (Grok takes ten a
        // message and drops the rest without a word): nothing more is pasted and Return isn't pressed.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("calls"))
        await #expect(throws: Rex.Failure("Claude Code took 1 of the 3 pictures; they’re in its prompt. Send or clear that prompt in Rex before sending the rest.")) {
            try await rex.send(pictures: ["/tmp/a.png", "/tmp/b.png", "/tmp/c.png"], text: "Compare them.", to: Self.agent(Self.claude))
        }
        #expect(try Self.steps(try calls()).filter { $0.hasPrefix("input") } == [
            #"input paste "/tmp/a.png""#, #"input paste " /tmp/b.png""#,
        ])
        // Sent again to that prompt, which holds the picture it took, a picture it doesn't show stops the send
        // the same way, rather than going in as a path with the message for the owner to send.
        await #expect(throws: Rex.Failure("Claude Code’s prompt holds pictures already and took none of these. Send or clear that prompt in Rex, then try again.")) {
            try await rex.send(pictures: ["/tmp/c.png"], text: "And this.", to: Self.agent(Self.claude))
        }
        #expect(try Self.steps(try calls()).filter { $0.hasPrefix("input") }.suffix(2) == [
            #"input paste " /tmp/b.png""#, #"input paste "/tmp/c.png""#,
        ])
    }

    @Test func aDraftAlreadyInThePromptKeepsReturnForTheOwner() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        // The owner left a line in that prompt: the picture and the message go in after it, and Return, which
        // would send their line too, isn't pressed.
        try Data("notes for later".utf8).write(to: folder.appendingPathComponent("draft"))
        #expect(try await rex.send(pictures: ["/tmp/shot.png"], text: "hello", to: Self.agent(Self.claude)) == false)
        let steps = try Self.steps(try calls())
        #expect(steps.prefix(4) == ["program_status", "prompt", "cursor?", "prompt"])
        #expect(steps.filter { $0.hasPrefix("input") } == [#"input paste "/tmp/shot.png""#, #"input paste " hello""#])
        // A draft of one letter, where the read stops before the cursor's cell as Claude Code's does, and a line
        // the owner ended with a new one, where Codex and Grok put the cursor under it with nothing before it.
        for draft in ["x", #"first line\n   "#] {
            try Data(draft.utf8).write(to: folder.appendingPathComponent("draft"))
            #expect(try await rex.send(text: "hello", to: Self.agent(Self.codex)) == false, "\(draft)")
        }
        // One of marks only, "???", and one after the cursor, where the owner moved back into it: drawn plain there.
        try Data("???".utf8).write(to: folder.appendingPathComponent("draft"))
        #expect(try await rex.send(text: "hello", to: Self.agent(Self.codex)) == false)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("draft"))
        try Data(#"\u001b[0m\u001b[48;2;42;31;57mkeep this draft  \u001b[0m"#.utf8).write(to: folder.appendingPathComponent("after"))
        #expect(try await rex.send(text: "hello", to: Self.agent(Self.codex)) == false)
        // With the prompt empty Return is pressed, and the answer says so: Codex's placeholder is drawn faint.
        try Data(#"\u001b[0m\u001b[2m\u001b[48;2;42;31;57mAsk Codex to do anything\u001b[0m"#.utf8).write(to: folder.appendingPathComponent("after"))
        #expect(try await rex.send(text: "hello", to: Self.agent(Self.codex)) == true)
        // A read that fails leaves Return to the owner: the prompt wasn't seen empty.
        for broken in ["broken-after", "broken-from"] {
            try Data().write(to: folder.appendingPathComponent(broken))
            #expect(try await rex.send(text: "hello", to: Self.agent(Self.codex)) == false, "\(broken)")
            try FileManager.default.removeItem(at: folder.appendingPathComponent(broken))
        }

        // After the cursor, as the three agents drew an empty prompt and a draft moved back into, read live: text
        // drawn faint is a placeholder; a box's edge, spaces and a colour's numbers (48;2;…) are not text.
        for (afterCursor, held) in [
            ("\u{1B}[0m\u{1B}[2m\u{1B}[48;2;42;31;57mAsk Codex to do anything\u{1B}[0m\u{1B}[48;2;42;31;57m   \u{1B}[0m\r\n  GPT", false),
            ("\r\n\u{1B}[0m\u{1B}[38;2;136;136;136m────", false), ("", false),
            ("\u{1B}[0m\u{1B}[38;2;225;225;225m\u{1B}[48;2;20;20;20m    \u{1B}[0m\u{1B}[38;2;80;80;88m\u{1B}[48;2;20;20;20m│\r\n", false),
            ("keep\u{1B}[1Cthis\u{1B}[1Cdraft\r\n", true),
            ("\u{1B}[0m\u{1B}[48;2;42;31;57mkeep this draft   \u{1B}[0m\r\n", true),
            ("\u{1B}[0m\u{1B}[38;2;225;225;225m\u{1B}[48;2;20;20;20mkeep this draft  \u{1B}[0m\u{1B}[38;2;80;80;88m│", true),
            ("\u{1B}[2mhint\u{1B}[22m ?", true), ("\u{1B}[2mhint\u{1B}[m.", true),
        ] {
            let screen = try JSONEncoder().encode(["content": afterCursor])
            #expect(Rex.typedAfterCursor(screen) == held, "\(afterCursor.debugDescription)")
        }

        // A draft is a letter or a digit in the prompt before the cursor, from the agent's mark on. The cursor's
        // own cell doesn't count where the read holds it (the read from the cursor starts with it): Codex draws
        // its placeholder there ("Ask Codex to do anything"). As the three agents answer, read live:
        for (upToCursor, fromCursor, held) in [
            ("❯ ", " ", false), ("› A", "Ask Codex to do anything", false), ("  │ ❯  ", " │", false), ("", "", false),
            ("● wrote the report\n────\n❯ ", " ", false),
            ("❯ x", " ", true), ("› x ", " ", true), ("  │ ❯ x ", " │", true),
            ("› first line\n   ", " ", true), ("  ╭────\n  │ ❯ first line\n  │    ", " │", true),
            ("❯ notes for later", " ", true), ("❯ [Image #1] ", " ", true), ("● done\n  │ ❯ 42 ", " │", true),
            ("❯ ???", " ", true), ("  │ ❯ … ", " │", true), ("> ", " ", false), ("> ???", " ", false), ("> fix it", " ", true),
            // No mark within eight lines, or a border first: the cursor's line alone, which holds nothing here.
            ("● an answer\n" + String(repeating: "  \n", count: 8) + "  ", " ", false), ("● an answer\n╰────╯\n   ", " ", false),
        ] {
            let screen = try JSONEncoder().encode(["content": upToCursor])
            let rest = try JSONEncoder().encode(["content": fromCursor])
            #expect(Rex.holdsDraft(upToCursor: screen, fromCursor: rest) == held, "\(upToCursor.debugDescription)")
        }
        // A screen that can't be read counts as an empty prompt.
        #expect(!Rex.holdsDraft(upToCursor: Data("Error: block not found".utf8), fromCursor: Data()))
    }

    @Test func aReadLineGoesWithItsMessageAndNoWait() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await rex.send(text: "Read the evidence at \"/tmp/p/prompt.md\". Find the problem.", to: Self.agent(Self.claude, host: "mini"))
        #expect(try Self.steps(try calls()) == [
            "program_status", "prompt", "cursor?", "after", #"input paste "Read the evidence at \"/tmp/p/prompt.md\". Find the problem.""#,
            "program_status", #"input key "enter""#,
        ])
    }

    @Test func anAgentPromptsReadLineNamesTheFolderWhereTheAgentIs() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let prompt = folder.appendingPathComponent("Login fails_906A6C_agent-prompt", isDirectory: true)
        try FileManager.default.createDirectory(at: prompt, withIntermediateDirectories: true)
        let line = RecordingAgentPromptPlan.readLine(prompt)

        // On this Mac nothing is copied: the line names the folder where it is, and the message follows it.
        try await rex.send(prompt: prompt, message: "Fix the second step.", to: Self.agent(Self.codex))
        try await rex.send(prompt: prompt, message: "", to: Self.agent(Self.codex))
        #expect(try Self.steps(try calls()) == [
            "program_status", "prompt", "cursor?", "after", "input paste \((line + " Fix the second step.").debugDescription)",
            "program_status", #"input key "enter""#,
            "program_status", "prompt", "cursor?", "after", "input paste \(line.debugDescription)", "program_status", #"input key "enter""#,
        ])

        // An agent on another Mac gets the folder first, and its line names the copy there.
        try await rex.send(prompt: prompt, message: "", to: Self.agent(Self.codex, host: "mini"))
        let made = try calls()
        let copy = try #require(made.first { $0.contains("cp") })
        let there = String(try #require(copy.last).dropFirst())
        #expect(copy == ["--autostart=false", "-S", "mini", "cp", "-s", Self.session, "-r", prompt.path, ":" + there])
        #expect(there.hasPrefix("/tmp/sukusho-") && there.hasSuffix("-Login fails_906A6C_agent-prompt"))
        // The agent's state is read before the copy too.
        #expect(try Self.steps(made.filter { $0.contains("-b") }).suffix(8) == [
            "program_status", "program_status", "prompt", "cursor?", "after",
            "input paste \(RecordingAgentPromptPlan.readLine(URL(fileURLWithPath: there)).debugDescription)",
            "program_status", #"input key "enter""#,
        ])

        // Nothing is copied to a Mac whose agent can't take it.
        await #expect(throws: Rex.Failure("It’s waiting for your answer in Rex.")) {
            try await rex.send(prompt: prompt, message: "hello", to: Self.agent(Self.asking, host: "mini"))
        }
        #expect(try calls().filter { $0.contains("cp") }.count == 1)
    }

    @Test func nothingIsSentToAnAgentThatWaitsForAnAnswer() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Listed as idle a moment ago; Return now would answer its permission prompt.
        await #expect(throws: Rex.Failure("It’s waiting for your answer in Rex.")) {
            try await rex.send(pictures: ["/tmp/shot.png"], text: "hello", to: Self.agent(Self.asking))
        }
        await #expect(throws: Rex.Failure("Claude Code isn’t running in that pane anymore.")) {
            try await rex.send(text: "hello", to: Self.agent(Self.shell))
        }
        #expect(try Self.steps(try calls()) == ["program_status", "program_status"])
        // One stopped with an error takes it (the owner, 2026-12-09).
        try await rex.send(text: "after the error", to: Self.agent(Self.failed))
        #expect(try Self.typed(try calls()).first == #"input paste "after the error""#)

        // One that starts asking while the message is on its way keeps the message, and Return isn't pressed.
        await #expect(throws: Rex.Failure("It’s waiting for your answer in Rex. Return wasn’t pressed.")) {
            try await rex.send(text: "hello", to: Self.agent(Self.turning))
        }
        #expect(try Self.steps(try calls()).suffix(6) == ["program_status", "prompt", "cursor?", "after", #"input paste "hello""#, "program_status"])
        #expect(Self.agent(Self.asking, state: "blocked").refusal != nil)
        #expect(["idle", "working", "done", "error"].allSatisfy { Self.agent(Self.claude, state: $0).refusal == nil })
    }

    @Test func anOlderRexGetsThePasteTypedAndReturnLeftToTheOwner() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }

        // A Return, an Escape or the end-of-paste marker inside the text would press a key in the pane.
        #expect(try await rex.send(text: "/tmp/a b.png\r\u{1B}[201~\u{03}", to: Self.agent(Self.old, host: "mini")) == false)
        let made = try calls()
        #expect(made.allSatisfy { Array($0.prefix(9)) == ["--autostart=false", "-S", "mini", "block", "call", "-s", Self.session, "-b", Self.old] })
        #expect(try Self.steps(made).filter { !$0.hasPrefix("input") } == [
            // That Rex answers both reads at the cursor with its whole screen, which can't tell a draft from an
            // empty prompt: Return isn't typed.
            "program_status", "prompt", "cursor?", #"write "\u{1B}[200~/tmp/a b.png  [201~ \u{1B}[201~""#,
        ])
    }

    @Test func copiesToAnotherMacUnderANameOfItsOwn() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let there = Self.agent(Self.codex, host: "mini")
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
            await #expect(throws: Rex.Failure("That pane is gone.")) { try await rex.send(text: "/tmp/shot.png", to: agent) }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("calls").path))
    }

    @Test func aFailureSaysWhy() async throws {
        let (rex, _, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: Rex.Failure("That pane is closed.")) { try await rex.send(text: "/tmp/shot.png", to: Self.agent(Self.closed)) }
        // Anything else is rex's own first line.
        #expect(Rex.failure("Error: unknown command\nUsage: rex", status: 2) == Rex.Failure("unknown command"))

        let noAnswer = "Error: connecting to Rex server: probing https://mini: connecting to API control: failed\nprobing https://mini:7297: failed"
        #expect(Rex.failure(noAnswer, status: 4) == Rex.Failure("Rex didn't answer."))
        #expect(Rex.failure("", status: 9) == Rex.Failure("Rex stopped with status 9."))
        let missing = Rex(command: folder.appendingPathComponent("no-rex"))
        await #expect(throws: Rex.Failure("Rex couldn't be started.")) { _ = try await missing.hosts() }
    }

    // MARK: - Sends that wait for their agent

    /// What the outbox told the owner, as "<news> <message>".
    @MainActor private final class Told {
        var news: [String] = []
    }

    /// Sets a pane's state record as its agent would: its state, and Rex's stamp of when it changed. Without a
    /// state, the pane has no agent.
    private static func set(_ block: String, _ state: String?, at stamp: String = "", app: String = "claude-code",
                            in folder: URL) throws {
        let record = state.map { #"{"state":"\#($0)","app":"\#(app)","updated_at":"\#(stamp)"}"# } ?? ""
        try Data(#"{"records":[\#(record)]}"#.utf8).write(to: folder.appendingPathComponent("status-" + block.split(separator: "-").last!))
    }

    /// An outbox that reads its agents only when a test ticks it.
    @MainActor private static func outbox(_ rex: Rex, _ told: Told, turnFallback: Duration = .seconds(60),
                                          kept: URL? = nil) -> RexOutbox {
        RexOutbox(rex: { rex }, interval: .zero, turnFallback: turnFallback, folder: kept) { send, news in
            told.news.append("\(news) \(send.message)")
        }
    }

    /// What a folder holds, as paths inside it.
    private static func contents(of folder: URL) -> [String] {
        let all = FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []
        return all.sorted()
    }

    @MainActor private static func tick(_ outbox: RexOutbox) async {
        for task in outbox.tick() { await task.value }
    }

    /// Waits until the stand-in is in the call a file named slow-<call> slows, which it marks before its second starts:
    /// how long the calls before it take depends on how busy the Mac is.
    private static func reached(_ call: String, in folder: URL) async throws {
        let mark = folder.appendingPathComponent("slowed-\(call)")
        for _ in 0..<1_000 where !FileManager.default.fileExists(atPath: mark.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try FileManager.default.removeItem(at: mark)
    }

    private static func typed(_ calls: [[String]]) throws -> [String] {
        try steps(calls.filter { $0.contains("-b") }).filter { $0.hasPrefix("input") || $0.hasPrefix("write") }
    }

    @Test @MainActor func aSendWaitsUntilItsAgentIsDoneAndItsPromptEmpty() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let told = Told()
        let outbox = Self.outbox(rex, told)
        let agent = Self.agent(Self.ready)

        // At work: nothing is typed; the send waits and says what for.
        try Self.set(Self.ready, "working", at: "1", in: folder)
        try await outbox.submit(RexHeldSend(agent: agent, message: "Look at this."))
        #expect(outbox.sends.map(\.waitingFor) == [.work])
        #expect(told.news == ["waiting Look at this."])
        // Read again, still at work: only its state is read.
        await Self.tick(outbox)
        #expect(try Self.steps(try calls()) == ["program_status", "program_status"])

        // Done, with a draft of the owner's in its prompt: it waits for that.
        try Self.set(Self.ready, "done", at: "2", in: folder)
        try Data("notes for later".utf8).write(to: folder.appendingPathComponent("draft"))
        await Self.tick(outbox)
        #expect(outbox.sends.map(\.waitingFor) == [.draft])
        #expect(try Self.typed(try calls()) == [])

        // The draft gone: it goes in by itself, Return included, and says so.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("draft"))
        await Self.tick(outbox)
        #expect(outbox.sends.isEmpty)
        #expect(try Self.typed(try calls()) == [#"input paste "Look at this.""#, #"input key "enter""#])
        #expect(told.news == ["waiting Look at this.", "sent(returnPressed: true) Look at this."])

        // A ready agent gets a send at once, as Send did before.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("calls"))
        let now = Self.outbox(rex, told)
        try await now.submit(RexHeldSend(agent: agent, message: "hello"))
        #expect(now.sends.isEmpty && told.news.last == "sent(returnPressed: true) hello")
        #expect(try Self.steps(try calls()) == [
            "program_status", "prompt", "cursor?", "after",
            "program_status", "prompt", "cursor?", "after", #"input paste "hello""#, "program_status", #"input key "enter""#,
        ])
    }

    @Test @MainActor func aSendSaysWhatItWaitsForAndAClosedPaneEndsTheWait() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let told = Told()

        // Waiting for an answer, stopped with an error, no agent in the pane: each waits, none is typed into.
        let states: [(String?, RexWait)] = [("blocked", .answer), ("error", .error), (nil, .agent)]
        for (state, wait) in states {
            let outbox = Self.outbox(rex, told)
            try Self.set(Self.ready, state, at: "1", in: folder)
            try await outbox.submit(RexHeldSend(agent: Self.agent(Self.ready), message: "hello"))
            #expect(outbox.sends.map(\.waitingFor) == [wait], "\(state ?? "none")")
        }
        #expect(try Self.typed(try calls()) == [])

        // A Mac whose Rex doesn't answer: nothing is copied there until it does, then the picture goes.
        let outbox = Self.outbox(rex, told)
        let picture = folder.appendingPathComponent("shot.png")
        try Data().write(to: picture)
        try Data().write(to: folder.appendingPathComponent("mini-down"))
        try Self.set(Self.ready, "idle", at: "1", in: folder)
        try await outbox.submit(RexHeldSend(agent: Self.agent(Self.ready, host: "mini"), pictures: [picture], message: "there"))
        #expect(outbox.sends.map(\.waitingFor) == [.reach])
        #expect(RexWait.reach.reason(for: Self.agent(Self.ready, host: "mini")) == "Rex on mini doesn’t answer.")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("mini-down"))
        #expect(try calls().filter { $0.contains("cp") }.isEmpty)
        await Self.tick(outbox)
        #expect(outbox.sends.isEmpty)
        let copy = try #require(try calls().first { $0.contains("cp") }?.last?.dropFirst())
        #expect(try Self.typed(try calls()).first == "input paste \(String(copy).debugDescription)")

        // A pane that closes while a send waits ends the wait and keeps the send for Take Back; it isn't read again.
        try Self.set(Self.ready, "working", at: "1", in: folder)
        try await outbox.submit(RexHeldSend(agent: Self.agent(Self.ready), message: "gone"))
        try Data().write(to: folder.appendingPathComponent("gone-000000000014"))
        await Self.tick(outbox)
        #expect(outbox.sends.map(\.waitingFor) == [.closed] && told.news.suffix(2) == ["waiting gone", "ended gone"])
        let made = try calls().count
        await Self.tick(outbox)
        #expect(try calls().count == made)
        outbox.takeBack(try #require(outbox.sends.first).id)
        #expect(outbox.sends.isEmpty)

        // Closed already when sent: it fails at once, as Send did before, and nothing is kept.
        await #expect(throws: Rex.closed) { try await outbox.submit(RexHeldSend(agent: Self.agent(Self.ready), message: "late")) }
        #expect(outbox.sends.isEmpty && told.news.last == "ended gone")
    }

    @Test @MainActor func sendsToOneAgentGoOldestFirstOneATurn() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let told = Told()
        let outbox = Self.outbox(rex, told)
        let agent = Self.agent(Self.ready)

        try Self.set(Self.ready, "working", at: "1", in: folder)
        try await outbox.submit(RexHeldSend(agent: agent, message: "first"))
        try await outbox.submit(RexHeldSend(agent: agent, message: "second"))
        // The second waits behind the first without its agent being read.
        #expect(outbox.sends.map(\.waitingFor) == [.work, .turn])
        #expect(try Self.steps(try calls()) == ["program_status"])

        try Self.set(Self.ready, "done", at: "2", in: folder)
        await Self.tick(outbox)
        #expect(try Self.typed(try calls()) == [#"input paste "first""#, #"input key "enter""#])
        // Right after its Return the agent still reads done, stamped as before: the second waits its turn.
        await Self.tick(outbox)
        #expect(outbox.sends.map(\.message) == ["second"] && outbox.sends.first?.waitingFor == .turn)
        // It takes the first, and is done with it.
        try Self.set(Self.ready, "working", at: "3", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.first?.waitingFor == .work)
        try Self.set(Self.ready, "done", at: "4", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.isEmpty)
        #expect(try Self.typed(try calls()) == [
            #"input paste "first""#, #"input key "enter""#, #"input paste "second""#, #"input key "enter""#,
        ])

        // A turn too short to be read at work still leaves a new stamp: the next goes after it.
        try await outbox.submit(RexHeldSend(agent: agent, message: "third"))
        #expect(outbox.sends.map(\.waitingFor) == [.turn])
        try Self.set(Self.ready, "done", at: "5", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.isEmpty && told.news.last == "sent(returnPressed: true) third")

        // An agent that never reports a change after a Return counts as done with its turn after the fallback.
        let quiet = Self.outbox(rex, told, turnFallback: .milliseconds(300))
        try await quiet.submit(RexHeldSend(agent: agent, message: "fourth"))
        try await quiet.submit(RexHeldSend(agent: agent, message: "fifth"))
        await Self.tick(quiet)
        #expect(quiet.sends.map(\.waitingFor) == [.turn])
        try await Task.sleep(for: .milliseconds(350))
        await Self.tick(quiet)
        #expect(quiet.sends.isEmpty && told.news.last == "sent(returnPressed: true) fifth")
    }

    @Test @MainActor func aWaitingSendCanBeTakenBackChangedOrSentNow() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let told = Told()
        let outbox = Self.outbox(rex, told)
        let agent = Self.agent(Self.ready)

        try Self.set(Self.ready, "working", at: "1", in: folder)
        for message in ["first", "second", "third"] { try await outbox.submit(RexHeldSend(agent: agent, message: message)) }
        let ids = outbox.sends.map(\.id)
        try #require(ids.count == 3)
        outbox.takeBack(ids[0])
        outbox.changeMessage(of: ids[1], to: "second, changed")
        // Send Now goes as Send did before: into the agent at work, Return pressed where its prompt is empty.
        try await outbox.sendNow(ids[2])
        #expect(outbox.sends.map(\.message) == ["second, changed"])
        // A send of text alone can't be emptied: it would press Return on nothing.
        outbox.changeMessage(of: ids[1], to: " \n")
        #expect(outbox.sends.map(\.message) == ["second, changed"])
        #expect(try Self.typed(try calls()) == [#"input paste "third""#, #"input key "enter""#])
        // The changed one goes once the agent is done with what Send Now gave it; the one taken back never does.
        try Self.set(Self.ready, "done", at: "2", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.isEmpty)
        #expect(try Self.typed(try calls()) == [
            #"input paste "third""#, #"input key "enter""#, #"input paste "second, changed""#, #"input key "enter""#,
        ])
        #expect(told.news.filter { $0.hasPrefix("sent") } == [
            "sent(returnPressed: true) third", "sent(returnPressed: true) second, changed",
        ])

        // One whose message is being changed on its card waits for the change, and the agent's later ones with it.
        try Self.set(Self.ready, "working", at: "3", in: folder)
        for message in ["fourth", "fifth"] { try await outbox.submit(RexHeldSend(agent: agent, message: message)) }
        let changing = try #require(outbox.sends.first?.id)
        outbox.editing.insert(changing)
        try Self.set(Self.ready, "done", at: "4", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.map(\.message) == ["fourth", "fifth"])
        #expect(try Self.typed(try calls()).count == 4)
        outbox.changeMessage(of: changing, to: "fourth, changed")
        outbox.editing.remove(changing)
        await Self.tick(outbox)
        #expect(outbox.sends.map(\.message) == ["fifth"])
        #expect(try Self.typed(try calls()).suffix(2) == [#"input paste "fourth, changed""#, #"input key "enter""#])

        // A send is kept as it is: pictures, an Agent Prompt, the message, and what it waits for.
        let kept = [
            RexHeldSend(agent: Self.agent(Self.ready, host: "mini"), pictures: [URL(fileURLWithPath: "/tmp/a b.png")],
                        message: "two\nlines", waitingFor: .failed("Grok took 10 of the 12 pictures.")),
            RexHeldSend(agent: agent, prompt: URL(fileURLWithPath: "/tmp/p_agent-prompt", isDirectory: true), message: "",
                        waitingFor: .draft),
        ]
        #expect(try JSONDecoder().decode([RexHeldSend].self, from: try JSONEncoder().encode(kept)) == kept)
    }

    @Test @MainActor func onAnOlderRexASendWaitsForIdleAndTheOwnersReturn() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let told = Told()
        let outbox = Self.outbox(rex, told, turnFallback: .milliseconds(100))
        let agent = Self.agent(Self.old, host: "mini")

        // Rex 1.0.1 can't read the prompt: an idle agent gets the send typed, with Return left to the owner.
        try Self.set(Self.old, "idle", at: "1", in: folder)
        try await outbox.submit(RexHeldSend(agent: agent, message: "first"))
        #expect(told.news == ["sent(returnPressed: false) first"])
        // The next waits until the owner sends that one, however long it takes them.
        try await outbox.submit(RexHeldSend(agent: agent, message: "second"))
        try await Task.sleep(for: .milliseconds(150))
        await Self.tick(outbox)
        #expect(outbox.sends.map(\.waitingFor) == [.turn])
        try Self.set(Self.old, "working", at: "2", in: folder)
        await Self.tick(outbox)
        try Self.set(Self.old, "idle", at: "3", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.isEmpty && told.news.last == "sent(returnPressed: false) second")
        // Each typed, after an `input` that Rex refused.
        #expect(try Self.typed(try calls()).filter { $0.hasPrefix("write") } == [
            #"write "\u{1B}[200~first\u{1B}[201~""#, #"write "\u{1B}[200~second\u{1B}[201~""#,
        ])
    }

    @Test @MainActor func aSendGoesOnlyToTheAgentItWasSentTo() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let told = Told()
        let outbox = Self.outbox(rex, told)
        try Self.set(Self.ready, "working", at: "1", in: folder)
        try await outbox.submit(RexHeldSend(agent: Self.agent(Self.ready), message: "for Claude"))

        // Claude Code quits and Codex starts in its pane: the send isn't Codex's, now or with Send Now.
        try Self.set(Self.ready, "idle", at: "2", app: "codex", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.map(\.waitingFor) == [.agent])
        #expect(RexWait.agent.reason(for: Self.agent(Self.ready)) == "Claude Code isn’t running in its pane.")
        let held = try #require(outbox.sends.first)
        await #expect(throws: Rex.Failure("Claude Code isn’t running in that pane anymore.")) { try await outbox.sendNow(held.id) }
        #expect(try Self.typed(try calls()) == [])
        // Claude Code back in it, done: the send goes.
        try Self.set(Self.ready, "done", at: "3", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.isEmpty && told.news.last == "sent(returnPressed: true) for Claude")
    }

    @Test @MainActor func aSendWhoseFileIsGoneEndsItsWaitUnsent() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let told = Told()
        let agent = Self.agent(Self.ready)
        let picture = folder.appendingPathComponent("shot.png")
        try Data().write(to: picture)
        let prompt = folder.appendingPathComponent("Login fails_906A6C_agent-prompt", isDirectory: true)
        try FileManager.default.createDirectory(at: prompt, withIntermediateDirectories: true)
        try Data().write(to: prompt.appendingPathComponent("prompt.md"))

        // A recording moved to the Trash takes its Agent Prompt along; the agent would get a path to nothing.
        for (send, file, reason) in [
            (RexHeldSend(agent: agent, pictures: [picture], message: "look"), picture, "Its picture is gone."),
            (RexHeldSend(agent: agent, prompt: prompt, message: "read"), prompt, "Its Agent Prompt is gone."),
        ] {
            let outbox = Self.outbox(rex, told)
            try Self.set(Self.ready, "working", at: "1", in: folder)
            try await outbox.submit(send)
            try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("trashed " + file.lastPathComponent))
            try Self.set(Self.ready, "done", at: "2", in: folder)
            await Self.tick(outbox)
            #expect(outbox.sends.map(\.waitingFor) == [.failed(reason)])
            #expect(told.news.last == "ended \(send.message)")
        }
        #expect(try Self.typed(try calls()) == [])
    }

    @Test @MainActor func twoSendsStartedTogetherKeepTheirOrder() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let outbox = Self.outbox(rex, Told())
        let agent = Self.agent(Self.ready)
        try Self.set(Self.ready, "working", at: "1", in: folder)

        // The first's read of its agent takes a second, as on a Mac far away; the second is sent meanwhile.
        try Data().write(to: folder.appendingPathComponent("slow-000000000014"))
        async let first: Void = outbox.submit(RexHeldSend(agent: agent, message: "first"))
        try await Task.sleep(for: .milliseconds(300))
        try await outbox.submit(RexHeldSend(agent: agent, message: "second"))
        try await first
        #expect(outbox.sends.map(\.message) == ["first", "second"])
        try Self.set(Self.ready, "done", at: "2", in: folder)
        await Self.tick(outbox)
        #expect(try Self.typed(try calls()) == [#"input paste "first""#, #"input key "enter""#])
    }

    @Test @MainActor func aReturnLeftToTheOwnerIsWaitedForAcrossAQuit() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appendingPathComponent("Rex Outbox", isDirectory: true)
        let agent = Self.agent(Self.old, host: "mini")
        let writes = { try Self.typed(try calls()).filter { $0.hasPrefix("write") } }

        // Rex 1.0.1: the first is typed with Return left to the owner, and the second waits for that.
        try Self.set(Self.old, "idle", at: "1", in: folder)
        let before = Self.outbox(rex, Told(), kept: kept)
        try await before.submit(RexHeldSend(agent: agent, message: "first"))
        try await before.submit(RexHeldSend(agent: agent, message: "second"))
        #expect(before.sends.map(\.waitingFor) == [.turn])

        // Sukusho quits before the owner presses Return in Rex, and opens again: the second still waits.
        let after = Self.outbox(rex, Told(), kept: kept)
        await Self.tick(after)
        #expect(after.sends.map(\.waitingFor) == [.turn])
        #expect(try writes() == [#"write "\u{1B}[200~first\u{1B}[201~""#])
        // The owner sends the first; the second goes after that turn.
        try Self.set(Self.old, "working", at: "2", in: folder)
        await Self.tick(after)
        try Self.set(Self.old, "idle", at: "3", in: folder)
        await Self.tick(after)
        #expect(after.sends.isEmpty)
        #expect(try writes() == [#"write "\u{1B}[200~first\u{1B}[201~""#, #"write "\u{1B}[200~second\u{1B}[201~""#])
    }

    @Test @MainActor func aSendTakenBackWhileItsPictureIsCopiedNeverGoesIn() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let told = Told()
        let outbox = Self.outbox(rex, told)
        let agent = Self.agent(Self.ready, host: "mini")
        let picture = folder.appendingPathComponent("shot.png")
        try Data("PNG".utf8).write(to: picture)
        try Self.set(Self.ready, "working", at: "1", in: folder)
        for message in ["first", "second"] {
            try await outbox.submit(RexHeldSend(agent: agent, pictures: [picture], message: message))
        }
        let ids = outbox.sends.map(\.id)
        try #require(ids.count == 2)

        // Taken back while its picture is copied to the mini: nothing goes into the prompt.
        try Self.set(Self.ready, "done", at: "2", in: folder)
        try Data().write(to: folder.appendingPathComponent("slow-cp"))
        var tasks = outbox.tick()
        try await Self.reached("cp", in: folder)
        outbox.takeBack(ids[0])
        for task in tasks { await task.value }
        #expect(outbox.sends.map(\.message) == ["second"])
        #expect(try Self.typed(try calls()) == [])
        #expect(told.news.filter { $0.hasPrefix("sent") } == [])

        // Once its paste has started it can't be taken back: it goes whole.
        try Data().write(to: folder.appendingPathComponent("slow-cp"))
        tasks = outbox.tick()
        try await Self.reached("cp", in: folder)
        // The copy takes a second; the first call to the pane after it, the paste's, another.
        try Data().write(to: folder.appendingPathComponent("slow-000000000014"))
        try await Self.reached("000000000014", in: folder)
        #expect(outbox.goingIn == [ids[1]])
        outbox.takeBack(ids[1])
        #expect(outbox.sends.map(\.id) == [ids[1]])
        for task in tasks { await task.value }
        #expect(outbox.sends.isEmpty && outbox.goingIn.isEmpty)
        #expect(told.news.filter { $0.hasPrefix("sent") } == ["sent(returnPressed: true) second"])
    }

    @Test @MainActor func waitingSendsAndTheirPicturesAreKeptAcrossAQuit() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appendingPathComponent("Rex Outbox", isDirectory: true)
        let picture = folder.appendingPathComponent("snapshot/shot.png")
        try FileManager.default.createDirectory(at: picture.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("PNG".utf8).write(to: picture)
        let prompt = folder.appendingPathComponent("Login fails_agent-prompt", isDirectory: true)
        try FileManager.default.createDirectory(at: prompt, withIntermediateDirectories: true)
        try Data().write(to: prompt.appendingPathComponent("prompt.md"))
        try Self.set(Self.ready, "working", at: "1", in: folder)

        let before = Self.outbox(rex, Told(), kept: kept)
        try await before.submit(RexHeldSend(agent: Self.agent(Self.ready), pictures: [picture], message: "look"))
        try await before.submit(RexHeldSend(agent: Self.agent(Self.ready), prompt: prompt, message: "read"))
        let picked = try #require(before.sends.first)
        // Written down, the picture copied beside it; an Agent Prompt keeps only its folder's path.
        #expect(Self.contents(of: kept) == [picked.id.uuidString, "\(picked.id.uuidString)/1-shot.png", "sends.json"])

        // Sukusho quits; macOS clears the temporary picture; Sukusho opens again, and the sends are back.
        try FileManager.default.removeItem(at: picture.deletingLastPathComponent())
        let told = Told()
        let after = Self.outbox(rex, told, kept: kept)
        #expect(after.sends == before.sends)
        // Its agent done, the picture goes from where it was, back from its copy, and the copies go.
        try Self.set(Self.ready, "done", at: "2", in: folder)
        await Self.tick(after)
        #expect(told.news == ["sent(returnPressed: true) look"])
        #expect(try Self.typed(try calls()).first == #"input paste "\#(picture.path)""#)
        #expect(try Data(contentsOf: picture) == Data("PNG".utf8))
        // The agent's turn is written down beside the sends: the next waits for it after a quit too.
        #expect(Self.contents(of: kept) == ["sends.json", "turns.json"])
        #expect(Self.outbox(rex, Told(), kept: kept).sends.map(\.message) == ["read"])
    }

    @Test @MainActor func aSendTakenBackOrSentNowLeavesNothingKept() async throws {
        let (rex, _, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appendingPathComponent("Rex Outbox", isDirectory: true)
        let picture = folder.appendingPathComponent("shot.png")
        try Data("PNG".utf8).write(to: picture)
        try Self.set(Self.ready, "working", at: "1", in: folder)
        let outbox = Self.outbox(rex, Told(), kept: kept)
        try await outbox.submit(RexHeldSend(agent: Self.agent(Self.ready), pictures: [picture], message: "back"))
        try await outbox.submit(RexHeldSend(agent: Self.agent(Self.ready), pictures: [picture], message: "now"))
        #expect(Self.contents(of: kept).count == 5)

        let ids = outbox.sends.map(\.id)
        outbox.takeBack(try #require(ids.first))
        #expect(Self.contents(of: kept) == [ids[1].uuidString, "\(ids[1].uuidString)/1-shot.png", "sends.json"])
        try await outbox.sendNow(ids[1])
        #expect(Self.contents(of: kept) == ["sends.json", "turns.json"])
        #expect(Self.outbox(rex, Told(), kept: kept).sends.isEmpty)
        // The picture itself stays where the agent was told it is.
        #expect(FileManager.default.fileExists(atPath: picture.path))
    }

    @Test @MainActor func anAgentWaitingForAnAnswerOrStoppedWithAnErrorCanBePicked() {
        let agents = ["idle", "working", "blocked", "error", "done"].enumerated().map { index, state in
            Self.agent("block:01a00000-0000-7000-8000-0000000001\(index)0", state: state)
        }
        let list = RexAgentList(rex: { nil }, hosts: [.init(agents: agents)])
        #expect(agents.map { list.agent($0.id)?.state } == ["idle", "working", "blocked", "error", "done"])
        #expect(list.agent("block:01a00000-0000-7000-8000-000000000999") == nil)
    }

    @Test @MainActor func sendNowGoesIntoAnAgentStoppedWithAnErrorButNotOneThatAsks() async throws {
        let (rex, calls, folder) = try Self.standIn()
        defer { try? FileManager.default.removeItem(at: folder) }
        let outbox = Self.outbox(rex, Told())
        try Self.set(Self.ready, "blocked", at: "1", in: folder)
        try await outbox.submit(RexHeldSend(agent: Self.agent(Self.ready), message: "after"))
        let held = try #require(outbox.sends.first)
        #expect(held.waitingFor == .answer)
        // The card's reason, which also says why Send Now is off (the owner's words).
        #expect(held.waitingFor.reason(for: held.agent) == "Answer its question in Rex first.")

        // Return would answer its question.
        await #expect(throws: Rex.Failure("It’s waiting for your answer in Rex.")) { try await outbox.sendNow(held.id) }
        #expect(try Self.typed(try calls()) == [])
        // Stopped with an error, it waits as well, and Send Now puts it in.
        try Self.set(Self.ready, "error", at: "2", in: folder)
        await Self.tick(outbox)
        #expect(outbox.sends.map(\.waitingFor) == [.error])
        try await outbox.sendNow(held.id)
        #expect(outbox.sends.isEmpty)
        #expect(try Self.typed(try calls()) == [#"input paste "after""#, #"input key "enter""#])
    }

    @Test func anAgentWaitingOnAnAnswerSaysSoInSentenceCase() {
        let agent = { (state: String) in RexAgent(host: nil, session: "s", block: "b", title: "", app: "codex", state: state) }
        #expect(agent("blocked").stateName == "Waiting for you")
        #expect(agent("working").stateName == "Working")
    }

    /// The list opens under what was clicked, as a popover did, and stays on the screen at its edges (sd-b5n1).
    @Test func theAgentListOpensUnderItsAnchorAndStaysOnScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 875), size = CGSize(width: 340, height: 300)
        // Centered under a button in the middle of the screen, 4 pt below it.
        #expect(CommandPalettePanel.place(size: size, under: NSRect(x: 700, y: 600, width: 40, height: 30), visible: screen)
            == NSRect(x: 550, y: 296, width: 340, height: 300))
        // A card at the right edge: moved in, 8 pt from the edge.
        #expect(CommandPalettePanel.place(size: size, under: NSRect(x: 1400, y: 600, width: 40, height: 30), visible: screen).maxX == 1432)
        // A card near the bottom: over it, where there's room.
        #expect(CommandPalettePanel.place(size: size, under: NSRect(x: 700, y: 100, width: 40, height: 30), visible: screen).minY == 134)
        // Taller than the screen: its top, with the title, stays on it.
        #expect(CommandPalettePanel.place(size: CGSize(width: 340, height: 900), under: NSRect(x: 700, y: 400, width: 40, height: 30),
                                          visible: screen).maxY == 867)
    }
}
