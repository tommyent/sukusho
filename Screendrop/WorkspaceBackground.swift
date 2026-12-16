//
//  WorkspaceBackground.swift
//  Screendrop
//

import AppKit
import CoreFoundation
import Darwin
import Observation
import CoreGraphics
import Foundation
import ImageIO

/// Window backgrounds in Settings › Appearance › Background.
/// These settings apply to the app's windows on screen.
nonisolated enum WorkspaceBackground {
    enum Style: String, Codable, CaseIterable, Identifiable, Sendable {
        case solid, wallpaper, transparent

        var id: Self { self }
        var title: String { rawValue.capitalized }
    }

    static let defaultDim = 0.3
    static let dimRange = 0.0...0.8
    static let blurRange = 0.0...1.0
    static let wallpaperBlurRadius = 30.0
    private static let blurredDecodeDivisor: CGFloat = 4
    /// Floor on a backdrop's longest-side decode cap, in pixels.
    static let minimumBackdropCap = 2560

    static func shown(_ style: Style, reduceTransparency: Bool, increaseContrast: Bool) -> Style {
        reduceTransparency || increaseContrast ? .solid : style
    }

    static func dimOpacity(_ dim: Double) -> Double { dim.clamped(to: dimRange) }

    /// Screen-aware cap on a backdrop's longest side: at most ~1.33× stretch on every connected display
    /// (e.g. 2,565 px on a 3,420 px Air, 2,880 px on 4K, 3,840 px on 5K), with a 2,560 px floor.
    static func backdropCap(widestBackingWidth: CGFloat) -> Int {
        guard widestBackingWidth.isFinite, widestBackingWidth > 0 else { return minimumBackdropCap }
        return max(minimumBackdropCap, Int((widestBackingWidth * 0.75).rounded()))
    }

    /// Reads the widest backing pixel dimension across all connected screens.
    @MainActor
    static func currentBackdropCap() -> Int {
        let widest = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }.max() ?? 0
        return backdropCap(widestBackingWidth: widest)
    }

    /// The longest side, in pixels, to decode an `image`-sized photo at for a backdrop: the photo's own, or `cap`
    /// when it has more; a quarter of that when blurred. The window's size plays no part, so every window on a
    /// photo shares one decode and a resize decodes nothing.
    static func decodeSize(image: CGSize, cap: Int, blurred: Bool) -> Int {
        guard image.width > 0, image.height > 0, cap > 0 else { return 0 }
        let longest = min(max(image.width, image.height), CGFloat(cap)) / (blurred ? blurredDecodeDivisor : 1)
        return max(1, Int(longest.rounded(.up)))
    }

    /// Compact decode size for a small standalone window (e.g. the ⌃⌘V popup when no larger window holds the photo):
    /// picks the smallest power-of-two fraction (`1/8`, `1/4`, `1/2`) of the photo's longest side that still covers
    /// `bounds` at >= 1:1, staying on ImageIO's fast JPEG DCT downscale path; falls back to `decodeSize` otherwise.
    static func compactDecodeSize(image: CGSize, bounds: CGSize, cap: Int, blurred: Bool) -> Int {
        let full = decodeSize(image: image, cap: cap, blurred: blurred)
        guard !blurred, full > 0, image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return full }
        let photoLongest = max(image.width, image.height)
        let needed = photoLongest * max(bounds.width / image.width, bounds.height / image.height)
        for divisor in [8, 4, 2] {
            let candidate = Int((photoLongest / CGFloat(divisor)).rounded(.up))
            if CGFloat(candidate) >= needed && candidate < full {
                return candidate
            }
        }
        return full
    }

    /// A photo's pixel size as shown, with EXIF rotation applied, read from its
    /// header without decoding it. Nil when the file is gone or isn't an image.
    static func pixelSize(of url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        // Orientations 5 to 8 turn the photo a quarter.
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}

nonisolated enum BackgroundDestination: String, CaseIterable, Identifiable, Sendable {
    case app = "App Windows", editors = "Editors"
    var id: Self { self }
}

nonisolated enum AppAppearance: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic, light, dark

    static let key = "appAppearance"

    var id: Self { self }
    var title: String { self == .automatic ? "System" : rawValue.capitalized }

    func usesDarkSlot(systemIsDark: Bool) -> Bool {
        self == .dark || (self == .automatic && systemIsDark)
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .automatic: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

nonisolated struct SurfaceTheme: Codable, Equatable, Sendable {
    var mode: AppAppearance = .automatic
    var lightID = AppTheme.classicLight.id
    var darkID = AppTheme.classicDark.id

    subscript(dark: Bool) -> String {
        get { dark ? darkID : lightID }
        set {
            if dark { darkID = newValue } else { lightID = newValue }
        }
    }

    func theme(systemIsDark: Bool) -> AppTheme {
        let dark = mode.usesDarkSlot(systemIsDark: systemIsDark)
        return AppTheme.named(self[dark], dark: dark)
    }

    init(mode: AppAppearance = .automatic, lightID: String = AppTheme.classicLight.id, darkID: String = AppTheme.classicDark.id) {
        self.mode = mode
        self.lightID = lightID
        self.darkID = darkID
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        mode = try container.decodeIfPresent(AppAppearance.self, forKey: .mode) ?? defaults.mode
        lightID = try container.decodeIfPresent(String.self, forKey: .lightID) ?? defaults.lightID
        darkID = try container.decodeIfPresent(String.self, forKey: .darkID) ?? defaults.darkID
    }

    init(migrating defaults: UserDefaults) {
        mode = defaults.string(forKey: AppAppearance.key).flatMap(AppAppearance.init) ?? .automatic
        lightID = AppTheme.named(defaults.string(forKey: AppTheme.lightKey), dark: false).id
        darkID = AppTheme.named(defaults.string(forKey: AppTheme.darkKey), dark: true).id
    }
}

nonisolated struct BackgroundChoice: Codable, Equatable, Sendable {
    var style: WorkspaceBackground.Style = .solid
    var showGrid = true
    var solidRGB: UInt32?
    var picture = ""
    var dim = WorkspaceBackground.defaultDim
    var systemBlur = 0.3
    var pictureBlur = 0.0
    var tint = WorkspaceBackground.defaultDim
    var transparentBlur = 0.0
    var readsAnyDesktopPicture = false

    init(
        style: WorkspaceBackground.Style = .solid,
        showGrid: Bool = true,
        solidRGB: UInt32? = nil,
        picture: String = "",
        dim: Double = WorkspaceBackground.defaultDim,
        systemBlur: Double = 0.3,
        pictureBlur: Double = 0.0,
        tint: Double = WorkspaceBackground.defaultDim,
        transparentBlur: Double = 0.0,
        readsAnyDesktopPicture: Bool = false
    ) {
        self.style = style
        self.showGrid = showGrid
        self.solidRGB = solidRGB
        self.picture = picture
        self.dim = dim
        self.systemBlur = systemBlur
        self.pictureBlur = pictureBlur
        self.tint = tint
        self.transparentBlur = transparentBlur
        self.readsAnyDesktopPicture = readsAnyDesktopPicture
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        style = try container.decodeIfPresent(WorkspaceBackground.Style.self, forKey: .style) ?? defaults.style
        showGrid = try container.decodeIfPresent(Bool.self, forKey: .showGrid) ?? defaults.showGrid
        solidRGB = try container.decodeIfPresent(UInt32.self, forKey: .solidRGB) ?? defaults.solidRGB
        picture = try container.decodeIfPresent(String.self, forKey: .picture) ?? defaults.picture
        dim = try container.decodeIfPresent(Double.self, forKey: .dim) ?? defaults.dim
        systemBlur = try container.decodeIfPresent(Double.self, forKey: .systemBlur) ?? defaults.systemBlur
        pictureBlur = try container.decodeIfPresent(Double.self, forKey: .pictureBlur) ?? defaults.pictureBlur
        tint = try container.decodeIfPresent(Double.self, forKey: .tint) ?? defaults.tint
        transparentBlur = try container.decodeIfPresent(Double.self, forKey: .transparentBlur) ?? defaults.transparentBlur
        readsAnyDesktopPicture = try container.decodeIfPresent(Bool.self, forKey: .readsAnyDesktopPicture) ?? defaults.readsAnyDesktopPicture
    }

    var usesSystemWallpaper: Bool { picture.isEmpty }

    var wallpaperBlur: Double {
        get { usesSystemWallpaper ? systemBlur : pictureBlur }
        set {
            if usesSystemWallpaper { systemBlur = newValue } else { pictureBlur = newValue }
        }
    }

    var wallpaperBlurRadius: Double { wallpaperBlur.clamped(to: WorkspaceBackground.blurRange) * WorkspaceBackground.wallpaperBlurRadius }

    var needsTextBacking: Bool { style != .solid || solidRGB != nil }

    /// Maps an undecodable absolute wallpaper path to a built-in (for legacy
    /// `GlassLight.heic`/`GlassDark.heic` paths) or clears it to `""` (System).
    static func sanitizedPicture(_ picture: String, decodes: (URL) -> Bool = GlassPicture.decodes) -> String {
        guard picture.hasPrefix("/") else { return picture }
        let url = URL(fileURLWithPath: picture)
        if decodes(url) { return picture }
        switch url.lastPathComponent {
        case "GlassLight.heic": return GlassPicture.BuiltIn.light.rawValue
        case "GlassDark.heic": return GlassPicture.BuiltIn.dark.rawValue
        default: return ""
        }
    }

    mutating func sanitizePicture(decodes: (URL) -> Bool = GlassPicture.decodes) {
        picture = Self.sanitizedPicture(picture, decodes: decodes)
    }

    /// Switches to `newStyle`. Entering `.wallpaper` sanitizes a dead custom path; when
    /// `askForSystemDesktopPicture` is true and the result uses the System wallpaper, enables
    /// `readsAnyDesktopPicture` and returns true so the caller can prompt macOS once.
    @discardableResult
    mutating func selectStyle(
        _ newStyle: WorkspaceBackground.Style,
        askForSystemDesktopPicture: Bool = false,
        decodes: (URL) -> Bool = GlassPicture.decodes
    ) -> Bool {
        style = newStyle
        guard newStyle == .wallpaper else { return false }
        sanitizePicture(decodes: decodes)
        if askForSystemDesktopPicture && usesSystemWallpaper {
            readsAnyDesktopPicture = true
            return true
        }
        return false
    }

    /// Prepends the selected custom path to `recent` only if it is a decodable absolute path
    /// not already present in `recent`.
    static func recentPathsIncludingSelected(
        _ picture: String,
        recent: [String],
        decodes: (URL) -> Bool = GlassPicture.decodes
    ) -> [String] {
        guard picture.hasPrefix("/"),
              !recent.contains(picture),
              decodes(URL(fileURLWithPath: picture)) else { return recent }
        return [picture] + recent
    }
}

nonisolated struct SurfaceAppearance: Codable, Equatable, Sendable {
    var theme = SurfaceTheme()
    var background = BackgroundChoice()

    init(theme: SurfaceTheme = SurfaceTheme(), background: BackgroundChoice = BackgroundChoice()) {
        self.theme = theme
        self.background = background
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        theme = try container.decodeIfPresent(SurfaceTheme.self, forKey: .theme) ?? SurfaceTheme()
        background = try container.decodeIfPresent(BackgroundChoice.self, forKey: .background) ?? BackgroundChoice()
    }
}

nonisolated struct AppearancePreferences: Codable, Equatable, Sendable {
    static let key = "WindowAppearancePreferencesV2"
    static let backupKey = "WindowAppearancePreferencesV2.unreadableBackup"
    static let legacyKey = "WindowBackgroundPreferencesV1"

    var app = SurfaceAppearance()
    var editors = SurfaceAppearance()
    var editorsMirrorApp = false

    init(app: SurfaceAppearance = SurfaceAppearance(), editors: SurfaceAppearance = SurfaceAppearance(), editorsMirrorApp: Bool = false) {
        self.app = app
        self.editors = editors
        self.editorsMirrorApp = editorsMirrorApp
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        app = try container.decodeIfPresent(SurfaceAppearance.self, forKey: .app) ?? SurfaceAppearance()
        editors = try container.decodeIfPresent(SurfaceAppearance.self, forKey: .editors) ?? SurfaceAppearance()
        editorsMirrorApp = try container.decodeIfPresent(Bool.self, forKey: .editorsMirrorApp) ?? false
    }

    subscript(destination: BackgroundDestination) -> SurfaceAppearance {
        get { destination == .app ? app : editors }
        set {
            if destination == .app { app = newValue } else { editors = newValue }
        }
    }

    func source(for destination: BackgroundDestination) -> BackgroundDestination {
        destination == .editors && editorsMirrorApp ? .app : destination
    }

    func appearance(for destination: BackgroundDestination) -> SurfaceAppearance {
        self[source(for: destination)]
    }

    func sanitizingPictures(decodes: (URL) -> Bool = GlassPicture.decodes) -> AppearancePreferences {
        var copy = self
        copy.app.background.sanitizePicture(decodes: decodes)
        copy.editors.background.sanitizePicture(decodes: decodes)
        return copy
    }

    init(migrating defaults: UserDefaults) {
        app.theme = SurfaceTheme(migrating: defaults)
        editors.theme = app.theme
        let primaryBackdrop = app.theme.theme(systemIsDark: false).ground.backdrop

        if let data = defaults.data(forKey: Self.legacyKey),
           let legacy = try? JSONDecoder().decode(LegacyBackgrounds.self, from: data) {
            // Day was the primary choice. Keep it regardless of when the upgrade first launches.
            app.background = legacy.app.day.migrated(glass: primaryBackdrop)
            editors.background = legacy.editors.day.migrated()
            if legacy.appFollowsTheme == true, let backdrop = primaryBackdrop {
                app.background = Self.legacyGlass(backdrop)
            }
        } else {
            let picture = defaults.string(forKey: "workspaceBackground.wallpaperPath") ?? ""
            let oldStyle = defaults.string(forKey: "workspaceBackground.style")
            let style = oldStyle == "wallpaper" && picture.isEmpty ? "grid" : oldStyle
            editors.background = LegacyBackground(
                style: style, picture: picture,
                dim: defaults.object(forKey: "workspaceBackground.dim") as? Double,
                blur: defaults.object(forKey: "workspaceBackground.blur") as? Bool
            ).migrated()
            app.background = editors.background

            let glassPath = defaults.string(forKey: GlassPicture.pathKey)
            let glassSolid = defaults.object(forKey: GlassPicture.solidBackgroundKey) as? Bool
            let backdrop = primaryBackdrop
                ?? (glassPath != nil || glassSolid != nil ? AppTheme.glassLight.ground.backdrop : nil)
            if let backdrop {
                app.background = Self.legacyGlass(backdrop)
                app.background.picture = glassPath ?? ""
                if glassSolid == true { app.background.style = .solid }
            }
        }
    }

    private static func legacyGlass(_ backdrop: AppTheme.Backdrop) -> BackgroundChoice {
        BackgroundChoice(style: .wallpaper, showGrid: false, dim: WorkspaceBackground.dimOpacity(backdrop.dim),
                         systemBlur: min(1, backdrop.blur / WorkspaceBackground.wallpaperBlurRadius))
    }
}

private nonisolated struct LegacyBackgrounds: Decodable {
    struct Destination: Decodable {
        var day: LegacyBackground
    }

    var app: Destination
    var editors: Destination
    var appFollowsTheme: Bool?
}

private nonisolated struct LegacyBackground: Decodable {
    var style: String?
    var picture: String?
    var dim: Double?
    var blur: Bool?
    var solidRGB: UInt32?
    var usesGlassDimDefault: Bool?
    var transparent: Bool?
    var readsAnyDesktopPicture: Bool?

    func migrated(glass: AppTheme.Backdrop? = nil) -> BackgroundChoice {
        let strength = WorkspaceBackground.dimOpacity(
            (usesGlassDimDefault == true ? glass?.dim : nil) ?? dim ?? WorkspaceBackground.defaultDim
        )
        let isLegacyGrid = style == nil || style == "grid" || style == "dots"
        var result = BackgroundChoice(
            style: transparent == true ? .transparent : style == "wallpaper" ? .wallpaper : .solid,
            showGrid: isLegacyGrid,
            solidRGB: isLegacyGrid ? nil : solidRGB,
            picture: picture ?? "",
            dim: strength, tint: strength,
            transparentBlur: transparent == true ? 0.5 : 0,
            readsAnyDesktopPicture: readsAnyDesktopPicture == true
        )
        if let blur {
            let radius = blur ? glass?.blur ?? 24 : 0
            result.wallpaperBlur = (radius / WorkspaceBackground.wallpaperBlurRadius).clamped(to: WorkspaceBackground.blurRange)
        }
        return result
    }
}

@MainActor @Observable final class WindowAppearanceStore {
    static let shared = WindowAppearanceStore(appliesAppAppearance: true)
    nonisolated static let systemThemeChangedNotification = Notification.Name("AppleInterfaceThemeChangedNotification")

    /// Reads macOS's Light/Dark setting from `AppleInterfaceStyle` while App Windows' Mode is forced
    /// (when `NSApp.effectiveAppearance` reflects Sukusho's own `NSApp.appearance` override), or before `NSApp` exists.
    nonisolated static func systemAppearsDark() -> Bool {
        let style = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String
        return style?.caseInsensitiveCompare("Dark") == .orderedSame
    }

    /// Reads `NSApp.effectiveAppearance` while App Windows' Mode is System (`NSApp.appearance == nil`),
    /// which stays accurate under macOS Auto appearance without relying on `AppleInterfaceStyle`.
    static func defaultEffectiveAppearanceIsDark() -> Bool? {
        guard let app = NSApp, app.appearance == nil else { return nil }
        return app.effectiveAppearance.isDarkAppearance
    }

    /// Observes `NSApp.effectiveAppearance` via KVO because `AppleInterfaceThemeChangedNotification`
    /// can arrive before `effectiveAppearance` has updated.
    static func defaultObserveEffectiveAppearance(_ onChange: @escaping @Sendable () -> Void) -> AnyObject? {
        NSApp?.observe(\.effectiveAppearance, options: [.new]) { _, _ in onChange() }
    }

    private let defaults: UserDefaults
    private let appliesAppAppearance: Bool
    private let observesSystemAppearance: Bool
    private let systemAppearance: @Sendable () -> Bool
    private let effectiveAppearanceIsDark: @MainActor () -> Bool?
    private let observeEffectiveAppearance: @MainActor (@escaping @Sendable () -> Void) -> AnyObject?
    private let applyNSAppAppearance: @MainActor (NSAppearance?) -> Void
    var preferences: AppearancePreferences {
        didSet {
            if !isReloading && preferences != oldValue { save() }
            if !isReloading && preferences.app.theme.mode != oldValue.app.theme.mode {
                if appliesAppAppearance {
                    applyAppAppearance()
                } else {
                    refreshSystemAppearanceIfAutomatic()
                }
            }
        }
    }
    private(set) var systemIsDark: Bool
    @ObservationIgnored private var isReloading = false
    @ObservationIgnored nonisolated(unsafe) private var systemAppearanceObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var effectiveAppearanceObservation: AnyObject?
    @ObservationIgnored private nonisolated let systemNotificationCenter: NotificationCenter

    init(
        defaults: UserDefaults = .standard,
        systemIsDark: Bool? = nil,
        appliesAppAppearance: Bool = false,
        decodes: (URL) -> Bool = GlassPicture.decodes,
        systemAppearance: @escaping @Sendable () -> Bool = WindowAppearanceStore.systemAppearsDark,
        effectiveAppearanceIsDark: @escaping @MainActor () -> Bool? = WindowAppearanceStore.defaultEffectiveAppearanceIsDark,
        observeEffectiveAppearance: @escaping @MainActor (@escaping @Sendable () -> Void) -> AnyObject? = WindowAppearanceStore.defaultObserveEffectiveAppearance,
        systemNotificationCenter: NotificationCenter = DistributedNotificationCenter.default(),
        applyNSAppAppearance: @escaping @MainActor (NSAppearance?) -> Void = { NSApp?.appearance = $0 }
    ) {
        self.defaults = defaults
        self.appliesAppAppearance = appliesAppAppearance
        self.observesSystemAppearance = systemIsDark == nil
        self.systemAppearance = systemAppearance
        self.effectiveAppearanceIsDark = effectiveAppearanceIsDark
        self.observeEffectiveAppearance = observeEffectiveAppearance
        self.systemNotificationCenter = systemNotificationCenter
        self.applyNSAppAppearance = applyNSAppAppearance

        let loadedPreferences: AppearancePreferences
        let shouldSave: Bool
        if let data = defaults.data(forKey: AppearancePreferences.key) {
            if let saved = try? JSONDecoder().decode(AppearancePreferences.self, from: data) {
                let cleaned = saved.sanitizingPictures(decodes: decodes)
                loadedPreferences = cleaned
                shouldSave = cleaned != saved
            } else {
                // Never overwrite a V2 blob that fails to decode; back it up and run with an in-memory fallback.
                defaults.set(data, forKey: AppearancePreferences.backupKey)
                loadedPreferences = AppearancePreferences(migrating: defaults).sanitizingPictures(decodes: decodes)
                shouldSave = false
            }
        } else {
            loadedPreferences = AppearancePreferences(migrating: defaults).sanitizingPictures(decodes: decodes)
            shouldSave = true
        }
        self.preferences = loadedPreferences

        // Apply NSApp.appearance before reading effectiveAppearance so initial state matches Mode.
        if appliesAppAppearance {
            applyNSAppAppearance(loadedPreferences.app.theme.mode.nsAppearance)
        }

        if let systemIsDark {
            self.systemIsDark = systemIsDark
        } else if loadedPreferences.app.theme.mode == .automatic, let effective = effectiveAppearanceIsDark() {
            self.systemIsDark = effective
        } else {
            self.systemIsDark = systemAppearance()
        }

        if shouldSave { save() }

        if observesSystemAppearance {
            startEffectiveAppearanceObserverIfNeeded()
            systemAppearanceObserver = systemNotificationCenter.addObserver(
                forName: Self.systemThemeChangedNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleSystemThemeChangedNotification() }
            }
        }
    }

    deinit {
        if let observer = systemAppearanceObserver {
            systemNotificationCenter.removeObserver(observer)
        }
    }

    /// Applies App Windows' Mode to `NSApp.appearance` so menus, HUDs, panels and alerts follow it;
    /// per-window `WindowAppearance` still overrides Editors.
    func applyAppAppearance() {
        applyNSAppAppearance(preferences.app.theme.mode.nsAppearance)
        startEffectiveAppearanceObserverIfNeeded()
        refreshSystemAppearanceIfAutomatic()
    }

    private func startEffectiveAppearanceObserverIfNeeded() {
        guard observesSystemAppearance, effectiveAppearanceObservation == nil else { return }
        effectiveAppearanceObservation = observeEffectiveAppearance { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshSystemAppearanceIfAutomatic()
            }
        }
    }

    private func handleSystemThemeChangedNotification() {
        guard observesSystemAppearance else { return }
        if preferences.app.theme.mode == .automatic {
            setSystemIsDark(effectiveAppearanceIsDark() ?? systemAppearance())
        } else {
            setSystemIsDark(systemAppearance())
        }
    }

    private func refreshSystemAppearanceIfAutomatic() {
        guard observesSystemAppearance,
              preferences.app.theme.mode == .automatic,
              let dark = effectiveAppearanceIsDark() else { return }
        setSystemIsDark(dark)
    }

    private func setSystemIsDark(_ dark: Bool) {
        if systemIsDark != dark { systemIsDark = dark }
    }

    /// Re-reads preferences from `defaults` without writing back (used by tests isolating volatile domains).
    func reload(decodes: (URL) -> Bool = GlassPicture.decodes) {
        isReloading = true
        defer { isReloading = false }
        if let data = defaults.data(forKey: AppearancePreferences.key),
           let saved = try? JSONDecoder().decode(AppearancePreferences.self, from: data) {
            preferences = saved.sanitizingPictures(decodes: decodes)
        } else {
            preferences = AppearancePreferences(migrating: defaults).sanitizingPictures(decodes: decodes)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: AppearancePreferences.key) }
    }

    func background(for destination: BackgroundDestination) -> BackgroundChoice {
        preferences.appearance(for: destination).background
    }
}

nonisolated enum WindowBackgroundBlur {
    typealias Connection = @convention(c) () -> Int32
    typealias Setter = @convention(c) (Int32, Int32, Int32) -> Int32

    static func radius(for amount: Double) -> Int32 {
        Int32((amount.clamped(to: WorkspaceBackground.blurRange) * 32).rounded())
    }

    private static let loaded = resolve(dlsym) ?? {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL) else {
            return nil
        }
        let functions = resolve { _, symbol in dlsym(skyLight, symbol) }
        if functions == nil { dlclose(skyLight) }
        return functions
    }()
    static var isAvailable: Bool { loaded != nil }

    // Private SPI (`CGSSetWindowBackgroundBlurRadius`); verified live on macOS 26.7.
    static func resolve(_ lookup: (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> UnsafeMutableRawPointer?) -> (Connection, Setter)? {
        // RTLD_DEFAULT includes SkyLight through AppKit/CoreGraphics.
        let scope = UnsafeMutableRawPointer(bitPattern: -2)
        guard let connection = ("CGSMainConnectionID".withCString { lookup(scope, $0) }
                ?? "SLSMainConnectionID".withCString { lookup(scope, $0) }),
              let setter = "CGSSetWindowBackgroundBlurRadius".withCString({ lookup(scope, $0) }) else { return nil }
        return (unsafeBitCast(connection, to: Connection.self), unsafeBitCast(setter, to: Setter.self))
    }

    @discardableResult
    static func apply(_ radius: Int32, to windowNumber: Int, functions: (Connection, Setter)? = loaded) -> Bool {
        guard let (connection, setter) = functions, let window = Int32(exactly: windowNumber), window > 0 else { return false }
        let id = connection()
        return id > 0 && setter(id, window, radius) == 0
    }
}

private nonisolated extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        isFinite ? min(max(self, range.lowerBound), range.upperBound) : range.lowerBound
    }
}
