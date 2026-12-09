import Foundation
import Observation

/// What a send to an agent in Rex waits for, or why it stopped waiting.
nonisolated enum RexWait: Error, Codable, Equatable, Sendable {
    /// The agent is at work.
    case work
    /// It waits for the owner's answer in Rex: a question, or a permission.
    case answer
    case error
    /// Its agent doesn't run in its pane now (none does, or another); started there again, it gets it.
    case agent
    /// The owner's text in its prompt.
    case draft
    /// The send before it, to the same agent, still being answered, or still to be sent where its Return was
    /// left to the owner.
    case turn
    /// Rex on the agent's Mac doesn't answer.
    case reach
    /// Its pane is closed: the wait is over, and the send is kept for Take Back.
    case closed
    /// It went wrong as it went in: the wait is over, and the send is kept, since part of it may be in the
    /// prompt already.
    case failed(String)

    /// What an agent in `state` keeps a send waiting for (`agent` without one); nil when it's idle or done.
    init?(state: String?) {
        switch state {
        case nil: self = .agent
        case "working": self = .work
        case "blocked": self = .answer
        case "error": self = .error
        default: return nil
        }
    }

    /// Whether the wait is over, with the send kept.
    var ended: Bool {
        switch self {
        case .closed, .failed: true
        default: false
        }
    }

    /// In a few words, for a card's or a toast's one line.
    func reason(for agent: RexAgent) -> String {
        switch self {
        case .work: "It goes in once the agent is done."
        // The owner's words, 2026-12-09: Send Now is off there.
        case .answer: "Answer its question in Rex first."
        case .error: "It stopped with an error."
        case .agent: "\(agent.appName) isn’t running in its pane."
        case .draft: "Send or clear the draft in its prompt."
        case .turn: "It goes after the one before it."
        case .reach: "Rex on \(agent.place) doesn’t answer."
        case .closed: "Its pane is closed."
        case .failed(let message): message
        }
    }
}

/// A send that waits for its agent: pictures or an Agent Prompt, and the message.
nonisolated struct RexHeldSend: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var agent: RexAgent
    /// Files on this Mac, in the order they go; an agent on another Mac gets its copies as the send goes in.
    var pictures: [URL] = []
    /// An Agent Prompt's folder, which goes as its read line; nil for pictures.
    var prompt: URL?
    var message: String
    var made = Date()
    /// Set by the outbox when it holds the send.
    var waitingFor = RexWait.turn
}

/// Sends to agents in Rex that wait until their agent is ready: idle or done, with its prompt seen empty (or, where
/// Rex can't read the prompt, idle or done, with Return left to the owner). Each agent's sends go oldest first,
/// one an agent turn.
@MainActor @Observable final class RexOutbox {
    /// What the owner is told of a send.
    nonisolated enum News: Equatable, Sendable {
        case waiting
        case sent(returnPressed: Bool)
        /// Its wait is over without it going in.
        case ended
    }

    /// Waiting sends, oldest first, and those whose wait ended, kept for Take Back.
    private(set) var sends: [RexHeldSend] = [] {
        didSet { if sends != oldValue { keep(after: oldValue) } }
    }

    /// Where the sends are written down, each with a copy of its pictures, so they wait across a quit; nil keeps
    /// them in memory only.
    @ObservationIgnored private let folder: URL?
    @ObservationIgnored private let rex: () -> Rex?
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private let turnFallback: Duration
    @ObservationIgnored private let tell: (RexHeldSend, News) -> Void
    /// The send each agent took last, until its turn is seen over. Kept across a quit with the sends: where Return
    /// was left to the owner, the next send waits for it, however long.
    @ObservationIgnored private var turns: [RexAgent.ID: Turn] = [:] {
        didSet { if turns != oldValue { write(turns, to: Self.turnsName) } }
    }
    /// Agents something is being sent to now: one send at a time goes into a pane.
    @ObservationIgnored private var trying: Set<RexAgent.ID> = []
    /// Sends whose message is being changed on their card: each waits for the change, and so do its agent's later
    /// sends.
    @ObservationIgnored var editing: Set<RexHeldSend.ID> = []
    /// Sends being put into their agent's prompt now, which can't be taken back any more.
    private(set) var goingIn: Set<RexHeldSend.ID> = []
    @ObservationIgnored private var polling: Task<Void, Never>?

    private struct Turn: Codable, Equatable {
        /// When Rex last saw the agent's state change, as read before the send went in.
        var before: String?
        /// When it went in; read back after a quit, the time the outbox started, so the fallback starts over.
        var at = ContinuousClock.now
        var returnPressed: Bool
        var seenWorking = false

        private enum CodingKeys: CodingKey { case before, returnPressed, seenWorking }
    }

    /// `interval`: how often waiting agents are read; zero for none (tests read with `tick`). `turnFallback`: how
    /// long after a Return an agent that never reports a change of state counts as done with its turn: each agent
    /// read live reported working within 25 ms of Return. `folder`: where the sends wait across a quit; those
    /// written there before are read back, and their waiting goes on.
    init(rex: @escaping () -> Rex? = { .installed }, interval: Duration = .seconds(2),
         turnFallback: Duration = .seconds(10), folder: URL? = nil,
         tell: @escaping (RexHeldSend, News) -> Void = { _, _ in }) {
        self.rex = rex
        self.interval = interval
        self.turnFallback = turnFallback
        self.folder = folder
        self.tell = tell
        if let kept: [RexHeldSend] = Self.read(Self.listName, in: folder) { sends = kept }
        if let kept: [RexAgent.ID: Turn] = Self.read(Self.turnsName, in: folder) { turns = kept }
        startPolling()
    }

    private static let listName = "sends.json"
    private static let turnsName = "turns.json"

    private static func read<Kept: Decodable>(_ name: String, in folder: URL?) -> Kept? {
        guard let file = folder?.appendingPathComponent(name), let data = try? Data(contentsOf: file) else { return nil }
        do { return try JSONDecoder().decode(Kept.self, from: data) } catch {
            print("Rex outbox: couldn't read \(file.path): \(error)")
            return nil
        }
    }

    private func write(_ kept: some Encodable, to name: String) {
        guard let folder else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(kept).write(to: folder.appendingPathComponent(name), options: .atomic)
        } catch {
            print("Rex outbox: couldn't write \(name) down: \(error)")
        }
    }

    /// Sends it now to an agent that's ready, as Send did before; else holds it, saying what it waits for. Throws
    /// only when it went wrong at once (a closed pane too), and then nothing is kept.
    func submit(_ send: RexHeldSend) async throws {
        guard let rex = rex() else { return }
        var send = send
        let agent = send.agent.id
        // Behind the agent's older sends, and never into a pane something is being sent to.
        if trying.contains(agent) || sends.contains(where: { $0.agent.id == agent && !$0.waitingFor.ended }) {
            return hold(send)
        }
        trying.insert(agent)
        defer { trying.remove(agent) }
        if let wait = try await attempt(send, with: rex, current: { send }) {
            send.waitingFor = wait
            hold(send)
        }
    }

    /// Takes a send back, waiting or ended, or while its files are copied to the agent's Mac. Not once it's going
    /// into the prompt: it goes whole.
    func takeBack(_ id: RexHeldSend.ID) {
        guard !goingIn.contains(id) else { return }
        sends.removeAll { $0.id == id }
    }

    /// A send of text alone never goes empty, where it would press Return on nothing and count as sent: Take Back is
    /// there for one not wanted (Sol's review).
    func changeMessage(of id: RexHeldSend.ID, to message: String) {
        if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let send = sends.first(where: { $0.id == id }), send.pictures.isEmpty, send.prompt == nil { return }
        update(id) { $0.message = message }
    }

    /// Sends it at once, as Send did before the wait: into an agent at work too (which takes it into what it's
    /// doing), one stopped with an error, and after a draft with Return left to the owner; a send whose wait ended
    /// tries again. Not into an agent that waits for an answer, where Return would answer it.
    func sendNow(_ id: RexHeldSend.ID) async throws {
        guard let rex = rex(), let send = sends.first(where: { $0.id == id }) else { return }
        let agent = send.agent.id
        guard !trying.contains(agent) else { throw Rex.Failure("Something is going into that agent’s prompt now.") }
        trying.insert(agent)
        defer { trying.remove(agent) }
        let before = try? await rex.status(of: send.agent)
        guard let returnPressed = try await deliver(send, with: rex, hold: false,
                                                    current: { self.sends.first { $0.id == id } }) else { return }
        sends.removeAll { $0.id == id }
        turns[agent] = Turn(before: before?.updated, returnPressed: returnPressed)
        tell(send, .sent(returnPressed: returnPressed))
    }

    /// Tries each agent's oldest waiting send once, except where something is going in already; the tasks end
    /// when their tries do.
    @discardableResult
    func tick() -> [Task<Void, Never>] {
        guard let rex = rex() else { return [] }
        var tasks: [Task<Void, Never>] = []
        var paused: Set<RexAgent.ID> = []
        for send in sends where !send.waitingFor.ended && !trying.contains(send.agent.id) && !paused.contains(send.agent.id) {
            let agent = send.agent.id
            if editing.contains(send.id) {
                paused.insert(agent)
                continue
            }
            trying.insert(agent)
            tasks.append(Task {
                defer { trying.remove(agent) }
                do {
                    if let wait = try await attempt(send, with: rex, current: { self.sends.first { $0.id == send.id } }) {
                        update(send.id) { $0.waitingFor = wait }
                    } else {
                        sends.removeAll { $0.id == send.id }
                    }
                } catch {
                    var ended = send
                    ended.waitingFor = (error as? Rex.Failure) == Rex.closed ? .closed : .failed(error.localizedDescription)
                    update(send.id) { $0.waitingFor = ended.waitingFor }
                    tell(ended, .ended)
                }
            })
        }
        return tasks
    }

    private func hold(_ send: RexHeldSend) {
        // In the order they were made, for one agent: one sent while an older one was still being tried is held
        // first.
        if !send.pictures.isEmpty, let kept = keptFolder(of: send.id) {
            // Copies for after a quit: the pictures themselves are temporary files, which macOS clears after a
            // few days unused. The paths that go stay the temporary ones, which outlive the send, as an agent
            // that keeps a path as text reads the file later.
            do {
                try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
                for (index, picture) in send.pictures.enumerated() {
                    try FileManager.default.copyItem(at: picture, to: Self.copy(of: picture, at: index, in: kept))
                }
            } catch {
                print("Rex outbox: couldn't keep the pictures of a waiting send: \(error)")
            }
        }
        sends.insert(send, at: sends.firstIndex { $0.agent.id == send.agent.id && $0.made > send.made } ?? sends.count)
        tell(send, .waiting)
        startPolling()
    }

    /// Reads waiting agents until none waits.
    private func startPolling() {
        guard polling == nil, interval > .zero, sends.contains(where: { !$0.waitingFor.ended }) else { return }
        polling = Task {
            while sends.contains(where: { !$0.waitingFor.ended }) {
                try? await Task.sleep(for: interval)
                tick()
            }
            polling = nil
        }
    }

    /// Where a send's pictures are kept across a quit.
    private func keptFolder(of id: RexHeldSend.ID) -> URL? {
        folder?.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private static func copy(of picture: URL, at index: Int, in folder: URL) -> URL {
        folder.appendingPathComponent("\(index + 1)-\(picture.lastPathComponent)")
    }

    /// Writes the sends down, and deletes the copies kept for those that went or were taken back.
    private func keep(after old: [RexHeldSend]) {
        guard folder != nil else { return }
        let files = FileManager.default
        for gone in old where !sends.contains(where: { $0.id == gone.id }) {
            if let kept = keptFolder(of: gone.id), files.fileExists(atPath: kept.path) { try? files.removeItem(at: kept) }
        }
        write(sends, to: Self.listName)
    }

    /// A picture cleared from where it waited goes back there from its kept copy.
    private func restorePictures(of send: RexHeldSend) {
        guard let kept = keptFolder(of: send.id) else { return }
        let files = FileManager.default
        for (index, picture) in send.pictures.enumerated() where !files.fileExists(atPath: picture.path) {
            let copy = Self.copy(of: picture, at: index, in: kept)
            guard files.fileExists(atPath: copy.path) else { continue }
            try? files.createDirectory(at: picture.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? files.copyItem(at: copy, to: picture)
        }
    }

    /// The send's change, if it's still there: it may have been taken back meanwhile.
    private func update(_ id: RexHeldSend.ID, _ change: (inout RexHeldSend) -> Void) {
        if let index = sends.firstIndex(where: { $0.id == id }) { change(&sends[index]) }
    }

    /// One try: what the send still waits for, nil once it went in or was taken back. `current` is the send as
    /// it is right before it goes, nil once taken back: the owner may change it while the agent is read.
    private func attempt(_ send: RexHeldSend, with rex: Rex, current: () -> RexHeldSend?) async throws -> RexWait? {
        let agent = send.agent.id
        let status: (state: String, updated: String?)?
        do { status = try await rex.status(of: send.agent) } catch let failure as Rex.Failure where failure != Rex.closed {
            return .reach
        }
        if status?.state == "working" { turns[agent]?.seenWorking = true }
        if let wait = RexWait(state: status?.state) { return wait }
        // One a turn: the send before went in and the agent hasn't been seen to take it yet. Right after a
        // Return an agent can still read idle, but Rex stamps each change of its state, and a turn too short to
        // be read working still leaves a new stamp.
        if let turn = turns[agent] {
            let moved = turn.seenWorking || (status?.updated != nil && status?.updated != turn.before)
                || (turn.returnPressed && ContinuousClock.now - turn.at >= turnFallback)
            guard moved else { return .turn }
            turns[agent] = nil
        }
        // Read before anything is copied to another Mac for it.
        if await rex.prompt(of: send.agent).draft { return .draft }
        guard let send = current() else { return nil }
        let pressed: Bool?
        do { pressed = try await deliver(send, with: rex, hold: true, current: current) } catch let wait as RexWait { return wait }
        guard let returnPressed = pressed else { return nil }
        turns[agent] = Turn(before: status?.updated, returnPressed: returnPressed)
        tell(send, .sent(returnPressed: returnPressed))
        return nil
    }

    /// Whether Return was pressed; nil when the send was taken back while its files were copied to the agent's
    /// Mac, before anything went into its prompt. `current` is the send as it is then.
    private func deliver(_ send: RexHeldSend, with rex: Rex, hold: Bool,
                         current: () -> RexHeldSend?) async throws -> Bool? {
        // A file gone while the send waited (a recording moved to the Trash takes its Agent Prompt along) would
        // reach the agent as a path to nothing; a picture macOS cleared has its kept copy.
        restorePictures(of: send)
        let files = FileManager.default
        if let folder = send.prompt, !files.fileExists(atPath: folder.path) { throw Rex.Failure("Its Agent Prompt is gone.") }
        if send.pictures.contains(where: { !files.fileExists(atPath: $0.path) }) { throw Rex.Failure("Its picture is gone.") }
        var places: [String] = []
        for file in send.prompt.map({ [$0] }) ?? send.pictures {
            places.append(try await rex.place(file, for: send.agent, hold: hold))
        }
        // A copy to a Mac far away can take a while, and Take Back works until the first paste; from there on
        // the send goes whole, as a half-pasted one would leave the agent's prompt in a mess.
        guard let send = current() else { return nil }
        goingIn.insert(send.id)
        defer { goingIn.remove(send.id) }
        if send.prompt != nil {
            return try await rex.send(text: Rex.promptText(placed: places[0], message: send.message), to: send.agent, hold: hold)
        }
        return try await rex.send(pictures: places, text: send.message, to: send.agent, hold: hold)
    }
}
