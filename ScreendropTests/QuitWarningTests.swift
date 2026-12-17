import Foundation
import Testing

/// What Quit says (sd-amnt): unsaved captures as before, and Studio edits whose draft couldn't be written on the way out.
@MainActor struct QuitWarningTests {
    private static let capturesText = """
        These captures haven't been saved to your Mac and will be lost if you quit. \
        Turn on Auto Save in Settings to keep every capture automatically.
        """
    private static let first = URL(fileURLWithPath: "/tmp/First.sukushorec")
    private static let second = URL(fileURLWithPath: "/tmp/Second.sukushorec")

    @Test func everyDraftWrittenQuitsAsBefore() throws {
        // Nothing unsaved, or only projects whose drafts were written: quit at once.
        #expect(QuitWarning(unsavedCaptures: 0, unsavedProjects: 0, unwrittenDrafts: []) == nil)
        #expect(QuitWarning(unsavedCaptures: 0, unsavedProjects: 2, unwrittenDrafts: []) == nil)
        // Unsaved captures: today's alert, word for word.
        let one = try #require(QuitWarning(unsavedCaptures: 1, unsavedProjects: 0, unwrittenDrafts: []))
        #expect(one.title == "You have 1 unsaved capture")
        #expect(one.text == Self.capturesText)
        let three = try #require(QuitWarning(unsavedCaptures: 3, unsavedProjects: 2, unwrittenDrafts: []))
        #expect(three.title == "You have 3 unsaved captures")
        #expect(three.text == Self.capturesText + "\n\n2 recording projects have unsaved edits. Those are kept and restored the next time you open them.")
        let kept = try #require(QuitWarning(unsavedCaptures: 1, unsavedProjects: 1, unwrittenDrafts: []))
        #expect(kept.text == Self.capturesText + "\n\n1 recording project has unsaved edits. Those are kept and restored the next time you open them.")
    }

    @Test func aDraftThatCouldNotBeWrittenStopsTheQuit() throws {
        let warning = try #require(QuitWarning(unsavedCaptures: 0, unsavedProjects: 1, unwrittenDrafts: [Self.first]))
        #expect(warning.title == "The latest edits to a recording couldn't be saved")
        #expect(warning.text == "They'll be lost if Sukusho quits. Choose Cancel to keep Sukusho open and try saving in Studio.")
        // Two Studio windows on one recording fail together: that's one recording.
        let same = try #require(QuitWarning(unsavedCaptures: 0, unsavedProjects: 2, unwrittenDrafts: [Self.first, Self.first]))
        #expect(same.title == "The latest edits to a recording couldn't be saved")
        let two = try #require(QuitWarning(unsavedCaptures: 0, unsavedProjects: 3, unwrittenDrafts: [Self.first, Self.second]))
        #expect(two.title == "The latest edits to 2 recordings couldn't be saved")
        #expect(two.text == """
            They'll be lost if Sukusho quits. Choose Cancel to keep Sukusho open and try saving in Studio.

            1 other recording project has unsaved edits. Those are kept and restored the next time you open them.
            """)
    }

    @Test func oneAlertSaysBothAndKeptCountsOnlyWrittenDrafts() throws {
        let warning = try #require(QuitWarning(unsavedCaptures: 2, unsavedProjects: 3, unwrittenDrafts: [Self.first]))
        #expect(warning.title == "You have 2 unsaved captures")
        #expect(warning.text == Self.capturesText + """
            \n\nThe latest edits to a recording couldn't be saved and will be lost too.

            2 other recording projects have unsaved edits. Those are kept and restored the next time you open them.
            """)
        // Every project's draft failed: nothing is said to be kept.
        let none = try #require(QuitWarning(unsavedCaptures: 1, unsavedProjects: 1, unwrittenDrafts: [Self.first]))
        #expect(!none.text.contains("kept"))
        #expect(none.text.contains("couldn't be saved"))
    }
}
