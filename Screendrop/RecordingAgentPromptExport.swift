import AppKit
import AVFoundation

@MainActor
enum RecordingAgentPromptExport {
    /// Uses the same on-device narration service as Studio's Transcribe Narration action.
    /// A transcription that fails (an unsupported language, no speech model, an
    /// unreadable track) leaves the prompt without narration and says why, rather
    /// than losing the whole prompt.
    static func transcript(cues: [RecordingSubtitleCue], words: [RecordingTranscriptWord],
                           screenURL: URL, canTranscribe: Bool) async throws -> (transcript: RecordingTranscript, failure: String?) {
        let none = RecordingTranscript(words: [], cues: [])
        guard cues.isEmpty, words.isEmpty, canTranscribe else { return (RecordingTranscript(words: words, cues: cues), nil) }
        do {
            return (try await RecordingTranscriptionService.transcribe(screenMovieURL: screenURL), nil)
        } catch RecordingTranscriptionService.TranscriptionError.noSpeechDetected {
            return (none, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (none, "On-device transcription failed.")
        }
    }

    /// The name the Library card shows (the user's, a model's, else the date), never the package name.
    /// When `document` is provided, the cached model title is checked against that live edit's redactions
    /// rather than only the on-disk edit.
    static func title(for session: RecordingSession, document: RecordingEditDocument? = nil) -> String {
        guard let created = session.loadCaptureManifest()?.createdAt else { return session.displayName }
        let redactionTag = document.map { CaptureLibraryScanner.redactionTag(for: $0.redactions) }
        let modelTitle = CaptureLibraryIndex.shared.visibleInsight(for: session, redactionTag: redactionTag)?.title
        let source = session.loadProjectMetadata()?.source
        return CaptureInsightRules.title(customName: session.customName, modelTitle: modelTitle,
                                         sourceTitle: CaptureInsightRules.sourceTitle(appName: source?.appName, windowTitle: source?.windowTitle),
                                         dateTitle: CaptureLibraryItem.dateTitle(created))
    }

    /// What Agent Prompt writes for a session, from its input log and capture manifest.
    static func plan(for session: RecordingSession, document: RecordingEditDocument? = nil, timeline: RecordingClipTimeline,
                     transcript: RecordingTranscript, transcriptionFailure: String? = nil,
                     agentFacing: Bool = false) -> RecordingAgentPromptPlan {
        // A visual edit can remove what a control label or app log describes without leaving a way to locate that text.
        let spatialEdit = agentFacing && (crop(for: document) != nil || document?.redactions.isEmpty == false)
        let includesSource = !spatialEdit && (!agentFacing || timeline.editorTime(forSourceEventTime: 0) != nil)
        var capture = spatialEdit ? nil : session.loadPointerCapture()
        // Pen strokes the edit hides stay out of the prompt, as they do in its stills.
        let hidden = Set(document?.hiddenInkStrokeIDs ?? [])
        capture?.ink.removeAll { document?.showsInk == false || hidden.contains($0.id) }
        let manifest = session.loadCaptureManifest()
        let title = !agentFacing || document == nil ? title(for: session, document: document)
            : session.customName ?? manifest.map { CaptureLibraryItem.dateTitle($0.createdAt) } ?? "Recording"
        return RecordingAgentPromptPlan(title: title, timeline: timeline, cues: transcript.cues, words: transcript.words,
                                        capture: capture, cursorNames: PointerArtworkCapture.names(for: capture?.artwork ?? []),
                                        excludesAppWindows: manifest?.includesAppWindows == false,
                                        source: includesSource ? session.loadProjectMetadata()?.source : nil,
                                        transcriptionFailure: transcriptionFailure,
                                        screen: spatialEdit ? nil : manifest.flatMap { $0.pixelWidth > 0
                                            ? .init(width: $0.pixelWidth, height: $0.pixelHeight, scale: $0.pixelScale) : nil },
                                        captureMode: manifest?.captureMode,
                                        capturedWindowTitle: includesSource ? manifest?.capturedWindowTitle : nil,
                                        logs: spatialEdit ? nil : RecordingAppLogs.load(fromPackage: session.directoryURL))
    }

    private static func crop(for document: RecordingEditDocument?) -> CGRect? {
        guard let crop = document?.normalizedVideoCropRect, crop != RecordingVideoCropGeometry.unit else { return nil }
        return crop
    }

    private static func screenFile(for session: RecordingSession) throws -> URL {
        guard let screen = RecordingPackageMedia.resolvePackageFile(named: RecordingSession.screenFileName, in: session.directoryURL) else {
            throw RecordingPackageMedia.ValidationError.unsafeFile(RecordingSession.screenFileName)
        }
        return screen
    }

    /// The edit's cuts and speed over the screen recording.
    static func timeline(session: RecordingSession, document: RecordingEditDocument?) async throws -> RecordingClipTimeline {
        let duration = try await AVURLAsset(url: screenFile(for: session)).load(.duration).seconds
        if let clips = document?.clips, !clips.isEmpty {
            return RecordingClipTimeline(segments: clips).normalized(to: duration)
        }
        return .legacyTrim(start: document?.trimStart, end: document?.trimEnd, sourceDuration: duration)
    }

    static func write(session: RecordingSession, document: RecordingEditDocument?, to directory: URL,
                      shouldPublish: @escaping @MainActor @Sendable () -> Bool = { true },
                      progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        if let document, document.isUnsupportedFutureVersion {
            throw RecordingPackageMedia.ValidationError.unsupportedFormatVersion(document.formatVersion)
        }
        try session.validateEditVersionsForRendering()
        guard let recordingID = RecordingAgentPromptWriter.DirectoryIdentity(session.directoryURL) else {
            throw RecordingPackageMedia.ValidationError.invalidPackage(session.packageName)
        }
        let screen = try screenFile(for: session)
        let timeline = try await Self.timeline(session: session, document: document)
        let cues = document?.subtitleCues ?? [], words = document?.subtitleWords ?? []
        let canTranscribe = session.loadCaptureManifest()?.includesMicrophone == true
        // Stills for clicks, rests and pen strokes don't depend on what was said,
        // so they render while speech is transcribed, the export's longest step.
        let early = Self.plan(for: session, document: document, timeline: timeline,
                              transcript: RecordingTranscript(words: [], cues: []), agentFacing: true)
        let redactions = document?.redactions ?? []
        let crop = crop(for: document)
        async let prerendered = cues.isEmpty && words.isEmpty && canTranscribe
            ? RecordingAgentPromptWriter.prerender(plan: early, master: screen, redactions: redactions, crop: crop) : [:]
        let narration = try await transcript(cues: cues, words: words, screenURL: screen, canTranscribe: canTranscribe)
        try Task.checkCancellation()
        let plan = plan(for: session, document: document, timeline: timeline, transcript: narration.transcript,
                        transcriptionFailure: narration.failure, agentFacing: true)
        return try await RecordingAgentPromptWriter.write(
            movie: nil, plan: plan, to: directory, master: screen, redactions: redactions, crop: crop,
            prerendered: await prerendered, recording: session.packageName, recordingID: recordingID,
            prepareAttachments: { staging in
                let stills: [Data?] = plan.moments.indices.map {
                    try? Data(contentsOf: staging.appendingPathComponent("stills/\(RecordingAgentPromptPlan.stillName($0))"))
                }
                let report = RecordingSteps(plan: plan, systemVersion: session.loadCaptureManifest()?.systemVersion,
                                            summary: document == nil ? await RecordingStepsExport.summary?(session) : nil)
                _ = try report.write(.bugReport, stills: stills,
                                     to: staging.appendingPathComponent(RecordingSteps.reportFolder, isDirectory: true))
            }, shouldPublish: shouldPublish, progress: progress)
    }

    /// After a successful export: the Read line for an agent outside Rex (Rex's
    /// Insert Sukusho Prompt reads latest.json), the "ready to paste" chime
    /// (Sounds/AgentPromptReady.mp3), and the Library's card marks. With `reveals`,
    /// Finder shows the bug report to send to a person; an agent's export leaves Finder alone.
    static func finished(_ folder: URL, reveals: Bool = true) {
        copyReadLine(folder)
        if ScreendropPreferences.playSounds { NSSound(named: "AgentPromptReady")?.play() }
        AccessibilityNotification.Announcement("Bug report saved, prompt copied").post()
        AgentPromptIndex.shared.reload()
        let page = folder.appendingPathComponent(RecordingSteps.reportFolder, isDirectory: true)
            .appendingPathComponent(RecordingSteps.Format.bugReport.fileName + ".html")
        // A bare movie's prompt (no recording package) has no bug report.
        if reveals { NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: page.path) ? page : folder]) }
    }

    /// The line people paste to an agent, as Rex types it.
    static func copyReadLine(_ directory: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RecordingAgentPromptPlan.readLine(directory), forType: .string)
    }
}

/// Which recordings have an Agent Prompt in `~/Agent Prompts`, and which one
/// latest.json names, for the circle on Library cards.
@Observable
final class AgentPromptIndex {
    static let shared = AgentPromptIndex()

    enum State: Equatable {
        /// latest.json names it, so Rex's ⌃⌥⌘P sends it.
        case current
        /// Another recording's prompt is current.
        case available
        /// The recording was edited after this prompt was written.
        case stale
    }

    struct Folder: Equatable {
        let name: String
        /// When its prompt.md was written.
        let written: Date
    }

    /// Each recording's prompt folder, by recording ID.
    private(set) var folders: [RecordingAgentPromptWriter.DirectoryIdentity: Folder] = [:]
    private(set) var latestPath: String?
    private var recordingIDs: [URL: RecordingAgentPromptWriter.DirectoryIdentity] = [:]

    func reload(recordings: [RecordingSession]? = nil) {
        if let recordings {
            let ids = Dictionary(recordings.compactMap { session in
                RecordingAgentPromptWriter.DirectoryIdentity(session.directoryURL).map { (session.directoryURL, $0) }
            }, uniquingKeysWith: { first, _ in first })
            if ids != recordingIDs { recordingIDs = ids }
        }
        let directory = RecordingAgentPromptWriter.directoryURL()
        var folders: [RecordingAgentPromptWriter.DirectoryIdentity: Folder] = [:]
        for (folder, ownership) in RecordingAgentPromptWriter.ownedExports(in: directory) {
            guard let id = ownership.recordingID, ownership.time > folders[id]?.written ?? .distantPast else { continue }
            folders[id] = Folder(name: folder.lastPathComponent, written: ownership.time)
        }
        let latest = RecordingAgentPromptWriter.latest(in: directory)?.path
        // Only real changes, so cards don't redraw on every Library refresh.
        if folders != self.folders { self.folders = folders }
        if latest != latestPath { latestPath = latest }
    }

    /// The recording's prompt folder, nil when it has none.
    func folder(for session: RecordingSession) -> URL? {
        guard let id = RecordingAgentPromptWriter.DirectoryIdentity(session.directoryURL) else { return nil }
        guard let name = folders[id]?.name else { return nil }
        let folder = RecordingAgentPromptWriter.directoryURL().appendingPathComponent(name, isDirectory: true)
        return RecordingAgentPromptWriter.evidenceOwnership(of: folder, in: folder.deletingLastPathComponent())?.recordingID == id
            ? folder : nil
    }

    /// Nil when the capture has no prompt. Reads no files: cells call it, and
    /// the scanner has already read when the recording was last edited.
    func state(for item: CaptureLibraryItem) -> State? {
        guard let session = item.session, let id = recordingIDs[session.directoryURL],
              let folder = folders[id] else { return nil }
        if let edited = item.editedAt, edited > folder.written { return .stale }
        return latestPath == RecordingAgentPromptWriter.directoryURL().appendingPathComponent(folder.name, isDirectory: true).path
            ? .current : .available
    }

    /// Makes this recording's prompt the one ⌃⌥⌘P sends, with no new export.
    func makeCurrent(_ session: RecordingSession) throws {
        guard let id = RecordingAgentPromptWriter.DirectoryIdentity(session.directoryURL),
              let folder = folder(for: session), let ownership = RecordingAgentPromptWriter.ownership(of: folder),
              ownership.recordingID == id else { return }
        try RecordingAgentPromptWriter.recordLatest(folder, title: ownership.title, recording: ownership.recording)
        RecordingAgentPromptExport.copyReadLine(folder)
        reload()
    }

    /// The recording went to the Trash; its prompt follows it there.
    func trash(for recordingID: RecordingAgentPromptWriter.DirectoryIdentity) {
        let directory = RecordingAgentPromptWriter.directoryURL()
        guard let name = folders[recordingID]?.name else { return }
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        RecordingAgentPromptWriter.retire(folder, for: recordingID)
        // Without latest.json, Rex says there's no prompt yet rather than typing a path that's gone.
        if RecordingAgentPromptWriter.latest(in: directory)?.path == folder.path,
           !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.removeItem(at: folder.deletingLastPathComponent().appendingPathComponent("latest.json"))
        }
        reload()
    }

}
