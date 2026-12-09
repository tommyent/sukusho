import Foundation
import Testing

/// What the Library offers for a capture: the inspector's action at the end of the kind row (sd-k8xx).
@MainActor struct CaptureLibraryMenusTests {
    @Test func theInspectorsKindRowEndsInTrashForASavedCaptureAndAStarForAnother() {
        let saved = LibraryInspectorShelfAction(isSaved: true, busy: false)
        #expect(saved == LibraryInspectorShelfAction(symbol: "trash", help: "Move to Trash…", isDestructive: true, isEnabled: true))
        let unsaved = LibraryInspectorShelfAction(isSaved: false, busy: false)
        #expect(unsaved == LibraryInspectorShelfAction(symbol: "star", help: "Move to Saved", isDestructive: false, isEnabled: true))
        // Off while the Library is at work on something else, as the row's buttons were.
        #expect(!LibraryInspectorShelfAction(isSaved: true, busy: true).isEnabled)
        #expect(!LibraryInspectorShelfAction(isSaved: false, busy: true).isEnabled)
    }
}
