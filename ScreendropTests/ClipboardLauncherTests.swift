import Darwin
import Foundation
import Testing

@Suite
struct ClipboardLauncherSearchTests {
    private func app(_ name: String, _ path: String? = nil, _ version: String? = nil) -> LauncherAppEntry {
        LauncherAppEntry(path: path ?? "/Applications/\(name).app", name: name, version: version)
    }

    private func names(_ catalog: LauncherCatalog, _ indices: [Int]) -> [String] {
        indices.map { catalog.apps[$0].name }
    }

    @Test func rankingTiers() {
        #expect(LauncherCatalog.tier(of: "Codex", for: "code") == .prefix)
        #expect(LauncherCatalog.tier(of: "Visual Studio Code", for: "code") == .wordPrefix)
        #expect(LauncherCatalog.tier(of: "Xcode", for: "code") == .substring)
        #expect(LauncherCatalog.tier(of: "Visual Studio Code", for: "vsc") == .initials)
        #expect(LauncherCatalog.tier(of: "Calculator", for: "clc") == .subsequence)
        #expect(LauncherCatalog.tier(of: "Calculator", for: "xyz") == nil)
        #expect(LauncherCatalog.tier(of: "VISUAL Studio", for: "visual") == .prefix)
        #expect(LauncherCatalog.tier(of: "Café Tools", for: "cafe") == .prefix)
        #expect(LauncherCatalog.tier(of: "Équipe", for: "equ") == .prefix)
        #expect(LauncherCatalog.tier(of: "Visual Studio Code", for: "visual studio") == .prefix)
        #expect(LauncherCatalog.tier(of: "Visual Studio Code", for: "studio co") == .wordPrefix)
        #expect(LauncherCatalog.tier(of: "TextEdit", for: "edit") == .wordPrefix)
        #expect(LauncherCatalog.tier(of: "1Password", for: "pass") == .wordPrefix)
        #expect(LauncherCatalog.tier(of: "Visual Studio Code", for: "vs code") == .subsequence)
        #expect(LauncherCatalog.tier(of: "Google Chrome", for: "gc") == .initials)
        #expect(LauncherCatalog.tier(of: "Ünïcödé Äpp", for: "ua") == .initials)
    }

    @Test func nonASCIIScalarMatching() {
        // ぁ (E3 81 81) + ゃ (E3 82 83) contains UTF-8 bytes of あ (E3 81 82) in order; scalar matching must not match.
        #expect(LauncherCatalog.tier(of: "ぁゃ", for: "あ") == nil)
        #expect(LauncherCatalog.tier(of: "写真編集", for: "写真") == .prefix)
        #expect(LauncherCatalog.tier(of: "写真編集", for: "編集") == .substring)
        #expect(LauncherCatalog.tier(of: "写真 編集", for: "写編") == .initials)
        #expect(LauncherCatalog.tier(of: "写真編集", for: "写集") == .subsequence)
        #expect(LauncherCatalog.tier(of: "Привет Мир", for: "мир") == .wordPrefix)
        #expect(LauncherCatalog.tier(of: "Привет Мир", for: "пм") == .initials)
        #expect(LauncherCatalog.tier(of: "Привет Мир", for: "пвт") == .subsequence)
        #expect(LauncherCatalog.tier(of: "Ελληνικά", for: "ελληνικα") == .prefix)
        #expect(LauncherCatalog.tier(of: "🎵 Music", for: "music") == .wordPrefix)
        #expect(LauncherCatalog.tier(of: "🎵 Music", for: "🎵") == .prefix)

        let catalog = LauncherCatalog([app("ぁゃ"), app("あい"), app("Notes")])
        #expect(names(catalog, catalog.search("あ", pinned: [nil, nil, nil])) == ["あい"])
    }

    @Test func rankedSearchAndFavoritesWithinTier() {
        let catalog = LauncherCatalog([
            app("Xcode"), app("Visual Studio Code"), app("Codex"), app("Code Runner"),
            app("Calendar"), app("Console"),
        ])
        let none = [Int?](repeating: nil, count: catalog.count)
        #expect(names(catalog, catalog.search("code", pinned: none))
                == ["Code Runner", "Codex", "Visual Studio Code", "Xcode"])
        #expect(names(catalog, catalog.search("  code", pinned: none)).first == "Code Runner")
        #expect(catalog.search("   ", pinned: none) == [])
        #expect(catalog.search("qqq", pinned: none) == [])

        var fav = none
        fav[catalog.index(ofPath: "/Applications/Codex.app")!] = 0
        fav[catalog.index(ofPath: "/Applications/Xcode.app")!] = 1
        #expect(names(catalog, catalog.search("code", pinned: fav))
                == ["Codex", "Code Runner", "Visual Studio Code", "Xcode"])
    }

    @Test func favoritesPinOrderAndSharedLastTier() {
        let c1 = LauncherCatalog([app("Alpha Code"), app("Code A"), app("Code B"), app("Code C")])
        var pins = [Int?](repeating: nil, count: c1.count)
        pins[c1.index(ofPath: "/Applications/Code C.app")!] = 0
        pins[c1.index(ofPath: "/Applications/Code A.app")!] = 1
        #expect(names(c1, c1.search("code", pinned: pins)) == ["Code C", "Code A", "Code B", "Alpha Code"])

        let c2 = LauncherCatalog([app("Vast Scale Calc"), app("Devscope"), app("Vasco")])
        let none = [Int?](repeating: nil, count: c2.count)
        #expect(names(c2, c2.search("vsc", pinned: none)) == ["Devscope", "Vast Scale Calc", "Vasco"])
        var fav = none
        fav[c2.index(ofPath: "/Applications/Vasco.app")!] = 0
        #expect(names(c2, c2.search("vsc", pinned: fav)) == ["Devscope", "Vasco", "Vast Scale Calc"])
    }

    @Test func mergingAppsAndDemotedFolders() {
        let apps = [
            (value: "Adobe Premiere Pro", id: "/A/Premiere.app", tier: LauncherMatchTier.wordPrefix),
            (value: "Proxyman", id: "/A/Proxyman.app", tier: .prefix),
            (value: "1Password", id: "/A/1Password.app", tier: .subsequence),
        ]
        let folders = [
            (value: "Projects", id: "/U/Projects", tier: LauncherMatchTier.prefix),
            (value: "pr-play", id: "/U/pr-play", tier: .subsequence),
        ]
        #expect(LauncherRanking.merge([(apps, false), (folders, false)], favorites: [])
                == ["Proxyman", "Projects", "Adobe Premiere Pro", "1Password", "pr-play"])
        #expect(LauncherRanking.merge([(apps, false), (folders, true)], favorites: [])
                == ["Proxyman", "Adobe Premiere Pro", "Projects", "1Password", "pr-play"])
        #expect(LauncherRanking.merge([(apps, false), (folders, true)], favorites: ["/U/Projects", "/A/Proxyman.app"])
                == ["Projects", "Proxyman", "Adobe Premiere Pro", "1Password", "pr-play"])
    }

    @Test func sortingAndDuplicateDisambiguation() {
        let sorted = LauncherCatalog([
            app("zeta"), app("Alpha"), app("Émile"), app("beta"), app("App 10"), app("App 9"),
            app("alpha", "/Users/x/Applications/alpha.app"),
        ])
        #expect(sorted.apps.map(\.name) == ["Alpha", "alpha", "App 9", "App 10", "beta", "Émile", "zeta"])

        let home = "/Users/someone"
        let dupes = LauncherCatalog([
            app("Sukusho", "/Applications/Sukusho.app", "1.3.0 beta 1"),
            app("Sukusho", "/Applications/Betas/Sukusho.app", "1.3.0 beta 3"),
            app("sukusho", "/Users/someone/Applications/Sukusho.app", "1.3.0 beta 4"),
            app("Messages", "/System/Applications/Messages.app", "14.0"),
            app("Messages", "/Users/someone/Applications/Chrome Apps.localized/Messages.app", "14.0"),
            app("Notes", "/Applications/Notes.app"),
            app("Notes", "/Volumes/Old/Notes.app"),
            app("Safari", "/Applications/Safari.app", "26.0"),
        ], home: home)
        func detail(_ path: String) -> String? { dupes.details[dupes.index(ofPath: path)!] }
        #expect(detail("/Applications/Sukusho.app") == "1.3.0 beta 1")
        #expect(detail("/Applications/Betas/Sukusho.app") == "1.3.0 beta 3")
        #expect(detail("/Users/someone/Applications/Sukusho.app") == "1.3.0 beta 4")
        #expect(detail("/System/Applications/Messages.app") == "/System/Applications")
        #expect(detail("/Users/someone/Applications/Chrome Apps.localized/Messages.app") == "~/Applications/Chrome Apps.localized")
        #expect(detail("/Volumes/Old/Notes.app") == "/Volumes/Old")
        #expect(detail("/Applications/Safari.app") == nil)
    }

    @Test func sectionsSeparateFavoritesAppsAndFoldersAndRouteZKeyword() {
        let apps = LauncherCatalog([app("Proxyman"), app("Adobe Premiere Pro"), app("Safari")])
        let low = "/Users/me/proj-low"
        let high = "/Users/me/proj-high"
        let folders = Zoxide.catalog([
            Zoxide.Folder(path: low, score: 12),
            Zoxide.Folder(path: high, score: 96),
            Zoxide.Folder(path: "/Users/me/Projects/dev/unleash-swift", score: 50),
        ])
        let favs = LauncherFavorites(["/Applications/Safari.app", low])

        let unfiltered = LauncherList.sections(query: "", apps: apps, folders: folders, favorites: favs, home: "/Users/me")
        #expect(unfiltered.map(\.title) == ["Favorites", "Applications", "Folders"])
        #expect(unfiltered[0].rows.map(\.id) == [
            LauncherRowID(inFavorites: true, path: "/Applications/Safari.app"),
            LauncherRowID(inFavorites: true, path: low),
        ])
        #expect(unfiltered[1].rows.map(\.id).contains(LauncherRowID(inFavorites: false, path: "/Applications/Safari.app")))

        // Normal search puts pinned lower-score folder before unpinned higher-score folder.
        let normalProj = LauncherList.sections(query: "proj", apps: apps, folders: folders, favorites: favs, home: "/Users/me")
        #expect(normalProj.flatMap(\.rows).map(\.path) == [low, high])

        // `z ` keyword routes strictly through zoxide matching in score order, beating pinned lower-score folders.
        let zProj = LauncherList.sections(query: "z proj", apps: apps, folders: folders, favorites: favs, home: "/Users/me")
        #expect(zProj.flatMap(\.rows).map(\.path) == [high, low])
        #expect(zProj.flatMap(\.rows).allSatisfy { $0.kind == .folder })

        // "pro" keeps app prefix/word-prefix above unpinned folder prefix.
        let pro = LauncherList.sections(query: "pro", apps: apps, folders: folders, favorites: LauncherFavorites(), home: "/Users/me")
        #expect(pro.flatMap(\.rows).map(\.title) == ["Proxyman", "Adobe Premiere Pro", "proj-high", "proj-low"])
    }

    @Test func movedSelectionAdvancesAndClampsWithoutRebuilding() {
        let rows = (0..<5).map { i in
            LauncherRow(
                id: LauncherRowID(inFavorites: false, path: "/tmp/f\(i)"),
                kind: .folder, path: "/tmp/f\(i)", title: "f\(i)", detail: "/tmp", isFavorite: false
            )
        }
        #expect(LauncherList.movedSelection(from: nil, by: 1, in: []) == nil)
        #expect(LauncherList.movedSelection(from: nil, by: 1, in: rows) == rows[1].id)
        #expect(LauncherList.movedSelection(from: nil, by: -1, in: rows) == rows[0].id)
        #expect(LauncherList.movedSelection(from: rows[3].id, by: 1, in: rows) == rows[4].id)
        #expect(LauncherList.movedSelection(from: rows[4].id, by: 1, in: rows) == rows[4].id)
        #expect(LauncherList.movedSelection(from: rows[3].id, by: -1, in: rows) == rows[2].id)
        // A stale selection ID falls back to index 0.
        let stale = LauncherRowID(inFavorites: false, path: "/tmp/gone")
        #expect(LauncherList.movedSelection(from: stale, by: 1, in: rows) == rows[1].id)
    }

    @Test func scannerSyntheticTreeAndFavoritesPersistence() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sukusho-launcher-scan-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        func bundle(_ rel: String, version: String?) throws {
            let path = root.appendingPathComponent(rel).path
            try fm.createDirectory(atPath: path + "/Contents", withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleName": (path as NSString).lastPathComponent]
            if let version { info["CFBundleShortVersionString"] = version }
            (info as NSDictionary).write(toFile: path + "/Contents/Info.plist", atomically: true)
        }
        try bundle("Apps/Alpha.app", version: "1.0")
        try bundle("Apps/Utilities/Beta.app", version: nil)
        try bundle("Apps/Utilities/Deeper/Gamma.app", version: "3")
        try bundle("Apps/.Hidden.app", version: "1")
        try bundle("Home/Chrome Apps.localized/Delta.app", version: "  ")
        try bundle("Extra/Epsilon.app", version: "5.1")
        try bundle("Outside/Sneaky.app", version: "9.0")
        try bundle("OutsideDir/Nested.app", version: "9.1")
        try fm.createSymbolicLink(atPath: root.path + "/Apps/Alias.app", withDestinationPath: root.path + "/Apps/Alpha.app")
        try fm.createSymbolicLink(atPath: root.path + "/Apps/Escaping.app", withDestinationPath: root.path + "/Outside/Sneaky.app")
        try fm.createSymbolicLink(atPath: root.path + "/Apps/LinkedOutside", withDestinationPath: root.path + "/OutsideDir")
        // An alias whose lexical prefix sits inside the root but traverses an intermediate symlink out of the root.
        try fm.createSymbolicLink(atPath: root.path + "/Apps/ViaIntermediate.app", withDestinationPath: root.path + "/Apps/LinkedOutside/Nested.app")
        fm.createFile(atPath: root.path + "/Apps/readme.app", contents: Data())

        let found = LauncherAppScanner.scan(
            [.init(root.path + "/Apps", depth: 1), .init(root.path + "/Home", depth: 1), .init(root.path + "/Missing", depth: 1)],
            extras: [root.path + "/Extra/Epsilon.app", root.path + "/Apps/Alpha.app"]
        )
        let byName = Dictionary(found.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let alpha = byName["Alpha"] ?? byName["Alias"]
        #expect(Set(byName.keys).subtracting(["Alpha", "Alias"]) == ["Beta", "Delta", "Epsilon"])
        #expect(byName["Sneaky"] == nil && byName["Escaping"] == nil && byName["Nested"] == nil && byName["ViaIntermediate"] == nil)
        #expect(found.count == 4)
        #expect(alpha?.version == "1.0")
        #expect(byName["Beta"]?.version == nil)
        #expect(byName["Delta"]?.version == nil)

        // Favorites round-trip and corrupt file resilience.
        let favURL = root.appendingPathComponent("nested/favorites.json")
        #expect(LauncherFavorites.load(favURL) == LauncherFavorites())
        var favs = LauncherFavorites()
        let pinnedA = favs.toggle("/A.app")
        let pinnedB = favs.toggle("/B.app")
        let pinnedC = favs.toggle("/C.app")
        let unpinnedB = favs.toggle("/B.app")
        #expect(pinnedA && pinnedB && pinnedC)
        #expect(!unpinnedB)
        try favs.save(favURL)
        var reloaded = LauncherFavorites.load(favURL)
        #expect(reloaded.paths == ["/A.app", "/C.app"])
        reloaded.toggle("/B.app")
        try reloaded.save(favURL)
        #expect(LauncherFavorites.load(favURL).paths == ["/A.app", "/C.app", "/B.app"])
        try Data("not json".utf8).write(to: favURL)
        #expect(LauncherFavorites.load(favURL) == LauncherFavorites())

        // App cache round-trip.
        let cacheURL = root.appendingPathComponent("apps.json")
        let apps = [app("Alpha", nil, "1"), app("Beta")]
        try LauncherStore.write(apps, to: cacheURL)
        #expect(LauncherStore.loadApps(cacheURL) == apps)

        // Scanner stops early when cancelled mid-walk.
        var checks = 0
        let partial = LauncherAppScanner.scan(
            [.init(root.path + "/Apps", depth: 1), .init(root.path + "/Home", depth: 1)],
            extras: [root.path + "/Extra/Epsilon.app"],
            isCancelled: {
                checks += 1
                return checks > 3
            }
        )
        #expect(partial.count < found.count)
    }

    @Test func scannerRejectsSymlinkedConfiguredRootsAndSystemVolumesDataAliases() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sukusho-launcher-privacy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        func bundle(_ rel: String) throws {
            let path = root.appendingPathComponent(rel).path
            try fm.createDirectory(atPath: path + "/Contents", withIntermediateDirectories: true)
            (["CFBundleName": (path as NSString).lastPathComponent] as NSDictionary)
                .write(toFile: path + "/Contents/Info.plist", atomically: true)
        }

        try bundle("Apps/Safe.app")
        try bundle("Outside/Private.app")
        // Symlinked configured root pointing outside: must be rejected before resolving or trusting.
        try fm.createSymbolicLink(atPath: root.path + "/SymlinkedRoot", withDestinationPath: root.path + "/Outside")
        // Aliases inside Apps attempting to reach Outside through the symlinked root or directly.
        try fm.createSymbolicLink(atPath: root.path + "/Apps/ViaSymlinkedRoot.app", withDestinationPath: root.path + "/SymlinkedRoot/Private.app")
        try fm.createSymbolicLink(atPath: root.path + "/Apps/ToOutsideTarget.app", withDestinationPath: root.path + "/Outside/Private.app")

        let scanned = LauncherAppScanner.scan(
            [.init(root.path + "/SymlinkedRoot", depth: 1), .init(root.path + "/Apps", depth: 1)],
            extras: []
        )
        #expect(scanned.map(\.name) == ["Safe"])

        // An alias targeting `/System/Volumes/Data/...` (which maps to `/Users/...`) must be rejected
        // even when system app alias roots are allowed.
        let systemAllowed = ["/Applications", "/System/Applications"] + LauncherAppScanner.systemAppAliasRoots
        let dataVolumeTarget = "/System/Volumes/Data" + LauncherAppScanner.realPath(root.path + "/Outside/Private.app")
        let dataVolumeAlias = root.path + "/Apps/ViaSystemVolumesData.app"
        try fm.createSymbolicLink(atPath: dataVolumeAlias, withDestinationPath: dataVolumeTarget)
        #expect(!LauncherAppScanner.symlinkStaysInside(dataVolumeAlias, allowedRoots: systemAllowed))

        let docsAlias = root.path + "/Apps/ViaSystemVolumesDataDocs.app"
        try fm.createSymbolicLink(atPath: docsAlias, withDestinationPath: "/System/Volumes/Data/Users/someone/Documents/Local.app")
        #expect(!LauncherAppScanner.symlinkStaysInside(docsAlias, allowedRoots: systemAllowed))

        // Apple's real Safari Cryptex symlink still passes the restricted allowlist.
        #expect(LauncherAppScanner.symlinkStaysInside("/Applications/Safari.app", allowedRoots: systemAllowed))
    }

    @Test func scannerFindsNestedContentsApplicationsAndKeepsGuards() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sukusho-launcher-nested-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        func bundle(_ rel: String, version: String? = nil) throws {
            let path = root.appendingPathComponent(rel).path
            try fm.createDirectory(atPath: path + "/Contents", withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleName": (path as NSString).lastPathComponent]
            if let version { info["CFBundleShortVersionString"] = version }
            (info as NSDictionary).write(toFile: path + "/Contents/Info.plist", atomically: true)
        }

        // Top-level bundle with Contents/Applications and Contents/Developer/Applications,
        // plus a depth-1 bundle with Contents/Applications.
        try bundle("Apps/Xcode.app", version: "27.2")
        try bundle("Apps/Xcode.app/Contents/Applications/Icon Composer.app", version: "1.0")
        try bundle("Apps/Xcode.app/Contents/Applications/Instruments.app", version: "27.2")
        try bundle("Apps/Xcode.app/Contents/Developer/Applications/Simulator.app", version: "27.2")
        try bundle("Apps/Xcode.app/Contents/Frameworks/Helper.app", version: "1.0")
        try bundle("Apps/Xcode.app/Contents/Applications/.Hidden.app", version: "1.0")
        try bundle("Apps/Xcode.app/Contents/Applications/Sub/SubApp.app", version: "1.0")
        try bundle("Apps/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Applications/TooDeep.app", version: "1.0")
        fm.createFile(atPath: root.path + "/Apps/Xcode.app/Contents/Applications/NotABundle.app", contents: Data())
        try bundle("Apps/Vendor/Xcode-beta.app", version: "27.3")
        try bundle("Apps/Vendor/Xcode-beta.app/Contents/Applications/FileMerge.app", version: "2.15")

        // Alias sorting before Xcode.app must not stop Xcode.app's own embedded folders from being scanned.
        try fm.createSymbolicLink(atPath: root.path + "/Apps/A_AliasXcode.app", withDestinationPath: root.path + "/Apps/Xcode.app")
        // In-root symlink inside Contents/Applications deduplicates cleanly.
        try fm.createSymbolicLink(
            atPath: root.path + "/Apps/Xcode.app/Contents/Applications/InstrumentsAlias.app",
            withDestinationPath: root.path + "/Apps/Xcode.app/Contents/Applications/Instruments.app"
        )
        // Loop guard: an embedded app symlink pointing back to its own host must not recurse or duplicate.
        try bundle("Apps/LoopHost.app", version: "1.0")
        try fm.createDirectory(atPath: root.path + "/Apps/LoopHost.app/Contents/Applications", withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: root.path + "/Apps/LoopHost.app/Contents/Applications/Back.app",
            withDestinationPath: root.path + "/Apps/LoopHost.app"
        )

        // Escaping symlinks at every level (host, Contents, Developer, Applications, and embedded leaf) must be rejected.
        try bundle("Outside/Sneaky.app", version: "9.0")
        try bundle("Outside/Sneaky.app/Contents/Applications/InsideSneaky.app", version: "9.0")
        try fm.createSymbolicLink(
            atPath: root.path + "/Apps/EscapingHost.app",
            withDestinationPath: root.path + "/Outside/Sneaky.app"
        )
        try fm.createSymbolicLink(
            atPath: root.path + "/Apps/Xcode.app/Contents/Applications/Escaping.app",
            withDestinationPath: root.path + "/Outside/Sneaky.app"
        )
        try bundle("OutsideContents/Applications/LeakedViaContents.app", version: "9.1")
        try fm.createDirectory(atPath: root.path + "/Apps/LinkedContents.app", withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: root.path + "/Apps/LinkedContents.app/Contents",
            withDestinationPath: root.path + "/OutsideContents"
        )
        try bundle("OutsideAppsDir/LeakedViaAppsDir.app", version: "9.2")
        try fm.createDirectory(atPath: root.path + "/Apps/LinkedAppsDir.app/Contents", withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: root.path + "/Apps/LinkedAppsDir.app/Contents/Applications",
            withDestinationPath: root.path + "/OutsideAppsDir"
        )
        try bundle("OutsideDevDir/Applications/LeakedViaDevDir.app", version: "9.3")
        try fm.createDirectory(atPath: root.path + "/Apps/LinkedDevDir.app/Contents", withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: root.path + "/Apps/LinkedDevDir.app/Contents/Developer",
            withDestinationPath: root.path + "/OutsideDevDir"
        )

        let scanned = LauncherAppScanner.scan([.init(root.path + "/Apps", depth: 1)], extras: [])
        let byName = Dictionary(scanned.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })

        #expect(byName["Icon Composer"]?.path == root.path + "/Apps/Xcode.app/Contents/Applications/Icon Composer.app")
        #expect(byName["Icon Composer"]?.version == "1.0")
        #expect(byName["Instruments"] != nil || byName["InstrumentsAlias"] != nil)
        #expect(byName["Simulator"]?.path == root.path + "/Apps/Xcode.app/Contents/Developer/Applications/Simulator.app")
        #expect(byName["Simulator"]?.version == "27.2")
        #expect(byName["FileMerge"]?.path == root.path + "/Apps/Vendor/Xcode-beta.app/Contents/Applications/FileMerge.app")
        #expect(byName["FileMerge"]?.version == "2.15")
        #expect(byName["LoopHost"]?.path == root.path + "/Apps/LoopHost.app")

        // Rejected / skipped entries.
        #expect(byName["Helper"] == nil)
        #expect(byName[".Hidden"] == nil && byName["Hidden"] == nil)
        #expect(byName["SubApp"] == nil)
        #expect(byName["TooDeep"] == nil)
        #expect(byName["NotABundle"] == nil)
        #expect(byName["Back"] == nil)
        #expect(byName["Sneaky"] == nil && byName["Escaping"] == nil && byName["EscapingHost"] == nil && byName["InsideSneaky"] == nil)
        #expect(byName["LeakedViaContents"] == nil)
        #expect(byName["LeakedViaAppsDir"] == nil)
        #expect(byName["LeakedViaDevDir"] == nil)
        // Expected entries: Xcode (or A_AliasXcode), Icon Composer, Instruments (or alias), Simulator,
        // Xcode-beta, FileMerge, LoopHost, LinkedContents, LinkedAppsDir, LinkedDevDir = 10 unique apps.
        #expect(scanned.count == 10)

        // z's .app filtering still excludes paths inside .app bundles (including embedded app folders).
        #expect(Zoxide.entries([
            Zoxide.Folder(path: "/Applications/Xcode.app/Contents/Applications", score: 10),
            Zoxide.Folder(path: "/Applications/Xcode.app/Contents/Applications/Icon Composer.app", score: 9),
            Zoxide.Folder(path: "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app", score: 8),
            Zoxide.Folder(path: "/Users/me/Projects", score: 5),
        ]).map(\.path) == ["/Users/me/Projects"])
    }


    @Test func realMacScanFindsStandardApps() {
        let real = LauncherAppScanner.scan()
        let paths = Set(real.map(\.path))
        #expect(paths.contains(LauncherAppScanner.finder))
        #expect(paths.contains("/System/Applications/Calculator.app"))
        #expect(paths.contains("/System/Applications/Utilities/Terminal.app"))
        #expect(paths.contains("/Applications/Safari.app"))
        let iconComposer = "/Applications/Xcode.app/Contents/Applications/Icon Composer.app"
        if FileManager.default.fileExists(atPath: iconComposer) {
            #expect(paths.contains(iconComposer))
        }
        #expect(!real.contains { $0.name.hasSuffix(".app") })
        #expect(paths.count == real.count)
    }
}

@Suite
struct ClipboardLauncherZoxideTests {
    @Test func discoveryRefusesNonregularExecutableCandidates() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(Zoxide.binary(in: [directory.path]) == nil)
    }

    @Test @MainActor func zoxideRefusesUnapprovedBytesAndNewSymlinkTargetsBeforeLaunch() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("first")
        let next = root.appendingPathComponent("second")
        let link = root.appendingPathComponent("zoxide")
        let approvalFile = root.appendingPathComponent("Zoxide Approval.json")
        let approval = Zoxide.Approval(storage: .protectedFile(in: root, named: approvalFile.lastPathComponent))
        let original = Data("original fixture".utf8)
        #expect(Zoxide.binary(in: [link.path]) == nil)
        #expect(files.createFile(atPath: source.path, contents: original, attributes: [.posixPermissions: 0o700]))
        #expect(files.createFile(atPath: next.path, contents: original, attributes: [.posixPermissions: 0o700]))
        try files.createSymbolicLink(at: link, withDestinationURL: source)
        let approvedBinary = try #require(Zoxide.binary(in: [link.path]))
        #expect(approvedBinary.identity.path == source.resolvingSymlinksInPath().path)

        var starts = 0
        func rejectLaunch(_ process: Process) throws {
            starts += 1
            throw CocoaError(.executableLoad)
        }
        #expect(Zoxide.fetch(binary: approvedBinary, approved: approval.load(), launch: rejectLaunch)
                == .needsApproval(approvedBinary.identity))
        try approval.save(approvedBinary.identity)
        let reopened = Zoxide.Approval(storage: .protectedFile(in: root, named: approvalFile.lastPathComponent))
        let saved = try #require(reopened.load())
        #expect(saved == approvedBinary.identity)

        try Data("changed fixture".utf8).write(to: source)
        let changed = try #require(Zoxide.binary(in: [link.path]))
        #expect(Zoxide.fetch(binary: changed, approved: saved, launch: rejectLaunch) == .needsApproval(changed.identity))

        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: next)
        let retargeted = try #require(Zoxide.binary(in: [link.path]))
        #expect(Zoxide.fetch(binary: retargeted, approved: saved, launch: rejectLaunch) == .needsApproval(retargeted.identity))
        #expect(starts == 0)

        // The caller receives the approved snapshot even if the original path has since been replaced.
        let result = Zoxide.fetch(binary: approvedBinary, approved: saved, launch: { process in
            starts += 1
            let executable = try #require(process.executableURL)
            #expect(try Data(contentsOf: executable) == original)
            throw CocoaError(.executableLoad)
        })
        #expect(result == .failed)
        #expect(starts == 1)

        try reopened.save(nil)
        #expect(Zoxide.fetch(binary: approvedBinary, approved: approval.load(), launch: rejectLaunch)
                == .needsApproval(approvedBinary.identity))
        try Data("unreadable record".utf8).write(to: approvalFile)
        #expect(Zoxide.fetch(binary: approvedBinary, approved: approval.load(), launch: rejectLaunch)
                == .needsApproval(approvedBinary.identity))
        #expect(starts == 1)
    }

    @Test func parsesOutputAndRunsStubBinary() throws {
        let output = "  96.0 /Users/me/Projects\n   9.5 /Users/me/My Folder\n12345.6 /tmp/a  b \n"
            + "garbage\n  1.0 relative/path\n   0.3 /\n"
        #expect(Zoxide.parse(output) == [
            Zoxide.Folder(path: "/Users/me/Projects", score: 96),
            Zoxide.Folder(path: "/Users/me/My Folder", score: 9.5),
            Zoxide.Folder(path: "/tmp/a  b ", score: 12345.6),
            Zoxide.Folder(path: "/", score: 0.3),
        ])
        #expect(Zoxide.parse("") == [])

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("sukusho-zoxide-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        func stub(_ name: String, _ script: String) throws -> Zoxide.Binary {
            let path = dir.appendingPathComponent(name).path
            fm.createFile(atPath: path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
            return try #require(Zoxide.binary(in: [path]))
        }
        let good = try stub("zoxide", """
            #!/bin/sh
            [ "$*" = "query --list --score --all" ] || exit 3
            printf '  42.0 /tmp/with space\\n   1.5 /tmp/b\\n'
            """)
        #expect(Zoxide.fetch(binary: good, approved: good.identity) == .success([
            Zoxide.Folder(path: "/tmp/with space", score: 42),
            Zoxide.Folder(path: "/tmp/b", score: 1.5),
        ]))
        let failing = try stub("failing", "#!/bin/sh\nexit 1\n")
        #expect(Zoxide.fetch(binary: failing, approved: failing.identity) == .failed)
        #expect(Zoxide.binary(in: [dir.appendingPathComponent("missing").path, good.identity.path])?.identity == good.identity)
        #expect(Zoxide.binary(in: [dir.appendingPathComponent("missing").path]) == nil)
        let native = try #require(Zoxide.binary(in: ["/usr/bin/true"]))
        #expect(Zoxide.fetch(binary: native, approved: native.identity) == .success([]))

        // Hanging binary is terminated on timeout and on cancellation.
        let hanging = try stub("hanging", "#!/bin/sh\nexec sleep 30\n")
        let timeoutStart = Date()
        #expect(Zoxide.fetch(binary: hanging, approved: hanging.identity, timeout: 0.2) == .failed)
        #expect(Date().timeIntervalSince(timeoutStart) < 2.0)

        let cancelStart = Date()
        let session = LauncherSession()
        let tok = session.begin()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) { session.invalidate() }
        #expect(Zoxide.fetch(binary: hanging, approved: hanging.identity, timeout: 5.0,
                             isCancelled: { !session.isCurrent(tok) }) == .cancelled)
        #expect(Date().timeIntervalSince(cancelStart) < 2.0)

        // Output exceeding maxBytes is rejected instead of growing unbounded.
        let noisy = try stub("noisy", "#!/bin/sh\nhead -c 2048 /dev/zero | tr '\\0' 'a'\n")
        #expect(Zoxide.fetch(binary: noisy, approved: noisy.identity, timeout: 2.0, maxBytes: 512) == .failed)

        // Direct child exits immediately while a background descendant keeps stdout open:
        // pipe read still hits its own monotonic deadline and cancellation instead of wedging.
        let pidFile1 = dir.appendingPathComponent("descendant1.pid").path
        let pidFile2 = dir.appendingPathComponent("descendant2.pid").path
        defer {
            for pf in [pidFile1, pidFile2] {
                if let raw = try? String(contentsOfFile: pf, encoding: .utf8),
                   let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    kill(pid, SIGKILL)
                }
            }
        }
        let descendantTimeout = try stub("descendant-timeout", """
            #!/bin/sh
            sleep 30 &
            echo $! > "\(pidFile1)"
            exit 0
            """)
        let descTimeoutStart = Date()
        #expect(Zoxide.fetch(binary: descendantTimeout, approved: descendantTimeout.identity, timeout: 0.2) == .failed)
        #expect(Date().timeIntervalSince(descTimeoutStart) < 2.0)

        let descendantCancel = try stub("descendant-cancel", """
            #!/bin/sh
            sleep 30 &
            echo $! > "\(pidFile2)"
            exit 0
            """)
        let descCancelStart = Date()
        let descSession = LauncherSession()
        let descTok = descSession.begin()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) { descSession.invalidate() }
        #expect(Zoxide.fetch(binary: descendantCancel, approved: descendantCancel.identity, timeout: 5.0,
                             isCancelled: { !descSession.isCurrent(descTok) }) == .cancelled)
        #expect(Date().timeIntervalSince(descCancelStart) < 2.0)
    }

    @Test func entriesSkipAppBundlesWithoutProbingFilesystem() {
        #expect(Zoxide.entries([
            Zoxide.Folder(path: "/Applications/X.app", score: 3),
            Zoxide.Folder(path: "/Applications/X.app/Contents", score: 5),
            Zoxide.Folder(path: "/nonexistent/never-probed", score: 2),
        ]).map(\.path) == ["/nonexistent/never-probed"])
    }

    @Test func zoxideKeywordAndMatchingAndScoreRanking() {
        #expect(Zoxide.keywordQuery("z proj") == "proj")
        #expect(Zoxide.keywordQuery("z ") == "")
        #expect(Zoxide.keywordQuery("z") == nil)
        #expect(Zoxide.keywordQuery("zoom") == nil)
        #expect(Zoxide.keywordQuery(" z proj") == nil)

        let folders = [
            Zoxide.Folder(path: "/Users/me/Projects/dev/unleash-swift", score: 32),
            Zoxide.Folder(path: "/Users/me/Projects/old-proj", score: 12),
            Zoxide.Folder(path: "/Users/me/Projects", score: 96),
            Zoxide.Folder(path: "/Users/me/Work/dev/notes", score: 50),
            Zoxide.Folder(path: "/Users/me/Projects/dev/proj-lab", score: 20),
        ]

        #expect(Zoxide.match("proj", in: folders).map(\.path)
                == ["/Users/me/Projects", "/Users/me/Projects/dev/proj-lab", "/Users/me/Projects/old-proj"])
        #expect(Zoxide.match("PROJ", in: folders).map(\.path)
                == ["/Users/me/Projects", "/Users/me/Projects/dev/proj-lab", "/Users/me/Projects/old-proj"])
        #expect(Zoxide.match("dev unl", in: folders).map(\.path) == ["/Users/me/Projects/dev/unleash-swift"])
        #expect(Zoxide.match("proj dev unl", in: folders).map(\.path) == ["/Users/me/Projects/dev/unleash-swift"])
        #expect(Zoxide.match("dev proj unl", in: folders).map(\.path) == [])
        #expect(Zoxide.match("unl dev", in: folders).map(\.path) == [])
        #expect(Zoxide.match("nope", in: folders).map(\.path) == [])
        #expect(Zoxide.match("dev nope", in: folders).map(\.path) == [])
        #expect(Zoxide.match("", in: folders).map(\.path) == [
            "/Users/me/Projects", "/Users/me/Work/dev/notes", "/Users/me/Projects/dev/unleash-swift",
            "/Users/me/Projects/dev/proj-lab", "/Users/me/Projects/old-proj",
        ])
        #expect(Zoxide.match("   ", in: folders).map(\.path) == [
            "/Users/me/Projects", "/Users/me/Work/dev/notes", "/Users/me/Projects/dev/unleash-swift",
            "/Users/me/Projects/dev/proj-lab", "/Users/me/Projects/old-proj",
        ])
        #expect(Zoxide.matches("/Users/me/dev/other/dev", query: "other dev"))
        #expect(!Zoxide.matches("/Users/me/dev/other", query: "other dev"))
        #expect(Zoxide.matches("/Users/me/Projects/dev/unleash-swift", query: "unl swift"))
        #expect(!Zoxide.matches("/Users/me/Projects/dev/unleash-swift", query: "swift unl"))
        #expect(!Zoxide.matches("/Users/me/aba", query: "ab ba"))
        #expect(Zoxide.matches("/Users/me/abba", query: "ab ba"))
    }

    @Test func zoxideUnicodeParity() {
        let german = [
            Zoxide.Folder(path: "/Users/me/Strasse", score: 96),
            Zoxide.Folder(path: "/Users/me/Straße", score: 12),
        ]
        #expect(Zoxide.match("straße", in: german).map(\.path) == ["/Users/me/Straße"])
        #expect(Zoxide.match("strasse", in: german).map(\.path) == ["/Users/me/Strasse"])
        #expect(Zoxide.match("STRAẞE", in: german).map(\.path) == ["/Users/me/Straße"])

        let composedCafe = "/Users/me/nfc/Caf\u{00E9}"
        let decomposedCafe = "/Users/me/nfd/Cafe\u{0301}"
        let cafes = [
            Zoxide.Folder(path: composedCafe, score: 96),
            Zoxide.Folder(path: decomposedCafe, score: 12),
        ]
        #expect(Zoxide.match("caf\u{00E9}", in: cafes).map(\.path) == [composedCafe])
        #expect(Zoxide.match("cafe\u{0301}", in: cafes).map(\.path) == [decomposedCafe])
        #expect(Zoxide.match("CAF\u{00C9}", in: cafes).map(\.path) == [composedCafe])
        #expect(Zoxide.match("CAFE\u{0301}", in: cafes).map(\.path) == [decomposedCafe])
        #expect(Zoxide.matches("/Users/me/CAFE\u{0301}", query: "cafe\u{0301}"))
        #expect(!Zoxide.matches("/Users/me/CAFE\u{0301}", query: "caf\u{00E9}"))

        let os = [Zoxide.Folder(path: "/Users/me/ΟΣ", score: 50)]
        #expect(Zoxide.match("ος", in: os).map(\.path) == ["/Users/me/ΟΣ"])
        #expect(Zoxide.match("οσ", in: os).map(\.path) == [])
        let osa = [Zoxide.Folder(path: "/Users/me/ΟΣΑ", score: 40)]
        #expect(Zoxide.match("οσα", in: osa).map(\.path) == ["/Users/me/ΟΣΑ"])
        #expect(Zoxide.match("οςα", in: osa).map(\.path) == [])
    }
}

@Suite
struct ClipboardPopupTabToggleTests {
    @Test func tabTogglesClipboardAndAppsWithoutShiftTab() {
        var mode: ClipboardPopupMode = .clipboard

        mode = mode.afterTab(launcherEnabled: true)
        #expect(mode == .apps)

        mode = mode.afterTab(launcherEnabled: true)
        #expect(mode == .clipboard)

        // Shift-Tab does not toggle.
        #expect(mode.afterTab(shifted: true, launcherEnabled: true) == .clipboard)
        #expect(ClipboardPopupMode.apps.afterTab(shifted: true, launcherEnabled: true) == .apps)
    }

    @Test func disabledSettingStaysInClipboardMode() {
        #expect(ClipboardPopupMode.clipboard.afterTab(launcherEnabled: false) == .clipboard)
        #expect(ClipboardPopupMode.clipboard.afterTab(shifted: true, launcherEnabled: false) == .clipboard)
        #expect(ClipboardPopupMode.apps.afterTab(launcherEnabled: false) == .clipboard)
        #expect(ClipboardPopupMode.apps.toggled(launcherEnabled: false) == .clipboard)
    }

    @Test func opensInTheLauncherWhenItIsOn() {
        #expect(ClipboardPopupMode.initial(launcherEnabled: true) == .apps)
        #expect(ClipboardPopupMode.initial(launcherEnabled: false) == .clipboard)
    }

    @Test func sessionInvalidatesPriorTokensAcrossCloseAndReopen() {
        let session = LauncherSession()
        #expect(session.currentToken == nil)
        #expect(!session.isCurrent(0))

        let first = session.begin()
        #expect(session.currentToken == first)
        #expect(session.isCurrent(first))
        // Repeated begin while active keeps the same session token.
        #expect(session.begin() == first)

        // Closing or disabling invalidates the active token immediately.
        session.invalidate()
        #expect(session.currentToken == nil)
        #expect(!session.isCurrent(first))

        // Reopening issues a strictly newer token; old in-flight work stays rejected.
        let second = session.begin()
        #expect(second != first)
        #expect(!session.isCurrent(first))
        #expect(session.isCurrent(second))
    }

    @Test func keyPolicyScopesTabAndRowKeysToSearchAndPassesThroughControlsAndIME() {
        // Plain Tab toggles only when the search field has focus.
        #expect(ClipboardPopupKeyPolicy.decide(
            keyCode: ClipboardPopupKeyPolicy.tabKeyCode, hasShift: false,
            hasCommandOrControlOrOption: false, focus: .search, hasMarkedText: false
        ) == .toggleMode)
        #expect(ClipboardPopupKeyPolicy.decide(
            keyCode: ClipboardPopupKeyPolicy.tabKeyCode, hasShift: true,
            hasCommandOrControlOrOption: false, focus: .search, hasMarkedText: false
        ) == .passThroughWithoutRefocus)
        #expect(ClipboardPopupKeyPolicy.decide(
            keyCode: ClipboardPopupKeyPolicy.tabKeyCode, hasShift: false,
            hasCommandOrControlOrOption: false, focus: .control, hasMarkedText: false
        ) == .passThroughWithoutRefocus)

        // IME composition in the search field lets Tab, Return, Escape, and arrows reach the field editor.
        for code in [ClipboardPopupKeyPolicy.tabKeyCode, ClipboardPopupKeyPolicy.returnKeyCode,
                     ClipboardPopupKeyPolicy.escapeKeyCode, 125] {
            #expect(ClipboardPopupKeyPolicy.decide(
                keyCode: code, hasShift: false, hasCommandOrControlOrOption: false,
                focus: .search, hasMarkedText: true
            ) == .passThroughWithoutRefocus)
        }

        // Focused non-search controls keep Space, Return, Tab, and arrows without stealing focus back to search.
        for code in [ClipboardPopupKeyPolicy.spaceKeyCode, ClipboardPopupKeyPolicy.returnKeyCode,
                     ClipboardPopupKeyPolicy.keypadEnterKeyCode, ClipboardPopupKeyPolicy.tabKeyCode, 125, 126] {
            #expect(ClipboardPopupKeyPolicy.decide(
                keyCode: code, hasShift: false, hasCommandOrControlOrOption: false,
                focus: .control, hasMarkedText: false
            ) == .passThroughWithoutRefocus)
        }
        // Escape and Command shortcuts still reach the popup while a control is focused.
        #expect(ClipboardPopupKeyPolicy.decide(
            keyCode: ClipboardPopupKeyPolicy.escapeKeyCode, hasShift: false,
            hasCommandOrControlOrOption: false, focus: .control, hasMarkedText: false
        ) == .handlePopupKey)
        #expect(ClipboardPopupKeyPolicy.decide(
            keyCode: 40, hasShift: false,
            hasCommandOrControlOrOption: true, focus: .control, hasMarkedText: false
        ) == .handlePopupKey)
    }
}

@Suite
struct LauncherUsageTests {
    private let day: TimeInterval = 86_400
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func blendsHowOftenWithHowLately() {
        var usage = LauncherUsage()
        for _ in 0..<4 { usage.record("often, a week ago", at: start) }
        usage.record("once, now", at: start + 7 * day)
        // Four openings halve to two in a week, still more than one.
        #expect(usage.rank("often, a week ago") > usage.rank("once, now"))
        usage.record("once, later", at: start + 21 * day)
        // After three weeks they're worth half an opening.
        #expect(usage.rank("once, later") > usage.rank("often, a week ago"))
        #expect(usage.rank("never") == -.infinity)
        // Two openings at one moment are exactly one doubling.
        usage.record("twice", at: start); usage.record("twice", at: start)
        #expect(abs(usage.rank("twice") - (start.timeIntervalSinceReferenceDate / LauncherUsage.halfLife + 1)) < 1e-9)
    }

    @Test func ordersTheListAndTiesInASearch() throws {
        let apps = LauncherCatalog(["Safari", "Slack", "Spotify", "Notes"].map { .init(path: "/A/\($0).app", name: $0) })
        let snippets = LauncherCatalog([.init(path: "id-1", name: "Signature", version: ";sig")])
        var usage = LauncherUsage()
        func sections(_ query: String) -> [LauncherSection] {
            LauncherList.sections(query: query, apps: apps, folders: .empty, favorites: LauncherFavorites(["/A/Notes.app"]), usage: usage,
                                  commands: LauncherCommand.allCases, snippets: snippets)
        }
        #expect(sections("").map(\.title) == ["Favorites", "Applications", "Commands"])
        #expect(sections("s").flatMap(\.rows).map(\.title).prefix(3) == ["Safari", "Slack", "Spotify"])

        usage.record("/A/Safari.app", at: start)
        usage.record("/A/Spotify.app", at: start + day)
        usage.record("/A/Notes.app", at: start + day)
        usage.record("/A/Deleted.app", at: start + 2 * day)
        let all = sections("")
        #expect(all.map(\.title) == ["Favorites", "Suggestions", "Applications", "Commands"])
        #expect(all[1].rows.map(\.title) == ["Spotify", "Safari"])
        // A suggestion isn't listed twice: two rows with one id would break the list.
        #expect(all[2].rows.map(\.title) == ["Notes", "Slack"])
        #expect(sections("s").flatMap(\.rows).map(\.title).prefix(3) == ["Spotify", "Safari", "Slack"])

        let signature = try #require(sections("sign").flatMap(\.rows).first)
        #expect(signature.kind == .snippet && signature.detail == ";sig" && signature.path == "id-1")
        // Used, a command passes the apps it only tied with.
        usage.record(LauncherCommand.snippets.itemID, at: start + 9 * day)
        #expect(sections("s").flatMap(\.rows).first?.kind == .command(.snippets))
    }

    @Test func survivesARoundTripAndABadFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sukusho-usage-\(UUID().uuidString)/usage.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(LauncherUsage.load(url) == LauncherUsage())
        var usage = LauncherUsage()
        usage.record("/A/Safari.app", at: start)
        try LauncherStore.write(usage, to: url)
        #expect(LauncherUsage.load(url) == usage)
        try Data("nope".utf8).write(to: url)
        #expect(LauncherUsage.load(url) == LauncherUsage())
    }
}

@Suite
struct LauncherCalculationTests {
    private func answer(_ query: String, _ locale: String = "en_US") -> String? {
        LauncherCalculation.evaluate(query, locale: Locale(identifier: locale))?.answer
    }

    @Test(arguments: [
        ("2+2", "4"), ("2 + 3 * 4", "14"), ("(2 + 3) * 4", "20"), ("10 / 4", "2.5"), ("12 x 3 =", "36"), ("7 × 6 ÷ 2", "21"),
        ("0.1 + 0.2", "0.3"), ("0.3 - 0.1*3", "0"), ("4.35 * 100", "435"), ("1,234 * 2", "2,468"), ("$45 + 20%", "54"),
        ("2^10", "1,024"), ("2^3^2", "512"), ("-2^2", "-4"), ("2^-1", "0.5"), ("5 - -3", "8"), ("10 % 3", "1"), ("5!", "120"),
        ("sqrt(16) + 9", "13"), ("sqrt 16", "4"), ("2 pi", "6.28318530717959"), ("2(3 + 4", "14"), ("1.5e3 + 1", "1,501"),
        ("20% of 85", "17"), ("80 + 10%", "88"), ("80 - 10%", "72"), ("15% off 60", "51"), ("12 divided by 4 plus 1", "4"),
        ("50%", "0.5"), ("80 + (10%)", "88"), ("80 - (10%)", "72"), ("80 + (10%)^2", "80.01"),
        ("10^20 * 3", "3E20"),
    ]) func works(_ query: String, _ expected: String) {
        #expect(answer(query) == expected)
    }

    @Test(arguments: [
        ("10 km in miles", "6.2137 mi"), ("1 mile to feet", "5,280 ft"), ("72f to c", "22.2222 °C"), ("0 c in f", "32 °F"),
        ("10 in in cm", "25.4 cm"), ("5.5 fl oz to ml", "162.6544 mL"), ("(2 + 3) kg to lbs", "11.0231 lb"), ("10 m2 to sq ft", "107.6391 ft²"),
        ("90 min to hours", "1.5 hr"), ("1.5 GB in mb", "1,500 MB"), ("60 mph to km/h", "96.5606 km/h"), ("1 mm to m", "0.001 m"),
    ]) func converts(_ query: String, _ expected: String) {
        #expect(answer(query) == expected)
    }

    /// Names of apps and folders, and sums not finished yet.
    @Test(arguments: ["", "safari", "1Password", "7-Zip", "42", "-5", "2 +", "10 km", "10 km to", "10 km to kg", "1/0", "sqrt(-1)", "5 apples",
                      "1,5 + 1", "3.1.4 + 1", ")2+2(", String(repeating: "(", count: 100_000) + "1+1"])
    func leavesOtherSearchesAlone(_ query: String) {
        #expect(answer(query) == nil)
    }

    @Test func copiesTheBareNumberAndReadsADecimalComma() {
        #expect(LauncherCalculation.evaluate("1,000 km to m", locale: Locale(identifier: "en_US"))?.plain == "1000000")
        #expect(LauncherCalculation.evaluate("1,5 * 1000", locale: Locale(identifier: "de_DE"))?.answer == "1.500")
        #expect(LauncherCalculation.evaluate("1,5 * 3", locale: Locale(identifier: "de_DE"))?.plain == "4,5")
    }

    @Test func leadsTheResults() {
        let apps = LauncherCatalog([.init(path: "/A/2+2.app", name: "2+2")])
        let rows = LauncherList.sections(query: "2+2", apps: apps, folders: .empty, favorites: LauncherFavorites()).flatMap(\.rows)
        #expect(rows.map(\.title) == ["4", "2+2"])
    }
}

@Suite
struct SnippetKeywordTests {
    private func matched(_ typed: String, _ keywords: [String] = [";sig", ";sign", "brb"]) -> [String] {
        var matcher = SnippetKeywordMatcher(keywords.map { ($0, $0) })
        return typed.compactMap { matcher.type(String($0))?.id }
    }

    @Test func findsAKeywordAsItsLastCharacterIsTyped() {
        #expect(matched("Thanks ;sig") == [";sig"])
        #expect(matched("x;sig;sig") == [";sig", ";sig"])
        #expect(matched("ok brb") == ["brb"])
        // Inside a word, only a keyword that starts with a symbol.
        #expect(matched("abrb") == [])
        #expect(matched(";SIG") == [])
        #expect(matched("; sig") == [])
        // One character is never a keyword.
        #expect(matched("aaa", ["a"]) == [])
    }

    @Test func forgetsAtReturnArrowsAndResets() {
        #expect(matched(";s\rig") == [])
        #expect(matched(";s\u{F702}ig") == [])
        var matcher = SnippetKeywordMatcher([(";sig", "1")])
        _ = matcher.type(";sx")
        matcher.deleteBackward()
        #expect(matcher.type("ig")?.length == 4)
        _ = matcher.type(";si")
        matcher.reset()
        #expect(matcher.type("g") == nil)
    }

    @Test func namesTheKeywordThatCannotWorkBesideAnother() {
        func clash(_ keyword: String, _ others: [String]) -> String? { SnippetKeywordMatcher.clash(of: keyword, with: others) }
        #expect(clash(";sign", [";ty", ";sig"]) == ";sig")
        #expect(clash(";sig", [";ty", ";sign"]) == ";sign")
        #expect(clash(";sig", [";sig"]) == ";sig")
        // The longer one wins when both end together, and a word isn't found inside another.
        #expect(clash("my;sig", [";sig"]) == nil)
        #expect(clash("brb", ["abrbx", ";ty", "", "b"]) == nil)
    }

    @Test func forgetsTheKeywordWhenDeletingAWord() {
        var matcher = SnippetKeywordMatcher([(";sig", "sign-off")])
        _ = matcher.type(";si")
        matcher.deleteBackward(byWord: true)
        #expect(matcher.type("ig") == nil)
        #expect(matcher.type(";sig")?.id == "sign-off")
    }
}
