//
//  SettingsView.swift
//  Screendrop
//

import AppKit
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case appearance
    case shortcuts
    case screenshots
    case video
    case overlay
    case optimize
    case library
    case clipboard
    case cloud
    case agents
    case about

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .shortcuts: "Shortcuts"
        case .library: "Library"
        case .clipboard: "Clipboard"
        case .screenshots: "Screenshots"
        case .video: "Screen Recordings"
        case .overlay: "Overlay"
        case .optimize: "Optimize"
        case .cloud: "Cloud"
        case .agents: "Apps & Agents"
        case .about: "About"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "circle.lefthalf.filled"
        case .shortcuts: "keyboard"
        case .library: "square.grid.2x2"
        case .clipboard: "doc.on.clipboard"
        case .screenshots: "photo.on.rectangle.angled"
        case .video: "video"
        case .overlay: "square.on.square"
        case .optimize: "arrow.down.right.and.arrow.up.left"
        case .cloud: "cloud"
        case .agents: "app.connected.to.app.below.fill"
        case .about: "info.circle"
        }
    }
}

@MainActor
@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()

    var selectedTab: SettingsTab? = .general

    private init() {}
}

// MARK: - Main Settings View

struct SettingsView: View {
    /// The sidebar's 200 points plus the widest pane: General needed 476 (measured on macOS
    /// 27.0.1 and 27.3 as the window's 660 minus the squeezed sidebar's 184) while it held what
    /// is now Appearance, with room to spare.
    static let minimumWidth: CGFloat = 720
    @State private var navigation = SettingsNavigation.shared
    @State private var navigationHistory: [SettingsTab] = [.general]
    @State private var historyIndex = 0
    @State private var isHistoryNavigation = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @FloatingGlassChrome private var floatingChrome
    @State private var glassMetrics = GlassWindowButtonMetrics.fallback
    @State private var isAppearanceScrolled = false

    private var activeTab: SettingsTab {
        navigation.selectedTab ?? .general
    }

    private var isSidebarCollapsed: Bool {
        floatingChrome && columnVisibility == .detailOnly
    }

    var body: some View {
        NavigationSplitView(columnVisibility: floatingChrome ? $columnVisibility : .constant(.all)) {
            // The window's minimum width (`minimumWidth`) leaves this column its 200 points
            // beside the widest pane. Keep the sidebar flexible inside the column so the
            // floating inset pane (`LibraryFloatingSidebar`) never clips a fixed-width list.
            SettingsSidebarView(selectedTab: $navigation.selectedTab)
                .frame(minWidth: floatingChrome ? 192 : 200, idealWidth: 200, maxWidth: 200)
                .navigationSplitViewColumnWidth(
                    min: 200,
                    ideal: 200,
                    max: 200
                )
                .glassSidebarCollapseOverlay(enabled: floatingChrome, metrics: glassMetrics) {
                    withAnimation { columnVisibility = .detailOnly }
                }
                .toolbar(removing: .sidebarToggle)
        } detail: {
            SettingsDetailView(tab: activeTab, isAppearanceScrolled: $isAppearanceScrolled)
        }
        .navigationTitle("Settings")
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: SettingsView.minimumWidth, minHeight: 540)
        .onChange(of: floatingChrome) { _, on in
            if !on { columnVisibility = .all }
        }
        .glassWindowChrome(
            hasSidebar: true,
            sidebarVisible: !isSidebarCollapsed,
            inspectorVisible: false,
            transparentTitlebar: activeTab != .appearance || !isAppearanceScrolled,
            metrics: $glassMetrics
        )
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                if isSidebarCollapsed {
                    GlassPaneToggleButton(
                        title: "Show Sidebar",
                        symbol: "sidebar.left",
                        diameter: glassMetrics.diameter,
                        inToolbar: true
                    ) {
                        withAnimation { columnVisibility = .all }
                    }
                }
                Button {
                    goBack()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!canGoBack)
                .help("Go Back")
                .accessibilityLabel("Go Back")

                Button {
                    goForward()
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!canGoForward)
                .help("Go Forward")
                .accessibilityLabel("Go Forward")
            }
            // Bare icons, as in the Library and the editor: no glass capsule.
            .sharedBackgroundVisibility(.hidden)
        }
        .onAppear {
            navigationHistory = [activeTab]
            historyIndex = 0
        }
        .onChange(of: navigation.selectedTab) { _, _ in
            isAppearanceScrolled = false
            recordNavigation()
        }
    }

    // MARK: - Navigation History

    private var canGoBack: Bool {
        historyIndex > 0
    }

    private var canGoForward: Bool {
        historyIndex < navigationHistory.count - 1
    }

    private func goBack() {
        guard canGoBack else { return }
        isHistoryNavigation = true
        historyIndex -= 1
        navigation.selectedTab = navigationHistory[historyIndex]
        DispatchQueue.main.async { isHistoryNavigation = false }
    }

    private func goForward() {
        guard canGoForward else { return }
        isHistoryNavigation = true
        historyIndex += 1
        navigation.selectedTab = navigationHistory[historyIndex]
        DispatchQueue.main.async { isHistoryNavigation = false }
    }

    private func recordNavigation() {
        guard !isHistoryNavigation else { return }
        guard let tab = navigation.selectedTab else { return }
        if navigationHistory[historyIndex] == tab { return }
        if historyIndex < navigationHistory.count - 1 {
            navigationHistory = Array(navigationHistory.prefix(historyIndex + 1))
        }
        navigationHistory.append(tab)
        historyIndex = navigationHistory.count - 1
    }
}

// MARK: - Sidebar

private struct SettingsSidebarView: View {
    @Binding var selectedTab: SettingsTab?
    @FloatingGlassChrome private var floatingChrome

    var body: some View {
        Group {
            if floatingChrome {
                List(selection: $selectedTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        FloatingSidebarRow(
                            title: tab.title,
                            systemImage: tab.systemImage,
                            isSelected: (selectedTab ?? .general) == tab
                        )
                        .tag(tab)
                    }
                }
                .listStyle(.sidebar)
            } else {
                List(selection: $selectedTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        SettingsSidebarRow(tab: tab)
                            .tag(tab)
                    }
                }
                .listStyle(.sidebar)
            }
        }
        // Pinned to the bottom of the sidebar, below however many panes there are.
        .safeAreaInset(edge: .bottom, spacing: 0) { SettingsSidebarFooter() }
        .modifier(LibrarySidebarSurface())
        .navigationTitle("Settings")
    }
}

private struct SettingsSidebarRow: View {
    let tab: SettingsTab

    var body: some View {
        Label {
            Text(tab.title)
        } icon: {
            Image(systemName: tab.systemImage)
        }
        .foregroundStyle(.primary)
    }
}

private struct SettingsSidebarFooter: View {
    var body: some View {
        HStack(spacing: 6) {
            // Without the word "Version": the build number is long and the sidebar narrow.
            Text(AppVersion.displayString.replacingOccurrences(of: "Version ", with: "")
                .replacingOccurrences(of: " (", with: "\n("))
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .fontDesign(.monospaced)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            AppVersionCopyButton()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

// MARK: - Detail

private struct SettingsDetailView: View {
    let tab: SettingsTab
    @Binding var isAppearanceScrolled: Bool
    @DrawnGlass private var glass
    @FloatingGlassChrome private var floatingChrome
    @Environment(\.colorScheme) private var colorScheme

    private var neutralGlassControls: Bool {
        floatingChrome
    }

    private var overGlassPicture: Bool {
        floatingChrome && (glass != nil || WindowAppearanceStore.shared.background(for: .editors).needsTextBacking)
    }

    private var toolbarBackgroundVisibility: Visibility {
        guard floatingChrome else { return .automatic }
        return tab == .appearance && isAppearanceScrolled ? .visible : .hidden
    }

    private var clipsContentAtTitlebar: Bool {
        switch tab {
        case .general, .appearance, .shortcuts, .screenshots, .video, .overlay, .optimize, .clipboard, .about:
            true
        case .library, .cloud, .agents:
            false
        }
    }

    @ViewBuilder private var pane: some View {
        switch tab {
        case .general:
            GeneralSettingsPane()
        case .appearance:
            AppearanceSettingsPane(isScrolled: $isAppearanceScrolled)
        case .shortcuts:
            ShortcutsSettingsPane()
        case .library:
            LibrarySettingsPane()
        case .clipboard:
            ClipboardSettingsPane()
        case .screenshots:
            ScreenshotsSettingsPane()
        case .video:
            VideoSettingsPane()
        case .overlay:
            OverlaySettingsPane()
        case .optimize:
            OptimizeSettingsPane()
        case .cloud:
            CloudSettingsPane()
        case .agents:
            AgentsSettingsPane()
        case .about:
            SettingsAboutPane()
        }
    }

    var body: some View {
        Group {
            if #available(macOS 27, *), clipsContentAtTitlebar {
                // Forms can draw past their viewport into the transparent titlebar.
                pane.clipped()
            } else {
                pane
            }
        }
        .navigationTitle(tab.title)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.overGlassPicture, overGlassPicture)
        .tint(neutralGlassControls ? AppTheme.glassControlTint(dark: colorScheme == .dark).color : nil)
        .buttonStyle(SettingsPushButtonStyle())
        .groupBoxStyle(SettingsPanelStyle())
        .background {
            let choice = WindowAppearanceStore.shared.background(for: .editors)
            AnnotationEditorWorkspaceBackground()
                .overlay {
                    if floatingChrome, choice.needsTextBacking, choice.style != .transparent,
                       choice.style == .solid || choice.wallpaperBlur == 0 {
                        Rectangle().fill(.regularMaterial)
                    }
                }
                .ignoresSafeArea()
        }
        .toolbarBackgroundVisibility(toolbarBackgroundVisibility, for: .windowToolbar)
    }
}

// MARK: - Helpers

private struct SettingsPanelStyle: GroupBoxStyle {
    @CurrentTheme private var theme
    @FloatingGlassChrome private var floatingChrome

    func makeBody(configuration: Configuration) -> some View {
        let radius = theme.card.radius
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        VStack(alignment: .leading) {
            configuration.label
            configuration.content
                .inspectorField(height: nil, cornerRadius: radius)
                .background {
                    if floatingChrome {
                        Color.clear.glassEffect(.regular, in: shape)
                    } else {
                        shape.fill(WorkspaceChrome.background)
                    }
                }
        }
    }
}

private struct SettingsPushButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.automatic)
            .buttonBorderShape(.capsule)
            .tint(nil)
    }
}

/// The same label rhythm across settings panes, with descriptions allowed to
/// wrap at the window's minimum width instead of being vertically truncated.
struct SettingsControlLabel: View {
    let title: String
    let detail: String

    init(_ title: String, detail: String) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// macOS reads the name and hint from the control itself.
    func control<Content: View>(@ViewBuilder _ content: (Self) -> Content) -> some View {
        content(self)
            .accessibilityLabel(title)
            .accessibilityHint(detail)
    }
}

extension URL {
    var abbreviatedPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
