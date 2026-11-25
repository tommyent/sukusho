import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@MainActor
struct WorkspaceBackgroundTests {
    @Test func picturesAndTransparentGiveWayToReduceTransparencyAndIncreaseContrast() {
        for option in WorkspaceBackground.Option.allCases {
            #expect(WorkspaceBackground.shown(option, reduceTransparency: false, increaseContrast: false) == option)
        }
        for option in [WorkspaceBackground.Option.wallpaper, .transparent, .picture] {
            #expect(WorkspaceBackground.shown(option, reduceTransparency: true, increaseContrast: false) == .plain)
            #expect(WorkspaceBackground.shown(option, reduceTransparency: false, increaseContrast: true) == .plain)
        }
        #expect(WorkspaceBackground.shown(.grid, reduceTransparency: true, increaseContrast: true) == .grid)
        #expect(!BackgroundChoice(style: .grid).needsTextBacking)
        #expect(BackgroundChoice(style: .grid, transparent: true).needsTextBacking)
        #expect(WorkspaceBackground.Option.allCases.map(\.title) == ["Wallpaper", "Transparent", "Picture", "Solid Color", "Grid"])
    }

    /// Settings saved before Wallpaper and Transparent had segments of their own show as what they draw: a picture
    /// path is Picture (blur and dim kept), the old unlabeled Default picture tile is Wallpaper, in every theme, both
    /// destinations, day and night. The paths have the owner's App Windows shape.
    @Test func savedSettingsShowAsTheSegmentTheyDraw() throws {
        let saved = """
        {
            "app": {
                "usesNight": true,
                "day": { "style": "wallpaper", "picture": "/Wallpapers/Unsplash/C_NJKfnTR5A.jpg", "dim": 0, "blur": false,
                         "solidRGB": 16777215, "usesGlassDimDefault": false },
                "night": { "style": "wallpaper", "picture": "/Wallpapers/India.jpg", "dim": 0.5, "blur": true,
                           "usesGlassDimDefault": false }
            },
            "editors": {
                "usesNight": true,
                "day": { "style": "wallpaper", "picture": "", "dim": 0.3, "blur": false },
                "night": { "style": "plain", "picture": "/Wallpapers/India.jpg", "dim": 0.3, "blur": false, "solidRGB": 255 }
            },
            "dayStart": 420,
            "nightStart": 1140
        }
        """
        let prefs = try JSONDecoder().decode(BackgroundPreferences.self, from: Data(saved.utf8))
        for theme in AppTheme.builtIns {
            let app = prefs.backgrounds(for: .app, theme: theme), editors = prefs.backgrounds(for: .editors, theme: theme)
            #expect(app.day.option == .picture && app.night.option == .picture)
            #expect(app.night.picture == "/Wallpapers/India.jpg" && app.night.blur && app.night.dim == 0.5)
            #expect(editors.day.option == .wallpaper && editors.day.readsAnyDesktopPicture == nil)
            #expect(editors.night.option == .plain)
        }

        // A fresh install: Glass's theme default is Wallpaper, read from macOS's own folders only; other themes Grid.
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = try JSONDecoder().decode(BackgroundPreferences.self,
                                             from: JSONEncoder().encode(BackgroundPreferences(migrating: defaults)))
        for theme in AppTheme.builtIns {
            let day = fresh.backgrounds(for: .app, theme: theme).day
            #expect(day.option == (theme.ground.backdrop == nil ? .grid : .wallpaper), "\(theme.id)")
            #expect(day.readsAnyDesktopPicture == nil)
            #expect(fresh.backgrounds(for: .editors, theme: theme).day.option == .grid)
        }
    }

    /// What each segment stores. Wallpaper and Picture share a style; Transparent is a flag beside the style it keeps,
    /// so a build without it still reads the settings (its decoder skips the flag) and draws that style.
    @Test func eachSegmentStoresWhatAnOlderBuildCanRead() throws {
        var choice = BackgroundChoice(style: .wallpaper, picture: "/Wallpapers/India.jpg", dim: 0.5, blur: true)
        #expect(choice.select(.transparent) && choice.option == .transparent)
        struct OlderChoice: Decodable { var style: WorkspaceBackground.Style; var picture: String; var dim: Double; var blur: Bool }
        let older = try JSONDecoder().decode(OlderChoice.self, from: JSONEncoder().encode(choice))
        #expect(older.style == .wallpaper && older.picture == "/Wallpapers/India.jpg" && older.blur)
        #expect(try JSONDecoder().decode(BackgroundChoice.self, from: JSONEncoder().encode(choice)) == choice)

        #expect(choice.select(.picture) && choice.option == .picture && choice.transparent == nil)
        #expect(choice.select(.wallpaper) && choice.option == .wallpaper && choice.picture.isEmpty)
        #expect(choice.readsAnyDesktopPicture == true)
        // Picture with no picture of its own takes the newest in the list; with none, nothing changes.
        #expect(!choice.select(.picture) && choice.option == .wallpaper)
        #expect(choice.select(.picture, recent: "/Wallpapers/Newest.jpg") && choice.picture == "/Wallpapers/Newest.jpg")
        // Grid and Solid Color keep the picture for when Picture comes back.
        #expect(choice.select(.grid) && choice.option == .grid)
        #expect(choice.select(.picture, recent: "/Wallpapers/Other.jpg") && choice.picture == "/Wallpapers/Newest.jpg")
        #expect(choice.select(.plain) && choice.option == .plain && choice.dim == 0.5 && choice.blur)
    }

    /// The whole saved payload, read as main 9283a947's types (the build before Wallpaper and Transparent) read it:
    /// every key that build needs is still written, so it decodes the settings rather than resetting them, and with
    /// Transparent in every slot it reads exactly what it saved. Wallpaper is its empty-picture Default. (Sol, b79e3989)
    @Test func anOlderBuildReadsTheWholeSavedPayload() throws {
        enum OldStyle: String, Decodable { case grid, plain, wallpaper }
        struct OldChoice: Decodable, Equatable {
            var style: OldStyle, picture: String, solidRGB: UInt32?, dim: Double, blur: Bool, usesGlassDimDefault: Bool?
        }
        struct OldDestination: Decodable, Equatable { var day: OldChoice, night: OldChoice, usesNight: Bool }
        struct OldPreferences: Decodable, Equatable {
            var app: OldDestination, editors: OldDestination, appFollowsTheme: Bool?, dayStart: Int, nightStart: Int
        }
        // As that build saved the Air's settings on 2026-11-25, every key it writes, paths shortened.
        let saved = """
        {
            "app": {
                "usesNight": true,
                "day": { "style": "wallpaper", "picture": "/Wallpapers/Unsplash/C_NJKfnTR5A.jpg", "dim": 0, "blur": false,
                         "solidRGB": 16777215, "usesGlassDimDefault": false },
                "night": { "style": "wallpaper", "picture": "/Wallpapers/Gemini.png", "dim": 0.3, "blur": false,
                           "usesGlassDimDefault": false }
            },
            "editors": {
                "usesNight": false,
                "day": { "style": "wallpaper", "picture": "/Wallpapers/Other.jpg", "dim": 0.3, "blur": false },
                "night": { "style": "wallpaper", "picture": "/Wallpapers/India.jpg", "dim": 0.5, "blur": true }
            },
            "dayStart": 420,
            "nightStart": 1140
        }
        """
        let old = try JSONDecoder().decode(OldPreferences.self, from: Data(saved.utf8))
        var prefs = try JSONDecoder().decode(BackgroundPreferences.self, from: Data(saved.utf8))
        #expect(try JSONDecoder().decode(OldPreferences.self, from: JSONEncoder().encode(prefs)) == old)

        for destination in BackgroundDestination.allCases {
            var choices = prefs[destination]
            #expect(choices.day.select(.transparent) && choices.night.select(.transparent))
            prefs[destination] = choices
        }
        #expect(try JSONDecoder().decode(OldPreferences.self, from: JSONEncoder().encode(prefs)) == old)
        #expect(prefs.editors.night.option == .transparent && prefs.editors.night.picture == "/Wallpapers/India.jpg")

        let chose = prefs.app.day.select(.wallpaper)
        #expect(chose)
        var expected = old
        expected.app.day.picture = ""
        #expect(try JSONDecoder().decode(OldPreferences.self, from: JSONEncoder().encode(prefs)) == expected)
        let reread = try JSONDecoder().decode(BackgroundPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(reread == prefs && reread.app.day.option == .wallpaper && reread.app.day.readsAnyDesktopPicture == true)
    }

    @Test func gridStyleIsDefaultAndUnknownStyleFallsBackToGrid() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(BackgroundChoice().style == .grid)
        defaults.set("grid", forKey: WorkspaceBackground.styleKey)
        var prefs = BackgroundPreferences(migrating: defaults)
        #expect(prefs.editors.day.style == .grid)
        #expect(prefs.app.day.style == .grid)
        #expect(try JSONDecoder().decode(BackgroundPreferences.self, from: JSONEncoder().encode(prefs)) == prefs)

        // Simulates an older build or corrupted value: unknown style falls back to Grid without crashing.
        defaults.set("future-style", forKey: WorkspaceBackground.styleKey)
        prefs = BackgroundPreferences(migrating: defaults)
        #expect(prefs.editors.day.style == .grid)
        #expect(WorkspaceBackground.Style(rawValue: "future-style") == nil)
    }

    @Test func storedDotsMigratesToGridAcrossDestinationsAndSlotsAndRewritesOnSave() throws {
        // Legacy UserDefaults key with saved "dots" migrates to Grid for both destinations.
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("dots", forKey: WorkspaceBackground.styleKey)
        let fromLegacy = BackgroundPreferences(migrating: defaults)
        #expect(fromLegacy.editors.day.style == .grid)
        #expect(fromLegacy.editors.night.style == .grid)
        #expect(fromLegacy.app.day.style == .grid)
        #expect(fromLegacy.app.night.style == .grid)

        // Saved JSON containing legacy "dots" in any destination or day/night slot decodes as Grid
        // and rewrites as "grid" when settings next save, keeping other settings intact.
        let legacyJSON = """
        {
            "app": {
                "day": { "style": "dots", "picture": "", "dim": 0.3, "blur": false },
                "night": { "style": "dots", "picture": "", "dim": 0.4, "blur": true },
                "usesNight": true
            },
            "editors": {
                "day": { "style": "dots", "picture": "", "dim": 0.3, "blur": false },
                "night": { "style": "dots", "picture": "", "dim": 0.5, "blur": false },
                "usesNight": true
            },
            "dayStart": 480,
            "nightStart": 1200
        }
        """
        let decoded = try JSONDecoder().decode(BackgroundPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decoded.app.day.style == .grid)
        #expect(decoded.app.night.style == .grid && decoded.app.night.blur)
        #expect(decoded.editors.day.style == .grid)
        #expect(decoded.editors.night.style == .grid && decoded.editors.night.dim == 0.5)
        #expect(decoded.app.usesNight && decoded.editors.usesNight)
        #expect(decoded.dayStart == 480 && decoded.nightStart == 1200)
        for theme in AppTheme.builtIns {
            #expect(decoded.backgrounds(for: .app, theme: theme).day.style == .grid)
            #expect(decoded.backgrounds(for: .app, theme: theme).night.style == .grid)
            #expect(decoded.backgrounds(for: .editors, theme: theme).day.style == .grid)
            #expect(decoded.backgrounds(for: .editors, theme: theme).night.style == .grid)
        }

        let rewritten = try String(decoding: JSONEncoder().encode(decoded), as: UTF8.self)
        #expect(!rewritten.contains("\"dots\""))
        #expect(rewritten.contains("\"grid\""))
    }

    @Test func scheduleAndDestinationsAreIndependentOfTheme() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("wallpaper", forKey: WorkspaceBackground.styleKey)
        defaults.set("/editor.jpg", forKey: WorkspaceBackground.wallpaperPathKey)
        defaults.set("/library.jpg", forKey: GlassPicture.pathKey)
        var prefs = BackgroundPreferences(migrating: defaults)
        #expect(prefs.app.day.picture == "/library.jpg")
        #expect(prefs.editors.day.picture == "/editor.jpg")
        prefs[.app].night.style = .plain
        prefs[.app].usesNight = true
        #expect(!prefs.editors.usesNight && prefs.app.day.style == .wallpaper)
        #expect(prefs.isNight(at: prefs.nightStart))
        #expect(!prefs.isNight(at: prefs.dayStart))
        #expect(prefs.isNight(at: 0))
        swap(&prefs.dayStart, &prefs.nightStart)
        #expect(!prefs.isNight(at: 0))
        #expect(prefs.isNight(at: prefs.nightStart))
        #expect(try JSONDecoder().decode(BackgroundPreferences.self, from: JSONEncoder().encode(prefs)) == prefs)
    }

    @Test func migrationReadsBothThemeSlotsAndPreservesExplicitGlassSettings() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(AppTheme.classicLight.id, forKey: AppTheme.lightKey)
        defaults.set(AppTheme.glassDark.id, forKey: AppTheme.darkKey)
        defaults.set("wallpaper", forKey: WorkspaceBackground.styleKey)
        defaults.set("", forKey: WorkspaceBackground.wallpaperPathKey)
        let mixed = BackgroundPreferences(migrating: defaults)
        #expect(mixed.app.day.style == .wallpaper && mixed.app.day.blur)
        #expect(mixed.editors.day.style == .grid)

        defaults.set(AppTheme.classicDark.id, forKey: AppTheme.darkKey)
        defaults.set(true, forKey: GlassPicture.solidBackgroundKey)
        #expect(BackgroundPreferences(migrating: defaults).app.day.style == .plain)
        defaults.set(false, forKey: GlassPicture.solidBackgroundKey)
        #expect(BackgroundPreferences(migrating: defaults).app.day.style == .wallpaper)
        defaults.removeObject(forKey: GlassPicture.solidBackgroundKey)
        defaults.set("", forKey: GlassPicture.pathKey)
        #expect(BackgroundPreferences(migrating: defaults).app.day.style == .wallpaper)
    }

    @Test func aDefaultAppBackgroundTracksTheThemeUntilTheUserChoosesOne() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = BackgroundPreferences(migrating: defaults)
        prefs = try JSONDecoder().decode(BackgroundPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(prefs.backgrounds(for: .app, theme: .classicLight).day.style == .grid)
        #expect(prefs.backgrounds(for: .app, theme: .chipDark).day.style == .grid)
        #expect(prefs.backgrounds(for: .app, theme: .glassLight).day.style == .wallpaper)
        #expect(prefs.backgrounds(for: .editors, theme: .glassLight).day.style == .grid)
        prefs[.editors].day.style = .plain
        #expect(prefs.backgrounds(for: .app, theme: .glassDark).day.style == .wallpaper)
        prefs[.app].day.style = .grid
        #expect(prefs.backgrounds(for: .app, theme: .glassDark).day.style == .grid)
    }

    @Test func dimIsHalfAsMuchAgainInDarkModeAndStaysInRange() {
        #expect(WorkspaceBackground.defaultDim == 0.3)
        #expect(WorkspaceBackground.dimOpacity(0.3, dark: false) == 0.3)
        #expect(abs(WorkspaceBackground.dimOpacity(0.3, dark: true) - 0.45) < 1e-9)
        #expect(WorkspaceBackground.dimOpacity(-1, dark: true) == 0)
        #expect(WorkspaceBackground.dimOpacity(5, dark: false) == 0.8)
        #expect(WorkspaceBackground.dimOpacity(5, dark: true) == 0.9)
        var picture = BackgroundChoice(style: .wallpaper, dim: 0.3, usesGlassDimDefault: true)
        #expect(abs(picture.pictureEffects(for: .editors, theme: .glassDark).dim - 0.45) < 1e-9)
        #expect(picture.pictureEffects(for: .app, theme: .glassDark).dim == AppTheme.glassDark.ground.backdrop?.dim)
        picture.usesGlassDimDefault = false
        #expect(abs(picture.pictureEffects(for: .app, theme: .glassDark).dim - 0.45) < 1e-9)
    }

    @Test func photosDecodeAtTheWindowsPixelSizeAndNeverLarger() {
        // A 15-inch Air's full-screen window, 2880 x 1864 px, rounds up to 3072 x 2048.
        let window = WorkspaceBackground.bucketed(CGSize(width: 2880, height: 1864))
        #expect(window == CGSize(width: 3072, height: 2048))
        #expect(WorkspaceBackground.bucketed(CGSize(width: 2900, height: 1900)) == window) // a small resize decodes nothing
        let sixK = CGSize(width: 6144, height: 3456)
        // The height decides: 6144 x 2048 / 3456 = 3640.9.
        #expect(WorkspaceBackground.decodeSize(image: sixK, bounds: window, blurred: false) == 3641)
        #expect(WorkspaceBackground.decodeSize(image: sixK, bounds: window, blurred: true) == 911)
        // A portrait photo: the width decides, 6000 x 3072 / 4000 = 4608.
        #expect(WorkspaceBackground.decodeSize(image: CGSize(width: 4000, height: 6000), bounds: window, blurred: false) == 4608)
        #expect(WorkspaceBackground.decodeSize(image: CGSize(width: 800, height: 600), bounds: window, blurred: false) == 800)
        #expect(WorkspaceBackground.decodeSize(image: .zero, bounds: window, blurred: false) == 0)
    }

    @Test func aWallpapersSizeComesFromItsHeaderTurnedByItsOrientation() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = Self.image(width: 300, height: 200, red: 0.2)
        let plain = directory.appendingPathComponent("plain.png")
        try Self.write(image, to: plain, type: .png)
        let turned = directory.appendingPathComponent("turned.jpg")
        try Self.write(image, to: turned, type: .jpeg, properties: [kCGImagePropertyOrientation: 6])
        let text = directory.appendingPathComponent("notes.png")
        try Data("not an image".utf8).write(to: text)

        #expect(WorkspaceBackground.pixelSize(of: plain) == CGSize(width: 300, height: 200))
        #expect(WorkspaceBackground.pixelSize(of: turned) == CGSize(width: 200, height: 300))
        // A deleted or unreadable wallpaper has no size, and the workspace shows Grid.
        #expect(WorkspaceBackground.pixelSize(of: directory.appendingPathComponent("deleted.png")) == nil)
        #expect(WorkspaceBackground.pixelSize(of: text) == nil)
    }

    /// Every Add keeps Sukusho's own copy: the bytes are copied, a taken name
    /// gets `_2`, and a file already in the folder isn't copied again.
    @Test func addedWallpapersAreCopiedIntoTheWallpapersFolder() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let picked = directory.appendingPathComponent("Desk photo.png")
        try Self.write(Self.image(width: 40, height: 30, red: 0.7), to: picked, type: .png)
        let wallpapers = directory.appendingPathComponent("Wallpapers", isDirectory: true)

        let first = try AnnotationWallpaperStore.copy(picked, into: wallpapers)
        #expect(first.lastPathComponent == "Desk photo.png")
        #expect(first.deletingLastPathComponent().standardizedFileURL == wallpapers.standardizedFileURL)
        #expect(try Data(contentsOf: first) == Data(contentsOf: picked))
        let second = try AnnotationWallpaperStore.copy(picked, into: wallpapers)
        #expect(second.lastPathComponent == "Desk photo_2.png")
        #expect(try AnnotationWallpaperStore.copy(first, into: wallpapers) == first.standardizedFileURL)
        // The copy outlives the original.
        try FileManager.default.removeItem(at: picked)
        #expect(WorkspaceBackground.pixelSize(of: first) == CGSize(width: 40, height: 30))
        #expect(try FileManager.default.contentsOfDirectory(atPath: wallpapers.path).sorted()
            == ["Desk photo.png", "Desk photo_2.png"])
    }

    /// The workspace wallpaper is drawn only behind the windows' content: the
    /// export (PNG and JPEG), the file Copy and Upload send, Copy's clipboard
    /// item and an Agent Prompt's stills and strips are the same bytes with it on.
    @Test func exportsCopyUploadAndAgentPromptStillsAreTheSameWithAWallpaperOn() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = directory.appendingPathComponent("capture.png")
        try Self.write(Self.image(width: 320, height: 200, red: 0.9), to: capture, type: .png)
        // The screenshot's own background is a wallpaper too, so a mix-up would show.
        let screenshotWallpaper = directory.appendingPathComponent("screenshot-wallpaper.png")
        try Self.write(Self.image(width: 640, height: 400, red: 0.1), to: screenshotWallpaper, type: .png)
        let workspaceWallpaper = directory.appendingPathComponent("workspace-wallpaper.png")
        try Self.write(Self.image(width: 640, height: 400, red: 0.5), to: workspaceWallpaper, type: .png)
        var background = AnnotationBackgroundSettings()
        background.style = .customWallpaper(AnnotationCustomWallpaper(url: screenshotWallpaper))
        var box = GeoProps(); box.w = 120; box.h = 80
        let shapes = [AnnoShape(x: 60, y: 40, kind: .geo(box))]
        let movie = directory.appendingPathComponent("recording.mov")
        try await RecordingAgentPromptTests().makeMovie(at: movie)
        let plan = RecordingAgentPromptPlan(title: "Workspace", timeline: .full(sourceDuration: 3), cues: [], words: [],
            capture: PointerCaptureFile(travel: [.init(time: 0, x: 0.25, y: 0.5), .init(time: 0.9, x: 0.75, y: 0.5)],
                                        presses: [.init(time: 0.9, x: 0.75, y: 0.5, button: 0, phase: .down)]))

        func outputs(_ name: String) async throws -> [String: Data] {
            var files: [String: Data] = [:]
            for type in [UTType.png, .jpeg] {
                let export = directory.appendingPathComponent("\(name)-export.\(type.preferredFilenameExtension!)")
                try AnnotationRenderer.render(sourceURL: capture, shapes: shapes, bindings: [], backgroundSettings: background,
                                              destinationURL: export, contentType: type)
                files["export.\(type.identifier)"] = try Data(contentsOf: export)
            }
            let sent = try AnnotationRenderer.renderToTemporaryFile(sourceURL: capture, shapes: shapes, bindings: [],
                                                                    backgroundSettings: background)
            defer { try? FileManager.default.removeItem(at: sent) }
            files["copy and upload file"] = try Data(contentsOf: sent)
            let item = try await ScreenshotClipboardImage.item(from: sent, dataType: .png, includeTIFF: true)
            files["clipboard png"] = item.data(forType: .png)
            files["clipboard tiff"] = item.data(forType: .tiff)

            let promptParent = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: promptParent, withIntermediateDirectories: false)
            let folder = try await RecordingAgentPromptWriter.write(movie: movie, plan: plan, to: promptParent, master: movie)
            for kind in ["stills", "strips"] {
                let images = folder.appendingPathComponent(kind, isDirectory: true)
                for file in try FileManager.default.contentsOfDirectory(atPath: images.path).sorted() {
                    files["\(kind)/\(file)"] = try Data(contentsOf: images.appendingPathComponent(file))
                }
            }
            return files
        }

        let off = try await outputs("off")
        let on = try await Self.withWorkspaceWallpaper(workspaceWallpaper.path) { try await outputs("on") }
        #expect(off.keys.contains("clipboard tiff") && off.keys.contains { $0.hasPrefix("stills/") }
            && off.keys.contains { $0.hasPrefix("strips/") }, "Outputs: \(off.keys.sorted())")
        #expect(on.keys.sorted() == off.keys.sorted())
        for (name, data) in off { #expect(on[name] == data, "\(name) changed with the workspace wallpaper on") }
    }

    /// Turns the workspace wallpaper on in UserDefaults' argument domain, which
    /// lives in memory only, so no preference is written.
    private static func withWorkspaceWallpaper<T>(_ path: String, _ body: () async throws -> T) async throws -> T {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var on = previous
        var preferences = BackgroundPreferences(migrating: defaults)
        preferences.editors.day = BackgroundChoice(style: .wallpaper, picture: path, dim: 0.8, blur: true)
        preferences.app = preferences.editors
        on[WindowBackgroundStore.key] = try JSONEncoder().encode(preferences)
        defaults.setVolatileDomain(on, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        #expect(WindowBackgroundStore.shared.choice(for: .editors, theme: .classicDark) == preferences.editors.day)
        return try await body()
    }

    private static func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    /// A left-to-right ramp with a fixed red, so each fixture differs.
    private static func image(width: Int, height: Int, red: CGFloat) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for x in 0..<width {
            context.setFillColor(CGColor(red: red, green: CGFloat(x) / CGFloat(width), blue: 0.4, alpha: 1))
            context.fill(CGRect(x: x, y: 0, width: 1, height: height))
        }
        return context.makeImage()!
    }

    private static func write(_ image: CGImage, to url: URL, type: UTType, properties: [CFString: Any] = [:]) throws {
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }
}
