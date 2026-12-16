import AppKit
import CoreGraphics
import Foundation
import os
import QuartzCore
import Testing

@Suite
struct RecordingAreaHighlightLayerTests {
    @Test @MainActor
    func highlightViewUsesZeroBackingStoreSublayersAndExactGeometry() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let highlight = CGRect(x: 200, y: 150, width: 600, height: 400)
        let view = RecordingAreaHighlightView(frame: bounds, highlightRect: highlight)
        view.layoutSubtreeIfNeeded()

        #expect(view.wantsUpdateLayer)
        let rootLayer = try #require(view.layer)
        // Root layer must never allocate a display-sized CABackingStore / CA Whippet Drawable.
        #expect(rootLayer.contents == nil)

        let dimLayers = view.overlayLayers.dimLayers
        #expect(dimLayers.count == 4)
        for layer in dimLayers {
            #expect(layer.superlayer === rootLayer)
            #expect(!layer.isHidden)
            #expect(layer.contents == nil)
            #expect(layer.backgroundColor != nil)
        }

        // Exact 4 non-overlapping dim strips covering bounds \ highlightRect.
        let frames = dimLayers.map(\.frame)
        #expect(frames == [
            CGRect(x: 0, y: 0, width: 1920, height: 150),
            CGRect(x: 0, y: 550, width: 1920, height: 530),
            CGRect(x: 0, y: 150, width: 200, height: 400),
            CGRect(x: 800, y: 150, width: 1120, height: 400),
        ])
        for i in 0..<frames.count {
            #expect(!frames[i].intersects(highlight))
            for j in (i + 1)..<frames.count {
                #expect(!frames[i].intersects(frames[j]))
            }
        }
        let dimArea = frames.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
        #expect(dimArea == bounds.width * bounds.height - highlight.width * highlight.height)

        // Hollow border layer: 2 pt inward border spanning -3..-1 pt outside highlightRect (1 pt gap).
        let border = view.overlayLayers.borderLayer
        #expect(border.superlayer === rootLayer)
        #expect(!border.isHidden)
        #expect(border.contents == nil)
        #expect(border.backgroundColor == nil)
        #expect(border.borderWidth == 2)
        #expect(border.borderColor != nil)
        #expect(border.frame == highlight.insetBy(dx: -3, dy: -3))

        view.teardown()
        for layer in dimLayers {
            #expect(layer.superlayer == nil)
        }
        #expect(border.superlayer == nil)
        #expect(rootLayer.contents == nil)
    }

    @Test
    func overlayLayoutHandlesNilEdgeTouchingAndSelectionBorders() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)

        let fullDim = RecordingAreaOverlayLayout.dimRects(in: bounds, around: nil)
        #expect(fullDim == [bounds, .zero, .zero, .zero])

        let cornerHole = CGRect(x: 0, y: 0, width: 300, height: 200)
        let cornerDim = RecordingAreaOverlayLayout.dimRects(in: bounds, around: cornerHole)
        #expect(cornerDim[0].isEmpty) // bottom strip
        #expect(cornerDim[1] == CGRect(x: 0, y: 200, width: 1000, height: 600)) // top strip
        #expect(cornerDim[2].isEmpty) // left strip
        #expect(cornerDim[3] == CGRect(x: 300, y: 0, width: 700, height: 200)) // right strip

        let sel = CGRect(x: 100, y: 120, width: 400, height: 260)
        #expect(RecordingAreaOverlayLayout.selectionBorderFrame(for: sel) == sel.insetBy(dx: -1, dy: -1))
        #expect(RecordingAreaOverlayLayout.selectionBorderCornerRadius(isScreenshot: true) == 0)
        #expect(RecordingAreaOverlayLayout.selectionBorderCornerRadius(isScreenshot: false) == 5)

        let guides = AreaPickerGuides(x: 250, y: 310)
        let guideFrames = RecordingAreaOverlayLayout.guideFrames(for: guides, in: bounds)
        #expect(guideFrames == [
            CGRect(x: 249, y: 0, width: 2, height: 800),
            CGRect(x: 0, y: 309, width: 1000, height: 2),
            CGRect(x: 249.5, y: 0, width: 1, height: 800),
            CGRect(x: 0, y: 309.5, width: 1000, height: 1),
        ])
    }
}

@Suite
struct ClipboardPopupAndSectionsCacheTests {
    private func textEntry(_ id: String, _ text: String, copiedAt: Date, pinnedAt: Date? = nil) -> ClipboardEntry {
        ClipboardEntry(
            id: id,
            kind: .text,
            text: text,
            title: nil,
            imageURL: nil,
            libraryPath: nil,
            byteSize: text.utf8.count,
            pixelWidth: 0,
            pixelHeight: 0,
            sourceBundleID: "com.apple.Safari",
            isRemote: false,
            firstCopiedAt: copiedAt,
            lastCopiedAt: copiedAt,
            timesCopied: 1,
            pinnedAt: pinnedAt
        )
    }

    @Test
    func presentationGateHidesBackdropAndPixelContentWhenNotPresented() {
        let closed = ClipboardPopupPresentationGate(isPresented: false)
        #expect(!closed.showsBackdrop)
        #expect(!closed.showsContent)
        #expect(!closed.showsClipboardContent(activeModeIsClipboard: true))
        #expect(!closed.showsLauncherContent(activeModeIsApps: true))

        let open = ClipboardPopupPresentationGate(isPresented: true)
        #expect(open.showsBackdrop)
        #expect(open.showsContent)
        #expect(open.showsClipboardContent(activeModeIsClipboard: true))
        #expect(!open.showsClipboardContent(activeModeIsClipboard: false))
        #expect(open.showsLauncherContent(activeModeIsApps: true))
        #expect(!open.showsLauncherContent(activeModeIsApps: false))
    }

    @Test
    func sectionsCacheHitsWhenUnchangedAndInvalidatesOnEveryDependency() {
        var cache = ClipboardSectionsCache()
        let day1 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let day2 = day1.addingTimeInterval(86_400)
        let entries1 = [textEntry("1", "alpha notes", copiedAt: day1)]
        let entries2 = [
            textEntry("2", "beta release", copiedAt: day1.addingTimeInterval(60)),
            textEntry("1", "alpha notes", copiedAt: day1),
        ]

        var computeCount = 0
        func query(
            entries: [ClipboardEntry] = entries1,
            contentRevision: Int = 1,
            savedRevision: Int = 1,
            readsText: Bool = true,
            dayStart: Date = day1,
            filter: ClipboardFilter = .all,
            query: String = ""
        ) -> [ClipboardList.Section] {
            let gen = ClipboardSectionsCache.Generation(
                contentRevision: contentRevision,
                savedCapturesRevision: savedRevision,
                readsText: readsText,
                dayStart: dayStart
            )
            let key = ClipboardSectionsCache.QueryKey(
                filter: filter,
                query: query,
                includesSnippets: !query.isEmpty,
                includesSaved: query.isEmpty,
                isPopup: true
            )
            return cache.sections(generation: gen, key: key) {
                computeCount += 1
                return ClipboardList.popupSections(
                    entries,
                    filter: filter,
                    query: CaptureLibraryQuery(query),
                    readsText: readsText
                )
            }
        }

        let first = query()
        #expect(computeCount == 1)
        let second = query()
        #expect(computeCount == 1)
        #expect(second == first)

        // Different query misses once, and switching back to empty query still hits.
        let filtered = query(query: "alpha")
        #expect(computeCount == 2)
        #expect(filtered.flatMap(\.entries).map(\.id) == ["1"])
        let backToAll = query()
        #expect(computeCount == 2)
        #expect(backToAll == first)
        #expect(cache.cachedQueryCount == 2)

        // Different filter misses once.
        _ = query(filter: .images)
        #expect(computeCount == 3)

        // Content revision bump invalidates and clears previous generation's entries.
        let updated = query(entries: entries2, contentRevision: 2)
        #expect(computeCount == 4)
        #expect(cache.cachedQueryCount == 1)
        #expect(updated.flatMap(\.entries).map(\.id) == ["2", "1"])

        // Saved captures revision bump invalidates.
        _ = query(entries: entries2, contentRevision: 2, savedRevision: 2)
        #expect(computeCount == 5)

        // Text-reading toggle invalidates.
        _ = query(entries: entries2, contentRevision: 2, savedRevision: 2, readsText: false)
        #expect(computeCount == 6)

        // Midnight rollover (dayStart change) invalidates.
        _ = query(entries: entries2, contentRevision: 2, savedRevision: 2, readsText: false, dayStart: day2)
        #expect(computeCount == 7)
    }
}

@Suite
struct CaptureIntelligenceCacheTests {
    @Test
    func warmCacheServesRepeatedReadsWithoutReprobing() {
        let probeCount = OSAllocatedUnfairLock(initialState: 0)
        let pending = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)

        let cache = CaptureIntelligence.ModelAvailabilityCache(
            ttl: .seconds(60),
            probe: {
                probeCount.withLock { $0 += 1 }
                return true
            },
            now: { clock.withLock { $0 } },
            scheduleRefresh: { work in pending.withLock { $0.append(work) } }
        )

        cache.warm()
        // While warm is in flight, reads return immediately without blocking or re-probing.
        #expect(cache.isAvailable == false)
        #expect(probeCount.withLock { $0 } == 0)
        #expect(pending.withLock { $0.count } == 1)

        // Run the scheduled background warm.
        let work = pending.withLock { $0.removeFirst() }
        work()
        #expect(probeCount.withLock { $0 } == 1)

        // Repeated reads inside TTL hit cache with zero additional probes.
        for _ in 0..<10 {
            #expect(cache.isAvailable == true)
        }
        #expect(probeCount.withLock { $0 } == 1)
    }

    @Test
    func staleReadReturnsImmediatelyWithoutBlockingAndCoalescesBackgroundRefresh() async {
        let probeCount = OSAllocatedUnfairLock(initialState: 0)
        let nextResult = OSAllocatedUnfairLock(initialState: true)
        let gate = DispatchSemaphore(value: 0)
        let blockNextProbe = OSAllocatedUnfairLock(initialState: false)
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let refreshStarted = DispatchSemaphore(value: 0)
        let refreshFinished = DispatchSemaphore(value: 0)

        let cache = CaptureIntelligence.ModelAvailabilityCache(
            ttl: .seconds(30),
            probe: {
                probeCount.withLock { $0 += 1 }
                if blockNextProbe.withLock({ $0 }) {
                    refreshStarted.signal()
                    gate.wait()
                }
                return nextResult.withLock { $0 }
            },
            now: { clock.withLock { $0 } },
            scheduleRefresh: { work in
                Task.detached(priority: .utility) {
                    work()
                    refreshFinished.signal()
                }
            }
        )

        // Initial cold seed populates cache with `true` once.
        #expect(cache.isAvailable == true)
        #expect(probeCount.withLock { $0 } == 1)
        #expect(cache.isAvailable == true)
        #expect(probeCount.withLock { $0 } == 1)

        // Advance clock past TTL and make the next probe block until `gate` is released.
        nextResult.withLock { $0 = false }
        blockNextProbe.withLock { $0 = true }
        clock.withLock { $0 = $0.advanced(by: .seconds(60)) }

        // Multiple stale reads must return the previous cached value immediately (never waiting on `gate`)
        // and coalesce into a single background refresh.
        for _ in 0..<5 {
            #expect(cache.isAvailable == true)
        }
        #expect(refreshStarted.wait(timeout: .now() + 2) == .success)
        #expect(probeCount.withLock { $0 } == 2)

        // Unblock background refresh and verify subsequent read observes the new value.
        gate.signal()
        #expect(refreshFinished.wait(timeout: .now() + 2) == .success)
        #expect(cache.isAvailable == false)
        #expect(probeCount.withLock { $0 } == 2)
    }
}
