import AppKit
import AVFoundation

@MainActor
enum RecordingAgentPromptExport {
    /// Uses the same on-device narration service as Studio's Transcribe Narration action.
    /// A transcription that fails (an unsupported language, no speech model, an
    /// unreadable track) leaves the prompt without narration and says why, rather
    /// than losing the whole prompt.
    static func transcript(cues: [RecordingSubtitleCue], words: [RecordingTranscriptWord], screenURL: URL,
                           includesMicrophone: Bool, document: RecordingEditDocument?,
                           transcribe: (URL) async throws -> RecordingTranscript = {
                               try await RecordingTranscriptionService.transcribe(screenMovieURL: $0)
                           }) async throws -> (transcript: RecordingTranscript, failure: String?) {
        let none = RecordingTranscript(words: [], cues: [])
        if document?.omitsNarration == true {
            return (none, nil)
        }
        guard cues.isEmpty, words.isEmpty, canTranscribe(includesMicrophone: includesMicrophone, document: document)
        else { return (RecordingTranscript(words: words, cues: cues), nil) }
        do {
            return (try await transcribe(screenURL), nil)
        } catch RecordingTranscriptionService.TranscriptionError.noSpeechDetected {
            return (none, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (none, "On-device transcription failed.")
        }
    }

    private static func canTranscribe(includesMicrophone: Bool, document: RecordingEditDocument?) -> Bool {
        includesMicrophone && document?.originalAudioIsEnabled != false
    }

    private static func createdDate(for session: RecordingSession, manifest: CaptureManifest?) -> Date? {
        manifest?.createdAt ?? SukushoFileNames.recordingDate(inName: session.packageName)
            ?? (try? session.directoryURL.resourceValues(forKeys: [.creationDateKey]).creationDate)
    }

    private static func dateTitle(for session: RecordingSession, manifest: CaptureManifest?) -> String {
        createdDate(for: session, manifest: manifest).map(CaptureLibraryItem.dateTitle) ?? "Recording"
    }

    static func hiddenAudio(in document: RecordingEditDocument?) -> [Range<Double>] {
        (document?.hiddenLinkedAudio ?? []).compactMap {
            guard $0.sourceStart.isFinite, $0.sourceEnd.isFinite, $0.sourceStart < $0.sourceEnd else { return nil }
            return $0.sourceStart..<$0.sourceEnd
        }
    }

    static func hidesNarrationDetails(document: RecordingEditDocument?, hasCuts: Bool) -> Bool {
        hasCuts || document?.omitsNarration == true || !hiddenAudio(in: document).isEmpty
    }

    /// What Agent Prompt writes for a session, from its input log and capture manifest.
    static func plan(for session: RecordingSession, document: RecordingEditDocument? = nil, timeline: RecordingClipTimeline,
                     transcript: RecordingTranscript, transcriptionFailure: String? = nil, hasCuts: Bool) -> RecordingAgentPromptPlan {
        let redactions = document?.redactions ?? []
        let includesSource = timeline.editorTime(forSourceEventTime: 0) != nil
            && !redactions.contains { $0.covers(sourceStart: 0, sourceEnd: 0) }
        var capture = session.loadPointerCapture()
        // Pen strokes the edit hides stay out of the prompt, as they do in its stills.
        let hidden = Set(document?.hiddenInkStrokeIDs ?? [])
        capture?.ink.removeAll { document?.showsInk == false || hidden.contains($0.id) }
        let manifest = session.loadCaptureManifest()
        let source = includesSource ? session.loadProjectMetadata()?.source : nil
        let redactionTag = document.map { CaptureLibraryScanner.redactionTag(for: $0.redactions) }
        let modelTitle = hidesNarrationDetails(document: document, hasCuts: hasCuts)
            ? nil : CaptureLibraryIndex.shared.visibleInsight(for: session, redactionTag: redactionTag)?.title
        let title = CaptureInsightRules.title(customName: session.customName, modelTitle: modelTitle,
            sourceTitle: includesSource ? CaptureInsightRules.sourceTitle(appName: source?.appName,
                windowTitle: source?.windowTitle ?? manifest?.capturedWindowTitle) : nil,
            dateTitle: dateTitle(for: session, manifest: manifest))
        return RecordingAgentPromptPlan(title: title, timeline: timeline, cues: transcript.cues, words: transcript.words,
                                        capture: capture, cursorNames: PointerArtworkCapture.names(for: capture?.artwork ?? []),
                                        excludesAppWindows: manifest?.includesAppWindows == false,
                                        source: source,
                                        transcriptionFailure: transcriptionFailure,
                                        screen: manifest.flatMap { $0.pixelWidth > 0 && $0.pixelHeight > 0
                                            ? .init(width: $0.pixelWidth, height: $0.pixelHeight, scale: $0.pixelScale) : nil },
                                        captureMode: manifest?.captureMode,
                                        capturedWindowTitle: includesSource ? manifest?.capturedWindowTitle : nil,
                                        logs: RecordingAppLogs.load(fromPackage: session.directoryURL),
                                        crop: crop(for: document), redactions: redactions, hiddenAudio: hiddenAudio(in: document))
    }

    static func crop(for document: RecordingEditDocument?) -> CGRect? {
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
    static func timeline(session: RecordingSession, document: RecordingEditDocument?) async throws
        -> (timeline: RecordingClipTimeline, hasCuts: Bool) {
        let duration = try await AVURLAsset(url: screenFile(for: session)).load(.duration).seconds
        let timeline: RecordingClipTimeline
        if let clips = document?.clips, !clips.isEmpty {
            timeline = RecordingClipTimeline(segments: clips).normalized(to: duration)
        } else {
            timeline = .legacyTrim(start: document?.trimStart, end: document?.trimEnd, sourceDuration: duration)
        }
        var covered = 0.0
        for segment in timeline.segments.filter(\.isPrimaryRecording).sorted(by: { $0.sourceStart < $1.sourceStart }) {
            if segment.sourceStart > covered + 0.000_001 { return (timeline, true) }
            covered = max(covered, segment.sourceEnd)
        }
        return (timeline, covered < duration - 0.000_001)
    }

    static func write(session: RecordingSession, document: RecordingEditDocument?, to directory: URL,
                      shouldPublish: @escaping @MainActor @Sendable () -> Bool = { true },
                      progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        if let document, document.isUnsupportedFutureVersion {
            throw RecordingPackageMedia.ValidationError.unsupportedFormatVersion(document.formatVersion)
        }
        try session.validateEditVersionsForRendering()
        guard let recordingID = RecordingAgentPromptWriter.FileIdentity(session.directoryURL) else {
            throw RecordingPackageMedia.ValidationError.invalidPackage(session.packageName)
        }
        let screen = try screenFile(for: session)
        let (timeline, hasCuts) = try await Self.timeline(session: session, document: document)
        let cues = document?.subtitleCues ?? [], words = document?.subtitleWords ?? []
        let manifest = session.loadCaptureManifest()
        let includesMicrophone = manifest?.includesMicrophone == true
        // Stills for clicks, rests and pen strokes don't depend on what was said,
        // so they render while speech is transcribed, the export's longest step.
        let early = Self.plan(for: session, document: document, timeline: timeline,
                              transcript: RecordingTranscript(words: [], cues: []), hasCuts: hasCuts)
        let redactions = document?.redactions ?? []
        let crop = crop(for: document)
        let willTranscribe = cues.isEmpty && words.isEmpty && canTranscribe(includesMicrophone: includesMicrophone, document: document)
        async let prerendered = willTranscribe
            ? RecordingAgentPromptWriter.prerender(plan: early, master: screen, redactions: redactions, crop: crop) : [:]
        let narration = try await transcript(cues: cues, words: words, screenURL: screen, includesMicrophone: includesMicrophone, document: document)
        try Task.checkCancellation()
        let plan = plan(for: session, document: document, timeline: timeline, transcript: narration.transcript,
                        transcriptionFailure: narration.failure, hasCuts: hasCuts)
        return try await RecordingAgentPromptWriter.write(
            movie: nil, plan: plan, to: directory, name: session.customName
                ?? createdDate(for: session, manifest: manifest).map(RecordingAgentPromptWriter.folderStem) ?? "Recording",
            master: screen, redactions: redactions, crop: crop,
            prerendered: await prerendered, recording: session.packageName, recordingID: recordingID,
            prepareAttachments: { staging in
                let stills: [Data?] = plan.moments.indices.map {
                    try? Data(contentsOf: staging.appendingPathComponent("stills/\(RecordingAgentPromptPlan.stillName($0))"))
                }
                let report = RecordingSteps(plan: plan, systemVersion: manifest?.systemVersion,
                                            summary: hidesNarrationDetails(document: document, hasCuts: hasCuts)
                                                ? nil : await RecordingStepsExport.summary?(session))
                _ = try report.write(.bugReport, stills: stills,
                                     to: staging.appendingPathComponent(RecordingSteps.reportFolder, isDirectory: true))
            }, shouldPublish: shouldPublish, progress: progress)
    }

    /// After a successful export: the Read line for an agent outside Rex (Rex's
    /// Insert Sukusho Prompt reads latest.json), the "ready to paste" chime
    /// (Sounds/AgentPromptReady.mp3), and the Library's card marks. With `reveals`,
    /// Finder shows the bug report to send to a person; an agent's export leaves Finder alone. Without
    /// `copiesReadLine`, as for Send to Rex, which sends the line itself, the clipboard and the chime are left alone.
    static func finished(_ folder: URL, reveals: Bool = true, copiesReadLine: Bool = true) {
        if copiesReadLine {
            copyReadLine(folder)
            if ScreendropPreferences.playSounds { NSSound(named: "AgentPromptReady")?.play() }
        }
        AccessibilityNotification.Announcement(copiesReadLine ? "Bug report saved, prompt copied" : "Bug report saved").post()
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
    private(set) var folders: [RecordingAgentPromptWriter.FileIdentity: Folder] = [:]
    private(set) var latestPath: String?
    private var recordingIDs: [URL: RecordingAgentPromptWriter.FileIdentity] = [:]

    func reload(recordings: [RecordingSession]? = nil) {
        if let recordings {
            let ids = Dictionary(recordings.compactMap { session in
                RecordingAgentPromptWriter.FileIdentity(session.directoryURL).map { (session.directoryURL, $0) }
            }, uniquingKeysWith: { first, _ in first })
            if ids != recordingIDs { recordingIDs = ids }
        }
        let directory = RecordingAgentPromptWriter.directoryURL()
        var folders: [RecordingAgentPromptWriter.FileIdentity: Folder] = [:]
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
        guard let id = RecordingAgentPromptWriter.FileIdentity(session.directoryURL) else { return nil }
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
        guard let id = RecordingAgentPromptWriter.FileIdentity(session.directoryURL),
              let folder = folder(for: session), let ownership = RecordingAgentPromptWriter.ownership(of: folder),
              ownership.recordingID == id else { return }
        try RecordingAgentPromptWriter.recordLatest(folder, title: ownership.title, recording: ownership.recording)
        RecordingAgentPromptExport.copyReadLine(folder)
        reload()
    }

    /// The recording went to the Trash; its prompt follows it there.
    /// Returns what Undo puts back: where the folder went, and latest.json as it was if this took it away.
    @discardableResult
    func trash(for recordingID: RecordingAgentPromptWriter.FileIdentity) -> TrashedPrompt? {
        let directory = RecordingAgentPromptWriter.directoryURL()
        guard let name = folders[recordingID]?.name else { return nil }
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        let trashed = RecordingAgentPromptWriter.retire(folder, for: recordingID) { try CaptureLibraryFiles.moveToTrash($0) }
        // Without latest.json, Rex says there's no prompt yet rather than typing a path that's gone.
        var latest: Data?
        let latestURL = directory.appendingPathComponent("latest.json")
        if RecordingAgentPromptWriter.latest(in: directory)?.path == folder.path,
           !FileManager.default.fileExists(atPath: folder.path) {
            latest = try? Data(contentsOf: latestURL)
            try? FileManager.default.removeItem(at: latestURL)
        }
        reload()
        return trashed.map { TrashedPrompt(folder: folder, trashed: $0, latest: latest) }
    }

    struct TrashedPrompt {
        let folder: URL
        let trashed: URL
        let latest: Data?
    }

    /// Undo of the Trash: the folder back where it was, and latest.json naming it again if the Trash took that away
    /// and no export has written another since. False when the Trash no longer has the folder.
    func putBack(_ prompt: TrashedPrompt) -> Bool {
        let files = FileManager.default
        if !files.fileExists(atPath: prompt.folder.path) { try? files.moveItem(at: prompt.trashed, to: prompt.folder) }
        let back = files.fileExists(atPath: prompt.folder.path)
        let latestURL = prompt.folder.deletingLastPathComponent().appendingPathComponent("latest.json")
        if back, let latest = prompt.latest, !files.fileExists(atPath: latestURL.path) {
            try? latest.write(to: latestURL, options: .atomic)
        }
        reload()
        return back
    }

}
