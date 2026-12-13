import AppKit
import Foundation
import ImageIO
import SwiftUI
import Testing

struct LibraryLogicTests {
    @MainActor @Test func bareClipboardMarksContrastWithTheTextWell() throws {
        for theme in AppTheme.builtIns {
            let scheme: ColorScheme = theme.isDark ? .dark : .light
            let well = theme.card.textWell.color
            let swatches = HStack(spacing: 0) {
                well
                CardMark.kindSymbol.background(well)
            }
            .frame(width: 20, height: 10)
            .environment(\.colorScheme, scheme)
            let bitmap = NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: swatches).cgImage))
            func luminance(at x: Int) throws -> Float {
                let pixel = try #require(bitmap.colorAt(x: x, y: 5))
                let color = Color(nsColor: pixel).resolve(in: EnvironmentValues())
                return 0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
            }
            let face = try luminance(at: 5)
            let mark = try luminance(at: 15)
            #expect((max(face, mark) + 0.05) / (min(face, mark) + 0.05) >= 3)
            #expect(scheme == .light ? mark < face : mark > face)
        }
    }

    @Test func cachedShadowMatchesItsRoundedRectangleAfterResizing() {
        for width: CGFloat in [220, 314, 140, 220] {
            let bounds = CGRect(x: 2, y: 3, width: width, height: width - 30)
            for inset: CGFloat in [0, 1, 8, 10] {
                let radius = LibraryCardDensity(width: width).cornerRadius
                let shadow = LibraryShadowShape(inset: inset, radius: radius)
                let shape = RoundedRectangle(cornerRadius: radius, style: .circular).inset(by: inset)
                #expect(shadow.path(in: bounds) == shape.path(in: bounds))
            }
        }
    }

    @Test func stockCardDepthFollowsPointerAndDeletion() {
        let resting = LibraryCardDepth(hovering: false, pressed: false, deleting: false)
        let hover = LibraryCardDepth(hovering: true, pressed: false, deleting: false)
        let press = LibraryCardDepth(hovering: true, pressed: true, deleting: false)
        let deleting = LibraryCardDepth(hovering: true, pressed: true, deleting: true)
        #expect([resting.lift, hover.lift, press.lift, deleting.lift] == [0, -1, 0.5, 1])
        #expect([resting.lowerLip, hover.lowerLip, press.lowerLip] == [2, 2, 0.5])
        #expect([resting.lowerLipOpacity, press.lowerLipOpacity, deleting.lowerLipOpacity] == [1, 1, 0])
        #expect([resting.upperLipOpacity, hover.upperLipOpacity, press.upperLipOpacity, deleting.upperLipOpacity] == [1, 1, 0, 0])
        // The resting card is the one Classic has always drawn (scripts/check-classic-render.sh).
        #expect(resting.contact == .init(offset: 4, blur: 5, inset: 1))
        #expect(resting.key == .init(offset: 16, blur: 28, inset: 8))
        #expect(hover.contact == .init(offset: 5, blur: 6, inset: 1, strength: 1.05))
        #expect(hover.key == .init(offset: 20, blur: 34, inset: 8, strength: 1.05))
        #expect(press.contact == .init(offset: 2, blur: 3, inset: 1) && press.usesPressedShadow)
        #expect(press.key == .init(offset: 10, blur: 20, inset: 8, strength: 0.6))
        #expect(deleting.contact.strength == 0 && deleting.key.strength == 0)
        // Selected: raised above the rest and the hovered card, hovered or not; a press still presses it (sd-vr2g).
        let selected = LibraryCardDepth(hovering: true, pressed: false, deleting: false, selected: true)
        #expect(selected == .selected && LibraryCardDepth(hovering: false, pressed: false, deleting: false, selected: true) == .selected)
        #expect(LibraryCardDepth(hovering: true, pressed: true, deleting: false, selected: true) == .pressed)
        #expect(selected.lift == -2 && selected.lowerLip == 2)
        #expect(selected.contact == .init(offset: 6, blur: 7, inset: 1, strength: 1.2))
        #expect(selected.key == .init(offset: 22, blur: 38, inset: 8, strength: 1.4))
    }

    /// A click glides: no state adds or removes a layer, and each layer keeps its inset (which doesn't animate),
    /// so press, release, hover and deselection only change numbers SwiftUI can interpolate (the owner,
    /// 2026-12-10: "When you click the cards the animation it very rough").
    @Test func cardDepthStatesShareEveryLayer() {
        let states: [LibraryCardDepth] = [.resting, .hovering, .selected, .pressed, .deleting]
        #expect(Set(states.map(\.key.inset)).count == 1 && Set(states.map(\.contact.inset)).count == 1)
        #expect(states.allSatisfy { $0.key.blur > 0 && $0.contact.blur > 0 })
        // Raised, higher than hover, with a shadow lighter than the 2.2x it had (owner: "a bit to dark").
        #expect(LibraryCardDepth.selected.lift < LibraryCardDepth.hovering.lift)
        #expect(LibraryCardDepth.hovering.lift < LibraryCardDepth.resting.lift)
        #expect(LibraryCardDepth.selected.key.strength < 2.2 && LibraryCardDepth.selected.contact.strength < 2.2)
        #expect(LibraryCardDepth.selected.key.strength > LibraryCardDepth.hovering.key.strength)
    }

    /// The surface mounts every shadow and lip in every state and springs between them; Chip moves as the others
    /// do instead of a black press fill. Read from the source, since the surface needs the app's theme to render.
    @Test func cardSurfaceNeverMountsLayersByState() throws {
        let source = try String(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Screendrop/LibraryGridCard.swift"), encoding: .utf8)
        let surface = try #require(source.range(of: "struct LibraryCardSurface")).upperBound
        let end = try #require(source.range(of: "nonisolated struct CardPaper", range: surface ..< source.endIndex)).lowerBound
        let body = source[surface ..< end]
        for conditional in ["if let key = depth", "if let contact = depth", "if let offset = depth", "if depth !=",
                            "if selected, contrast", "&& pressed {", "edge == nil ? depth.lift", ".easeOut(duration: 0.12), value: depth"] {
            #expect(!body.contains(conditional), "LibraryCardSurface still has \(conditional)")
        }
        #expect(body.contains(".animation(reduceMotion ? nil : depth.arrival, value: depth)"))
    }

    /// Springs, so a mouse-up that lands mid-press carries on from the press's velocity; the press itself has no
    /// overshoot, and nothing is the 0.12 s ease-out that restarted from rest.
    @Test func cardDepthArrivesOnSprings() {
        #expect(LibraryCardDepth.pressed.arrival == .spring(duration: 0.16, bounce: 0))
        for state: LibraryCardDepth in [.resting, .hovering, .selected, .deleting] {
            #expect(state.arrival == .spring(duration: 0.22, bounce: 0.08))
        }
    }

    @Test func clipboardKindSymbolsKeepTheirSpokenNames() {
        for (kind, word, symbol): (LibraryClipKind, String, String) in [
            (.text, "text", "textformat"), (.code, "code", "chevron.left.forwardslash.chevron.right"), (.link, "link", "link")
        ] {
            #expect(kind.rawValue == word)
            #expect(kind.symbol == symbol)
        }
    }

    @Test func cardsUseTheCloudAndContentSlotsForTheirKind() {
        let url = "https://example.invalid/clip"
        func upload(_ kind: String) -> CloudUpload {
            CloudUpload(id: "clip", url: url, title: nil, filename: "Example", mediaType: kind, size: nil,
                        duration: kind == "video" ? 61 : nil, createdAt: .now, views: nil, thumbnailUrl: nil)
        }
        let screenshot = LibraryCardMarks(captureLink: nil, upload: nil, tall: true, recordingLength: nil)
        #expect(screenshot.cloud == .unshared && screenshot.content == [.tall])
        let recording = LibraryCardMarks(captureLink: url, upload: nil, tall: false, recordingLength: "1:01")
        #expect(recording.cloud == .shared && recording.content == [.duration("1:01")])
        #expect(LibraryCardMarks(upload: upload("video"), tall: false, localLength: nil).content == recording.content)
        var gallery = upload("gallery")
        gallery.galleryItemIDs = ["a", "b"]
        #expect(LibraryCardMarks(upload: gallery, tall: false, localLength: nil).content == [.gallery(2)])
        var file = upload("file")
        #expect(LibraryCardMarks(upload: file, tall: false, localLength: nil).cloud == .shared)
        file.requestId = "request"
        let received = LibraryCardMarks(upload: file, tall: false, localLength: nil)
        #expect(received.cloud == .received && received.content.isEmpty)
        for (kind, body, title, mark): (ClipboardEntryKind, String, String, LibraryCardMarks.Pill?) in [
            (.text, "let x = 42", "let x = 42", .kind(.code)),
            (.text, "https://example.org/path/end", "example.org/end", .kind(.link)),
            (.text, "#FBCA44", "#FBCA44", nil), (.text, "Meeting notes", "Meeting notes", .kind(.text)),
            (.snippet, "Greeting\nBody", "Greeting", nil), (.files, "/tmp/Notes.pdf", "Notes.pdf", nil),
            (.image, "", "1440 × 900", nil)
        ] {
            var clip = ClipboardEntry(id: "fixture", kind: kind, text: body, title: nil, imageURL: nil, libraryPath: nil,
                byteSize: 0, pixelWidth: 1440, pixelHeight: 900, sourceBundleID: nil, isRemote: false, firstCopiedAt: .now,
                lastCopiedAt: .now, timesCopied: 1, pinnedAt: .now)
            #expect(ClipboardList.gridTitle(of: clip) == title)
            let marks = LibraryCardMarks(clip: clip, upload: nil)
            #expect(marks.cloud == nil && marks.content == [mark].compactMap { $0 })
            clip.cloudLinks = [url]
            #expect(LibraryCardMarks(clip: clip, upload: nil).cloud == .shared)
        }
    }

    @Test func narrowVerticalCropsAreNotTreatedAsTallCaptures() {
        #expect(!TallCapture.isTall(width: 213, height: 1667))
        #expect(!TallCapture.isTall(width: 349, height: 2000))
        #expect(!TallCapture.isTall(width: 350, height: 875))
        #expect(TallCapture.isTall(width: 350, height: 876))
        #expect(TallCapture.isTall(width: 364, height: 4859))
        #expect(TallCapture.isTall(width: 1058, height: 3402))
    }

    /// A picture whose top square is red over green, with blue below it, as a file a card would decode.
    private func tallSource(width: Int, height: Int, orientation: Int = 1, checkerboard: Bool = false) throws -> CGImageSource {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        func fill(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, from top: Int, to bottom: Int) {
            context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
            context.fill(CGRect(x: 0, y: height - bottom, width: width, height: bottom - top))
        }
        fill(0, 0, 1, from: 0, to: height)
        fill(1, 0, 0, from: 0, to: width / 2)
        fill(0, 1, 0, from: width / 2, to: width)
        if checkerboard {
            let pixels = try #require(context.data).assumingMemoryBound(to: UInt32.self)
            let stride = context.bytesPerRow / 4
            for y in 0..<width { for x in 0..<width { pixels[y * stride + x] = (x + y).isMultiple(of: 2) ? 0 : .max } }
        }
        let data = NSMutableData()
        let file = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(file, try #require(context.makeImage()),
                                   [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(file))
        return try #require(CGImageSourceCreateWithData(data, [kCGImageSourceShouldCache: false] as CFDictionary))
    }

    @Test(arguments: [
        (700, 9000, 640, 640),    // long and narrow: as sharp as the card asks
        (1270, 15000, 640, 635),  // too many pixels to read whole: every 2nd
        (2600, 7000, 640, 640), (2600, 7000, 320, 320),
        (400, 1200, 640, 400),    // never enlarged
    ]) func tallCardShowsTheTopSquareAtTheCardsSize(width: Int, height: Int, card: Int, side: Int) throws {
        let square = try #require(TallCapture.topSquare(of: tallSource(width: width, height: height), width: card))
        #expect(square.width == side && square.height == side)
        let bitmap = NSBitmapImageRep(cgImage: square)
        let top = try #require(bitmap.colorAt(x: side / 2, y: 2)), bottom = try #require(bitmap.colorAt(x: side / 2, y: side - 3))
        #expect(top.redComponent > 0.9 && top.greenComponent < 0.1 && top.blueComponent < 0.1)
        #expect(bottom.greenComponent > 0.9 && bottom.redComponent < 0.1 && bottom.blueComponent < 0.1)
    }

    @Test func tallCardBlendsFineDetailInsteadOfSkippingIt() throws {
        let source = try tallSource(width: 1300, height: 3400, checkerboard: true)
        let bitmap = NSBitmapImageRep(cgImage: try #require(TallCapture.topSquare(of: source, width: 320)))
        for x in stride(from: 10, to: 310, by: 7) {
            let level = try #require(bitmap.colorAt(x: x, y: 150)).redComponent
            #expect(level > 0.3 && level < 0.7)
        }
    }

    @Test func tallCardTurnsARotatedPhotoUpright() throws {
        // Turned half round: the file's bottom, blue, is the picture's top.
        let source = try tallSource(width: 700, height: 2100, orientation: 3)
        let bitmap = NSBitmapImageRep(cgImage: try #require(TallCapture.topSquare(of: source, width: 320)))
        #expect(try #require(bitmap.colorAt(x: 100, y: 5)).blueComponent > 0.9)
    }

    @Test func imageGridTitleUsesItsNameThenDescriptionThenDimensions() {
        func title(_ name: String?, _ description: String?, width: Int = 1440, height: Int = 900) -> String {
            var clip = ClipboardEntry(id: "image", kind: .image, text: nil, title: name, imageURL: nil,
                libraryPath: nil, byteSize: 0, pixelWidth: width, pixelHeight: height, sourceBundleID: nil,
                isRemote: false, firstCopiedAt: .now, lastCopiedAt: .now, timesCopied: 1, pinnedAt: nil)
            clip.modelTitle = description
            return ClipboardList.gridTitle(of: clip)
        }
        #expect(title("My screenshot", "Inbox") == "My screenshot")
        #expect(title(nil, "Inbox") == "Inbox")
        #expect(title(" ", nil) == "1440 × 900")
        #expect(title(nil, nil, width: 0, height: 0) == "Image")
    }

    @Test func cloudMediaRevisionSurvivesListingAndKeysPreviewRequests() throws {
        let data = Data("""
        {"uploads":[{"id":"abcd1234","url":"https://share.example.invalid/abcd1234","filename":"clip.mp4","mediaType":"video","createdAt":"2026-10-15T00:00:00Z","mediaKey":"uploads/abcd1234/media-new"}]}
        """.utf8)
        var upload = try #require(CloudUploadList.decode(data).uploads.first)
        #expect(upload.mediaKey == "uploads/abcd1234/media-new")
        let url = try #require(CloudPreviewCache.mediaURL(for: upload))
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "v", value: upload.mediaKey)])
        upload.mediaKey = nil
        #expect(CloudPreviewCache.mediaURL(for: upload)?.query == nil)
    }

    @Test func cloudPreviewReusesOnlyTheMatchingCachedRevision() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let directory = folder.appendingPathComponent("abcd1234")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let movie = directory.appendingPathComponent("clip.mp4")
        try Data("synthetic masked movie".utf8).write(to: movie)
        try "new-media".write(to: directory.appendingPathComponent(".media-key"), atomically: true, encoding: .utf8)
        var upload = CloudUpload(id: "abcd1234", url: "https://example.invalid/abcd1234", title: nil, filename: "clip.mp4",
            mediaType: "video", size: nil, duration: nil, createdAt: .distantPast, views: nil, thumbnailUrl: nil, mediaKey: "new-media")
        let cache = CloudPreviewCache(folder: folder, limit: 1024)
        let result = try await cache.file(for: upload)
        #expect(result.resolvingSymlinksInPath() == movie.resolvingSymlinksInPath())
        #expect(try Data(contentsOf: result) == Data("synthetic masked movie".utf8))
        upload.mediaKey = "replacement-media"
        #expect(try cache.cachedFile(for: upload) == nil)
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("legacy unredacted movie".utf8).write(to: movie)
        #expect(try cache.cachedFile(for: upload) == nil)
        #expect(!FileManager.default.fileExists(atPath: movie.path))
    }

    @Test func aDownloadedReceivedFileBecomesTheCachedCopyOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let downloaded = folder.appendingPathComponent("Report.pdf")
        try Data("synthetic received file".utf8).write(to: downloaded)
        let upload = CloudUpload(id: "recv1234", url: "https://example.invalid/recv1234", title: nil, filename: "Report.pdf",
            mediaType: "file", size: nil, duration: nil, createdAt: .distantPast, views: nil, thumbnailUrl: nil, requestId: "req1")
        let cache = CloudPreviewCache(folder: folder.appendingPathComponent("cache"), limit: 1024)
        #expect(try cache.cachedFile(for: upload, touching: false) == nil)
        try cache.adopt(downloaded, for: upload)
        let cached = try #require(try cache.cachedFile(for: upload, touching: false))
        #expect(cached.pathExtension == "pdf")
        #expect(try Data(contentsOf: cached) == Data("synthetic received file".utf8))
        #expect(try cached.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        // A second download doesn't replace the copy Quick Look may be showing.
        try Data("second download".utf8).write(to: downloaded)
        try cache.adopt(downloaded, for: upload)
        #expect(try Data(contentsOf: cached) == Data("synthetic received file".utf8))
    }

    @Test func aPreviouslyCachedReceivedFileIsQuarantinedBeforePreview() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let directory = folder.appendingPathComponent("recv1234")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("plain text".utf8).write(to: directory.appendingPathComponent("Note.txt"))
        let upload = CloudUpload(id: "recv1234", url: "https://example.invalid/recv1234", title: nil, filename: "Note.txt",
            mediaType: "file", size: nil, duration: nil, createdAt: .distantPast, views: nil, thumbnailUrl: nil, requestId: "req1")
        let file = try await CloudPreviewCache(folder: folder, limit: 1024).file(for: upload)
        #expect(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
    }

    @Test func replacementOnlyTargetsTheConfiguredWorker() {
        let base = "https://share.example.invalid"
        #expect(CloudUploadList.replacementID(of: base + "/abcd1234", workerBase: base) == "abcd1234")
        for link in ["https://other.invalid/abcd1234", "http://share.example.invalid/abcd1234",
                     base + ":8443/abcd1234", base + "/api/upload/abcd1234", base + "/../abcd1234",
                     base + "/bad%2Fid", base + "/", "not a link"] {
            #expect(CloudUploadList.replacementID(of: link, workerBase: base) == nil)
        }
        #expect(CloudUploadList.replacementID(of: nil, workerBase: base) == nil)
    }

    /// A comment on a shared file shows a document while its upload isn't listed, as a like does.
    @Test func commentRowStandInSaysWhatWasCommentedOn() {
        func comment(_ mediaType: String) -> CloudComment {
            CloudComment(id: "a", uploadId: "u", authorName: "Fixture", authorAvatar: nil, text: "test", timestamp: nil,
                         createdAt: .distantPast, upload: .init(title: nil, filename: "report.pdf", mediaType: mediaType,
                                                               shareUrl: "https://example.invalid/u", expiresAt: nil))
        }
        #expect(comment("file").placeholderSymbol == "doc")
        #expect(comment("video").placeholderSymbol == "video")
        #expect(comment("image").placeholderSymbol == "photo")
    }

    private func comment(_ id: String, second: TimeInterval) -> CloudComment {
        CloudComment(id: id, uploadId: "fixture", authorName: "Fixture", authorAvatar: nil,
                     text: "test", timestamp: nil, createdAt: Date(timeIntervalSince1970: second),
                     upload: .init(title: nil, filename: "test.png", mediaType: "image",
                                   shareUrl: "https://example.invalid/fixture", expiresAt: nil))
    }

    @Test func watermarkDistinguishesSameSecondIDs() throws {
        let a = comment("a", second: 1), b = comment("b", second: 2), c = comment("c", second: 2)
        let mark = try #require(FeedWatermark.reading([a, b], after: nil))
        #expect(!mark.isUnread(a) && !mark.isUnread(b))
        #expect(mark.isUnread(c))
        #expect(mark.isUnread(comment("d", second: 3)))
        let both = try #require(FeedWatermark.reading([c], after: mark))
        #expect(both.ids == ["b", "c"])
        #expect(!both.isUnread(b) && !both.isUnread(c))
    }

    @Test func watermarkNeverMovesBackAndSurvivesStorage() throws {
        #expect(FeedWatermark.reading([CloudComment](), after: nil) == nil)
        let mark = try #require(FeedWatermark.reading([comment("b", second: 2)], after: nil))
        #expect(FeedWatermark.reading([comment("a", second: 1)], after: mark) == mark)
        #expect(FeedWatermark.reading([CloudComment](), after: mark) == mark)
        let stored = try JSONDecoder().decode(FeedWatermark.self, from: JSONEncoder().encode(mark))
        #expect(stored == mark && !stored.isUnread(comment("b", second: 2)))
    }

    private func like(_ id: String, second: TimeInterval) -> CloudLike {
        CloudLike(id: id, uploadId: "fixture", createdAt: Date(timeIntervalSince1970: second),
                  upload: .init(title: nil, filename: "test.png", mediaType: "image",
                                shareUrl: "https://example.invalid/fixture", expiresAt: nil))
    }

    @Test func watermarkReadsLikesLikeComments() throws {
        let a = like("a", second: 1), b = like("b", second: 2), c = like("c", second: 2)
        let mark = try #require(FeedWatermark.reading([a, b], after: nil))
        #expect(!mark.isUnread(a) && !mark.isUnread(b))
        #expect(mark.isUnread(c) && mark.isUnread(like("d", second: 3)))
        #expect(FeedWatermark.reading([like("e", second: 1)], after: mark) == mark)
        let stored = try JSONDecoder().decode(FeedWatermark.self, from: JSONEncoder().encode(mark))
        #expect(stored == mark && !stored.isUnread(b))
    }

    @Test func likePageDecodesTheSpecShape() throws {
        let data = Data(#"""
        {"likes":[
          {"id":"lk_b","uploadId":"up1","createdAt":"2026-10-09T05:55:30Z",
           "upload":{"title":null,"filename":"shot.png","mediaType":"image","shareUrl":"https://example.invalid/up1","expiresAt":null}},
          {"id":"lk_a","uploadId":"up2","createdAt":"2026-10-09T05:55:30Z",
           "upload":{"title":"Demo","filename":"clip.mov","mediaType":"video","shareUrl":"https://example.invalid/up2","expiresAt":"2026-11-01T00:00:00Z"}},
          {"id":"lk_c","uploadId":"up3","createdAt":"2026-10-09T05:50:00Z",
           "upload":{"title":"","filename":"x.png","mediaType":"image","shareUrl":"https://example.invalid/up3","expiresAt":null}}
        ],"next":500}
        """#.utf8)
        let page = try CloudLikeList.decode(data)
        #expect(page.next == 500)
        #expect(page.likes.map(\.uploadName) == ["shot.png", "Demo", "x.png"])
        #expect(page.likes.map(\.isVideo) == [false, true, false])
        #expect(page.likes[0].createdAt == Date(timeIntervalSince1970: 1_791_525_330))
        let empty = try CloudLikeList.decode(Data(#"{"likes":[],"next":null}"#.utf8))
        #expect(empty.likes.isEmpty && empty.next == nil)
    }

    /// Bug 20: a like on a shared file reads as a file, not a screenshot, in its line and its thumbnail's stand-in.
    @Test func likeRowSaysWhatWasLiked() {
        func like(_ mediaType: String) -> CloudLike {
            CloudLike(id: "a", uploadId: "u", createdAt: .distantPast, upload: .init(
                title: nil, filename: "report.pdf", mediaType: mediaType, shareUrl: "https://example.invalid/u", expiresAt: nil))
        }
        #expect(like("file").kindLine == "File · Share page")
        #expect(like("video").kindLine == "Recording · Share page")
        #expect(like("image").kindLine == "Screenshot · Share page")
        #expect(like("file").placeholderSymbol == "doc")
        #expect(like("video").placeholderSymbol == "video")
        #expect(like("image").placeholderSymbol == "photo")
    }

    @Test func likeRequestAndShareLink() throws {
        let request = try #require(CloudLikeList.request(workerBase: "https://example.invalid", token: "t0k", offset: 500))
        #expect(request.url?.absoluteString == "https://example.invalid/api/likes?limit=500&offset=500")
        #expect(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == "Bearer t0k")
        #expect(CloudLikeList.request(workerBase: "not a url", token: "t", offset: 0) == nil)
        func link(_ shareUrl: String) -> URL? {
            CloudLikeList.shareLink(for: CloudLike(id: "a", uploadId: "u", createdAt: .distantPast, upload: .init(
                title: nil, filename: "test.png", mediaType: "image", shareUrl: shareUrl, expiresAt: nil)))
        }
        #expect(link("https://example.invalid/u")?.absoluteString == "https://example.invalid/u")
        #expect(link("javascript:alert(1)") == nil)
        #expect(link("file:///etc/hosts") == nil)
        #expect(link("https://") == nil)
    }

    @Test func uploadPagingKeepsFirstOccurrenceWhenOffsetsShift() throws {
        func row(_ id: Int, title: String = "first") -> String {
            #"{"id":"up\#(id)","url":"https://example.invalid/\#(id)","filename":"test.png","title":"\#(title)","mediaType":"image","createdAt":"2026-10-09T00:00:00Z"}"#
        }
        func page(_ rows: [String]) throws -> [CloudUpload] {
            try CloudUploadList.decode(Data(("{\"uploads\":[" + rows.joined(separator: ",") + "]}").utf8)).uploads
        }
        let first = try page((0..<500).map { row($0) })
        let second = try page([row(499, title: "repeated")] + (500..<1000).map { row($0) })
        let listed = CloudUploadList.deduplicated(first + second)
        #expect(listed.count == 1000)
        #expect(listed.map(\.id) == (0..<1000).map { "up\($0)" })
        #expect(listed[499].title == "first")
    }

    @Test func uploadDedupePreservesUniqueAndEmptyLists() throws {
        #expect(CloudUploadList.deduplicated([]).isEmpty)
        let data = Data(#"{"uploads":[{"id":"a","url":"https://example.invalid/a","filename":"test.png","mediaType":"image","createdAt":"2026-10-09T00:00:00Z"}]}"#.utf8)
        let uploads = try CloudUploadList.decode(data).uploads
        #expect(CloudUploadList.deduplicated(uploads) == uploads)
    }

    @Test func tagMatchesRankExactPrefixThenContainsStably() {
        let tags = ["Onboarding", "Design", "Long note", "On", "Bug", "online"]
        #expect(CaptureTagField.matches("on", in: tags) == ["On", "Onboarding", "online", "Long note"])
        #expect(CaptureTagField.matches("  ON \n", in: tags) == ["On", "Onboarding", "online", "Long note"])
        #expect(CaptureTagField.matches("de", in: tags) == ["Design"])
    }

    @Test func tagMatchesEmptyAndAbsentQueries() {
        let tags = ["Onboarding", "Design", "Long note", "On", "Bug", "online"]
        #expect(CaptureTagField.matches("", in: tags) == tags)
        #expect(CaptureTagField.matches(" \n", in: tags) == tags)
        #expect(CaptureTagField.matches("zzz", in: tags).isEmpty)
        #expect(CaptureTagField.matches("on", in: []).isEmpty)
    }

    @Test func libraryUploadProgressClampsAndSwitchesToFinishingLabel() {
        let zero = LibraryUploadProgress(progress: 0, title: "Uploading…")
        #expect(zero.fraction == 0 && zero.label == "Uploading…")
        let mid = LibraryUploadProgress(progress: 0.427, title: "Uploading…")
        #expect(mid.fraction == 0.427 && mid.label == "Uploading…")
        // 99% still has bytes on the wire; "Finishing upload…" waits for raw progress >= 1.
        let almost = LibraryUploadProgress(progress: 0.99, title: "Uploading…")
        #expect(almost.fraction == 0.99 && almost.label == "Uploading…")
        let done = LibraryUploadProgress(progress: 1.0, title: "Uploading…")
        #expect(done.fraction == 0.99 && done.label == "Finishing upload…")
        let over = LibraryUploadProgress(progress: 1.2, title: "Uploading…")
        #expect(over.fraction == 0.99 && over.label == "Finishing upload…")
        let neg = LibraryUploadProgress(progress: -0.5, title: "Uploading…")
        #expect(neg.fraction == 0 && neg.label == "Uploading…")
        let nan = LibraryUploadProgress(progress: .nan, title: "Uploading…")
        #expect(nan.fraction == 0 && nan.label == "Uploading…")
    }

    @Test func statFileMetadataMatchesFoundationResourceValuesBitForBit() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("shot.png")
        let payload = Data("synthetic capture bytes".utf8)
        try payload.write(to: file)
        // Give the target a distinct older modification date than a symlink pointing at it.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: file.path)

        let meta = try #require(ScreendropStorage.fileMetadata(at: file))
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let expectedDate = try #require(values.contentModificationDate)
        #expect(meta.size == Int64(payload.count))
        #expect(meta.size == Int64(try #require(values.fileSize)))
        #expect(meta.modified == expectedDate)
        #expect(meta.modified.timeIntervalSince1970 == expectedDate.timeIntervalSince1970)
        #expect(ScreendropStorage.fileMetadata(at: folder.appendingPathComponent("missing.png")) == nil)

        // A valid symlink must match Foundation's link timestamp (not the target's) and pass requireTarget.
        let link = folder.appendingPathComponent("linked-shot.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linkMeta = try #require(ScreendropStorage.fileMetadata(at: link, requireTarget: true))
        let linkValues = try link.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let expectedLinkDate = try #require(linkValues.contentModificationDate)
        #expect(linkMeta.modified != expectedDate)
        #expect(linkMeta.modified == expectedLinkDate)
        #expect(linkMeta.modified.timeIntervalSince1970 == expectedLinkDate.timeIntervalSince1970)
        #expect(linkMeta.size == Int64(try #require(linkValues.fileSize)))

        // A broken symlink is ignored when target existence is required.
        let broken = folder.appendingPathComponent("broken.png")
        try FileManager.default.createSymbolicLink(at: broken, withDestinationURL: folder.appendingPathComponent("gone.png"))
        #expect(ScreendropStorage.fileMetadata(at: broken, requireTarget: true) == nil)
    }

    @Test func recordingsPageWordingUsesRecordings() {
        #expect(CaptureLibraryFilter.recordings.searchPrompt == "Search recordings")
        #expect(CaptureLibraryFilter.recordings.countLabel(for: 0) == "0 recordings")
        #expect(CaptureLibraryFilter.recordings.countLabel(for: 1) == "1 recording")
        #expect(CaptureLibraryFilter.recordings.countLabel(for: 11) == "11 recordings")

        for filter in [CaptureLibraryFilter.all, .screenshots] {
            #expect(filter.searchPrompt == "Search captures")
            #expect(filter.countLabel(for: 0) == "0 captures")
            #expect(filter.countLabel(for: 1) == "1 capture")
            #expect(filter.countLabel(for: 11) == "11 captures")
        }
    }

    @MainActor @Test func libraryPageLayoutKeepsChoicePerPageAndSeedsFromLegacySetting() throws {
        // Fresh defaults: every page starts in Grid and toggles independently.
        let freshSuite = "LibraryPageLayoutStore-fresh-\(UUID().uuidString)"
        let freshDefaults = try #require(UserDefaults(suiteName: freshSuite))
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }

        let fresh = LibraryPageLayoutStore(defaults: freshDefaults)
        #expect(!fresh.showsList(for: "kind.all"))
        #expect(!fresh.showsList(for: "clipboard"))
        #expect(!fresh.showsList(for: "saved"))

        // Unchanged write leaves storage untouched.
        fresh.setShowsList(false, for: "clipboard")
        #expect(freshDefaults.dictionary(forKey: LibraryPageLayoutStore.storageKey) == nil)

        fresh.setShowsList(true, for: "clipboard")
        #expect(fresh.showsList(for: "clipboard"))
        #expect(!fresh.showsList(for: "kind.all"))
        #expect(!fresh.showsList(for: "saved"))

        let freshReloaded = LibraryPageLayoutStore(defaults: freshDefaults)
        #expect(freshReloaded.showsList(for: "clipboard"))
        #expect(!freshReloaded.showsList(for: "kind.all"))
        #expect(!freshReloaded.showsList(for: "saved"))

        // Legacy List setting: every page starts seeded to List until switched on its own.
        let legacySuite = "LibraryPageLayoutStore-legacy-\(UUID().uuidString)"
        let legacyDefaults = try #require(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(true, forKey: LibraryPageLayoutStore.legacyKey)

        let seeded = LibraryPageLayoutStore(defaults: legacyDefaults)
        #expect(seeded.showsList(for: "kind.all"))
        #expect(seeded.showsList(for: "clipboard"))
        #expect(seeded.showsList(for: "saved"))
        #expect(seeded.showsList(for: "tag.Design"))

        seeded.setShowsList(false, for: "kind.all")
        #expect(!seeded.showsList(for: "kind.all"))
        #expect(seeded.showsList(for: "clipboard"))
        #expect(seeded.showsList(for: "saved"))
        #expect(seeded.showsList(for: "tag.Design"))

        let seededReloaded = LibraryPageLayoutStore(defaults: legacyDefaults)
        #expect(!seededReloaded.showsList(for: "kind.all"))
        #expect(seededReloaded.showsList(for: "clipboard"))
        #expect(seededReloaded.showsList(for: "saved"))

        seededReloaded.setShowsList(true, for: "kind.all")
        #expect(seededReloaded.showsList(for: "kind.all"))
    }
}
