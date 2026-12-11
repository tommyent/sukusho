//
//  CaptureTextFeedbackPresenter.swift
//  Screendrop
//
//  Capture Text is the one capture action that leaves nothing behind - no
//  file, no history entry, no preview card - so the capture sound was its
//  only signal that anything happened, and users with sounds turned off got
//  no feedback at all. This is the missing surface: a brief centered toast
//  that confirms what landed on the clipboard, or says nothing was found.
//

import AppKit
import SwiftUI

@MainActor
final class CaptureTextFeedbackPresenter {
    static let shared = CaptureTextFeedbackPresenter()

    private static let panelSize = NSSize(width: 300, height: 52)
    private static let actionablePanelSize = NSSize(width: 356, height: 52)
    /// Clears the bottom edge by more than the toast is tall, so it reads as
    /// floating over the work rather than stuck to the screen edge.
    private static let bottomInset: CGFloat = 96
    private static let visibleDuration: Duration = .seconds(2.5)
    private static let actionableVisibleDuration: Duration = .seconds(4.5)
    private static let fadeOutDuration: TimeInterval = 0.2

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    private init() {}

    func showReading(detail: String = "Recognizing the selected area.", displayID: CGDirectDisplayID?) {
        present(
            symbol: "text.viewfinder", title: "Reading text…",
            detail: detail, displayID: displayID,
            isReading: true
        )
    }

    /// Confirms the copy, previewing the text itself so the user can tell at a
    /// glance that the right region was read.
    func showCopied(text: String, displayID: CGDirectDisplayID?) {
        // What was copied, by its first words, so it's clear it worked and what's on the clipboard.
        let words = CaptureTextParagraphs.wordCount(of: text)
        present(
            symbol: "text.viewfinder",
            title: words == 1 ? "Copied 1 word" : "Copied \(words) words",
            detail: CaptureTextParagraphs.firstWords(of: text),
            displayID: displayID
        )
    }

    /// Confirms a copied QR code, previewing the decoded payload and offering an
    /// optional one-click Open button when the payload is an http/https link.
    func showCopiedQRCode(payload: String, count: Int, openURL: URL?, displayID: CGDirectDisplayID?) {
        let singleLine = payload
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let action: ToastAction? = openURL.map { url in
            ToastAction(title: "Open") { [weak self] in
                self?.dismissTask?.cancel()
                self?.dismiss()
                NSWorkspace.shared.open(url)
            }
        }
        present(
            symbol: "qrcode.viewfinder",
            title: count == 1 ? "Copied QR code" : "Copied \(count) QR codes",
            detail: singleLine.isEmpty ? payload : singleLine,
            displayID: displayID,
            action: action
        )
    }

    /// The same toast for another action that leaves nothing on screen, such as a Copy
    /// that closes the card or editor it came from.
    func showDone(_ title: String, detail: String, symbol: String = "checkmark.circle", displayID: CGDirectDisplayID?) {
        present(symbol: symbol, title: title, detail: detail, displayID: displayID)
    }

    /// Non-activating failure toast for automatic actions (auto-save, auto-copy,
    /// export update); presenting replaces any prior toast so repeated failures coalesce.
    func showFailed(_ title: String, detail: String, displayID: CGDirectDisplayID?) {
        present(symbol: "exclamationmark.triangle", title: title, detail: detail, displayID: displayID)
    }

    /// A spinner until the next toast replaces it, or `dismissWorking`, for work with no window of its own.
    func showWorking(_ title: String, detail: String, displayID: CGDirectDisplayID?) {
        present(symbol: "", title: title, detail: detail, displayID: displayID, isReading: true)
        AccessibilityNotification.Announcement(title).post()
    }

    func dismissWorking() {
        dismissTask?.cancel()
        dismiss()
    }

    func copyText(from url: URL) {
        let displayID = ActiveDisplayResolver.activeDisplayID(preferPointer: true)
        // Text recognition's first run can take many seconds.
        showReading(detail: "Recognizing the screenshot.", displayID: displayID)
        Task {
            guard let recognized = await ImageTextRecognizer.recognizeTextOrQR(at: url) else {
                showRecognitionFailed(displayID: displayID)
                return
            }
            switch recognized {
            case .qrCodes(let codes):
                let payload = CapturedDocumentText.qrPayloadText(codes)
                let openURL = codes.count == 1 ? CapturedDocumentText.safeWebURL(from: payload) : nil
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(payload, forType: .string)
                showCopiedQRCode(payload: payload, count: codes.count, openURL: openURL, displayID: displayID)
            case .text(let text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    showNoTextFound(displayID: displayID)
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                showCopied(text: text, displayID: displayID)
            }
        }
    }

    func showRecognitionFailed(displayID: CGDirectDisplayID?) {
        present(symbol: "exclamationmark.triangle", title: "Text recognition failed",
                detail: "Try again in a moment.", displayID: displayID)
    }

    /// The capture succeeded but Vision found nothing. Not a failure worth an
    /// `NSAlert` - the user just picked an empty region and will try again.
    func showNoTextFound(displayID: CGDirectDisplayID?) {
        present(
            symbol: "text.viewfinder",
            title: "No text found",
            detail: "Nothing was recognized in that area.",
            displayID: displayID
        )
    }

    private struct ToastAction {
        let title: String
        let perform: @MainActor () -> Void
    }

    private func present(
        symbol: String,
        title: String,
        detail: String,
        displayID: CGDirectDisplayID?,
        isReading: Bool = false,
        action: ToastAction? = nil
    ) {
        dismissTask?.cancel()
        dismiss()

        let size = action == nil ? Self.panelSize : Self.actionablePanelSize
        let hostingView = NSHostingView(
            rootView: CaptureTextFeedbackView(
                symbol: symbol,
                title: title,
                detail: detail,
                size: size,
                isReading: isReading,
                actionTitle: action?.title,
                onAction: action?.perform
            )
        )
        // The panel is framed by hand below, so the hosting view must not try
        // to resize the window to its own intrinsic content size.
        hostingView.sizingOptions = []

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = action == nil
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.contentView = hostingView
        panel.setFrame(
            NSRect(origin: origin(size: size, displayID: displayID), size: size),
            display: true
        )
        panel.alphaValue = 0
        panel.orderFrontRegardless()

        // A back-to-back capture should not photograph the previous toast.
        PreviewWindowCaptureExclusion.shared.register(window: panel)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            panel.animator().alphaValue = 1
        }

        self.panel = panel
        // The panel never takes focus, so VoiceOver wouldn't read it otherwise.
        if !isReading { AccessibilityNotification.Announcement(title).post() }
        let duration: Duration = if isReading {
            .seconds(60)
        } else if action != nil {
            Self.actionableVisibleDuration
        } else {
            Self.visibleDuration
        }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            await self?.fadeOutAndDismiss()
        }
    }

    /// Awaits the fade rather than tearing down in an animation completion
    /// handler, which would run outside this type's MainActor isolation.
    private func fadeOutAndDismiss() async {
        guard let panel else { return }

        await NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeOutDuration
            panel.animator().alphaValue = 0
        }

        // A newer toast may have replaced this one mid-fade, in which case it
        // has already ordered this panel out.
        guard self.panel === panel else { return }
        dismiss()
    }

    private func dismiss() {
        panel?.orderOut(nil)
        panel = nil
    }

    private func origin(size: NSSize, displayID: CGDirectDisplayID?) -> CGPoint {
        let screen = screen(for: displayID) ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return .zero }
        return CGPoint(
            x: frame.midX - size.width / 2,
            y: frame.minY + Self.bottomInset
        )
    }

    private func screen(for displayID: CGDirectDisplayID?) -> NSScreen? {
        guard let displayID else { return nil }
        return NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }
    }
}

private struct CaptureTextFeedbackView: View {
    let symbol: String
    let title: String
    let detail: String
    let size: NSSize
    let isReading: Bool
    let actionTitle: String?
    let onAction: (@MainActor () -> Void)?
    @State private var isHoveringAction = false

    var body: some View {
        HStack(spacing: 10) {
            if isReading {
                ProgressView().controlSize(.small).tint(.white)
                    .accessibilityLabel(title)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 0)

            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(.white.opacity(isHoveringAction ? 0.28 : 0.18))
                        )
                }
                .buttonStyle(BarButtonStyle())
                .onHover { isHoveringAction = $0 }
            }
        }
        .padding(.horizontal, 14)
        .frame(width: size.width, height: size.height)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.black.opacity(0.55))
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.ultraThinMaterial)
                )
        }
    }
}
