import Foundation

/// How a run of `screencapture` ended (sd-1125). Clicking a window (`-w`) or dragging an area (`-s`) can be cancelled
/// with Esc, which ends like a failure, with no file. Full screen (`-D`) and an area already picked in Sukusho's own
/// picker (`-R`) leave nothing to cancel, so no file there is a failure to tell the owner about.
nonisolated enum ScreencaptureOutcome: Equatable, Sendable {
    case done(URL)
    case cancelled
    case failed(reason: String)

    var url: URL? {
        if case .done(let url) = self { url } else { nil }
    }

    /// `args`: the capture's own arguments. `exitStatus`: nil when `screencapture` couldn't be started, `message`
    /// then saying why; otherwise `message` is what it wrote to standard error.
    static func classify(args: [String], file: URL, exitStatus: Int32?, fileExists: Bool,
                         message: String = "") -> ScreencaptureOutcome {
        let said = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let exitStatus else {
            return .failed(reason: said.isEmpty ? "macOS's screenshot tool couldn't be started." : said)
        }
        if exitStatus == 0, fileExists { return .done(file) }
        if args.contains("-w") || args.contains("-s") { return .cancelled }
        if !said.isEmpty { return .failed(reason: "macOS's screenshot tool said: \(said)") }
        return .failed(reason: exitStatus == 0
            ? "macOS's screenshot tool finished without saving a file."
            : "macOS's screenshot tool stopped with error \(exitStatus).")
    }
}

/// The alert shown when a screenshot capture fails for the user (sd-1125).
struct ScreencaptureFailureAlert: Equatable {
    let title: String
    let text: String
    let opensScreenRecordingSettings: Bool

    init(reason: String, hasScreenCapturePermission: Bool) {
        title = "Couldn't take the screenshot"
        if hasScreenCapturePermission {
            text = reason
            opensScreenRecordingSettings = false
        } else {
            text = """
                Sukusho needs Screen Recording permission under Privacy & Security > \
                Screen & System Audio Recording. After turning it on, quit and reopen \
                Sukusho - macOS applies the permission on relaunch.
                """
            opensScreenRecordingSettings = true
        }
    }
}
