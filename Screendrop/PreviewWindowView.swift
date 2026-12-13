//
//  PreviewWindowView.swift
//  Screendrop
//
//  Created by Fayaz Ahmed Aralikatti on 26/04/26.
//
//  Floating screenshot preview stack.
//

import AppKit
import SwiftUI

let previewCardSize = CGSize(width: 165, height: 124)
let previewTrailingPadding: CGFloat = 28
let previewStackSpacing: CGFloat = 15
let previewStackEdgePadding: CGFloat = 32
let previewStackAnimation = Animation.smooth(duration: 0.3, extraBounce: 0)
let previewCardSlideOffset = previewCardSize.width + previewTrailingPadding + 48
/// How much of each older card shows above the one in front while the stack rests: four cards take the room of about
/// one and a half (Fable #2: they used to stand apart, 190 pt each, down a third of the screen).
let previewStackPeek: CGFloat = 20

/// Where card `index` sits above the front one (0 is the newest), and the stack's height: overlapped while it rests,
/// fanned out like before while the pointer is over it.
enum PreviewStackLayout {
    static func offset(of index: Int, fanned: Bool) -> CGFloat {
        CGFloat(index) * (fanned ? previewCardSize.height + previewStackSpacing : previewStackPeek)
    }

    static func height(count: Int, fanned: Bool) -> CGFloat {
        count == 0 ? 0 : previewCardSize.height + offset(of: count - 1, fanned: fanned)
    }
}

struct PreviewWindowView: View {
    private let onRequestClose: (() -> Void)?
    private let onAnnotate: ((URL) -> Void)?
    private let onEditVideo: ((URL) -> Void)?

    @State private var previewStack = ScreenshotPreviewStack.shared
    /// Send to Rex's waiting sends, whose cards stand above the screenshots.
    @State private var outbox = RexOutbox.shared
    @State private var outboxHeight: CGFloat = 0
    @State private var keyMonitor: Any?
    @State private var globalKeyMonitor: Any?
    @State private var scrollMonitor: Any?
    @State private var isOverlayTransitioning = false
    @State private var transitionResetTask: Task<Void, Never>?
    @State private var stackHeight: CGFloat = 500
    @State private var peekHeight: CGFloat = 64
    /// The pointer is over the stack, so it fans out and every card's hover actions can be reached.
    @State private var isFanned = false
    @State private var unfanTask: Task<Void, Never>?
    @AppStorage(ScreendropPreferences.previewPositionKey) private var previewPositionRaw = PreviewOverlayPosition.right.rawValue
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismissWindow

    private var previewPosition: PreviewOverlayPosition {
        PreviewOverlayPosition(rawValue: previewPositionRaw) ?? .right
    }

    private var stackAlignment: Alignment {
        previewPosition == .left ? .bottomLeading : .bottomTrailing
    }

    private var slideDirection: CGFloat {
        previewPosition == .left ? -1 : 1
    }

    private var stackIsHidden: Bool {
        previewStack.isCollapsed || previewStack.isExiting
    }

    private var peekIsVisible: Bool {
        // The overlay also stays for waiting sends, with no screenshots to peek at.
        previewStack.isCollapsed && !previewStack.isExiting && !previewStack.items.isEmpty
    }

    /// The waiting sends' cards stand on whatever of the screenshots shows: the stack, its peek tab, or nothing.
    private var outboxBottomInset: CGFloat {
        if previewStack.items.isEmpty || previewStack.isExiting { return previewStackEdgePadding }
        if previewStack.isCollapsed { return peekHeight + previewStackSpacing }
        return previewStackEdgePadding + stackHeight + previewStackSpacing
    }

    init(
        onRequestClose: (() -> Void)? = nil,
        onAnnotate: ((URL) -> Void)? = nil,
        onEditVideo: ((URL) -> Void)? = nil
    ) {
        self.onRequestClose = onRequestClose
        self.onAnnotate = onAnnotate
        self.onEditVideo = onEditVideo
    }
    
    var body: some View {
        GeometryReader { proxy in
            let visibleCapacity = visibleItemCapacity(for: proxy.size.height - outboxHeight)

            // Both the stack and the peek tab stay mounted; collapsing/expanding
            // just slides them vertically (the window clips them at the bottom
            // edge). Keeping them mounted means the cards don't re-run their
            // horizontal entrance slide on expand - the whole stack moves as one
            // along a single vertical axis, and the peek pill slides in as the
            // stack slides out.
            ZStack {
                stackContent
                    .frame(width: previewCardSize.width)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stackHeight = $0 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: stackAlignment)
                    .padding(.leading, previewPosition == .left ? previewTrailingPadding : 0)
                    .padding(.trailing, previewPosition == .right ? previewTrailingPadding : 0)
                    .padding(.bottom, previewStackEdgePadding)
                    .offset(y: stackIsHidden ? stackHiddenOffset : 0)

                peekTab
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { peekHeight = $0 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: stackAlignment)
                    .padding(.leading, previewPosition == .left ? peekHorizontalPadding : 0)
                    .padding(.trailing, previewPosition == .right ? peekHorizontalPadding : 0)
                    .offset(y: peekIsVisible ? 0 : peekHiddenOffset)

                // Not folded away for an editor, as the screenshots are: a send from the editor shows its card.
                // At most 60% of the screen's height, so the screenshots keep room under the cards.
                RexOutboxColumn(outbox: outbox, maxHeight: proxy.size.height * 0.6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { outboxHeight = $0 }
                    .reportsInteractiveRect(active: !outbox.sends.isEmpty)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: stackAlignment)
                    .padding(.leading, previewPosition == .left ? previewTrailingPadding : 0)
                    .padding(.trailing, previewPosition == .right ? previewTrailingPadding : 0)
                    .padding(.bottom, outboxBottomInset)
                    .animation(previewStackAnimation, value: outboxBottomInset)
            }
            // Only animate card add/remove while the stack is expanded. When
            // collapsed the stack is slid off-screen and its hidden offset is
            // derived from the (geometry-driven) stack height; animating an item
            // change there makes the offset animate against a stale height for a
            // frame, briefly peeking the stack above the bottom edge before it
            // slides back down. Removing items instantly in peek mode keeps the
            // dismissal fully behind the scenes.
            .animation(previewStack.isCollapsed ? nil : previewStackAnimation, value: previewStack.itemIDs)
            .animation(previewStackAnimation, value: previewStack.isCollapsed)
            .animation(previewStackAnimation, value: previewStack.isExiting)
            .onAppear {
                previewStack.setVisibleCapacity(visibleCapacity)
            }
            .onChange(of: previewStack.itemIDs) { _, _ in
                previewStack.dismissOverflowItems(visibleCapacity: visibleCapacity)

                // Removals and insertions reflow the remaining cards; a card
                // sliding under a stationary cursor fires hover mid-flight, so
                // suppress hover actions until the reflow settles - same
                // treatment as the collapse/expand transitions.
                if !previewStack.isCollapsed {
                    scheduleTransitionReset()
                }
            }
            .onChange(of: visibleCapacity) { _, capacity in
                previewStack.setVisibleCapacity(capacity)
            }
            .onChange(of: previewStack.isCollapsed) { _, _ in
                scheduleTransitionReset()
            }
            .onChange(of: previewStack.isExiting) { _, _ in
                scheduleTransitionReset()
            }
            .onPreferenceChange(InteractiveRectsKey.self) { rects in
                Task { @MainActor in
                    ScreenshotPreviewStack.shared.interactiveRects = rects
                }
            }
        }
        .onAppear {
            installKeyMonitors()
            installScrollMonitor()
        }
        .onDisappear(perform: tearDown)
        .onChange(of: previewStack.items.count) { _, count in
            if count == 0 { requestCloseIfEmpty() }
        }
        .onChange(of: outbox.sends.isEmpty) { _, empty in
            if empty { requestCloseIfEmpty() }
        }
    }

    private func requestCloseIfEmpty() {
        guard previewStack.items.isEmpty, outbox.sends.isEmpty else { return }
        if let onRequestClose {
            onRequestClose()
        } else {
            dismissWindow()
        }
    }

    private var stackContent: some View {
        // Newest in front at the bottom; older cards show a strip above it, and fan out under the pointer.
        let count = previewStack.items.count
        return ZStack(alignment: .bottom) {
            ForEach(Array(previewStack.items.enumerated()), id: \.element.id) { index, item in
                PreviewCardView(
                    item: item,
                    isHidden: previewStack.draggingItemID == item.id,
                    isDismissing: previewStack.dismissingItemIDs.contains(item.id),
                    isCompressing: previewStack.compressingItemIDs.contains(item.id),
                    isPreparing: previewStack.preparingItemIDs.contains(item.id),
                    compressionResult: previewStack.compressionResultBadges[item.id],
                    optimizedNote: previewStack.optimizedNotes[item.id],
                    slideDirection: slideDirection,
                    suppressHoverActions: isOverlayTransitioning,
                    onHoverChanged: { isHovered in
                        previewStack.setHovered(item.id, isHovered: isHovered)
                    },
                    onClose: {
                        previewStack.dismiss(id: item.id)
                    },
                    onDelete: {
                        previewStack.deleteScreenshot(id: item.id)
                    },
                    onCopy: {
                        // Shift-click copies the capture as it is, as ⇧⌘C does elsewhere: the card takes no key commands of its own.
                        previewStack.copyToClipboard(id: item.id, original: NSEvent.modifierFlags.contains(.shift))
                    },
                    onSave: {
                        previewStack.save(id: item.id)
                    },
                    onAnnotate: {
                        guard item.kind == .image else { return }
                        previewStack.markEngaged(id: item.id, forEditor: true)
                        QuickLookPreviewPresenter.dismiss()
                        if let onAnnotate {
                            onAnnotate(item.url)
                        } else {
                            openWindow(id: "ANNOTATION_EDITOR", value: item.url)
                        }
                    },
                    onEditVideo: {
                        guard item.kind == .video else { return }
                        previewStack.markEngaged(id: item.id, forEditor: true)
                        QuickLookPreviewPresenter.dismiss()
                        if let onEditVideo {
                            onEditVideo(item.url)
                        } else {
                            openWindow(
                                id: "VIDEO_EDITOR",
                                value: ScreenshotHistoryStore.shared.editorURL(for: item.url)
                            )
                        }
                    },
                    onUpload: {
                        // This overlay card can auto-dismiss, so it isn't a
                        // good popover anchor - use the remembered default
                        // instead of prompting per upload.
                        if item.kind == .video { previewStack.markEngaged(id: item.id) }
                        Task {
                            do {
                                let result = try await CloudUploader.shared.upload(
                                    itemID: item.id,
                                    fileURL: item.url,
                                    socialEnabled: CloudUploadPreferences.lastSocialEnabled,
                                    expiresAt: CloudUploadPreferences.defaultExpiry.date()
                                )
                                CloudShareLinks.copy([result.url])
                                ScreenshotHistoryStore.shared.setCloudURL(for: item.url, cloudURL: result.url)
                                if item.kind == .video { previewStack.dismiss(id: item.id) }
                            } catch {
                                print("Cloud upload failed: \(error)")
                            }
                        }
                    },
                    onPin: {
                        guard item.kind == .image else { return }
                        QuickLookPreviewPresenter.dismiss()
                        PinnedScreenshotPresenter.shared.pin(url: item.url)
                        previewStack.dismiss(id: item.id)
                    },
                    onView: {
                        previewStack.markEngaged(id: item.id)
                        QuickLookPreviewPresenter.show(url: item.url, collapsingPreviewStack: true)
                    },
                    onCompress: {
                        previewStack.compress(id: item.id)
                    },
                    onCopyText: {
                        previewStack.copyText(id: item.id)
                    },
                    onCopyOriginal: {
                        previewStack.copyToClipboard(id: item.id, original: true)
                    },
                    onDragBegan: {
                        previewStack.beginDrag(id: item.id)
                    },
                    onDragEnded: {
                        withAnimation(previewStackAnimation) {
                            previewStack.finishDrag(id: item.id)
                        }
                    }
                )
                .offset(y: -PreviewStackLayout.offset(of: index, fanned: isFanned))
                .zIndex(Double(count - index))
            }
        }
        .frame(height: PreviewStackLayout.height(count: count, fanned: isFanned), alignment: .bottom)
        .animation(previewStackAnimation, value: isFanned)
        .onHover { inside in
            unfanTask?.cancel()
            previewStack.setStackHovered(inside)
            if inside {
                isFanned = true
            } else {
                // A moment's grace, so crossing the edge on the way to a card doesn't fold the stack under the pointer.
                unfanTask = Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    isFanned = false
                }
            }
        }
        // A stack that goes away under the pointer never reports it leaving; the next stack's cards mustn't stay held.
        .onDisappear { previewStack.setStackHovered(false) }
        // Report the whole column as one interactive region (rather than each
        // card) so the passthrough hosting view treats the inter-card gaps and
        // edges as interactive too - otherwise the cursor flickers in and out of
        // the hit area while moving across the stack and hover feels glitchy.
        // Only while expanded, so the off-screen stack doesn't capture clicks.
        .reportsInteractiveRect(active: !previewStack.isCollapsed && !previewStack.isExiting)
    }

    private var peekTab: some View {
        PreviewPeekTab(
            title: peekTitle,
            onExpand: {
                withAnimation(previewStackAnimation) {
                    previewStack.expand()
                }
            },
            onDismissAll: {
                previewStack.dismissAll()
            }
        )
        // Report the pill's own frame (not the full panel) as interactive, and
        // only while collapsed, so the rest of the screen stays click-through.
        .reportsInteractiveRect(active: previewStack.isCollapsed && !previewStack.isExiting)
    }

    /// "1 Screenshot" / "3 Screenshots" - or "Captures" when the stack also
    /// holds recordings, so the label stays accurate.
    private var peekTitle: String {
        let count = previewStack.items.count
        let hasVideo = previewStack.items.contains { $0.kind == .video }
        let noun = hasVideo ? "Capture" : "Screenshot"
        return count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    /// The peek tab matches the card width, so it uses the same edge inset as
    /// the cards to line up on the same x-position.
    private var peekHorizontalPadding: CGFloat {
        previewTrailingPadding
    }

    /// Distance to slide the stack straight down so it clears the bottom edge
    /// (and is clipped by the window) when collapsed.
    private var stackHiddenOffset: CGFloat {
        stackHeight + previewStackEdgePadding + 24
    }

    /// Distance to slide the peek pill down below the bottom edge when expanded.
    private var peekHiddenOffset: CGFloat {
        peekHeight + 24
    }

    private func visibleItemCapacity(for height: CGFloat) -> Int {
        guard height > 0 else { return Int.max }

        // As many as fit fanned out, so a stack that fans under the pointer stays on screen.
        let availableHeight = max(0, height - (previewStackEdgePadding * 2))
        let itemStride = previewCardSize.height + previewStackSpacing
        let capacity = Int((availableHeight + previewStackSpacing) / itemStride)
        return max(1, capacity)
    }
    
    // MARK: - Keyboard
    
    private func installKeyMonitors() {
        guard keyMonitor == nil, globalKeyMonitor == nil else { return }
        
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if handlePreviewKey(event) {
                return nil
            }
            
            return event
        }
        
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            if previewStack.hoveredItemID != nil || QuickLookPreviewPresenter.isShown {
                _ = handlePreviewKey(event)
            }
        }
    }

    /// Scrolling/swiping while hovering the stack drives two gestures: a
    /// downward swipe tucks the stack into the peek tab, and an outward
    /// horizontal swipe dismisses the hovered card.
    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }

        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            handleScroll(event)
            return event
        }
    }

    private func handleScroll(_ event: NSEvent) {
        guard !previewStack.isCollapsed, !previewStack.isExiting, let hoveredID = previewStack.hoveredItemID else { return }

        let horizontal = event.scrollingDeltaX
        let vertical = event.scrollingDeltaY

        // A predominantly horizontal swipe toward the docked edge (the same
        // direction the card exits in) flicks that card away. `slideDirection`
        // is +1 when docked right and -1 when docked left, so multiplying by it
        // normalises "outward" to a positive value for either side.
        if abs(horizontal) > abs(vertical) {
            if horizontal * slideDirection > 8 {
                withAnimation(previewStackAnimation) {
                    previewStack.dismiss(id: hoveredID)
                }
            }
            return
        }

        // A downward swipe (positive deltaY with natural scrolling) collapses
        // the stack into the peek tab. Threshold avoids accidental triggers.
        if vertical > 6 {
            withAnimation(previewStackAnimation) {
                previewStack.collapse()
            }
        }
    }

    private func tearDown() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
        }

        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
        }

        keyMonitor = nil
        globalKeyMonitor = nil
        scrollMonitor = nil
        QuickLookPreviewPresenter.dismiss()
    }

    private func scheduleTransitionReset() {
        isOverlayTransitioning = true
        transitionResetTask?.cancel()
        transitionResetTask = Task {
            try? await Task.sleep(for: .milliseconds(340))
            guard !Task.isCancelled else { return }
            // Fade hover actions back in rather than popping them, so a card
            // that settled under the cursor eases into its hovered state.
            withAnimation(.easeOut(duration: 0.18)) {
                isOverlayTransitioning = false
            }
        }
    }
    
    private func handlePreviewKey(_ event: NSEvent) -> Bool {
        guard !previewStack.isExiting else { return false }

        if event.keyCode == 53, QuickLookPreviewPresenter.isShown {
            QuickLookPreviewPresenter.dismiss()
            return true
        }
        
        if event.keyCode == 49, let hoveredItem = previewStack.hoveredItem {
            previewStack.markEngaged(id: hoveredItem.id)
            QuickLookPreviewPresenter.show(url: hoveredItem.url, collapsingPreviewStack: true)
            return true
        }
        
        return false
    }
}
