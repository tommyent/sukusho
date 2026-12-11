import Foundation
import Observation

/// An agent in a Rex pane: a program that reports its status to Rex, such as Claude Code, Codex or Grok.
nonisolated struct RexAgent: Sendable, Equatable, Identifiable, Codable {
    /// The host's label, as `rex -S` takes it; nil on this Mac.
    var host: String?
    var session: String
    var block: String
    /// The pane's title, as of the last refresh: agents change it as they work.
    var title: String
    /// The program's own name for itself, such as "claude-code".
    var app: String
    /// "idle", "working", "done", "blocked" or "error".
    var state: String
    /// The folder the agent works in, as `process` reports it.
    var folder = ""
    /// The pane's custom label in Rex (`block ls`), empty for the default `"shell"`.
    var label = ""
    /// The status message reported alongside `program_status` (Antigravity puts its conversation title here).
    var statusTitle = ""
    /// The executable name reported by `program_status.owner.name` (e.g. `"agy"`), so a terminal title
    /// that only echoes the binary name is not mistaken for a pane title.
    var ownerName = ""

    var id: String { "\(host ?? "")/\(block)" }

    /// The pane's title without the spinner frame Codex starts it with (U+2800 to U+28FF), which is stale as soon
    /// as it is listed. Nil when the title is empty or only echoes the agent's name or executable (`"agy"`).
    var ownTitle: String? {
        let cleaned = String(title.drop { $0 == " " || ("\u{2800}"..."\u{28FF}" as ClosedRange<Character>).contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        var generic: Set<String> = [appName.lowercased(), app.lowercased()]
        if !ownerName.isEmpty { generic.insert(ownerName.lowercased()) }
        if app == "antigravity" { generic.insert("agy") }
        return generic.contains(cleaned.lowercased()) ? nil : cleaned
    }

    /// The pane's Rex block label when someone named it (ignoring Rex's default `"shell"`).
    var customLabel: String? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.lowercased() == "shell" ? nil : trimmed
    }

    /// Conversation title carried in `program_status.msg` (Antigravity reports its conversation title there while
    /// leaving the shell title as `"agy"`).
    private var agentStatusTitle: String? {
        guard app == "antigravity" else { return nil }
        let trimmed = statusTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A short, recognizable label for `folder`. Generic leaf folders such as `app` or `src` keep their parent
    /// (`sukusho/app`) so two projects' `app` folders don't look alike.
    var folderName: String? {
        let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        let leaf = url.lastPathComponent
        guard !leaf.isEmpty, leaf != "/" else { return nil }
        let genericLeaves: Set<String> = ["app", "src", "web", "client", "server", "api", "ios", "mac", "macos", "packages", "docs"]
        if genericLeaves.contains(leaf.lowercased()) {
            let parent = url.deletingLastPathComponent().lastPathComponent
            let genericParents: Set<String> = ["", "/", "users", "volumes", "projects", "work", "dev", "code", "tmp"]
            if !genericParents.contains(parent.lowercased()) {
                return "\(parent)/\(leaf)"
            }
        }
        return leaf
    }

    /// What a person calls it: its pane's title, else Antigravity's status title, else a custom Rex block label,
    /// else the folder it works in, else the agent's name.
    var name: String {
        ownTitle ?? agentStatusTitle ?? customLabel ?? folderName ?? appName
    }

    /// Secondary line in the Send to Rex picker: agent name, folder when not already the primary name, and state.
    var pickerSubtitle: String {
        var parts = [appName]
        if let folderName, folderName.lowercased() != name.lowercased() {
            parts.append(folderName)
        }
        parts.append(stateName)
        return parts.joined(separator: " · ")
    }

    /// The agent's name for a person; one Sukusho doesn't know keeps its own.
    var appName: String {
        ["claude-code": "Claude Code", "codex": "Codex", "grok": "Grok", "antigravity": "Antigravity"][app] ?? app
    }

    var stateName: String {
        state == "blocked" ? "Waiting for you" : state.capitalized
    }

    /// Where it runs, for a sentence: "this Mac" or the host's label.
    var place: String { host ?? "this Mac" }

    /// Why nothing can be sent to it at once, nil when it can: Return in a pane that waits for an answer gives
    /// that answer, to a permission prompt as much as to a question. One stopped with an error takes it (the owner,
    /// 2026-12-09).
    var refusal: String? {
        state == "blocked" ? "It’s waiting for your answer in Rex." : nil
    }

    private enum CodingKeys: String, CodingKey {
        case host, session, block, title, app, state, folder, label, statusTitle, ownerName
    }
}

extension RexAgent {
    /// Decodes waiting sends saved by older Sukusho versions that predated `label`, `statusTitle` and `ownerName`.
    nonisolated init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        host = try values.decodeIfPresent(String.self, forKey: .host)
        session = try values.decode(String.self, forKey: .session)
        block = try values.decode(String.self, forKey: .block)
        title = try values.decode(String.self, forKey: .title)
        app = try values.decode(String.self, forKey: .app)
        state = try values.decode(String.self, forKey: .state)
        folder = try values.decodeIfPresent(String.self, forKey: .folder) ?? ""
        label = try values.decodeIfPresent(String.self, forKey: .label) ?? ""
        statusTitle = try values.decodeIfPresent(String.self, forKey: .statusTitle) ?? ""
        ownerName = try values.decodeIfPresent(String.self, forKey: .ownerName) ?? ""
    }
}

/// The agents Rex last listed, kept between openings so the list is there at once.
@MainActor @Observable final class RexAgentList {
    static let shared = RexAgentList()

    nonisolated struct Host: Sendable, Equatable, Identifiable {
        /// Nil for this Mac.
        var label: String?
        var agents: [RexAgent] = []
        /// Why this host's agents couldn't be listed.
        var failure: String?

        var id: String { label ?? "" }
        var name: String { label ?? "This Mac" }
    }

    /// What the list stacks, with the height each is drawn at.
    nonisolated enum Row: Equatable {
        case heading, failure, agent

        var height: CGFloat {
            switch self {
            case .heading: 24
            case .failure: 34
            case .agent: 42
            }
        }
    }

    private(set) var hosts: [Host]
    private(set) var isRefreshing = false
    @ObservationIgnored private let rex: () -> Rex?

    /// The hosts with something to show: agents, or why there are none.
    var shownHosts: [Host] { hosts.filter { !$0.agents.isEmpty || $0.failure != nil } }

    var rows: [Row] {
        shownHosts.flatMap { [.heading] + ($0.failure == nil ? [] : [.failure]) + $0.agents.map { _ in .agent } }
    }

    /// How tall the list is drawn: all of it when that fits `limit`, else down to the middle of the last agent
    /// that reaches, so a heading is never cut in half and the half agent shows that the list scrolls.
    nonisolated static func shownHeight(of rows: [Row], limit: CGFloat) -> CGFloat {
        var top: CGFloat = 0, cut = limit
        for row in rows {
            if row == .agent, top + row.height / 2 <= limit { cut = top + row.height / 2 }
            top += row.height
        }
        return top <= limit ? top : cut
    }

    /// The agent with that ID as Rex last listed it, whatever it's doing: a send to one that isn't ready waits
    /// until it is. Nil once its pane closed.
    func agent(_ id: RexAgent.ID?) -> RexAgent? {
        hosts.flatMap(\.agents).first { $0.id == id }
    }

    /// The app's list asks the installed Rex and starts empty; a test or a drawing gives its own.
    init(rex: @escaping () -> Rex? = { .installed }, hosts: [Host] = []) {
        self.rex = rex
        self.hosts = hosts
    }

    /// Asks Rex again. Each host answers for itself, so a slow one doesn't hold the others back, and one that
    /// doesn't answer loses the agents it had.
    func refresh() async {
        guard let rex = rex(), !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let labels: [String?] = [nil] + ((try? await rex.hosts()) ?? hosts.compactMap(\.label))
        hosts = labels.map { label in hosts.first { $0.label == label } ?? Host(label: label) }
        await withTaskGroup(of: Host.self) { group in
            for label in labels {
                group.addTask {
                    do { return Host(label: label, agents: try await rex.agents(on: label)) }
                    catch { return Host(label: label, failure: error.localizedDescription) }
                }
            }
            for await host in group {
                if let index = hosts.firstIndex(where: { $0.label == host.label }) { hosts[index] = host }
            }
        }
    }
}

/// Rex's command-line tool: lists the agents in Rex's panes, here and on the hosts Rex knows, and sends one a
/// picture and a message as if they were pasted into its prompt and Return pressed there.
nonisolated struct Rex: Sendable {
    let command: URL
    /// How long a pasted picture gets to show as an attachment before the message follows it anyway.
    var pictureWait: Duration = .seconds(5)

    /// Where Rex installs its command. `/Applications/Rex.app/Contents/MacOS/rex` is the app itself.
    static let installedCommand = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex")

    /// Nil when Rex isn't installed.
    static var installed: Rex? {
        FileManager.default.isExecutableFile(atPath: installedCommand.path) ? Rex(command: installedCommand) : nil
    }

    nonisolated struct Failure: LocalizedError, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// How a call to a closed pane fails.
    static let closed = Failure("That pane is closed.")

    // MARK: - Commands

    /// `rest` for this Mac's server or a host's. Sukusho never starts a Rex server that isn't running.
    static func arguments(host: String?, _ rest: [String]) -> [String] {
        ["--autostart=false"] + (host.map { ["-S", $0] } ?? []) + rest
    }

    /// A method of one pane. Without a session and a pane Rex falls back to another pane, so there is no call.
    static func call(_ method: String, _ input: String? = nil, host: String?, session: String, block: String) throws -> [String] {
        guard !session.isEmpty, !block.isEmpty else { throw Failure("That pane is gone.") }
        return arguments(host: host, ["block", "call", "-s", session, "-b", block, method] + (input.map { [$0] } ?? []))
    }

    private static func call(_ method: String, _ input: some Encodable, to agent: RexAgent) throws -> [String] {
        try call(method, String(decoding: try JSONEncoder().encode(input), as: UTF8.self),
                 host: agent.host, session: agent.session, block: agent.block)
    }

    /// One part of input: a paste, whose control characters Rex replaces with spaces so that the text can't
    /// press a key, or a key.
    static func input(_ part: [String: String], to agent: RexAgent) throws -> [String] {
        try call("input", ["parts": [part]], to: agent)
    }

    /// For a Rex without the `input` call (1.0.1): the same, typed.
    static func write(_ data: String, to agent: RexAgent) throws -> [String] {
        try call("write", ["data": data], to: agent)
    }

    /// A paste as a terminal types one, between its two markers, the control characters replaced here as Rex's
    /// own paste replaces them: one left in could press a key or end the paste early.
    /// shortcut: a new line in the message becomes a space on a Rex without `input`, until that Rex is updated.
    static func typedPaste(_ text: String) -> String {
        let safe = String(String.UnicodeScalarView(text.unicodeScalars.map {
            $0.properties.generalCategory == .control ? " " : $0
        }))
        return "\u{1B}[200~\(safe)\u{1B}[201~"
    }

    /// The text on the pane's screen, without its scrollback where Rex can leave that out.
    static func screen(of agent: RexAgent) throws -> [String] {
        try call("format", #"{"format":"text","trim":true,"area":{"from":{"tag":"active","x":0,"y":0}}}"#,
                 host: agent.host, session: agent.session, block: agent.block)
    }

    /// The screen up to the cursor, or from it on.
    static func screen(of agent: RexAgent, fromCursor: Bool) throws -> [String] {
        try call("format", #"{"format":"text","area":{"\#(fromCursor ? "from" : "to")":"cursor"}}"#,
                 host: agent.host, session: agent.session, block: agent.block)
    }

    /// The cursor's line from the cursor on, with its styles (Rex's "vt" format, as a terminal is sent it).
    static func styledAfterCursor(of agent: RexAgent) throws -> [String] {
        try call("format", #"{"format":"vt","area":{"from":"cursor"}}"#,
                 host: agent.host, session: agent.session, block: agent.block)
    }

    /// Whether the owner's text stands after the cursor, as when they moved back into a draft: a character drawn
    /// plain on the cursor's line, other than a box's edge. An agent's placeholder there is drawn faint (Codex's
    /// "Ask Codex to do anything"), so it doesn't count.
    // shortcut: a placeholder drawn grey but not faint counts as the owner's text, so Return is left to them; read
    // its colour too if an agent draws one that way.
    static func typedAfterCursor(_ json: Data) -> Bool {
        var rest = Substring((try? JSONDecoder().decode(Screen.self, from: json))?.content ?? "").unicodeScalars
        var faint = false
        while let scalar = rest.popFirst(), scalar != "\r", scalar != "\n" {
            guard scalar == "\u{1B}", rest.first == "[" else {
                if !faint, !scalar.properties.isWhitespace, !"│┃".unicodeScalars.contains(scalar) { return true }
                continue
            }
            // A control sequence, ESC [ parameters and a final byte; only a style's (m) matters.
            rest.removeFirst()
            let parameters = rest.prefix { !(0x40...0x7E).contains($0.value) }
            rest.removeFirst(parameters.count)
            guard rest.popFirst() == "m" else { continue }
            var codes = String(parameters).split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }[...]
            while let code = codes.popFirst() {
                switch code {
                case 0, 22: faint = false
                case 2: faint = true
                case 38, 48, 58: codes = codes.dropFirst(codes.first == 5 ? 2 : 4)
                default: break
                }
            }
        }
        return false
    }

    /// Whether a prompt already holds text of the owner's before the cursor. An empty prompt has only the agent's
    /// mark there, in Claude Code, Codex and Grok alike, so in a prompt found by its mark anything else counts
    /// ("???" too); without a mark, only a letter or a digit on the cursor's line, since another agent's prompt
    /// may start with a mark of its own.
    static func holdsDraft(upToCursor json: Data, fromCursor: Data) -> Bool {
        let text = (try? JSONDecoder().decode(Screen.self, from: json))?.content ?? ""
        let found = promptLines(of: text)
        var lines = found ?? [text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? ""]
        // The cursor's own cell: Codex's and Grok's reads end with it, and Codex draws its placeholder's first
        // letter there; Claude Code's read stops before it. Where it's in the read, the read from the cursor
        // starts with it.
        let cell = (try? JSONDecoder().decode(Screen.self, from: fromCursor))?.content.first
        if let last = lines.indices.last, let cell, lines[last].last == cell { lines[last] = lines[last].dropLast() }
        return lines.contains { line in
            line.contains { found == nil ? $0.isLetter || $0.isNumber : !$0.isWhitespace && !"❯›│┃".contains($0) }
        }
    }

    /// The prompt's own lines in a screen read up to the cursor: from the line with the agent's mark (❯ or ›,
    /// after a box's edge) down to the cursor's line, where a draft that ends with a new line leaves it. At most
    /// eight, never past a border; nil without a mark there.
    static func promptLines(of text: String) -> [Substring]? {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for start in lines.indices.reversed().prefix(8) {
            let line = lines[start].drop { $0.isWhitespace || "│┃".contains($0) }
            if let first = line.first, "❯›".contains(first) { return Array(lines[start...]) }
            if let first = line.first, "─━╭╰".contains(first) { return nil }
        }
        return nil
    }

    /// The pictures a screen shows as attachments, by their numbers: Claude Code, Codex and Grok each write a
    /// pasted picture as "[Image #n]". `inPrompt` counts only the prompt's own lines, where the screen was read up
    /// to the cursor (its last two without a mark): what stands above changes as the agent pleases, and Grok folds
    /// the message before to its first picture once the prompt holds one.
    static func pictures(onScreen json: Data, inPrompt: Bool = false) -> [Int] {
        let text = (try? JSONDecoder().decode(Screen.self, from: json))?.content ?? ""
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let counted = inPrompt ? (promptLines(of: text) ?? Array(lines.suffix(2))) : lines
        return counted.flatMap { $0.matches(of: #/\[Image #(\d+)\]/#).compactMap { Int($0.1) } }
    }

    /// Whether a screen shows a picture it didn't show before: one more of them, or a higher number where
    /// older ones have scrolled away meanwhile.
    static func showsNewPicture(_ now: [Int], since before: [Int]) -> Bool {
        now.count > before.count || (now.max() ?? 0) > (before.max() ?? 0)
    }

    /// A path as a terminal types a dropped file, a backslash before each character a shell would read: Codex
    /// takes a pasted picture's path with a space in it only in this form, and Claude Code and Grok take it too.
    static func dropped(_ path: String) -> String {
        path.unicodeScalars.reduce(into: "") { text, scalar in
            let plain = !scalar.isASCII || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
                || "/._-+@%:,=".unicodeScalars.contains(scalar)
            if !plain { text += "\\" }
            text.unicodeScalars.append(scalar)
        }
    }

    /// `rex cp` replaces a file of the same name without asking, so each copy gets a name of its own.
    static func destination(for file: URL, id: String = String(UUID().uuidString.prefix(8))) -> String {
        "/tmp/sukusho-\(id)-\(file.lastPathComponent)"
    }

    static func copy(_ file: URL, isFolder: Bool, to destination: String, host: String, session: String) -> [String] {
        arguments(host: host, ["cp", "-s", session] + (isFolder ? ["-r"] : []) + [file.path, ":" + destination])
    }

    // MARK: - Reading Rex's JSON

    private nonisolated struct Hosts: Decodable {
        nonisolated struct Entry: Decodable {
            nonisolated struct Host: Decodable { let label: String }
            let host: Host
        }
        let hosts: [Entry]
    }

    private nonisolated struct Sessions: Decodable {
        nonisolated struct Session: Decodable { let session_id: String }
        let sessions: [Session]
    }

    private nonisolated struct Blocks: Decodable {
        nonisolated struct Block: Decodable {
            let block_id: String
            let flavor: String
            let label: String?
        }
        let blocks: [Block]
    }

    private nonisolated struct Status: Decodable {
        nonisolated struct Owner: Decodable {
            let name: String?
        }
        nonisolated struct Record: Decodable {
            let id: String?
            let state: String
            let app: String?
            let msg: String?
            let updated_at: String?
            let owner: Owner?
        }
        let records: [Record]
    }

    private nonisolated struct Title: Decodable { let title: String }

    private nonisolated struct Processes: Decodable {
        struct Process: Decodable { let cwd: String? }
        let foreground: Process?
        let child: Process?
    }

    private nonisolated struct Screen: Decodable { let content: String }

    static func hostLabels(_ json: Data) throws -> [String] {
        try JSONDecoder().decode(Hosts.self, from: json).hosts.map(\.host.label).filter { !$0.isEmpty }
    }

    static func sessionIDs(_ json: Data) throws -> [String] {
        try JSONDecoder().decode(Sessions.self, from: json).sessions.map(\.session_id).filter { !$0.isEmpty }
    }

    static func terminalBlocks(_ json: Data) throws -> [(id: String, label: String)] {
        try JSONDecoder().decode(Blocks.self, from: json).blocks
            .filter { $0.flavor.hasPrefix("com.superlogical.terminal") && !$0.block_id.isEmpty }
            .map { ($0.block_id, $0.label ?? "") }
    }

    /// The pane's agent, what it is doing and when Rex last saw that change, nil for a pane without one. The root
    /// record is the agent's; those with an ID are its background tasks.
    static func agentStatus(_ json: Data) throws -> (app: String, state: String, updated: String?, msg: String?, ownerName: String?)? {
        guard let root = try JSONDecoder().decode(Status.self, from: json).records.first(where: { $0.id == nil }),
              let app = root.app, !app.isEmpty else { return nil }
        // Rex: "Treat a value you don't know as 'idle'."
        return (
            app,
            ["working", "done", "blocked", "error"].contains(root.state) ? root.state : "idle",
            root.updated_at,
            root.msg,
            root.owner?.name
        )
    }

    static func title(_ json: Data) throws -> String {
        try JSONDecoder().decode(Title.self, from: json).title
    }

    /// Where the program in front in a pane is, as `process` answers; the agent is that program.
    static func folder(_ json: Data) throws -> String {
        let processes = try JSONDecoder().decode(Processes.self, from: json)
        return processes.foreground?.cwd ?? processes.child?.cwd ?? ""
    }

    // MARK: - Running

    func hosts() async throws -> [String] {
        try Self.hostLabels(try await run(Self.arguments(host: nil, ["hosts", "--json"])))
    }

    /// The agents in every session of one host, or of this Mac for nil, in Rex's order.
    func agents(on host: String?) async throws -> [RexAgent] {
        var agents: [RexAgent] = []
        for session in try Self.sessionIDs(try await run(Self.arguments(host: host, ["ls", "--json"]))) {
            let blocks = try Self.terminalBlocks(
                try await run(Self.arguments(host: host, ["block", "ls", "-s", session, "--json"])))
            // One call per pane, then title and process folder in parallel for each agent pane.
            agents += await withTaskGroup(of: (Int, RexAgent?).self) { group in
                for (index, block) in blocks.enumerated() {
                    group.addTask { (index, try? await agent(host: host, session: session, block: block.id, label: block.label)) }
                }
                var found: [(Int, RexAgent)] = []
                for await (index, agent) in group { if let agent { found.append((index, agent)) } }
                return found.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
        return agents
    }

    /// Nil for a pane without an agent; a pane closed since it was listed throws, and is left out.
    private func agent(host: String?, session: String, block: String, label: String = "") async throws -> RexAgent? {
        guard let status = try Self.agentStatus(
            try await run(Self.call("program_status", host: host, session: session, block: block))) else { return nil }
        async let titleData = run(Self.call("title", host: host, session: session, block: block))
        async let processData = try? run(Self.call("process", host: host, session: session, block: block))
        let title = try Self.title(try await titleData)
        let folder = (await processData).flatMap { try? Self.folder($0) } ?? ""
        return RexAgent(
            host: host, session: session, block: block, title: title, app: status.app, state: status.state,
            folder: folder, label: label, statusTitle: status.msg ?? "", ownerName: status.ownerName ?? ""
        )
    }

    /// Where the agent can read `file`: where it is for an agent on this Mac, a copy under `/tmp` on another.
    func place(_ file: URL, for agent: RexAgent, hold: Bool = false) async throws -> String {
        guard let host = agent.host else { return file.path }
        // Nothing is copied to a Mac whose agent can't take it now.
        try await check(agent, hold: hold)
        let destination = Self.destination(for: file)
        let isFolder = (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        _ = try await run(Self.copy(file, isFolder: isFolder, to: destination, host: host, session: agent.session))
        return destination
    }

    /// Sends an Agent Prompt's Read line, and a message with it. An agent on another Mac gets a copy of the
    /// prompt's folder first, and the line names that copy.
    @discardableResult
    func send(prompt folder: URL, message: String, to agent: RexAgent, hold: Bool = false) async throws -> Bool {
        try await send(text: Self.promptText(placed: try await place(folder, for: agent, hold: hold), message: message),
                       to: agent, hold: hold)
    }

    /// What goes for an Agent Prompt whose folder the agent reads at `placed`: its Read line, and the message.
    static func promptText(placed: String, message: String) -> String {
        let line = RecordingAgentPromptPlan.readLine(URL(fileURLWithPath: placed))
        return message.isEmpty ? line : line + " " + message
    }

    /// Sends the agent pictures, a message or both, as if pasted into its prompt, and presses Return: true.
    /// False when the prompt already held a draft, which this is added to with Return left to the owner.
    /// `pictures` are where the agent reads the files, as `place` gave them, in the order they are to arrive.
    /// With `hold`, nothing is typed into an agent that isn't idle or done, or after a draft: it throws the
    /// `RexWait` the send waits for. Where the prompt can't be read, Return is still left to the owner.
    @discardableResult
    func send(pictures: [String] = [], text: String, to agent: RexAgent, hold: Bool = false) async throws -> Bool {
        // Read again, right before typing: a pane listed as working may be waiting for an answer by now.
        try await check(agent, hold: hold)
        let (readsPrompt, draft) = await prompt(of: agent)
        if hold, draft { throw RexWait.draft }

        // Each picture is a paste of its own. The agent reads the file when its path is pasted, a 40 MB picture
        // in a second; a path, a message or a Return that arrives sooner goes without it, so each waits for the
        // one before to show.
        var shows = true
        for (index, picture) in pictures.enumerated() {
            // A space first keeps the paths apart where an agent leaves them as text; one that attaches takes it too.
            let path = (index == 0 ? "" : " ") + Self.dropped(picture)
            let before = shows ? await self.pictures(in: agent, prompt: readsPrompt) : []
            try await input(["paste": path], typed: Self.typedPaste(path), to: agent)
            // An agent that didn't show one keeps paths as text, and the rest follow without the wait.
            guard shows else { continue }
            let limit = ContinuousClock.now + pictureWait
            repeat {
                shows = Self.showsNewPicture(await self.pictures(in: agent, prompt: readsPrompt), since: before)
                if !shows { try await Task.sleep(for: .milliseconds(100)) }
            } while !shows && ContinuousClock.now < limit
            // One that showed the pictures before this one has stopped taking them: Grok takes ten a message
            // and drops the rest without a word. So has one whose prompt holds pictures already and takes none
            // of these, as after such a stop.
            if !shows, index > 0 {
                throw Failure("\(agent.appName) took \(index) of the \(pictures.count) pictures; they’re in its prompt. Send or clear that prompt in Rex before sending the rest.")
            }
            if !shows, readsPrompt, !before.isEmpty {
                throw Failure("\(agent.appName)’s prompt holds pictures already and took none of these. Send or clear that prompt in Rex, then try again.")
            }
        }
        if !text.isEmpty {
            let text = pictures.isEmpty ? text : " " + text
            try await input(["paste": text], typed: Self.typedPaste(text), to: agent)
        }
        // Nor is it pressed where the prompt can't be read (Rex 1.0.1), since a draft there can't be told apart.
        guard readsPrompt, !draft else { return false }
        // Return as a keystroke of its own, later, so an agent doesn't read it as the end of the paste. An agent
        // at work may have started asking meanwhile, so its state is read once more.
        try await Task.sleep(for: .milliseconds(300))
        if let refusal = try await refusal(now: agent) { throw Failure("\(refusal) Return wasn’t pressed.") }
        try await input(["key": "enter"], typed: "\r", to: agent)
        return true
    }

    /// The agent's state as Rex reports it now, and when Rex last saw it change; nil when it no longer runs in its
    /// pane: no agent there, or another one, as when Codex is started where Claude Code was.
    func status(of agent: RexAgent) async throws -> (state: String, updated: String?)? {
        guard let status = try Self.agentStatus(try await run(
            Self.call("program_status", host: agent.host, session: agent.session, block: agent.block))),
            status.app == agent.app else { return nil }
        return (status.state, status.updated)
    }

    /// Whether Rex can read the agent's prompt, and whether it holds a draft of the owner's there. Rex 1.0.1
    /// takes no cursor and answers both ways with its whole screen, which tells nothing of the prompt; so does a
    /// screen that can't be read.
    func prompt(of agent: RexAgent) async -> (readable: Bool, draft: Bool) {
        // The prompt as it is, up to the cursor, and from it on.
        let prompt = try? await run(Self.screen(of: agent, fromCursor: false))
        let fromCursor = try? await run(Self.screen(of: agent, fromCursor: true))
        let readable = prompt != nil && fromCursor != nil && fromCursor != prompt
        // Return would send a line the owner left in that prompt along with this, so with one there it stays
        // theirs to press.
        var draft = readable && Self.holdsDraft(upToCursor: prompt ?? Data(), fromCursor: fromCursor ?? Data())
        // So with one after the cursor, in a prompt found by its mark; a read that fails counts as one, so Return
        // goes only into a prompt seen empty.
        if readable, !draft,
           Self.promptLines(of: (try? JSONDecoder().decode(Screen.self, from: prompt ?? Data()))?.content ?? "") != nil {
            draft = (try? await run(Self.styledAfterCursor(of: agent))).map(Self.typedAfterCursor) ?? true
        }
        return (readable, draft)
    }

    /// Reads the agent's state before anything goes to it, and throws why it can't take a send now; with `hold`,
    /// the `RexWait` for any state but idle or done.
    private func check(_ agent: RexAgent, hold: Bool) async throws {
        if hold, let wait = RexWait(state: try await status(of: agent)?.state) { throw wait }
        if !hold, let refusal = try await refusal(now: agent) { throw Failure(refusal) }
    }

    /// Why nothing can be sent to the agent as Rex reports it now, nil when it can take a message.
    private func refusal(now agent: RexAgent) async throws -> String? {
        guard let status = try await status(of: agent) else { return "\(agent.appName) isn’t running in that pane anymore." }
        var now = agent
        now.state = status.state
        return now.refusal
    }

    /// The pictures the agent's prompt shows, or its whole screen where Rex can't tell the prompt.
    private func pictures(in agent: RexAgent, prompt: Bool) async -> [Int] {
        guard let arguments = try? (prompt ? Self.screen(of: agent, fromCursor: false) : Self.screen(of: agent)),
              let screen = try? await run(arguments) else { return [] }
        return Self.pictures(onScreen: screen, inPrompt: prompt)
    }

    private func input(_ part: [String: String], typed: String, to agent: RexAgent) async throws {
        do {
            _ = try await run(Self.input(part, to: agent))
        } catch let failure as Failure where failure.message.contains("has no method") {
            _ = try await run(Self.write(typed, to: agent))
        }
    }

    /// Rex's output; its own words when it fails.
    private func run(_ arguments: [String]) async throws -> Data {
        let command = command
        return try await withCheckedThrowingContinuation { continuation in
            // A thread of its own, since reading the pipes blocks.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try Self.output(of: command, arguments) })
            }
        }
    }

    private static func output(of command: URL, _ arguments: [String]) throws -> Data {
        let process = Process()
        let output = Pipe(), errors = Pipe()
        process.executableURL = command
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() } catch { throw Failure("Rex couldn't be started.") }
        // shortcut: errors are read after the output, which holds for rex's one line of error; read both at
        // once if rex ever says more than a pipe holds (64 KB) before it is done with its output.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw failure(said, status: process.terminationStatus) }
        return data
    }

    /// Why rex stopped: in Sukusho's words for a closed pane and a server that doesn't answer, else rex's first line.
    static func failure(_ said: String, status: Int32) -> Failure {
        let line = said.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if line.contains("not found") { return closed }
        if line.contains("connecting to Rex server") { return Failure("Rex didn't answer.") }
        if line.isEmpty { return Failure("Rex stopped with status \(status).") }
        return Failure(line.hasPrefix("Error: ") ? String(line.dropFirst(7)) : line)
    }
}
