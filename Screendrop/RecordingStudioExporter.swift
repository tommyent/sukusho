//
//  RecordingStudioExporter.swift
//  Screendrop
//
//  Offline compositor for studio exports: decodes the screen (and camera)
//  recordings frame by frame, draws each frame through the same
//  RecordingStudioLayout / ViewportTimeline math the live preview
//  uses, and writes a new HEVC movie. Audio tracks (system + microphone)
//  are mixed and passed through on the unchanged timeline, unless the
//  project imported a soundtrack to replace them.
//
//  Everything static - the background fill and the card shadow - is
//  rendered once into a backdrop image. A Metal compute pass draws the
//  screen layer for every frame, blurred or settled; Core Graphics handles
//  rare fallback frames and the per-frame pointer, camera, and caption
//  overlays.
//

import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import OSLog
import SwiftUI
import VideoToolbox

nonisolated final class RecordingStudioExporter: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.fayazahmed.Screendrop", category: "StudioExport")

    struct Configuration: Sendable {
        let screenURL: URL
        let cameraURL: URL?
        let cameraOffset: TimeInterval
        let style: RecordingStudioStyle
        let viewportTimeline: ViewportTimeline
        /// Non-nil when the capture hid the OS cursor and the export must
        /// draw the synthetic pointer along this smoothed timeline.
        let pointerTimeline: PointerTimeline?
        let showsPressEffects: Bool
        /// Non-nil when recorded keystroke chords should be captioned.
        let keystrokeTimeline: KeystrokeCaptionTimeline?
        let keystrokePlacement: RecordingKeystrokePlacement
        /// Non-nil when transcribed narration should be subtitled.
        let subtitleTimeline: SubtitleTimeline?
        let subtitleStyle: SubtitleBarStyle
        /// Word timings behind the subtitles, for karaoke highlighting.
        let karaokeTimeline: KaraokeTimeline?
        let canvasSize: CGSize
        /// Normalized top-left crop of the screen-video source.
        let videoCropRect: CGRect
        let clipTimeline: RecordingClipTimeline
        var exportSettings: VideoCompressionSettings
        /// Non-nil when an imported soundtrack stands in for the recorded
        /// audio.
        let audioReplacementURL: URL?
        /// How that soundtrack lines up with the recording, so it is cut
        /// where the picture is. Nil lays it flat over the cut.
        let audioReplacementSync: RecordingAudioSync?
        let isolatedMicrophoneURL: URL?
        let microphoneTrackID: CMPersistentTrackID?
        let audioVolume: Double
        let backgroundMusic: RecordingBackgroundMusicMixer.Configuration?
        /// Music and sound under the video, on the edited clock.
        let audioClips: [RecordingAudioClip]
        /// The project's media folder holding imported audio clip files.
        let mediaDirectory: URL?
        /// External replacement file URLs pinned by detached clips in standalone movies.
        let externalReplacementURLs: [String: URL]
        /// Non-nil when exporting into a different aspect ratio; drives the
        /// crop-and-follow virtual camera in place of the zoom viewport.
        let reframe: ReframeTrack?
        /// Non-nil for Original or a different aspect ratio in Fit
        /// mode: the recording shows in a content-aspect card and
        /// the background fills the rest. Mutually exclusive with
        /// `reframe`.
        let fitContentAspect: CGFloat?
        let usesUniformPadding: Bool
        let redactions: [RecordingRedaction]
        let textOverlays: [RecordingTextOverlay]
        let imageOverlays: [RecordingImageOverlay]
        let videoOverlays: [RecordingVideoOverlay]
        /// Pen strokes drawn during the take; nil when hidden or none.
        let ink: RecordingInkTimeline?

        init(
            screenURL: URL,
            cameraURL: URL?,
            cameraOffset: TimeInterval,
            style: RecordingStudioStyle,
            viewportTimeline: ViewportTimeline,
            pointerTimeline: PointerTimeline?,
            showsPressEffects: Bool,
            keystrokeTimeline: KeystrokeCaptionTimeline?,
            keystrokePlacement: RecordingKeystrokePlacement,
            subtitleTimeline: SubtitleTimeline?,
            subtitleStyle: SubtitleBarStyle,
            karaokeTimeline: KaraokeTimeline? = nil,
            canvasSize: CGSize,
            videoCropRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
            clipTimeline: RecordingClipTimeline,
            exportSettings: VideoCompressionSettings,
            audioReplacementURL: URL? = nil,
            audioReplacementSync: RecordingAudioSync? = nil,
            audioVolume: Double = 1,
            isolatedMicrophoneURL: URL? = nil,
            microphoneTrackID: CMPersistentTrackID? = nil,
            backgroundMusic: RecordingBackgroundMusicMixer.Configuration? = nil,
            audioClips: [RecordingAudioClip] = [],
            mediaDirectory: URL? = nil,
            externalReplacementURLs: [String: URL] = [:],
            reframe: ReframeTrack? = nil,
            fitContentAspect: CGFloat? = nil,
            usesUniformPadding: Bool = false,
            redactions: [RecordingRedaction] = [],
            textOverlays: [RecordingTextOverlay] = [],
            imageOverlays: [RecordingImageOverlay] = [],
            videoOverlays: [RecordingVideoOverlay] = [],
            ink: RecordingInkTimeline? = nil
        ) {
            self.screenURL = screenURL
            self.cameraURL = cameraURL
            self.cameraOffset = cameraOffset
            self.style = style
            self.viewportTimeline = viewportTimeline
            self.pointerTimeline = style.hidesCursor ? nil : pointerTimeline
            self.showsPressEffects = showsPressEffects
            self.keystrokeTimeline = keystrokeTimeline
            self.keystrokePlacement = keystrokePlacement
            self.subtitleTimeline = subtitleTimeline
            self.subtitleStyle = subtitleStyle
            self.karaokeTimeline = karaokeTimeline
            self.canvasSize = canvasSize
            self.videoCropRect = videoCropRect
            self.clipTimeline = clipTimeline
            self.exportSettings = exportSettings
            self.audioReplacementURL = audioReplacementURL
            self.audioReplacementSync = audioReplacementSync
            self.audioVolume = audioVolume
            self.isolatedMicrophoneURL = isolatedMicrophoneURL
            self.microphoneTrackID = microphoneTrackID
            self.backgroundMusic = backgroundMusic
            self.audioClips = audioClips
            self.mediaDirectory = mediaDirectory
            self.externalReplacementURLs = externalReplacementURLs
            self.reframe = reframe
            self.fitContentAspect = fitContentAspect
            self.usesUniformPadding = usesUniformPadding
            self.redactions = redactions
            self.textOverlays = textOverlays
            self.imageOverlays = imageOverlays
            self.videoOverlays = videoOverlays
            self.ink = ink
        }
    }

    enum ExportError: LocalizedError {
        case noVideoTrack
        case readerFailed(Error?)
        case writerFailed(Error?)
        case missingOverlayAsset(String)
        case missingVideoOverlayAsset(String)
        case missingVideoClip(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .noVideoTrack:
                "The recording has no video track."
            case .readerFailed(let error):
                error?.localizedDescription ?? "Reading the recording for export failed."
            case .writerFailed(let error):
                error?.localizedDescription ?? "Writing the exported video failed."
            case .missingOverlayAsset(let name):
                "The overlay image \"\(name)\" is missing or unreadable."
            case .missingVideoOverlayAsset(let name):
                "The video overlay \"\(name)\" is missing or unreadable."
            case .missingVideoClip(let name):
                "The video clip \"\(name)\" is missing or unreadable."
            case .cancelled:
                "Export canceled."
            }
        }
    }

    private static func checkWriting(_ writer: AVAssetWriter) throws {
        try Task.checkCancellation()
        guard writer.status == .writing else {
            throw ExportError.writerFailed(writer.error)
        }
    }

    /// `@concurrent` keeps the frame loop off the caller's actor. Callers
    /// are main-actor models, and approachable concurrency would otherwise
    /// run this nonisolated async work - blocking reader calls included -
    /// on the main thread alongside the UI.
    @concurrent
    func export(
        _ configuration: Configuration,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let started = CFAbsoluteTimeGetCurrent()
        do {
            let result = try await run(configuration, progress: progress)
            Self.logger.info("Export completed totalSeconds=\(CFAbsoluteTimeGetCurrent() - started)")
            return result
        } catch is CancellationError {
            throw ExportError.cancelled
        }
    }

    private func run(
        _ configuration: Configuration,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let timing = RecordingExportTiming(settings: configuration.exportSettings)
        let sourceAsset = AVURLAsset(url: configuration.screenURL)
        let sourceDuration = try await sourceAsset.load(.duration).seconds
        for region in configuration.redactions { try region.validate(sourceDuration: sourceDuration) }
        let clipTimeline = configuration.clipTimeline.normalized(to: sourceDuration)
        guard clipTimeline.hasPlayableEditorDuration else {
            throw VideoTrimExportError.invalidRange
        }
        let overlayImages = RecordingOverlayImageStore()
        do {
            try RecordingOverlayMedia.validateOverlays(
                configuration.imageOverlays,
                in: configuration.mediaDirectory,
                clipTimeline: clipTimeline,
                store: overlayImages
            )
            try RecordingVideoOverlayMedia.validateOverlays(
                configuration.videoOverlays,
                in: configuration.mediaDirectory,
                duration: clipTimeline.duration
            )
        } catch RecordingOverlayMedia.ResolutionError.missingOrInvalid(let name) {
            throw ExportError.missingOverlayAsset(name)
        } catch RecordingVideoOverlayMedia.ResolutionError.missingOrInvalid(let name) {
            throw ExportError.missingVideoOverlayAsset(name)
        }
        guard let sourceVideo = try await sourceAsset.loadTracks(withMediaType: .video).first else {
            throw ExportError.noVideoTrack
        }

        let outputSize = Self.outputSize(
            source: configuration.canvasSize,
            resolution: configuration.exportSettings.resolution
        )
        let canvasWidth = max(2, Int(outputSize.width.rounded()) & ~1)
        let canvasHeight = max(2, Int(outputSize.height.rounded()) & ~1)
        let canvasSize = CGSize(width: canvasWidth, height: canvasHeight)

        let readerOutputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        // Readers: single-source primary timelines with an identity display
        // transform keep today's fast AVAssetReaderTrackOutput path; multi-source
        // sequences and rotated/flipped primary tracks use one composition so
        // `preferredTransform` is always applied BEFORE source redactions and
        // framing. Unsupported transforms (shear, arbitrary angles, singular)
        // fail closed so unredacted or mis-oriented pixels are never written.
        let (sourceNaturalSize, sourcePreferredTransform) = try await sourceVideo.load(
            .naturalSize,
            .preferredTransform
        )
        guard RecordingCompositionBuilder.isSupportedDisplayTransform(
            sourcePreferredTransform,
            naturalSize: sourceNaturalSize
        ) else {
            throw configuration.redactions.isEmpty
                ? ExportError.noVideoTrack
                : RecordingRedactionError.filterFailed
        }

        let screenReader: AVAssetReader
        let videoOutput: AVAssetReaderOutput
        let timeMap: StudioCompositionTimeMap
        var retainedImportedSources: [String: StudioVideoSource] = [:]
        let needsComposedVideoReader = clipTimeline.hasImportedClips
            || !RecordingCompositionBuilder.isIdentityTransform(sourcePreferredTransform)
        if needsComposedVideoReader {
            let primarySource = StudioVideoSource(
                asset: sourceAsset,
                videoTrack: sourceVideo,
                naturalSize: sourceNaturalSize,
                preferredTransform: sourcePreferredTransform,
                duration: sourceDuration
            )
            for segment in clipTimeline.segments where !segment.isPrimaryRecording {
                guard let fileName = segment.mediaFileName else { continue }
                if retainedImportedSources[fileName] != nil { continue }
                let label = segment.displayName?.isEmpty == false ? segment.displayName! : fileName
                guard let mediaDirectory = configuration.mediaDirectory,
                      let url = RecordingOverlayMedia.resolveRegularFile(named: fileName, in: mediaDirectory) else {
                    throw ExportError.missingVideoClip(label)
                }
                do {
                    retainedImportedSources[fileName] = try await StudioVideoSource.load(url: url)
                } catch {
                    throw ExportError.missingVideoClip(label)
                }
            }
            let primaryDisplaySize = primarySource.displaySize
            let targetRect: CGRect?
            if clipTimeline.hasImportedClips {
                let layoutForTarget = RecordingStudioLayout.make(
                    canvasSize: canvasSize,
                    style: configuration.style,
                    includeBubble: false,
                    usesUniformPadding: configuration.usesUniformPadding,
                    contentAspect: configuration.reframe?.sourceAspect ?? configuration.fitContentAspect,
                    contentMode: configuration.fitContentAspect != nil && configuration.reframe == nil ? .fit : .fill,
                    contentCropRect: configuration.videoCropRect
                )
                targetRect = RecordingCompositionBuilder.visibleCardRect(
                    renderSize: primaryDisplaySize,
                    cardSize: layoutForTarget.cardRect.size,
                    contentFillSize: layoutForTarget.contentFillSize
                )
            } else {
                targetRect = nil
            }
            let (composedAsset, avVideoComposition, builtTimeMap) = try RecordingCompositionBuilder.makeMultiSourceVideoComposition(
                primarySource: primarySource,
                importedSources: retainedImportedSources,
                timeline: clipTimeline,
                renderSize: primaryDisplaySize,
                targetRect: targetRect
            )
            timeMap = builtTimeMap
            let tracks = try await composedAsset.loadTracks(withMediaType: .video)
            guard !tracks.isEmpty else { throw ExportError.noVideoTrack }
            screenReader = try AVAssetReader(asset: composedAsset)
            let composedOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: tracks,
                videoSettings: readerOutputSettings
            )
            composedOutput.videoComposition = avVideoComposition
            composedOutput.alwaysCopiesSampleData = false
            screenReader.add(composedOutput)
            videoOutput = composedOutput
        } else {
            let (videoComposition, builtTimeMap) = try RecordingCompositionBuilder.makeVideoCompositionWithTimeMap(
                videoTrack: sourceVideo,
                timeline: clipTimeline
            )
            timeMap = builtTimeMap
            guard let videoTrack = try await videoComposition.loadTracks(withMediaType: .video).first else {
                throw ExportError.noVideoTrack
            }
            screenReader = try AVAssetReader(asset: videoComposition)
            let trackOutput = AVAssetReaderTrackOutput(
                track: videoTrack,
                outputSettings: readerOutputSettings
            )
            trackOutput.alwaysCopiesSampleData = false
            screenReader.add(trackOutput)
            videoOutput = trackOutput
        }
        guard timeMap.duration > .zero else {
            throw VideoTrimExportError.invalidRange
        }
        let exportStartTime = CMTime.zero
        let exportTimeRange = timeMap.timeRange
        screenReader.timeRange = exportTimeRange

        var audioOutput: AVAssetReaderAudioMixOutput?
        var audioReader: AVAssetReader?
        var preparedAudio: StudioAudioComposer.PreparedExport?
        if !configuration.exportSettings.removeAudio {
            let prepared = try await StudioAudioComposer.prepareExport(
                screenAsset: sourceAsset,
                screenURL: configuration.screenURL,
                timeline: clipTimeline,
                replacementURL: configuration.audioReplacementURL,
                replacementSync: configuration.audioReplacementSync,
                clips: configuration.audioClips,
                videoOverlays: configuration.videoOverlays,
                mediaDirectory: configuration.mediaDirectory,
                externalReplacementURLs: configuration.externalReplacementURLs,
                volume: configuration.audioVolume,
                microphoneTrackID: configuration.microphoneTrackID,
                isolatedMicrophoneURL: configuration.isolatedMicrophoneURL,
                backgroundMusic: configuration.exportSettings.effectiveExportsGIF ? nil : configuration.backgroundMusic
            )
            preparedAudio = prepared
            let tracks = try await prepared.composition.loadTracks(withMediaType: .audio)
            if !tracks.isEmpty {
                let reader = try AVAssetReader(asset: prepared.composition)
                reader.timeRange = exportTimeRange
                let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: nil)
                output.audioMix = prepared.mix
                output.alwaysCopiesSampleData = false
                reader.add(output)
                audioReader = reader
                audioOutput = output
            }
        }

        let cameraFeed = try await RecordingCameraFrameFeed(
            url: configuration.cameraURL,
            offset: configuration.cameraOffset
        )
        let videoOverlayFeed = configuration.videoOverlays.isEmpty
            ? nil
            : VideoOverlayFrameFeed(
                overlays: configuration.videoOverlays,
                mediaDirectory: configuration.mediaDirectory
            )

        // Writer
        let container = configuration.exportSettings.effectiveContainer
        let outputURL = Self.temporaryOutputURL(container: container)
        var keepOutput = false
        defer {
            cameraFeed?.cancel()
            videoOverlayFeed?.cancel()
            if !keepOutput { try? FileManager.default.removeItem(at: outputURL) }
        }
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: container.fileType)
        defer {
            if screenReader.status == .reading { screenReader.cancelReading() }
            if let audioReader, audioReader.status == .reading { audioReader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        // Faststart puts the index ahead of the media so a shared link plays
        // before it finishes downloading. The writer pays for that with an
        // extra pass at the end, so only MP4 - the container people actually
        // stream - opts in.
        writer.shouldOptimizeForNetworkUse = container.supportsFastStart

        let codec: AVVideoCodecType = configuration.exportSettings.codec == .hevc ? .hevc : .h264
        var compressionProperties: [String: Any] = [
            AVVideoAverageBitRateKey: Self.averageBitRate(
                width: canvasWidth,
                height: canvasHeight,
                quality: configuration.exportSettings.quality
            ),
            AVVideoExpectedSourceFrameRateKey: timing.framesPerSecond
        ]
        if codec == .hevc {
            // The hardware HEVC encoder is the export's ceiling at Retina
            // sizes; its speed mode runs ~1.75x faster (52 -> 91 fps at
            // 3760x2538 on M4 Pro) for ~1.5 dB PSNR, still above 40 dB.
            // H.264's encoder ignores this flag.
            compressionProperties[kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String] = true
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: canvasWidth,
            AVVideoHeightKey: canvasHeight,
            AVVideoCompressionPropertiesKey: compressionProperties
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: canvasWidth,
                kCVPixelBufferHeightKey as String: canvasHeight,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        )

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioInput = input
        }

        try Task.checkCancellation()
        guard screenReader.startReading() else {
            throw ExportError.readerFailed(screenReader.error)
        }
        if let audioReader, !audioReader.startReading() {
            throw ExportError.readerFailed(audioReader.error)
        }
        guard writer.startWriting() else {
            throw ExportError.writerFailed(writer.error)
        }
        writer.startSession(atSourceTime: exportStartTime)

        let compositor = StudioFrameCompositor(
            canvasSize: canvasSize,
            videoCropRect: configuration.videoCropRect,
            style: configuration.style,
            viewportTimeline: configuration.viewportTimeline,
            pointerTimeline: configuration.pointerTimeline,
            showsPressEffects: configuration.showsPressEffects,
            keystrokeTimeline: configuration.keystrokeTimeline,
            keystrokePlacement: configuration.keystrokePlacement,
            subtitleTimeline: configuration.subtitleTimeline,
            subtitleStyle: configuration.subtitleStyle,
            karaokeTimeline: configuration.karaokeTimeline,
            includeBubble: cameraFeed != nil,
            timing: timing,
            reframe: configuration.reframe,
            fitContentAspect: configuration.fitContentAspect,
            usesUniformPadding: configuration.usesUniformPadding,
            redactions: configuration.redactions,
            textOverlays: configuration.textOverlays,
            imageOverlays: configuration.imageOverlays,
            videoOverlays: configuration.videoOverlays,
            mediaDirectory: configuration.mediaDirectory,
            overlayImages: overlayImages,
            ink: configuration.ink,
            clipTimeline: clipTimeline
        )

        let screenAudioOutput = audioOutput
        let writerAudioInput = audioInput

        let readerForAudio = audioReader
        let videoEnd = try await withThrowingTaskGroup(of: CMTime?.self) { group in
            group.addTask {
                let end = try await self.pumpVideo(
                    reader: screenReader,
                    output: videoOutput,
                    input: videoInput,
                    writer: writer,
                    adaptor: adaptor,
                    compositor: compositor,
                    cameraFeed: cameraFeed,
                    videoOverlayFeed: videoOverlayFeed,
                    timeMap: timeMap,
                    timing: timing,
                    progress: progress
                )
                if let cameraFailure = cameraFeed?.failureError {
                    throw ExportError.readerFailed(cameraFailure)
                }
                if let videoOverlayFailure = videoOverlayFeed?.failureError {
                    throw ExportError.readerFailed(videoOverlayFailure)
                }
                guard let end else { throw ExportError.readerFailed(screenReader.error) }
                return end
            }
            group.addTask {
                let wroteAudio = try await self.pumpAudio(
                    output: screenAudioOutput,
                    input: writerAudioInput,
                    writer: writer,
                    endTime: exportTimeRange.end
                )
                if let readerForAudio, readerForAudio.status == .failed {
                    let failure = ExportError.readerFailed(readerForAudio.error)
                    guard wroteAudio else { throw failure }
                    Self.logger.error("Studio export kept partial audio: \(failure.localizedDescription, privacy: .private)")
                }
                return nil
            }
            var videoEnd = exportTimeRange.end
            while let result = try await group.next() {
                if let result { videoEnd = result }
            }
            return videoEnd
        }

        withExtendedLifetime((preparedAudio, retainedImportedSources)) {}

        try Self.checkWriting(writer)
        let endTime = screenReader.status == .failed ? CMTimeMinimum(videoEnd, exportTimeRange.end) : exportTimeRange.end
        writer.endSession(atSourceTime: endTime)
        await withCheckedContinuation { continuation in
            writer.finishWriting {
                continuation.resume()
            }
        }
        guard writer.status == .completed else { throw ExportError.writerFailed(writer.error) }
        try Task.checkCancellation()
        keepOutput = true
        progress(1)
        return outputURL
    }

    private func pumpVideo(
        reader: AVAssetReader,
        output: AVAssetReaderOutput,
        input: AVAssetWriterInput,
        writer: AVAssetWriter,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        compositor: StudioFrameCompositor,
        cameraFeed: RecordingCameraFrameFeed?,
        videoOverlayFeed: VideoOverlayFrameFeed?,
        timeMap: StudioCompositionTimeMap,
        timing: RecordingExportTiming,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CMTime? {
        // Render on a fixed output clock, not per source frame. Screen
        // captures only contain frames where pixels changed, so a static
        // screen has second-long gaps - but the virtual camera animates
        // through them (most zoom-outs happen exactly there, seconds after
        // the last click). Each tick re-renders the newest source frame at
        // or before it; only writing on source arrivals would hold the last
        // zoomed frame through the move and then visibly jump.
        let duration = timeMap.duration.seconds
        let frameCount = timing.frameCount(for: duration)

        struct DecodedSample {
            let buffer: CVPixelBuffer
            let pts: CMTime
            let entry: StudioCompositionTimeMap.Entry
        }

        var decodeSeconds = 0.0
        func nextSourceFrame() -> DecodedSample? {
            let decodeStart = CFAbsoluteTimeGetCurrent()
            defer { decodeSeconds += CFAbsoluteTimeGetCurrent() - decodeStart }
            while let sampleBuffer = output.copyNextSampleBuffer() {
                guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                guard let entry = timeMap.entry(at: pts) else { continue }
                return DecodedSample(buffer: buffer, pts: pts, entry: entry)
            }
            return nil
        }

        var currentSample: DecodedSample?
        var pending = nextSourceFrame()
        var lastWrittenEnd: CMTime?
        var previousSegmentID: UUID?
        var renderSeconds = 0.0
        var writerWaitSeconds = 0.0
        var renderedFrames = 0
        defer {
            Self.logger.info("Export frames=\(renderedFrames) fps=\(timing.framesPerSecond) motionBlur=\(timing.motionBlurEnabled) Metal blur frames=\(compositor.metalFrameCount) reusedScreenFrames=\(compositor.reusedScreenFrameCount) renderSeconds=\(renderSeconds) metalSeconds=\(compositor.metalSeconds) decodeSeconds=\(decodeSeconds) writerWaitSeconds=\(writerWaitSeconds)")
        }

        // The adaptor's pool appears once writing starts and then stays
        // fixed, but reading it takes the compression session's lock, which
        // the encoder holds while it works. Read per frame, that stalled
        // rendering whenever the encoder was busy.
        var cachedPool: CVPixelBufferPool?

        var inFlight: (frame: StudioFrameCompositor.PendingFrame, index: Int)?
        func finishAndAppend(_ begun: StudioFrameCompositor.PendingFrame, at index: Int) async throws {
            let renderStart = CFAbsoluteTimeGetCurrent()
            try autoreleasepool {
                try compositor.finish(begun)
            }
            renderSeconds += CFAbsoluteTimeGetCurrent() - renderStart
            renderedFrames += 1

            let waitStart = CFAbsoluteTimeGetCurrent()
            try Self.checkWriting(writer)
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
                try Self.checkWriting(writer)
            }
            writerWaitSeconds += CFAbsoluteTimeGetCurrent() - waitStart

            if !adaptor.append(begun.destination, withPresentationTime: timing.presentationTime(forFrame: index)) {
                throw ExportError.writerFailed(writer.error)
            }
            lastWrittenEnd = timing.presentationTime(forFrame: index + 1)
            if index % 10 == 0 {
                progress(min(0.98, Double(index) / Double(frameCount)))
            }
        }

        for frame in 0..<frameCount {
            try Self.checkWriting(writer)
            let editorCMTime = timing.presentationTime(forFrame: frame)
            if frame > 0, CMTimeCompare(editorCMTime, timeMap.duration) >= 0 { break }
            let editorTime = editorCMTime.seconds
            guard let tickEntry = timeMap.entry(at: editorCMTime) else { break }

            if previousSegmentID != tickEntry.segmentID {
                // Never carry a sample across a cut boundary to a different segment.
                if previousSegmentID != nil {
                    currentSample = nil
                }
                previousSegmentID = tickEntry.segmentID
            }

            while let sample = pending, CMTimeCompare(sample.pts, editorCMTime) <= 0 {
                currentSample = sample
                pending = nextSourceFrame()
            }
            let damagedTail = pending == nil && reader.status == .failed

            // Select ONLY a sample whose own provenance belongs to this cut's
            // segment; never fall back to a sample from a different segment.
            let selectedSample: DecodedSample?
            if let current = currentSample, current.entry.segmentID == tickEntry.segmentID {
                selectedSample = current
            } else if let next = pending, next.entry.segmentID == tickEntry.segmentID {
                selectedSample = next
            } else {
                selectedSample = nil
            }
            guard let selectedSample else {
                if pending == nil && currentSample == nil { break }
                continue
            }

            let provenance = selectedSample.entry
            let sourceTime = tickEntry.sourceTime(at: editorCMTime)
            let redactionInterval: (start: TimeInterval, end: TimeInterval)
            if tickEntry.hasVideo && provenance.editorRange == tickEntry.editorRange {
                // A sparse sample can back many output frames. Time the mask
                // on the playback clock, as Studio's preview does.
                let tick = tickEntry.sourceInterval(
                    at: editorCMTime,
                    frameDuration: timing.frameInterval
                )
                if damagedTail || CMTimeCompare(selectedSample.pts, editorCMTime) > 0 {
                    // After a cut, the next decoded sample can appear before its timestamp.
                    let sample = provenance.sourceInterval(at: selectedSample.pts, frameDuration: timing.frameInterval)
                    redactionInterval = (min(tick.start, sample.start), max(tick.end, sample.end))
                } else {
                    redactionInterval = tick
                }
            } else {
                // Held frame during an uncovered empty video gap: mask based on
                // the actual source moment of the pixels being displayed.
                redactionInterval = provenance.sourceInterval(
                    at: selectedSample.pts,
                    frameDuration: timing.frameInterval
                )
            }

            if cachedPool == nil { cachedPool = adaptor.pixelBufferPool }
            guard let pool = cachedPool else {
                throw ExportError.writerFailed(writer.error)
            }
            var destinationBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destinationBuffer)
            guard let destinationBuffer else {
                throw ExportError.writerFailed(writer.error)
            }

            let isPrimary = provenance.isPrimaryRecording
            let cameraBuffer = isPrimary ? try cameraFeed?.latestFrame(at: sourceTime) : nil
            let videoOverlayFrame = try await videoOverlayFeed?.frame(at: editorTime)
            let nextCMTime = timing.presentationTime(forFrame: frame + 1)
            let sourceRepeats = (pending == nil || CMTimeCompare(pending!.pts, nextCMTime) > 0)
                && timeMap.entry(at: nextCMTime)?.segmentID == provenance.segmentID
            let renderStart = CFAbsoluteTimeGetCurrent()
            let begun = try compositor.begin(
                screenFrame: selectedSample.buffer,
                cameraFrame: cameraBuffer,
                videoOverlayFrame: videoOverlayFrame,
                editorTime: editorTime,
                sourceTime: sourceTime,
                redactionSourceInterval: redactionInterval,
                isPrimaryRecording: isPrimary,
                sourceRepeatsOnNextFrame: sourceRepeats,
                into: destinationBuffer
            )
            renderSeconds += CFAbsoluteTimeGetCurrent() - renderStart

            // The GPU renders this frame while the previous one gets its
            // overlays and goes to the encoder.
            if let previous = inFlight {
                try await finishAndAppend(previous.frame, at: previous.index)
            }
            inFlight = (begun, frame)
        }
        if let previous = inFlight {
            try await finishAndAppend(previous.frame, at: previous.index)
        }
        input.markAsFinished()
        return lastWrittenEnd
    }

    private func pumpAudio(
        output: AVAssetReaderAudioMixOutput?,
        input: AVAssetWriterInput?,
        writer: AVAssetWriter,
        endTime: CMTime
    ) async throws -> Bool {
        guard let output, let input else { return false }

        var wroteAudio = false
        while true {
            try Self.checkWriting(writer)
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            guard let sampleBuffer = try RecordingAudioExporter.clipped(sampleBuffer, endingAt: endTime) else { continue }
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
                try Self.checkWriting(writer)
            }
            if !input.append(sampleBuffer) {
                throw ExportError.writerFailed(writer.error)
            }
            wroteAudio = true
        }
        input.markAsFinished()
        return wroteAudio
    }

    private static func temporaryOutputURL(container: VideoExportContainer) -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(ScreendropStorage.directoryName, isDirectory: true)
            .appendingPathComponent("StudioExports", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(UUID().uuidString).\(container.fileExtension)")
    }

    private static func outputSize(
        source: CGSize,
        resolution: VideoCompressionResolution
    ) -> CGSize {
        guard source.width > 0, source.height > 0 else {
            return CGSize(width: 1920, height: 1080)
        }
        let requestedHeight: CGFloat?
        switch resolution {
        case .original: requestedHeight = nil
        case .p1080: requestedHeight = 1080
        case .p720: requestedHeight = 720
        case .p480: requestedHeight = 480
        }
        guard let requestedHeight, source.height > requestedHeight else { return source }
        return CGSize(
            width: source.width * requestedHeight / source.height,
            height: requestedHeight
        )
    }

    private static func averageBitRate(
        width: Int,
        height: Int,
        quality: VideoCompressionQuality
    ) -> Int {
        let factor: Double
        switch quality {
        case .high: factor = 3.2
        case .medium: factor = 2.1
        case .low: factor = 1.25
        }
        return max(2_500_000, Int(Double(width * height) * factor))
    }
}

// MARK: - Frame compositor

/// Draws one output frame: cached backdrop, then the zoom-transformed screen
/// frame clipped to the rounded card, then the camera bubble.
nonisolated private final class StudioFrameCompositor: @unchecked Sendable {
    private let canvasSize: CGSize
    private let videoCropRect: CGRect
    private let layout: RecordingStudioLayout
    private let viewportTimeline: ViewportTimeline
    private let pointerTimeline: PointerTimeline?
    private let showsPressEffects: Bool
    private let keystrokeTimeline: KeystrokeCaptionTimeline?
    private let keystrokePlacement: RecordingKeystrokePlacement
    private let subtitleTimeline: SubtitleTimeline?
    private let subtitleStyle: SubtitleBarStyle
    private let karaokeTimeline: KaraokeTimeline?
    private let reframe: ReframeTrack?
    private var artworkImageCache: [String: CGImage] = [:]
    private let pointerScale: CGFloat
    private let colorSpace: CGColorSpace
    private let backdrop: CGImage?
    private let timing: RecordingExportTiming
    private let redactions: [RecordingRedaction]
    private let textOverlays: [RecordingTextOverlay]
    private let imageOverlays: [RecordingImageOverlay]
    private let videoOverlays: [RecordingVideoOverlay]
    private let mediaDirectory: URL?
    private let overlayImages: RecordingOverlayImageStore
    private let ink: RecordingInkTimeline?
    private let clipTimeline: RecordingClipTimeline
    private let redactionContext = CIContext(options: [.cacheIntermediates: false])
    private var metalRenderer: StudioMetalScreenRenderer?
    private var metalFailed = false
    private(set) var metalFrameCount = 0
    /// Wall time submitting and waiting on Metal passes. With a frame in
    /// flight this is only the GPU time the CPU could not overlap.
    private(set) var metalSeconds = 0.0
    private let screenLayerCache = StudioScreenLayerCache()
    /// The layer the cache will hold once every begun frame finishes.
    private var plannedCacheKey: (source: CVPixelBuffer, rect: CGRect)?
    /// Retained so pixel-buffer pool reuse can't produce a false cache hit.
    private var bubbleContentSource: CVPixelBuffer?
    private var bubbleContentImage: CGImage?
    private var videoOverlayContentSource: CVPixelBuffer?
    private var videoOverlayContentImage: CGImage?
    private(set) var reusedScreenFrameCount = 0
    private let bypassScreenCache = ProcessInfo.processInfo.environment["SCREENDROP_EXPORT_BYPASS_SCREEN_CACHE"] == "1"
    // Developer comparison switch; export settings and saved projects do not change.
    private let forceCoreGraphics = ProcessInfo.processInfo.environment["SCREENDROP_EXPORT_RENDERER"] == "cpu"

    init(
        canvasSize: CGSize,
        videoCropRect: CGRect,
        style: RecordingStudioStyle,
        viewportTimeline: ViewportTimeline,
        pointerTimeline: PointerTimeline?,
        showsPressEffects: Bool,
        keystrokeTimeline: KeystrokeCaptionTimeline?,
        keystrokePlacement: RecordingKeystrokePlacement,
        subtitleTimeline: SubtitleTimeline?,
        subtitleStyle: SubtitleBarStyle = SubtitleBarStyle(),
        karaokeTimeline: KaraokeTimeline? = nil,
        includeBubble: Bool,
        timing: RecordingExportTiming,
        reframe: ReframeTrack? = nil,
        fitContentAspect: CGFloat? = nil,
        usesUniformPadding: Bool = false,
        redactions: [RecordingRedaction] = [],
        textOverlays: [RecordingTextOverlay] = [],
        imageOverlays: [RecordingImageOverlay] = [],
        videoOverlays: [RecordingVideoOverlay] = [],
        mediaDirectory: URL? = nil,
        overlayImages: RecordingOverlayImageStore = RecordingOverlayImageStore(),
        ink: RecordingInkTimeline? = nil,
        clipTimeline: RecordingClipTimeline
    ) {
        self.canvasSize = canvasSize
        self.videoCropRect = RecordingVideoCropGeometry.normalized(videoCropRect)
        self.layout = RecordingStudioLayout.make(
            canvasSize: canvasSize,
            style: style,
            includeBubble: includeBubble,
            usesUniformPadding: usesUniformPadding,
            contentAspect: reframe?.sourceAspect ?? fitContentAspect,
            contentMode: fitContentAspect != nil && reframe == nil ? .fit : .fill,
            contentCropRect: videoCropRect
        )
        self.viewportTimeline = viewportTimeline
        self.pointerTimeline = style.hidesCursor ? nil : pointerTimeline
        self.showsPressEffects = showsPressEffects
        self.keystrokeTimeline = keystrokeTimeline
        self.keystrokePlacement = keystrokePlacement
        self.subtitleTimeline = subtitleTimeline
        self.subtitleStyle = subtitleStyle
        self.karaokeTimeline = karaokeTimeline
        self.reframe = reframe
        self.timing = timing
        self.redactions = redactions
        self.textOverlays = textOverlays
        self.imageOverlays = imageOverlays
        self.videoOverlays = videoOverlays
        self.mediaDirectory = mediaDirectory
        self.overlayImages = overlayImages
        self.ink = ink
        self.clipTimeline = clipTimeline
        self.pointerScale = style.cursorScale
        self.colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        self.backdrop = Self.renderBackdrop(
            canvasSize: canvasSize,
            layout: layout,
            style: style,
            colorSpace: colorSpace
        )
    }

    /// The virtual camera for a frame: identity on imported clips (zooms,
    /// reframe, and primary video crop apply only to primary-recording clips);
    /// reframe crop-and-follow or zoom viewport on primary segments.
    private func viewportFrame(at editorTime: TimeInterval, isPrimaryRecording: Bool) -> ViewportFrame {
        guard isPrimaryRecording else {
            return .identity
        }
        let base = reframe?.frame(at: editorTime) ?? viewportTimeline.frame(at: editorTime)
        return RecordingVideoCropGeometry.viewport(base, crop: videoCropRect)
    }

    /// A frame whose screen layer may still be rendering on the GPU.
    struct PendingFrame {
        fileprivate let screenFrame: CVPixelBuffer
        fileprivate let cameraFrame: CVPixelBuffer?
        fileprivate let videoOverlayFrame: VideoOverlayFrameFeed.Frame?
        fileprivate let editorTime: TimeInterval
        fileprivate let sourceTime: TimeInterval
        fileprivate let isPrimaryRecording: Bool
        fileprivate let sampleRects: [CGRect]
        fileprivate let shouldCacheScreen: Bool
        /// Set when the previous frame leaves this exact screen layer in the
        /// cache; the restore itself waits for finish, which runs in order.
        fileprivate let plansRestore: Bool
        fileprivate let submission: StudioMetalScreenRenderer.Submission?
        let destination: CVPixelBuffer
    }

    /// Starts a frame: resolves its shutter and submits the GPU screen pass
    /// without waiting, so the caller can finish the previous frame while
    /// this one renders. Frames must be finished in the order they began.
    func begin(
        screenFrame: CVPixelBuffer,
        cameraFrame: CVPixelBuffer?,
        videoOverlayFrame: VideoOverlayFrameFeed.Frame? = nil,
        editorTime: TimeInterval,
        sourceTime: TimeInterval,
        redactionSourceInterval: (start: TimeInterval, end: TimeInterval),
        isPrimaryRecording: Bool,
        sourceRepeatsOnNextFrame: Bool,
        into destination: CVPixelBuffer
    ) throws -> PendingFrame {
        let active = isPrimaryRecording
            ? redactions.filter {
                $0.covers(sourceStart: redactionSourceInterval.start, sourceEnd: redactionSourceInterval.end)
            }
            : []
        let screenFrame = try RecordingRedactionFilter.buffer(
            from: screenFrame,
            redactions: active,
            context: redactionContext
        )
        // shortcut: active masks bypass settled reuse; cache filtered sources if export cost warrants it.
        let bypassScreenCache = bypassScreenCache || !active.isEmpty
        let sampleRects = isPrimaryRecording
            ? timing.screenSampleRects(at: editorTime) { time in
                layout.frameRect(for: viewportFrame(at: time, isPrimaryRecording: true))
            }
            : [layout.frameRect(for: .identity)]
        let sampleCount = sampleRects.count
        let plansRestore = !bypassScreenCache && sampleCount == 1
            && plannedCacheKey.map { $0.source === screenFrame && $0.rect == sampleRects[0] } == true
        // Cache only a settled layer that can be reused on the next tick.
        // Moving frames and continuously changing video avoid the extra copy.
        let shouldCacheScreen = !bypassScreenCache && sourceRepeatsOnNextFrame && sampleCount == 1
            && sampleRects[0] == layout.frameRect(for: viewportFrame(at: editorTime + timing.frameInterval, isPrimaryRecording: isPrimaryRecording))
            && StudioScreenLayerCache.canCapture(width: Int(canvasSize.width), height: Int(canvasSize.height))
        // Mirrors the cache transitions finish(_:) applies in order: a
        // restored layer stays cached, a newly cached one replaces it, and
        // anything else clears it.
        if !shouldCacheScreen {
            plannedCacheKey = nil
        } else if !plansRestore {
            plannedCacheKey = (screenFrame, sampleRects[0])
        }

        let submission = plansRestore ? nil : submitMetal(
            screenFrame: screenFrame, sampleRects: sampleRects, into: destination
        )
        return PendingFrame(
            screenFrame: screenFrame,
            cameraFrame: cameraFrame,
            videoOverlayFrame: videoOverlayFrame,
            editorTime: editorTime,
            sourceTime: sourceTime,
            isPrimaryRecording: isPrimaryRecording,
            sampleRects: sampleRects,
            shouldCacheScreen: shouldCacheScreen,
            plansRestore: plansRestore,
            submission: submission,
            destination: destination
        )
    }

    /// Completes a frame begun earlier: waits for its screen pass, then draws
    /// the CPU overlays into its destination.
    func finish(_ frame: PendingFrame) throws {
        let destination = frame.destination
        let screenFrame = frame.screenFrame
        let sampleRects = frame.sampleRects
        let reusedScreen = frame.plansRestore && screenLayerCache.restore(
            source: screenFrame, rect: sampleRects[0], into: destination
        )
        if reusedScreen { reusedScreenFrameCount += 1 }
        else { screenLayerCache.invalidate() }

        // Metal completes before the CPU locks this IOSurface for overlays.
        // A planned restore that failed renders its layer now instead.
        var renderedWithMetal = false
        if !reusedScreen,
           let submission = frame.submission ?? submitMetal(
               screenFrame: screenFrame, sampleRects: sampleRects, into: destination
           ) {
            let waitStart = CFAbsoluteTimeGetCurrent()
            renderedWithMetal = metalRenderer?.wait(for: submission) == true
            metalSeconds += CFAbsoluteTimeGetCurrent() - waitStart
            if renderedWithMetal { metalFrameCount += 1 }
            else { metalFailed = true }
        }
        let shouldCacheScreen = frame.shouldCacheScreen
        let editorTime = frame.editorTime
        let sourceTime = frame.sourceTime
        let cameraFrame = frame.cameraFrame
        CVPixelBufferLockBaseAddress(destination, [])
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }

        guard let base = CVPixelBufferGetBaseAddress(destination),
              let context = CGContext(
                data: base,
                width: CVPixelBufferGetWidth(destination),
                height: CVPixelBufferGetHeight(destination),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(destination),
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            throw RecordingStudioExporter.ExportError.writerFailed(nil)
        }
        context.interpolationQuality = .high

        if !reusedScreen, !renderedWithMetal, let backdrop {
            context.draw(backdrop, in: CGRect(origin: .zero, size: canvasSize))
        } else if !reusedScreen, !renderedWithMetal {
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(CGRect(origin: .zero, size: canvasSize))
        }

        var renderedScreen = reusedScreen || renderedWithMetal
        if !reusedScreen, !renderedWithMetal, let screenImage = Self.makeImage(from: screenFrame, colorSpace: colorSpace) {
            // Motion blur by temporal supersampling: while the virtual camera
            // is moving, average several sub-frame camera states across the
            // frame's shutter interval. Pans smear linearly, zooms radially,
            // and settled frames pay for a single draw. The viewport timeline
            // runs on the gapless output clock, so the shutter is always
            // exactly one output frame - no per-call time tracking needed.
            context.saveGState()
            context.addPath(roundedPath(for: layout.cardRect, radius: layout.cardCornerRadius))
            context.clip()
            for (sample, drawRect) in sampleRects.enumerated() {
                // Drawing sample i at alpha 1/(i+1) keeps the buffer equal to
                // the running average of all samples so far.
                context.setAlpha(1 / CGFloat(sample + 1))
                context.draw(screenImage, in: flipped(drawRect))
            }
            context.restoreGState()
            renderedScreen = true
        }

        if shouldCacheScreen, !reusedScreen, renderedScreen {
            context.flush()
            screenLayerCache.capture(source: screenFrame, rect: sampleRects[0], fromLocked: destination)
        }
        if !shouldCacheScreen { screenLayerCache.invalidate() }

        // Primary-recording-bound features (ink, pointer/clicks, keystrokes,
        // webcam bubble, source-clock overlays, subtitles) apply only on
        // primary-recording segments and stay absent on imported clips.
        if frame.isPrimaryRecording {
            // Ink goes after the cache capture, so a held screen layer never
            // keeps a half-drawn stroke, and under the pointer drawing it.
            drawInk(sourceTime: sourceTime, editorTime: editorTime, in: context)

            // Pointer motion is resolved independently from viewport shutter
            // blur. Its interaction magnification and tilt stay anchored at the
            // recorded artwork anchor point, while the final point still passes
            // through the same viewport transform and rounded-card clip as the
            // source pixels.
            drawPointer(editorTime: editorTime, in: context)

            // The keystroke caption stays in card space - pinned to its edge and
            // unaffected by the zoom transform, like a broadcast lower third.
            drawKeystrokeCaption(at: sourceTime, in: context)

            let cutawayCoverage = StudioVideoOverlayLane.cutawayCoverage(in: videoOverlays, atEditorTime: editorTime)
            if let cameraFrame, layout.bubbleRect.width > 0, cutawayCoverage < 0.999 {
                context.saveGState()
                if cutawayCoverage > 0.001 {
                    context.setAlpha(CGFloat(1 - cutawayCoverage))
                }
                drawCameraBubble(cameraFrame, in: context)
                context.restoreGState()
            }
        }

        // Layered video overlay (PiP or cutaway) stays on the edited clock
        // across primary and imported clips, above card/camera and under
        // primary images, text, and subtitles.
        drawVideoOverlay(frame.videoOverlayFrame, atEditorTime: editorTime, in: context)

        if frame.isPrimaryRecording {
            // Images, then text, sit on the canvas above the camera and under
            // the subtitles.
            try drawImageOverlays(at: sourceTime, in: context)
            drawTextOverlays(at: sourceTime, in: context)

            // The subtitle bar lives in canvas space - over the background too,
            // not just the card - and above everything else, camera included.
            drawSubtitleBar(at: sourceTime, in: context)
        }
    }

    private func drawVideoOverlay(
        _ frame: VideoOverlayFrameFeed.Frame?,
        atEditorTime editorTime: TimeInterval,
        in context: CGContext
    ) {
        guard let frame else {
            videoOverlayContentSource = nil
            videoOverlayContentImage = nil
            return
        }
        if videoOverlayContentSource !== frame.pixelBuffer {
            videoOverlayContentImage = RecordingVideoOverlayRenderer.makeOrientedImage(
                from: frame.pixelBuffer,
                preferredTransform: frame.preferredTransform,
                colorSpace: colorSpace
            )
            videoOverlayContentSource = videoOverlayContentImage == nil ? nil : frame.pixelBuffer
        }
        guard let image = videoOverlayContentImage else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: 0, y: canvasSize.height)
        context.scaleBy(x: 1, y: -1)
        RecordingVideoOverlayRenderer.draw(
            frame.overlay,
            frame: image,
            atEditorTime: editorTime,
            canvasSize: canvasSize,
            cardRect: layout.cardRect,
            cardCornerRadius: layout.cardCornerRadius,
            in: context
        )
    }

    private func drawImageOverlays(at sourceTime: TimeInterval, in context: CGContext) throws {
        let active = imageOverlays.filter { $0.isActive(atSourceTime: sourceTime) }
        guard !active.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: 0, y: canvasSize.height)
        context.scaleBy(x: 1, y: -1)
        for overlay in active {
            let label = overlay.displayName.isEmpty ? overlay.fileName : overlay.displayName
            guard let mediaDirectory,
                  let resolved = RecordingOverlayMedia.resolveRegularFile(named: overlay.fileName, in: mediaDirectory),
                  let image = overlayImages.image(at: resolved) else {
                throw RecordingStudioExporter.ExportError.missingOverlayAsset(label)
            }
            do {
                try RecordingImageOverlayRenderer.drawForExport(
                    overlay,
                    image: image,
                    atSourceTime: sourceTime,
                    canvasSize: canvasSize,
                    in: context
                )
            } catch RecordingOverlayMedia.ResolutionError.missingOrInvalid(let name) {
                throw RecordingStudioExporter.ExportError.missingOverlayAsset(name)
            }
        }
    }

    private func drawTextOverlays(at sourceTime: TimeInterval, in context: CGContext) {
        let active = textOverlays.filter { $0.isActive(atSourceTime: sourceTime) }
        guard !active.isEmpty else { return }
        context.saveGState()
        // The shared renderer works top-down, like the preview's canvas.
        context.translateBy(x: 0, y: canvasSize.height)
        context.scaleBy(x: 1, y: -1)
        for overlay in active {
            RecordingTextOverlayRenderer.draw(overlay, atSourceTime: sourceTime, canvasSize: canvasSize, in: context)
        }
        context.restoreGState()
    }

    private func submitMetal(
        screenFrame: CVPixelBuffer,
        sampleRects: [CGRect],
        into destination: CVPixelBuffer
    ) -> StudioMetalScreenRenderer.Submission? {
        guard !forceCoreGraphics, !metalFailed,
              StudioMetalScreenRenderer.shouldAccelerate(screenFrame: screenFrame, sampleRects: sampleRects)
        else { return nil }
        if metalRenderer == nil {
            metalRenderer = StudioMetalScreenRenderer(
                canvasSize: canvasSize, backdrop: backdrop,
                cardPath: roundedPath(for: layout.cardRect, radius: layout.cardCornerRadius), colorSpace: colorSpace
            )
        }
        let submitStart = CFAbsoluteTimeGetCurrent()
        defer { metalSeconds += CFAbsoluteTimeGetCurrent() - submitStart }
        guard let submission = metalRenderer?.submit(
            screenFrame: screenFrame, sampleRects: sampleRects, into: destination
        ) else {
            metalFailed = true
            return nil
        }
        return submission
    }

    /// Shadow + hairline border match the live preview's bubble styling.
    /// The bubble sits over moving video, so it composites every frame -
    /// but its geometry is fixed for the export: the blurred shadow renders
    /// once, the clipped camera layer once per camera frame, and each output
    /// frame only blits them 1:1.
    private func drawCameraBubble(_ cameraFrame: CVPixelBuffer, in context: CGContext) {
        if bubbleContentSource !== cameraFrame {
            bubbleContentImage = renderBubbleContent(cameraFrame)
            bubbleContentSource = bubbleContentImage == nil ? nil : cameraFrame
        }
        guard let content = bubbleContentImage else { return }
        if let shadow = bubbleShadow {
            context.draw(shadow.image, in: shadow.rect)
        }
        context.draw(content, in: bubbleContentRect)
    }

    /// The bubble in bottom-up canvas pixels, grown to whole pixels so its
    /// cached layer blits without resampling.
    private var bubbleContentRect: CGRect { flipped(layout.bubbleRect).integral }

    private lazy var bubbleShadow: (image: CGImage, rect: CGRect)? = {
        let minDimension = min(canvasSize.width, canvasSize.height)
        let blur = minDimension * 0.022
        let offset = minDimension * 0.009
        let rect = bubbleContentRect
            .insetBy(dx: -(blur * 2 + offset), dy: -(blur * 2 + offset))
            .intersection(CGRect(origin: .zero, size: canvasSize))
            .integral
        guard let image = renderLayer(covering: rect, draw: { context in
            Self.castShadow(
                of: roundedPath(for: layout.bubbleRect, radius: layout.bubbleCornerRadius),
                in: context,
                offset: CGSize(width: 0, height: -offset),
                blur: blur,
                color: CGColor(gray: 0, alpha: 0.35)
            )
        }) else { return nil }
        return (image, rect)
    }()

    private lazy var cameraScaler: StudioCameraBubbleScaler? = forceCoreGraphics
        ? nil
        : StudioCameraBubbleScaler(size: bubbleContentRect.size, colorSpace: colorSpace)

    private func renderBubbleContent(_ cameraFrame: CVPixelBuffer) -> CGImage? {
        let bubble = layout.bubbleRect
        let imageSize = CGSize(width: CVPixelBufferGetWidth(cameraFrame), height: CVPixelBufferGetHeight(cameraFrame))
        guard imageSize.width > 0, imageSize.height > 0 else { return nil }
        let scale = max(bubble.width / imageSize.width, bubble.height / imageSize.height)
        let fillSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let fillRect = CGRect(
            x: bubble.midX - fillSize.width / 2,
            y: bubble.midY - fillSize.height / 2,
            width: fillSize.width,
            height: fillSize.height
        )
        let minDimension = min(canvasSize.width, canvasSize.height)
        let layerRect = bubbleContentRect
        // The GPU scales straight into the layer's pixel box, so the draw
        // below is 1:1; Core Graphics resamples the full frame otherwise.
        let scaledCamera = cameraScaler?.scale(
            cameraFrame,
            fillRect: fillRect.offsetBy(dx: -layerRect.minX, dy: -(canvasSize.height - layerRect.maxY))
        )
        let cameraImage = scaledCamera == nil ? Self.makeImage(from: cameraFrame, colorSpace: colorSpace) : nil
        guard scaledCamera != nil || cameraImage != nil else { return nil }
        return renderLayer(covering: layerRect) { context in
            context.saveGState()
            context.addPath(roundedPath(for: bubble, radius: layout.bubbleCornerRadius))
            context.clip()
            if let scaledCamera {
                context.draw(scaledCamera, in: layerRect)
            } else if let cameraImage {
                context.draw(cameraImage, in: flipped(fillRect))
            }
            context.restoreGState()

            context.addPath(roundedPath(for: bubble.insetBy(dx: 0.5, dy: 0.5), radius: layout.bubbleCornerRadius))
            context.setStrokeColor(CGColor(gray: 1, alpha: 0.25))
            context.setLineWidth(max(1, minDimension * 0.0018))
            context.strokePath()
        }
    }

    /// Renders canvas-space (bottom-up) drawing into an image covering only
    /// `rect`, which must be in whole pixels.
    private func renderLayer(covering rect: CGRect, draw: (CGContext) -> Void) -> CGImage? {
        guard rect.width >= 1, rect.height >= 1,
              let context = CGContext(
                data: nil,
                width: Int(rect.width),
                height: Int(rect.height),
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.translateBy(x: -rect.minX, y: -rect.minY)
        draw(context)
        return context.makeImage()
    }

    private func drawPointer(editorTime: TimeInterval, in context: CGContext) {
        guard let pointerTimeline,
              let pointer = pointerTimeline.frame(at: editorTime) else {
            return
        }

        let drawRect = layout.frameRect(for: viewportFrame(at: editorTime, isPrimaryRecording: true))
        let tip = CGPoint(
            x: drawRect.minX + pointer.location.x * drawRect.width,
            y: canvasSize.height - (drawRect.minY + pointer.location.y * drawRect.height)
        )

        var pressGeometry: (tip: CGPoint, effect: PointerPressEffectGeometry)?
        if showsPressEffects, let press = pointer.press {
            pressGeometry = (
                CGPoint(
                    x: drawRect.minX + press.location.x * drawRect.width,
                    y: canvasSize.height - (drawRect.minY + press.location.y * drawRect.height)
                ),
                PointerPressEffectStyle.geometry(
                    progress: press.progress,
                    referenceHeight: layout.contentFillSize.height,
                    cursorScale: pointerScale
                )
            )
        }
        var artworkPlacement: (image: CGImage, rect: CGRect, transform: CGAffineTransform)?
        if let resolved = artwork(for: pointer, in: pointerTimeline) {
            let height = layout.contentFillSize.height
                * PointerArtworkMetrics.heightRatio
                * pointerScale
                * resolved.intrinsicScale
            let size = CGSize(width: height * resolved.aspectRatio, height: height)
            let interactionScale = CGFloat(max(pointer.magnification, 0.1))
            let transform = CGAffineTransform(translationX: tip.x, y: tip.y)
                .rotated(by: -CGFloat(pointer.tiltDegrees * .pi / 180))
                .scaledBy(x: interactionScale, y: interactionScale)
            artworkPlacement = (
                resolved.image,
                CGRect(
                    x: -resolved.anchor.x * size.width,
                    y: -(1 - resolved.anchor.y) * size.height,
                    width: size.width,
                    height: size.height
                ),
                transform
            )
        }

        // The pointer is clipped to the rounded card like the screen pixels
        // beneath it, but a full-canvas clip mask costs more than the whole
        // draw. When everything drawn sits inside the card's corner-free
        // interior the clip removes nothing, so skip it.
        var bounds = CGRect.null
        if let pressGeometry {
            let reach = max(pressGeometry.effect.impactRadius, pressGeometry.effect.rippleRadius)
                + pressGeometry.effect.rippleLineWidth
            bounds = bounds.union(CGRect(
                x: pressGeometry.tip.x - reach, y: pressGeometry.tip.y - reach,
                width: reach * 2, height: reach * 2
            ))
        }
        if let artworkPlacement {
            bounds = bounds.union(artworkPlacement.rect.applying(artworkPlacement.transform))
        }
        guard !bounds.isNull else { return }
        let card = flipped(layout.cardRect)
        let radius = min(layout.cardCornerRadius, min(card.width, card.height) / 2)
        let paddedBounds = bounds.insetBy(dx: -2, dy: -2)
        let needsClip = !card.insetBy(dx: radius, dy: 0).contains(paddedBounds)
            && !card.insetBy(dx: 0, dy: radius).contains(paddedBounds)

        context.saveGState()
        if needsClip {
            context.addPath(roundedPath(for: layout.cardRect, radius: layout.cardCornerRadius))
            context.clip()
        }
        if let pressGeometry {
            let (pressTip, effect) = pressGeometry
            let accent = PointerPressEffectStyle.color
            context.saveGState()
            context.setFillColor(CGColor(
                red: accent.red,
                green: accent.green,
                blue: accent.blue,
                alpha: effect.impactOpacity
            ))
            context.fillEllipse(in: CGRect(
                x: pressTip.x - effect.impactRadius,
                y: pressTip.y - effect.impactRadius,
                width: effect.impactRadius * 2,
                height: effect.impactRadius * 2
            ))
            context.setStrokeColor(CGColor(
                red: accent.red,
                green: accent.green,
                blue: accent.blue,
                alpha: effect.rippleOpacity
            ))
            context.setLineWidth(effect.rippleLineWidth)
            context.strokeEllipse(in: CGRect(
                x: pressTip.x - effect.rippleRadius,
                y: pressTip.y - effect.rippleRadius,
                width: effect.rippleRadius * 2,
                height: effect.rippleRadius * 2
            ))
            context.restoreGState()
        }

        if let artworkPlacement {
            context.concatenate(artworkPlacement.transform)
            context.draw(artworkPlacement.image, in: artworkPlacement.rect)
        }
        context.restoreGState()
    }

    /// Strokes on the screen content: through the same viewport and card
    /// clip as the source pixels, with widths that scale with the zoom.
    private func drawInk(sourceTime: TimeInterval, editorTime: TimeInterval, in context: CGContext) {
        guard let frames = ink?.frames(at: sourceTime), !frames.isEmpty else { return }
        let drawRect = layout.frameRect(for: viewportFrame(at: editorTime, isPrimaryRecording: true))
        let lineScale = min(drawRect.width, drawRect.height)
        context.saveGState()
        context.addPath(roundedPath(for: layout.cardRect, radius: layout.cardCornerRadius))
        context.clip()
        context.translateBy(x: 0, y: canvasSize.height)
        context.scaleBy(x: 1, y: -1)
        for frame in frames {
            let points = frame.points.map {
                CGPoint(x: drawRect.minX + $0.x * drawRect.width,
                        y: drawRect.minY + $0.y * drawRect.height)
            }
            RecordingInkPath.draw(points, oval: frame.stroke.fittedOval == true && frame.pointCount == frame.stroke.points.count,
                                      marker: frame.stroke.markerNumber, color: frame.stroke.color,
                                  opacity: frame.opacity, width: frame.stroke.width * lineScale, bounds: drawRect, in: context)
        }
        context.restoreGState()
    }

    private func drawKeystrokeCaption(at time: TimeInterval, in context: CGContext) {
        guard let keystrokeTimeline,
              let caption = keystrokeTimeline.frame(at: time) else {
            return
        }

        let metrics = KeystrokeCaptionMetrics(cardHeight: layout.cardRect.height)
        let font = Self.captionFont(size: metrics.fontSize)
        let (modifierText, keyText) = KeystrokeCaptionMetrics.text(for: caption)

        let text = NSMutableAttributedString()
        if !modifierText.isEmpty {
            text.append(NSAttributedString(string: modifierText, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                    CGColor(gray: 1, alpha: KeystrokeCaptionMetrics.modifierAlpha)
            ]))
        }
        text.append(NSAttributedString(string: keyText, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                CGColor(gray: 1, alpha: 1)
        ]))

        let line = CTLineCreateWithAttributedString(text)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        guard textWidth > 0 else { return }

        let pillSize = CGSize(
            width: textWidth + metrics.paddingHorizontal * 2,
            height: ascent + descent + metrics.paddingVertical * 2
        )
        let origin = metrics.pillOrigin(
            pillSize: pillSize,
            cardRect: layout.cardRect,
            placement: keystrokePlacement
        )
        let pillRect = flipped(CGRect(origin: origin, size: pillSize))

        context.saveGState()
        context.setAlpha(CGFloat(caption.opacity))
        context.translateBy(x: pillRect.midX, y: pillRect.midY)
        context.scaleBy(x: CGFloat(caption.scale), y: CGFloat(caption.scale))
        context.translateBy(x: -pillRect.midX, y: -pillRect.midY)

        let radius = min(metrics.cornerRadius, pillRect.height / 2)
        context.addPath(CGPath(
            roundedRect: pillRect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ))
        context.setFillColor(CGColor(gray: 0, alpha: KeystrokeCaptionMetrics.backgroundAlpha))
        context.fillPath()

        context.textMatrix = .identity
        context.textPosition = CGPoint(
            x: pillRect.minX + metrics.paddingHorizontal,
            y: pillRect.midY - (ascent - descent) / 2
        )
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func drawSubtitleBar(at time: TimeInterval, in context: CGContext) {
        guard let subtitleTimeline,
              let text = subtitleTimeline.text(at: time) else {
            return
        }

        let metrics = SubtitleBarMetrics(canvasSize: canvasSize, style: subtitleStyle)
        let maximumTextWidth = metrics.maximumTextWidth(canvasWidth: canvasSize.width)

        // On narrow canvases the text wraps into centered lines rather
        // than shrinking into a full-width sliver; the font only scales
        // down when even the maximum line count can't hold it.
        var fontSize = metrics.fontSize
        var wrappedLines: [CTLine] = []
        for _ in 0..<3 {
            let font = Self.captionFont(size: fontSize)
            let attributed = subtitleAttributedText(plainText: text, at: time, font: font)
            wrappedLines = Self.wrapLines(attributed, width: maximumTextWidth)
            if wrappedLines.count <= SubtitleBarMetrics.maximumLineCount || fontSize <= 11 {
                break
            }
            fontSize *= CGFloat(SubtitleBarMetrics.maximumLineCount) / CGFloat(wrappedLines.count)
        }
        guard !wrappedLines.isEmpty else { return }

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let lineWidths = wrappedLines.map {
            CGFloat(CTLineGetTypographicBounds($0, &ascent, &descent, &leading))
        }
        guard let widestLine = lineWidths.max(), widestLine > 0 else { return }
        let lineAdvance = (ascent + descent) * SubtitleBarMetrics.lineSpacingFactor
        let textHeight = ascent + descent + lineAdvance * CGFloat(wrappedLines.count - 1)

        let barSize = CGSize(
            width: widestLine + metrics.paddingHorizontal * 2,
            height: textHeight + metrics.paddingVertical * 2
        )
        let barCenterY = canvasSize.height * CGFloat(subtitleStyle.clampedVerticalPosition)
        let origin = CGPoint(
            x: canvasSize.width / 2 - barSize.width / 2,
            y: barCenterY - barSize.height / 2
        )
        let barRect = flipped(CGRect(origin: origin, size: barSize))

        context.saveGState()
        let radius = min(metrics.cornerRadius, barRect.height / 2)
        context.addPath(CGPath(
            roundedRect: barRect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ))
        context.setFillColor(CGColor(gray: 0, alpha: SubtitleBarMetrics.backgroundAlpha))
        context.fillPath()

        context.textMatrix = .identity
        // The CG context is bottom-up, so the first wrapped line sits at
        // the top of the bar and subsequent lines step downward.
        let firstBaseline = barRect.maxY - metrics.paddingVertical - ascent
        for (index, wrappedLine) in wrappedLines.enumerated() {
            context.textPosition = CGPoint(
                x: barRect.midX - lineWidths[index] / 2,
                y: firstBaseline - lineAdvance * CGFloat(index)
            )
            CTLineDraw(wrappedLine, context)
        }
        context.restoreGState()
    }

    /// Word-wraps an attributed string into CTLines within a width.
    private static func wrapLines(
        _ attributed: NSAttributedString,
        width: CGFloat
    ) -> [CTLine] {
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(
            rect: CGRect(x: 0, y: 0, width: max(24, width), height: 100_000),
            transform: nil
        )
        let frame = CTFramesetterCreateFrame(
            framesetter,
            CFRange(location: 0, length: attributed.length),
            path,
            nil
        )
        return (CTFrameGetLines(frame) as? [CTLine]) ?? []
    }

    /// The bar's text: karaoke-colored words when word timings exist and
    /// the style asks for them, the plain cue text otherwise. Colors match
    /// StudioSubtitleBarView exactly.
    private func subtitleAttributedText(
        plainText: String,
        at time: TimeInterval,
        font: CTFont
    ) -> NSAttributedString {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

        guard subtitleStyle.highlightsSpokenWord,
              let karaokeTimeline,
              let karaokeLine = karaokeTimeline.line(at: time),
              !karaokeLine.words.isEmpty else {
            return NSAttributedString(string: plainText, attributes: [
                fontKey: font,
                colorKey: CGColor(gray: 1, alpha: 1)
            ])
        }

        let text = NSMutableAttributedString()
        for (index, word) in karaokeLine.words.enumerated() {
            let color: CGColor
            if index == karaokeLine.activeIndex {
                color = SubtitleBarMetrics.karaokeAccent
            } else if index < karaokeLine.spokenCount {
                color = CGColor(gray: 1, alpha: 1)
            } else {
                color = CGColor(gray: 1, alpha: SubtitleBarMetrics.karaokeUpcomingAlpha)
            }
            text.append(NSAttributedString(
                string: index > 0 ? " \(word)" : word,
                attributes: [fontKey: font, colorKey: color]
            ))
        }
        return text
    }

    private static func captionFont(size: CGFloat) -> CTFont {
        let descriptor = NSFont.systemFont(ofSize: size, weight: .semibold).fontDescriptor
        let rounded = descriptor.withDesign(.rounded) ?? descriptor
        return CTFontCreateWithFontDescriptor(rounded as CTFontDescriptor, size, nil)
    }

    private func artwork(
        for pointer: PointerFrame,
        in timeline: PointerTimeline
    ) -> (image: CGImage, anchor: CGPoint, aspectRatio: CGFloat, intrinsicScale: CGFloat)? {
        if let resolved = timeline.artwork(id: pointer.artworkID),
           let image = artworkImage(for: resolved) {
            return (
                image,
                resolved.normalizedAnchor,
                resolved.aspectRatio,
                resolved.intrinsicScale
            )
        }
        return nil
    }

    private func artworkImage(for artwork: PointerArtwork) -> CGImage? {
        if let cached = artworkImageCache[artwork.artworkID] {
            return cached
        }
        guard let source = CGImageSourceCreateWithData(artwork.imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        artworkImageCache[artwork.artworkID] = image
        return image
    }

    /// Layout rects use a top-left origin; CoreGraphics draws bottom-up.
    private func flipped(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX,
            y: canvasSize.height - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    private func roundedPath(for rect: CGRect, radius: CGFloat) -> CGPath {
        let flippedRect = flipped(rect)
        let boundedRadius = min(radius, min(flippedRect.width, flippedRect.height) / 2)
        guard boundedRadius > 0.5 else { return CGPath(rect: flippedRect, transform: nil) }
        return CGPath(
            roundedRect: flippedRect,
            cornerWidth: boundedRadius,
            cornerHeight: boundedRadius,
            transform: nil
        )
    }

    private static func makeImage(from pixelBuffer: CVPixelBuffer, colorSpace: CGColorSpace) -> CGImage? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: base,
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }
        return context.makeImage()
    }

    private static func renderBackdrop(
        canvasSize: CGSize,
        layout: RecordingStudioLayout,
        style: RecordingStudioStyle,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: Int(canvasSize.width),
            height: Int(canvasSize.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        let canvasRect = CGRect(origin: .zero, size: canvasSize)

        switch style.background {
        case .none:
            context.setFillColor(CGColor(gray: 0.04, alpha: 1))
            context.fill(canvasRect)
        case .solid(let color):
            context.setFillColor(CGColor(
                colorSpace: colorSpace,
                components: [color.red, color.green, color.blue, color.alpha]
            ) ?? CGColor(gray: 0, alpha: 1))
            context.fill(canvasRect)
        case .gradient(let gradient):
            let cgColors = gradient.colors.map { color in
                CGColor(
                    colorSpace: colorSpace,
                    components: [color.red, color.green, color.blue, color.alpha]
                ) ?? CGColor(gray: 0, alpha: 1)
            }
            if let cgGradient = CGGradient(
                colorsSpace: colorSpace,
                colors: cgColors as CFArray,
                locations: nil
            ) {
                // UnitPoint has a top-left origin; the context is bottom-up.
                let start = CGPoint(
                    x: gradient.startPoint.x * canvasSize.width,
                    y: canvasSize.height - gradient.startPoint.y * canvasSize.height
                )
                let end = CGPoint(
                    x: gradient.endPoint.x * canvasSize.width,
                    y: canvasSize.height - gradient.endPoint.y * canvasSize.height
                )
                context.drawLinearGradient(cgGradient, start: start, end: end, options: [
                    .drawsBeforeStartLocation,
                    .drawsAfterEndLocation
                ])
            }
        case .customWallpaper(let wallpaper):
            if let source = CGImageSourceCreateWithURL(wallpaper.url as CFURL, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, [
                   kCGImageSourceShouldCache: false
               ] as CFDictionary) {
                let imageSize = CGSize(width: image.width, height: image.height)
                let scale = max(canvasSize.width / imageSize.width, canvasSize.height / imageSize.height)
                let fillSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
                let fillRect = CGRect(
                    x: (canvasSize.width - fillSize.width) / 2,
                    y: (canvasSize.height - fillSize.height) / 2,
                    width: fillSize.width,
                    height: fillSize.height
                )
                context.draw(image, in: fillRect)
            } else {
                context.setFillColor(CGColor(gray: 0.04, alpha: 1))
                context.fill(canvasRect)
            }
        }

        // Card shadow: static, so it lives in the backdrop. Only the shadow:
        // the card's own shape would show through its antialiased edge.
        if style.shadow > 0.01, style.usesVideoFrame {
            let minDimension = min(canvasSize.width, canvasSize.height)
            let blur = minDimension * 0.045 * style.shadow
            let cardRect = CGRect(
                x: layout.cardRect.minX,
                y: canvasSize.height - layout.cardRect.maxY,
                width: layout.cardRect.width,
                height: layout.cardRect.height
            )
            let radius = min(layout.cardCornerRadius, min(cardRect.width, cardRect.height) / 2)
            let path = radius > 0.5
                ? CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                : CGPath(rect: cardRect, transform: nil)

            castShadow(
                of: path,
                in: context,
                offset: CGSize(width: 0, height: -blur * 0.35),
                blur: blur,
                color: CGColor(gray: 0, alpha: 0.55 * style.shadow)
            )
        }

        return context.makeImage()
    }

    /// Casts `path`'s shadow without drawing `path`. Filling the shape to
    /// get its shadow leaves the shape too, and its antialiased edge shows
    /// through the screen or camera composited over it as a dark outline.
    /// The shape is filled off to the left of everything visible and the
    /// shadow offset back by the same distance, so only the shadow lands.
    private static func castShadow(
        of path: CGPath,
        in context: CGContext,
        offset: CGSize,
        blur: CGFloat,
        color: CGColor
    ) {
        let visible = context.boundingBoxOfClipPath
        let shape = path.boundingBoxOfPath
        guard !shape.isNull, !visible.isNull else { return }
        let shift = (shape.maxX - visible.minX + 2).rounded(.up)
        // The fill moves in user space, but shadow offsets are in base space,
        // which for these bitmap contexts is device space.
        let back = CGSize(width: shift, height: 0).applying(context.userSpaceToDeviceSpaceTransform)
        context.saveGState()
        context.translateBy(x: -shift, y: 0)
        context.setShadow(
            offset: CGSize(width: offset.width + back.width, height: offset.height + back.height),
            blur: blur,
            color: color
        )
        context.addPath(path)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fillPath()
        context.restoreGState()
    }
}
