//
//  AgentAccessApp.swift
//  Screendrop
//
//  Agent access inside the app: the switch in Settings › Apps & Agents, the socket
//  while it's on, the tools' work through the Library's own code, and the
//  windows that ask the owner.
//

import AppKit
import SwiftUI

@MainActor
@Observable
final class AgentAccess {
    static let shared = AgentAccess()
    /// Passed by the helper when it starts the app, which then stays in the menu bar.
    static let launchArgument = "--agent-launch"

    let grants: AgentGrantStore
    let log = AgentActivityLog(fileURL: ScreendropStorage.applicationSupportDirectory.appendingPathComponent("Agent Activity.json"))
    @ObservationIgnored let server: AgentAccessServer
    private(set) var errorMessage: String?
    /// The latest connection Sukusho turned away, and why.
    private(set) var lastRefusal: String?

    var isEnabled: Bool {
        get { grants.isEnabled }
        set {
            grants.setEnabled(newValue)
            apply()
        }
    }

    var needsReapproval: Bool { grants.needsReapproval }

    static var socketPath: String {
        ScreendropStorage.applicationSupportDirectory.appendingPathComponent("mcp.sock").path
    }

    /// What Claude Code needs to add Sukusho.
    var addCommand: String { "claude mcp add sukusho -- '\(AgentPeerPolicy.helperURL.path.replacingOccurrences(of: "'", with: "'\\''"))'" }

    private init() {
        grants = AgentGrantStore(
            storage: .protectedFile(in: AgentAuthorizationStorage.appContainer, named: "Agent Authorization.json"),
            legacyDefaults: .standard
        )
        let toolbox = AgentToolbox(backend: AgentLiveBackend(), asker: AgentApprovalPresenter(), grants: grants, log: log)
        server = AgentAccessServer(toolbox: toolbox)
        server.onRefusal = { [weak self] reason in self?.lastRefusal = reason }
        grants.onStorageFailure = { [weak self] in self?.apply() }
    }

    func start() { apply() }

    private func apply() {
        guard isEnabled else {
            server.stop()
            errorMessage = grants.storageFailed ? "Sukusho couldn’t access protected agent permissions. Agent access is off." : nil
            return
        }
        guard !server.isRunning else { return }
        do {
            try server.start(path: Self.socketPath, policy: .current())
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stop() { server.stop() }
}

// MARK: - The Library's own code

@MainActor
final class AgentLiveBackend: AgentBackend {
    var cloud: AgentCloud? {
        CloudUploader.shared.ownerAccess.map { AgentCloud(workerBase: $0.workerBase, token: $0.token) }
    }

    /// What a share that skips Share Options gets, as the shake shelf's Option-drop does.
    var defaultShare: AgentShareSettings {
        let saved = CloudUploadOptions.savedDefaults
        return AgentShareSettings(title: nil, expiry: saved.expiry, comments: saved.socialEnabled,
                                  anonymousComments: saved.allowAnonymousComments)
    }

    func libraryItems() -> [AgentItem] {
        CaptureLibraryModel.shared.items.map(Self.item)
    }

    /// The owner's name, else the date; a model's title (shown only while the owner hasn't named it) apart.
    static func item(_ item: CaptureLibraryItem) -> AgentItem {
        let index = CaptureLibraryIndex.shared
        let current = index.currentEntry(for: item)
        return AgentItem(id: item.id, title: item.customName ?? CaptureLibraryItem.dateTitle(item.createdAt),
                  modelTitle: item.customName == nil ? index.visibleInsight(for: item)?.title : nil,
                  kind: item.session != nil ? "recording" : item.isVideo ? "video" : "screenshot",
                  createdAt: item.createdAt, width: item.pixelWidth, height: item.pixelHeight, duration: item.duration,
                  tags: item.tags, source: item.source, cloudURL: item.cloudURL, fileURL: item.fileURL,
                  foldedText: ScreendropPreferences.libraryReadsText ? current.map(CaptureLibraryIndex.fold) : nil)
    }

    /// The Open With path: a copy in History, then the Library's next scan lists it.
    func addImages(_ files: [URL], title: String?, tags: [String]) async -> [AgentItem] {
        var ids: [UUID] = []
        for file in files {
            let imported = ScreenshotHistoryStore.shared.importScreenshot(from: file, title: file.deletingPathExtension().lastPathComponent)
            guard imported != file, let row = ScreenshotHistoryStore.shared.item(for: imported) else { continue }
            ids.append(row.id)
        }
        if let title { for id in ids { ScreenshotHistoryStore.shared.rename(id: id, to: title) } }
        for tag in tags { ScreenshotHistoryStore.shared.setTag(tag, applied: true, ids: Set(ids)) }
        return await listed(ids.map(\.uuidString))
    }

    /// The Library's items with these IDs, once a scan has listed them all.
    private func listed(_ ids: [String]) async -> [AgentItem] {
        CaptureLibraryModel.shared.refresh()
        for _ in 0..<50 {
            let items = Dictionary(CaptureLibraryModel.shared.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if ids.allSatisfy({ items[$0] != nil }) { return ids.compactMap { items[$0].map(Self.item) } }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let items = CaptureLibraryModel.shared.items
        return ids.compactMap { id in items.first { $0.id == id }.map(Self.item) }
    }

    func text(of item: AgentItem) -> String? {
        guard ScreendropPreferences.libraryReadsText,
              let capture = CaptureLibraryModel.shared.items.first(where: { $0.id == item.id }),
              let entry = CaptureLibraryIndex.shared.currentEntry(for: capture) else { return nil }
        let text = entry.displayParagraphs.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    func jpeg(of url: URL, maxPixels: Int) async -> Data? {
        await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let thumbnail = try? CloudGalleryAPI.thumbnail(of: url, maxPixels: maxPixels) else { return nil }
            return thumbnail.jpeg
        }.value
    }

    /// The Library's Share to Cloud path, without copying the link: the agent gets it.
    func shareOne(_ item: AgentItem, settings: AgentShareSettings, shouldUpload: () -> Bool) async throws -> AgentShareResult {
        guard let library = CaptureLibraryModel.shared.items.first(where: { $0.id == item.id }) else {
            throw AgentToolError("The capture is gone from the Library.")
        }
        if let session = library.session, library.historyIDs.isEmpty {
            _ = await ScreenshotHistoryStore.shared.importRecordingSession(session)
        }
        let id = library.historyIDs.first ?? ScreenshotHistoryStore.shared.items.first {
            $0.recordingSessionPath == library.session?.directoryURL.standardizedFileURL.path
        }?.id ?? UUID()
        guard shouldUpload() else { throw AgentApprovalEnded() }
        let result = try await CloudUploader.shared.upload(
            itemID: id, fileURL: library.fileURL, title: settings.title, titleIsSuggested: settings.titleIsSuggested,
            socialEnabled: settings.comments,
            expiresAt: settings.expiry.date(), allowAnonymousComments: settings.anonymousComments,
            password: settings.password, encrypt: settings.encrypted)
        ScreenshotHistoryStore.shared.setLibraryCloudURL(id: id, cloudURL: result.url)
        CaptureLibraryModel.shared.refresh()
        if result.omitsNarration, settings.messageUsesNarration, settings.message != nil {
            CloudShareLinks.showOmittedDraftNotice()
        }
        let image = item.isImage && settings.password == nil && !settings.encrypted
        return AgentShareResult(id: result.id, url: result.url,
                                title: result.sharedTitle ?? item.shownTitle,
                                expiresAt: result.expiryIgnored ? nil : settings.expiry.date(), hasPassword: settings.password != nil,
                                thumbnailURL: image ? cloud.map { $0.workerBase + "/api/image/" + result.id } : nil,
                                isGallery: false, omitsNarration: result.omitsNarration)
    }

    /// The Library's gallery path.
    func shareGallery(_ items: [AgentItem], settings: AgentShareSettings,
                      shouldUpload: @MainActor @Sendable () -> Bool) async throws -> AgentShareResult {
        guard shouldUpload() else { throw AgentApprovalEnded() }
        guard let share = CloudGalleryShare.configured() else { throw CloudUploadError.notConfigured }
        // Each image is named as its Library card is, as the Library's gallery share names them.
        let shared = try await share.share(items.map { CloudGalleryShare.Image(fileURL: $0.fileURL, title: $0.shownTitle) },
                                           settings: .init(title: settings.title, expiresAt: settings.expiry.date(), password: settings.password,
                                                           socialEnabled: settings.comments, allowAnonymousComments: settings.anonymousComments),
                                           shouldUpload: shouldUpload) { _ in }
        let library = Dictionary(CaptureLibraryModel.shared.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (item, uploaded) in zip(items, shared.items) where item.cloudURL == nil {
            if let id = library[item.id]?.historyIDs.first { ScreenshotHistoryStore.shared.setLibraryCloudURL(id: id, cloudURL: uploaded.url) }
        }
        CaptureLibraryModel.shared.refresh()
        return AgentShareResult(id: shared.gallery.id, url: shared.gallery.url, title: shared.gallery.title ?? settings.title ?? "Gallery",
                                expiresAt: shared.gallery.expiresAt, hasPassword: shared.gallery.hasPassword,
                                thumbnailURL: shared.gallery.hasPassword ? nil : shared.gallery.coverUrl, isGallery: true)
    }

    /// The Request Files path: the link is copied and kept for Manage, as from the sheet.
    func createFileRequest(_ draft: CloudFileRequestDraft) async throws -> CloudFileRequest {
        let model = FileRequestsModel.shared
        guard let created = await model.create(draft) else {
            throw AgentToolError("Sukusho couldn’t make the file request. Check the Library’s File Requests page.")
        }
        return created
    }

    /// As the Uploads page's own delete: the cards lose those links, a gallery's images included.
    func cloudDidChange(deleted: Set<String>, worker: String) {
        if !deleted.isEmpty {
            let history = ScreenshotHistoryStore.shared
            for row in history.items where CloudUploadList.uploadID(of: row.cloudURL).map(deleted.contains) == true {
                history.setLibraryCloudURL(id: row.id, cloudURL: nil)
            }
            for id in deleted {
                CloudShareLinks.forget(uploadID: id, worker: worker)
                CloudPreviewCache.shared.remove(id)
                CloudThumbnails.remove(uploadID: id)
            }
            CaptureLibraryModel.shared.refresh()
        }
        CloudLibraryModel.shared.refresh()
        Task { await FileRequestsModel.shared.refreshRequests() }
    }

    private static var latestAgentPromptFolder: URL? {
        let directory = RecordingAgentPromptWriter.directoryURL()
        guard let latest = RecordingAgentPromptWriter.latest(in: directory), latest.path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: latest.path, isDirectory: true)
    }

    func latestAgentPromptMetadata() -> AgentPromptInfo? {
        guard let folder = Self.latestAgentPromptFolder,
              let ownership = RecordingAgentPromptWriter.managedOwnership(of: folder, in: RecordingAgentPromptWriter.directoryURL())
        else { return nil }
        return AgentPromptInfo(folder: folder, title: ownership.title, time: ownership.time)
    }

    func latestAgentPrompt() -> AgentPromptInfo? {
        Self.latestAgentPromptFolder.flatMap(Self.promptInfo)
    }

    private static func promptInfo(at folder: URL) -> AgentPromptInfo? {
        let directory = RecordingAgentPromptWriter.directoryURL()
        guard let ownership = RecordingAgentPromptWriter.evidenceOwnership(of: folder, in: directory) else { return nil }
        return AgentPromptInfo(folder: folder, title: ownership.title, time: ownership.time)
    }

    /// The Library's Agent Prompt export, which also plays the ready chime.
    func exportAgentPrompt(_ item: AgentItem, shouldPublish: @escaping @MainActor @Sendable () -> Bool) async throws -> AgentPromptInfo {
        guard let session = CaptureLibraryModel.shared.items.first(where: { $0.id == item.id })?.session else {
            throw AgentToolError("That recording is gone from the Library.")
        }
        guard let folder = await CaptureLibraryModel.shared.exportBugReport(session, reveals: false, shouldPublish: shouldPublish),
              let exported = Self.promptInfo(at: folder) else {
            guard shouldPublish() else { throw AgentApprovalEnded() }
            throw AgentToolError("The Agent Prompt export failed. Check Sukusho for details.")
        }
        return exported
    }

    func messageSource(of item: AgentItem) -> ShareMessageSource {
        guard let library = CaptureLibraryModel.shared.items.first(where: { $0.id == item.id }),
              let session = library.session else {
            return ShareMessageSource(isVideo: !item.isImage)
        }
        return CloudSidecarUploader.shareMessageSource(for: session, itemID: library.historyIDs.first)
    }

    func clipboardEntries() async throws -> [ClipboardEntry]? {
        try await ClipboardHistoryModel.shared.loadEntries()
    }

    var clipboardStore: ClipboardHistoryStore? { ClipboardMonitor.shared.store }

    func appName(_ bundleID: String?) -> String? { ClipboardHistoryModel.shared.appName(bundleID) }

    func restoreClip(_ entry: ClipboardEntry, shouldWrite: () -> Bool) async -> Bool {
        await ClipboardHistoryModel.shared.restore(entry, shouldWrite: shouldWrite)
    }

    /// The App Intents' capture paths.
    func capture(_ mode: AgentCaptureMode) async -> AgentCaptureOutcome {
        switch mode {
        case .full:
            switch await CaptureCoordinator.shared.captureFullscreenAwaiting() {
            case .done(let url):
                guard let row = ScreenshotHistoryStore.shared.item(for: url),
                      let item = await listed([row.id.uuidString]).first else { return .failed("The screenshot didn’t reach the Library.") }
                return .captured(item)
            case .cancelled:
                return .cancelled
            case .failed(let reason):
                return .failed(reason)
            }
        case .text:
            switch await CaptureCoordinator.shared.captureTextAwaiting() {
            case .cancelled: return .cancelled
            case .captureFailed(let reason): return .failed(reason)
            case .recognitionFailed: return .failed("Text recognition failed. Try again in a moment.")
            case .noTextFound: return .noText
            case .copied(let text): return .text(text)
            }
        }
    }
}

// MARK: - Asking the owner

/// Sukusho's own windows for the asks: Share Options and Request Files,
/// prefilled, or a short Allow/Deny. Each answers once; closing it is a no.
@MainActor
final class AgentApprovalPresenter: AgentAsker {
    private var panels: [AgentPanel] = []
    /// The app in front when the first of the open asks appeared.
    private var focusOwner: NSRunningApplication?

    func askShare(_ ask: AgentAsk, settings: AgentShareSettings,
                  answer: @escaping ((decision: AgentDecision, settings: AgentShareSettings)?) -> Void) -> () -> Void {
        let choice = AgentChoice()
        let once = AgentOnce()
        var panel: AgentPanel?
        let finish: (((decision: AgentDecision, settings: AgentShareSettings))?) -> Void = { value in
            guard once.first() else { return }
            answer(value)
            panel?.close()
        }
        panel = present(Self.shareView(ask, settings: settings, choice: choice, finish: finish)) { finish(nil) }
        return { panel?.close() }
    }

    func askFileRequest(_ ask: AgentAsk, draft: CloudFileRequestDraft,
                        answer: @escaping ((decision: AgentDecision, draft: CloudFileRequestDraft)?) -> Void) -> () -> Void {
        let choice = AgentChoice()
        let once = AgentOnce()
        var panel: AgentPanel?
        let finish: (((decision: AgentDecision, draft: CloudFileRequestDraft))?) -> Void = { value in
            guard once.first() else { return }
            answer(value)
            panel?.close()
        }
        panel = present(Self.fileRequestView(ask, draft: draft, choice: choice, finish: finish)) { finish(nil) }
        return { panel?.close() }
    }

    func ask(_ ask: AgentAsk, answer: @escaping (AgentDecision?) -> Void) -> () -> Void {
        let choice = AgentChoice()
        let once = AgentOnce()
        var panel: AgentPanel?
        let finish: (AgentDecision?) -> Void = { value in
            guard once.first() else { return }
            answer(value)
            panel?.close()
        }
        panel = present(Self.plainView(ask, choice: choice, finish: finish)) { finish(nil) }
        return { panel?.close() }
    }

    /// Share Options, prefilled, under who is asking: Allow or Deny, or Upload or Cancel for a hand-off.
    static func shareView(_ ask: AgentAsk, settings: AgentShareSettings, choice: AgentChoice,
                          finish: @escaping (((decision: AgentDecision, settings: AgentShareSettings))?) -> Void) -> some View {
        let title = AgentToolbox.approvalText(settings.title ?? "")
        let initial = CloudUploadOptions(title: title, socialEnabled: settings.comments, expiry: settings.expiry,
                                         allowAnonymousComments: settings.anonymousComments, titleIsSuggested: settings.titleIsSuggested)
        return AgentApprovalView(ask: ask, choice: choice) {
            CloudUploadOptionsPopover(
                suggestedTitle: title,
                encryptionUnavailable: ask.encryptionUnavailable,
                initial: initial, focusesPassword: ask.passwordHandoff,
                confirmTitle: ask.passwordHandoff ? "Upload" : "Allow", cancelTitle: ask.passwordHandoff ? "Cancel" : "Deny",
                onCancel: { finish(nil) }, messageSource: ask.messageSource
            ) { options in
                finish((choice.decision, AgentShareSettings(title: options.trimmedTitleOrNil, expiry: options.expiry, password: options.password,
                                                            comments: options.socialEnabled, anonymousComments: options.allowAnonymousComments,
                                                            encrypted: options.encrypted, message: options.message,
                                                            titleIsSuggested: options.titleIsSuggested, messageUsesNarration: options.messageUsesNarration)))
            }
        }
    }

    /// Request Files, prefilled.
    static func fileRequestView(_ ask: AgentAsk, draft: CloudFileRequestDraft, choice: AgentChoice,
                                finish: @escaping (((decision: AgentDecision, draft: CloudFileRequestDraft))?) -> Void) -> some View {
        var safeDraft = draft
        safeDraft.message = AgentToolbox.approvalText(draft.message, limit: 1000)
        return AgentApprovalView(ask: ask, choice: choice) {
            FileRequestsSheet(draft: safeDraft, focusesPassword: ask.passwordHandoff, submitTitle: ask.passwordHandoff ? "Create Link" : "Allow",
                              cancelTitle: ask.passwordHandoff ? "Cancel" : "Deny", onCancel: { finish(nil) }) { draft in
                finish((choice.decision, draft))
            }
        }
    }

    static func plainView(_ ask: AgentAsk, choice: AgentChoice, finish: @escaping (AgentDecision?) -> Void) -> some View {
        AgentApprovalView(ask: ask, choice: choice) {
            HStack {
                Spacer()
                Button("Deny") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("Allow") { finish(choice.decision) }
            }
            .padding([.horizontal, .bottom], 16)
        }
    }

    private func present<Content: View>(_ view: Content, onClose: @escaping () -> Void) -> AgentPanel {
        let panel = AgentPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 200),
                               styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.title = "Sukusho"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingController(rootView: view)
        panel.contentViewController = host
        // The panel keeps its first size otherwise, and cut the ask's text off at its edge (live check, 2026-11-20).
        panel.setContentSize(host.view.fittingSize)
        PreviewWindowCaptureExclusion.shared.register(window: panel)
        // The app in front now gets the keyboard back, unless an earlier open ask made Sukusho the one in front (Astra #8).
        if let front = NSWorkspace.shared.frontmostApplication,
           AgentFocus.target(current: focusOwner?.processIdentifier, front: front.processIdentifier,
                             own: ProcessInfo.processInfo.processIdentifier) == front.processIdentifier {
            focusOwner = front
        }
        panel.onClose = { [weak self, weak panel] in
            onClose()
            guard let self else { return }
            panels.removeAll { $0 === panel }
            guard panels.isEmpty else { return }
            let others = NSApp.windows.filter { $0 !== panel }.map {
                AgentFocus.Window(visible: $0.isVisible, ordinary: $0.styleMask.contains(.titled) && $0.level == .normal)
            }
            if let owner = focusOwner, !owner.isTerminated,
               AgentFocus.returnsFocus(to: owner.processIdentifier, own: ProcessInfo.processInfo.processIdentifier,
                                       isActive: NSApp.isActive, otherWindows: others) {
                owner.activate()
            }
            focusOwner = nil
        }
        panels.append(panel)
        let offset = CGFloat(panels.count - 1) * 24
        panel.center()
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX + offset, y: panel.frame.minY - offset))
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        AccessibilityNotification.Announcement("Sukusho is asking about an app’s request").post()
        return panel
    }
}

/// The first of several calls.
@MainActor
private final class AgentOnce {
    private var done = false
    func first() -> Bool {
        defer { done = true }
        return !done
    }
}

@MainActor
@Observable
final class AgentChoice {
    var decision = AgentDecision.once
}

final class AgentPanel: NSPanel, NSWindowDelegate {
    var onClose: (() -> Void)?

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing backingStoreType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        delegate = self
    }

    override var canBecomeKey: Bool { true }

    func windowWillClose(_ notification: Notification) {
        let onClose = onClose
        self.onClose = nil
        onClose?()
    }
}

/// Who is asking and for what, above the sheet that answers.
struct AgentApprovalView<Content: View>: View {
    let ask: AgentAsk
    @Bindable var choice: AgentChoice
    @ViewBuilder let content: Content

    private var sessionApprovalCaption: LocalizedStringResource {
        switch ask.group {
        case .share:
            "\(ask.group.title)\nUntil \(AgentToolbox.approvalText(ask.agent.displayName)) disconnects, “For this session” allows every share without a password, with any title, expiry or comment settings."
        case .fileRequestCreate:
            "\(ask.group.title)\nUntil \(AgentToolbox.approvalText(ask.agent.displayName)) disconnects, “For this session” allows every file request without a password, with any message, expiry or file limits."
        default:
            "Session approvals for this action end when this app disconnects."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 36, height: 36)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(AgentToolbox.approvalText(ask.agent.displayName)) wants to \(ask.action)")
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(AgentToolbox.approvalText(ask.agent.signerName))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("The program that started Sukusho’s helper.")
                    }
                }
                if !ask.thumbnails.isEmpty { AgentThumbnails(urls: ask.thumbnails) }
                if !ask.details.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(ask.details.enumerated()), id: \.offset) {
                            Text($0.element).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                if ask.grantable {
                    Picker("Allow", selection: $choice.decision) {
                        ForEach(AgentDecision.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .fixedSize()
                    Text(sessionApprovalCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if ask.passwordHandoff {
                    Text(ask.passwordHandoffCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let deadline = ask.deadline {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = max(0, Int(deadline.timeIntervalSince(context.date).rounded(.up)))
                        Text("No answer in \(left) s counts as Deny.")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            // A set width, so the lines above wrap: at their ideal width they ran past the panel's edge.
            .frame(width: 308, alignment: .leading)
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 4)
            content
        }
        .frame(minWidth: 300)
        .fixedSize()
    }
}

private struct AgentThumbnails: View {
    let images: [NSImage]

    init(urls: [URL]) {
        images = urls.prefix(6).compactMap { ScreenshotImageLoader.downsampledImage(at: $0, maxPixelSize: 160) }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 48, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.separator))
            }
        }
        .accessibilityHidden(true)
    }
}
