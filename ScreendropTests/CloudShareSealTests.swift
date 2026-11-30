// Encrypted share links: the seal's known answers (the same file is checked into the
// Worker, which opens it with WebCrypto), failures, the 32 MB cap, the Keychain naming
// and the link's fragment. scripts/check-sealed-share-interop.mjs crosses the platforms.
import CryptoKit
import Foundation
import Testing

private final class SealFixtureBundle {}

@MainActor
@Suite
struct CloudShareSealTests {
    struct Vector: Decodable {
        let name, key, nonce, filename, contentType, file, plaintext, sealed: String
    }

    private func vectors() throws -> [Vector] {
        struct Document: Decodable { let vectors: [Vector] }
        let url = try #require(Bundle(for: SealFixtureBundle.self).url(forResource: "sealed-share-vectors", withExtension: "json"))
        return try JSONDecoder().decode(Document.self, from: Data(contentsOf: url)).vectors
    }

    private func bytes(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map {
            let start = hex.index(hex.startIndex, offsetBy: $0)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }

    @Test func knownAnswers() throws {
        let vectors = try vectors()
        #expect(vectors.count == 3)
        for vector in vectors {
            let key = SymmetricKey(data: try #require(CloudShareSeal.decodedKey(vector.key)))
            let file = bytes(vector.file)
            #expect(try CloudShareSeal.framed(file, filename: vector.filename, contentType: vector.contentType) == bytes(vector.plaintext))
            let sealed = try CloudShareSeal.seal(file, filename: vector.filename, contentType: vector.contentType,
                                                 key: key, nonce: AES.GCM.Nonce(data: bytes(vector.nonce)))
            #expect(sealed.combined == bytes(vector.sealed), "\(vector.name)")
            #expect(sealed.key == vector.key)
            #expect(try CloudShareSeal.open(bytes(vector.sealed), key: vector.key)
                    == .init(filename: vector.filename, contentType: vector.contentType, bytes: file))
        }
    }

    @Test func freshKeyAndNonceEachTime() throws {
        let file = Data("same file".utf8)
        let first = try CloudShareSeal.seal(file, filename: "a.png", contentType: "image/png")
        let second = try CloudShareSeal.seal(file, filename: "a.png", contentType: "image/png")
        #expect(first.key != second.key)
        #expect(first.combined.prefix(12) != second.combined.prefix(12))
        #expect(first.key.count == 43)
        #expect(try CloudShareSeal.open(first.combined, key: first.key).bytes == file)
    }

    @Test func tamperingAndWrongKeysFail() throws {
        let vector = try #require(try vectors().first)
        let sealed = bytes(vector.sealed)
        for index in [0, 11, 12, sealed.count / 2, sealed.count - 1] {
            var tampered = sealed
            tampered[index] ^= 0x01
            #expect(throws: CloudShareSeal.Failure.wrongKey) { try CloudShareSeal.open(tampered, key: vector.key) }
        }
        #expect(throws: CloudShareSeal.Failure.wrongKey) { try CloudShareSeal.open(sealed.prefix(sealed.count - 1), key: vector.key) }
        let other = CloudShareSeal.encodedKey(SymmetricKey(size: .bits256))
        #expect(throws: CloudShareSeal.Failure.wrongKey) { try CloudShareSeal.open(sealed, key: other) }
        for malformed in ["", String(vector.key.dropLast()), vector.key + "A", vector.key.replacingOccurrences(of: "A", with: "+")] {
            #expect(CloudShareSeal.decodedKey(malformed) == nil, "\(malformed)")
            #expect(throws: CloudShareSeal.Failure.wrongKey) { try CloudShareSeal.open(sealed, key: malformed) }
        }
    }

    @Test func framingIsChecked() throws {
        let header = Data(#"{"contentType":"image/png","filename":"a.png"}"#.utf8)
        func framed(length: UInt32, _ body: Data) -> Data {
            withUnsafeBytes(of: length.bigEndian) { Data($0) } + body
        }
        #expect(try CloudShareSeal.unframed(framed(length: UInt32(header.count), header + Data([1, 2])))
                == .init(filename: "a.png", contentType: "image/png", bytes: Data([1, 2])))
        let bad: [Data] = [
            Data([0, 0, 0]),
            framed(length: UInt32(header.count + 1), header),
            framed(length: 4097, Data(count: 5000)),
            framed(length: 3, Data("{}x".utf8)),
            framed(length: 2, Data("{}".utf8)),
            framed(length: 15, Data(#"{"filename":""}"#.utf8)),
            framed(length: 2, Data([0xC3, 0x28])),
        ]
        for data in bad {
            #expect(throws: CloudShareSeal.Failure.unreadable) { try CloudShareSeal.unframed(data) }
        }
    }

    @Test func refusesFilesOverTheCap() throws {
        #expect(throws: CloudShareSeal.Failure.tooLarge) {
            try CloudShareSeal.seal(Data(count: CloudShareSeal.maxFileBytes + 1), filename: "big.bin", contentType: "application/octet-stream")
        }
        let atCap = try CloudShareSeal.seal(Data(count: CloudShareSeal.maxFileBytes), filename: "cap.bin", contentType: "application/octet-stream")
        #expect(atCap.combined.count > CloudShareSeal.maxFileBytes)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Sukusho-SealTests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let small = folder.appendingPathComponent("shot.png")
        let large = folder.appendingPathComponent("large.zip")
        try Data(count: 10).write(to: small)
        #expect(FileManager.default.createFile(atPath: large.path, contents: nil))
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(CloudShareSeal.maxFileBytes + 1))
        try handle.close()
        #expect(CloudShareSeal.unavailableReason(fileURLs: [small]) == nil)
        #expect(CloudShareSeal.unavailableReason(fileURLs: [small, large]) == CloudShareSeal.unavailableNote)
        #expect(CloudShareSeal.unavailableReason(fileURLs: [small], isRecording: true) == CloudShareSeal.unavailableNote)
        #expect(CloudShareSeal.unavailableNote == "End-to-end encryption is for images and files up to 32 MB for now.")
    }

    @Test func sameUploadIDOnTwoWorkersKeepsBothKeys() throws {
        let keychain = keychain()
        let first = CloudShareSeal.encodedKey(SymmetricKey(data: Data(repeating: 1, count: 32)))
        let second = CloudShareSeal.encodedKey(SymmetricKey(data: Data(repeating: 2, count: 32)))
        let firstID = try #require(CloudShareID(worker: "https://first.example", uploadID: "a1"))
        let secondID = try #require(CloudShareID(worker: "https://second.example", uploadID: "a1"))
        #expect(keychain.keys.save(first, for: firstID))
        #expect(keychain.keys.save(second, for: secondID))
        #expect(Set(keychain.items().values.map(\.value)) == [first, second])
        #expect(keychain.keys.key(for: firstID) == first)
        #expect(keychain.keys.key(for: secondID) == second)
        keychain.keys.remove(firstID)
        #expect(keychain.keys.key(for: firstID) == nil)
        #expect(keychain.keys.key(for: secondID) == second)
    }

    @Test func linksCarryTheKeyInTheFragmentOfTheValidatedShare() throws {
        let worker = "https://Share.Example"
        let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        let target = try #require(CloudShareTarget("https://share.example:443/a1?t=12#old", worker: worker, uploadID: "a1"))
        #expect(target.link(key: key) == "https://share.example/a1?t=12#" + key)
        #expect(target.link(key: nil) == "https://share.example/a1?t=12")
        #expect(CloudShareTarget("https://share.example/a1", worker: worker)?.id == target.id)
        let alternatePort = try #require(CloudShareTarget("https://share.example:8443/a1", worker: worker + ":8443", uploadID: "a1"))
        #expect(alternatePort.id != target.id)
        for url in ["https://other.example/a1", "http://share.example/a1", "https://share.example:8443/a1",
                    "https://share.example/b2", "https://share.example/prefix/a1", "https://share.example/a1/",
                    "https://share.example/%611", "https://user@share.example/a1"] {
            #expect(CloudShareTarget(url, worker: worker, uploadID: "a1") == nil)
        }
        #expect(CloudShareTarget("https://share.example/!", worker: worker) == nil)
    }

    @Test func workerSaysWhichUploadsAreSealed() throws {
        let json = Data(#"{"uploads":[{"id":"a1","url":"https://w.example/a1","filename":"a.png","mediaType":"image","createdAt":"2026-10-23T10:00:00Z","encrypted":true},{"id":"b2","url":"https://w.example/b2","filename":"b.png","mediaType":"image","createdAt":"2026-10-23T10:00:00Z"}],"next":null}"#.utf8)
        let page = try CloudUploadList.decode(json)
        #expect(page.uploads.map(\.encrypted) == [true, nil])
        // Quick Look reads a sealed share from /api/media, as its page does.
        #expect(CloudPreviewCache.mediaURL(for: page.uploads[0])?.path == "/api/media/a1")
        #expect(CloudPreviewCache.mediaURL(for: page.uploads[1])?.path == "/api/image/b2")
        // The owner's feeds carry the flag too, so a link copied from them knows it needs a key.
        let feed = Data(#"{"comments":[{"id":"c1","uploadId":"a1","authorName":"A","text":"hi","createdAt":"2026-10-23T10:00:00Z","upload":{"filename":"a.png","mediaType":"image","shareUrl":"https://w.example/a1","encrypted":true}},{"id":"c2","uploadId":"b2","authorName":"B","text":"hi","createdAt":"2026-10-23T10:00:00Z","upload":{"filename":"b.png","mediaType":"image","shareUrl":"https://w.example/b2"}}],"next":null}"#.utf8)
        #expect(try CloudCommentList.decode(feed).comments.map(\.upload.encrypted) == [true, nil])
    }

    @Test func passwordUpdatesRequireAnExplicitStateForTheRequestedUpload() throws {
        func reply(_ id: String = "a1", state: String = "") -> Data {
            Data(#"{"id":"\#(id)","url":"https://w.example/\#(id)","filename":"a.png","mediaType":"image","createdAt":"2026-10-23T10:00:00Z"\#(state)}"#.utf8)
        }
        let on = #","hasPassword":true"#
        let off = #","hasPassword":false"#
        #expect(try CloudUploadList.decodeUpdatedUpload(reply(state: on), id: "a1", password: .some("password"))?.hasPassword == true)
        #expect(try CloudUploadList.decodeUpdatedUpload(reply(state: off), id: "a1", password: .some(nil))?.hasPassword == false)
        for body in [Data(), reply(), reply("b2", state: on), reply(state: off), reply(state: #","hasPassword":1"#)] {
            let error = #expect(throws: CloudUploadError.self) {
                try CloudUploadList.decodeUpdatedUpload(body, id: "a1", password: .some("password"))
            }
            guard case .passwordChangeUnconfirmed? = error else {
                Issue.record("Expected an unconfirmed password change")
                continue
            }
        }
        let error = #expect(throws: CloudUploadError.self) {
            try CloudUploadList.decodeUpdatedUpload(reply(state: on), id: "a1", password: .some(nil))
        }
        if case .passwordChangeUnconfirmed? = error {} else { Issue.record("Expected an unconfirmed password removal") }
        #expect(try CloudUploadList.decodeUpdatedUpload(reply(), id: "a1", password: nil)?.id == "a1")
        #expect(CloudUploadList.confirmsPassword(reply(state: on)))
        #expect(!CloudUploadList.confirmsPassword(reply(state: #","hasPassword":1"#)))
    }

    private func keychain(refusing: @escaping () -> Bool = { false }) -> (keys: CloudShareKeys, items: () -> [String: (value: String, label: String, created: Date)], set: (String, String, String, Date) -> Void) {
        final class Store { var items: [String: (value: String, label: String, created: Date)] = [:] }
        let store = Store()
        let keys = CloudShareKeys(
            read: { store.items[$0]?.value },
            write: { account, value, label in
                if refusing() { return false }
                store.items[account] = (value, label, .now)
                return true
            },
            delete: { store.items[$0] = nil },
            list: { store.items.map { ($0.key, $0.value.label, $0.value.created) } }
        )
        return (keys, { store.items }, { store.items[$0] = ($1, $2, $3) })
    }

    @Test func aKeyTheKeychainRefusesIsReported() throws {
        var refusing = true
        let keychain = keychain(refusing: { refusing })
        let key = try CloudShareSeal.seal(Data(), filename: "a", contentType: "").key
        let id = try #require(CloudShareID(worker: "https://w.example", uploadID: "a1"))
        #expect(!keychain.keys.save(key, for: id))
        #expect(keychain.keys.key(for: id) == nil)
        refusing = false
        #expect(keychain.keys.save(key, for: id))
        #expect(keychain.keys.key(for: id) == key)
        #expect(keychain.items()[CloudShareKeys.account(for: id)]?.label == "https://w.example")
    }

    @Test func shownAndLinksUseOnlyKeysAndWarningsForTheMatchingWorker() throws {
        let suite = "sukusho.seal-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sealed = CloudSealedUploads(defaults: defaults)
        let keychain = keychain()
        let worker = "https://w.example"
        let valid = worker + "/a1?t=12"
        let foreign = "https://other.example/a1"
        let reused = worker + "/b2"
        let key = CloudShareSeal.encodedKey(SymmetricKey(data: Data(repeating: 1, count: 32)))
        let id = try #require(CloudShareID(worker: worker, uploadID: "a1"))
        #expect(keychain.keys.save(key, for: id))
        sealed.insert("b2")
        keychain.set(CloudShareKeys.accountPrefix + "b2", key, "other.example", .distantPast)
        let context = CloudShareLinks.Context(worker: worker, sealed: sealed, keys: keychain.keys,
                                              unsavedKey: { _ in nil }, isEncrypted: { _ in false })
        let shown = CloudShareLinks.shown(valid + "#old", uploadID: "a1", context: context)
        #expect(shown.link == valid + "#" + key)
        #expect(!shown.missingKey)
        #expect(CloudShareLinks.shown(foreign + "#old", context: context).link == foreign)
        #expect(!CloudShareLinks.shown(reused, context: context).missingKey)
        var warnings: [Int] = []
        let links = CloudShareLinks.links([(valid, "a1", false), (foreign, "a1", true),
                                           (reused, nil, false), (worker + "/c3", "c3", true)],
                                          context: context, warnMissingKeys: { warnings.append($0) })
        #expect(links == [valid + "#" + key, foreign, reused, worker + "/c3"])
        #expect(warnings == [2])

        let legacyID = try #require(CloudShareID(worker: worker, uploadID: "legacy"))
        sealed.insert(legacyID.uploadID)
        keychain.set(CloudShareKeys.accountPrefix + legacyID.uploadID, key, "w.example", .distantPast)
        #expect(CloudShareLinks.shown(worker + "/legacy", context: context).link == worker + "/legacy#" + key)
        #expect(!sealed.contains(legacyID.uploadID))
        #expect(sealed.contains(CloudShareKeys.account(for: legacyID)))
    }

    @Test func completeListPrunesOnlyTheMatchingLegacyKeysAndMarkers() throws {
        let suite = "sukusho.seal-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sealed = CloudSealedUploads(defaults: defaults)
        let keychain = keychain()
        let key = CloudShareSeal.encodedKey(SymmetricKey(data: Data(repeating: 1, count: 32)))
        let worker = "https://w.example"
        let listedSince = Date(timeIntervalSince1970: 1_793_000_000)
        let latest = listedSince.addingTimeInterval(-59)
        let prefix = CloudShareKeys.accountPrefix
        keychain.set(prefix + "gone", key, "w.example", .distantPast)
        keychain.set(prefix + "otherPort", key, "w.example:8443", .distantPast)
        keychain.set(prefix + "unlabelled", key, "", .distantPast)
        keychain.set(prefix + "kept", key, "w.example", .distantPast)
        keychain.set(prefix + "recent", key, "w.example", latest)
        let overlapping = CloudShareKeys.originPrefix(worker) + "otherPort"
        keychain.set(overlapping, key, worker, .distantPast)
        [overlapping, "gone", "otherPort", "unlabelled", "kept", "recent"].forEach(sealed.insert)

        CloudShareLinks.prune(keeping: ["kept"], worker: worker, listedSince: listedSince,
                              keys: keychain.keys, sealed: sealed)
        #expect(keychain.items()[prefix + "gone"] == nil)
        #expect(!sealed.contains("gone"))
        #expect(keychain.items()[overlapping] == nil)
        #expect(!sealed.contains(overlapping))
        for id in ["otherPort", "unlabelled", "kept", "recent"] {
            #expect(sealed.contains(id))
            #expect(keychain.items()[prefix + id]?.value == key)
        }
    }

    @Test func staleKeysGoOnlyAfterAFullListOfTheirOwnWorker() throws {
        let keychain = keychain()
        let key = try CloudShareSeal.seal(Data(), filename: "a", contentType: "").key
        // A list asked for mid-second; the file keychain stores creation times in whole seconds.
        let listedSince = Date(timeIntervalSince1970: 1_793_000_000.4)
        let earlier = listedSince.addingTimeInterval(-120)
        let origin = "https://w.example"
        let prefix = CloudShareKeys.originPrefix(origin)
        let alternate = CloudShareKeys.originPrefix(origin + ":8443") + "gone"
        keychain.set(prefix + "kept", key, origin, earlier)
        keychain.set(prefix + "gone", key, origin, earlier)
        keychain.set(prefix + "new", key, origin, listedSince.addingTimeInterval(1))
        // Saved in the list's own second, while the upload it belongs to wasn't in the list yet.
        keychain.set(prefix + "sameSecond", key, origin, Date(timeIntervalSince1970: 1_793_000_000))
        keychain.set(prefix + "withinMargin", key, origin, listedSince.addingTimeInterval(-59))
        keychain.set(alternate, key, origin + ":8443", earlier)
        keychain.set("cloud_share_key_legacy", key, "w.example", earlier)
        keychain.set("cloud_upload_token", "token", "", earlier)
        #expect(keychain.keys.prune(origin: origin, keeping: ["kept", "legacy"], listedSince: listedSince) == [prefix + "gone"])
        #expect(Set(keychain.items().keys) == [prefix + "kept", prefix + "new", prefix + "sameSecond",
                                               prefix + "withinMargin", alternate, "cloud_share_key_legacy", "cloud_upload_token"])
        #expect(CloudShareKeys.host(of: "https://Share.Example:8443/0123456789abcdef#k") == "share.example:8443")
        #expect(CloudShareKeys.host(of: "https://share.example/0123456789abcdef") == "share.example")
    }

    @Test(arguments: ["w.example", "w.example:443"])
    func legacyKeysMigrateOnlyForAMatchingConfiguredOrigin(label: String) throws {
        var refusing = true
        let keychain = keychain(refusing: { refusing })
        let key = CloudShareSeal.encodedKey(SymmetricKey(data: Data(repeating: 1, count: 32)))
        let legacy = CloudShareKeys.accountPrefix + "a1"
        let worker = "https://w.example"
        let id = try #require(CloudShareID(worker: worker, uploadID: "a1"))
        let otherPort = try #require(CloudShareID(worker: worker + ":8443", uploadID: "a1"))
        keychain.set(legacy, key, "", .distantPast)
        #expect(keychain.keys.key(for: id) == nil)
        #expect(keychain.items()[legacy]?.value == key)
        keychain.set(legacy, key, label, .distantPast)
        #expect(keychain.keys.key(for: otherPort) == nil)
        #expect(keychain.keys.key(for: id) == key)
        #expect(keychain.items()[legacy]?.value == key)
        refusing = false
        #expect(keychain.keys.key(for: id) == key)
        #expect(keychain.items()[legacy] == nil)
        #expect(keychain.items()[CloudShareKeys.account(for: id)]?.value == key)
        #expect(keychain.keys.key(for: otherPort) == nil)
    }

    @Test func thisMacRemembersWhatItSealed() throws {
        let suite = "sukusho.seal-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sealed = CloudSealedUploads(defaults: defaults)
        #expect(!sealed.contains("a1"))
        sealed.insert("a1")
        sealed.insert("b2")
        #expect(CloudSealedUploads(defaults: defaults).contains("a1"))
        sealed.remove(["a1"])
        #expect(!sealed.contains("a1") && sealed.contains("b2"))
    }
}
