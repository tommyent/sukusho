enum ScreenRecordingState: Equatable {
    case idle
    case starting
    case recording
    case paused
    case finishing

    var canDiscard: Bool { self == .recording || self == .paused }
}

/// What the recording shortcut does at a given moment: what the bar's own control does then (sd-1d6h).
enum RecordingShortcutAction: Equatable {
    /// Opens or closes the picker; `showPicker`'s guards still apply, so a scrolling capture beeps.
    case togglePicker
    /// The countdown bar's Cancel.
    case cancelCountdown
    /// The recording bar's Stop.
    case stop
    /// The bar's Stop is greyed while the take starts or finishes.
    case nothing

    static func resolve(state: ScreenRecordingState, countingDownToRecord: Bool, scrollingCaptureRunning: Bool) -> Self {
        if scrollingCaptureRunning { return .togglePicker }
        switch state {
        case .recording, .paused: return .stop
        case .starting, .finishing: return .nothing
        case .idle: return countingDownToRecord ? .cancelCountdown : .togglePicker
        }
    }
}
