import AppKit
import ImageIO
import SwiftUI
import Synchronization
import Testing
import UniformTypeIdentifiers

/// Glass (the theme plan's step 2): frosted cards and macOS's own glass over a picture, Classic's colours underneath.
struct GlassThemeTests {
    /// Everything Glass doesn't frost is Classic's, so windows it doesn't touch, and Reduce Transparency and Increase
    /// Contrast, draw exactly as Classic. Glass Dark reverses its card marks (dark fill, light glyphs).
    @Test func glassFrostsOverAPictureAndKeepsClassicsColoursUnderneath() throws {
        for (glass, classic) in [(AppTheme.glassLight, AppTheme.classicLight), (.glassDark, .classicDark)] {
            #expect(glass.isDark == classic.isDark)
            #expect(glass.chrome.glass, "\(glass.id)")
            #expect(glass.chrome.background == classic.chrome.background && glass.chrome.panel == classic.chrome.panel)
            #expect(glass.ink == classic.ink, "\(glass.id)")
            #expect(glass.marks == (glass.isDark ? .glassDark : classic.marks), "\(glass.id)")
            #expect(glass.ground.workspace == classic.ground.workspace, "\(glass.id)")
            #expect(glass.card.face == classic.card.face && glass.card.well == classic.card.well, "\(glass.id)")
            #expect(glass.card.textWell == classic.card.textWell, "\(glass.id)")
            let frost = try #require(glass.card.recipe.frost, "\(glass.id)")
            #expect(frost.material == .regular, "\(glass.id): a standard material, never Liquid Glass per card")
            #expect(frost.rim == .white(opacity: 0), "\(glass.id): Glass cards carry no resting border")
            let backdrop = try #require(glass.ground.backdrop, "\(glass.id)")
            #expect(backdrop.blur > 0, "\(glass.id)")
        }
    }

    /// Glass Dark reverses card badges and pills (dark ground, light glyphs/text), while Glass Light, Classic and Chip
    /// keep Classic's light ground with dark glyphs.
    @Test func glassDarkReversesCardMarksAndKeepsContrast() throws {
        let darkMarks = AppTheme.glassDark.marks
        #expect(darkMarks.isDark)
        for theme in AppTheme.builtIns where theme.id != AppTheme.glassDark.id {
            #expect(theme.marks == .classic && !theme.marks.isDark, "\(theme.id)")
        }
        let fill = try #require(darkMarks.fill.nsColor.usingColorSpace(.sRGB))
        let ink = try #require(darkMarks.ink.nsColor.usingColorSpace(.sRGB))
        let idle = try #require(darkMarks.idle.nsColor.usingColorSpace(.sRGB))
        #expect(fill.redComponent < 0.2 && fill.greenComponent < 0.2 && fill.blueComponent < 0.2)
        #expect(ink.redComponent > 0.85 && idle.redComponent > 0.75)

        func luminance(_ colour: NSColor, over bg: Double) -> Double {
            func linear(_ v: CGFloat) -> Double {
                let c = Double(v) * Double(colour.alphaComponent) + bg * (1 - Double(colour.alphaComponent))
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(colour.redComponent) + 0.7152 * linear(colour.greenComponent) + 0.0722 * linear(colour.blueComponent)
        }
        for bg in [0.0, 1.0] {
            let fillL = luminance(fill, over: bg)
            for (name, glyph) in [("ink", ink), ("idle", idle)] {
                let glyphL = luminance(glyph, over: bg)
                let ratio = (max(fillL, glyphL) + 0.05) / (min(fillL, glyphL) + 0.05)
                #expect(ratio >= 4.5, "\(name) over bg \(bg): \(ratio)")
            }
        }
    }

    /// Glass's title-pill ink is softer than full primary ink in both modes while still clearly legible.
    @Test func glassTitleInkIsSoftenedInBothModes() throws {
        let light = try #require(AppTheme.glassTitleInk(dark: false).nsColor.usingColorSpace(.sRGB))
        let dark = try #require(AppTheme.glassTitleInk(dark: true).nsColor.usingColorSpace(.sRGB))
        #expect(light.alphaComponent > 0.5 && light.alphaComponent < 0.85)
        #expect(dark.alphaComponent > 0.55 && dark.alphaComponent < 0.85)
        #expect(light.redComponent < 0.1 && dark.redComponent > 0.9)
    }

    @Test func onlyGlassPaintsAPictureOrTakesMacOSGlass() {
        for theme in AppTheme.builtIns where !theme.id.hasPrefix("glass") {
            #expect(theme.ground.backdrop == nil && !theme.chrome.glass && theme.card.recipe.frost == nil, "\(theme.id)")
        }
    }

    // MARK: - The picture

    /// Only the folders macOS keeps its wallpapers in, both where a picture is named and where its links lead (Astra 5).
    @Test func onlyApplesWallpaperFoldersAreReadUnasked() throws {
        func allowed(_ path: String) -> Bool { GlassPicture.automatic(URL(fileURLWithPath: path)) != nil }
        #expect(allowed("/System/Library/CoreServices/DefaultDesktop.heic"))
        #expect(allowed("/System/Library/Desktop Pictures/Sonoma.heic"))
        #expect(allowed("/Library/Desktop Pictures/Lake.heic"))
        // The one file allowed is that file only, not a name that begins like it (Astra 2-5).
        #expect(!allowed("/System/Library/CoreServices/DefaultDesktop.heic-backup"))
        #expect(!allowed("/Library/ExampleVendor/Marketing.png"))
        #expect(!allowed("/System/Library/CoreServices/Finder.app/Contents/Resources/Finder.icns"))
        #expect(!allowed(NSHomeDirectory() + "/Downloads/photo.heic"))
        #expect(!allowed(NSHomeDirectory() + "/Desktop/photo.jpg"))
        #expect(!allowed("/System/Library/Desktop Pictures/../../../Users/someone/Downloads/photo.heic"))
        // A link inside the folders that leads out of them, and one outside that leads in, are both refused.
        let folder = try temporaryFolder()
        let inside = folder.appendingPathComponent("Inside"), outside = folder.appendingPathComponent("Outside")
        for f in [inside, outside] { try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
        let target = try picture(white: 0.5, in: outside)
        let leadsOut = inside.appendingPathComponent("out.png"), leadsIn = outside.appendingPathComponent("in.png")
        try FileManager.default.createSymbolicLink(at: leadsOut, withDestinationURL: target)
        let insideTarget = try picture(white: 0.25, in: inside)
        try FileManager.default.createSymbolicLink(at: leadsIn, withDestinationURL: insideTarget)
        let roots = [inside.resolvingSymlinksInPath().path + "/", inside.path + "/"]
        #expect(GlassPicture.automatic(insideTarget, in: roots) != nil)
        #expect(GlassPicture.automatic(leadsOut, in: roots) == nil)
        #expect(GlassPicture.automatic(leadsIn, in: roots) == nil)
    }

    /// The first of the picked picture, the desktop picture and Sukusho's own that decodes, exactly (Astra 2), with a
    /// wallpaper folder of the test's own, so no Mac's own wallpapers are needed (Astra 2-6).
    @Test func theFirstPictureThatDecodesIsShown() async throws {
        let folder = try temporaryFolder()
        let wallpapers = folder.appendingPathComponent("Desktop Pictures")
        try FileManager.default.createDirectory(at: wallpapers, withIntermediateDirectories: true)
        let roots = [wallpapers.resolvingSymlinksInPath().path + "/", wallpapers.path + "/"]
        let picked = try picture(white: 0.5, in: folder)
        let corrupt = folder.appendingPathComponent("not-a-picture.png")
        try Data("plain text, not a PNG".utf8).write(to: corrupt)
        let gone = folder.appendingPathComponent("gone.png").path
        let own = GlassPicture.ownPicture(dark: false)
        let desktop = try picture(white: 0.25, in: wallpapers)
        // In the wallpaper folder, so allowed, but it doesn't decode.
        let undecodableDesktop = wallpapers.appendingPathComponent("Wallpaper.madesktop")
        try Data("a descriptor, not a picture".utf8).write(to: undecodableDesktop)
        func shown(_ path: String, _ desktop: URL?, dark: Bool = false) async -> URL {
            await GlassPicture.resolve(picked: path, desktop: desktop, dark: dark, roots: roots).url
        }

        #expect(await shown(picked.path, desktop) == picked)
        #expect(await shown(corrupt.path, nil) == own)
        #expect(await shown(gone, nil) == own)
        #expect(await shown(corrupt.path, desktop) == desktop)
        #expect(await shown("", undecodableDesktop) == own)
        #expect(await shown(corrupt.path, undecodableDesktop, dark: true) == GlassPicture.ownPicture(dark: true))
        // A desktop picture outside the wallpaper folders is never read, even when it decodes, until Wallpaper is chosen,
        // and then only from a folder a pick asked macOS about.
        #expect(await shown("", picked) == own)
        #expect(await GlassPicture.resolve(picked: "", desktop: picked, dark: false, anywhere: true, roots: roots, asked: []).url == own)
        #expect(await GlassPicture.resolve(picked: "", desktop: picked, dark: false, anywhere: true, roots: roots,
                                           asked: [GlassPicture.folder(of: picked)]).url == picked)
    }

    /// Why Wallpaper shows Sukusho's own picture: a desktop picture outside macOS's folders before Wallpaper was
    /// chosen, a moved or deleted file, one macOS won't let Sukusho read, and one that doesn't decode. A HEIC reads.
    @Test func aDesktopPictureThatCantBeShownSaysWhy() throws {
        let folder = try temporaryFolder().resolvingSymlinksInPath()
        let heic = folder.appendingPathComponent("desk.heic")
        let destination = try #require(CGImageDestinationCreateWithURL(heic as CFURL, UTType.heic.identifier as CFString, 1, nil))
        let source = try #require(CGImageSourceCreateWithURL(try picture(white: 0.4, in: folder) as CFURL, nil))
        CGImageDestinationAddImage(destination, try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)), nil)
        #expect(CGImageDestinationFinalize(destination))
        let roots = [folder.path + "/"], elsewhere = ["/Elsewhere/"], asked = [GlassPicture.folder(of: heic)]
        #expect(GlassPicture.problem(with: heic, anywhere: false, roots: roots, asked: []) == nil)
        #expect(GlassPicture.problem(with: heic, anywhere: false, roots: elsewhere, asked: asked) == .notMacOS)
        #expect(GlassPicture.problem(with: heic, anywhere: true, roots: elsewhere, asked: asked) == nil)
        #expect(GlassPicture.problem(with: folder.appendingPathComponent("moved.heic"), anywhere: true, asked: asked) == .missing)
        let text = folder.appendingPathComponent("text.heic")
        try Data("not a picture".utf8).write(to: text)
        #expect(GlassPicture.problem(with: text, anywhere: true, asked: asked) == .unreadable)
        let locked = try picture(white: 0.8, in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        #expect(GlassPicture.problem(with: locked, anywhere: true, asked: asked) == .notAllowed)
    }

    /// Sol's P2: a saved Wallpaper choice never reads, unasked, a desktop picture that could raise macOS's folder
    /// prompt. Window refreshes and Settings' caption read only macOS's folders and folders an explicit pick asked
    /// about (`ask(about:)`, which keeps a file's folder once macOS has answered, read or refused); the rest is
    /// `.notAsked`, Sukusho's own picture and a caption, until the next pick. Both use one check, so they agree.
    @Test func aSavedWallpaperChoiceReadsOnlyWhatCantRaiseAPrompt() async throws {
        let asked = try temporaryFolder(), other = try temporaryFolder(), apple = try temporaryFolder()
        let roots = [apple.resolvingSymlinksInPath().path + "/", apple.path + "/"]
        let readable = try picture(white: 0.3, in: asked), unasked = try picture(white: 0.6, in: other)
        let locked = try picture(white: 0.9, in: other)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        let link = asked.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: unasked)
        let macOS = try picture(white: 0.1, in: apple)
        let known = [GlassPicture.folder(of: readable)]

        // A refused file in an unasked folder is `.notAsked`, not `.notAllowed`: it was never opened.
        #expect(GlassPicture.problem(with: locked, anywhere: true, roots: roots, asked: known) == .notAsked)
        #expect(GlassPicture.problem(with: unasked, anywhere: true, roots: roots, asked: known) == .notAsked)
        // A link in an asked folder to one that isn't is judged where it leads.
        #expect(GlassPicture.problem(with: link, anywhere: true, roots: roots, asked: known) == .notAsked)
        #expect(GlassPicture.problem(with: readable, anywhere: true, roots: roots, asked: known) == nil)
        #expect(GlassPicture.problem(with: macOS, anywhere: true, roots: roots, asked: []) == nil)

        // The window background shows the desktop picture exactly when Settings' caption finds no problem.
        for desktop in [locked, unasked, link, readable, macOS, other.appendingPathComponent("gone.png")] {
            for anywhere in [false, true] {
                let problem = GlassPicture.problem(with: desktop, anywhere: anywhere, roots: roots, asked: known)
                let shown = await GlassPicture.resolve(picked: "", desktop: desktop, dark: false, anywhere: anywhere,
                                                       roots: roots, asked: known).url
                #expect((shown == desktop) == (problem == nil), "\(desktop.lastPathComponent) anywhere \(anywhere)")
            }
        }

        // An explicit pick keeps the folder macOS answered for, read or refused, but not a missing file's, which
        // asked nothing, nor macOS's own.
        #expect(GlassPicture.ask(about: unasked, roots: roots) == GlassPicture.folder(of: unasked))
        #expect(GlassPicture.ask(about: locked, roots: roots) == GlassPicture.folder(of: locked))
        #expect(GlassPicture.ask(about: other.appendingPathComponent("gone.png"), roots: roots) == nil)
        #expect(GlassPicture.ask(about: macOS, roots: roots) == nil)
        let afterPick = known + [GlassPicture.ask(about: unasked, roots: roots)].compactMap(\.self)
        #expect(GlassPicture.problem(with: unasked, anywhere: true, roots: roots, asked: afterPick) == nil)
        #expect(GlassPicture.problem(with: locked, anywhere: true, roots: roots, asked: afterPick) == .notAllowed)
        #expect(GlassPicture.problem(with: link, anywhere: true, roots: roots, asked: afterPick) == nil)
    }

    /// Sol's follow-up 2: a picture Sukusho couldn't open isn't kept as unreadable, so once access is granted while
    /// it runs (here a chmod, as Privacy settings would), the same file at the same version shows.
    @Test func aPictureSukushoCouldntOpenShowsOnceItCan() async throws {
        let folder = try temporaryFolder()
        let url = try picture(white: 0.7, in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let asked = [GlassPicture.folder(of: url)], own = GlassPicture.ownPicture(dark: false)
        let version = GlassPicture.version(of: url)
        #expect(!GlassPicture.decodes(url))
        #expect(GlassPicture.problem(with: url, anywhere: true, roots: [], asked: asked) == .notAllowed)
        #expect(await GlassPicture.resolve(picked: url.path, desktop: url, dark: false, anywhere: true, roots: [], asked: asked).url == own)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(GlassPicture.version(of: url) == version)
        #expect(GlassPicture.decodes(url))
        #expect(GlassPicture.problem(with: url, anywhere: true, roots: [], asked: asked) == nil)
        #expect(await GlassPicture.resolve(picked: "", desktop: url, dark: false, anywhere: true, roots: [], asked: asked).url == url)
    }

    /// A picture replaced at the same path has a new version, which the backdrop draws by, so an open window shows
    /// the new one (Astra 2-M3).
    @Test func aPictureReplacedAtTheSamePathHasANewVersion() async throws {
        let folder = try temporaryFolder(), other = try temporaryFolder()
        let url = try picture(white: 1, in: folder)
        let before = await GlassPicture.resolve(picked: url.path, desktop: nil, dark: false)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: try picture(white: 0, in: other))
        let after = await GlassPicture.resolve(picked: url.path, desktop: nil, dark: false)
        #expect(before.url == url && after.url == url)
        #expect(before.version != after.version)
    }

    /// A file is read again when it changes in place, and not while it stays the same (Astra 3, 7).
    @Test func aFileReplacedInPlaceIsReadAgain() throws {
        let folder = try temporaryFolder()
        let url = try picture(white: 1, in: folder)
        #expect(GlassPicture.decodes(url))
        // The same size, rewritten in place: only the date tells it apart.
        let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        try Data(repeating: 0x41, count: size).write(to: url)
        #expect(!GlassPicture.decodes(url))
        #expect(!GlassPicture.decodes(url))
        try Data("no longer a picture".utf8).write(to: url, options: .atomic)
        #expect(!GlassPicture.decodes(url))
        try FileManager.default.removeItem(at: url)
        #expect(!GlassPicture.decodes(url))
    }

    /// A chosen recent from outside Sukusho's folder is copied in, so moving the original keeps the choice; one
    /// already inside is used as it is (Astra 6).
    @Test func aChosenPictureFromOutsideIsCopiedIn() async throws {
        let folder = try temporaryFolder()
        let wallpapers = folder.appendingPathComponent("Wallpapers"), elsewhere = folder.appendingPathComponent("Elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let original = try picture(white: 0.5, in: elsewhere)
        let chosen = try AnnotationWallpaperStore.copy(original, into: wallpapers)
        #expect(chosen.deletingLastPathComponent().standardizedFileURL == wallpapers.standardizedFileURL)
        try FileManager.default.moveItem(at: original, to: elsewhere.appendingPathComponent("moved.png"))
        #expect(await GlassPicture.resolve(picked: chosen.path, desktop: nil, dark: false).url == chosen)
        #expect(try AnnotationWallpaperStore.copy(chosen, into: wallpapers) == chosen.standardizedFileURL)

        // A recent that's a link: the file it leads to is copied, so moving that file keeps the choice (Astra 2-6).
        let target = try picture(white: 0.75, in: elsewhere)
        let link = elsewhere.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let viaLink = try AnnotationWallpaperStore.copy(link, into: wallpapers)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: viaLink.path)) == nil)
        try FileManager.default.moveItem(at: target, to: elsewhere.appendingPathComponent("target-moved.png"))
        #expect(GlassPicture.decodes(viaLink))
        // A link inside Sukusho's folder that leads out is copied too, not kept as it is.
        let outward = wallpapers.appendingPathComponent("outward.png")
        try FileManager.default.createSymbolicLink(at: outward, withDestinationURL: elsewhere.appendingPathComponent("moved.png"))
        #expect(try AnnotationWallpaperStore.copy(outward, into: wallpapers) != outward.standardizedFileURL)
        // A link from outside to a picture already in Sukusho's folder gives that picture, not the link (Astra 3-L6).
        let pointer = elsewhere.appendingPathComponent("pointer.png")
        try FileManager.default.createSymbolicLink(at: pointer, withDestinationURL: chosen)
        let reused = try AnnotationWallpaperStore.copy(pointer, into: wallpapers)
        #expect(reused == chosen.standardizedFileURL)
        try FileManager.default.moveItem(at: pointer, to: elsewhere.appendingPathComponent("pointer-moved.png"))
        #expect(GlassPicture.decodes(reused))
    }

    /// Recents added at once all stay in the saved list, and the newest list holds them all (Astra 3).
    @Test func recentsAddedAtOnceAllStay() async throws {
        let folder = try temporaryFolder()
        let suite = "GlassThemeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var files: [URL] = []
        for i in 0..<16 {
            let from = folder.appendingPathComponent("from-\(i)")
            try FileManager.default.createDirectory(at: from, withIntermediateDirectories: true)
            files.append(try picture(white: CGFloat(i) / 16, in: from))
        }
        let lists = await withTaskGroup(of: AnnotationWallpaperStore.RecentList?.self) { group in
            for file in files { group.addTask { AnnotationWallpaperStore.recentPaths(adding: file, in: defaults) } }
            return await group.reduce(into: [AnnotationWallpaperStore.RecentList]()) { if let list = $1 { $0.append(list) } }
        }
        let saved = Set(defaults.stringArray(forKey: "annotationBackground.recentWallpaperPaths") ?? [])
        #expect(saved == Set(files.map(\.standardizedFileURL.path)))
        #expect(Set(try #require(lists.max { $0.revision < $1.revision }).paths) == saved)
    }

    /// Picking a wallpaper doesn't wait for the recent list while a reload holds it, as on a slow volume (Astra 4).
    @Test @MainActor func pickingAWallpaperDoesntWaitForTheRecentList() async throws {
        let file = try picture(white: 0.4, in: try temporaryFolder())
        let held = Task.detached { AnnotationWallpaperStore.recentLock.withLock { _ in Thread.sleep(forTimeInterval: 1) } }
        try await Task.sleep(for: .milliseconds(150))   // the lock is held by now
        let start = ContinuousClock.now
        AnnotationWallpaperStore.shared.addRecentWallpaper(file)
        let waited = ContinuousClock.now - start
        await held.value
        #expect(waited < .milliseconds(300), "the pick waited \(waited)")
    }

    /// A cached picture replaced by another of the same length and date is decoded again (Astra 3-M3).
    @Test func aCachedPictureReplacedAtTheSamePathIsDecodedAgain() async throws {
        let folder = try temporaryFolder(), other = try temporaryFolder()
        let url = try flatTIFF(red: 1, blue: 0, in: folder), blue = try flatTIFF(red: 0, blue: 1, in: other)
        let size = { (url: URL) in try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int }
        try #require(try size(url) == size(blue))
        // A whole second, so both files' dates are exactly the same.
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let lease = AnnotationWallpaperPreviewCache.beginUse()
        defer { _ = lease }
        let first = try #require(await AnnotationWallpaperPreviewCache.shared.image(for: url, maxPixelSize: 16))
        #expect(centre(of: first).red > 0.9)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: blue)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let second = try #require(await AnnotationWallpaperPreviewCache.shared.image(for: url, maxPixelSize: 16))
        #expect(centre(of: second).blue > 0.9)
    }

    /// A window's backdrop holds the decode it shows: a second window on that photo shares it, and it
    /// leaves the cache with the last of them, though another consumer's lease keeps the cache alive (sd-0ryh).
    @Test func aBackdropsDecodeLeavesTheCacheWithItsLastHold() async throws {
        let url = try flatTIFF(red: 1, blue: 0, in: try temporaryFolder())
        let cache = AnnotationWallpaperPreviewCache.shared
        let lease = AnnotationWallpaperPreviewCache.beginUse()
        defer { _ = lease }
        var windows = [try #require(await cache.heldImage(for: url, maxPixelSize: 16)),
                       try #require(await cache.heldImage(for: url, maxPixelSize: 16))]
        let decode = windows[0].image
        #expect(windows[1].image === decode)
        windows.removeLast()
        windows.append(try #require(await cache.heldImage(for: url, maxPixelSize: 16)))
        #expect(windows[1].image === decode, "one window left while the other shows it")
        windows.removeAll()
        let reopened = try #require(await cache.heldImage(for: url, maxPixelSize: 16))
        #expect(reopened.image !== decode, "no window showed it, so it was decoded again")
    }

    /// A preview at a backdrop's size (the canvas's 2,048 px) keeps its own image: a backdrop's last hold doesn't
    /// take it out of the cache, and a backdrop doesn't take it for a decode it can hold (sd-aoyd).
    @Test func aPreviewAndABackdropAtOneSizeDontShareAnEntry() async throws {
        let url = try flatTIFF(red: 1, blue: 0, in: try temporaryFolder())
        let cache = AnnotationWallpaperPreviewCache.shared
        let lease = AnnotationWallpaperPreviewCache.beginUse()
        defer { _ = lease }
        let preview = try #require(await cache.image(for: url, maxPixelSize: 16))
        do {
            let backdrop = try #require(await cache.heldImage(for: url, maxPixelSize: 16))
            #expect(backdrop.image !== preview)
        }
        #expect(await cache.image(for: url, maxPixelSize: 16) === preview, "the backdrop's last hold left the preview's image cached")
    }

    /// A compact popup shares an already-held full backdrop decode, and decodes compact when none is held.
    @Test func aCompactPopupReusesAHeldFullDecodeAndDecodesSmallWhenAlone() async throws {
        let url = try flatTIFF(red: 1, blue: 0, in: try temporaryFolder())
        let cache = AnnotationWallpaperPreviewCache.shared
        let lease = AnnotationWallpaperPreviewCache.beginUse()
        defer { _ = lease }

        let alone = try #require(await cache.heldImage(for: url, maxPixelSize: 64, compactMaxPixelSize: 32))
        #expect(alone.image.width == 32, "standalone popup decodes at the compact size")
        _ = alone

        let full = try #require(await cache.heldImage(for: url, maxPixelSize: 64))
        let shared = try #require(await cache.heldImage(for: url, maxPixelSize: 64, compactMaxPixelSize: 32))
        #expect(shared.image === full.image && shared.image.width == 64, "popup reuses the full backdrop already held")
    }

    /// The bar's words take the primary ink under its own secondary style (Astra 3-7); only the mark is green.
    @Test @MainActor func successWordsOnGlassTakeThePrimaryInk() throws {
        let view = HStack { StatusSuccess(title: "Copied", systemImage: "checkmark.circle.fill", onGlass: true) }
            .foregroundStyle(.secondary)   // as the status bar sets it
            .font(.system(size: 24, weight: .heavy))
            .padding(8)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                             bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data).bindMemory(to: UInt8.self, capacity: image.width * image.height * 4)
        var darkestGrey = 255
        for i in stride(from: 0, to: image.width * image.height * 4, by: 4) {
            let (r, g, b) = (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
            if abs(r - g) < 8 && abs(g - b) < 8 { darkestGrey = min(darkestGrey, r) }
        }
        // Black at 85% is about 38; the secondary ink, black at 50%, about 128.
        #expect(darkestGrey < 80, "the words' ink is \(darkestGrey)")
    }

    /// A picker left and opened again picks with the same latest pick, so the old one's late copy can't undo the
    /// new one's Default (Astra 3-M1).
    @Test @MainActor func aPickerOpenedAgainKeepsTheLatestPick() async {
        @MainActor final class Seen { var started = false, path = "before" }
        let key = "GlassThemeTests-\(UUID().uuidString)", seen = Seen()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let older = LatestPick.for(key)
        let slow = Task { @MainActor in
            await older.choose(URL(fileURLWithPath: "/slow.png"), importing: { url in
                seen.started = true
                for await _ in gate {}
                return url
            }, apply: { seen.path = $0 }, failed: { _ in })
        }
        while !seen.started { await Task.yield() }
        await LatestPick.for(key).choose(nil, importing: { $0 }, apply: { seen.path = $0 }, failed: { _ in })
        open.finish()
        await slow.value
        #expect(seen.path == "")
    }

    /// Imports at once of pictures with the same name each get a file of their own (Astra 2-M2).
    @Test func importsAtOnceOfOneNameEachGetAFile() async throws {
        let folder = try temporaryFolder()
        let wallpapers = folder.appendingPathComponent("Wallpapers")
        var originals: [URL] = []
        for i in 0..<24 {
            let from = folder.appendingPathComponent("from-\(i)")
            try FileManager.default.createDirectory(at: from, withIntermediateDirectories: true)
            let same = from.appendingPathComponent("same.png")
            try FileManager.default.moveItem(at: try picture(white: CGFloat(i) / 24, in: from), to: same)
            originals.append(same)
        }
        let copies = try await withThrowingTaskGroup(of: URL.self) { group in
            for original in originals { group.addTask { try AnnotationWallpaperStore.copy(original, into: wallpapers) } }
            return try await group.reduce(into: [URL]()) { $0.append($1) }
        }
        #expect(Set(copies.map(\.path)).count == 24)
    }

    /// A pick whose copy finishes after a newer pick can't undo it, the default included (Astra 2-M1).
    @Test @MainActor func aLatePickCantUndoANewerOne() async {
        @MainActor final class Seen { var started = false, path = "before", errors = 0 }
        let picks = LatestPick(), seen = Seen()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let slow = Task { @MainActor in
            await picks.choose(URL(fileURLWithPath: "/slow.png"), importing: { url in
                seen.started = true
                for await _ in gate {}
                return url
            }, apply: { seen.path = $0 }, failed: { _ in seen.errors += 1 })
        }
        while !seen.started { await Task.yield() }
        await picks.choose(nil, importing: { $0 }, apply: { seen.path = $0 }, failed: { _ in seen.errors += 1 })
        #expect(seen.path == "")
        open.finish()
        await slow.value
        #expect(seen.path == "" && seen.errors == 0)
    }

    /// Sol's follow-up 3: a style chosen while a picture is still being copied in wins; the copy doesn't land.
    @Test @MainActor func aStyleChosenDuringACopyWins() async {
        @MainActor final class Seen { var started = false, path = "before", errors = 0 }
        let picks = LatestPick(), seen = Seen()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let slow = Task { @MainActor in
            await picks.choose(URL(fileURLWithPath: "/slow.png"), importing: { url in
                seen.started = true
                for await _ in gate {}
                return url
            }, apply: { seen.path = $0 }, failed: { _ in seen.errors += 1 })
        }
        while !seen.started { await Task.yield() }
        picks.supersede()
        open.finish()
        await slow.value
        #expect(seen.path == "before" && seen.errors == 0)
    }

    // MARK: - The Theme Tuner's Glass values

    @Test func untouchedGlassTuningIsTheBuiltInGlass() {
        var tuning = GlassTuning()
        tuning.on = true
        #expect(tuning.applied(to: .glassLight) == .glassLight)
        #expect(tuning.applied(to: .glassDark) == .glassDark)
    }

    @Test func tunedGlassValuesReachOnlyGlassAndOnlyWhileOn() throws {
        var tuning = GlassTuning()
        tuning.dark.material = .thick
        tuning.dark.tint = 0x102030
        tuning.dark.tintOpacity = 0.4
        tuning.dark.rimOpacity = 0.3
        tuning.dark.blur = 12
        tuning.dark.dim = 0.5
        for theme in AppTheme.builtIns { #expect(tuning.applied(to: theme) == theme, "off: \(theme.id)") }
        tuning.on = true
        let dark = tuning.applied(to: .glassDark)
        let frost = try #require(dark.card.recipe.frost)
        #expect(frost.material == .thick && frost.tint == .rgb(0x102030, opacity: 0.4) && frost.rim == .white(opacity: 0.3))
        #expect(dark.ground.backdrop == AppTheme.Backdrop(blur: 12, dim: 0.5))
        #expect(tuning.applied(to: .glassLight) == .glassLight)
        for theme in AppTheme.builtIns where !theme.id.hasPrefix("glass") { #expect(tuning.applied(to: theme) == theme) }
        #expect(tuning.swift.contains("Backdrop(blur: 12, dim: 0.5)"))
        #expect(tuning.swift.contains("Frost(material: .thick, tint: .rgb(0x102030, opacity: 0.4), rim: .white(opacity: 0.3))"))
        #expect(GlassTuning(tuning.data) == tuning)
        #expect(GlassTuning(Data("not json".utf8)) == GlassTuning())
    }

    // MARK: - Fixtures

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("GlassThemeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A flat colour TIFF, 64 pixels square and uncompressed, so two of them are the same length.
    private func flatTIFF(red: CGFloat, blue: CGFloat, in folder: URL) throws -> URL {
        let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: red, green: 0, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let url = folder.appendingPathComponent("flat.tiff")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    /// The centre pixel's colour, 0 to 1.
    private func centre(of image: CGImage) -> (red: Double, blue: Double) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Double(pixel[0]) / 255, Double(pixel[2]) / 255)
    }

    /// A flat grey PNG, 64 pixels square.
    private func picture(white: CGFloat, in folder: URL) throws -> URL {
        let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: white, green: white, blue: white, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let url = folder.appendingPathComponent("grey-\(white).png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }
}
