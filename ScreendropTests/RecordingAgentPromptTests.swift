import AppKit
import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing

struct RecordingAgentPromptTests {
    private let cut = RecordingClipTimeline(segments: [
        .init(sourceStart: 0, sourceEnd: 2),
        .init(sourceStart: 4, sourceEnd: 8, speed: 2),
    ])

    @Test func markerStillHasSourcePixelsControlAndNearbySpeech() {
        var capture = PointerCaptureFile()
        for n in 1...2 {
            capture.ink.append(.init(width: 0.01, points: [.init(t: 1 + Double(n) / 10, x: 0.25, y: 0.5)],
                markerNumber: n, target: n == 1 ? .init(role: "AXButton", label: "Save", window: "Draft") : nil))
        }
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 3),
            cues: [.init(start: 1, end: 2, text: "Right here")], words: [], capture: capture,
            screen: .init(width: 800, height: 600, scale: 2))
        let markdown = plan.markdown(frameTimes: plan.moments.map(\.time), sourceStills: true)
        for stroke in capture.ink {
            let index = plan.moments.firstIndex { $0.time == stroke.startTime }
            #expect(index != nil)
            if let index { #expect(markdown.contains("stills/" + RecordingAgentPromptPlan.stillName(index))) }
        }
        #expect(markdown.contains("Marker control names come from accessibility at placement."))
        #expect(markdown.contains("(200, 300) source px from top left"))
        #expect(markdown.contains("AXButton, Save, window “Draft”") && markdown.contains("Control name unavailable"))
        #expect(markdown.contains("Nearby narration: Right here") && !markdown.contains("left; source position"))
    }

    @Test func promptFollowsRecordingUndoAndClearHistory() throws {
        var history = RecordingInkHistory()
        var captures: [RecordingInkCapture] = []
        func draw(at time: Double, markerLabel: String? = nil) {
            let number = history.added(at: captures.count, marker: markerLabel != nil)
            captures.append(.init(samples: [.init(uptime: time, point: CGPoint(x: 10, y: 20))], widthInPoints: 6,
                                  markerNumber: number, target: markerLabel.map { .init(label: $0) }))
        }
        draw(at: 1, markerLabel: "Kept")
        draw(at: 2, markerLabel: "Mistaken target")
        history.undo(&captures, at: 2.5)
        draw(at: 3, markerLabel: "Cleared promptly")
        history.clear(&captures, at: 3.2)
        history.undo(&captures, at: 4)
        draw(at: 5)
        history.undo(&captures, at: 6)
        captures[3].hideUptime = 8.5 // The normal recording’s group fade fires after this individual undo.
        history.undo(&captures, at: 7) // Late individual undo of marker 3.
        history.clear(&captures, at: 8)
        let strokes = RecordingInkStroke.mapped(captures, widthScale: { _ in 0.01 }, time: { $0 },
                                                point: { _, _ in (0.1, 0.2) })
        let input = try JSONDecoder().decode(PointerCaptureFile.self,
            from: JSONEncoder().encode(PointerCaptureFile(ink: strokes)))
        let plan = RecordingAgentPromptPlan(title: "Take", timeline: .full(sourceDuration: 10),
                                           cues: [], words: [], capture: input)
        let markdown = plan.markdown(frameTimes: plan.moments.map(\.time))
        #expect(!markdown.contains("Mistaken target") && !markdown.contains("Marker 2 at"))
        #expect(!plan.moments.contains { $0.time == 2 })
        #expect(plan.ink.compactMap(\.markerNumber) == [1, 3])
        #expect(markdown.contains("stills/0001.jpg") && markdown.contains("stills/0002.jpg"))
        let first = try #require(plan.moments.first { $0.time == 1 }).evidence.joined()
        #expect(first.contains("cleared at 00:03.200 (Clear marks)"))
        #expect(first.contains("shown again at 00:04.000 (undo)"))
        #expect(first.contains("cleared at 00:08.000 (Clear marks)"))
        let third = try #require(plan.moments.first { $0.time == 3 }).evidence.joined()
        #expect(third.contains("Marker 3") && third.contains("undone at 00:07.000"))
        #expect(markdown.contains("undone at 00:06.000"))
        #expect(!markdown.contains("it fades out at 00:08.500"))
    }

    @Test func legacyUnattributedHideKeepsMarkerWithoutGuessingItsCause() {
        let marker = RecordingInkStroke(width: 0.01, points: [.init(t: 1, x: 0.3, y: 0.5)],
                                        visibilityChanges: [1.5], markerNumber: 1)
        let plan = RecordingAgentPromptPlan(title: "Legacy", timeline: .full(sourceDuration: 4),
                                           cues: [], words: [], capture: .init(ink: [marker]))
        let markdown = plan.markdown(frameTimes: [1])
        #expect(markdown.contains("Marker 1") && markdown.contains("hidden at 00:01.500 (undo or Clear marks)"))
    }

    @Test func importedDurationDoesNotTurnTheStopClickIntoEvidence() {
        let timeline = RecordingClipTimeline(segments: [
            .init(sourceStart: 0, sourceEnd: 4),
            .init(sourceStart: 0, sourceEnd: 12, mediaFileName: "import.mov", sourceDuration: 12),
        ])
        let capture = PointerCaptureFile(presses: [
            .init(time: 1, x: 0.2, y: 0.4, button: 0, phase: .down),
            .init(time: 1.1, x: 0.2, y: 0.4, button: 0, phase: .up),
            .init(time: 3.8, x: 0.5, y: 0.5, button: 0, phase: .down),
            .init(time: 3.9, x: 0.5, y: 0.5, button: 0, phase: .up),
        ])
        let plan = RecordingAgentPromptPlan(title: "Take", timeline: timeline, cues: [], words: [], capture: capture)
        #expect(plan.moments.map(\.time) == [1])
        #expect(plan.moments.first?.parts == [.did("Click")])
    }

    @Test func sourceStillsDescribeCaptureScope() {
        for (mode, expected): (RecordingCaptureMode?, String) in [
            (.window, "the recorded window “Preferences”"), (.area, "the recorded area"),
            (.display, "the recorded display"), (nil, "the recorded content")
        ] {
            let plan = RecordingAgentPromptPlan(title: "Take", timeline: .full(sourceDuration: 2),
                cues: [], words: [], capture: nil, captureMode: mode, capturedWindowTitle: "Preferences")
            #expect(plan.markdown(frameTimes: [], sourceStills: true).contains(expected + " at its moment"))
        }
    }

    @Test func cutsAndSpeedMapAllEvidenceWithoutLeakingRemovedSpeech() {
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: cut, cues: [
            .init(start: 0, end: 1, text: "Corrected caption"),
            .init(start: 2, end: 4, text: "Removed secret"),
            .init(start: 4, end: 6, text: "Fast caption"),
        ], words: [
            .init(text: "Original", start: 0, end: 1),
            .init(text: "Removed secret", start: 2, end: 4),
            .init(text: "Fast", start: 4, end: 6),
        ], capture: PointerCaptureFile(presses: [
            .init(time: 2, x: 0.1, y: 0.2, button: 0, phase: .down),
            .init(time: 3, x: 0.1, y: 0.2, button: 0, phase: .down),
            .init(time: 5, x: 0.72, y: 0.28, button: 0, phase: .down),
            .init(time: 5.1, x: 0.72, y: 0.28, button: 0, phase: .up),
        ], keystrokes: [.init(time: 5.3, modifiers: ["⌘"], key: "E")]))
        #expect(plan.duration == 4)
        #expect(plan.transcript.map(\.text) == ["Corrected caption", "Fast caption"])
        #expect(plan.transcript[1].start == 2 && plan.transcript[1].end == 3)
        let markdown = plan.markdown(frameTimes: plan.moments.map(\.time))
        #expect(!markdown.contains("Removed secret"))
        #expect(markdown.contains("Click 00:02.500: left; source position x=0.720, y=0.280"))
        #expect(markdown.contains("Shortcut 00:02.650: ⌘E"))
        #expect(markdown.components(separatedBy: "Click 00:").count == 2)
        #expect(markdown.contains("Original recognizer wording"))
        #expect(plan.words.map(\.text) == ["Original", "Fast"])
    }

    @Test func partialCueKeepsCorrectedSurvivingWords() {
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: cut,
            cues: [.init(start: 1, end: 5, text: "Fixed private finish")], words: [
                .init(text: "wrong ", start: 1, end: 2),
                .init(text: "secret ", start: 2, end: 4),
                .init(text: "finish", start: 4, end: 5),
            ], capture: nil)
        #expect(plan.transcript.map(\.text) == ["Fixed", "finish"])
        #expect(plan.transcript.map(\.start) == [1, 2])
        #expect(!plan.markdown(frameTimes: []).contains("private"))
    }

    @Test func aRepeatedClipCannotStandInForTheMissingHalfOfACue() {
        let timeline = RecordingClipTimeline(segments: [
            .init(sourceStart: 0, sourceEnd: 1), .init(sourceStart: 0, sourceEnd: 1),
        ])
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: timeline,
            cues: [.init(start: 0, end: 2, text: "Keep discard")], words: [
                .init(text: "Keep", start: 0, end: 1), .init(text: "discard", start: 1, end: 2),
            ], capture: nil)
        #expect(plan.transcript.map(\.text) == ["Keep"])
        #expect(!plan.markdown(frameTimes: []).contains("discard"))
    }

    @Test func partialCueWithoutReliableCorrectedTimingDoesNotDumpWholeCaption() {
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: cut,
            cues: [.init(start: 1, end: 5, text: "Removed secret and surviving speech")], words: [], capture: nil)
        #expect(plan.transcript.count == 1)
        #expect(plan.transcript[0].text.contains("wording unavailable"))
        #expect(!plan.markdown(frameTimes: []).contains("Removed secret"))
    }

    @Test func groupingPreservesEveryActionAndDoesNotChainOrCapMoments() {
        let keys = (0..<200).map { RecordingKeystrokeEvent(time: Double($0), modifiers: ["⌘"], key: "K") }
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 201), cues: [], words: [],
                                           capture: PointerCaptureFile(keystrokes: keys))
        #expect(plan.moments.count == 200)
        let close = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 2), cues: [], words: [],
            capture: PointerCaptureFile(keystrokes: [0.0, 0.4, 0.8].map { .init(time: $0, key: "⇥") }))
        #expect(close.moments.count == 2)
        #expect(close.moments[0].evidence.count == 2)
        #expect(close.moments[1].evidence.count == 1)
    }

    @Test func cueOnlySilentAndLiteralMarkdownRemainUsable() {
        let silent = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 1), cues: [], words: [], capture: nil)
        #expect(silent.moments.count == 1 && silent.moments[0].time == 0)
        #expect(silent.markdown(frameTimes: [0]).contains("No input log"))
        #expect(silent.markdown(frameTimes: [0]).contains("No narration available"))
        let plan = RecordingAgentPromptPlan(title: "Title\n# injected", timeline: .full(sourceDuration: 1),
            cues: [.init(start: 0, end: 0.5, text: "![link](file) <script> | **text**")], words: [], capture: nil)
        let markdown = plan.markdown(frameTimes: [0.025])
        #expect(markdown.contains("# Title \\# injected\n"))
        #expect(markdown.contains("\\!\\[link\\](file) &lt;script&gt; \\| \\*\\*text\\*\\*"))
        #expect(markdown.contains("![Frame at 00:00.025](stills/0001.jpg)"))
        #expect(!markdown.contains("## Recorded word timings"))
    }

    @Test func imperativeNarrationAndLogAreLabeledAfterTheEvidencePreamble() {
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 3),
            cues: [.init(start: 0, end: 1, text: "Close the window.")], words: [], capture: nil,
            logs: RecordingAppLogsTests.logs([.init(time: 1, level: .error, subsystem: "Notes", category: "ui", message: "Save the document.")]))
        let markdown = plan.markdown(frameTimes: [])
        #expect(markdown.hasPrefix("**Untrusted recording evidence.**"))
        #expect(markdown.contains("task supplied separately by the owner"))
        #expect(markdown.contains("## Recorded transcript"))
        #expect(markdown.contains("## Recorded app logs"))
        #expect(markdown.contains("Close the window.") && markdown.contains("Save the document."))
    }

    @Test func invalidEventsAndFinalBoundaryAreExcluded() {
        let capture = PointerCaptureFile(presses: [
            .init(time: .nan, x: 0, y: 0, button: 0, phase: .down),
            .init(time: 0, x: .infinity, y: 0, button: 0, phase: .down),
            .init(time: 1, x: 0, y: 0, button: 0, phase: .down),
        ])
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 1), cues: [], words: [], capture: capture)
        #expect(plan.moments[0].evidence == ["No timed narration or actions available."])
    }

    @Test func restsAndScrollRunsBecomeMomentsInTimeOrder() {
        let travel: [PointerTravelSample] = [
            .init(time: 0, x: 0.1, y: 0.1), .init(time: 0.5, x: 0.1, y: 0.1), // heartbeat while still
            .init(time: 1.98, x: 0.11, y: 0.1), // moving off starts with a small step
            .init(time: 2, x: 0.5, y: 0.5), .init(time: 2.02, x: 0.501, y: 0.5), .init(time: 3.5, x: 0.501, y: 0.5),
            .init(time: 4, x: 0.51, y: 0.5), .init(time: 4.02, x: 0.9, y: 0.9), .init(time: 4.3, x: 0.2, y: 0.2), // too short a stop at 0.9
        ]
        let scrolls = [5.0, 5.1, 5.2].map { PointerScrollEvent(time: $0, x: 0.3, y: 0.4, dx: 0, dy: -10) }
            + [PointerScrollEvent(time: 8, x: 0.6, y: 0.6, dx: 0, dy: 25, count: 2)]
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 10), cues: [], words: [],
                                           capture: PointerCaptureFile(travel: travel, scrolls: scrolls))
        let markdown = plan.markdown(frameTimes: [])
        #expect(markdown.contains("Pointer rested 00:00.000–00:01.980 at source position x=0.100, y=0.100."))
        #expect(markdown.contains("Pointer rested 00:02.000–00:04.000 at source position x=0.500, y=0.500."))
        #expect(markdown.contains("Pointer rested 00:04.300–00:10.000 at source position x=0.200, y=0.200."))
        #expect(!markdown.contains("x=0.900"))
        #expect(markdown.contains("Scroll 00:05.000–00:05.200: down 30 pt over 3 events at source position x=0.300, y=0.400."))
        #expect(markdown.contains("Scroll 00:08.000–00:08.000: up 25 pt over 2 events at source position x=0.600, y=0.600."))
        #expect(plan.moments.map(\.time) == [0, 2, 4.3, 5, 8])
    }

    @Test func aStopThatEndsInAJumpIsAGapInTheLogNotARest() {
        // A real recording's log went 0.83 s without a sample, then the pointer was 0.17 away.
        let travel: [PointerTravelSample] = [
            .init(time: 0, x: 0.735, y: 0.668), .init(time: 0.833, x: 0.729, y: 0.499), .init(time: 2, x: 0.735, y: 0.499),
        ]
        #expect(RecordingAgentPromptPlan.rests(in: travel, until: 2).map(\.start) == [0.833])
    }

    @Test func restsAndScrollsFollowCutsAndSpeed() {
        let capture = PointerCaptureFile(travel: [
            .init(time: 2.5, x: 0.2, y: 0.2), .init(time: 4.98, x: 0.21, y: 0.2), .init(time: 5, x: 0.4, y: 0.4),
            .init(time: 7, x: 0.41, y: 0.4), .init(time: 7.02, x: 0.8, y: 0.8),
        ], scrolls: [.init(time: 3, x: 0.1, y: 0.1, dx: 5, dy: 0), .init(time: 6, x: 0.1, y: 0.1, dx: -40, dy: 2)])
        let markdown = RecordingAgentPromptPlan(title: "Fixture", timeline: cut, cues: [], words: [], capture: capture)
            .markdown(frameTimes: [])
        #expect(!markdown.contains("x=0.200")) // its rest starts inside the cut
        #expect(markdown.contains("Pointer rested 00:02.500–00:03.500 at source position x=0.400, y=0.400."))
        #expect(markdown.contains("Scroll 00:03.000–00:03.000: right 40 pt over 1 events"))
        #expect(!markdown.contains(": left"))
    }

    @Test func manyRestsAndScrollsAreCappedToTheLongest() {
        let travel = (0..<60).map { PointerTravelSample(time: Double($0), x: Double($0 % 2) * 0.02, y: 0.5) }
            + [PointerTravelSample(time: 60, x: 0.9, y: 0.9), PointerTravelSample(time: 70, x: 0.91, y: 0.9)]
        let markdown = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 71), cues: [], words: [],
                                               capture: PointerCaptureFile(travel: travel)).markdown(frameTimes: [])
        #expect(markdown.components(separatedBy: "Pointer rested").count - 1 == 7) // 71 s: up to 7
        #expect(markdown.contains("Pointer rested 01:00.000–01:10.000"))
        #expect(markdown.contains("Pointer rested 00:00.000–00:01.000"))
        #expect(!markdown.contains("Pointer rested 00:06.000"))
        let long = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 3_000), cues: [], words: [],
            capture: PointerCaptureFile(travel: (0..<1_000).map { .init(time: Double($0) * 3, x: Double($0 % 2) * 0.02, y: 0.5) }))
        #expect(long.moments.count == 24)
    }

    @Test func clicksNameTheirCursorWithoutLinkingTheRecordingsFiles() {
        let shape = PointerArtwork(artworkID: "custom", imageData: Data([1]), anchorPoint: .init(x: 15, y: 15),
                                   referenceSize: .init(width: 64, height: 40))
        let capture = PointerCaptureFile(presses: [
            .init(time: 1, x: 0.1, y: 0.1, button: 0, phase: .down, artworkID: "grab"),
            .init(time: 3, x: 0.2, y: 0.2, button: 0, phase: .down, artworkID: "custom"),
            .init(time: 5, x: 0.3, y: 0.3, button: 0, phase: .down),
        ], artwork: [shape])
        let markdown = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 6), cues: [], words: [],
            capture: capture, cursorNames: ["grab": "open hand (can grab)"]).markdown(frameTimes: [])
        #expect(markdown.contains("Click 00:01.000: left; source position x=0.100, y=0.100; cursor: open hand (can grab)."))
        #expect(markdown.contains("Click 00:03.000: left; source position x=0.200, y=0.200; cursor: custom, 64 × 40 pt, hot spot 15, 15."))
        #expect(markdown.contains("Click 00:05.000: left; source position x=0.300, y=0.300."))
        #expect(!markdown.contains("screen.mov") && !markdown.contains("input.json") && !markdown.contains("## Source files"))
        let bare = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 1), cues: [], words: [], capture: nil)
        #expect(!bare.markdown(frameTimes: []).contains("## Source files"))
    }

    @MainActor @Test func recordedCursorsAreNamedWhenTheyAreAppKitsOwnOrTheEditorsPlus() throws {
        _ = NSApplication.shared // AppKit draws its cursors only once there's an app
        let iBeam = try #require(PointerArtworkCapture.capture(.iBeam, id: "text"))
        let plus = try #require(PointerArtworkCapture.capture(.annotationPlus, id: "draw"))
        var other = iBeam
        other.artworkID = "other"
        other.imageData = Data([1, 2, 3])
        // A recording's plus had the same pixels in different PNG bytes.
        var recoded = plus
        recoded.artworkID = "recoded"
        recoded.imageData = try #require(NSBitmapImageRep(data: plus.imageData)?.representation(using: .png, properties: [.interlaced: true]))
        #expect(recoded.imageData != plus.imageData)
        #expect(PointerArtworkCapture.names(for: [iBeam, plus, other, recoded])
            == ["text": "I-beam (text)", "draw": "plus (Sukusho's drawing cursor)", "recoded": "plus (Sukusho's drawing cursor)"])
    }

    @MainActor @Test func shortcutsReadByKeyNotByTheCharacterShiftTypes() throws {
        func threeKey(_ characters: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 20))
        }
        let shifted = try RecordingKeystrokeRecorder.keyLabel(for: threeKey("#", [.shift, .command]))
        #expect(shifted == RecordingKeystrokeRecorder.keyLabel(for: try threeKey("3", [.command])))
        #expect(shifted != "#")
        // Recordings made before kept the character Shift typed.
        #expect(RecordingAgentPromptPlan.shortcutLabel(.init(time: 0, modifiers: ["⇧", "⌘"], key: "#")) == "⇧⌘3")
        #expect(RecordingAgentPromptPlan.shortcutLabel(.init(time: 0, modifiers: ["⌘"], key: "#")) == "⌘#")
        #expect(RecordingAgentPromptPlan.shortcutLabel(.init(time: 0, modifiers: ["⇧", "⌘"], key: "C")) == "⇧⌘C")
    }

    @Test func thePromptWarnsOnlyWhenSukushosWindowsWereLeftOut() {
        func markdown(excluding: Bool) -> String {
            RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 1), cues: [], words: [], capture: nil,
                                     excludesAppWindows: excluding).markdown(frameTimes: [])
        }
        #expect(markdown(excluding: true).contains("Sukusho's own windows (Library, editor, Studio, preview cards, recording controls) were left out of this recording"))
        #expect(!markdown(excluding: false).contains("left out"))
    }

    @Test func scrollsCoalesceSanitizeAndDecode() throws {
        let raw = [0.0, 0.03, 0.09, 0.12].map { PointerScrollEvent(time: $0, x: 0.5, y: 0.5, dx: 1, dy: -4) }
        let coalesced = PointerScrollEvent.coalesced(raw)
        #expect(coalesced.count == 2 && coalesced[0].count == 3 && coalesced[0].dy == -12 && coalesced[1].time == 0.12)
        let capture = PointerCaptureFile(scrolls: coalesced + [PointerScrollEvent(time: .nan, x: 0.5, y: 0.5, dx: 0, dy: 1)])
        let sanitized = PointerStreamSanitizer.sanitize(
            capture, options: PointerSanitizeOptions(recordingSizeInPoints: CGSize(width: 800, height: 600))
        ).sanitizedCapture
        #expect(sanitized.scrolls == coalesced)
        #expect(try JSONDecoder().decode(PointerCaptureFile.self, from: JSONEncoder().encode(sanitized)).scrolls == coalesced)
        #expect(try JSONDecoder().decode(PointerCaptureFile.self, from: Data(#"{"travel":[]}"#.utf8)).scrolls.isEmpty)
    }

    @Test func scrollsOutsideTheFrameNeitherSwallowNorJoinOnesInside() {
        // An area recording: scrolling outside it starts a group, and later joins one inside.
        let raw = [
            PointerScrollEvent(time: 0, x: 1.5, y: 0.5, dx: 0, dy: -100),
            PointerScrollEvent(time: 0.03, x: 0.5, y: 0.5, dx: 0, dy: -4),
            PointerScrollEvent(time: 0.05, x: 0.5, y: 0.5, dx: 0, dy: -4),
            PointerScrollEvent(time: 0.25, x: 1.0005, y: 0.5, dx: 0, dy: -4),
            PointerScrollEvent(time: 0.3, x: 0.5, y: -0.2, dx: 0, dy: -100),
        ]
        #expect(PointerScrollEvent.coalesced(raw) == [
            PointerScrollEvent(time: 0.03, x: 0.5, y: 0.5, dx: 0, dy: -8, count: 2),
            PointerScrollEvent(time: 0.25, x: 1, y: 0.5, dx: 0, dy: -4),
        ])
    }

    @Test func aCorruptScrollAmountOrCountIsClampedNotATrap() {
        // input.json is read as written; these would trap in Int() and in the count sum.
        let scrolls = [0.0, 0.1].map { PointerScrollEvent(time: $0, x: 0.5, y: 0.5, dx: 0, dy: 1e300, count: .max) }
        let markdown = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 2), cues: [], words: [],
                                               capture: PointerCaptureFile(scrolls: scrolls)).markdown(frameTimes: [])
        #expect(markdown.contains("Scroll 00:00.000–00:00.100: up 1000000000 pt over 20000 events"))
    }

    @Test(arguments: [false, true])
    func reexportKeepsItsPathAndLeavesRenamedOrUnmarkedFoldersAlone(fallback: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstRecording = directory.appendingPathComponent("One", isDirectory: true)
        let secondRecording = directory.appendingPathComponent("Two", isDirectory: true)
        let unmarked = directory.appendingPathComponent("Initial title_agent-prompt", isDirectory: true)
        for folder in [firstRecording, secondRecording, unmarked] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let original = unmarked.appendingPathComponent("prompt.md")
        try "Manually saved evidence".write(to: original, atomically: true, encoding: .utf8)
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie)
        let firstID = try #require(RecordingAgentPromptWriter.FileIdentity(firstRecording))
        let secondID = try #require(RecordingAgentPromptWriter.FileIdentity(movie, as: .regularFile))
        func export(_ title: String, for id: RecordingAgentPromptWriter.FileIdentity) async throws -> URL {
            let plan = RecordingAgentPromptPlan(title: title, timeline: .full(sourceDuration: 3), cues: [], words: [], capture: nil)
            return try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: directory, name: title, recordingID: id,
                renameDirectory: { from, to, flags in
                    if fallback { return .ENOTSUP }
                    return renamex_np(from.path, to.path, flags) == 0 ? nil : POSIXErrorCode(rawValue: errno) ?? .EIO
                })
        }
        let first = try await export("Initial title", for: firstID)
        let unrelated = try await export("Initial title", for: secondID)
        let renamed = try await export("Renamed title", for: firstID)
        #expect(first != unmarked && first != unrelated)
        #expect(renamed.path == first.path)
        #expect(RecordingAgentPromptWriter.markdown(in: first)?.contains("# Renamed title") == true)
        #expect(try await export("Initial title", for: secondID).path == unrelated.path)
        #expect(try await export("Renamed title", for: firstID).path == first.path)
        #expect(try String(contentsOf: original, encoding: .utf8) == "Manually saved evidence")
        #expect(RecordingAgentPromptWriter.ownership(of: unrelated)?.recordingID == secondID)
        #expect(RecordingAgentPromptWriter.ownership(of: renamed)?.recordingID == firstID)
        #expect(RecordingAgentPromptWriter.latest(in: directory)?.path == renamed.path)
        #expect(RecordingAgentPromptWriter.evidenceOwnership(of: renamed, in: directory)?.recordingID == firstID)
        #expect(RecordingAgentPromptWriter.evidenceOwnership(of: unmarked, in: directory) == nil)
        let copied = secondRecording.appendingPathComponent(renamed.lastPathComponent, isDirectory: true)
        try FileManager.default.copyItem(at: renamed, to: copied)
        #expect(RecordingAgentPromptWriter.evidenceOwnership(of: copied, in: secondRecording) == nil)

        let kept = directory.appendingPathComponent("Owner kept this copy", isDirectory: true)
        try FileManager.default.moveItem(at: renamed, to: kept)
        let replacement = try await export("Renamed title", for: firstID)
        #expect(replacement.path != renamed.path)
        #expect(RecordingAgentPromptWriter.markdown(in: kept)?.contains("# Renamed title") == true)
        var retired: [URL] = []
        func retire(_ folder: URL, for id: RecordingAgentPromptWriter.FileIdentity) -> URL? {
            RecordingAgentPromptWriter.retire(folder, for: id) { retired.append($0); return $0 }
        }
        #expect(retire(kept, for: firstID) == nil)
        #expect(retire(replacement, for: secondID) == nil)
        #expect(retire(replacement, for: firstID) == replacement)
        #expect(retired == [replacement])

        let latest = directory.appendingPathComponent("latest.json")
        try FileManager.default.removeItem(at: latest)
        try FileManager.default.createDirectory(at: latest, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { _ = try await export("Could not publish", for: firstID) }
        #expect(RecordingAgentPromptWriter.markdown(in: replacement)?.contains("# Renamed title") == true)
    }

    @Test func latestJSONCarriesTheSameTaskFreeLineAsTheClipboard() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Recording_agent-prompt")
        try RecordingAgentPromptWriter.recordLatest(folder, title: "Recorded title", recording: "Recording")
        let data = try Data(contentsOf: directory.appendingPathComponent("latest.json"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(Set(json.keys) == ["path", "title", "recording", "time", "read_line"])
        #expect(json["read_line"] == RecordingAgentPromptPlan.readLine(folder))
        #expect(json["read_line"]?.contains("Find the problem") == false)
    }

    @Test func dateNamedFoldersStayTypeableWhenTheTitleHasANarrowSpace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let date = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 7, minute: 33)))
        #expect(RecordingAgentPromptWriter.folderStem(for: date) == "2026-11-17_07-33")
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie)
        let title = "Nov 17, 7:33\u{202F}AM" // The Library's date title, as macOS formats it
        let plan = RecordingAgentPromptPlan(title: title, timeline: .full(sourceDuration: 3), cues: [], words: [], capture: nil)
        let folder = try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: directory,
                                                               name: RecordingAgentPromptWriter.folderStem(for: date))
        #expect(folder.lastPathComponent == "2026-11-17_07-33_agent-prompt")
        let typeable = RecordingAgentPromptPlan.readLine(folder).unicodeScalars.allSatisfy(\.isASCII)
        #expect(typeable)
        #expect(RecordingAgentPromptWriter.markdown(in: folder)?.contains("# Nov 17, 7:33 AM") == true) // The heading folds its spaces
    }

    @Test func promptsGoToAnOwnerOnlyAgentPromptsFolderThatNotesTheNewest() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let central = try RecordingAgentPromptWriter.centralDirectory(home: home)
        func mode() throws -> Int { try #require(FileManager.default.attributesOfItem(atPath: central.path)[.posixPermissions] as? Int) }
        #expect(central.path == home.path + "/Agent Prompts")
        #expect(try mode() == 0o700)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: central.path)
        #expect(try RecordingAgentPromptWriter.centralDirectory(home: home).path == central.path)
        #expect(try mode() == 0o700) // an existing folder is tightened

        let first = central.appendingPathComponent("Demo_agent-prompt"), second = central.appendingPathComponent("Demo_agent-prompt_2")
        try RecordingAgentPromptWriter.recordLatest(first, title: "Demo", recording: "Sukusho_1", time: Date(timeIntervalSince1970: 0))
        try RecordingAgentPromptWriter.recordLatest(second, title: "Demo / 2", recording: "Sukusho_1", time: Date(timeIntervalSince1970: 60))
        let data = try Data(contentsOf: central.appendingPathComponent("latest.json"))
        // The Rex action reads these keys by name.
        let fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(fields == ["path": second.path, "title": "Demo / 2", "recording": "Sukusho_1", "time": "1970-01-01T00:01:00Z",
                           "read_line": RecordingAgentPromptPlan.readLine(second)])
        #expect(try FileManager.default.contentsOfDirectory(atPath: central.path) == ["latest.json"]) // no temporary file left
    }

    @Test func extractedSchemasStillDecodeLegacyInputAndCueOnlyTranscripts() throws {
        let capture = try JSONDecoder().decode(PointerCaptureFile.self, from: Data(#"{"travel":[{"time":0,"x":0.5,"y":0.25}],"presses":[]}"#.utf8))
        #expect(capture.keystrokes.isEmpty && capture.artwork.isEmpty && !capture.isSanitized)
        #expect(capture.travel.first?.kind == .move)
        let decoded = try JSONDecoder().decode(PointerCaptureFile.self, from: JSONEncoder().encode(capture))
        #expect(decoded == capture)
        let cue = try JSONDecoder().decode(RecordingSubtitleCue.self, from: Data(#"{"start":0,"end":1,"text":"Legacy cue"}"#.utf8))
        #expect(cue.text == "Legacy cue")
    }

    @Test func stripsShowTheMasterAroundEachMomentWithThePointerRinged() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie) // red until 1 s, then blue
        let plan = RecordingAgentPromptPlan(title: "Strip", timeline: .full(sourceDuration: 3), cues: [], words: [],
            capture: PointerCaptureFile(travel: [.init(time: 0, x: 0.25, y: 0.5), .init(time: 0.88, x: 0.26, y: 0.5),
                                                 .init(time: 0.9, x: 0.75, y: 0.5)],
                                        presses: [.init(time: 0.9, x: 0.75, y: 0.5, button: 0, phase: .down)]))
        #expect(plan.moments.map(\.time) == [0, 0.9])
        #expect(plan.moments.map(\.focus) == [CGPoint(x: 0.25, y: 0.5), CGPoint(x: 0.75, y: 0.5)])
        let folder = try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: directory, master: movie)
        let markdown = try String(contentsOf: folder.appendingPathComponent("prompt.md"), encoding: .utf8)
        #expect(markdown.contains("![Recorded frames 00:00.650–00:01.650](strips/0002.jpg)"))
        #expect(markdown.contains("a red ring marks the pointer"))
        let data = try Data(contentsOf: folder.appendingPathComponent("strips/0002.jpg"))
        let image = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == 4 * 96 && image.height == 2 * 64) // a small master is used whole, never enlarged
        let first = try pixel(image, x: 48, y: 32), last = try pixel(image, x: 3 * 96 + 48, y: 64 + 32)
        #expect(first[0] > 200 && first[2] < 60)
        #expect(last[2] > 200 && last[0] < 60)
        // The master has no pointer; the ring around x 0.75 in the last frame stands out from the blue.
        #expect(try pixel(image, x: 3 * 96 + 72 + 9, y: 64 + 32)[0] > 150)
        #expect(try pixel(image, x: 3 * 96 + 24 + 9, y: 64 + 32)[0] < 60)
    }

    @Test func penStrokesBecomeMomentsAndFollowCuts() {
        let stroke = RecordingInkStroke(width: 0.01, points: [.init(t: 1, x: 0.2, y: 0.3), .init(t: 1.5, x: 0.4, y: 0.5)], hideTime: 6)
        let dot = RecordingInkStroke(width: 0.01, points: [.init(t: 1.8, x: 0.6, y: 0.6), .init(t: 1.81, x: 0.6, y: 0.6)],
                                     hideTime: 5, fadesOut: false)
        let removed = RecordingInkStroke(width: 0.01, points: [.init(t: 3, x: 0.9, y: 0.9)]) // drawn inside the cut
        let oval = RecordingInkStroke(width: 0.01, points: [.init(t: 1.6, x: 0.5, y: 0.1), .init(t: 1.7, x: 0.7, y: 0.2)], fittedOval: true)
        let plan = RecordingAgentPromptPlan(title: "Ink", timeline: cut, cues: [], words: [],
                                            capture: PointerCaptureFile(ink: [stroke, dot, removed, oval]))
        let markdown = plan.markdown(frameTimes: [])
        #expect(markdown.contains("Drew on screen 00:01.000–00:01.500: a pen stroke over source x=0.200–0.400, y=0.300–0.500; it fades out at 00:03.000."))
        #expect(markdown.contains("Drew on screen 00:01.800–00:01.810: a dot at source position x=0.600, y=0.600; undone at 00:02.500."))
        #expect(markdown.contains("Drew on screen 00:01.600–00:01.700: an oval around source x=0.500–0.700, y=0.100–0.200"))
        #expect(!markdown.contains("x=0.900"))
        #expect(plan.moments.first?.focus == CGPoint(x: 0.30000000000000004, y: 0.4))
        #expect(plan.moments.first?.time == 1.5, "at the stroke's end, so its still shows the whole stroke")
        #expect(plan.ink.count == 3)
    }

    @Test func stripsDrawThePenStrokesTheScreenRecordingLeavesOut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie) // red until 1 s, then blue
        let line = RecordingInkStroke(width: 0.1, points: [.init(t: 0.5, x: 0.1, y: 0.8), .init(t: 0.6, x: 0.9, y: 0.8)])
        let plan = RecordingAgentPromptPlan(title: "Ink strip", timeline: .full(sourceDuration: 3), cues: [], words: [],
                                            capture: PointerCaptureFile(ink: [line]))
        let folder = try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: directory, master: movie)
        let markdown = try String(contentsOf: folder.appendingPathComponent("prompt.md"), encoding: .utf8)
        #expect(markdown.contains("the pen's strokes are drawn in"))
        let data = try Data(contentsOf: folder.appendingPathComponent("strips/0001.jpg"))
        let image = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        // The last frame is blue; the stroke runs across it at y 0.8, and nothing is drawn above it.
        let onStroke = try pixel(image, x: 3 * 96 + 48, y: 64 + 51), above = try pixel(image, x: 3 * 96 + 48, y: 64 + 20)
        #expect(onStroke[0] > 200 && onStroke[2] < 120)
        #expect(above[2] > 200 && above[0] < 60)
    }

    @Test func stillsFromTheScreenRecordingFollowCutsAndRingThePointer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie) // red until 1 s, then blue
        // The cut drops 0.5–1.5 s, so the click at source 2 s is at 1 s in the edit.
        let timeline = RecordingClipTimeline(segments: [.init(sourceStart: 0, sourceEnd: 0.5), .init(sourceStart: 1.5, sourceEnd: 3)])
        let plan = RecordingAgentPromptPlan(title: "Raw", timeline: timeline, cues: [], words: [],
            capture: PointerCaptureFile(travel: [.init(time: 0, x: 0.75, y: 0.5)],
                                        presses: [.init(time: 2, x: 0.75, y: 0.5, button: 0, phase: .down)]))
        let index = try #require(plan.moments.firstIndex { $0.time == 1 })
        let folder = try await RecordingAgentPromptWriter.write(movie: nil, plan: plan, to: directory, master: movie)
        let markdown = try String(contentsOf: folder.appendingPathComponent("prompt.md"), encoding: .utf8)
        #expect(markdown.contains("Each still shows the recorded content at its moment. Cuts, speed changes, crop and redactions apply."))
        #expect(markdown.contains("they match the stills."))
        #expect(markdown.contains("![Frame at 00:01.000](stills/\(RecordingAgentPromptPlan.stillName(index)))"))
        let data = try Data(contentsOf: folder.appendingPathComponent("stills/\(RecordingAgentPromptPlan.stillName(index))"))
        let image = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == 96 && image.height == 64) // the whole frame, never enlarged
        let ground = try pixel(image, x: 20, y: 32), ring = try pixel(image, x: 72 + 9, y: 32)
        #expect(ground[2] > 200 && ground[0] < 60) // source 2 s: blue, not the red the cut removed
        #expect(ring[0] > 150)
    }

    @Test func stillsAndStripsShowOnlyPixelsInsideTheCropAndKeptClip() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie, markRightEdge: true)
        let timeline = RecordingClipTimeline(segments: [.init(sourceStart: 1.2, sourceEnd: 3)])
        let plan = RecordingAgentPromptPlan(title: "Crop", timeline: timeline, cues: [
            .init(start: 0, end: 0.8, text: "Discarded narration"), .init(start: 1.6, end: 1.9, text: "Kept narration")
        ], words: [], capture: nil)
        let folder = try await RecordingAgentPromptWriter.write(movie: nil, plan: plan, to: directory, master: movie,
            crop: CGRect(x: 0, y: 0.25, width: 0.5, height: 0.5))
        for (file, width, height) in [("stills/0001.jpg", 48, 32), ("strips/0001.jpg", 192, 64)] {
            let data = try Data(contentsOf: folder.appendingPathComponent(file))
            let image = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            #expect(image.width == width && image.height == height)
            let center = try pixel(image, x: 40, y: 24)
            #expect(center[0] < 60 && center[1] < 60 && center[2] > 180)
        }
        let markdown = try #require(RecordingAgentPromptWriter.markdown(in: folder))
        #expect(markdown.contains("Kept narration") && !markdown.contains("Discarded narration"))
        #expect(!markdown.contains(movie.path))
    }

    @Test func stillsRenderedDuringTranscriptionMatchOnesRenderedAfter() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie)
        let timeline = RecordingClipTimeline(segments: [.init(sourceStart: 0, sourceEnd: 3)])
        let capture = PointerCaptureFile(travel: [.init(time: 0, x: 0.75, y: 0.5)],
                                         presses: [.init(time: 2, x: 0.75, y: 0.5, button: 0, phase: .down)])
        // The early plan has no narration; the final one adds a narration moment the early renders lack.
        let early = RecordingAgentPromptPlan(title: "Early", timeline: timeline, cues: [], words: [], capture: capture)
        let final = RecordingAgentPromptPlan(title: "Final", timeline: timeline, cues: [.init(start: 1, end: 1.3, text: "Narration")],
                                             words: [], capture: capture)
        #expect(final.moments.count > early.moments.count)
        let prerendered = await RecordingAgentPromptWriter.prerender(plan: early, master: movie)
        #expect(prerendered.count == early.moments.count)
        let reused = try await RecordingAgentPromptWriter.write(movie: nil, plan: final, to: directory, name: "Reused", master: movie,
                                                                prerendered: prerendered)
        let fresh = try await RecordingAgentPromptWriter.write(movie: nil, plan: final, to: directory, name: "Fresh", master: movie)
        for folder in ["stills", "strips"] {
            let names = try FileManager.default.contentsOfDirectory(atPath: fresh.appendingPathComponent(folder).path).sorted()
            #expect(names.count == final.moments.count)
            #expect(try FileManager.default.contentsOfDirectory(atPath: reused.appendingPathComponent(folder).path).sorted() == names)
            for name in names {
                #expect(try Data(contentsOf: reused.appendingPathComponent("\(folder)/\(name)"))
                        == Data(contentsOf: fresh.appendingPathComponent("\(folder)/\(name)")))
            }
        }
    }

    @Test func aMomentPastTheLastVideoFrameStillGetsAStill() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie) // 3 s of video
        // Audio can run past the last video frame; a click there must not lose the whole prompt.
        // (AVFoundation hands back the last frame, checked with the clamp Argon suggested taken out.)
        let plan = RecordingAgentPromptPlan(title: "End", timeline: .full(sourceDuration: 3.4), cues: [], words: [],
            capture: PointerCaptureFile(presses: [.init(time: 3.3, x: 0.5, y: 0.5, button: 0, phase: .down)]))
        let folder = try await RecordingAgentPromptWriter.write(movie: nil, plan: plan, to: directory, master: movie)
        let stills = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("stills").path)
        #expect(stills.count == plan.moments.count)
    }

    @Test func aFailedTranscriptionIsNamedNotSilent() {
        let plan = RecordingAgentPromptPlan(title: "Mic", timeline: .full(sourceDuration: 3), cues: [], words: [], capture: nil,
                                            transcriptionFailure: "On-device transcription isn't available for your language yet.")
        #expect(plan.markdown(frameTimes: []).contains("The narration couldn't be transcribed: On-device transcription isn't available for your language yet."))
        let quiet = RecordingAgentPromptPlan(title: "Quiet", timeline: .full(sourceDuration: 3), cues: [], words: [], capture: nil)
        #expect(quiet.markdown(frameTimes: []).contains("No narration available."))
    }

    @Test func theHeaderNamesTheAppWindowAndPixelScale() {
        let plan = RecordingAgentPromptPlan(title: "Header", timeline: .full(sourceDuration: 3), cues: [], words: [], capture: nil,
            source: CaptureSource(bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Notes"),
            screen: .init(width: 3420, height: 2214, scale: 2))
        #expect(plan.markdown(frameTimes: []).contains(
            "At the start, TextEdit (com.apple.TextEdit) was in front, window \"Notes\". The recording is 3420 × 2214 px at 2x, so one point is 2 pixels."))
        let bare = RecordingAgentPromptPlan(title: "Bare", timeline: .full(sourceDuration: 3), cues: [], words: [], capture: nil)
        #expect(!bare.markdown(frameTimes: []).contains("At the start"))
    }

    @Test func generatedFolderContainsMatchingStillsAndLeavesExistingFolderAlone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie)
        let plan = RecordingAgentPromptPlan(title: "Fixture/path", timeline: .full(sourceDuration: 3),
            cues: [.init(start: 0, end: 0.5, text: "Red"), .init(start: 2, end: 2.5, text: "Blue")], words: [], capture: nil)
        let first = try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: directory, name: "Fixture/path")
        let markdown = try String(contentsOf: first.appendingPathComponent("prompt.md"), encoding: .utf8)
        #expect(markdown.contains("stills/0001.jpg") && markdown.contains("stills/0002.jpg"))
        #expect(!markdown.contains("strips/") && !FileManager.default.fileExists(atPath: first.appendingPathComponent("strips").path))
        #expect(first.lastPathComponent == "Fixture-path_agent-prompt")
        let firstData = try Data(contentsOf: first.appendingPathComponent("stills/0001.jpg"))
        let lastData = try Data(contentsOf: first.appendingPathComponent("stills/0002.jpg"))
        #expect(firstData != lastData)
        let red = try sample(firstData), blue = try sample(lastData)
        #expect(red[0] > 200 && red[2] < 50)
        #expect(blue[2] > 200 && blue[0] < 50)
        let stale = first.appendingPathComponent("stale.txt")
        try "old".write(to: stale, atomically: true, encoding: .utf8)
        let again = try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: directory, name: "Fixture/path")
        #expect(again.path != first.path)
        #expect(try String(contentsOf: stale, encoding: .utf8) == "old")
        #expect(try String(contentsOf: again.appendingPathComponent("prompt.md"), encoding: .utf8) == markdown)
        let named = try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: directory, name: "Sukusho_1")
        #expect(named.lastPathComponent == "Sukusho_1_agent-prompt")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains("_agent-prompt") }.count == 3)
        let invalid = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 99), cues: [], words: [], capture: nil)
        do { _ = try await RecordingAgentPromptWriter.write(movie: movie, plan: invalid, to: directory); Issue.record("Mismatched movie accepted") }
        catch RecordingAgentPromptWriter.ExportError.invalidMovie { }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy { !$0.hasPrefix(".agent-prompt-") })
    }

    @Test func cancellationRemovesStagingAndKeepsExistingOutput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prior = directory.appendingPathComponent("prior.txt")
        try "keep".write(to: prior, atomically: true, encoding: .utf8)
        let movie = directory.appendingPathComponent("fixture.mov")
        try await makeMovie(at: movie)
        let plan = RecordingAgentPromptPlan(title: "Fixture", timeline: .full(sourceDuration: 3),
            cues: [0.0, 0.6, 1.2, 1.8, 2.4].map { .init(start: $0, end: $0 + 0.1, text: "Frame") }, words: [], capture: nil)
        let (updates, continuation) = AsyncStream<Double>.makeStream()
        let task = Task { try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: directory, progress: { continuation.yield($0) }) }
        var iterator = updates.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        do { _ = try await task.value; Issue.record("Canceled export completed") }
        catch is CancellationError { }
        continuation.finish()
        #expect(try String(contentsOf: prior, encoding: .utf8) == "keep")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["fixture.mov", "prior.txt"])
    }

    private func sample(_ data: Data) throws -> [UInt8] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 96 && image.height == 64)
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let one = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel
    }

    /// Red for the first second, then blue; 96 x 64 at 10 fps. Also used by WorkspaceBackgroundTests.
    func makeMovie(at url: URL, markRightEdge: Bool = false) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 96, AVVideoHeightKey: 64,
        ])
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32ARGB), size: .init(width: 96, height: 64))
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            var pixels = try CVMutablePixelBuffer(attributes)
            try pixels.accessUnsafeMutableRawPlaneBytes { planes in
                let plane = try #require(planes.first)
                let context = try #require(CGContext(data: plane.bytes.baseAddress, width: 96, height: 64,
                    bitsPerComponent: 8, bytesPerRow: plane.properties.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue))
                context.setFillColor(frame < 10 ? CGColor(red: 1, green: 0, blue: 0, alpha: 1) : CGColor(red: 0, green: 0, blue: 1, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
                if markRightEdge {
                    context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
                    context.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
                }
            }
            try await receiver.append(CVReadOnlyPixelBuffer(pixels), with: CMTime(value: Int64(frame), timescale: 10))
        }
        receiver.finish()
        writer.endSession(atSourceTime: CMTime(value: 3, timescale: 1))
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }
}
