//
//  RecordingSession.swift
//  Screendrop
//
//  A recording is a folder ("session") rather than a bare .mov so the studio
//  editor can keep the screen video, the separately captured camera video,
//  and the timestamped pointer-capture sidecar together. Sessions live in
//  Application Support (not the temp dir) so a crash mid-recording never
//  hands the footage to the OS temp purger.
//

import CoreGraphics
import Darwin
import Foundation

nonisolated struct RecordingSession: Sendable, Equatable {
    private typealias Sidecar = RecordingPackageMedia.Sidecar
    static let screenFileName = "screen.mov"
    static let cameraFileName = "camera.mov"
    static let pointerCaptureFileName = "input.json"
    static let captureManifestFileName = "capture.json"
    static let editDocumentFileName = "edit.json"
    /// The working copy the editor writes while you type. `edit.json` is
    /// only rewritten by a save (at a pause, on leaving or closing the
    /// window, on quit or ⌘S), so a crash between saves costs nothing.
    static let draftDocumentFileName = "edit.draft.json"
    static let projectMetadataFileName = "project.json"
    /// The document that produced the current flattened deliverable, so a
    /// cached render can be proven fresh instead of assumed fresh.
    static let renderStampFileName = "render.json"
    /// Base name for an imported soundtrack. The picked file is copied in
    /// beside the footage (keeping its own extension) so the project keeps
    /// playing after the original is moved or deleted.
    static let replacementAudioBaseName = "audio-replacement"

    let directoryURL: URL

    var sessionSnapshotsURL: URL { directoryURL.appendingPathComponent("sessions", isDirectory: true) }
    var mediaDirectoryURL: URL { directoryURL.appendingPathComponent("media", isDirectory: true) }

    var screenURL: URL { directoryURL.appendingPathComponent(Self.screenFileName) }
    var cameraURL: URL { directoryURL.appendingPathComponent(Self.cameraFileName) }
    /// The default flattened deliverable. The source screen/camera movies stay
    /// untouched so Studio can always re-render the project non-destructively.
    var finalURL: URL {
        finalURL(for: .default)
    }

    func finalURL(for container: VideoExportContainer) -> URL {
        directoryURL.appendingPathComponent("\(RecordingPackageMedia.renderBaseName).\(container.fileExtension)")
    }
    var pointerCaptureURL: URL { directoryURL.appendingPathComponent(Self.pointerCaptureFileName) }
    var captureManifestURL: URL { directoryURL.appendingPathComponent(Self.captureManifestFileName) }
    var editDocumentURL: URL { directoryURL.appendingPathComponent(Self.editDocumentFileName) }
    var draftDocumentURL: URL { directoryURL.appendingPathComponent(Self.draftDocumentFileName) }
    var projectMetadataURL: URL { directoryURL.appendingPathComponent(Self.projectMetadataFileName) }
    var renderStampURL: URL { directoryURL.appendingPathComponent(Self.renderStampFileName) }

    /// True once the project has been committed to `edit.json`. Every
    /// package written by older builds has an `edit.json` from the previous
    /// silent autosave, so those open as already-saved - no migration.
    var hasSavedProject: Bool {
        FileManager.default.fileExists(atPath: editDocumentURL.path)
    }

    /// The name shown wherever the project is listed.
    var displayName: String {
        customName ?? packageName
    }

    /// The package's own name, which a rename in the Library doesn't change.
    var packageName: String { directoryURL.deletingPathExtension().lastPathComponent }

    /// The name given in the Library or Studio's title bar, if any.
    var customName: String? {
        let stored = loadProjectMetadata()?.displayName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let stored, !stored.isEmpty else { return nil }
        return stored
    }

    var hasCamera: Bool {
        FileManager.default.fileExists(atPath: cameraURL.path)
    }

    /// The flattened cache on disk, whichever container it was rendered into.
    /// Nil when the project has never been rendered. Probing every container
    /// keeps an existing render valid after the export format is changed -
    /// switching the picker converts on save rather than forcing a re-render.
    var existingFinalURL: URL? {
        RecordingPackageMedia.cachedVideoFileNames(in: directoryURL).lazy
            .compactMap { RecordingPackageMedia.resolvePackageFile(named: $0, in: directoryURL) }.first
    }

    /// Uses an existing flattened cache when one is available; otherwise
    /// history previews the screen master so the project can appear without
    /// turning Stop into an implicit export.
    var deliverableURL: URL {
        existingFinalURL ?? screenURL
    }

    /// Drops every cached deliverable, whichever container it was rendered
    /// into. Targeting a single container would leave a render in the other
    /// one behind, and `existingFinalURL` would then hand out stale footage.
    func removeFinalVideos() {
        try? FileManager.default.removeItem(at: renderStampURL)
        for name in RecordingPackageMedia.cachedVideoFileNames(in: directoryURL) {
            if let url = RecordingPackageMedia.resolvePackageFile(named: name, in: directoryURL) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Adopts a freshly rendered file as this session's deliverable, taking the
    /// container from the render itself. Deliverables in other containers are
    /// cleared so a stale render can never win the `existingFinalURL` lookup.
    @discardableResult
    func installFinalVideo(
        movingFrom temporaryURL: URL,
        renderedFrom document: RecordingEditDocument? = nil
    ) throws -> URL {
        let container = VideoExportContainer(fileExtension: temporaryURL.pathExtension) ?? .default
        let destinationURL = finalURL(for: container)

        if let stamp = try RecordingPackageMedia.resolveOptionalPackageFile(
            named: Self.renderStampFileName, in: directoryURL
        ) {
            try FileManager.default.removeItem(at: stamp)
        }
        for name in RecordingPackageMedia.cachedVideoFileNames(in: directoryURL)
            where name != destinationURL.lastPathComponent {
            if let stale = try RecordingPackageMedia.resolveOptionalPackageFile(named: name, in: directoryURL) {
                try FileManager.default.removeItem(at: stale)
            }
        }
        if let destination = try RecordingPackageMedia.resolveOptionalPackageFile(
            named: destinationURL.lastPathComponent, in: directoryURL
        ) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporaryURL)
        } else {
            try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
        }
        try writeRenderStamp(document)
        return destinationURL
    }

    /// True when two documents would render identical media and differ only in
    /// the container they get wrapped in or GIF conversion dimensions/rate.
    static func differsOnlyByExportContainer(
        _ document: RecordingEditDocument,
        _ other: RecordingEditDocument?
    ) -> Bool {
        guard let other else { return false }
        var normalized = document.withoutRevision
        normalized.exportSettings?.container = other.exportSettings?.container
        // GIF intermediates omit music, so exportsGIF remains part of the media identity.
        normalized.exportSettings?.gifFrameRate = other.exportSettings?.gifFrameRate
        normalized.exportSettings?.gifWidth = other.exportSettings?.gifWidth
        return normalized == other.withoutRevision
    }

    static func isSessionDirectory(_ url: URL) -> Bool {
        SukushoFileNames.isRecordingExtension(url.pathExtension)
            && FileManager.default.fileExists(atPath: url.appendingPathComponent(screenFileName).path)
    }

    /// Loads `capture.json`, returning `nil` only when the file does not exist (`ENOENT`).
    /// Corrupt JSON, newer/unknown enum cases, or read errors throw so callers never
    /// mistake an existing manifest for an interrupted recording.
    func loadCaptureManifestStrict() throws -> CaptureManifest? {
        guard let data = try Sidecar.capture.read(in: directoryURL) else { return nil }
        return try CaptureManifest.decoder.decode(CaptureManifest.self, from: data)
    }

    private struct SidecarVersionHeader: Decodable {
        var version: Int?
    }

    private static func isNewerFormatHeader<T>(_ type: T.Type, in data: Data) -> Bool {
        if type == RecordingEditDocument.self {
            return RecordingPackageMedia.readFormatVersion(from: data)
                .map { $0 > RecordingPackageMedia.currentFormatVersion } ?? false
        }
        if type == CaptureManifest.self || type == RecordingProjectMetadata.self {
            if let version = (try? JSONDecoder().decode(SidecarVersionHeader.self, from: data))?.version {
                let current = type == RecordingProjectMetadata.self ? RecordingProjectMetadata.currentVersion : 1
                return version > current
            }
        }
        return false
    }

    private func decodeSidecar<T: Decodable>(_ type: T.Type, from sidecar: Sidecar) -> T? {
        guard let data = try? sidecar.read(in: directoryURL) else { return nil }
        return try? decodeSidecar(type, from: data, at: sidecar.url(in: directoryURL))
    }

    private func decodeSidecar<T: Decodable>(_ type: T.Type, from data: Data, at url: URL) throws -> T {
        do {
            return try CaptureManifest.decoder.decode(type, from: data)
        } catch {
            if !Self.isNewerFormatHeader(type, in: data) {
                try? RecordingSidecarQuarantine.preserve(data, at: url)
            }
            throw error
        }
    }

    private func quarantineIfUnreadable<T: Decodable>(
        _ type: T.Type,
        _ sidecar: Sidecar
    ) throws {
        try RecordingSidecarQuarantine.preserveIfInvalid(at: sidecar.url(in: directoryURL), limit: sidecar.byteLimit) { data in
            _ = try CaptureManifest.decoder.decode(type, from: data)
        }
    }

    func loadCaptureManifest() -> CaptureManifest? {
        decodeSidecar(CaptureManifest.self, from: .capture)
    }

    func loadPointerCapture() -> PointerCaptureFile? {
        guard let data = try? Sidecar.input.read(in: directoryURL) else { return nil }
        return try? CaptureManifest.decoder.decode(PointerCaptureFile.self, from: data)
    }

    func writeCaptureManifest(_ manifest: CaptureManifest) throws {
        let data = try CaptureManifest.encoder.encode(manifest)
        try Sidecar.capture.validateWrite(data)
        try quarantineIfUnreadable(CaptureManifest.self, .capture)
        try data.write(to: captureManifestURL, options: .atomic)
    }

    /// Publishes `capture.json` atomically with exclusive creation inside the verified
    /// package directory. Returns `true` when published, `false` if a manifest (or link)
    /// already exists at `capture.json` (leaving it untouched), and throws on I/O errors.
    func writeCaptureManifestIfAbsent(_ manifest: CaptureManifest) throws -> Bool {
        let data = try CaptureManifest.encoder.encode(manifest)
        try Sidecar.capture.validateWrite(data)
        let dirFD = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(dirFD) }
        let tempName = ".\(Self.captureManifestFileName).\(UUID().uuidString).tmp"
        let tempFD = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard tempFD >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { unlinkat(dirFD, tempName, 0) }
        let wroteAll = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let step = Darwin.write(tempFD, base.advanced(by: written), raw.count - written)
                if step < 0 && errno == EINTR { continue }
                if step <= 0 { return false }
                written += step
            }
            return true
        }
        let writeErrno = errno
        let synced = wroteAll && fsync(tempFD) == 0
        let syncErrno = errno
        close(tempFD)
        guard wroteAll else { throw POSIXError(.init(rawValue: writeErrno) ?? .EIO) }
        guard synced else { throw POSIXError(.init(rawValue: syncErrno) ?? .EIO) }
        if linkat(dirFD, tempName, dirFD, Self.captureManifestFileName, 0) == 0 {
            return true
        }
        if errno == EEXIST { return false }
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }

    func writePointerCapture(_ capture: PointerCaptureFile) throws {
        let data = try CaptureManifest.encoder.encode(capture)
        try Sidecar.input.validateWrite(data)
        try data.write(to: pointerCaptureURL, options: .atomic)
    }

    func loadEditDocument() -> RecordingEditDocument? {
        decodeSidecar(RecordingEditDocument.self, from: .savedEdit)
    }

    @discardableResult
    func writeEditDocument(_ document: RecordingEditDocument) throws -> Data {
        return try writeNextRevision(of: document, to: editDocumentURL)
    }

    // MARK: - Working draft

    func loadDraftDocument() -> RecordingEditDocument? {
        decodeSidecar(RecordingEditDocument.self, from: .draftEdit)
    }

    @discardableResult
    func writeDraftDocument(_ document: RecordingEditDocument) throws -> Data {
        return try writeNextRevision(of: document, to: draftDocumentURL)
    }

    private func writeNextRevision(of document: RecordingEditDocument, to url: URL) throws -> Data {
        let (draft, saved) = try readVersionedEdits()
        if let replaced = url == editDocumentURL ? saved : draft {
            do {
                let prior = try CaptureManifest.decoder.decode(RecordingEditDocument.self, from: replaced.data)
                for region in prior.redactions { try region.validate() }
            } catch {
                try RecordingSidecarQuarantine.preserve(replaced.data, at: replaced.url)
            }
        }
        // Only the revisions are needed; an unreadable sidecar counts as revision 0, as before.
        let revisions = [draft, saved].compactMap { $0 }.map { (try? $0.revision()) ?? 0 }
        let newest = max(document.revision, revisions.max() ?? 0)
        guard newest < Int.max else { throw CocoaError(.fileWriteUnknown) }
        var next = document
        next.revision = newest + 1
        let data = try CaptureManifest.encoder.encode(next)
        guard data.count <= Sidecar.savedEdit.byteLimit else {
            throw RecordingPackageMedia.ValidationError.oversizedSidecar(url.lastPathComponent)
        }
        try data.write(to: url, options: .atomic)
        return data
    }

    func removeDraftDocument() {
        try? removeDraftDocumentIfPresent()
    }

    func removeDraftDocumentIfPresent() throws {
        let (draft, _) = try readVersionedEdits()
        if let draft {
            try FileManager.default.removeItem(at: draft.url)
        }
    }

    struct EditSidecars: Equatable {
        var saved: Data?
        var draft: Data?

        func checkVersions() throws {
            for data in [draft, saved].compactMap({ $0 }) {
                if let version = RecordingPackageMedia.readFormatVersion(from: data),
                   version > RecordingPackageMedia.currentFormatVersion {
                    throw RecordingPackageMedia.ValidationError.unsupportedFormatVersion(version)
                }
            }
        }
    }

    func readEditSidecars() throws -> EditSidecars {
        let (draft, saved) = try readVersionedEdits()
        return EditSidecars(saved: saved?.data, draft: draft?.data)
    }

    /// The sidecars' bytes, without following links and without checking their format versions.
    func readEditSidecarBytes() throws -> EditSidecars {
        EditSidecars(saved: try Sidecar.savedEdit.read(in: directoryURL), draft: try Sidecar.draftEdit.read(in: directoryURL))
    }

    /// Revert to Original: the project's saved edits, its draft and any
    /// render of them, so it opens as a new recording does. The name and
    /// tags stay.
    func removeEdits() throws {
        let (draft, saved) = try readVersionedEdits()
        // Both sidecars must decode. Equal revisions with different edits open nowhere else,
        // so this confirmed reset is their way out.
        var isConflict = false
        let active: URL?
        do {
            let savedDocument = try saved.map { try decodeEdit($0) }
            let draftDocument = try draft.map { try decodeEdit($0) }
            _ = try Self.effectiveEdit(saved: savedDocument, draft: draftDocument)
            active = savedDocument == nil || (draftDocument?.revision ?? -1) > (savedDocument?.revision ?? -1)
                ? draft?.url : saved?.url
        }
        catch RecordingPackageMedia.ValidationError.conflictingEditRevisions {
            isConflict = true
            active = saved?.url
        }
        let snapshots = try snapshotDocumentsForCleanup()
        let sidecars = [saved, draft].compactMap { $0 }
        // Neither edit of a conflict is known to be the stale one, so both stay aside, with their clips.
        if isConflict {
            for sidecar in sidecars {
                try RecordingSidecarQuarantine.preserve(sidecar.data, at: sidecar.url,
                                                        as: RecordingSidecarQuarantine.conflictArchiveKind)
            }
        }
        // Read before anything is removed: an archive that can't be read stops the Revert.
        let archives = try conflictArchiveEdits()
        // Keep the active edit in place until any lower revision is gone.
        try ScreenshotEditFileTransaction.apply(replacements: [],
            removing: sidecars.map(\.url).filter { $0 != active } + [active].compactMap { $0 })
        removeFinalVideos()
        try removeUnreferencedMedia(keeping: snapshots + archives)
    }

    func removeUnreferencedMedia() throws {
        let sidecars = try readEditSidecars()
        let edits = try [sidecars.saved, sidecars.draft].compactMap { data in
            try data.map { try CaptureManifest.decoder.decode(RecordingEditDocument.self, from: $0) }
        }
        try removeUnreferencedMedia(keeping: edits + snapshotDocumentsForCleanup() + conflictArchiveEdits())
    }

    /// The edits Revert set aside from a conflict (`<sidecar>.conflict-<hash>`), so their clips stay restorable.
    /// One that can't be read, decoded or understood throws, and no media is removed; quarantined
    /// unreadable sidecars (`.unreadable-`) never held a readable edit and don't count.
    private func conflictArchiveEdits() throws -> [RecordingEditDocument] {
        let prefixes = [Self.editDocumentFileName, Self.draftDocumentFileName]
            .map { "\($0).\(RecordingSidecarQuarantine.conflictArchiveKind)-" }
        return try FileManager.default.contentsOfDirectory(atPath: directoryURL.path)
            .filter { name in prefixes.contains { name.hasPrefix($0) } }
            .map { name in
                let data = try RecordingSidecarQuarantine.readBounded(at: directoryURL.appendingPathComponent(name),
                                                                     limit: Sidecar.savedEdit.byteLimit)
                // Its name holds the digest of the bytes set aside; a copy changed since can't vouch for its clips.
                let digest = RecordingSidecarQuarantine.digest(of: data)
                guard prefixes.contains(where: { name == $0 + digest }) else {
                    throw RecordingSidecarQuarantine.QuarantineError.alteredCopy(name)
                }
                if let version = RecordingPackageMedia.readFormatVersion(from: data), version > RecordingEditDocument.currentFormatVersion {
                    throw RecordingPackageMedia.ValidationError.unsupportedFormatVersion(version)
                }
                return try CaptureManifest.decoder.decode(RecordingEditDocument.self, from: data)
            }
    }

    private func snapshotDocumentsForCleanup() throws -> [RecordingEditDocument] {
        var info = stat()
        guard lstat(sessionSnapshotsURL.path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw CocoaError(.fileReadUnknown)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw RecordingPackageMedia.ValidationError.unsafeFile("sessions")
        }
        let store = CaptureSessionSnapshots(directory: sessionSnapshotsURL)
        return try store.strictEntries().map { entry in
            let folder = sessionSnapshotsURL.appendingPathComponent(entry.id.uuidString, isDirectory: true)
            guard RecordingOverlayMedia.isRealDirectoryNoFollow(at: folder),
                  RecordingOverlayMedia.isRegularFileNoFollow(at: folder.appendingPathComponent("session.json")),
                  RecordingOverlayMedia.isRegularFileNoFollow(at: folder.appendingPathComponent("document.json")) else {
                throw RecordingPackageMedia.ValidationError.unsafeFile("sessions/\(entry.id)")
            }
            return try Self.decodeRestorableSnapshot(store.read(entry).document)
        }
    }

    private func removeUnreferencedMedia(keeping documents: [RecordingEditDocument]) throws {
        let manager = FileManager.default
        var pinnedRootNames = Set(documents.compactMap(\.replacementAudioFileName)
                                + documents.compactMap { $0.backgroundMusic?.fileName })
        var pinnedMediaNames = Set<String>()
        for document in documents {
            let audio = (document.audioClips ?? []) + (document.hiddenLinkedAudio ?? []).map(\.clip)
            pinnedRootNames.formUnion(audio.filter { $0.source == .replacement }.map(\.fileName))
            pinnedMediaNames.formUnion(audio.filter { $0.source == .file }.map(\.fileName))
            pinnedMediaNames.formUnion((document.clips ?? []).compactMap(\.mediaFileName))
            pinnedMediaNames.formUnion((document.videoOverlays ?? []).map(\.fileName))
            pinnedMediaNames.formUnion((document.imageOverlays ?? []).map(\.fileName))
            if let name = document.style.wallpaperMediaName { pinnedMediaNames.insert(name) }
        }
        if documents.contains(where: \.isolateVoice) {
            pinnedRootNames.insert(RecordingVoiceIsolation.fileName)
        }
        let names = try manager.contentsOfDirectory(atPath: directoryURL.path)
        for name in names where !pinnedRootNames.contains(name) {
            if name.hasPrefix("\(Self.replacementAudioBaseName).")
                || name.hasPrefix("\(RecordingBackgroundMusic.baseName).")
                || name == RecordingVoiceIsolation.fileName,
               let file = RecordingPackageMedia.resolvePackageFile(named: name, in: directoryURL) {
                try? manager.removeItem(at: file)
            }
        }
        RecordingOverlayMedia.cleanupUnreferencedMedia(in: mediaDirectoryURL, referenced: pinnedMediaNames)
    }

    /// What the editor should actually open: the autosaved draft when one
    /// survived, otherwise the last save. Every consumer outside the
    /// editor (flattening, uploads) uses this too, so a deliverable always
    /// reflects the edits the user can see.
    func effectiveEditDocument() -> RecordingEditDocument? {
        try? editDocumentForRendering()
    }

    /// Verifies neither `edit.draft.json` (unless `ignoringDraft`) nor `edit.json` is an
    /// unsafe symlink or was written by a newer format version than this build supports.
    func validateEditVersionsForRendering() throws {
        _ = try readVersionedEdits()
    }

    private func readVersionedEdits(ignoringDraft: Bool = false) throws -> (
        draft: RecordingPackageMedia.EditSnapshot?, saved: RecordingPackageMedia.EditSnapshot?
    ) {
        let draft = ignoringDraft ? nil : try RecordingPackageMedia.readEdit(.draftEdit, in: directoryURL)
        let saved = try RecordingPackageMedia.readEdit(.savedEdit, in: directoryURL)
        try draft?.checkVersion()
        try saved?.checkVersion()
        return (draft, saved)
    }

    func decodeEdit(_ snapshot: RecordingPackageMedia.EditSnapshot) throws -> RecordingEditDocument {
        try decodeSidecar(RecordingEditDocument.self, from: snapshot.data, at: snapshot.url)
    }

    /// Missing legacy edits are fine; existing unreadable, symlinked, dangling, or
    /// newer-format edits (across both draft and saved files) must never expose the master.
    func editDocumentForRendering(ignoringDraft: Bool = false) throws -> RecordingEditDocument? {
        let (draft, saved) = try readVersionedEdits(ignoringDraft: ignoringDraft)
        return try Self.effectiveEdit(saved: saved.map(decodeEdit), draft: draft.map(decodeEdit))
    }

    /// The edit with the higher revision; equal revisions must hold the same edit.
    static func effectiveEdit(saved: RecordingEditDocument?, draft: RecordingEditDocument?) throws -> RecordingEditDocument? {
        guard let draft else { return saved }
        guard let saved else { return draft }
        return try RecordingPackageMedia.activeEditIsDraft(
            draftRevision: draft.revision, savedRevision: saved.revision, sameEdit: draft == saved
        ) ? draft : saved
    }

    /// `editDocumentForRendering` for sidecar bytes already read and checked.
    static func effectiveEdit(in sidecars: EditSidecars) throws -> RecordingEditDocument? {
        let decode = { try CaptureManifest.decoder.decode(RecordingEditDocument.self, from: $0) }
        return try effectiveEdit(saved: sidecars.saved.map(decode), draft: sidecars.draft.map(decode))
    }

    /// True when unsaved edits are sitting in the draft. A draft identical to
    /// the saved document is just a leftover and doesn't count.
    var hasUnsavedDraft: Bool {
        guard let draft = loadDraftDocument() else { return false }
        guard let saved = loadEditDocument() else { return true }
        return draft.revision > saved.revision && draft.withoutRevision != saved.withoutRevision
    }

    static func decodeRestorableSnapshot(_ data: Data) throws -> RecordingEditDocument {
        if let version = RecordingPackageMedia.readFormatVersion(from: data),
           version > RecordingEditDocument.currentFormatVersion {
            throw RecordingPackageMedia.ValidationError.unsupportedFormatVersion(version)
        }
        let document = try CaptureSessionSnapshots.decode(RecordingEditDocument.self, from: data)
        if document.isUnsupportedFutureVersion {
            throw RecordingPackageMedia.ValidationError.unsupportedFormatVersion(document.formatVersion)
        }
        return document
    }

    // MARK: - Project metadata

    func loadProjectMetadata() -> RecordingProjectMetadata? {
        decodeSidecar(RecordingProjectMetadata.self, from: .project)
    }

    func writeProjectMetadata(_ metadata: RecordingProjectMetadata) throws {
        let data = try CaptureManifest.encoder.encode(metadata)
        try Sidecar.project.validateWrite(data)
        try quarantineIfUnreadable(RecordingProjectMetadata.self, .project)
        try data.write(to: projectMetadataURL, options: .atomic)
    }

    /// Read-modify-write so touching one field never drops the others.
    func updateProjectMetadata(_ mutate: (inout RecordingProjectMetadata) -> Void) throws {
        var metadata = RecordingProjectMetadata()
        if let data = try Sidecar.project.read(in: directoryURL) {
            metadata = try decodeSidecar(RecordingProjectMetadata.self, from: data, at: projectMetadataURL)
        }
        metadata.version = RecordingProjectMetadata.currentVersion
        mutate(&metadata)
        try writeProjectMetadata(metadata)
    }

    // MARK: - Render stamp

    private struct RenderStamp: Codable {
        static let currentLayoutVersion = 4
        var layoutVersion = currentLayoutVersion
        var document: RecordingEditDocument?

        var usesCurrentLayout: Bool {
            layoutVersion == Self.currentLayoutVersion
                || (layoutVersion == 3 && document?.redactions.isEmpty != false)
        }
    }

    func loadRenderStamp() -> RecordingEditDocument? {
        guard let data = try? Sidecar.render.read(in: directoryURL) else { return nil }
        if let stamp = try? CaptureManifest.decoder.decode(RenderStamp.self, from: data) {
            return stamp.document
        }
        // Older builds stored the edit document directly.
        return try? CaptureManifest.decoder.decode(RecordingEditDocument.self, from: data)
    }

    func writeRenderStamp(_ document: RecordingEditDocument?) throws {
        let data = try CaptureManifest.encoder.encode(RenderStamp(document: document))
        try Sidecar.render.validateWrite(data)
        try data.write(to: renderStampURL, options: .atomic)
    }

    /// The movie deliverable only when it provably matches `document`.
    /// Export and Share can then skip the render instead of trusting that
    /// nothing has changed since it was made. The deliverable is the shared
    /// movie (`forVideoRendering`); a local export opts in to an exact match,
    /// so a GIF or HEVC export never gets it.
    func freshFinalURL(matching document: RecordingEditDocument?, forLocalExport: Bool = false) -> URL? {
        let document = forLocalExport ? document?.withoutRevision : document?.forVideoRendering
        // Older renders could include cut caption wording, omit replacement
        // audio, or keep a redaction on past its end.
        guard let existing = existingFinalURL,
              let safeFinal = RecordingPackageMedia.resolvePackageFile(named: existing.lastPathComponent, in: directoryURL),
              let data = try? Sidecar.render.read(in: directoryURL),
              let renderStamp = try? CaptureManifest.decoder.decode(RenderStamp.self, from: data),
              renderStamp.usesCurrentLayout else { return nil }
        let stamp = renderStamp.document?.withoutRevision
        if stamp == document { return safeFinal }
        // Swapping only the container leaves every encoded sample intact, so
        // the render survives and export converts it on the way out.
        if let document, Self.differsOnlyByExportContainer(document, stamp) { return safeFinal }
        return nil
    }
}

extension RecordingSession {
    /// Old Library recordings stored an absolute wallpaper URL. Studio packs
    /// a verified image into `media/` the next time it writes the edit.
    @MainActor func legacyWallpaperURL(for style: StoredRecordingStudioStyle) -> URL? {
        guard case .customWallpaper(let path) = style.background, path.hasPrefix("/"), !path.contains("\0"),
              RecordingSessionStore.ownsRecording(at: directoryURL) else { return nil }
        return URL(fileURLWithPath: ScreendropStorage.remapLegacyPath(path))
    }
}

extension RecordingPackageMedia {
    @discardableResult
    static func validateRenderInputs(in directory: URL) throws -> ResolvedRenderInputs {
        try validateRenderInputs(in: directory, comparingEdits: decodedEditsMatch)
    }

    static func validateRawImportInputs(in directory: URL) throws -> ResolvedRawImport {
        let session = RecordingSession(directoryURL: directory)
        return try validateRawImportInputs(in: directory, comparingEdits: decodedEditsMatch) { draft, saved, active in
            // Even an inactive unreadable edit previously blocked Raw import.
            let inactive = active.url == draft?.url ? saved : draft
            if let inactive { _ = try session.decodeEdit(inactive) }
            return try session.decodeEdit(active).redactions
        }
    }

    private static func decodedEditsMatch(_ lhs: Data, _ rhs: Data) throws -> Bool {
        let decoder = CaptureManifest.decoder
        return try decoder.decode(RecordingEditDocument.self, from: lhs)
            == decoder.decode(RecordingEditDocument.self, from: rhs)
    }
}

nonisolated struct CaptureManifest: Codable, Sendable, Equatable {
    var version = 1
    var createdAt = Date()
    /// Duration of the finished screen movie, in seconds.
    var duration: TimeInterval = 0
    var pixelWidth = 0
    var pixelHeight = 0
    /// Points→pixels scale of the captured source (Retina factor).
    var pixelScale: Double = 1
    var sourceDisplayID: UInt32?
    var includesSystemAudio = false
    var includesMicrophone = false
    /// Where the camera movie's t=0 falls on the screen movie's timeline.
    /// Positive means the camera started after the screen recording.
    var cameraLeadIn: TimeInterval?
    var cameraWidth: Int?
    var cameraHeight: Int?
    /// True when the capture excluded the OS cursor, so playback and export
    /// must draw the synthetic pointer from the capture sidecar. Optional so
    /// manifests written before this field decode as nil (cursor in pixels).
    var pointerSynthesized: Bool?
    /// New sessions keep press feedback out of the lossless screen master and
    /// reconstruct it from the pointer capture. Nil means a legacy session
    /// whose pixels may already contain the configured mouse indicators.
    var pressEffectsBaked: Bool?
    var pressEffectsEnabled: Bool?
    /// Whether Sukusho's own windows were visible to the capture when it
    /// started. Nil for sessions recorded before this was kept.
    var includesAppWindows: Bool?
    var captureMode: RecordingCaptureMode?
    var capturedWindowTitle: String?
    /// Stop writes the Agent Prompt for a Bug report take.
    var isBugReport: Bool?
    /// A Bug report take with Include app logs on: whose log to read after Stop, and when.
    var appLogSpan: RecordingAppLogs.Span?
    /// The macOS the take was recorded on ("Version 27.3 (Build …)"), for bug reports.
    var systemVersion: String?

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

nonisolated enum RecordingSessionStore {
    static var recordingsDirectory: URL {
        return ScreendropStorage.applicationSupportDirectory
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    static func ownsRecording(at directory: URL) -> Bool {
        RecordingPackageMedia.isOwnedPackage(directory, in: recordingsDirectory)
    }

    static func createSession() throws -> RecordingSession {
        let directory = recordingsDirectory
            .appendingPathComponent(SukushoFileNames.recordingName())
            .appendingPathExtension(SukushoFileNames.recordingExtension)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return RecordingSession(directoryURL: directory)
    }

    static func allSessions() -> [RecordingSession] {
        (try? listSessions()) ?? []
    }

    /// Throws when the Recordings folder exists but can't be listed; a
    /// missing folder just means no recordings yet.
    static func listSessions() throws -> [RecordingSession] {
        try ScreendropStorage.folderContents(at: recordingsDirectory)
            .filter { RecordingSession.isSessionDirectory($0) }
            .map { RecordingSession(directoryURL: $0) }
    }

    static func deleteSession(_ session: RecordingSession) throws {
        try FileManager.default.trashItem(at: session.directoryURL, resultingItemURL: nil)
        Task { await CaptureLibraryThumbnails.shared.remove(for: [session.directoryURL]) }
    }
}
