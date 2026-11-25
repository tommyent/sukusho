//
//  SettingsAppearancePane.swift
//  Screendrop
//

import AppKit
import SwiftUI

/// Settings › Appearance: whether Sukusho's windows are light or dark, the theme each draws, and the workspace
/// behind captures.
struct AppearanceSettingsPane: View {
    @AppStorage(AppAppearance.key) private var mode = AppAppearance.automatic
    @AppStorage(AppTheme.lightKey) private var lightTheme = AppTheme.classicLight.id
    @AppStorage(AppTheme.darkKey) private var darkTheme = AppTheme.classicDark.id
    @Bindable private var backgrounds = WindowBackgroundStore.shared
    @State private var destination = BackgroundDestination.app
    @State private var editingNight = false
    /// The slot where Picture was chosen before there was any picture to show.
    @State private var pictureWaits: String?
    @CurrentTheme private var theme
    @Environment(\.overGlassPicture) private var overGlassPicture

    var body: some View {
        Form {
            Section("Theme") {
                if overGlassPicture {
                    LabeledContent {
                        InspectorSegmented(
                            options: AppAppearance.allCases,
                            isSelected: { $0 == mode },
                            onTap: { mode = $0 },
                            label: { Text($0.title).font(.system(size: 12, weight: .medium)) },
                            height: 26,
                            equalWidths: false
                        )
                        .fixedSize()
                    } label: {
                        SettingsControlLabel(
                            "Mode",
                            detail: "System follows macOS."
                        )
                    }
                    .onChange(of: mode) { AppAppearance.apply() }
                } else {
                    SettingsControlLabel(
                        "Mode",
                        detail: "System follows macOS."
                    ).control { label in
                        Picker(selection: $mode) {
                            ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
                        } label: {
                            label
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                    .onChange(of: mode) { AppAppearance.apply() }
                }
                themePicker("Light theme", dark: false, selection: $lightTheme)
                themePicker("Dark theme", dark: true, selection: $darkTheme)
            }

            Section("Background") {
                Picker("Applies to", selection: $destination) {
                    ForEach(BackgroundDestination.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(destination == .app ? "Library, Settings, and other app windows." : "Image editor and Studio.")
                    .font(.caption).foregroundStyle(.secondary)
                // This destination's, even when a picture copied in for it lands after Applies to has changed.
                let shownDestination = destination
                let choices = Binding(
                    get: { backgrounds.preferences.backgrounds(for: shownDestination, theme: theme) },
                    set: { backgrounds.preferences[shownDestination] = $0 }
                )
                Toggle("Use a different background at night", isOn: choices.usesNight)
                .accessibilityLabel("Use a different background at night")
                if choices.wrappedValue.usesNight {
                    Picker("Edit background", selection: $editingNight) {
                        Text("Day").tag(false)
                        Text("Night").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                let night = choices.wrappedValue.usesNight && editingNight
                let choice = night ? choices.night : choices.day
                let slot = destination.slot(night: night)
                let option = pictureWaits == slot ? .picture : choice.wrappedValue.option
                Picker("Style", selection: Binding(get: { option }, set: { picked in
                    LatestPick.for(slot).supersede()
                    if picked == .wallpaper { GlassPicture.askAboutDesktopPictures() }
                    var changed = choice.wrappedValue
                    let newest = AnnotationWallpaperStore.shared.recentWallpapers.first?.url.standardizedFileURL.path
                    if changed.select(picked, recent: newest) {
                        choice.wrappedValue = changed
                    } else {
                        // Picture before any picture: its tiles, and the background stays as it is until one is picked.
                        pictureWaits = slot
                    }
                })) {
                    ForEach(WorkspaceBackground.Option.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: choice.wrappedValue) { pictureWaits = nil }
                if [.wallpaper, .transparent, .picture].contains(option) {
                    WorkspaceWallpaperSettings(choice: choice, option: option, destination: destination, identity: slot)
                        .id(slot)
                } else if option == .plain {
                    ColorPicker("Color", selection: Binding(
                        get: { choice.wrappedValue.solidRGB.map { ThemeColor.rgb($0).color } ?? theme.ground.workspace.color },
                        set: { choice.wrappedValue.solidRGB = ThemeColor.hex($0) }
                    ), supportsOpacity: false)
                    .accessibilityLabel("Background color")
                    Button("Use Theme Color") { choice.wrappedValue.solidRGB = nil }
                        .disabled(choice.wrappedValue.solidRGB == nil)
                }
            }
            if backgrounds.preferences.app.usesNight || backgrounds.preferences.editors.usesNight {
                Section("Schedule") {
                    timePicker("Day begins", minute: $backgrounds.preferences.dayStart, other: backgrounds.preferences.nightStart)
                    timePicker("Night begins", minute: $backgrounds.preferences.nightStart, other: backgrounds.preferences.dayStart)
                }
            }
        }
        .onAppear { editingNight = backgrounds.isNight }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }

    private func timePicker(_ title: String, minute: Binding<Int>, other: Int) -> some View {
        DatePicker(title, selection: Binding(get: {
            Calendar.current.date(bySettingHour: minute.wrappedValue / 60, minute: minute.wrappedValue % 60, second: 0, of: .now) ?? .now
        }, set: { date in
            let value = Calendar.current.component(.hour, from: date) * 60 + Calendar.current.component(.minute, from: date)
            if value != other { minute.wrappedValue = value }
        }), displayedComponents: .hourAndMinute)
        .accessibilityLabel(title)
    }

    /// A slot's menu: the themes of its appearance. A saved choice Sukusho doesn't have shows as the Classic it draws.
    private func themePicker(_ title: String, dark: Bool, selection: Binding<String>) -> some View {
        Picker(title, selection: Binding(get: { AppTheme.named(selection.wrappedValue, dark: dark).id },
                                         set: { selection.wrappedValue = $0 })) {
            ForEach(AppTheme.builtIns.filter { $0.isDark == dark }) { Text($0.name).tag($0.id) }
        }
        .accessibilityLabel(title)
    }
}

/// The rows under Wallpaper, Transparent and Picture. Wallpaper: what it is, and why Sukusho's own picture shows when
/// the desktop picture can't. Picture: the wallpapers the screenshot background picker keeps, Add… and Unsplash.
/// Then Dim, and Blur but for Transparent, which is blurred already.
private struct WorkspaceWallpaperSettings: View {
    @Binding var choice: BackgroundChoice
    let option: WorkspaceBackground.Option
    let destination: BackgroundDestination
    let identity: String
    @CurrentTheme private var theme
    @State private var host = WeakWindow()
    @State private var desktopChanges = 0
    @State private var desktop: URL?
    @State private var problem: GlassPicture.DesktopProblem?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var addError: String?
    private var picks: LatestPick { .for(identity) }

    private let store = AnnotationWallpaperStore.shared
    private let columns = Array(repeating: GridItem(.flexible(), spacing: DS.Space.s), count: 6)

    var body: some View {
        switch option {
        case .wallpaper: wallpaperRows
        case .transparent: caption("Sukusho's windows show what's behind them, blurred.")
        default: pictureRows
        }

        let dim = Binding(get: { choice.dimSetting(for: destination, theme: theme) }, set: { value in
            choice.usesGlassDimDefault = false
            choice.dim = value
        })
        LabeledContent {
            HStack(spacing: DS.Space.l) {
                Slider(value: dim, in: WorkspaceBackground.dimRange, step: 0.05)
                    .frame(width: 180)
                    .accessibilityLabel("Dim")
                    .accessibilityValue(dim.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
                Text(dim.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            }
        } label: {
            Text("Dim")
        }

        if option != .transparent {
            Toggle("Blur picture", isOn: $choice.blur)
                .accessibilityLabel("Blur picture")
                .toggleStyle(.switch)
        }

        if reduceTransparency || contrast == .increased {
            caption("Reduce Transparency or Increase Contrast is on in Accessibility settings, so the workspaces use the plain gray.")
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var wallpaperRows: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            caption("Your Mac's desktop wallpaper, behind Sukusho's windows.")
            if let problem {
                switch problem {
                case .notMacOS, .notAsked:
                    caption(problem == .notMacOS ? "Your desktop picture isn't one of macOS's own, so Sukusho shows its own picture."
                        : "Your desktop picture is in a folder Sukusho hasn't asked macOS about yet, so it shows its own picture until you choose it.")
                    // An explicit pick: the one place macOS's folder prompt may come from.
                    Button("Use My Desktop Picture") {
                        picks.supersede()
                        choice.readsAnyDesktopPicture = true
                        GlassPicture.askAboutDesktopPictures()
                    }
                case .missing, .notAllowed, .unreadable:
                    caption(problem == .missing ? "Your desktop picture's file was moved or deleted, so Sukusho can't show it."
                        : problem == .notAllowed ? "Sukusho can't read your desktop picture: macOS hasn't allowed access to its folder."
                        : "Sukusho can't read your desktop picture's format, so it shows its own picture.")
                    HStack {
                        Button("Use Transparent") {
                            picks.supersede()
                            choice.select(.transparent)
                        }
                        Button("Choose a Picture…") { addWallpaper(from: problem == .notAllowed ? desktop : nil) }
                        if problem == .notAllowed {
                            Button("Open Privacy Settings") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
                            }
                        }
                    }
                }
            }
            if let addError { caption(addError) }
        }
        .onWindowChange { window in
            if let window, host.window !== window { host.window = window; desktopChanges += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { note in
            if let window = host.window, note.object as? NSWindow === window { desktopChanges += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window = host.window, note.object as? NSWindow === window { desktopChanges += 1 }
        }
        .onDesktopPictureChange { desktopChanges += 1 }
        .task(id: "\(choice.readsAnyDesktopPicture == true)#\(desktopChanges)") {
            guard let url = host.window?.screen.flatMap({ NSWorkspace.shared.desktopImageURL(for: $0) }) else { return }
            let anywhere = choice.readsAnyDesktopPicture == true
            let found = await Task.detached(priority: .userInitiated) { GlassPicture.problem(with: url, anywhere: anywhere) }.value
            if !Task.isCancelled { (desktop, problem) = (url, found) }
        }
    }

    private var pictureRows: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            LazyVGrid(columns: columns, spacing: DS.Space.s) {
                ForEach(store.recentWallpapers) { wallpaper in
                    InspectorTile(title: wallpaper.title, aspectRatio: 1.35, isSelected: isChosen(wallpaper)) {
                        choose(wallpaper.url, importing: store.importWallpaper)
                    } content: {
                        AnnotationCustomWallpaperPreview(wallpaper: wallpaper, maxPixelSize: 320)
                    }
                    .accessibilityLabel(store.accessibilityTitle(for: wallpaper))
                }
                AnnotationAddWallpaperTile { addWallpaper() }
                    .help("Add a wallpaper")
                    .accessibilityLabel("Add Wallpaper…")
            }
            if let message = addError ?? missingMessage { caption(message) }
            UnsplashWallpaperSearchView(search: UnsplashWallpaperSearch.shared) { choose($0, importing: store.importWallpaper) }
        }
    }

    /// The renderer falls back to Wallpaper if an import disappeared.
    private var missingMessage: String? {
        if option != .picture || choice.picture.isEmpty { return nil }
        guard !FileManager.default.fileExists(atPath: choice.picture) else { return nil }
        return "The chosen picture is gone, so Wallpaper shows instead. Choose another."
    }

    private func isChosen(_ wallpaper: AnnotationCustomWallpaper) -> Bool {
        wallpaper.url.standardizedFileURL.path == choice.picture
    }

    /// A tile or a found picture at once, an added one once it's copied in (`importing`); the latest pick wins.
    /// Picking one makes the slot Picture, whichever style it was on.
    private func choose(_ url: URL, importing: @escaping (URL) async throws -> URL) {
        Task {
            await picks.choose(url, importing: importing, apply: { path in
                store.addRecentWallpaper(URL(fileURLWithPath: path))
                var picked = choice
                picked.picture = path
                picked.select(.picture)
                choice = picked
                addError = nil
            }, failed: { addError = "Couldn't add the wallpaper: \($0.localizedDescription)" })
        }
    }

    /// `from`: the file to start at, such as a desktop picture macOS won't let Sukusho read by itself; picking it in
    /// the panel lets Sukusho copy it in.
    private func addWallpaper(from file: URL? = nil) {
        let panel = NSOpenPanel()
        panel.title = "Add Wallpaper"
        panel.prompt = "Add"
        panel.allowedContentTypes = AnnotationWallpaperStore.supportedContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = file?.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        choose(url, importing: store.importWallpaper)
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case automatic, light, dark

    static let key = "appAppearance"

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// Sets the saved choice on every window, at launch and when it changes.
    static func apply() {
        let choice = UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? .automatic
        NSApp.appearance = switch choice {
        case .automatic: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}
