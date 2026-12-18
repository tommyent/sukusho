//
//  AgentAccessTools.swift
//  Screendrop
//
//  The MCP tools and resources Sukusho offers agents (phase 1 of the spec in
//  notes/specs/2026-11-08-sukusho-mcp.md): their schemas, argument checks,
//  the owner's approvals, and result shapes. What a tool does to the Library
//  or the Cloud goes through `AgentBackend`, so this runs without the app.
//

import AppKit
import CryptoKit

// MARK: - What the backend works with

nonisolated struct AgentItem: Sendable, Equatable {
    private static let idKey = SymmetricKey(size: .bits256)

    let id: String
    /// The wire ID is stable for this app process and cannot be used to recover the Library ID.
    var opaqueID: String { Self.opaqueID(for: id) }

    static func opaqueID(for id: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data(id.utf8), using: idKey)
        return Data(code.prefix(16)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    /// The owner's own name for it, else when it was taken.
    let title: String
    /// The title Apple Intelligence wrote from the capture's text, when the owner hasn't named it:
    /// outside text in effect, so tools return it under `untrusted`.
    var modelTitle: String? = nil
    /// "screenshot", "recording" or "video".
    let kind: String
    let createdAt: Date
    let width: Int
    let height: Int
    var duration: Double? = nil
    var tags: [String] = []
    var source: CaptureSource? = nil
    var cloudURL: String? = nil
    let fileURL: URL
    /// The capture's text, folded for search.
    var foldedText: String? = nil

    var isImage: Bool { kind == "screenshot" }
    /// What the Library card shows.
    var shownTitle: String { modelTitle ?? title }
}

nonisolated struct AgentShareSettings: Sendable, Equatable {
    var title: String?
    var expiry: CloudExpiry
    /// Only ever typed by the owner in Share Options.
    var password: String? = nil
    var comments: Bool
    var anonymousComments: Bool
    /// Only ever ticked by the owner; the key then travels in the link.
    var encrypted = false
    /// The note the owner had Draft message write in Share Options; model-written, so it reaches agents as untrusted.
    var message: String? = nil
    var titleIsSuggested = false
    var messageUsesNarration = false
}

nonisolated struct AgentShareResult: Sendable, Equatable {
    let id: String
    let url: String
    let title: String
    let expiresAt: Date?
    let hasPassword: Bool
    let thumbnailURL: String?
    let isGallery: Bool
    var omitsNarration = false
}

nonisolated enum AgentCaptureMode: String, Sendable { case full, text }

nonisolated enum AgentCaptureOutcome: Sendable {
    case captured(AgentItem)
    case text(String)
    case noText
    case cancelled
    case failed(String)
}

nonisolated struct AgentPromptInfo: Sendable, Equatable {
    let folder: URL
    let title: String
    let time: Date
}

/// The Library and the app's own sharing paths.
@MainActor
protocol AgentBackend: AnyObject {
    /// The owner's Worker, nil when Cloud isn't set up.
    var cloud: AgentCloud? { get }
    var defaultShare: AgentShareSettings { get }
    func libraryItems() -> [AgentItem]
    func addImages(_ files: [URL], title: String?, tags: [String]) async -> [AgentItem]
    func text(of item: AgentItem) -> String?
    /// A capture's or a clip's image file, downscaled.
    func jpeg(of file: URL, maxPixels: Int) async -> Data?
    func shareOne(_ item: AgentItem, settings: AgentShareSettings, shouldUpload: () -> Bool) async throws -> AgentShareResult
    func shareGallery(_ items: [AgentItem], settings: AgentShareSettings,
                      shouldUpload: @MainActor @Sendable () -> Bool) async throws -> AgentShareResult
    func createFileRequest(_ draft: CloudFileRequestDraft) async throws -> CloudFileRequest
    /// After links changed or went (`deleted`: upload and gallery IDs): the Library's cards and Cloud pages catch up.
    func cloudDidChange(deleted: Set<String>, worker: String)
    func latestAgentPromptMetadata() -> AgentPromptInfo?
    func latestAgentPrompt() -> AgentPromptInfo?
    func exportAgentPrompt(_ item: AgentItem, shouldPublish: @escaping @MainActor @Sendable () -> Bool) async throws -> AgentPromptInfo
    func capture(_ mode: AgentCaptureMode) async -> AgentCaptureOutcome
    /// What Share Options' Draft message writes from: a recording's summary and chapters.
    func messageSource(of item: AgentItem) -> ShareMessageSource
    /// Clipboard history as the popup has it, Saved clips and snippets included; nil while history is off.
    func clipboardEntries() async throws -> [ClipboardEntry]?
    /// The history's store while history is on, nil while it's off; a new one each time it's turned on.
    var clipboardStore: ClipboardHistoryStore? { get }
    /// The name Information › Source shows for an app; nil when it isn't on this Mac.
    func appName(_ bundleID: String?) -> String?
    /// The popup's paste up to ⌘V (`ClipboardWriter.restore`); false when the clip couldn't be written, or
    /// `shouldWrite` said no just before the write.
    func restoreClip(_ entry: ClipboardEntry, shouldWrite: () -> Bool) async -> Bool
}

extension AgentBackend {
    func libraryItem(opaqueID: String) -> AgentItem? {
        guard opaqueID.utf8.count == 22 else { return nil }
        return libraryItems().first { $0.opaqueID == opaqueID }
    }
}

/// One question to the owner, in Sukusho's own window.
nonisolated struct AgentAsk: Sendable {
    let agent: AgentIdentity
    let group: AgentGroup
    /// "wants to share 3 images as a gallery".
    let action: String
    var details: [String] = []
    var thumbnails: [URL] = []
    var passwordHandoff = false
    var grantable: Bool { !passwordHandoff && group != .linkDelete && group != .receivedDownload }
    /// When no answer counts as Deny; nil while the owner finishes a hand-off.
    var deadline: Date? = nil
    /// Why Share Options can't offer end-to-end encryption; nil when it can.
    var encryptionUnavailable: String? = nil
    /// Offers Draft message in Share Options, for one capture.
    var messageSource: ShareMessageSource? = nil

    @MainActor var passwordHandoffCaption: LocalizedStringResource {
        "Type the password here. \(AgentToolbox.approvalText(agent.displayName)) never sees it."
    }
}

@MainActor
protocol AgentAsker: AnyObject {
    /// Share Options, prefilled. `answer` gets the owner's choice and settings, or nil.
    /// Returns what closes the window.
    func askShare(_ ask: AgentAsk, settings: AgentShareSettings,
                  answer: @escaping ((decision: AgentDecision, settings: AgentShareSettings)?) -> Void) -> () -> Void
    /// The Request Files sheet, prefilled.
    func askFileRequest(_ ask: AgentAsk, draft: CloudFileRequestDraft,
                        answer: @escaping ((decision: AgentDecision, draft: CloudFileRequestDraft)?) -> Void) -> () -> Void
    /// Everything else: Allow with a choice of how long, or Deny.
    func ask(_ ask: AgentAsk, answer: @escaping (AgentDecision?) -> Void) -> () -> Void
}

/// One helper connection: one agent conversation.
@MainActor
@Observable
final class AgentSession: Identifiable {
    let id = UUID()
    let agent: AgentIdentity
    fileprivate var grants: Set<AgentGroup> = []
    fileprivate var grantAccessRevision = 0
    fileprivate var revision = 0
    /// Its helper went away, or agent access was turned off (`AgentToolbox.end`).
    fileprivate var isClosed = false
    init(agent: AgentIdentity) { self.agent = agent }
}

// MARK: - Errors and arguments

nonisolated struct AgentToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

nonisolated struct AgentApprovalEnded: Error {}

/// A tool's arguments, checked. Unknown names are refused, so a misspelled
/// `password` can't quietly share without one.
nonisolated struct AgentArguments {
    let raw: [String: Any]

    init(_ raw: [String: Any], allowed: Set<String>) throws {
        let unknown = Set(raw.keys).subtracting(allowed)
        guard unknown.isEmpty else {
            throw AgentToolError("Unknown argument\(unknown.count == 1 ? "" : "s"): \(unknown.sorted().joined(separator: ", ")).")
        }
        self.raw = raw.filter { !($0.value is NSNull) }
    }

    func string(_ key: String, maxLength: Int = 1000) throws -> String? {
        guard let value = raw[key] else { return nil }
        guard let text = value as? String else { throw AgentToolError("\(key) must be a string.") }
        guard text.count <= maxLength else { throw AgentToolError("\(key) is longer than \(maxLength) characters.") }
        return text
    }

    func required(_ key: String) throws -> String {
        guard let text = try string(key), !text.isEmpty else { throw AgentToolError("\(key) is required.") }
        return text
    }

    func strings(_ key: String, count: ClosedRange<Int>, maxLength: Int = 4096) throws -> [String]? {
        guard let value = raw[key] else { return nil }
        guard let list = value as? [Any], let texts = list as? [String] else { throw AgentToolError("\(key) must be a list of strings.") }
        guard count.contains(texts.count) else { throw AgentToolError("\(key) takes \(count.lowerBound) to \(count.upperBound) entries.") }
        guard texts.allSatisfy({ !$0.isEmpty && $0.count <= maxLength }) else { throw AgentToolError("\(key) has an empty or overlong entry.") }
        return texts
    }

    func bool(_ key: String) throws -> Bool? {
        guard let value = raw[key] else { return nil }
        guard Self.isBool(value), let flag = value as? Bool else { throw AgentToolError("\(key) must be true or false.") }
        return flag
    }

    func int(_ key: String, in range: ClosedRange<Int>) throws -> Int? {
        guard let value = raw[key] else { return nil }
        guard !Self.isBool(value), let number = value as? NSNumber, number.doubleValue == number.doubleValue.rounded() else {
            throw AgentToolError("\(key) must be a whole number.")
        }
        guard range.contains(number.intValue) else { throw AgentToolError("\(key) must be from \(range.lowerBound) to \(range.upperBound).") }
        return number.intValue
    }

    func date(_ key: String) throws -> Date? {
        guard let text = try string(key, maxLength: 40) else { return nil }
        if let date = try? Date(text, strategy: .iso8601) { return date }
        if let day = try? Date(text + "T00:00:00Z", strategy: .iso8601) { return day }
        throw AgentToolError("\(key) must be an ISO 8601 date, such as 2026-11-08 or 2026-11-08T09:30:00Z.")
    }

    /// Sukusho's own expiry choices: 0 for never (shares only), 1, 7 or 30 days.
    func expiry(_ key: String, allowsNever: Bool) throws -> CloudExpiry? {
        guard let days = try int(key, in: 0...365) else { return nil }
        guard let expiry = CloudExpiry(rawValue: days), allowsNever || expiry != .never else {
            throw AgentToolError("\(key) must be " + (allowsNever ? "0 (never), " : "") + "1, 7 or 30.")
        }
        return expiry
    }

    static func isBool(_ value: Any) -> Bool {
        (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
    }
}

// MARK: - The toolbox

@MainActor
final class AgentToolbox {
    let backend: AgentBackend
    let asker: AgentAsker
    let grants: AgentGrantStore
    let log: AgentActivityLog
    var askTimeout: Duration = .seconds(60)
    var handoffTimeout: Duration = .seconds(600)
    var poll: Duration = .milliseconds(200)
    var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    var now: () -> Date = { .now }
    /// Images only, at most this big each.
    static let maxImportBytes = 100 * 1024 * 1024
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "webp", "bmp"]
    private var handoffs: [String: AgentHandoff] = [:]

    init(backend: AgentBackend, asker: AgentAsker, grants: AgentGrantStore, log: AgentActivityLog) {
        self.backend = backend
        self.asker = asker
        self.grants = grants
        self.log = log
        grants.onAccessEnded = { [weak self] in self?.cancelApprovals() }
    }

    /// One request from the helper: the MCP result object, or an error message.
    func handle(method: String, params: [String: Any], session: AgentSession) async -> Result<[String: Any], AgentToolError> {
        guard !session.isClosed, method == "tools/call" || method == "resources/read" || grants.checkAccess() else {
            return .failure(AgentToolError("Agent access has ended."))
        }
        switch method {
        case "tools/list": return .success(["tools": AgentToolCatalog.tools])
        case "resources/list": return .success(["resources": AgentToolCatalog.resources])
        case "resources/templates/list": return .success(["resourceTemplates": AgentToolCatalog.resourceTemplates])
        case "resources/read":
            guard let uri = params["uri"] as? String else { return .failure(AgentToolError("uri is required.")) }
            let outcome = await readResource(uri, session: session)
            log.add(agent: session.agent.displayName, tool: Self.resourceLogName(for: uri), result: outcome.summary, now: now())
            return outcome.result
        case "tools/call":
            guard let name = params["name"] as? String else { return .failure(AgentToolError("name is required.")) }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let result = await call(name, arguments, session: session)
            let statusOnly = result.isError && (Self.cloudTools.contains(name) || name.hasPrefix("clipboard_"))
            let summary = statusOnly ? result.object["status"] as? String ?? "error" : result.summary
            log.add(agent: session.agent.displayName, tool: name, result: summary, now: now())
            return .success(result.mcp)
        default:
            return .failure(AgentToolError("Unknown method \(method)."))
        }
    }

    struct ToolResult {
        var object: [String: Any]
        var isError = false
        var image: Data? = nil
        /// What the activity log says.
        var summary: String

        var mcp: [String: Any] {
            let text = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            var content: [[String: Any]] = [["type": "text", "text": text]]
            if let image { content.append(["type": "image", "data": image.base64EncodedString(), "mimeType": "image/jpeg"]) }
            return ["content": content, "structuredContent": object, "isError": isError]
        }

        static func error(_ message: String) -> ToolResult {
            ToolResult(object: ["status": "error", "error": message], isError: true, summary: "error: " + message)
        }

        static let denied = ToolResult(
            object: ["status": "denied", "error": "Sukusho’s owner didn’t allow this. No answer within 60 seconds counts as no. Don’t try it another way."],
            isError: true, summary: "denied")
        static let cancelled = ToolResult(object: ["status": "cancelled"], summary: "cancelled")
    }

    func call(_ name: String, _ raw: [String: Any], session: AgentSession) async -> ToolResult {
        guard !session.isClosed, grants.checkAccess() else { return .denied }
        do {
            switch name {
            case "library_add": return try await libraryAdd(raw)
            case "library_search": return try librarySearch(raw)
            case "library_get": return try await libraryGet(raw)
            case "share": return try await share(raw, session)
            case "share_status": return try shareStatus(raw)
            case "links_list": return try await linksList(raw)
            case "link_update": return try await linkUpdate(raw, session)
            case "link_delete": return try await linkDelete(raw, session)
            case "file_request_create": return try await fileRequestCreate(raw, session)
            case "file_requests_list": return try await fileRequestsList(raw)
            case "file_request_close": return try await fileRequestClose(raw, session)
            case "received_list": return try await receivedList(raw)
            case "received_download": return try await receivedDownload(raw, session)
            case "feedback_list": return try await feedbackList(raw)
            case "agent_prompt_latest": return try await agentPromptLatest(raw, session: session)
            case "agent_prompt_export": return try await agentPromptExport(raw, session: session)
            case "capture": return try await capture(raw, session)
            case "clipboard_list": return try await clipboardList(raw, session)
            case "clipboard_get": return try await clipboardGet(raw, session)
            case "clipboard_restore": return try await clipboardRestore(raw, session)
            default: return .error("Unknown tool \(name).")
            }
        } catch is AgentApprovalEnded {
            return .denied
        } catch let error as AgentToolError {
            return .error(error.message)
        } catch {
            if Self.cloudTools.contains(name) { return .error(Self.cloudError(error)) }
            return .error(error.localizedDescription)
        }
    }

    private static let cloudTools: Set<String> = [
        "share", "share_status", "links_list", "link_update", "link_delete", "file_request_create",
        "file_requests_list", "file_request_close", "received_list", "received_download", "feedback_list",
    ]

    fileprivate static func cloudError(_ error: Error) -> String {
        if let error = error as? AgentToolError { return error.message }
        if let error = error as? CloudTransport.Failure { return error.localizedDescription }
        if let error = error as? CloudUploadError {
            switch error {
            case .serverError(let status, _): return "Sukusho’s Cloud Worker returned HTTP \(status)."
            case .passwordCleanupUnconfirmed, .encryptedLinkCleanupUnconfirmed:
                return "Sukusho couldn’t verify the share or its removal. Check the Library’s Uploads page."
            case .networkError: return "Sukusho couldn’t reach its Cloud Worker."
            default: return error.localizedDescription
            }
        }
        if error is CloudGalleryError {
            return "Sukusho couldn’t share the gallery or remove all its images. Check the Library’s Uploads page."
        }
        if let error = error as? CloudPreviewError { return error.localizedDescription }
        return "Sukusho couldn’t complete the Cloud request."
    }

    // MARK: Approval

    /// Nil when the owner said no or didn't answer in time, or the helper went away first. One ask per agent and
    /// group at a time: a second call waits for the first, whose answer may cover it. Each call has 60 seconds from
    /// when it came in, waiting included, and a no to the ask it waited on, or no answer, is its no too (Astra, round 2).
    private func approve(_ group: AgentGroup, session: AgentSession, ask: AgentAsk) async -> AgentDecision? {
        let approval = authorization(for: session)
        guard isCurrent(approval), grants.checkAccess() else { return nil }
        if ask.grantable, helperGrants(for: session).contains(group) { return .once }
        let deadline = now().addingTimeInterval(Double(askTimeout.components.seconds))
        let key = session.id.uuidString + "|" + group.rawValue
        while let turn = asking[key] {
            while asking[key] === turn, isCurrent(approval), now() <= deadline { await sleep(poll) }
            guard asking[key] !== turn, isCurrent(approval), !turn.denied else { return nil }
        }
        guard isCurrent(approval), grants.checkAccess() else { return nil }
        if ask.grantable, helperGrants(for: session).contains(group) { return .once }
        let turn = AskTurn()
        asking[key] = turn
        defer { asking[key] = nil }
        guard let decision = await waitForApproval(ask, approval: approval, deadline: deadline,
                                                   present: asker.ask, onDeny: { turn.denied = true }),
              isCurrent(approval), grants.checkAccess() else {
            turn.denied = true
            return nil
        }
        remember(decision, ask, session)
        return decision
    }

    private struct Approval {
        let session: AgentSession
        let accessRevision: Int
        let sessionRevision: Int
    }

    private func authorization(for session: AgentSession) -> Approval {
        Approval(session: session, accessRevision: grants.revision, sessionRevision: session.revision)
    }

    private func isCurrent(_ approval: Approval) -> Bool {
        grants.isEnabled && !approval.session.isClosed
            && grants.revision == approval.accessRevision && approval.session.revision == approval.sessionRevision
    }

    private func waitForApproval<Value>(_ ask: AgentAsk, approval: Approval, deadline: Date,
                                        present: (AgentAsk, @escaping (Value?) -> Void) -> () -> Void,
                                        onDeny: @escaping () -> Void = {}) async -> Value? {
        let left = deadline.timeIntervalSince(now())
        guard left > 0 else { return nil }
        var ask = ask
        ask.deadline = deadline
        let pending = AgentPendingAnswer<Value>(sleep: sleep)
        let cancel = presentApproval(ask, approval: approval, present: present) { answer in
            if answer == nil { onDeny() }
            pending.give(answer)
        }
        defer { cancel() }
        let answer = await pending.wait(upTo: .seconds(left), poll: poll)
        guard let answer = answer ?? nil, isCurrent(approval), grants.checkAccess() else { return nil }
        return answer
    }

    private struct OpenAsk {
        let approval: Approval
        let cancel: () -> Void
        var close: (() -> Void)?
    }

    /// Registers before opening a panel so synchronous answers and later
    /// cancellations go through the same one-answer check.
    @discardableResult
    private func presentApproval<Value>(_ ask: AgentAsk, approval: Approval,
                                         present: (AgentAsk, @escaping (Value?) -> Void) -> () -> Void,
                                         receive: @escaping (Value?) -> Void) -> () -> Void {
        guard isCurrent(approval), grants.checkAccess() else { receive(nil); return {} }
        let id = UUID()
        let finish: (Value?) -> Void = { [weak self] value in
            guard let self, let open = openAsks.removeValue(forKey: id) else { return }
            let timely = ask.deadline.map { self.now() <= $0 } ?? true
            receive(isCurrent(approval) && timely ? value : nil)
            open.close?()
        }
        let cancel = { finish(nil) }
        openAsks[id] = OpenAsk(approval: approval, cancel: cancel)
        let close = present(ask, finish)
        if openAsks[id] != nil {
            openAsks[id]?.close = close
        } else {
            close()
        }
        return cancel
    }

    private var openAsks: [UUID: OpenAsk] = [:]

    private func cancelApprovals(for session: AgentSession? = nil) {
        for open in Array(openAsks.values) where session == nil || open.approval.session === session {
            open.cancel()
        }
    }
    /// The ask on screen for each helper and group, which other calls with that key wait on.
    private var asking: [String: AskTurn] = [:]
    private final class AskTurn {
        /// The owner said no or didn't answer: the calls waiting on it are denied too.
        var denied = false
    }

    /// A helper that went away, or each one when agent access is turned off: its open asks are denied and closed, and
    /// no answer after this counts or keeps a grant.
    func end(_ session: AgentSession) {
        session.isClosed = true
        revoke(session)
    }

    func revoke(_ session: AgentSession) {
        session.revision += 1
        session.grants = []
        cancelApprovals(for: session)
    }

    func helperGrants(for session: AgentSession) -> Set<AgentGroup> {
        guard grants.isEnabled, !session.isClosed, session.grantAccessRevision == grants.revision else { return [] }
        return session.grants
    }

    private func remember(_ decision: AgentDecision, _ ask: AgentAsk, _ session: AgentSession) {
        guard decision == .session, ask.grantable else { return }
        session.grants = helperGrants(for: session).union([ask.group])
        session.grantAccessRevision = grants.revision
    }

    private func cloud() throws -> AgentCloud {
        guard let cloud = backend.cloud else { throw AgentToolError("Cloud isn’t set up in Sukusho (Settings › Cloud).") }
        return cloud
    }

    // MARK: Library

    private func libraryAdd(_ raw: [String: Any]) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["paths", "title", "tags"])
        guard let paths = try args.strings("paths", count: 1...50) else { throw AgentToolError("paths is required.") }
        let title = try args.string("title", maxLength: 200)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = try args.strings("tags", count: 0...20, maxLength: 60) ?? []
        let files = try paths.map(Self.checkedImage)
        let added = await backend.addImages(files, title: title?.isEmpty == true ? nil : title, tags: tags)
        guard added.count == files.count else { throw AgentToolError("Sukusho couldn’t add every image; \(added.count) of \(files.count) went in.") }
        return ToolResult(object: ["status": "added", "items": added.map(Self.summary)], summary: "added \(added.count)")
    }

    /// Only the paths the agent names: an existing regular file, an image, at most 100 MB.
    static func checkedImage(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else { throw AgentToolError("\(path) isn’t an absolute path.") }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey])
        guard values?.isRegularFile == true, values?.isReadable == true else { throw AgentToolError("\(path) isn’t a readable file.") }
        guard imageExtensions.contains(url.pathExtension.lowercased()) else {
            throw AgentToolError("\(path) isn’t an image. Phase 1 adds images only (PNG, JPEG, HEIC, TIFF, GIF, WebP, BMP).")
        }
        guard (values?.fileSize ?? 0) <= maxImportBytes else { throw AgentToolError("\(path) is over 100 MB.") }
        return url
    }

    private func librarySearch(_ raw: [String: Any]) throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["query", "kind", "tags", "since", "limit"])
        let query = CaptureLibraryQuery(try args.string("query", maxLength: 500) ?? "")
        let kind = try args.string("kind", maxLength: 20) ?? "any"
        guard ["any", "screenshot", "recording"].contains(kind) else { throw AgentToolError("kind must be any, screenshot or recording.") }
        let tags = try args.strings("tags", count: 0...20, maxLength: 60) ?? []
        let since = try args.date("since")
        let limit = try args.int("limit", in: 1...100) ?? 20
        let matches = backend.libraryItems().filter { item in
            let fields = [item.title, item.modelTitle, item.fileURL.lastPathComponent, item.source?.appName, item.source?.windowTitle]
                .compactMap { $0 } + item.tags
            return (kind == "any" || (kind == "screenshot") == item.isImage)
                && tags.allSatisfy(item.tags.contains)
                && (since.map { item.createdAt >= $0 } ?? true)
                && query.matches(fields: fields, foldedText: item.foldedText, source: item.source, tags: item.tags, createdAt: item.createdAt)
        }.sorted { $0.createdAt > $1.createdAt }
        return ToolResult(object: ["count": matches.count, "items": matches.prefix(limit).map(Self.summary)],
                          summary: "\(matches.count) found")
    }

    private func libraryGet(_ raw: [String: Any]) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["id", "image"])
        let item = try find(try args.required("id"))
        var object = Self.summary(item)
        var untrusted = object["untrusted"] as? [String: Any] ?? [:]
        if let text = backend.text(of: item), !text.isEmpty { untrusted["text"] = String(text.prefix(20_000)) }
        if !untrusted.isEmpty { object["untrusted"] = AgentUntrusted.wrap(untrusted, note: AgentUntrusted.libraryNote) }
        var image: Data?
        if try args.bool("image") == true {
            guard item.isImage else { throw AgentToolError("image is for screenshots; this is a \(item.kind).") }
            image = await backend.jpeg(of: item.fileURL, maxPixels: 1568)
            if image == nil { throw AgentToolError("Sukusho couldn’t read this image.") }
        }
        return ToolResult(object: object, image: image, summary: "read")
    }

    private func find(_ id: String) throws -> AgentItem {
        guard let item = backend.libraryItem(opaqueID: id) else {
            throw AgentToolError("Capture ID is unknown or expired. Run library_search again.")
        }
        return item
    }

    /// A capture as tools return it. No file paths: the agent never gets the Library's files.
    static func summary(_ item: AgentItem) -> [String: Any] {
        var object: [String: Any] = [
            "id": item.opaqueID, "title": item.title, "kind": item.kind, "created_at": iso(item.createdAt),
            "width": item.width, "height": item.height, "tags": item.tags,
        ]
        if let duration = item.duration { object["duration_seconds"] = (duration * 10).rounded() / 10 }
        // Window titles come from other apps and web pages, and a model's title from the capture's text.
        var untrusted: [String: Any] = [:]
        if let source = item.source {
            untrusted["app"] = source.appName
            if let window = source.windowTitle { untrusted["window"] = window }
        }
        if let modelTitle = item.modelTitle { untrusted["title"] = modelTitle }
        if let link = AgentUntrusted.cloudURL(item.cloudURL) {
            untrusted["cloud"] = AgentUntrusted.wrap(["url": link], note: AgentUntrusted.cloudNote)
        }
        if !untrusted.isEmpty { object["untrusted"] = AgentUntrusted.wrap(untrusted, note: AgentUntrusted.libraryNote) }
        return object
    }

    // MARK: Sharing

    private func share(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["ids", "title", "expires_in_days", "password", "comments", "anonymous_comments"])
        guard let ids = try args.strings("ids", count: 1...CloudGalleryAPI.maxImages) else { throw AgentToolError("ids is required.") }
        guard Set(ids).count == ids.count else { throw AgentToolError("ids has repeats.") }
        let items = try ids.map(find)
        if items.count > 1, !CloudGalleryAPI.canShare(count: items.count, includesRecording: !items.allSatisfy(\.isImage)) {
            throw AgentToolError("A gallery takes 2 to 100 screenshots and no recordings. Share a recording on its own.")
        }
        let cloud = try cloud()
        if items.count > 1, !CloudGalleryAPI.supportsGalleries(version: await cloud.version()) {
            throw AgentToolError("Galleries need Worker 2.0.0 or later. Update the Worker, or share images one at a time.")
        }
        var settings = backend.defaultShare
        let messageSource = items.count == 1 ? backend.messageSource(of: items[0]) : nil
        let requestedTitle = try args.string("title", maxLength: 200).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        settings.titleIsSuggested = requestedTitle == nil
        settings.title = requestedTitle ?? messageSource?.protectedTitle
            ?? (items.count == 1 && messageSource?.omitsNarration != true ? items[0].shownTitle : nil)
        settings.expiry = try args.expiry("expires_in_days", allowsNever: true) ?? settings.expiry
        settings.comments = try args.bool("comments") ?? settings.comments
        settings.anonymousComments = try args.bool("anonymous_comments") ?? settings.anonymousComments
        let wantsPassword = try args.bool("password") ?? false
        // The owner sees the names their Library shows.
        let what = items.count == 1 ? "share \(Self.approvalName(items[0].shownTitle))" : "share \(items.count) images as a gallery"
        var ask = AgentAsk(agent: session.agent, group: .share, action: what,
                           details: items.prefix(8).map { Self.approvalName($0.shownTitle) }
                               + (items.count > 8 ? ["and \(items.count - 8) more"] : []),
                           thumbnails: items.filter(\.isImage).prefix(6).map(\.fileURL))
        ask.encryptionUnavailable = items.count > 1 ? "Galleries can’t be end-to-end encrypted yet."
            : CloudShareSeal.unavailableReason(fileURLs: [items[0].fileURL], isRecording: !items[0].isImage)
        ask.messageSource = messageSource
        let approval = authorization(for: session)
        let proposed = settings
        let present = { (ask: AgentAsk, answer: @escaping ((decision: AgentDecision, settings: AgentShareSettings)?) -> Void) in
            self.asker.askShare(ask, settings: proposed, answer: answer)
        }
        if wantsPassword {
            ask.passwordHandoff = true
            return await handOff(ask: ask, approval: approval, present: present) { answer in
                try await self.performShare(items, answer.settings, approval: approval, cloud: cloud).object
            }
        }
        if !helperGrants(for: session).contains(ask.group) {
            let deadline = now().addingTimeInterval(Double(askTimeout.components.seconds))
            guard let answered = await waitForApproval(ask, approval: approval, deadline: deadline, present: present),
                  isCurrent(approval), grants.checkAccess() else { return .denied }
            guard cloud.matchesAccount(backend.cloud) else { throw Self.cloudChanged }
            remember(answered.decision, ask, session)
            settings = answered.settings
        }
        guard isCurrent(approval), grants.checkAccess() else { return .denied }
        return try await performShare(items, settings, approval: approval, cloud: cloud)
    }

    /// The owner types the password in Share Options and clicks Upload. The link
    /// comes back when that's done; after 10 minutes, `pending` and an id for share_status.
    private func handOff<Value>(ask: AgentAsk, approval: Approval,
                                present: (AgentAsk, @escaping (Value?) -> Void) -> () -> Void,
                                work: @escaping (Value) async throws -> [String: Any]) async -> ToolResult {
        let handoff = AgentHandoff()
        let id = UUID().uuidString.lowercased()
        handoffs[id] = handoff
        presentApproval(ask, approval: approval, present: present) { [weak self] answer in
            guard let self, let answer else { return handoff.cancel() }
            handoff.start(allowed: { self.isCurrent(approval) && self.grants.checkAccess() }) { try await work(answer) }
        }
        return await result(of: handoff, id: id)
    }

    private func result(of handoff: AgentHandoff, id: String) async -> ToolResult {
        switch await handoff.wait(upTo: handoffTimeout, poll: poll, sleep: sleep) {
        case .done(let object): return ToolResult(object: object, summary: "shared")
        case .failed(let message): return .error(message)
        case .cancelled: return .cancelled
        case .waiting, .working:
            return ToolResult(object: ["status": "pending", "id": id,
                                       "note": "Sukusho is waiting for its owner to finish. Call share_status with this id later."],
                              summary: "pending")
        }
    }

    private func performShare(_ items: [AgentItem], _ settings: AgentShareSettings, approval: Approval,
                              cloud: AgentCloud) async throws -> ToolResult {
        guard cloud.matchesAccount(backend.cloud) else { throw Self.cloudChanged }
        let shouldUpload: @MainActor @Sendable () -> Bool = {
            self.isCurrent(approval) && self.grants.checkAccess() && cloud.matchesAccount(self.backend.cloud)
        }
        let shared = items.count == 1
            ? try await backend.shareOne(items[0], settings: settings, shouldUpload: shouldUpload)
            : try await backend.shareGallery(items, settings: settings, shouldUpload: shouldUpload)
        backend.cloudDidChange(deleted: [], worker: cloud.workerBase)
        var object: [String: Any] = [
            "status": "shared", "kind": shared.isGallery ? "gallery" : "upload",
            "has_password": shared.hasPassword, "expires_at": shared.expiresAt.map(Self.iso) ?? NSNull(),
        ]
        object["id"] = Self.cloudID(shared.id)
        let title = AgentUntrusted.cloudText(shared.title)
        let thumbnail = AgentUntrusted.cloudURL(shared.thumbnailURL)
        var fields: [String: Any] = [:]
        if shared.isGallery || items.first?.modelTitle == shared.title { fields["title"] = title }
        else { object["title"] = title }
        fields["thumbnail_url"] = thumbnail
        if let url = AgentUntrusted.cloudURL(shared.url) {
            fields["url"] = url
            var email: [String: Any] = AgentEmail.share(title: title, url: url, expiresAt: shared.expiresAt,
                                                       hasPassword: shared.hasPassword, thumbnailURL: thumbnail, count: items.count)
            // Model-generated text stays outside the draft body.
            if let message = settings.message, !(shared.omitsNarration && settings.messageUsesNarration) {
                email["untrusted"] = AgentUntrusted.wrap(["message": AgentUntrusted.cloudText(message)])
            }
            fields["email"] = email
            if url.contains("#") {
                object["note"] = "End-to-end encrypted: the key is the part after #, so send the whole link. The server can’t open it."
            }
        }
        object["untrusted"] = AgentUntrusted.wrap(fields, note: AgentUntrusted.cloudNote)
        if shared.isGallery { object["images"] = items.count }
        return ToolResult(object: object, summary: shared.isGallery ? "gallery of \(items.count)" : "shared")
    }

    private func shareStatus(_ raw: [String: Any]) throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["id"])
        let id = try args.required("id")
        guard let handoff = handoffs[id] else { throw AgentToolError("No hand-off with id \(id).") }
        switch handoff.state {
        case .done(let object): return ToolResult(object: object, summary: "shared")
        case .failed(let message): return .error(message)
        case .cancelled: return .cancelled
        case .waiting: return ToolResult(object: ["status": "pending", "id": id], summary: "pending")
        case .working: return ToolResult(object: ["status": "uploading", "id": id], summary: "uploading")
        }
    }

    private func linksList(_ raw: [String: Any]) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["kind", "expiring_within_days"])
        let kind = try args.string("kind", maxLength: 20) ?? "uploads"
        let within = try args.int("expiring_within_days", in: 0...3650)
        let cloud = try cloud()
        let links: [CloudUpload]
        switch kind {
        case "uploads": links = try await cloud.uploads().filter { !$0.isReceived && !$0.isGallery }
        case "galleries": links = try await cloud.galleries().map(\.upload)
        case "received": links = try await cloud.uploads(received: true).filter(\.isReceived)
        default: throw AgentToolError("kind must be uploads, galleries or received.")
        }
        let cutoff = within.map { now().addingTimeInterval(Double($0) * 86_400) }
        let shown = links.filter { link in
            guard let cutoff else { return true }
            return link.expiresAt.map { $0 <= cutoff } ?? false
        }
        return ToolResult(object: ["kind": kind, "count": shown.count, "links": shown.map(Self.link)], summary: "\(shown.count) \(kind)")
    }

    static func link(_ upload: CloudUpload) -> [String: Any] {
        var object: [String: Any] = [
            "kind": upload.isGallery ? "gallery" : upload.isReceived ? "received" : upload.isVideo ? "video"
                : upload.mediaType == "image" ? "image" : "file",
            "created_at": iso(upload.createdAt), "expires_at": upload.expiresAt.map(iso) ?? NSNull(),
            "has_password": upload.hasPassword ?? false,
        ]
        object["id"] = cloudID(upload.id)
        if let views = upload.views { object["views"] = views }
        if let count = upload.commentCount { object["comments"] = count }
        if let count = upload.likeCount { object["likes"] = count }
        if let size = upload.size { object["size_bytes"] = size }
        object["gallery_id"] = cloudID(upload.galleryId)
        if let images = upload.galleryItemIDs { object["image_ids"] = images.prefix(CloudGalleryAPI.maxImages).compactMap(cloudID) }
        if upload.encrypted == true { object["encrypted"] = true }
        if upload.isReceived {
            object["request_id"] = cloudID(upload.requestId)
            object["untrusted"] = AgentUntrusted.wrap([
                "filename": AgentUntrusted.cloudText(upload.filename), "title": upload.title.map(AgentUntrusted.cloudText) ?? NSNull(),
            ])
        } else {
            var fields: [String: Any] = ["title": AgentUntrusted.cloudText(upload.title ?? upload.filename)]
            fields["url"] = AgentUntrusted.cloudURL(upload.url)
            object["untrusted"] = AgentUntrusted.wrap(fields, note: AgentUntrusted.cloudNote)
        }
        return object
    }

    private static func cloudID(_ id: String?) -> String? {
        guard let id, CloudShareID.isSafeID(id) else { return nil }
        return id
    }

    private static func approvalName(_ name: String) -> String {
        "“" + approvalText(name) + "”"
    }

    static func approvalText(_ text: String, limit: Int = 200) -> String {
        let scalars = text.unicodeScalars
        let preview = String(String.UnicodeScalarView(scalars.prefix(limit).compactMap { scalar -> Unicode.Scalar? in
            let category = scalar.properties.generalCategory
            if category == .format, scalar != "\u{200D}" { return nil } // Keep emoji joined.
            if scalar == "“" || scalar == "”" { return "\"" }
            return category == .control || (0x2028...0x2029).contains(scalar.value) ? " " : scalar
        }))
        return preview + (scalars.dropFirst(limit).isEmpty ? "" : "…")
    }

    private func linkUpdate(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["id", "expires_in_days", "anonymous_comments"])
        let id = try args.required("id")
        let expiry = try args.expiry("expires_in_days", allowsNever: true)
        let anonymous = try args.bool("anonymous_comments")
        guard expiry != nil || anonymous != nil else { throw AgentToolError("Give expires_in_days or anonymous_comments.") }
        let cloud = try cloud()
        guard let upload = try await cloud.uploads().first(where: { $0.id == id && !$0.isReceived }) else {
            if try await cloud.galleries().contains(where: { $0.id == id }) {
                throw AgentToolError("A gallery’s expiry and comments can’t be changed after it’s shared yet.")
            }
            throw AgentToolError("No upload with id \(id). links_list lists them.")
        }
        var details: [String] = []
        if let expiry { details.append(expiry == .never ? "The link won’t expire." : "The link expires in \(expiry.title).") }
        if let anonymous { details.append(anonymous ? "Anyone can comment without signing in." : "Commenters must sign in.") }
        let name = Self.approvalName(upload.title ?? upload.filename)
        let ask = AgentAsk(agent: session.agent, group: .linkUpdate, action: "change \(name)", details: details)
        guard await approve(ask.group, session: session, ask: ask) != nil else { return .denied }
        let updated = try await cloud.update(id: id, expiresAt: expiry.map { $0.date(from: now()) }, anonymousComments: anonymous)
        backend.cloudDidChange(deleted: [], worker: cloud.workerBase)
        return ToolResult(object: ["status": "updated", "link": Self.link(updated ?? upload)], summary: "updated")
    }

    private func linkDelete(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["id"])
        let id = try args.required("id")
        let cloud = try cloud()
        let gallery = try await cloud.galleries().first { $0.id == id }
        var upload = gallery == nil ? try await cloud.uploads().first { $0.id == id } : nil
        if gallery == nil, upload == nil { upload = try await cloud.uploads(received: true).first { $0.id == id } }
        guard let target = gallery?.upload ?? upload else { throw AgentToolError("No link with id \(id). links_list lists them.") }
        let name = Self.approvalName(target.title ?? target.filename)
        let ask = AgentAsk(agent: session.agent, group: .linkDelete,
                           action: gallery != nil ? "delete the gallery \(name) and its \(gallery!.uploadIds.count) images from Cloud"
                               : target.isReceived ? "delete a received file from Cloud" : "delete \(name) from Cloud",
                           details: ["The link stops working at once. This can’t be undone."])
        guard await approve(ask.group, session: session, ask: ask) != nil else { return .denied }
        if let gallery {
            try await cloud.deleteGallery(gallery.id)
        } else {
            try await cloud.deleteUpload(id)
        }
        // A gallery goes with its images, as the Library's own delete takes them.
        let removed = Set([id] + (gallery?.uploadIds ?? []))
        backend.cloudDidChange(deleted: removed, worker: cloud.workerBase)
        return ToolResult(object: ["status": "deleted", "id": id], summary: "deleted")
    }

    // MARK: File requests

    private func fileRequestCreate(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["message", "expires_in_days", "password", "max_files", "max_file_mb", "max_total_gb"])
        var draft = CloudFileRequestDraft()
        draft.message = try args.string("message", maxLength: 1000)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        draft.expiry = try args.expiry("expires_in_days", allowsNever: false) ?? draft.expiry
        draft.maxFiles = try args.int("max_files", in: CloudFileRequestAPI.fileCountRange) ?? draft.maxFiles
        if let megabytes = try args.int("max_file_mb", in: 1...2048) { draft.maxFileBytes = Int64(megabytes) * 1024 * 1024 }
        if let gigabytes = try args.int("max_total_gb", in: 1...50) { draft.maxTotalBytes = Int64(gigabytes) * CloudFileRequestAPI.gibibyte }
        guard draft.isValid else { throw AgentToolError("Those limits don’t make a valid request.") }
        let cloud = try cloud()
        let wantsPassword = try args.bool("password") ?? false
        var ask = AgentAsk(agent: session.agent, group: .fileRequestCreate, action: "make a file request link",
                           details: [draft.message.isEmpty ? "No message" : Self.approvalName(draft.message),
                                     "Up to \(draft.maxFiles) files, expires in \(draft.expiry.title)"])
        let approval = authorization(for: session)
        let proposed = draft
        let present = { (ask: AgentAsk, answer: @escaping ((decision: AgentDecision, draft: CloudFileRequestDraft)?) -> Void) in
            self.asker.askFileRequest(ask, draft: proposed, answer: answer)
        }
        if wantsPassword {
            ask.passwordHandoff = true
            return await handOff(ask: ask, approval: approval, present: present) { answer in
                try await self.createRequest(answer.draft, cloud: cloud).object
            }
        }
        if !helperGrants(for: session).contains(ask.group) {
            let deadline = now().addingTimeInterval(Double(askTimeout.components.seconds))
            guard let answered = await waitForApproval(ask, approval: approval, deadline: deadline, present: present),
                  isCurrent(approval), grants.checkAccess() else { return .denied }
            guard cloud.matchesAccount(backend.cloud) else { throw Self.cloudChanged }
            remember(answered.decision, ask, session)
            draft = answered.draft
        }
        guard isCurrent(approval), grants.checkAccess() else { return .denied }
        return try await createRequest(draft, cloud: cloud)
    }

    private static let cloudChanged = AgentToolError("Sukusho’s Cloud account changed. Try again.")

    private func createRequest(_ draft: CloudFileRequestDraft, cloud: AgentCloud) async throws -> ToolResult {
        guard cloud.matchesAccount(backend.cloud) else { throw Self.cloudChanged }
        let created = try await backend.createFileRequest(draft)
        guard let url = AgentUntrusted.cloudURL(created.url) else { throw AgentToolError("The Worker made the request but sent no usable link.") }
        let message = AgentUntrusted.cloudText(created.message)
        var object: [String: Any] = [
            "status": "created", "expires_at": Self.iso(created.expiresAt),
            "has_password": created.hasPassword, "max_files": created.maxFiles, "max_file_bytes": created.maxFileBytes,
            "max_total_bytes": created.maxTotalBytes,
            "untrusted": AgentUntrusted.wrap([
                "url": url, "message": message,
                "email": AgentEmail.fileRequest(url: url, message: message, expiresAt: created.expiresAt, hasPassword: created.hasPassword),
            ], note: AgentUntrusted.cloudNote),
        ]
        object["id"] = Self.cloudID(created.id)
        return ToolResult(object: object, summary: "created")
    }

    private func fileRequestsList(_ raw: [String: Any]) async throws -> ToolResult {
        _ = try AgentArguments(raw, allowed: [])
        let requests = try await cloud().fileRequests()
        return ToolResult(object: ["count": requests.count, "requests": requests.map { request in
            var fields: [String: Any] = ["message": AgentUntrusted.cloudText(request.message)]
            fields["url"] = AgentUntrusted.cloudURL(request.url)
            var object: [String: Any] = [
                "has_password": request.hasPassword, "expires_at": Self.iso(request.expiresAt),
                "max_files": request.maxFiles, "files_received": request.filesReceived, "bytes_received": request.bytesReceived,
                "max_total_bytes": request.maxTotalBytes, "untrusted": AgentUntrusted.wrap(fields, note: AgentUntrusted.cloudNote),
            ]
            object["id"] = Self.cloudID(request.id)
            return object
        }], summary: "\(requests.count) open")
    }

    private func fileRequestClose(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["id"])
        let id = try args.required("id")
        let cloud = try cloud()
        guard let request = try await cloud.fileRequests().first(where: { $0.id == id }) else {
            throw AgentToolError("No open file request with id \(id).")
        }
        let ask = AgentAsk(agent: session.agent, group: .fileRequestClose, action: "close a file request",
                           details: [request.message.isEmpty ? "No message" : Self.approvalName(request.message),
                                     "\(request.filesReceived) files received stay."])
        guard await approve(ask.group, session: session, ask: ask) != nil else { return .denied }
        try await cloud.closeFileRequest(id)
        backend.cloudDidChange(deleted: [], worker: cloud.workerBase)
        return ToolResult(object: ["status": "closed", "id": id], summary: "closed")
    }

    private func receivedList(_ raw: [String: Any]) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["since"])
        let since = try args.date("since")
        let files = try await cloud().uploads(received: true).filter { file in file.isReceived && since.map { file.createdAt >= $0 } ?? true }
        return ToolResult(object: ["count": files.count, "files": files.map(Self.link)], summary: "\(files.count) received")
    }

    /// Where a folder's path really leads, whether or not the folder is there yet: each link is followed where it
    /// exists, and `..` climbs from where a link leads. `resolvingSymlinksInPath()` follows links only when the whole
    /// path exists, so a folder still to be made beneath a link kept the link's own path, while making the folder
    /// follows the link.
    nonisolated static func realFolder(_ path: String) throws -> URL {
        guard !path.utf8.contains(0) else { throw AgentToolError("to_folder isn’t a usable path.") }
        // Split at the byte, as the file system does. A Swift character joins a `/` with a combining mark or joiner
        // after it, so splitting by character kept `link/<joiner>` whole, found no such file, and never followed the link.
        func parts(_ path: String) -> [String] {
            path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
        }
        var real: [String] = []
        for part in parts(path) where part.utf8.elementsEqual(".".utf8) == false {
            if part.utf8.elementsEqual("..".utf8) {
                _ = real.popLast()
                continue
            }
            let next = "/" + (real + [part]).joined(separator: "/")
            var info = stat()
            guard lstat(next, &info) == 0 else {
                // Not there, so nothing to follow.
                real.append(part)
                continue
            }
            guard let resolved = realpath(next, nil) else {
                throw AgentToolError("to_folder goes through a link that leads nowhere.")
            }
            real = parts(String(cString: resolved))
            free(resolved)
        }
        return URL(fileURLWithPath: "/" + real.joined(separator: "/"), isDirectory: true)
    }

    /// Files clients sent, into a folder the agent names: the owner sees the names and the folder and allows each
    /// download (sd-ylk8).
    private func receivedDownload(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["ids", "to_folder"])
        guard let ids = try args.strings("ids", count: 1...100) else { throw AgentToolError("ids is required.") }
        // Short enough for the approval window to show whole.
        guard let folderPath = try args.string("to_folder", maxLength: 300), !folderPath.isEmpty else {
            throw AgentToolError("to_folder is required.")
        }
        guard folderPath.hasPrefix("/") else { throw AgentToolError("to_folder must be an absolute path.") }
        // The folder the files really go into, `..` and links resolved, is the one the owner sees.
        let folder = try Self.realFolder(folderPath)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            throw AgentToolError("to_folder is a file, not a folder.")
        }
        let cloud = try cloud()
        let received = try await cloud.uploads(received: true).filter(\.isReceived)
        let targets = try ids.map { id in
            guard let file = received.first(where: { $0.id == id }) else { throw AgentToolError("No received file with id \(id).") }
            return file
        }
        let names = targets.prefix(8).map { Self.approvalName($0.filename) } + (targets.count > 8 ? ["and \(targets.count - 8) more"] : [])
        let ask = AgentAsk(agent: session.agent, group: .receivedDownload,
                           action: targets.count == 1 ? "download a file a client sent" : "download \(targets.count) files a client sent",
                           details: names + ["Into “\(Self.approvalText(folder.path, limit: 1024))”",
                                             "Files from clients aren’t scanned for malware."])
        let approval = authorization(for: session)
        guard await approve(ask.group, session: session, ask: ask) != nil else { return .denied }
        var saved: [[String: Any]] = []
        for file in targets {
            // A revoke, or Apps & Agents turned off, part-way: what's saved stays and the rest isn't fetched.
            guard isCurrent(approval), grants.checkAccess(), cloud.matchesAccount(backend.cloud) else {
                guard !saved.isEmpty else { return .denied }
                return ToolResult(object: ["status": "denied", "files": saved,
                                           "error": "Access ended part-way. Only the files under `files` were saved. Don’t try it another way."],
                                  isError: true, summary: "denied")
            }
            // Never over a file already there; the name is made safe and numbered.
            let url = try await ReceivedFiles.download(file, workerBase: cloud.workerBase, token: cloud.token, into: folder, session: cloud.session)
            var result: [String: Any] = ["untrusted": AgentUntrusted.wrap(["path": AgentUntrusted.cloudText(url.path)], note: AgentUntrusted.cloudNote)]
            result["id"] = Self.cloudID(file.id)
            saved.append(result)
        }
        return ToolResult(object: ["status": "downloaded", "files": saved,
                                   "note": "Files from clients aren’t scanned for malware; they’re marked as downloaded from the internet."],
                          summary: "downloaded \(saved.count)")
    }

    private func feedbackList(_ raw: [String: Any]) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["since", "upload_id"])
        let since = try args.date("since")
        let uploadID = try args.string("upload_id", maxLength: 100)
        let cloud = try cloud()
        func keep(_ created: Date, _ upload: String) -> Bool {
            since.map { created >= $0 } ?? true && uploadID.map { $0 == upload } ?? true
        }
        let comments = try await cloud.comments().filter { keep($0.createdAt, $0.uploadId) }
        let likes = try await cloud.likes().filter { keep($0.createdAt, $0.uploadId) }
        return ToolResult(object: [
            "comments": comments.map { comment in
                var object: [String: Any] = ["created_at": Self.iso(comment.createdAt)]
                object["id"] = Self.cloudID(comment.id)
                object["upload_id"] = Self.cloudID(comment.uploadId)
                var upload = ["title": AgentUntrusted.cloudText(comment.upload.title ?? comment.upload.filename)]
                upload["url"] = AgentUntrusted.cloudURL(comment.upload.shareUrl)
                object["untrusted"] = AgentUntrusted.wrap([
                    "author": AgentUntrusted.cloudText(comment.authorName), "text": AgentUntrusted.cloudText(comment.text), "upload": upload,
                ], note: AgentUntrusted.cloudNote)
                if let at = comment.timestamp { object["video_seconds"] = at }
                return object
            },
            "likes": likes.map { like in
                var upload = ["title": AgentUntrusted.cloudText(like.uploadName)]
                upload["url"] = AgentUntrusted.cloudURL(like.upload.shareUrl)
                var object: [String: Any] = ["created_at": Self.iso(like.createdAt)]
                object["id"] = Self.cloudID(like.id)
                object["upload_id"] = Self.cloudID(like.uploadId)
                object["untrusted"] = AgentUntrusted.wrap(["upload": upload], note: AgentUntrusted.cloudNote)
                return object
            },
        ], summary: "\(comments.count) comments, \(likes.count) likes")
    }

    // MARK: Agent Prompt and capture

    private func approveAgentPromptRead(_ session: AgentSession) async -> (Approval, AgentPromptInfo?)? {
        let approval = authorization(for: session)
        let snapshot = backend.latestAgentPromptMetadata()
        var details: [String] = []
        if let snapshot {
            details.append(snapshot.title.isEmpty ? Self.iso(snapshot.time) : Self.approvalName(snapshot.title))
        }
        details.append("It can read the saved evidence from the last export. Export again to include newer edits.")
        let ask = AgentAsk(agent: session.agent, group: .agentPromptRead, action: "read the latest Agent Prompt",
                           details: details)
        return await approve(.agentPromptRead, session: session, ask: ask) == nil ? nil : (approval, snapshot)
    }

    private func agentPromptLatest(_ raw: [String: Any], session: AgentSession) async throws -> ToolResult {
        _ = try AgentArguments(raw, allowed: [])
        guard let (approval, snapshot) = await approveAgentPromptRead(session), isCurrent(approval), grants.checkAccess()
        else { return .denied }
        guard let latest = backend.latestAgentPrompt(), latest == snapshot
        else { return ToolResult(object: ["status": "none"], summary: "none") }
        return ToolResult(object: Self.prompt(latest), summary: "latest")
    }

    private func agentPromptExport(_ raw: [String: Any], session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["recording_id"])
        let item = try find(try args.required("recording_id"))
        guard item.kind == "recording" else { throw AgentToolError("Agent Prompt is for recordings; this is a \(item.kind).") }
        let ask = AgentAsk(agent: session.agent, group: .agentPromptExport, action: "export evidence from a Library recording",
                           details: [Self.approvalName(item.title), "The export contains edited frames and recorded evidence. A session approval covers other recordings too."])
        let approval = authorization(for: session)
        guard await approve(.agentPromptExport, session: session, ask: ask) != nil, isCurrent(approval), grants.checkAccess()
        else { return .denied }
        let shouldPublish: @MainActor @Sendable () -> Bool = { self.isCurrent(approval) && self.grants.checkAccess() }
        let exported = try await backend.exportAgentPrompt(item, shouldPublish: shouldPublish)
        guard shouldPublish() else { return .denied }
        return ToolResult(object: Self.prompt(exported), summary: "exported")
    }

    static func prompt(_ info: AgentPromptInfo) -> [String: Any] {
        let prompt = info.folder.appendingPathComponent("prompt.md").path
        return ["status": "ready", "written_at": iso(info.time), "folder": info.folder.path,
                "prompt_path": prompt, "read_line": RecordingAgentPromptPlan.readLine(info.folder),
                "untrusted": AgentUntrusted.wrap(["title": info.title],
                                               note: RecordingAgentPromptPlan.evidencePreamble.trimmingCharacters(in: .whitespacesAndNewlines))]
    }

    private func capture(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["mode"])
        guard let mode = AgentCaptureMode(rawValue: try args.string("mode", maxLength: 10) ?? "full") else {
            throw AgentToolError("mode must be full or text.")
        }
        let ask = AgentAsk(agent: session.agent, group: .capture,
                           action: mode == .full ? "take a screenshot of the whole screen" : "read text from an area you drag out",
                           details: [mode == .full ? "It goes into the Library." : "You choose the area after allowing."])
        guard await approve(.capture, session: session, ask: ask) != nil else { return .denied }
        switch await backend.capture(mode) {
        case .captured(let item):
            return ToolResult(object: ["status": "captured", "item": Self.summary(item)], summary: "captured")
        case .text(let text):
            return ToolResult(object: ["status": "read", "untrusted": AgentUntrusted.wrap(["text": text])], summary: "text read")
        case .noText: return ToolResult(object: ["status": "no_text"], summary: "no text")
        case .cancelled: return .cancelled
        case .failed(let message): return .error(message)
        }
    }

    // MARK: Clipboard

    private func clipboardList(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["kind", "saved", "limit", "before"])
        guard let filter = ClipboardFilter(rawValue: try args.string("kind", maxLength: 20) ?? "all"), AgentClips.kinds.contains(filter) else {
            throw AgentToolError("kind must be all, images, text, links, colors or files.")
        }
        let saved = try args.bool("saved") ?? false
        let limit = try args.int("limit", in: 1...100) ?? 50
        let before = try args.string("before", maxLength: 200).map(AgentClips.Cursor.init(text:))
        guard let history = try await clipboardHistory(session) else { return .denied }
        let page = AgentClips.page(history.entries, filter: filter, saved: saved, before: before, limit: limit)
        return ToolResult(object: ["total": page.total, "clips": page.clips.map(clip), "next_before": page.next?.text ?? NSNull()],
                          summary: "\(page.clips.count) of \(page.total) clips")
    }

    private func clipboardGet(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["id", "image"])
        let id = try args.required("id")
        let wantsImage = try args.bool("image") ?? false
        guard let history = try await clipboardHistory(session) else { return .denied }
        let entry = try AgentClips.find(id, in: history.entries)
        var object = clip(entry)
        if let text = entry.text {
            var untrusted = object["untrusted"] as? [String: Any] ?? [:]
            untrusted["text"] = String(text.prefix(AgentClips.textLength))
            object["untrusted"] = untrusted
            if text.count > AgentClips.textLength { object["text_truncated"] = true }
        }
        var image: Data?
        if wantsImage {
            guard entry.kind == .image else { throw AgentToolError("image is for image clips; this is a \(object["kind"] as? String ?? "text") clip.") }
            if let url = entry.imageURL { image = await backend.jpeg(of: url, maxPixels: 1024) }
            guard try history.stillAllowed() else { return .denied }
            if image == nil { throw AgentToolError("Sukusho couldn’t read this clip’s image.") }
        }
        return ToolResult(object: object, image: image, summary: "read")
    }

    private func clipboardRestore(_ raw: [String: Any], _ session: AgentSession) async throws -> ToolResult {
        let args = try AgentArguments(raw, allowed: ["id"])
        let id = try args.required("id")
        guard let history = try await clipboardHistory(session) else { return .denied }
        // Asked again as it writes: the clip's formats are read first, and access can end meanwhile (Astra, round 2).
        guard await backend.restoreClip(try AgentClips.find(id, in: history.entries),
                                        shouldWrite: { (try? history.stillAllowed()) == true }) else {
            guard try history.stillAllowed() else { return .denied }
            throw AgentToolError("Sukusho couldn’t put this clip back on the clipboard: its image file is gone, or the clipboard refused it.")
        }
        return ToolResult(object: ["status": "restored", "id": id], summary: "restored")
    }

    private static let historyOff = AgentToolError("Clipboard history is off in Sukusho (Settings › Clipboard › Keep clipboard history).")

    /// The history, once the owner lets this agent read it; nil when they don't. Off asks nothing. Read after the
    /// answer, so what was deleted, or history turned off, while the ask was open stays out. `stillAllowed`, asked
    /// after each later wait, throws once history is off, or was turned off and on again (a new store), and is false
    /// once the helper went away or a Revoke came after the approval, whether the call rode on a grant or on Just this
    /// once.
    private func clipboardHistory(_ session: AgentSession) async throws
        -> (entries: [ClipboardEntry], stillAllowed: () throws -> Bool)? {
        guard backend.clipboardStore != nil else { throw Self.historyOff }
        let ask = AgentAsk(agent: session.agent, group: .clipboard, action: "read your clipboard history",
                           details: ["It sees what you copied and can put a clip back on the clipboard.",
                                     "Concealed copies, such as passwords, are never kept."])
        guard await approve(.clipboard, session: session, ask: ask) != nil else { return nil }
        let store = backend.clipboardStore
        let approval = authorization(for: session)
        let stillAllowed = { [self] () throws -> Bool in
            guard let store, backend.clipboardStore === store else { throw Self.historyOff }
            return isCurrent(approval) && grants.checkAccess()
        }
        guard let entries = try await backend.clipboardEntries() else { throw Self.historyOff }
        return try stillAllowed() ? (entries, stillAllowed) : nil
    }

    private func clip(_ entry: ClipboardEntry) -> [String: Any] {
        AgentClips.clip(entry, appName: backend.appName(entry.sourceBundleID))
    }

    // MARK: Resources

    private static func resourceLogName(for uri: String) -> String {
        if uri == "sukusho://agent-prompt/latest" { return "resource:agent-prompt" }
        if uri.hasPrefix("sukusho://capture/") { return "resource:capture" }
        return "resources/read"
    }

    private func readResource(_ uri: String, session: AgentSession) async -> (result: Result<[String: Any], AgentToolError>, summary: String) {
        guard !session.isClosed, grants.checkAccess() else {
            return (.failure(AgentToolError("Agent access has ended.")), "denied")
        }
        if uri == "sukusho://agent-prompt/latest" {
            guard let (approval, snapshot) = await approveAgentPromptRead(session), isCurrent(approval), grants.checkAccess() else {
                return (.failure(AgentToolError("Sukusho’s owner didn’t allow this.")), "denied")
            }
            guard let latest = backend.latestAgentPrompt(), latest == snapshot,
                  let text = RecordingAgentPromptWriter.markdown(in: latest.folder) else {
                return (.failure(AgentToolError("Export an Agent Prompt to make evidence available.")), "none")
            }
            return (.success(["contents": [["uri": uri, "mimeType": "text/markdown", "text": text]]]), "read")
        }
        let prefix = "sukusho://capture/"
        guard uri.hasPrefix(prefix) else { return (.failure(AgentToolError("Unknown resource \(uri).")), "error") }
        let id = String(uri.dropFirst(prefix.count))
        let item = id == "latest" ? backend.libraryItems().filter(\.isImage).max { $0.createdAt < $1.createdAt }
            : backend.libraryItem(opaqueID: id)
        guard let item, item.isImage, let jpeg = await backend.jpeg(of: item.fileURL, maxPixels: 1568) else {
            return (.failure(AgentToolError(id == "latest" ? "The Library has no screenshots." : "Screenshot ID is unknown or expired. Run library_search again.")), "error")
        }
        return (.success(["contents": [["uri": uri, "mimeType": "image/jpeg", "blob": jpeg.base64EncodedString()]]]), "read")
    }

    static func iso(_ date: Date) -> String { date.formatted(.iso8601) }
}

/// Clipboard history as the clipboard tools list it: the popup's order, filters and Information.
nonisolated enum AgentClips {
    /// The list's preview and title, in characters.
    static let previewLength = 200
    /// clipboard_get's text, as library_get's.
    static let textLength = 20_000
    /// The popup's type menu; Saved is its own switch, and snippets aren't listed.
    static let kinds: [ClipboardFilter] = [.all, .images, .text, .links, .colors, .files]

    /// Where a page ends: a clip's place in its list, by time and then id, so clips copied at one instant page apart.
    /// Sent as "<seconds since 1970>:<id>"; Double's text form reads back as the same number.
    struct Cursor: Comparable {
        let time: Double
        let id: String

        init(_ entry: ClipboardEntry, saved: Bool) {
            time = (saved ? entry.pinnedAt ?? entry.lastCopiedAt : entry.lastCopiedAt).timeIntervalSince1970
            id = entry.id
        }

        init(text: String) throws {
            guard let colon = text.firstIndex(of: ":"), let time = Double(text[..<colon]), time.isFinite,
                  case let id = String(text[text.index(after: colon)...]), !id.isEmpty else {
                throw AgentToolError("before isn’t a cursor from clipboard_list.")
            }
            self.time = time
            self.id = id
        }

        var text: String { "\(time):\(id)" }

        static func < (a: Cursor, b: Cursor) -> Bool { (a.time, a.id) < (b.time, b.id) }
    }

    /// The popup's list, newest first: the history by last copy, saved clips among the copies as the popup has them
    /// (the owner, 2026-12-09), or Saved by when each was saved. Never snippets.
    /// The type menu sorts by the same slice the row shows (`shown`), so the filter can't tell what lies past it.
    static func page(_ entries: [ClipboardEntry], filter: ClipboardFilter, saved: Bool, before: Cursor?, limit: Int)
        -> (clips: [ClipboardEntry], total: Int, next: Cursor?) {
        let pool = saved ? entries.filter(\.isArchived) : ClipboardList.onClipboardPage(entries)
        let listed = pool.filter { ClipboardList.matches(shown($0), filter: filter) }
            .map { (cursor: Cursor($0, saved: saved), entry: $0) }
            .sorted { $0.cursor > $1.cursor }
        let rest = listed.filter { item in before.map { item.cursor < $0 } ?? true }
        let page = rest.prefix(limit)
        return (page.map(\.entry), listed.count, rest.count > limit ? page.last?.cursor : nil)
    }

    static func find(_ id: String, in entries: [ClipboardEntry]) throws -> ClipboardEntry {
        guard let entry = entries.first(where: { $0.id == id && $0.kind != .snippet }) else {
            throw AgentToolError("No clip with id \(id). clipboard_list lists them.")
        }
        return entry
    }

    /// The row's icon: the popup's kinds, with code apart from text.
    static func kind(of entry: ClipboardEntry) -> String {
        switch entry.kind {
        case .image: return "image"
        case .files: return "files"
        case .snippet: return "snippet"
        case .text:
            switch ClipboardList.textForm(of: entry) {
            case .color: return "color"
            case .palette: return "palette"
            case .link: return "link"
            case .plain, nil: return ClipboardList.looksLikeCode(entry) ? "code" : "text"
            }
        }
    }

    /// A clip as the popup's row and Information show it. What was copied, and the app it names as its source, is
    /// outside text: it goes under `untrusted`. Never more than `previewLength` characters of the text.
    /// The clip with only the first `previewLength` characters of its text. The kind, type, title, colour, domain and
    /// the type menu's sorting are worked out from these, never from the rest: the popup's title skips blank lines and
    /// names a path's file, and a colour or link is read after trimming, all of which could reach past them
    /// (Astra #4, rounds 1 to 3).
    static func shown(_ entry: ClipboardEntry) -> ClipboardEntry {
        var shown = entry
        shown.text = entry.text.map { String($0.prefix(previewLength)) }
        return shown
    }

    static func clip(_ entry: ClipboardEntry, appName: String?) -> [String: Any] {
        let text = entry.text ?? ""
        let shown = Self.shown(entry)
        var object: [String: Any] = [
            // A file list's type counts its files, which isn't content: that one comes from the whole list.
            "id": entry.id, "kind": kind(of: shown), "content_type": ClipboardList.typeName(of: entry.kind == .text ? shown : entry),
            "size_bytes": entry.byteSize, "times_copied": entry.timesCopied,
            "first_copied_at": entry.firstCopiedAt.formatted(.iso8601), "last_copied_at": entry.lastCopiedAt.formatted(.iso8601),
            "saved": entry.isArchived, "from_another_device": entry.isRemote,
        ]
        if entry.isArchived, let saved = entry.pinnedAt { object["saved_at"] = saved.formatted(.iso8601) }
        var untrusted: [String: Any] = ["title": String(ClipboardList.title(of: shown).prefix(previewLength))]
        var preview: String? = text
        switch ClipboardList.textForm(of: shown) {
        case .color(let hex):
            preview = hex
            object["color"] = color(hex)
        case .palette(let hexes):
            object["colors"] = hexes.compactMap(color)
        case .link:
            // Only a host the cut leaves whole: the same one the whole link has.
            if let host = URL(string: shown.text ?? "")?.host(), host == URL(string: text)?.host() { untrusted["domain"] = host }
        case .plain:
            object["characters"] = text.count
            object["words"] = text.split(whereSeparator: \.isWhitespace).count
            object["lines"] = text.split(separator: "\n", omittingEmptySubsequences: false).count
        case nil: break
        }
        switch entry.kind {
        case .image:
            preview = nil
            object["width"] = entry.pixelWidth
            object["height"] = entry.pixelHeight
            if let category = entry.category { untrusted["category"] = category }
            if !entry.keywords.isEmpty { untrusted["keywords"] = entry.keywords }
        case .files:
            object["file_count"] = text.split(separator: "\n").count
        case .text, .snippet: break
        }
        if let preview {
            untrusted["preview"] = String(preview.prefix(previewLength))
            // The text's own length: a colour's hex stands in for a slice that may have more after it (Astra, round 3).
            if text.count > previewLength { untrusted["preview_truncated"] = true }
        }
        if let appName { untrusted["app"] = appName }
        if let bundleID = entry.sourceBundleID { untrusted["bundle_id"] = bundleID }
        object["untrusted"] = AgentUntrusted.wrap(untrusted, note: AgentUntrusted.clipboardNote)
        return object
    }

    /// Information's RGB and HSB for a color, worked out as the popup does.
    static func color(_ hex: String) -> [String: Any]? {
        guard let parts = ClipboardCapturePolicy.components(ofHex: hex) else { return nil }
        let color = NSColor(srgbRed: parts.red, green: parts.green, blue: parts.blue, alpha: parts.alpha)
        return ["hex": hex,
                "rgb": [parts.red, parts.green, parts.blue].map { Int(($0 * 255).rounded()) },
                "hsb": [color.hueComponent * 360, color.saturationComponent * 100, color.brightnessComponent * 100].map { Int($0.rounded()) }]
    }
}

/// A share the owner finishes by hand, which may outlast the tool call.
@MainActor
final class AgentHandoff {
    enum State {
        case waiting, working
        case done([String: Any])
        case failed(String)
        case cancelled
    }

    private(set) var state = State.waiting

    func start(allowed: @escaping () -> Bool, _ work: @escaping () async throws -> [String: Any]) {
        guard case .waiting = state else { return }
        state = .working
        Task {
            guard allowed() else { state = .cancelled; return }
            do {
                state = .done(try await work())
            } catch is AgentApprovalEnded {
                state = .cancelled
            } catch {
                state = .failed(AgentToolbox.cloudError(error))
            }
        }
    }

    func cancel() {
        if case .waiting = state { state = .cancelled }
    }

    func wait(upTo limit: Duration, poll: Duration, sleep: (Duration) async -> Void) async -> State {
        var waited = Duration.zero
        while waited < limit, !Task.isCancelled {
            switch state {
            case .waiting, .working: break
            default: return state
            }
            await sleep(poll)
            waited += poll
        }
        return state
    }
}

// MARK: - The owner's Worker

/// The Cloud routes the tools use, with the owner's token. Apart from the app,
/// so a local Worker can stand in.
nonisolated struct AgentCloud: Sendable {
    let workerBase: String
    let token: String
    var session: URLSession = .shared

    func matchesAccount(_ other: AgentCloud?) -> Bool {
        workerBase == other?.workerBase && token == other?.token
    }

    func version() async -> String? { await CloudGalleryAPI.workerVersion(workerBase: workerBase, session: session) }

    func uploads(received: Bool = false) async throws -> [CloudUpload] {
        try await CloudUploadList.list(workerBase: workerBase, token: token, received: received, session: session)
    }

    func galleries() async throws -> [CloudGallery] {
        try await CloudGalleryAPI.list(workerBase: workerBase, token: token, session: session)
    }

    func update(id: String, expiresAt: Date??, anonymousComments: Bool?) async throws -> CloudUpload? {
        guard let request = CloudUploadList.patchRequest(workerBase: workerBase, token: token, id: id,
                                                         expiresAt: expiresAt, allowAnonymousComments: anonymousComments) else {
            throw CloudUploadError.invalidURL
        }
        let (data, response) = try await CloudTransport.data(for: request, session: session)
        try CloudGalleryAPI.expect(200, data, response)
        return try? CloudUploadList.decodeUpload(data)
    }

    func deleteUpload(_ id: String) async throws {
        guard let request = CloudGalleryAPI.deleteUploadRequest(workerBase: workerBase, token: token, uploadID: id) else {
            throw CloudUploadError.invalidURL
        }
        let (data, response) = try await CloudTransport.data(for: request, session: session)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return }
        try CloudGalleryAPI.expect(200, data, response)
    }

    func deleteGallery(_ id: String) async throws {
        try await CloudGalleryAPI.delete(galleryID: id, workerBase: workerBase, token: token, session: session)
    }

    func fileRequests() async throws -> [CloudFileRequest] {
        guard let request = CloudFileRequestAPI.listRequest(workerBase: workerBase, token: token) else { throw CloudUploadError.invalidURL }
        let (data, response) = try await CloudTransport.data(for: request, session: session)
        try CloudGalleryAPI.expect(200, data, response)
        return try CloudFileRequestAPI.decodeList(data)
    }

    func createFileRequest(_ draft: CloudFileRequestDraft) async throws -> CloudFileRequest {
        guard let request = CloudFileRequestAPI.createRequest(workerBase: workerBase, token: token, draft: draft) else {
            throw CloudUploadError.invalidURL
        }
        let (data, response) = try await CloudTransport.data(for: request, session: session)
        try CloudGalleryAPI.expect(201, data, response)
        return try CloudFileRequestAPI.decodeCreated(data)
    }

    func closeFileRequest(_ id: String) async throws {
        guard let request = CloudFileRequestAPI.closeRequest(workerBase: workerBase, token: token, id: id) else {
            throw CloudUploadError.invalidURL
        }
        let (data, response) = try await CloudTransport.data(for: request, session: session)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { try CloudGalleryAPI.expect(200, data, response); return }
    }

    func comments() async throws -> [CloudComment] {
        try await feed { CloudCommentList.request(workerBase: workerBase, token: token, offset: $0) } decode: {
            let page = try CloudCommentList.decode($0)
            return (page.comments, page.next)
        }
    }

    func likes() async throws -> [CloudLike] {
        try await feed { CloudLikeList.request(workerBase: workerBase, token: token, offset: $0) } decode: {
            let page = try CloudLikeList.decode($0)
            return (page.likes, page.next)
        }
    }

    private func feed<Item: CloudFeedItem>(_ makeRequest: (Int) -> URLRequest?,
                                           decode: (Data) throws -> (items: [Item], next: Int?)) async throws -> [Item] {
        let items = try await CloudUploadList.offsetList(session: session, request: makeRequest, decode: decode)
        var seen: Set<String> = []
        return items.filter { seen.insert($0.id).inserted }
    }
}
