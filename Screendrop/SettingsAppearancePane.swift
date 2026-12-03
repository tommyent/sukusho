//
//  SettingsAppearancePane.swift
//  Screendrop
//

import AppKit
import SwiftUI

struct AppearanceSettingsPane: View {
    @Binding var isScrolled: Bool
    @Bindable private var appearance = WindowAppearanceStore.shared
    @State private var destination = BackgroundDestination.app
    @Environment(\.overGlassPicture) private var overGlassPicture

    static func isScrolledPastTop(contentOffsetY: CGFloat, topInset: CGFloat) -> Bool {
        contentOffsetY + topInset > 2
    }

    var body: some View {
        let surface = destination
        let settings = Binding(
            get: { appearance.preferences[surface] },
            set: { appearance.preferences[surface] = $0 }
        )
        let mirrorsApp = surface == .editors && appearance.preferences.editorsMirrorApp
        Form {
            Section {
                VStack(alignment: .leading, spacing: DS.Space.s) {
                    appearanceSegments("Appearance applies to", options: BackgroundDestination.allCases,
                                       selection: $destination, title: \.rawValue)
                    Text(surface == .app ? "The Library and the clipboard popup." : "The image editor, Studio and Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if surface == .editors {
                    Toggle("Use same appearance as App Windows", isOn: $appearance.preferences.editorsMirrorApp)
                        .onChange(of: appearance.preferences.editorsMirrorApp) { _, mirrored in
                            if mirrored { LatestPick.for(BackgroundDestination.editors.rawValue).supersede() }
                        }
                }
            }

            if !mirrorsApp {
                themeSection(settings.theme)
                backgroundSection(settings.background, theme: settings.wrappedValue.theme.theme(systemIsDark: appearance.systemIsDark),
                                  destination: surface)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.hard, for: .top)
        .contentMargins(.top, DS.Space.s, for: .scrollContent)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            Self.isScrolledPastTop(contentOffsetY: geometry.contentOffset.y, topInset: geometry.contentInsets.top)
        } action: { _, scrolled in
            if isScrolled != scrolled { isScrolled = scrolled }
        }
        .onAppear { isScrolled = false }
        .onDisappear { isScrolled = false }
    }

    private func themeSection(_ settings: Binding<SurfaceTheme>) -> some View {
        Section {
            LabeledContent {
                appearanceSegments("Mode", options: AppAppearance.allCases, selection: settings.mode, title: \.title)
            } label: {
                SettingsControlLabel("Mode", detail: "System follows macOS.")
            }
            switch settings.wrappedValue.mode {
            case .automatic:
                themePicker("Light theme", dark: false, settings: settings)
                themePicker("Dark theme", dark: true, settings: settings)
            case .light:
                themePicker("Theme", dark: false, settings: settings)
            case .dark:
                themePicker("Theme", dark: true, settings: settings)
            }
        } header: {
            sectionTitle("Theme")
        }
    }

    private func themePicker(_ title: String, dark: Bool, settings: Binding<SurfaceTheme>) -> some View {
        Picker(title, selection: Binding(
            get: { AppTheme.named(settings.wrappedValue[dark], dark: dark).id },
            set: { settings.wrappedValue[dark] = $0 }
        )) {
            ForEach(AppTheme.builtIns.filter { !$0.isDark }) { Text($0.name).tag($0.id) }
            Divider()
            ForEach(AppTheme.builtIns.filter(\.isDark)) { Text($0.name).tag($0.id) }
        }
    }

    private func backgroundSection(_ choice: Binding<BackgroundChoice>, theme: AppTheme,
                                   destination: BackgroundDestination) -> some View {
        Section {
            LabeledContent("Style") {
                appearanceSegments("Style", options: WorkspaceBackground.Style.allCases, selection: Binding(
                    get: { choice.wrappedValue.style },
                    set: {
                        LatestPick.for(destination.rawValue).supersede()
                        choice.wrappedValue.selectStyle($0)
                    }
                ), title: \.title)
            }
            switch choice.wrappedValue.style {
            case .solid:
                solidRows(choice, theme: theme)
            case .wallpaper:
                WorkspaceWallpaperSettings(choice: choice, destination: destination, dark: theme.isDark)
                    .id(destination)
                AppearanceSlider(title: "Dim", value: choice.dim, range: WorkspaceBackground.dimRange)
                AppearanceSlider(title: "Blur", value: choice.wallpaperBlur, range: WorkspaceBackground.blurRange)
            case .transparent:
                AppearanceSlider(title: "Tint", value: choice.tint, range: WorkspaceBackground.dimRange)
                AppearanceSlider(title: "Blur", value: choice.transparentBlur, range: WorkspaceBackground.blurRange)
                    .disabled(!WindowBackgroundBlur.isAvailable)
                if !WindowBackgroundBlur.isAvailable {
                    Text("Background blur is unavailable on this version of macOS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if choice.wrappedValue.style != .solid {
                AppearanceAccessibilityNote()
            }
        } header: {
            sectionTitle("Background")
        }
    }

    private func solidRows(_ choice: Binding<BackgroundChoice>, theme: AppTheme) -> some View {
        Group {
            LabeledContent("Color") {
                HStack(spacing: DS.Space.s) {
                    if choice.wrappedValue.solidRGB != nil {
                        Button("Reset to Theme Color", systemImage: "arrow.counterclockwise") {
                            choice.wrappedValue.solidRGB = nil
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Reset to theme color")
                    }
                    ColorPicker("Background color", selection: Binding(
                        get: { choice.wrappedValue.solidRGB.map { ThemeColor.rgb($0).color } ?? theme.ground.workspace.color },
                        set: { choice.wrappedValue.solidRGB = ThemeColor.hex($0) }
                    ), supportsOpacity: false)
                    .labelsHidden()
                }
            }
            Toggle("Show grid", isOn: choice.showGrid)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .padding(.horizontal, overGlassPicture ? DS.Space.s : 0)
            .padding(.vertical, overGlassPicture ? DS.Space.xxs : 0)
            .workspaceTextPlate(capsule: true)
    }

    private func appearanceSegments<Option: Hashable>(
        _ label: String,
        options: [Option],
        selection: Binding<Option>,
        title: @escaping (Option) -> String
    ) -> some View {
        InspectorSegmented(
            options: options,
            isSelected: { $0 == selection.wrappedValue },
            onTap: { option in
                if option != selection.wrappedValue { selection.wrappedValue = option }
            },
            label: { Text(title($0)).font(DS.TypeScale.secondary.weight(.medium)).lineLimit(1) },
            height: 26,
            equalWidths: false
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

private struct AppearanceAccessibilityNote: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if reduceTransparency || contrast == .increased {
            Text("The workspace uses a solid background while Reduce Transparency or Increase Contrast is on.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct AppearanceSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: DS.Space.l) {
                Slider(value: $value, in: range)
                    .frame(width: 180)
                    .accessibilityLabel(title)
                    .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
                Text(value, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct WorkspaceWallpaperSettings: View {
    @Binding var choice: BackgroundChoice
    let destination: BackgroundDestination
    let dark: Bool

    @State private var host = WeakWindow()
    @State private var desktopChanges = 0
    @State private var desktop: URL?
    @State private var systemPreview: GlassPicture.Resolved?
    @State private var problem: GlassPicture.DesktopProblem?
    @State private var validatedPicture: String?
    @State private var unavailablePicture: String?
    @State private var addError: String?

    private var picks: LatestPick { .for(destination.rawValue) }
    private let store = AnnotationWallpaperStore.shared
    private let columns = Array(repeating: GridItem(.flexible(), spacing: DS.Space.s), count: 6)

    private var recentWallpapers: [AnnotationCustomWallpaper] {
        let recent = store.recentWallpapers
        let paths = BackgroundChoice.recentPathsIncludingSelected(
            choice.picture,
            recent: recent.map(\.id),
            decodes: { _ in validatedPicture == choice.picture }
        )
        guard paths.count > recent.count else { return recent }
        return [AnnotationCustomWallpaper(url: URL(fileURLWithPath: choice.picture))] + recent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            LazyVGrid(columns: columns, spacing: DS.Space.s) {
                systemTile
                ForEach(GlassPicture.BuiltIn.allCases, id: \.self) { picture in
                    InspectorTile(title: picture.title, aspectRatio: 1.35, isSelected: choice.picture == picture.rawValue) {
                        picks.supersede()
                        select(picture.rawValue)
                    } content: {
                        thumbnail(picture.url)
                    }
                }
                ForEach(Array(recentWallpapers.enumerated()), id: \.element.id) { index, wallpaper in
                    let title = wallpaper.accessibilityTitle(ordinal: index + 1)
                    InspectorTile(title: title, aspectRatio: 1.35, isSelected: wallpaper.url.standardizedFileURL.path == choice.picture) {
                        importWallpaper(wallpaper.url)
                    } content: {
                        thumbnail(wallpaper.url)
                    }
                }
                AnnotationAddWallpaperTile { addWallpaper() }
                    .help("Add Wallpaper…")
                    .accessibilityLabel("Add Wallpaper…")
            }
            if choice.usesSystemWallpaper { desktopNotice }
            if unavailablePicture == choice.picture {
                caption("Sukusho couldn’t read the selected wallpaper. It is showing a fallback.")
            }
            if let addError { caption(addError) }
            UnsplashWallpaperSearchView(search: UnsplashWallpaperSearch.shared, latestPick: picks, onPick: importWallpaper)
        }
        .onWindowChange { window in
            if let window, host.window !== window {
                host.window = window
                desktopChanges += 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification), perform: refreshIfOwn)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification), perform: refreshIfOwn)
        .onDesktopPictureChange { desktopChanges += 1 }
        .task(id: "\(choice.picture)#\(desktopChanges)") {
            let path = choice.picture
            let decodable = await Task.detached(priority: .utility) {
                path.hasPrefix("/") && GlassPicture.decodes(URL(fileURLWithPath: path))
            }.value
            if !Task.isCancelled {
                validatedPicture = decodable ? path : nil
                unavailablePicture = path.hasPrefix("/") && !decodable ? path : nil
            }
        }
        .task(id: "\(choice.readsAnyDesktopPicture)#\(dark)#\(desktopChanges)") {
            let url = host.window?.screen.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }
            let anywhere = choice.readsAnyDesktopPicture
            async let preview = GlassPicture.resolve(picked: "", desktop: url, dark: dark, anywhere: true)
            let found = await Task.detached(priority: .utility) {
                url.flatMap { GlassPicture.problem(with: $0, anywhere: anywhere) }
            }.value
            let resolved = await preview
            if !Task.isCancelled { (desktop, problem, systemPreview) = (url, found, resolved) }
        }
    }

    private var systemTile: some View {
        InspectorTile(title: "System", aspectRatio: 1.35, isSelected: choice.usesSystemWallpaper) {
            picks.supersede()
            choice.readsAnyDesktopPicture = true
            select("")
        } content: {
            thumbnail(systemPreview?.url ?? GlassPicture.ownPicture(dark: dark))
                .id(systemPreview?.version)
                .overlay(alignment: .bottomTrailing) {
                    Text("System")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, DS.Space.xs)
                        .padding(.vertical, DS.Space.xxs)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(DS.Space.xs)
                }
        }
    }

    @ViewBuilder private var desktopNotice: some View {
        switch problem {
        case .notMacOS, .notAsked:
            caption("Sukusho needs access to show your desktop picture.")
            Button("Use My Desktop Picture") {
                picks.supersede()
                choice.readsAnyDesktopPicture = true
                GlassPicture.askAboutDesktopPictures()
            }
        case .missing:
            caption("Your desktop picture was moved or deleted. Sukusho is showing a built-in wallpaper.")
        case .unreadable:
            caption("Sukusho couldn’t read your desktop picture. It is showing a built-in wallpaper.")
        case .notAllowed:
            caption("Sukusho needs permission to read the folder containing your desktop picture.")
            HStack {
                Button("Choose a Picture…") { addWallpaper(from: desktop) }
                Button("Open Privacy Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
                }
            }
        case nil:
            EmptyView()
        }
    }

    private func thumbnail(_ url: URL) -> some View {
        AnnotationCustomWallpaperPreview(wallpaper: AnnotationCustomWallpaper(url: url), maxPixelSize: 320)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func refreshIfOwn(_ note: Notification) {
        if let window = host.window, note.object as? NSWindow === window { desktopChanges += 1 }
    }

    private func select(_ path: String) {
        choice.picture = path
        addError = nil
    }

    private func importWallpaper(_ url: URL) {
        let generation = picks.begin()
        Task {
            await picks.choose(url, generation: generation, importing: { file in
                let readable = await Task.detached(priority: .userInitiated) { GlassPicture.decodes(file) }.value
                guard readable else { throw CocoaError(.fileReadCorruptFile) }
                return try await store.importWallpaper(from: file)
            }, apply: select, failed: { addError = "Couldn’t add the wallpaper. \($0.localizedDescription)" })
        }
    }

    private func addWallpaper(from file: URL? = nil) {
        let panel = NSOpenPanel()
        panel.title = "Add Wallpaper"
        panel.prompt = "Add"
        panel.allowedContentTypes = AnnotationWallpaperStore.supportedContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = file?.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url { importWallpaper(url) }
    }
}
