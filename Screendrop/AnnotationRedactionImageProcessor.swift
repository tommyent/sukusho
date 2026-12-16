//
//  AnnotationRedactionImageProcessor.swift
//  Screendrop
//

import CoreGraphics
import CoreImage
import Synchronization

/// The one Core Image context the editor's canvas, its effects and its exports
/// share; `CIContext` is safe to use from several threads at once. Its caches
/// are cleared when the last editor closes, never while another still draws.
nonisolated enum EditorCIContext {
    static let shared = CIContext(options: [.cacheIntermediates: false])
    /// Open editor windows (the annotation editor and Studio, as `AppActivationPolicy` counts them).
    private static let openEditors = Mutex(0)

    static func editorOpened() {
        openEditors.withLock { $0 += 1 }
    }

    /// Clears the caches once the last editor has closed; returns whether it did.
    @discardableResult static func editorClosed() -> Bool {
        let last = openEditors.withLock { count in
            count = max(0, count - 1)
            return count == 0
        }
        if last { shared.clearCaches() }
        return last
    }

    /// After an export or a canvas letting go: only when no editor is open.
    @discardableResult static func clearCachesIfIdle() -> Bool {
        guard openEditors.withLock({ $0 == 0 }) else { return false }
        shared.clearCaches()
        return true
    }
}

enum RedactionImageProcessor {
    // Blur and pixelate strength from the inspector's density, shared by the canvas,
    // the export and recordings. The canvas's own preview cache is per editor
    // (`AnnoRedactionPreviewCache`), so opening or closing one leaves the others' alone.

    nonisolated static func pixelBlockSize(for density: CGFloat) -> CGFloat {
        let normalized = min(max(density, 0), 1)
        return 4 + normalized * 36
    }

    nonisolated static func blurRadius(for density: CGFloat) -> CGFloat {
        let normalized = min(max(density, 0), 1)
        return 2 + normalized * 28
    }
}
