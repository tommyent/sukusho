import AppKit
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@MainActor
struct WorkspaceBackgroundTests {
    @Test func stylesAndAccessibilityFallback() {
        #expect(WorkspaceBackground.Style.allCases.map(\.title) == ["Solid", "Wallpaper", "Transparent"])
        for style in WorkspaceBackground.Style.allCases {
            #expect(WorkspaceBackground.shown(style, reduceTransparency: false, increaseContrast: false) == style)
            #expect(WorkspaceBackground.shown(style, reduceTransparency: true, increaseContrast: false) == .solid)
            #expect(WorkspaceBackground.shown(style, reduceTransparency: false, increaseContrast: true) == .solid)
        }
        #expect(BackgroundChoice().showGrid)
        #expect(!BackgroundChoice().needsTextBacking)
        #expect(BackgroundChoice(style: .solid, showGrid: true, solidRGB: 0x0088FF).needsTextBacking)
        #expect(BackgroundChoice(style: .transparent).needsTextBacking)
    }

    @Test func wallpaperAndTransparentKeepIndependentContinuousControls() throws {
        var choice = BackgroundChoice(style: .wallpaper)
        #expect(choice.usesSystemWallpaper && choice.wallpaperBlur == 0.3)
        choice.wallpaperBlur = 0.43
        choice.dim = 0.71
        #expect(abs(choice.wallpaperBlurRadius - 12.9) < 1e-9)

        choice.picture = "/Wallpapers/Custom.png"
        #expect(!choice.usesSystemWallpaper && choice.wallpaperBlur == 0)
        choice.wallpaperBlur = 0.27
        choice.picture = ""
        #expect(choice.wallpaperBlur == 0.43)
        choice.picture = "/Wallpapers/Another.png"
        #expect(choice.wallpaperBlur == 0.27)

        choice.style = .transparent
        choice.tint = 0.12
        choice.transparentBlur = 0.68
        #expect(choice.dim == 0.71 && choice.wallpaperBlur == 0.27)
        #expect(try JSONDecoder().decode(BackgroundChoice.self, from: JSONEncoder().encode(choice)) == choice)
    }

    @Test func dimUsesTheDisplayedOpacityAcrossItsRange() {
        for percent in 0...80 {
            let value = Double(percent) / 100
            #expect(WorkspaceBackground.dimOpacity(value) == value)
        }
        #expect(WorkspaceBackground.dimOpacity(-1) == 0)
        #expect(WorkspaceBackground.dimOpacity(1) == 0.8)
    }

    @Test func v1MigrationKeepsDayRegardlessOfModeAndPreservesLegacyData() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let custom = directory.appendingPathComponent("Custom.png")
        try Self.write(Self.image(width: 40, height: 30, red: 0.4), to: custom, type: .png)
        let saved = Data("""
        {
            "app": {
                "usesNight": true,
                "day": { "style": "wallpaper", "picture": "\(custom.path)", "dim": 0.47, "blur": true },
                "night": { "style": "plain", "picture": "", "dim": 0.5, "blur": false }
            },
            "editors": {
                "usesNight": true,
                "day": { "style": "dots", "picture": "", "dim": 0.3, "blur": false },
                "night": { "style": "wallpaper", "picture": "", "dim": 0.2, "blur": true }
            },
            "dayStart": 420,
            "nightStart": 1140
        }
        """.utf8)
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(saved, forKey: AppearancePreferences.legacyKey)
        defaults.set("dark", forKey: AppAppearance.key)
        defaults.set(AppTheme.chipDark.id, forKey: AppTheme.darkKey)

        let store = WindowAppearanceStore(defaults: defaults, systemIsDark: true)
        let migrated = store.preferences
        #expect(migrated.app.theme.mode == .dark && migrated.editors.theme.darkID == AppTheme.chipDark.id)
        #expect(migrated.app.background.style == .wallpaper)
        #expect(migrated.app.background.picture == custom.path)
        #expect(migrated.app.background.dim == 0.47 && migrated.app.background.wallpaperBlurRadius == 24)
        #expect(migrated.editors.background.style == .solid && migrated.editors.background.showGrid)
        #expect(defaults.data(forKey: AppearancePreferences.legacyKey) == saved)

        store.preferences.app.background.dim = 0.6
        let reopened = WindowAppearanceStore(defaults: defaults, systemIsDark: false)
        #expect(reopened.preferences == store.preferences)
    }

    @Test func legacyGlassBackgroundIsResolvedOnceAndTransparentFlagWins() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(AppAppearance.dark.rawValue, forKey: AppAppearance.key)
        defaults.set(AppTheme.glassDark.id, forKey: AppTheme.darkKey)
        defaults.set(Data("""
        {
            "appFollowsTheme": true,
            "app": { "day": { "style": "grid" } },
            "editors": { "day": { "style": "wallpaper", "transparent": true, "dim": 0.2, "blur": false } }
        }
        """.utf8), forKey: AppearancePreferences.legacyKey)
        let store = WindowAppearanceStore(defaults: defaults, systemIsDark: false)
        #expect(store.background(for: .app).style == .wallpaper && store.background(for: .app).usesSystemWallpaper)
        #expect(store.background(for: .editors).style == .transparent)
        #expect(store.background(for: .editors).tint == 0.2 && store.background(for: .editors).transparentBlur > 0)
        store.preferences.app.theme.darkID = AppTheme.classicDark.id
        #expect(store.background(for: .app).style == .wallpaper)
    }

    @Test func olderSingleWorkspaceDefaultsMigrateAsWell() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("wallpaper", forKey: "workspaceBackground.style")
        defaults.set("/Wallpapers/Old.png", forKey: "workspaceBackground.wallpaperPath")
        defaults.set(true, forKey: "GlassSolidBackground")
        let settings = AppearancePreferences(migrating: defaults)
        #expect(settings.editors.background.style == .wallpaper && settings.editors.background.picture == "/Wallpapers/Old.png")
        #expect(settings.app.background.style == .solid && !settings.app.background.showGrid)
    }

    @Test func legacyGridMigrationDropsCustomSolidColorAndPlainKeepsIt() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data("""
        {
            "app": { "day": { "style": "grid", "solidRGB": 16711680 } },
            "editors": { "day": { "style": "dots", "solidRGB": 65280 } }
        }
        """.utf8), forKey: AppearancePreferences.legacyKey)
        let gridAndDots = AppearancePreferences(migrating: defaults)
        #expect(gridAndDots.app.background.showGrid && gridAndDots.app.background.solidRGB == nil && !gridAndDots.app.background.needsTextBacking)
        #expect(gridAndDots.editors.background.showGrid && gridAndDots.editors.background.solidRGB == nil && !gridAndDots.editors.background.needsTextBacking)

        defaults.set(Data("""
        {
            "app": { "day": { "solidRGB": 255 } },
            "editors": { "day": { "style": "plain", "solidRGB": 16711680 } }
        }
        """.utf8), forKey: AppearancePreferences.legacyKey)
        let omittedAndPlain = AppearancePreferences(migrating: defaults)
        #expect(omittedAndPlain.app.background.showGrid && omittedAndPlain.app.background.solidRGB == nil)
        #expect(!omittedAndPlain.editors.background.showGrid && omittedAndPlain.editors.background.solidRGB == 0xFF0000)
        #expect(omittedAndPlain.editors.background.needsTextBacking)
    }

    @Test func v2DecodingToleratesMissingFieldsAndNeverOverwritesUnreadableBlob() throws {
        let partial = Data("""
        {
            "app": {
                "theme": { "mode": "dark" },
                "background": { "style": "wallpaper" }
            }
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(AppearancePreferences.self, from: partial)
        #expect(decoded.app.theme.mode == .dark)
        #expect(decoded.app.theme.lightID == AppTheme.classicLight.id && decoded.app.theme.darkID == AppTheme.classicDark.id)
        #expect(decoded.app.background.style == .wallpaper && decoded.app.background.showGrid && decoded.app.background.systemBlur == 0.3)
        #expect(decoded.editors == SurfaceAppearance() && !decoded.editorsMirrorApp)

        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let unreadable = Data(#"{"app":"not-an-object"}"#.utf8)
        defaults.set(unreadable, forKey: AppearancePreferences.key)
        defaults.set("dark", forKey: AppAppearance.key)

        let store = WindowAppearanceStore(defaults: defaults, systemIsDark: false)
        #expect(store.preferences.app.theme.mode == .dark)
        #expect(defaults.data(forKey: AppearancePreferences.key) == unreadable, "must not overwrite an unreadable V2 blob")
        #expect(defaults.data(forKey: AppearancePreferences.backupKey) == unreadable, "copies unreadable blob to backup key")
    }

    @Test func appModeAppliesToNSAppWhileSystemIsDarkTracksSystemNotifications() throws {
        #expect(AppAppearance.automatic.nsAppearance == nil)
        #expect(AppAppearance.light.nsAppearance?.name == .aqua)
        #expect(AppAppearance.dark.nsAppearance?.name == .darkAqua)

        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = NotificationCenter()
        let macOSDark = Mutex(false)
        var applied: [NSAppearance.Name?] = []

        let store = WindowAppearanceStore(
            defaults: defaults,
            appliesAppAppearance: true,
            systemAppearance: { macOSDark.withLock { $0 } },
            effectiveAppearanceIsDark: { nil },
            observeEffectiveAppearance: { _ in nil },
            systemNotificationCenter: center,
            applyNSAppAppearance: { applied.append($0?.name) }
        )
        #expect(applied == [nil])
        #expect(!store.systemIsDark)

        store.preferences.app.theme.mode = .dark
        #expect(applied == [nil, .darkAqua])
        #expect(!store.systemIsDark, "forcing NSApp dark must not flip systemIsDark")

        // Changing Editors' Mode does not overwrite NSApp.appearance.
        store.preferences.editors.theme.mode = .light
        #expect(applied == [nil, .darkAqua])

        store.preferences.app.theme.mode = .light
        #expect(applied == [nil, .darkAqua, .aqua])

        // System notification updates systemIsDark even while App Windows' Mode is forced Light.
        macOSDark.withLock { $0 = true }
        center.post(name: WindowAppearanceStore.systemThemeChangedNotification, object: nil)
        #expect(store.systemIsDark)

        store.preferences.app.theme.mode = .automatic
        #expect(applied == [nil, .darkAqua, .aqua, nil])
    }

    @Test func systemModeReadsAndObservesEffectiveAppearanceAndUsesSystemStyleWhenForced() async throws {
        final class FakeApp: NSObject {
            var appearance: NSAppearance? {
                didSet { effectiveAppearance = appearance ?? systemAppearance }
            }
            var systemAppearance: NSAppearance = NSAppearance(named: .aqua)! {
                didSet { effectiveAppearance = appearance ?? systemAppearance }
            }
            @objc dynamic var effectiveAppearance: NSAppearance = NSAppearance(named: .aqua)!
        }

        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = NotificationCenter()
        let fakeApp = FakeApp()
        let appleInterfaceStyleDark = Mutex(false)

        let store = WindowAppearanceStore(
            defaults: defaults,
            appliesAppAppearance: true,
            systemAppearance: { appleInterfaceStyleDark.withLock { $0 } },
            effectiveAppearanceIsDark: {
                fakeApp.appearance == nil ? fakeApp.effectiveAppearance.isDarkAppearance : nil
            },
            observeEffectiveAppearance: { onChange in
                fakeApp.observe(\.effectiveAppearance, options: [.new]) { _, _ in onChange() }
            },
            systemNotificationCenter: center,
            applyNSAppAppearance: { fakeApp.appearance = $0 }
        )
        #expect(!store.systemIsDark)

        // Auto appearance turns Dark at sunset without setting AppleInterfaceStyle.
        // Even if the distributed notification fires before effectiveAppearance updates, KVO catches the switch.
        center.post(name: WindowAppearanceStore.systemThemeChangedNotification, object: nil)
        #expect(!store.systemIsDark)
        fakeApp.systemAppearance = NSAppearance(named: .darkAqua)!
        await Task.yield()
        #expect(store.systemIsDark, "KVO on effectiveAppearance must update systemIsDark under Auto appearance")

        // Forcing App Windows Mode Light overrides NSApp.effectiveAppearance to Aqua, which KVO must ignore.
        store.preferences.app.theme.mode = .light
        await Task.yield()
        #expect(fakeApp.appearance?.name == .aqua)
        #expect(store.systemIsDark, "forcing Mode Light must not overwrite systemIsDark from NSApp.effectiveAppearance")

        // While Mode is forced, AppleInterfaceStyle notifications still update systemIsDark.
        appleInterfaceStyleDark.withLock { $0 = false }
        center.post(name: WindowAppearanceStore.systemThemeChangedNotification, object: nil)
        #expect(!store.systemIsDark)

        // Returning to Mode System clears NSApp.appearance and refreshes systemIsDark from effectiveAppearance.
        store.preferences.app.theme.mode = .automatic
        #expect(fakeApp.appearance == nil)
        #expect(store.systemIsDark, "returning to Mode System must read macOS's dark effectiveAppearance")
    }

    @Test func nativeBlurMappingAndUnavailableSymbolAreSafe() {
        let radii = (0...100).map { WindowBackgroundBlur.radius(for: Double($0) / 100) }
        #expect(radii.first == 0 && radii.last == 32 && radii == radii.sorted())
        #expect(WindowBackgroundBlur.radius(for: 0.5) == 16)
        #expect(WindowBackgroundBlur.radius(for: .nan) == 0)
        #expect(WindowBackgroundBlur.radius(for: 4) == 32)
        #expect(WindowBackgroundBlur.resolve { _, _ in nil } == nil)
        #expect(!WindowBackgroundBlur.apply(32, to: 1, functions: nil))

        let connection: WindowBackgroundBlur.Connection = { 7 }
        let setter: WindowBackgroundBlur.Setter = { connection, window, radius in
            connection == 7 && window == 15 && radius == 16 ? 0 : -1
        }
        let functions = WindowBackgroundBlur.resolve { _, symbol in
            switch String(cString: symbol) {
            case "SLSMainConnectionID": unsafeBitCast(connection, to: UnsafeMutableRawPointer.self)
            case "CGSSetWindowBackgroundBlurRadius": unsafeBitCast(setter, to: UnsafeMutableRawPointer.self)
            default: nil
            }
        }
        #expect(WindowBackgroundBlur.apply(16, to: 15, functions: functions))
        #expect(!WindowBackgroundBlur.apply(16, to: -1, functions: functions))
        #expect(!WindowBackgroundBlur.apply(32, to: 15, functions: functions))
    }

    @Test func deadAndLegacyWallpapersAreSanitizedOnLoadAndWhenEnteringWallpaper() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let valid = directory.appendingPathComponent("valid.png")
        try Self.write(Self.image(width: 40, height: 30, red: 0.3), to: valid, type: .png)
        let corrupt = directory.appendingPathComponent("corrupt.png")
        try Data("not an image".utf8).write(to: corrupt)
        let goneLight = directory.appendingPathComponent("Old.app/Contents/Resources/GlassLight.heic").path
        let goneDark = directory.appendingPathComponent("Old.app/Contents/Resources/GlassDark.heic").path
        let goneCustom = directory.appendingPathComponent("missing.png").path

        // Saved V2 preferences sanitize dead paths on load and persist the cleaned choice.
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var saved = AppearancePreferences()
        saved.app.background = BackgroundChoice(style: .wallpaper, picture: goneLight)
        saved.editors.background = BackgroundChoice(style: .solid, picture: goneCustom)
        defaults.set(try JSONEncoder().encode(saved), forKey: AppearancePreferences.key)

        let loaded = WindowAppearanceStore(defaults: defaults, systemIsDark: false)
        #expect(loaded.preferences.app.background.picture == GlassPicture.BuiltIn.light.rawValue)
        #expect(loaded.preferences.editors.background.picture == "")
        let persisted = try JSONDecoder().decode(
            AppearancePreferences.self,
            from: try #require(defaults.data(forKey: AppearancePreferences.key))
        )
        #expect(persisted == loaded.preferences)

        // Switching Solid -> Wallpaper and Transparent -> Wallpaper sanitizes dead paths and maps legacy Glass*.heic.
        var fromSolid = BackgroundChoice(style: .solid, picture: goneDark)
        fromSolid.selectStyle(.wallpaper)
        #expect(fromSolid.style == .wallpaper && fromSolid.picture == GlassPicture.BuiltIn.dark.rawValue)

        var fromTransparent = BackgroundChoice(style: .transparent, picture: corrupt.path)
        fromTransparent.selectStyle(.wallpaper)
        #expect(fromTransparent.style == .wallpaper && fromTransparent.picture == "")

        var withValid = BackgroundChoice(style: .solid, picture: valid.path)
        withValid.selectStyle(.wallpaper)
        #expect(withValid.picture == valid.path)

        var withBuiltIn = BackgroundChoice(style: .solid, picture: GlassPicture.BuiltIn.light.rawValue)
        withBuiltIn.selectStyle(.wallpaper)
        #expect(withBuiltIn.picture == GlassPicture.BuiltIn.light.rawValue)

        // Undecodable paths are never prepended into recentWallpapers.
        #expect(BackgroundChoice.recentPathsIncludingSelected(goneCustom, recent: [valid.path]) == [valid.path])
        #expect(BackgroundChoice.recentPathsIncludingSelected(corrupt.path, recent: [valid.path]) == [valid.path])
        #expect(BackgroundChoice.recentPathsIncludingSelected(valid.path, recent: []) == [valid.path])
        #expect(BackgroundChoice.recentPathsIncludingSelected(valid.path, recent: [valid.path]) == [valid.path])
    }

    @Test func commandPaletteWallpaperAsksForDesktopPictureOnlyWhenUsingSystemTile() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let valid = directory.appendingPathComponent("valid.png")
        try Self.write(Self.image(width: 40, height: 30, red: 0.6), to: valid, type: .png)

        var system = BackgroundChoice(style: .solid, picture: "")
        let systemAsked = system.selectStyle(.wallpaper, askForSystemDesktopPicture: true)
        #expect(systemAsked)
        #expect(system.style == .wallpaper && system.readsAnyDesktopPicture)

        // A dead custom path clears to System and asks for desktop picture permission.
        var dead = BackgroundChoice(style: .solid, picture: directory.appendingPathComponent("gone.png").path)
        let deadAsked = dead.selectStyle(.wallpaper, askForSystemDesktopPicture: true)
        #expect(deadAsked)
        #expect(dead.picture == "" && dead.readsAnyDesktopPicture)

        // A valid custom wallpaper or built-in keeps its tile without prompting.
        var custom = BackgroundChoice(style: .solid, picture: valid.path)
        let customAsked = custom.selectStyle(.wallpaper, askForSystemDesktopPicture: true)
        #expect(!customAsked)
        #expect(custom.picture == valid.path && !custom.readsAnyDesktopPicture)

        var builtIn = BackgroundChoice(style: .solid, picture: GlassPicture.BuiltIn.light.rawValue)
        let builtInAsked = builtIn.selectStyle(.wallpaper, askForSystemDesktopPicture: true)
        #expect(!builtInAsked)
        #expect(!builtIn.readsAnyDesktopPicture)

        // Switching to Solid or Transparent never asks.
        var solid = BackgroundChoice(style: .wallpaper, picture: "")
        let solidAsked = solid.selectStyle(.solid, askForSystemDesktopPicture: true)
        #expect(!solidAsked)
        #expect(!solid.readsAnyDesktopPicture)
    }

    @Test func windowAppearanceHostRetriesBlurClearUntilWindowNumberIsValid() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let host = WindowAppearanceHost()
        window.contentView?.addSubview(host)

        var currentWindowNumber = 42
        var setterSucceeds = true
        var calls: [(radius: Int32, windowNumber: Int)] = []
        host.windowNumberProvider = { _ in currentWindowNumber }
        host.applyBlur = { radius, number in
            calls.append((radius, number))
            return number > 0 && setterSucceeds
        }

        // Enter Transparent with blur on a numbered window.
        host.update(WindowAppearanceSettings(appearance: .darkAqua, isDark: true, transparent: true, blur: 16))
        host.applyNow()
        #expect(window.appearance?.name == .darkAqua)
        #expect(!window.isOpaque && window.backgroundColor == .clear)
        #expect(host.appliedBlur == 16)
        #expect(calls.count == 1 && calls[0].radius == 16 && calls[0].windowNumber == 42)

        // Leave Transparent while windowNumber <= 0 (ordered out): background restores, blur stays pending.
        currentWindowNumber = -1
        host.update(WindowAppearanceSettings(appearance: .darkAqua, isDark: true, transparent: false, blur: 16))
        host.applyNow()
        #expect(window.isOpaque)
        #expect(host.appliedBlur == 16)
        #expect(calls.count == 2 && calls[1].radius == 0 && calls[1].windowNumber == -1)

        // Number returns, but setter fails: blur still stays pending.
        currentWindowNumber = 42
        setterSucceeds = false
        host.applyNow()
        #expect(host.appliedBlur == 16)
        #expect(calls.count == 3 && calls[2].radius == 0 && calls[2].windowNumber == 42)

        // Setter succeeds on retry: blur clears and subsequent applies do not re-send 0.
        setterSucceeds = true
        host.applyNow()
        #expect(host.appliedBlur == nil)
        #expect(calls.count == 4 && calls[3].radius == 0 && calls[3].windowNumber == 42)
        host.applyNow()
        #expect(calls.count == 4)

        // If a hosting update clears window.appearance, applyNow restores Dark Aqua.
        window.appearance = nil
        host.applyNow()
        #expect(window.appearance?.name == .darkAqua)

        host.restore()
    }

    /// One size per photo, whatever the window's: its own, or the screen-aware cap when it has more.
    @Test func aPhotoDecodesAtOneCappedSizeForEveryWindow() {
        let cap = WorkspaceBackground.minimumBackdropCap
        #expect(cap == 2560)
        // The owner's photos, 3840 x 2560, and a portrait one: the longest side takes the cap.
        #expect(WorkspaceBackground.decodeSize(image: CGSize(width: 3840, height: 2560), cap: cap, blurred: false) == 2560)
        #expect(WorkspaceBackground.decodeSize(image: CGSize(width: 4000, height: 6000), cap: cap, blurred: false) == 2560)
        #expect(WorkspaceBackground.decodeSize(image: CGSize(width: 3840, height: 2560), cap: cap, blurred: true) == 640)
        // A photo under the cap keeps its own size.
        #expect(WorkspaceBackground.decodeSize(image: CGSize(width: 800, height: 600), cap: cap, blurred: false) == 800)
        #expect(WorkspaceBackground.decodeSize(image: CGSize(width: 800, height: 600), cap: cap, blurred: true) == 200)
        #expect(WorkspaceBackground.decodeSize(image: .zero, cap: cap, blurred: false) == 0)
    }

    /// Screen-aware cap keeps stretch to ~1.33x across Air, 4K and 5K, with a 2,560 px floor.
    @Test func theScreenAwareCapTracksTheWidestConnectedDisplay() {
        #expect(WorkspaceBackground.backdropCap(widestBackingWidth: 0) == 2560)
        #expect(WorkspaceBackground.backdropCap(widestBackingWidth: 1920) == 2560)
        #expect(WorkspaceBackground.backdropCap(widestBackingWidth: 3420) == 2565)
        #expect(WorkspaceBackground.backdropCap(widestBackingWidth: 3840) == 2880)
        #expect(WorkspaceBackground.backdropCap(widestBackingWidth: 5120) == 3840)
    }

    /// Standalone popups pick the smallest power-of-two JPEG fraction that still covers their pixels.
    @Test func compactDecodeUsesPowerOfTwoScaleForSmallWindows() {
        let photo = CGSize(width: 3840, height: 2560)
        // 800x520 pt at 2x (1600x1040 px) fits in 1/2 scale (1920x1280).
        #expect(WorkspaceBackground.compactDecodeSize(image: photo, bounds: CGSize(width: 1600, height: 1040), cap: 2565, blurred: false) == 1920)
        // 800x520 pt at 1x fits in 1/4 scale (960x640).
        #expect(WorkspaceBackground.compactDecodeSize(image: photo, bounds: CGSize(width: 800, height: 520), cap: 2560, blurred: false) == 960)
        // An 8K photo covering 1600x1040 fits in 1/4 scale (1920).
        #expect(WorkspaceBackground.compactDecodeSize(image: CGSize(width: 7680, height: 5120), bounds: CGSize(width: 1600, height: 1040), cap: 2565, blurred: false) == 1920)
        // Portrait photo behind landscape popup needs 2400 px longest side: falls back to cap instead of stretching.
        #expect(WorkspaceBackground.compactDecodeSize(image: CGSize(width: 2560, height: 3840), bounds: CGSize(width: 1600, height: 1040), cap: 2565, blurred: false) == 2565)
        // Blurred backdrops keep their quarter-size decode.
        #expect(WorkspaceBackground.compactDecodeSize(image: photo, bounds: CGSize(width: 1600, height: 1040), cap: 2565, blurred: true) == 642)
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
        // A deleted or unreadable wallpaper has no size, and GlassPicture.resolve falls back to Sukusho’s built-in picture.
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
    /// lives in memory only, so no preference is written, and reloads the store
    /// without persisting so test order cannot affect the result.
    private static func withWorkspaceWallpaper<T>(_ path: String, _ body: () async throws -> T) async throws -> T {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var on = previous
        var preferences = AppearancePreferences()
        preferences.editors.background = BackgroundChoice(style: .wallpaper, picture: path, dim: 0.8, pictureBlur: 0.9)
        preferences.app = preferences.editors
        on[AppearancePreferences.key] = try JSONEncoder().encode(preferences)
        defaults.setVolatileDomain(on, forName: UserDefaults.argumentDomain)
        WindowAppearanceStore.shared.reload()
        defer {
            defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain)
            WindowAppearanceStore.shared.reload()
        }
        let isolated = WindowAppearanceStore(defaults: defaults)
        #expect(isolated.background(for: .editors) == preferences.editors.background)
        #expect(WindowAppearanceStore.shared.background(for: .editors) == preferences.editors.background)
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
