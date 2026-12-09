import Foundation

/// An agent in a Rex pane: a program that reports its status to Rex, such as Claude Code, Codex or Grok.
nonisolated struct RexAgent: Sendable, Equatable, Identifiable {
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

    var id: String { "\(host ?? "")/\(block)" }
}

/// Rex's command-line tool: lists the agents in Rex's panes, here and on the hosts Rex knows, and puts a
/// file's path or a line of text into one's prompt. Nothing is submitted: no Return follows the paste.
nonisolated struct Rex: Sendable {
    let command: URL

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

    /// Rex replaces a paste's control characters with spaces, so `text` can't press a key.
    static func paste(_ text: String, to agent: RexAgent) throws -> [String] {
        let input = String(decoding: try JSONEncoder().encode(["parts": [["paste": text]]]), as: UTF8.self)
        return try call("input", input, host: agent.host, session: agent.session, block: agent.block)
    }

    /// The same paste for a Rex without the `input` call (1.0.1): typed between the markers a terminal puts
    /// around a paste, the control characters replaced here, so the text can't press a key or end the paste.
    static func typedPaste(_ text: String, to agent: RexAgent) throws -> [String] {
        let safe = String(String.UnicodeScalarView(text.unicodeScalars.map {
            $0.properties.generalCategory == .control ? " " : $0
        }))
        let input = String(decoding: try JSONEncoder().encode(["data": "\u{1B}[200~\(safe)\u{1B}[201~"]), as: UTF8.self)
        return try call("write", input, host: agent.host, session: agent.session, block: agent.block)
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
        }
        let blocks: [Block]
    }

    private nonisolated struct Status: Decodable {
        nonisolated struct Record: Decodable {
            let id: String?
            let state: String
            let app: String?
        }
        let records: [Record]
    }

    private nonisolated struct Title: Decodable { let title: String }

    static func hostLabels(_ json: Data) throws -> [String] {
        try JSONDecoder().decode(Hosts.self, from: json).hosts.map(\.host.label).filter { !$0.isEmpty }
    }

    static func sessionIDs(_ json: Data) throws -> [String] {
        try JSONDecoder().decode(Sessions.self, from: json).sessions.map(\.session_id).filter { !$0.isEmpty }
    }

    static func terminalBlockIDs(_ json: Data) throws -> [String] {
        try JSONDecoder().decode(Blocks.self, from: json).blocks
            .filter { $0.flavor.hasPrefix("com.superlogical.terminal") && !$0.block_id.isEmpty }.map(\.block_id)
    }

    /// The pane's agent and what it is doing, nil for a pane without one. The root record is the agent's;
    /// those with an ID are its background tasks.
    static func agentStatus(_ json: Data) throws -> (app: String, state: String)? {
        guard let root = try JSONDecoder().decode(Status.self, from: json).records.first(where: { $0.id == nil }),
              let app = root.app, !app.isEmpty else { return nil }
        // Rex: "Treat a value you don't know as 'idle'."
        return (app, ["working", "done", "blocked", "error"].contains(root.state) ? root.state : "idle")
    }

    static func title(_ json: Data) throws -> String {
        try JSONDecoder().decode(Title.self, from: json).title
    }

    // MARK: - Running

    func hosts() async throws -> [String] {
        try Self.hostLabels(try await run(Self.arguments(host: nil, ["hosts", "--json"])))
    }

    /// The agents in every session of one host, or of this Mac for nil, in Rex's order.
    func agents(on host: String?) async throws -> [RexAgent] {
        var agents: [RexAgent] = []
        for session in try Self.sessionIDs(try await run(Self.arguments(host: host, ["ls", "--json"]))) {
            let blocks = try Self.terminalBlockIDs(
                try await run(Self.arguments(host: host, ["block", "ls", "-s", session, "--json"])))
            // One call per pane and a second for an agent's title, all panes at once.
            agents += await withTaskGroup(of: (Int, RexAgent?).self) { group in
                for (index, block) in blocks.enumerated() {
                    group.addTask { (index, try? await agent(host: host, session: session, block: block)) }
                }
                var found: [(Int, RexAgent)] = []
                for await (index, agent) in group { if let agent { found.append((index, agent)) } }
                return found.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
        return agents
    }

    /// Nil for a pane without an agent; a pane closed since it was listed throws, and is left out.
    private func agent(host: String?, session: String, block: String) async throws -> RexAgent? {
        guard let status = try Self.agentStatus(
            try await run(Self.call("program_status", host: host, session: session, block: block))) else { return nil }
        let title = try Self.title(try await run(Self.call("title", host: host, session: session, block: block)))
        return RexAgent(host: host, session: session, block: block, title: title, app: status.app, state: status.state)
    }

    /// Where the agent can read `file`: where it is for an agent on this Mac, a copy under `/tmp` on another.
    func place(_ file: URL, for agent: RexAgent) async throws -> String {
        guard let host = agent.host else { return file.path }
        let destination = Self.destination(for: file)
        let isFolder = (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        _ = try await run(Self.copy(file, isFolder: isFolder, to: destination, host: host, session: agent.session))
        return destination
    }

    func paste(_ text: String, to agent: RexAgent) async throws {
        do {
            _ = try await run(Self.paste(text, to: agent))
        } catch let failure as Failure where failure.message.contains("has no method") {
            _ = try await run(Self.typedPaste(text, to: agent))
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
        if line.contains("not found") { return Failure("That pane is closed.") }
        if line.contains("connecting to Rex server") { return Failure("Rex didn't answer.") }
        if line.isEmpty { return Failure("Rex stopped with status \(status).") }
        return Failure(line.hasPrefix("Error: ") ? String(line.dropFirst(7)) : line)
    }
}
