import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import os

/// Asks Apple's on-device model for a short title, a category and a few
/// keywords for one capture whose text has been read. It runs on this Mac;
/// nothing it's given or writes leaves it. Adapted from upstream Screendrop's
/// CaptureLibraryAnalyzer (CC0).
nonisolated enum CaptureIntelligence {
    enum Outcome: Sendable {
        case insight(CaptureInsight)
        /// Busy, rate limited or still downloading: asked again later.
        case later
    }

    /// Lock-guarded cache for `SystemLanguageModel.default.availability` so repeated main-thread
    /// reads (⌃⌘V popup opens, Library refreshes) return in O(1) without synchronous IPC.
    /// Once seeded or warmed, stale reads return the cached value immediately and coalesce a single
    /// off-main refresh; reads while an async `warm()` is in flight also return without blocking.
    final class ModelAvailabilityCache: Sendable {
        private struct State {
            var value: Bool?
            var refreshedAt: ContinuousClock.Instant?
            var refreshInFlight = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let ttl: Duration
        private let probe: @Sendable () -> Bool
        private let now: @Sendable () -> ContinuousClock.Instant
        private let scheduleRefresh: @Sendable (@escaping @Sendable () -> Void) -> Void

        init(
            ttl: Duration = .seconds(60),
            probe: @escaping @Sendable () -> Bool = { SystemLanguageModel.default.availability == .available },
            now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
            scheduleRefresh: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { work in
                Task.detached(priority: .utility) { work() }
            }
        ) {
            self.ttl = ttl
            self.probe = probe
            self.now = now
            self.scheduleRefresh = scheduleRefresh
        }

        /// Starts a background refresh if unseeded or stale and no refresh is already running.
        func warm() {
            let current = now()
            let shouldRefresh = state.withLock { state -> Bool in
                if state.refreshInFlight { return false }
                if let refreshedAt = state.refreshedAt, state.value != nil, refreshedAt.duration(to: current) < ttl {
                    return false
                }
                state.refreshInFlight = true
                return true
            }
            if shouldRefresh {
                launchRefresh()
            }
        }

        /// Returns the cached availability synchronously.
        /// - If warm and fresh: returns cached value with zero IPC.
        /// - If warm and stale: returns cached value immediately and triggers a coalesced background refresh.
        /// - If cold while `warm()` is in flight: returns `false` without blocking.
        /// - If cold and never warmed: probes once to seed accurately (preserving launch/harness first-check truth),
        ///   then every subsequent read is non-blocking.
        var isAvailable: Bool {
            let current = now()
            enum Action {
                case hit(Bool)
                case stale(Bool)
                case warming
                case coldSeed
            }
            let action = state.withLock { state -> Action in
                if let value = state.value {
                    if let refreshedAt = state.refreshedAt, refreshedAt.duration(to: current) < ttl {
                        return .hit(value)
                    }
                    if !state.refreshInFlight {
                        state.refreshInFlight = true
                        return .stale(value)
                    }
                    return .hit(value)
                }
                if state.refreshInFlight {
                    return .warming
                }
                state.refreshInFlight = true
                return .coldSeed
            }
            switch action {
            case .hit(let value):
                return value
            case .stale(let value):
                launchRefresh()
                return value
            case .warming:
                return false
            case .coldSeed:
                let probed = probe()
                let completed = now()
                state.withLock { state in
                    state.value = probed
                    state.refreshedAt = completed
                    state.refreshInFlight = false
                }
                return probed
            }
        }

        private func launchRefresh() {
            let probe = self.probe
            let now = self.now
            scheduleRefresh { [weak self] in
                let probed = probe()
                let completed = now()
                self?.state.withLock { state in
                    state.value = probed
                    state.refreshedAt = completed
                    state.refreshInFlight = false
                }
            }
        }
    }

    private static let availabilityCache = ModelAvailabilityCache()

    static func warmModelAvailability() {
        availabilityCache.warm()
    }

    static var isModelAvailable: Bool {
        availabilityCache.isAvailable
    }

    private static let textLimit = 1800
    private static let transcriptLimit = 600
    private static let instructions = """
        You name screenshots and screen recordings in a person's capture library so they can find them later. \
        You are given the app a capture came from, its window title and the text recognized in it, and sometimes the image. \
        A title says what a capture is about, the way a person would name the file, not just the heading on screen. \
        Describe only what the details support; never invent names, numbers or products.
        """

    @Generable
    struct Answer {
        @Guide(description: "What the capture is about in two to six words: its subject and the specific name it belongs to (a product, company, site, project, place or person) from the text, the window title or the app. A heading alone isn't enough when it's one word or generic; add what it belongs to. In the form of 'Wedding venue shortlist', 'Kyoto ryokan reservation' or 'Postgres replication lag alert'. Never just the window title, never one word. Sentence case, no quotes or trailing period.")
        var title: String
        @Guide(description: "The one category that best describes what the capture shows.")
        var category: Category
        @Guide(description: "Tags someone would file this capture under, most specific first: the products, companies, apps or websites, places and projects it is about, and people's names when they are the subject, spelled as written, names in the window title included. Add a general topic word only when nothing specific fits. Never dates, times or amounts, the whole window title, or the app it was taken in. One or two words each, lowercase unless a proper name.", .maximumCount(5))
        var keywords: [String]
    }

    @Generable
    enum Category {
        case code, design, website, document, chat, email, data, error, receipt, social, media, settings, other
    }

    static func describe(paragraphs: [String], transcript: String?, source: CaptureSource?, isVideo: Bool,
                         imageURL: URL?, maxImageSize: Int = 1280) async -> Outcome {
        if VisionWorker.shouldUseSubprocess {
            if case .described(let insight, let retryLater) = await VisionWorkerClient.background.send(
                .describe(
                    paragraphs: paragraphs,
                    transcript: transcript,
                    source: source,
                    isVideo: isVideo,
                    imagePath: imageURL?.path,
                    maxImageSize: maxImageSize
                )
            ) {
                if retryLater { return .later }
                if let insight { return .insight(insight) }
            }
            return .later
        }
        let image: CGImage? = imageURL.flatMap { url in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxImageSize,
            ] as CFDictionary)
        }
        return await describeInProcess(paragraphs: paragraphs, transcript: transcript, source: source, isVideo: isVideo, image: image)
    }

    static func describe(paragraphs: [String], transcript: String?, source: CaptureSource?, isVideo: Bool,
                         image: CGImage?) async -> Outcome {
        if VisionWorker.shouldUseSubprocess {
            let tempURL = image.flatMap(VisionWorker.writeTemporaryPNG)
            defer { if let tempURL { try? FileManager.default.removeItem(at: tempURL) } }
            return await describe(paragraphs: paragraphs, transcript: transcript, source: source, isVideo: isVideo,
                                  imageURL: tempURL, maxImageSize: 1280)
        }
        return await describeInProcess(paragraphs: paragraphs, transcript: transcript, source: source, isVideo: isVideo, image: image)
    }

    static func describeInProcess(paragraphs: [String], transcript: String?, source: CaptureSource?, isVideo: Bool,
                                  image: CGImage?) async -> Outcome {
        let prompt = prompt(paragraphs: paragraphs, transcript: transcript, source: source, isVideo: isVideo)
        let seen = canSee ? image : nil
        let lines = paragraphs + [source?.windowTitle, transcript].compactMap { $0 }
        do {
            return .insight(insight(from: try await respond(prompt, image: seen), lines: lines, source: source))
        } catch where seen != nil && isContextOverflow(error) {
            // An image can overflow the context window; the text alone may fit.
            do { return .insight(insight(from: try await respond(prompt, image: nil), lines: lines, source: source)) } catch { return outcome(for: error) }
        } catch {
            return outcome(for: error)
        }
    }

    /// Whether the model takes the image too: macOS 27's model can see, 26's reads the text only.
    private static var canSee: Bool {
        guard #available(macOS 27, *) else { return false }
        return SystemLanguageModel.default.capabilities.contains(.vision)
    }

    /// A refusal, a guardrail or an answer that doesn't fit is final for this
    /// prompt version, so the capture isn't asked again in a loop; a busy or
    /// still-downloading model is asked again later.
    static func outcome(for error: any Error) -> Outcome {
        if error is CancellationError { return .later }
        if #available(macOS 27, *), let outcome = currentOutcome(error) { return outcome }
        return legacyOutcome(error) ?? .insight(CaptureInsight(declined: true))
    }

    /// The errors macOS 27's framework throws.
    @available(macOS 27, *)
    private static func currentOutcome(_ error: any Error) -> Outcome? {
        switch error {
        case is SystemLanguageModel.Error, is LanguageModelSession.Error:
            return .later
        case let error as LanguageModelError:
            switch error {
            case .rateLimited, .timeout: return .later
            default: return .insight(CaptureInsight(declined: true))
            }
        default:
            return nil
        }
    }

    /// The type the framework throws on macOS 26, deprecated on 27 but still
    /// declared: split the same way.
    @diagnose(DeprecatedDeclaration, as: ignored)
    private static func legacyOutcome(_ error: any Error) -> Outcome? {
        guard let error = error as? LanguageModelSession.GenerationError else { return nil }
        switch error {
        case .rateLimited, .concurrentRequests, .assetsUnavailable: return .later
        default: return .insight(CaptureInsight(declined: true))
        }
    }

    @diagnose(DeprecatedDeclaration, as: ignored)
    private static func isContextOverflow(_ error: any Error) -> Bool {
        if #available(macOS 27, *), case .contextSizeExceeded = error as? LanguageModelError { return true }
        if case .exceededContextWindowSize = error as? LanguageModelSession.GenerationError { return true }
        return false
    }

    /// `lines` is the text the model was given, for names it lowercased.
    private static func insight(from answer: Answer, lines: [String], source: CaptureSource?) -> CaptureInsight {
        var seen = Set<String>()
        let keywords = answer.keywords.map { CaptureInsightRules.spelling(of: $0.trimmingCharacters(in: .whitespacesAndNewlines), in: lines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let category = String(describing: answer.category)
        return CaptureInsight(title: CaptureInsightRules.cleanTitle(answer.title, windowTitle: source?.windowTitle, appName: source?.appName), keywords: keywords,
                              category: category == "other" ? nil : category.capitalized)
    }

    private static func prompt(paragraphs: [String], transcript: String?, source: CaptureSource?, isVideo: Bool) -> String {
        var parts = ["Capture: \(isVideo ? "screen recording" : "screenshot")"]
        if let source {
            parts.append("App: \(source.appName)")
            if let window = source.windowTitle { parts.append("Window title: \(window)") }
        }
        let text = paragraphs.joined(separator: "\n")
        parts.append(text.isEmpty ? "Text in the capture: none" : "Text in the capture, possibly partial:\n\(text.prefix(textLimit))")
        if let transcript { parts.append("Narration: \(transcript.prefix(transcriptLimit))") }
        return parts.joined(separator: "\n\n")
    }

    /// One fresh session per capture, so one capture never colours the next.
    private static func respond(_ prompt: String, image: CGImage?) async throws -> Answer {
        let session = LanguageModelSession(instructions: instructions)
        let options = GenerationOptions(temperature: 0.2)
        if #available(macOS 27, *), let image {
            return try await session.respond(generating: Answer.self, options: options) {
                prompt
                Attachment(image).label("The capture")
            }.content
        }
        return try await session.respond(to: prompt, generating: Answer.self, options: options).content
    }
}
