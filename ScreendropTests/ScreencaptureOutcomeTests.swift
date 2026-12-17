import Foundation
import Testing

/// A screenshot the owner can't cancel that comes back with nothing is a failure, not a cancel (sd-1125).
@MainActor struct ScreencaptureOutcomeTests {
    private static let file = URL(fileURLWithPath: "/tmp/screenshot.png")
    private static let fullScreen = ["-D", "1"]
    private static let pickedArea = ["-R", "10,20,300,200", "-T", "3"]
    private static let window = ["-w", "-o"]
    private static let systemArea = ["-s", "-T", "3"]

    private static func classify(_ args: [String], status: Int32?, file exists: Bool, message: String = "") -> ScreencaptureOutcome {
        ScreencaptureOutcome.classify(args: args, file: file, exitStatus: status, fileExists: exists, message: message)
    }

    @Test func aFileWrittenIsDoneWhateverTheForm() {
        for args in [Self.fullScreen, Self.pickedArea, Self.window, Self.systemArea] {
            #expect(Self.classify(args, status: 0, file: true) == .done(Self.file))
            #expect(Self.classify(args, status: 0, file: true).url == Self.file)
        }
    }

    @Test func anInteractiveCaptureThatEndsWithoutAFileWasCancelled() {
        for args in [Self.window, Self.systemArea] {
            #expect(Self.classify(args, status: 1, file: false) == .cancelled)
            #expect(Self.classify(args, status: 0, file: false) == .cancelled)
            #expect(Self.classify(args, status: 1, file: false).url == nil)
        }
    }

    @Test func fullScreenOrAPickedAreaWithoutAFileFailed() {
        for args in [Self.fullScreen, Self.pickedArea] {
            #expect(Self.classify(args, status: 1, file: false) == .failed(reason: "macOS's screenshot tool stopped with error 1."))
            #expect(Self.classify(args, status: 0, file: false) == .failed(reason: "macOS's screenshot tool finished without saving a file."))
            // Its own words, when it gave any.
            #expect(Self.classify(args, status: 1, file: false, message: "could not create image from rect\n")
                    == .failed(reason: "macOS's screenshot tool said: could not create image from rect"))
        }
    }

    @Test func aToolThatCouldNotBeStartedFailedWhateverTheForm() {
        for args in [Self.fullScreen, Self.pickedArea, Self.window, Self.systemArea] {
            #expect(Self.classify(args, status: nil, file: false, message: "The file doesn't exist.")
                    == .failed(reason: "The file doesn't exist."))
        }
    }

    @Test func failureAlertOffersSystemSettingsWhenPermissionIsMissing() {
        let missing = ScreencaptureFailureAlert(
            reason: "macOS's screenshot tool stopped with error 1.",
            hasScreenCapturePermission: false
        )
        #expect(missing.title == "Couldn't take the screenshot")
        #expect(missing.opensScreenRecordingSettings)
        #expect(missing.text.contains("Screen Recording permission"))
        #expect(missing.text.contains("Screen & System Audio Recording"))

        let allowed = ScreencaptureFailureAlert(
            reason: "macOS's screenshot tool stopped with error 1.",
            hasScreenCapturePermission: true
        )
        #expect(allowed.title == "Couldn't take the screenshot")
        #expect(!allowed.opensScreenRecordingSettings)
        #expect(allowed.text == "macOS's screenshot tool stopped with error 1.")
    }
}
