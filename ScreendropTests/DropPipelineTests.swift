import Foundation
import Testing

@Suite
struct DropPipelineTests {
    private func freshDefaults() -> (UserDefaults, String) {
        let suite = "com.tommyent.Sukusho.DropPipelineTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test func builtInPresetsIncludeOptimizePlusWebPAsDualOutput() throws {
        let presets = DropPipeline.builtInPresets
        #expect(presets.count == 4)

        let optWebP = try #require(presets.first { $0.id == DropPipeline.optimizePlusWebPID })
        #expect(optWebP.name == "Optimize + WebP")
        #expect(optWebP.format == .webP)
        #expect(optWebP.keepOptimizedOriginal)
        #expect(optWebP.allowsDualOutput)
        #expect(optWebP.finish == .saveBeside)
        #expect(optWebP.secondaryTarget(jpegQuality: 75) == .smaller(jpegQuality: 75))

        let webPUpload = try #require(presets.first { $0.id == DropPipeline.webPAndUploadID })
        #expect(webPUpload.requiresCloud)
        #expect(webPUpload.finish == .uploadNow)
        #expect(webPUpload.primaryTarget(defaultWebPLossless: true, webPQuality: 75, jpegQuality: 75) == .webP(quality: 75, photoQuality: 75))

        let webReady = try #require(presets.first { $0.id == DropPipeline.webReadyID })
        #expect(webReady.resize == .px1920)
        #expect(webReady.finish == .saveToFolder(path: nil))

        let convertJPEG = try #require(presets.first { $0.id == DropPipeline.convertJPEGID })
        #expect(convertJPEG.name == "Convert to JPEG")
        #expect(convertJPEG.format == .jpeg)
        #expect(convertJPEG.finish == .replaceOriginals)
        #expect(convertJPEG.skipTransparentImages)
        #expect(!convertJPEG.allowsDualOutput)
        #expect(!optWebP.skipTransparentImages)
        #expect(!webReady.skipTransparentImages)
    }

    /// The grid's tiles, the steps card and the Library's Pipelines page name the same thing the same way.
    @Test func aDestinationHasOneNameEverywhere() {
        #expect(DropPipelineFinish.saveBeside.title == "Save Beside")
        #expect(DropPipelineFinish.saveToFolder(path: nil).title == "Save Folder")
        for finish in [DropPipelineFinish.saveBeside, .saveToFolder(path: nil), .copyFiles] {
            #expect(finish.shortSubtitle == finish.title)
        }
    }

    @Test func normalizationClearsContradictoryCombinationsAndEmptyNames() throws {
        // Dual output cannot apply to same-format optimize or replace-originals.
        let sameFormat = DropPipeline(name: "   ", format: .same, webPMode: .smaller, keepOptimizedOriginal: true, skipTransparentImages: true, finish: .saveBeside).normalized()
        #expect(!sameFormat.keepOptimizedOriginal)
        #expect(!sameFormat.skipTransparentImages)
        #expect(sameFormat.webPMode == .useSettings)
        #expect(sameFormat.name == "Optimize")

        let replace = DropPipeline(name: "Replace WebP", format: .webP, keepOptimizedOriginal: true, skipTransparentImages: true, finish: .replaceOriginals).normalized()
        #expect(!replace.keepOptimizedOriginal)
        #expect(!replace.skipTransparentImages)
        #expect(replace.secondaryTarget(jpegQuality: 75) == nil)

        // Legacy saved built-in Clean JPEG JSON (without `skipTransparentImages`) defaults to true on decode.
        let legacyJSON = """
        {
          "id": "\(DropPipeline.convertJPEGID.uuidString)",
          "name": "Clean JPEG",
          "symbol": "photo",
          "resize": 0,
          "format": "jpeg",
          "webPMode": "useSettings",
          "keepOptimizedOriginal": false,
          "extractOCRText": false,
          "finish": { "replaceOriginals": {} },
          "isBuiltIn": true
        }
        """
        let decoded = try JSONDecoder().decode(DropPipeline.self, from: Data(legacyJSON.utf8))
        #expect(decoded.skipTransparentImages)
    }

    @Test func primaryTargetRespectsWebPModeOverridesAndSettings() {
        let inherit = DropPipeline(name: "A", format: .webP, webPMode: .useSettings)
        #expect(inherit.primaryTarget(defaultWebPLossless: true, webPQuality: 80, jpegQuality: 70) == .webP(quality: nil, photoQuality: 80))
        #expect(inherit.primaryTarget(defaultWebPLossless: false, webPQuality: 80, jpegQuality: 70) == .webP(quality: 80, photoQuality: 80))

        let forcedLossless = DropPipeline(name: "B", format: .webP, webPMode: .lossless)
        #expect(forcedLossless.primaryTarget(defaultWebPLossless: false, webPQuality: 80, jpegQuality: 70) == .webP(quality: nil, photoQuality: 80))

        let forcedSmaller = DropPipeline(name: "C", format: .webP, webPMode: .smaller)
        #expect(forcedSmaller.primaryTarget(defaultWebPLossless: true, webPQuality: 65, jpegQuality: 70) == .webP(quality: 65, photoQuality: 65))
    }

    @MainActor
    @Test func stepChipsHonorWebPModeAndConfiguredQuality() {
        let inherited = DropPipeline(name: "Use Settings", format: .webP, webPMode: .useSettings)
        #expect(inherited.stepChips(defaultWebPLossless: false, webPQuality: 63, jpegQuality: 70).contains("WebP 63%"))
        #expect(inherited.stepChips(defaultWebPLossless: true, webPQuality: 63, jpegQuality: 70).contains("WebP Lossless"))

        let smaller = DropPipeline(name: "Smaller", format: .webP, webPMode: .smaller)
        #expect(smaller.stepChips(defaultWebPLossless: true, webPQuality: 63, jpegQuality: 70).contains("WebP 63%"))

        let lossless = DropPipeline(name: "Lossless", format: .webP, webPMode: .lossless)
        #expect(lossless.stepChips(defaultWebPLossless: false, webPQuality: 63, jpegQuality: 70).contains("WebP Lossless"))
    }

    @MainActor
    @Test func storePersistsEditsDuplicatesDeletesReordersAndFiltersCloud() throws {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = DropPipelineStore(defaults: defaults, storageKey: "test.pipelines")
        #expect(store.pipelines.count == 4)

        // Shelf hides Cloud-only chains when Cloud is unavailable.
        let noCloud = store.shelfPipelines(offersCloud: false, limit: 3)
        #expect(noCloud.allSatisfy { !$0.requiresCloud })
        #expect(noCloud.count == 3)

        let withCloud = store.shelfPipelines(offersCloud: true, limit: 3)
        #expect(withCloud.count == 3)
        #expect(withCloud.contains { $0.id == DropPipeline.webPAndUploadID })

        // Create, edit, and reload from defaults.
        var created = store.createNew()
        created.name = "Blog Export"
        created.resize = .px1600
        created.extractOCRText = true
        store.update(created)

        let reloaded = DropPipelineStore(defaults: defaults, storageKey: "test.pipelines")
        let match = try #require(reloaded.pipeline(id: created.id))
        #expect(match.name == "Blog Export")
        #expect(match.resize == .px1600)
        #expect(match.extractOCRText)

        // Duplicate and delete.
        let dup = try #require(reloaded.duplicate(created.id))
        #expect(dup.name == "Blog Export Copy")
        #expect(!dup.isBuiltIn)
        #expect(reloaded.delete(dup.id))
        #expect(reloaded.pipeline(id: dup.id) == nil)

        // Reorder moves the last item to index 0.
        let lastID = try #require(reloaded.pipelines.last?.id)
        reloaded.move(fromOffsets: IndexSet(integer: reloaded.pipelines.count - 1), toOffset: 0)
        #expect(reloaded.pipelines.first?.id == lastID)
    }

    @MainActor
    @Test func storeMigratesOnlyTheLegacyBuiltInJPEGName() throws {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let encoder = JSONEncoder()
        let builtIn = try #require(DropPipeline.builtInPresets.first { $0.id == DropPipeline.convertJPEGID })
        var legacy = builtIn
        legacy.name = "Clean JPEG"
        legacy.resize = .px1600
        let custom = DropPipeline(name: "Clean JPEG")
        defaults.set(try encoder.encode([custom, legacy]), forKey: "test.legacy")

        let store = DropPipelineStore(defaults: defaults, storageKey: "test.legacy")
        var expected = legacy
        expected.name = "Convert to JPEG"
        #expect(store.pipelines == [custom, expected])
        let migrated = DropPipelineStore(defaults: defaults, storageKey: "test.legacy")
        #expect(migrated.pipelines == [custom, expected])

        store.update(legacy)
        let reloaded = DropPipelineStore(defaults: defaults, storageKey: "test.legacy")
        #expect(reloaded.pipelines == [custom, legacy])

        legacy.name = "Photo handoff"
        defaults.set(try encoder.encode([legacy]), forKey: "test.renamed")
        let renamed = DropPipelineStore(defaults: defaults, storageKey: "test.renamed")
        #expect(renamed.pipelines == [legacy])

        defaults.set(try encoder.encode([custom]), forKey: "test.deleted")
        let deleted = DropPipelineStore(defaults: defaults, storageKey: "test.deleted")
        #expect(deleted.pipelines == [custom])
    }

    @MainActor
    @Test func storeNeverDeletesTheLastRemainingPipeline() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = DropPipelineStore(defaults: defaults, storageKey: "test.last")
        while store.pipelines.count > 1 {
            #expect(store.delete(store.pipelines[0].id))
        }
        #expect(store.pipelines.count == 1)
        #expect(!store.delete(store.pipelines[0].id))
        #expect(store.pipelines.count == 1)
    }
}
