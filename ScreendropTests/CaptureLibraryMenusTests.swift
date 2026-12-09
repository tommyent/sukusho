import Foundation
import SwiftUI
import Testing

/// What the Library offers for a capture or a clip: the inspector's action at the end of the kind row (sd-k8xx), Send
/// to Rex… for clips (sd-h6o3), and a recording's own menu items, Send to Rex… among them (sd-zgar).
@MainActor struct CaptureLibraryMenusTests {
    @Test func theInspectorsKindRowEndsInTheCardsStarThenTheTrashForEveryCapture() {
        let trash = LibraryInspectorShelfAction(symbol: "trash", help: "Move to Trash…", isDestructive: true, isEnabled: true)
        #expect(LibraryInspectorShelfAction.trash(busy: false) == trash)
        #expect(LibraryInspectorShelfAction.star(isSaved: true, busy: false)
            == LibraryInspectorShelfAction(symbol: "star.fill", help: "Remove from Saved", isDestructive: false, isEnabled: true))
        #expect(LibraryInspectorShelfAction.star(isSaved: false, busy: false)
            == LibraryInspectorShelfAction(symbol: "star", help: "Add to Saved", isDestructive: false, isEnabled: true))
        // Off while the Library is at work on something else, as the row's buttons were.
        #expect(!LibraryInspectorShelfAction.trash(busy: true).isEnabled)
        #expect(!LibraryInspectorShelfAction.star(isSaved: true, busy: true).isEnabled)
        #expect(!LibraryInspectorShelfAction.star(isSaved: false, busy: true).isEnabled)
        // The owner, 2026-12-09: the filled star is the system yellow; the outline keeps the quiet gray.
        #expect(LibrarySaveStar.tint(isSaved: true) == .yellow)
        #expect(LibrarySaveStar.tint(isSaved: false) == nil)
    }

    private static func clip(_ kind: ClipboardEntryKind, _ text: String? = nil, image: String? = nil) -> ClipboardEntry {
        ClipboardEntry(id: UUID().uuidString, kind: kind, text: text, title: nil,
                       imageURL: image.map { URL(fileURLWithPath: "/tmp/\($0)") }, libraryPath: nil, byteSize: 0,
                       pixelWidth: 0, pixelHeight: 0, sourceBundleID: nil, isRemote: false,
                       firstCopiedAt: .now, lastCopiedAt: .now, timesCopied: 1, pinnedAt: nil)
    }

    @Test func picturesGoAsPicturesAndOnePlainTextAsTheMessage() {
        let red = Self.clip(.image, image: "red.png"), blue = Self.clip(.image, image: "blue.png")
        #expect(ClipboardRexSend([red]) == .pictures([red]))
        #expect(ClipboardRexSend([blue, red]) == .pictures([blue, red]))
        #expect(ClipboardRexSend([Self.clip(.text, "Why does the build fail?")]) == .text("Why does the build fail?"))
        #expect(ClipboardRexSend([Self.clip(.snippet, "Review this and list the bugs.")]) == .text("Review this and list the bugs."))
        // Not offered: files, links, colours, a picture with no kept image, empty text, several texts, a mix.
        for entries in [[Self.clip(.files, "/tmp/a.pdf")], [Self.clip(.text, "https://example.com/a")], [Self.clip(.text, "#FF8800")],
                        [Self.clip(.image)], [Self.clip(.text, "  \n")], [Self.clip(.text, "one"), Self.clip(.text, "two")],
                        [red, Self.clip(.text, "and this")], []] {
            #expect(ClipboardRexSend(entries) == nil, "offered for \(entries.map(\.kind))")
        }
    }

    @Test func aTextClipGoesAsItWasCopiedUpToRexsLimit() {
        // Indents and line breaks are the clip's own.
        #expect(ClipboardRexSend([Self.clip(.text, "    print(1)\n    print(2)\n")]) == .text("    print(1)\n    print(2)\n"))
        // Over 256 KB is offered off, as Rex takes a paste as one argument of its command.
        #expect(!ClipboardRexSend.text(String(repeating: "a", count: ClipboardRexSend.textLimit)).isTooLong)
        #expect(ClipboardRexSend.text(String(repeating: "a", count: ClipboardRexSend.textLimit + 1)).isTooLong)
        #expect(!ClipboardRexSend.pictures([]).isTooLong)
    }

    @Test func aTextClipGoesFirstAndWhatWasTypedFollows() {
        #expect(ClipboardRexSend.text("The log").message(typed: "") == "The log")
        #expect(ClipboardRexSend.text("The log").message(typed: "Why does it fail?") == "The log\n\nWhy does it fail?")
        #expect(ClipboardRexSend.pictures([]).message(typed: "Look at this.") == "Look at this.")
    }

    @Test func aRecordingsSendToRexComesRightAfterExportBugReport() {
        #expect(RecordingMenuItem.menu(hasSession: true, hasBugReport: true, rexInstalled: true)
            == [.exportGIF, .exportBugReport, .sendToRex, .exportGuide, .showBugReport])
        #expect(RecordingMenuItem.menu(hasSession: true, hasBugReport: false, rexInstalled: true)
            == [.exportGIF, .exportBugReport, .sendToRex, .exportGuide])
        #expect(RecordingMenuItem.menu(hasSession: true, hasBugReport: true, rexInstalled: false)
            == [.exportGIF, .exportBugReport, .exportGuide, .showBugReport])
        // A bare movie, with no recording session, has no bug report to send.
        #expect(RecordingMenuItem.menu(hasSession: false, hasBugReport: false, rexInstalled: true) == [.exportGIF])
        #expect(RecordingMenuItem.sendToRex.rawValue == "Send to Rex…")
    }

    @Test func aMissingOrOutOfDateBugReportIsExportedBeforeItIsSent() {
        #expect(RecordingMenuItem.exportsBeforeSending(hasBugReport: false, stale: false))
        #expect(RecordingMenuItem.exportsBeforeSending(hasBugReport: true, stale: true))
        #expect(!RecordingMenuItem.exportsBeforeSending(hasBugReport: true, stale: false))
    }
}
