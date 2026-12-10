import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum RecordingAgentPromptWriter {
    enum ExportError: LocalizedError {
        case invalidMovie
        case invalidCrop
        case unavailableFrame(Double)
        case jpegFailed

        var errorDescription: String? {
            switch self {
            case .invalidMovie: "The rendered recording could not be read."
            case .invalidCrop: "The recording crop doesn't contain a whole pixel."
            case .unavailableFrame(let time): "No matching frame could be extracted at \(RecordingAgentPromptPlan.timestamp(time))."
            case .jpegFailed: "A recording still could not be saved."
            }
        }
    }

    /// A moment's still and strip, as the JPEGs the folder gets.
    struct Rendered: Sendable {
        let still: Data
        let strip: (data: Data, span: ClosedRange<Double>)?
        let stripOmittedForRedaction: Bool

        init(still: CGImage, strip: (image: CGImage, span: ClosedRange<Double>)?, stripOmittedForRedaction: Bool = false) throws {
            // With a strip beside it, the still needn't be near-lossless; this kept an 89 s, 26-moment export at 12 MB.
            self.still = try jpegData(still, quality: 0.7)
            // About 0.3 MB a strip with UI text still readable.
            self.strip = try strip.map { (try jpegData($0.image, quality: 0.5), $0.span) }
            self.stripOmittedForRedaction = stripOmittedForRedaction
        }
    }

    /// Moments with the same time and focus look the same in one recording's stills and strips.
    static func renderKey(_ moment: RecordingAgentPromptPlan.Moment) -> String {
        "\(moment.time)|" + (moment.focus.map { "\($0.x),\($0.y)" } ?? "")
    }

    /// The master's stills and strips for `plan`'s moments, ahead of `write`, so the moments
    /// the input log gives render while speech is still being transcribed. Stops when cancelled.
    @concurrent
    static func prerender(plan: RecordingAgentPromptPlan, master: URL, redactions: [RecordingRedaction] = [],
                          crop: CGRect? = nil) async -> [String: Rendered] {
        guard let frames = await MasterFrames(url: master, redactions: redactions, crop: crop) else { return [:] }
        defer {
            frames.generator.cancelAllCGImageGeneration()
            frames.stillGenerator.cancelAllCGImageGeneration()
        }
        var rendered: [String: Rendered] = [:]
        for moment in plan.moments where !Task.isCancelled {
            rendered[renderKey(moment)] = try? await frames.rendered(moment, plan: plan)
        }
        return rendered
    }

    /// `master` is the unedited screen recording; with it, each moment also
    /// gets a strip of frames around it. Stills come from the edited `movie`,
    /// or, with none, from the master, marked like the strips, or from
    /// `prerendered` when it has the moment. A managed export keeps its path on replacement.
    @concurrent
    static func write(movie: URL?, plan: RecordingAgentPromptPlan, to directory: URL, name: String? = nil, master: URL? = nil,
                      redactions: [RecordingRedaction] = [], crop: CGRect? = nil,
                      prerendered: [String: Rendered] = [:],
                      recording: String? = nil, recordingID: FileIdentity? = nil,
                      prepareAttachments: @MainActor @Sendable (URL) async throws -> Void = { _ in },
                      shouldPublish: @MainActor @Sendable () -> Bool = { true },
                      renameDirectory: @Sendable (URL, URL, UInt32) -> POSIXErrorCode? = Self.renameDirectory,
                      progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        try Task.checkCancellation()
        guard let directoryID = FileIdentity(directory) else { throw CocoaError(.fileWriteNoPermission) }
        var edited: (generator: AVAssetImageGenerator, duration: Double, frameDuration: Double)?
        if let movie {
            let asset = AVURLAsset(url: movie)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0,
                  let track = try await asset.loadTracks(withMediaType: .video).first else { throw ExportError.invalidMovie }
            let rate = try await track.load(.nominalFrameRate)
            let frameDuration = rate.isFinite && rate > 0 ? 1 / Double(rate) : 1 / 30
            guard abs(duration - plan.duration) <= max(frameDuration * 2, 0.1) else { throw ExportError.invalidMovie }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1920, height: 1920)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = CMTime(seconds: frameDuration, preferredTimescale: 60_000)
            edited = (generator, duration, frameDuration)
        }
        defer { edited?.generator.cancelAllCGImageGeneration() }

        let staging = directory.appendingPathComponent(".agent-prompt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard let stagingID = FileIdentity(staging) else { throw CocoaError(.fileWriteUnknown) }
        defer { discard(staging, ownedBy: stagingID) }
        let stills = staging.appendingPathComponent("stills", isDirectory: true)
        try FileManager.default.createDirectory(at: stills, withIntermediateDirectories: false)
        let strips = staging.appendingPathComponent("strips", isDirectory: true)
        // With an edited movie, a master that can't be read only costs the strips.
        var masterFrames: MasterFrames?
        if let master { masterFrames = await MasterFrames(url: master, redactions: redactions, crop: crop) }
        defer {
            masterFrames?.generator.cancelAllCGImageGeneration()
            masterFrames?.stillGenerator.cancelAllCGImageGeneration()
        }
        guard edited != nil || masterFrames != nil else { throw ExportError.invalidMovie }
        var frameTimes: [Double?] = []
        var stripSpans: [ClosedRange<Double>?] = []
        var omittedForRedaction: Set<Int> = []
        var stripsOmittedForRedaction: Set<Int> = []
        for (index, moment) in plan.moments.enumerated() {
            try Task.checkCancellation()
            let rendered: Rendered
            if let edited {
                let requested = min(moment.time, max(0, edited.duration - edited.frameDuration))
                let frame = try await edited.generator.image(at: CMTime(seconds: requested, preferredTimescale: 60_000))
                let actual = frame.actualTime.seconds
                guard actual.isFinite, actual >= 0, actual < edited.duration,
                      abs(actual - requested) <= edited.frameDuration + 0.001 else { throw ExportError.unavailableFrame(moment.time) }
                let strip: (image: CGImage, span: ClosedRange<Double>)?
                let stripFailed: Bool
                do {
                    strip = try await masterFrames?.strip(for: moment, plan: plan)
                    stripFailed = false
                } catch is RecordingRedactionError {
                    strip = nil
                    stripFailed = true
                }
                rendered = try Rendered(still: frame.image, strip: strip, stripOmittedForRedaction: stripFailed)
                frameTimes.append(actual)
            } else {
                var master = prerendered[renderKey(moment)]
                if master == nil {
                    do {
                        master = try await masterFrames?.rendered(moment, plan: plan)
                    } catch is RecordingRedactionError {
                        // Fail closed: omit any frame whose redaction could not be applied.
                        omittedForRedaction.insert(index)
                        frameTimes.append(nil)
                        stripSpans.append(nil)
                        progress(Double(index + 1) / Double(plan.moments.count))
                        continue
                    }
                }
                guard let master else { throw ExportError.unavailableFrame(moment.time) }
                rendered = master
                frameTimes.append(moment.time)
            }
            try Task.checkCancellation()
            try rendered.still.write(to: stills.appendingPathComponent(RecordingAgentPromptPlan.stillName(index)))
            if let strip = rendered.strip {
                try FileManager.default.createDirectory(at: strips, withIntermediateDirectories: true)
                try strip.data.write(to: strips.appendingPathComponent(RecordingAgentPromptPlan.stillName(index)))
                stripSpans.append(strip.span)
            } else {
                if rendered.stripOmittedForRedaction { stripsOmittedForRedaction.insert(index) }
                stripSpans.append(nil)
            }
            progress(Double(index + 1) / Double(plan.moments.count))
        }
        try plan.markdown(frameTimes: frameTimes, strips: stripSpans, sourceStills: edited == nil,
                          sourceCropped: crop != nil,
                          omittedForRedaction: omittedForRedaction, stripsOmittedForRedaction: stripsOmittedForRedaction)
            .write(to: staging.appendingPathComponent("prompt.md"), atomically: true, encoding: .utf8)
        if let logs = plan.logs {
            try logs.text(timeline: plan.timeline)
                .write(to: staging.appendingPathComponent(RecordingAppLogs.exportFileName), atomically: true, encoding: .utf8)
        }
        try await prepareAttachments(staging)
        try Task.checkCancellation()
        return try await MainActor.run {
            try Task.checkCancellation()
            guard shouldPublish() else { throw AgentApprovalEnded() }
            guard FileIdentity(directory) == directoryID, FileIdentity(staging) == stagingID
            else { throw CocoaError(.fileWriteNoPermission) }
            let time = Date.now
            func mark(_ destination: URL) throws {
                let ownership = Ownership(folderID: stagingID, recordingID: recordingID, leaf: destination.lastPathComponent,
                                          title: plan.title, recording: recording ?? plan.title, time: time)
                try JSONEncoder().encode(ownership).write(to: staging.appendingPathComponent(ownershipName), options: .atomic)
            }
            func noteLatest(_ destination: URL) throws {
                if recordingID != nil {
                    try recordLatest(destination, title: plan.title, recording: recording ?? plan.title, time: time)
                }
            }
            if let recordingID, let (_, ownership) = ownedExports(in: directory)
                .filter({ $0.1.recordingID == recordingID }).max(by: { $0.1.time < $1.1.time }) {
                let prior = directory.appendingPathComponent(ownership.leaf, isDirectory: true)
                try mark(prior)
                try replace(staging, id: stagingID, at: prior, prior: ownership.folderID, renameDirectory: renameDirectory) {
                    try noteLatest(prior)
                }
                return prior
            }
            let stem = safeName(name ?? "Recording")
            for number in 1...10_000 {
                let leaf = stem + (number == 1 ? "" : "_\(number)") + folderSuffix
                let destination = directory.appendingPathComponent(leaf, isDirectory: true)
                try mark(destination)
                do {
                    try install(staging, at: destination, renameDirectory: renameDirectory)
                } catch let error as POSIXError where error.code == .EEXIST {
                    continue
                }
                do { try noteLatest(destination) }
                catch { discard(destination, ownedBy: stagingID); throw error }
                return destination
            }
            throw CocoaError(.fileWriteFileExists)
        }
    }

    private static func renameDirectory(_ from: URL, _ to: URL, _ flags: UInt32) -> POSIXErrorCode? {
        guard renamex_np(from.path, to.path, flags) != 0 else { return nil }
        return POSIXErrorCode(rawValue: errno) ?? .EIO
    }

    private static func install(_ staging: URL, at destination: URL,
                                renameDirectory: (URL, URL, UInt32) -> POSIXErrorCode?) throws {
        guard let error = renameDirectory(staging, destination, UInt32(RENAME_EXCL)) else { return }
        guard error == .ENOTSUP else { throw POSIXError(error) }
        // Some volumes lack RENAME_EXCL. Claim an empty directory before renaming over it.
        guard mkdir(destination.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let claim = FileIdentity(destination)
        guard rename(staging.path, destination.path) == 0 else {
            let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            if let claim, FileIdentity(destination) == claim { rmdir(destination.path) }
            throw failure
        }
    }

    private static func replace(_ staging: URL, id: FileIdentity, at destination: URL, prior: FileIdentity,
                                renameDirectory: (URL, URL, UInt32) -> POSIXErrorCode?, finish: () throws -> Void) throws {
        guard FileIdentity(destination) == prior else { throw CocoaError(.fileWriteFileExists) }
        if let error = renameDirectory(staging, destination, UInt32(RENAME_SWAP)) {
            guard error == .ENOTSUP else { throw POSIXError(error) }
            let backup = staging.deletingLastPathComponent().appendingPathComponent(".agent-prompt-previous-\(UUID().uuidString)")
            try install(destination, at: backup, renameDirectory: renameDirectory)
            do {
                guard FileIdentity(backup) == prior else { throw CocoaError(.fileWriteFileExists) }
                try install(staging, at: destination, renameDirectory: renameDirectory)
                do { try finish() }
                catch { discard(destination, ownedBy: id); throw error }
            } catch {
                try? install(backup, at: destination, renameDirectory: renameDirectory)
                throw error
            }
            discard(backup, ownedBy: prior)
            return
        }
        do {
            guard FileIdentity(staging) == prior, FileIdentity(destination) == id
            else { throw CocoaError(.fileWriteFileExists) }
            try finish()
        } catch {
            if FileIdentity(destination) == id { _ = renameDirectory(staging, destination, UInt32(RENAME_SWAP)) }
            throw error
        }
        discard(staging, ownedBy: prior)
    }

    private static func discard(_ folder: URL, ownedBy id: FileIdentity) {
        guard FileIdentity(folder) == id else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    static let folderSuffix = "_agent-prompt"

    /// A date name anyone can type: the Library's date title puts U+202F before AM (sd-xq68).
    static func folderStem(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        return formatter.string(from: date)
    }

    /// A visible filename stem without path separators or control characters.
    static func safeName(_ name: String) -> String {
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
            .joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = safe.drop(while: { $0 == "." }).trimmingCharacters(in: .whitespacesAndNewlines)
        // Bound UTF-8 bytes so a Unicode title plus the numbered suffix fits a filename.
        let prefix = String(decoding: visible.utf8.prefix(210), as: UTF8.self)
        return prefix.isEmpty ? "Recording" : prefix
    }

    /// The filesystem assigns this identity, and a title or package copy cannot supply it.
    struct FileIdentity: Codable, Hashable {
        enum Kind { case directory, regularFile }

        let volume: String
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int

        init?(_ url: URL, as kind: Kind = .directory) {
            var info = stat()
            let mode = kind == .directory ? S_IFDIR : S_IFREG
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == mode else { return nil }
            volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? String(info.st_dev)
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    struct Ownership: Codable, Equatable {
        let folderID: FileIdentity
        let recordingID: FileIdentity?
        let leaf: String
        let title: String
        let recording: String
        let time: Date
    }

    private static let ownershipName = ".sukusho-agent-prompt-v1.json"

    static func ownership(of folder: URL) -> Ownership? {
        guard let folderID = FileIdentity(folder),
              let data = try? RecordingSidecarQuarantine.readBounded(at: folder.appendingPathComponent(ownershipName), limit: 64 * 1024),
              let ownership = try? JSONDecoder().decode(Ownership.self, from: data),
              ownership.folderID == folderID, ownership.leaf == folder.lastPathComponent else { return nil }
        return ownership
    }

    static func ownedExports(in directory: URL) -> [(URL, Ownership)] {
        guard FileIdentity(directory) != nil else { return [] }
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return folders.compactMap { folder in ownership(of: folder).map { (folder, $0) } }
    }

    /// Moves the recording's prompt folder to the Trash; where it went, nil when it isn't the recording's or didn't move.
    @discardableResult
    static func retire(_ folder: URL, for recordingID: FileIdentity, trash: (URL) throws -> URL? = { url in
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination.map { $0 as URL }
    }) -> URL? {
        guard ownership(of: folder)?.recordingID == recordingID else { return nil }
        return try? trash(folder)
    }

    /// `~/Agent Prompts`, without creating it.
    static func directoryURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Agent Prompts", isDirectory: true)
    }

    /// `~/Agent Prompts`, where every export goes; owner-only, since prompts hold screen content.
    static func centralDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        let directory = directoryURL(home: home)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard FileIdentity(directory) != nil else { throw CocoaError(.fileWriteNoPermission) }
        // An existing folder may have been made with other permissions.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        return directory
    }

    /// The newest export, which Rex's Insert Sukusho Prompt action types into the focused pane.
    struct Latest: Codable, Equatable {
        var path: String
        var title: String
        var recording: String
        var time: Date
        var readLine: String?

        enum CodingKeys: String, CodingKey {
            case path, title, recording, time
            case readLine = "read_line"
        }
    }

    static func latest(in directory: URL) -> Latest? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? RecordingSidecarQuarantine.readBounded(at: directory.appendingPathComponent("latest.json"), limit: 64 * 1024) else { return nil }
        return try? decoder.decode(Latest.self, from: data)
    }

    static func markdown(in folder: URL) -> String? {
        guard let data = try? RecordingSidecarQuarantine.readBounded(at: folder.appendingPathComponent("prompt.md"), limit: 16 * 1024 * 1024),
              let markdown = String(data: data, encoding: .utf8),
              markdown.hasPrefix(RecordingAgentPromptPlan.evidencePreamble) else { return nil }
        return markdown
    }

    static func managedOwnership(of folder: URL, in directory: URL) -> Ownership? {
        guard FileIdentity(directory) != nil,
              folder.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path
        else { return nil }
        return ownership(of: folder)
    }

    static func evidenceOwnership(of folder: URL, in directory: URL) -> Ownership? {
        guard let ownership = managedOwnership(of: folder, in: directory), markdown(in: folder) != nil else { return nil }
        return ownership
    }

    /// Writes `latest.json` beside `folder`, replacing it in one step so a reader never sees half a file.
    static func recordLatest(_ folder: URL, title: String, recording: String, time: Date = Date()) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(Latest(path: folder.path, title: title, recording: recording, time: time,
                                  readLine: RecordingAgentPromptPlan.readLine(folder)))
            .write(to: folder.deletingLastPathComponent().appendingPathComponent("latest.json"), options: .atomic)
    }

    private static func jpegData(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ExportError.jpegFailed
        }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw ExportError.jpegFailed }
        return data as Data
    }

    /// Source frames with the edit's crop and active redactions. Redaction must succeed
    /// before a frame is cropped or saved.
    struct MasterFrames {
        let generator: AVAssetImageGenerator
        /// For whole-frame stills: decodes at most 1920 px, not a full 6K frame.
        let stillGenerator: AVAssetImageGenerator
        let size: CGSize
        let frameDuration: Double
        let redactions: [RecordingRedaction]
        let crop: CGRect?
        let ciContext: CIContext

        init?(url: URL, redactions: [RecordingRedaction] = [], crop: CGRect? = nil) async {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let natural = try? await track.load(.naturalSize),
                  let transform = try? await track.load(.preferredTransform) else { return nil }
            let size = natural.applying(transform)
            guard size.width != 0, size.height != 0 else { return nil }
            self.size = CGSize(width: abs(size.width), height: abs(size.height))
            let rate = (try? await track.load(.nominalFrameRate)) ?? 0
            frameDuration = rate.isFinite && rate > 0 ? 1 / Double(rate) : 1 / 60
            self.redactions = redactions
            self.crop = crop
            ciContext = CIContext(options: [.cacheIntermediates: false])
            func exact(_ maximum: CGSize) -> AVAssetImageGenerator {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = maximum
                // Exactly the frame on screen at each time; any tolerance lets a keyframe from earlier stand in.
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                return generator
            }
            generator = exact(.zero)
            stillGenerator = exact(CGSize(width: 1920, height: 1920))
        }

        /// Round inwards so a crop edge never retains a source pixel from outside the selection.
        private func permittedPixels(in size: CGSize) throws -> CGRect {
            guard let crop else { return CGRect(origin: .zero, size: size) }
            let pixels = RecordingAgentPromptPlan.cropPixels(crop, in: size)
            guard !pixels.isEmpty else { throw ExportError.invalidCrop }
            return pixels
        }

        private func redact(_ frame: CGImage, editorTime: Double, actualSourceTime: Double, timeline: RecordingClipTimeline) throws -> CGImage {
            guard !redactions.isEmpty else { return frame }
            for region in redactions { try region.validate() }
            let active = redactions.filter {
                $0.covers(editorTime: editorTime, frameDuration: frameDuration, timeline: timeline)
                    || (actualSourceTime.isFinite && actualSourceTime < $0.end && actualSourceTime + frameDuration > $0.start)
            }
            guard !active.isEmpty else { return frame }
            return try RecordingRedactionFilter.apply(active, to: frame, context: ciContext)
        }

        /// A 4-column grid of the moment's strip times, each cropped to 720 × 450 pt
        /// of a 2x screen around the moment's focus and drawn at half size, with the
        /// pointer ringed, the pen's strokes drawn in and the edited time in a corner.
        /// Nil if no frame came back. Throws `RecordingRedactionError` if a frame cannot be redacted.
        func strip(for moment: RecordingAgentPromptPlan.Moment, plan: RecordingAgentPromptPlan) async throws
            -> (image: CGImage, span: ClosedRange<Double>)? {
            let times = plan.stripTimes(for: moment)
            guard let first = times.first, let last = times.last,
                  !plan.timeline.hasImportedClips || times.allSatisfy({ plan.timeline.isPrimaryRecording(at: $0) })
            else { return nil }
            let bounds = try permittedPixels(in: size)
            let cropSize = CGSize(width: min(bounds.width, 1440), height: min(bounds.height, 900))
            let focus = moment.focus ?? CGPoint(x: 0.5, y: 0.5)
            let crop = CGRect(x: min(max(focus.x * size.width - cropSize.width / 2, bounds.minX), bounds.maxX - cropSize.width).rounded(.down),
                              y: min(max(focus.y * size.height - cropSize.height / 2, bounds.minY), bounds.maxY - cropSize.height).rounded(.down),
                              width: cropSize.width, height: cropSize.height).integral
            let scale = min(1, 720 / crop.width)
            let cell = CGSize(width: (crop.width * scale).rounded(), height: (crop.height * scale).rounded())
            let columns = min(4, times.count), rows = (times.count + columns - 1) / columns
            guard let context = CGContext(data: nil, width: Int(cell.width) * columns, height: Int(cell.height) * rows,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.setFillColor(CGColor(gray: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
            let ink = RecordingInkTimeline(strokes: plan.ink)
            var drewFrame = false
            for (index, time) in times.enumerated() {
                // Rows run top to bottom; Core Graphics counts from the bottom.
                let cellRect = CGRect(x: CGFloat(index % columns) * cell.width,
                                      y: CGFloat(rows - 1 - index / columns) * cell.height,
                                      width: cell.width, height: cell.height)
                let source = plan.timeline.sourceTime(at: time)
                if let extracted = try? await generator.image(at: CMTime(seconds: source, preferredTimescale: 60_000)) {
                    let frame = try redact(extracted.image, editorTime: time, actualSourceTime: extracted.actualTime.seconds, timeline: plan.timeline)
                    if let cropped = frame.cropping(to: crop) {
                        context.draw(cropped, in: cellRect)
                        drewFrame = true
                    }
                }
                drawMarks(at: source, crop: crop, scale: scale, in: cellRect, ink: ink, plan: plan, context: context)
                Self.label(RecordingAgentPromptPlan.timestamp(time), in: cellRect, context: context)
                context.setStrokeColor(CGColor(gray: 1, alpha: 1))
                context.setLineWidth(2)
                context.stroke(cellRect)
            }
            guard drewFrame, let image = context.makeImage() else { return nil }
            return (image, first...last)
        }

        /// A moment's still and strip; nil if no still came back.
        func rendered(_ moment: RecordingAgentPromptPlan.Moment, plan: RecordingAgentPromptPlan) async throws -> Rendered? {
            guard let still = try await still(for: moment, plan: plan) else { return nil }
            let strip: (image: CGImage, span: ClosedRange<Double>)?
            let stripFailed: Bool
            do {
                strip = try await self.strip(for: moment, plan: plan)
                stripFailed = false
            } catch is RecordingRedactionError {
                strip = nil
                stripFailed = true
            }
            return try Rendered(still: still, strip: strip, stripOmittedForRedaction: stripFailed)
        }

        /// The whole frame at a moment, at most 1920 px on its long side, marked like a strip.
        func still(for moment: RecordingAgentPromptPlan.Moment, plan: RecordingAgentPromptPlan) async throws -> CGImage? {
            guard !plan.timeline.hasImportedClips || plan.timeline.isPrimaryRecording(at: moment.time) else { return nil }
            let source = plan.timeline.sourceTime(at: moment.time)
            let reader = crop == nil ? stillGenerator : generator
            guard let extracted = try? await reader.image(at: CMTime(seconds: source, preferredTimescale: 60_000)) else { return nil }
            let frame = try redact(extracted.image, editorTime: moment.time, actualSourceTime: extracted.actualTime.seconds, timeline: plan.timeline)
            let bounds = try permittedPixels(in: size)
            let image: CGImage
            if crop != nil {
                guard let cropped = frame.cropping(to: bounds) else { throw ExportError.invalidCrop }
                image = cropped
            } else { image = frame }
            let scale = min(1, 1920 / max(bounds.width, bounds.height))
            let rect = CGRect(x: 0, y: 0, width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
            guard let context = CGContext(data: nil, width: Int(rect.width), height: Int(rect.height),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: rect)
            drawMarks(at: source, crop: bounds, scale: scale, in: rect,
                      ink: RecordingInkTimeline(strokes: plan.ink), plan: plan, context: context)
            return context.makeImage()
        }

        /// The pen's strokes as far as drawn and as faded, as Studio shows them, then the pointer's ring,
        /// for the part of the frame in `crop` drawn into `cell` at `scale`.
        private func drawMarks(at source: Double, crop: CGRect, scale: CGFloat, in cell: CGRect, ink: RecordingInkTimeline,
                               plan: RecordingAgentPromptPlan, context: CGContext) {
            for frame in ink.frames(at: source) {
                let points = frame.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
                context.saveGState()
                context.clip(to: cell)
                context.translateBy(x: cell.minX - crop.minX * scale, y: cell.maxY + crop.minY * scale)
                context.scaleBy(x: scale, y: -scale)
                RecordingInkPath.draw(points, oval: frame.stroke.fittedOval == true && frame.pointCount == frame.stroke.points.count,
                                      marker: frame.stroke.markerNumber, color: frame.stroke.color, opacity: frame.opacity,
                                      width: frame.stroke.width * min(size.width, size.height), bounds: CGRect(origin: .zero, size: size), in: context)
                context.restoreGState()
            }
            guard let pointer = plan.pointerPosition(at: source, frameDuration: frameDuration) else { return }
            let x = pointer.x * size.width - crop.minX, y = pointer.y * size.height - crop.minY
            guard (0..<crop.width).contains(x), (0..<crop.height).contains(y) else { return }
            let ring = CGRect(x: cell.minX + x * scale - 9, y: cell.maxY - y * scale - 9, width: 18, height: 18)
            context.setStrokeColor(CGColor(gray: 1, alpha: 1))
            context.setLineWidth(5)
            context.strokeEllipse(in: ring)
            context.setStrokeColor(CGColor(red: 1, green: 0.1, blue: 0.1, alpha: 1))
            context.setLineWidth(2.5)
            context.strokeEllipse(in: ring)
        }

        private static func label(_ text: String, in cell: CGRect, context: CGContext) {
            let size = max(9, (cell.height * 0.045).rounded())
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
            ]))
            let bounds = CTLineGetTypographicBounds(line, nil, nil, nil)
            let box = CGRect(x: cell.minX + 4, y: cell.maxY - 4 - size * 1.4, width: bounds + size * 0.8, height: size * 1.4)
            context.setFillColor(CGColor(gray: 0, alpha: 0.65))
            context.fill(box)
            context.textPosition = CGPoint(x: box.minX + size * 0.4, y: box.minY + size * 0.35)
            CTLineDraw(line, context)
        }
    }
}
