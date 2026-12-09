// One star, kept by the capture (the owner, 2026-12-09, bead sd-ayrf): a clip that is a copy of a Library capture shows
// and changes the capture's star, never one of its own; any other clip keeps its own, as before.
import Foundation
import Testing

@Suite
struct OneStarTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("OneStarTests-\(UUID().uuidString)", isDirectory: true)

    private func clip(_ kind: ClipboardEntryKind = .image, _ text: String? = nil, library: String? = nil,
                      pinned: Date? = nil, ago: TimeInterval = 0) -> ClipboardEntry {
        ClipboardEntry(id: UUID().uuidString, kind: kind, text: text, title: nil, imageURL: nil, libraryPath: library,
                       byteSize: 0, pixelWidth: 1440, pixelHeight: 900, sourceBundleID: nil, isRemote: false,
                       firstCopiedAt: now - ago, lastCopiedAt: now - ago, timesCopied: 1, pinnedAt: pinned)
    }

    private func capture(_ path: String, saved: Date? = nil) -> LinkedCapture {
        LinkedCapture(id: UUID().uuidString, path: path, savedAt: saved)
    }

    @Test func aLinkedClipShowsItsCapturesStar() {
        let starred = capture("/History/starred.png", saved: now)
        let plain = capture("/History/plain.png")
        let clips = ClipboardList.linked([clip(library: starred.path), clip(library: plain.path), clip(library: "/History/gone.png")],
                                         to: [starred, plain])
        #expect(clips.map(\.capture) == [starred, plain, nil])
        #expect(clips.map(\.isSaved) == [true, false, false])
        // Its own mark stays as it was: the star is the capture's.
        #expect(clips.map(\.isArchived) == [false, false, false])
    }

    @Test func starringALinkedClipStarsItsCaptureAndNeverTheClip() {
        let shot = capture("/History/shot.png")
        let linked = ClipboardList.linked([clip(library: shot.path), clip(library: shot.path)], to: [shot])
        let change = ClipboardList.starChange(linked, saving: true)
        #expect(change.captures == [shot])
        #expect(change.clips.isEmpty)

        let starred = capture(shot.path, saved: now)
        let saved = ClipboardList.linked([clip(library: shot.path)], to: [starred])
        #expect(ClipboardList.starChange(saved, saving: false) == .init(captures: [starred], clips: []))
    }

    @Test func unStarringALinkedClipSavedBeforeClearsBoth() {
        let starred = capture("/History/shot.png", saved: now)
        let legacy = ClipboardList.linked([clip(library: starred.path, pinned: now - 60)], to: [starred])
        #expect(legacy[0].isSaved)
        #expect(ClipboardList.starChange(legacy, saving: false) == .init(captures: [starred], clips: legacy))
        // Its capture not starred: the clip's own star, which still shows, is the one that goes.
        let unstarred = ClipboardList.linked([clip(library: starred.path, pinned: now - 60)], to: [capture(starred.path)])
        #expect(unstarred[0].isSaved)
        #expect(ClipboardList.starChange(unstarred, saving: false) == .init(captures: [], clips: unstarred))
    }

    @Test func aClipWithNoCaptureKeepsItsOwnStar() {
        let text = clip(.text, "notes")
        let orphan = clip(library: "/History/trashed.png")
        let clips = ClipboardList.linked([text, orphan], to: [capture("/History/other.png", saved: now)])
        #expect(ClipboardList.starChange(clips, saving: true) == .init(captures: [], clips: clips))
        let pinned = ClipboardList.linked([clip(.text, "kept", pinned: now)], to: [])
        #expect(pinned[0].isSaved)
        #expect(ClipboardList.starChange(pinned, saving: false) == .init(captures: [], clips: pinned))
    }

    private func row(_ capture: LinkedCapture, name: String, video: Bool = false) -> ClipboardEntry {
        var capture = capture
        capture.name = name
        capture.isVideo = video
        return .captureRow(capture, createdAt: now - 86_400, pixelWidth: 1440, pixelHeight: 900, sourceBundleID: nil)
    }

    /// ★ Saved in the popup lists what Library › Saved lists: starred screenshots (one with no clip left), a starred
    /// recording and saved clips, each once, newest saved first; a clip that's only a copy of a starred screenshot isn't
    /// a row of its own.
    @Test func starSavedListsWhatLibrarySavedLists() throws {
        let copied = capture("/History/copied.png", saved: now - 10)
        let cleared = capture("/History/cleared.png", saved: now - 5)
        let recording = LinkedCapture(id: "recording:/Recordings/Walkthrough.sukushorec", path: "/Recordings/Walkthrough.mov",
                                      savedAt: now - 30)
        let note = clip(.text, "saved note", pinned: now - 20)
        let copy = ClipboardList.linked([clip(library: copied.path, ago: 1)], to: [copied])
        let unsaved = clip(.text, "not saved")
        let captures = [row(copied, name: "Pricing page"), row(cleared, name: "Login bug"), row(recording, name: "Walkthrough", video: true),
                        row(capture("/History/unstarred.png"), name: "Not starred")]
        let sections = ClipboardList.popupSections(copy + [note, unsaved], filter: .saved, query: CaptureLibraryQuery(""),
                                                   savedCaptures: captures)
        #expect(sections.map(\.title) == ["Saved"])
        #expect(sections.flatMap(\.entries).map { ClipboardList.title(of: $0) } == ["Login bug", "Pricing page", "saved note", "Walkthrough"])
        #expect(sections.flatMap(\.entries).map(\.isSaved) == [true, true, true, true])
        let recordingRow = try #require(sections.flatMap(\.entries).last)
        #expect(ClipboardList.typeName(of: recordingRow) == "Recording")
        // Every other filter is history as before: the capture rows aren't in it.
        let history = ClipboardList.popupSections(copy + [note], filter: .all, query: CaptureLibraryQuery(""), savedCaptures: captures)
        #expect(history.flatMap(\.entries).filter(\.isCaptureRow).isEmpty)
    }

    @Test func searchInStarSavedFindsACaptureByItsName() {
        let shot = capture("/History/shot.png", saved: now)
        let found = ClipboardList.popupSections([clip(.text, "invoice notes", pinned: now - 60)], filter: .saved,
                                                query: CaptureLibraryQuery("login"),
                                                savedCaptures: [row(shot, name: "Login bug"), row(capture("/History/b.png", saved: now), name: "Pricing")])
        #expect(found.flatMap(\.entries).map(\.id) == ["capture:" + shot.id])
    }

    /// Choosing a capture row puts the capture on the clipboard as the Library's Copy does; a clip, its copy of a
    /// capture included, pastes what was copied.
    @Test func choosingACaptureRowCopiesTheCapture() {
        let shot = capture("/History/shot.png", saved: now)
        let captureRow = row(shot, name: "Login bug")
        #expect(ClipboardList.captureToCopy(captureRow)?.id == shot.id)
        #expect(ClipboardList.captureToCopy(captureRow)?.path == shot.path)
        #expect(ClipboardList.captureToCopy(ClipboardList.linked([clip(library: shot.path)], to: [shot])[0]) == nil)
        #expect(ClipboardList.captureToCopy(clip(.text, "note", pinned: now)) == nil)
        // ⌘1 picks it as it picks a clip.
        let sections = ClipboardList.popupSections([], filter: .saved, query: CaptureLibraryQuery(""), savedCaptures: [captureRow])
        #expect(ClipboardList.numberedEntries(sections).map(\.id) == [captureRow.id])
    }

    /// ⌘. and the ⌘K menu take a star off as well as add one: a capture row's and a copy's from the capture, a clip's
    /// own from the clip.
    @Test func commandPeriodTakesTheStarOffToo() {
        let starred = capture("/History/starred.png", saved: now)
        let captureRow = row(starred, name: "Login bug")
        let copy = ClipboardList.linked([clip(library: starred.path)], to: [starred])[0]
        let savedNote = clip(.text, "note", pinned: now)
        let note = clip(.text, "plain")
        let snippet = clip(.snippet, "signature")
        #expect(ClipboardList.starToggle(of: captureRow) == false)
        #expect(ClipboardList.starToggle(of: copy) == false)
        #expect(ClipboardList.starToggle(of: savedNote) == false)
        #expect(ClipboardList.starToggle(of: note) == true)
        #expect(ClipboardList.starToggle(of: snippet) == nil)
        // Taking a capture row's star off changes the capture alone: the row is no clip.
        let change = ClipboardList.starChange([captureRow], saving: false)
        #expect(change.captures.map(\.id) == [starred.id])
        #expect(change.clips.isEmpty)
        #expect(ClipboardList.starChange([savedNote], saving: false) == .init(captures: [], clips: [savedNote]))
    }

    @Test func anEmptyStarSavedSaysHowToSaveSomething() {
        let saved = ClipboardList.emptyMessage(filter: .saved, query: "", hasLoaded: true, historyOn: true)
        #expect(saved.hasPrefix("Nothing saved yet."))
        #expect(saved.contains("⌘."))
        #expect(!saved.contains("Copy something"))
        #expect(ClipboardList.emptyMessage(filter: .all, query: "", hasLoaded: true, historyOn: true) == "Nothing here yet. Copy something.")
        #expect(ClipboardList.emptyMessage(filter: .saved, query: "zzz", hasLoaded: true, historyOn: true) == "No matches.")
    }

    /// Bug 14: Remove from Saved on a selection of captures and clips takes the star off both, and Add to Saved stars
    /// both; neither touches what is already as asked.
    @Test func aMixedSelectionsStarChangeReachesCapturesAndClips() {
        let starredShot = capture("/History/starred.png", saved: now - 60)
        let recording = LinkedCapture(id: "recording:/Recordings/Demo.sukushorec", path: "/Recordings/Demo.mov", savedAt: now - 30)
        let plainShot = capture("/History/plain.png")
        let savedNote = clip(.text, "note", pinned: now)
        let note = clip(.text, "plain")
        let selection = [starredShot, recording, plainShot]
        let removing = ClipboardList.starChange([savedNote, note], captures: selection, saving: false)
        #expect(removing.captures.map(\.id) == [starredShot.id, recording.id])
        #expect(removing.clips == [savedNote])
        let adding = ClipboardList.starChange([savedNote, note], captures: selection, saving: true)
        #expect(adding.captures.map(\.id) == [plainShot.id])
        #expect(adding.clips == [note])
        // Captures alone, as the menu's Remove from Saved sees them when no clip has a star.
        #expect(!ClipboardList.starChange([note], captures: [starredShot], saving: false).isEmpty)
        #expect(ClipboardList.starChange([note], captures: [plainShot], saving: false).isEmpty)
    }

    /// Bug 13: a copy of a capture the user named shows that name in the popup, on its card and in its row, and both
    /// searches find it by it; a copy of an unnamed capture keeps its own title.
    @Test func aCopyOfANamedCaptureShowsAndIsFoundByItsName() {
        var named = capture("/History/named.png")
        named.name = "Checkout bug"
        var copy = clip(library: named.path)
        copy.modelTitle = "A web page"
        let linked = ClipboardList.linked([copy, clip(library: "/History/unnamed.png")], to: [named, capture("/History/unnamed.png")])
        #expect(ClipboardList.title(of: linked[0]) == "Checkout bug")
        #expect(ClipboardList.cardTitle(of: linked[0]) == "Checkout bug")
        #expect(ClipboardList.gridTitle(of: linked[0]) == "Checkout bug")
        #expect(ClipboardList.title(of: linked[1]) == "Image (1440 × 900)")
        let query = CaptureLibraryQuery("checkout")
        #expect(ClipboardList.popupSections(linked, filter: .all, query: query).flatMap(\.entries).map(\.id) == [copy.id])
        #expect(ClipboardList.sections(linked, filter: .all, query: query, includesSaved: true).flatMap(\.entries).map(\.id) == [copy.id])
    }

    /// The describer leaves a copy of a Library capture alone, as its doc says: the capture has its name and text.
    @Test func theDescriberSkipsACopyOfACapture() {
        let shot = capture("/History/shot.png")
        var copy = clip(library: shot.path)
        copy.imageURL = URL(fileURLWithPath: "/Clips/copy.png")
        var other = clip()
        other.imageURL = URL(fileURLWithPath: "/Clips/other.png")
        let linked = ClipboardList.linked([copy, other], to: [shot])
        #expect(ClipboardList.nextToDescribe(linked, reads: false, describes: true)?.id == other.id)
        #expect(ClipboardList.nextToDescribe([linked[0]], reads: false, describes: true) == nil)
    }

    /// Its text is still read, so the clipboard's search finds words in the picture, as it did before the link.
    @Test func theCopyOfACaptureStillHasItsTextRead() {
        let shot = capture("/History/shot.png")
        var copy = clip(library: shot.path)
        copy.imageURL = URL(fileURLWithPath: "/Clips/copy.png")
        let linked = ClipboardList.linked([copy], to: [shot])
        #expect(ClipboardList.nextToDescribe(linked, reads: true, describes: true)?.id == copy.id)
        var read = linked[0]
        read.readText = "Total due"
        #expect(ClipboardList.nextToDescribe([read], reads: true, describes: true) == nil)
    }

    /// The sweep stays on the clip's own mark: a copy of a starred screenshot still ages out, as it did.
    @Test func theSweepStillRemovesALinkedClipOfAStarredCapture() async throws {
        let store = try ClipboardHistoryStore(directory: directory, deviceID: "test-mac")
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data(repeating: 9, count: 64)
        var copy = ClipboardCapture(kind: .image, hash: ClipboardPasteboardReader.digest(data), image: data, imageExtension: "png",
                                    pixelWidth: 1, pixelHeight: 1, byteSize: data.count)
        copy.libraryPath = directory.appendingPathComponent("History/shot.png").path
        try await store.record(copy, at: now - 40 * 86_400)
        let starred = capture(try #require(copy.libraryPath), saved: now)
        let linked = ClipboardList.linked(try await store.entries(), to: [starred])
        #expect(linked.map(\.isSaved) == [true])
        // Starring it again changes no clip in the store.
        try await store.moveToSaved(ids: ClipboardList.starChange(linked, saving: true).clips.map(\.id))
        #expect(try await store.sweep(now: now, retention: 30 * 86_400, maxBytes: .max) == 1)
        #expect(try await store.entries().isEmpty)
    }
}
