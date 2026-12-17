import CryptoKit
import Foundation
import Testing

/// A stand-in Worker: answers each request from the test's route and records it.
nonisolated private final class LinksURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Route = @Sendable (URLRequest) -> (Int, String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var route: Route = { _ in (500, "") }
    nonisolated(unsafe) private static var recorded: [String] = []

    static func configure(_ route: @escaping Route) {
        lock.withLock { self.route = route; recorded = [] }
    }
    /// "METHOD path?query" of each request, in order.
    static var calls: [String] { lock.withLock { recorded } }
    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LinksURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock {
            let url = request.url!
            Self.recorded.append((request.httpMethod ?? "") + " " + url.path + (url.query.map { "?" + $0 } ?? ""))
            return Self.route(request)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct CloudLinksTests {
    static let worker = "https://share.example.com"

    // MARK: Bug 9

    /// An upload the Worker no longer has (expired, or deleted from the other Mac) was already deleted.
    @Test func aDeleteTheWorkerAnswersNotFoundCountsAsDeleted() async throws {
        LinksURLProtocol.configure { _ in (404, #"{"error":"Upload not found"}"#) }
        let gone = try await CloudUploadList.delete(uploadID: "gone1", workerBase: Self.worker, token: "t", session: LinksURLProtocol.session)
        #expect(!gone, "the Worker didn't have it")
        #expect(LinksURLProtocol.calls == ["DELETE /api/upload/gone1"])

        LinksURLProtocol.configure { _ in (200, #"{"deleted":true}"#) }
        let live = try await CloudUploadList.delete(uploadID: "live1", workerBase: Self.worker, token: "t", session: LinksURLProtocol.session)
        #expect(live, "the Worker had it, and deleted it")
    }

    /// A 404 that isn't the Worker saying it has no such upload, such as a route a Worker address doesn't serve,
    /// confirms nothing, so the link stays.
    @Test func aNotFoundThatIsntTheWorkersConfirmsNothing() async {
        for body in ["Not Found", #"{"error":"Not found"}"#, ""] {
            LinksURLProtocol.configure { _ in (404, body) }
            await #expect(throws: CloudUploadError.self, "404 \(body)") {
                try await CloudUploadList.delete(uploadID: "shot1", workerBase: Self.worker, token: "t", session: LinksURLProtocol.session)
            }
        }
    }

    /// A Worker address saved with its scheme's own port is the same Worker as the links it hands out, which leave
    /// that port out; another port is another Worker.
    @Test func aWorkerSavedWithItsDefaultPortOwnsItsLinks() {
        #expect(CloudUploadList.replacementID(of: "https://share.example.com/shot1", workerBase: "https://share.example.com:443") == "shot1")
        #expect(CloudUploadList.replacementID(of: "https://share.example.com:443/shot1", workerBase: "https://share.example.com") == "shot1")
        #expect(CloudUploadList.replacementID(of: "http://localhost/shot1", workerBase: "http://localhost:80") == "shot1")
        #expect(CloudUploadList.replacementID(of: "https://share.example.com/shot1", workerBase: "https://share.example.com:8443") == nil)
        #expect(CloudUploadList.goneLinks(["https://share.example.com/shot1"], listed: [], workerBase: "https://share.example.com:443")
                == ["https://share.example.com/shot1"])
    }

    // MARK: Bug 10

    /// A screenshot's link and a clip's link whose uploads the complete list no longer has go; live ones, links on
    /// another Worker and links added while the list was in flight stay.
    @Test func aCompleteListDropsTheLinksItNoLongerHas() async throws {
        let captureGone = Self.worker + "/shot1", captureLive = Self.worker + "/shot2"
        let clipGone = Self.worker + "/clip1", clipLive = Self.worker + "/clip2"
        let otherWorker = "https://old.example.com/shot3"
        let listed: Set<String> = ["shot2", "clip2", "new1"]

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CloudLinksTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ClipboardHistoryStore(directory: directory, deviceID: "test-mac")
        let gone = try await store.addSnippet(title: "gone", text: "a")
        let live = try await store.addSnippet(title: "live", text: "b")
        try await store.setCloudLink(clipGone, entry: gone, position: 0)
        try await store.setCloudLink(clipLive, entry: live, position: 0)

        let held = try await store.cloudLinkURLs().union([captureGone, captureLive, otherWorker])
        // An upload that finishes while the list is in flight: its link isn't held, and isn't in the list either.
        try await store.setCloudLink(Self.worker + "/late1", entry: live, position: 1)

        let dropped = CloudUploadList.goneLinks(held, listed: listed, workerBase: Self.worker)
        #expect(dropped == [captureGone, clipGone])
        for link in dropped { try await store.removeCloudLink(link) }
        let links = try await store.entries().reduce(into: [String: [String]]()) { $0[$1.id] = $1.cloudLinks }
        #expect(links[gone] == [])
        #expect(links[live] == [clipLive, Self.worker + "/late1"])
    }

    /// The refresh prunes only after `list` returns: a page that fails, or a Worker that can't list (History's
    /// links stand in), throws first, so nothing is judged gone.
    @Test func aPartialListPrunesNothing() async throws {
        let page = { (ids: [String], next: Int?) in
            let uploads = ids.map {
                #"{"id":"\#($0)","url":"\#(Self.worker)/\#($0)","filename":"a.png","mediaType":"image","createdAt":"2026-12-01T10:00:00Z"}"#
            }
            return #"{"uploads":[\#(uploads.joined(separator: ","))],"next":\#(next.map(String.init) ?? "null")}"#
        }
        LinksURLProtocol.configure { request in
            request.url?.query?.contains("offset=0") == true ? (200, page(["shot2"], 1)) : (500, #"{"error":"busy"}"#)
        }
        await #expect(throws: (any Error).self) {
            try await CloudUploadList.list(workerBase: Self.worker, token: "t", received: false, session: LinksURLProtocol.session)
        }
        #expect(LinksURLProtocol.calls.count == 2)

        LinksURLProtocol.configure { _ in (404, "Not found") }
        await #expect(throws: CloudUploadError.self) {
            try await CloudUploadList.list(workerBase: Self.worker, token: "t", received: false, session: LinksURLProtocol.session)
        }

        LinksURLProtocol.configure { _ in (200, page(["shot2"], nil)) }
        let complete = try await CloudUploadList.list(workerBase: Self.worker, token: "t", received: false,
                                                      session: LinksURLProtocol.session)
        #expect(complete.map(\.id) == ["shot2"])
    }

    // MARK: Bug 17

    /// The Uploads inspector's Link row shows what Copy Link copies: a sealed link with its key, and without one
    /// when this Mac doesn't have it, saying so.
    @Test func theUploadsInspectorShowsTheLinkCopyLinkCopies() throws {
        let suite = "sukusho.cloud-links-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var items: [String: String] = [:]
        let keys = CloudShareKeys(read: { items[$0] }, write: { items[$0] = $1; _ = $2; return true },
                                  delete: { items[$0] = nil }, list: { [] })
        let context = CloudShareLinks.Context(worker: Self.worker, sealed: CloudSealedUploads(defaults: defaults), keys: keys,
                                              unsavedKey: { _ in nil }, isEncrypted: { _ in false })
        let key = CloudShareSeal.encodedKey(SymmetricKey(data: Data(repeating: 3, count: 32)))
        #expect(keys.save(key, for: try #require(CloudShareID(worker: Self.worker, uploadID: "sealed1"))))
        func upload(_ id: String, encrypted: Bool) throws -> CloudUpload {
            try CloudUploadList.decodeUpload(Data(#"""
                {"id":"\#(id)","url":"\#(Self.worker)/\#(id)","filename":"a.png","mediaType":"image",
                 "createdAt":"2026-12-01T10:00:00Z","encrypted":\#(encrypted)}
                """#.utf8))
        }
        for (upload, missing) in [(try upload("sealed1", encrypted: true), false), (try upload("sealed2", encrypted: true), true),
                                  (try upload("plain1", encrypted: false), false)] {
            var warned = 0
            let copied = CloudShareLinks.links([CloudShareLinks.item(upload)], context: context) { warned += $0 }
            let shown = CloudShareLinks.shown(upload, context: context)
            #expect(shown.link == copied.first)
            #expect(shown.missingKey == missing && warned == (missing ? 1 : 0))
        }
        #expect(CloudShareLinks.shown(try upload("sealed1", encrypted: true), context: context).link
                    == Self.worker + "/sealed1#" + key)
    }

    /// A sealed capture shared before Settings named another Worker address: its link goes out without the key, as a
    /// link to any other address does, and the alert that says to check Settings is shown. It used to go out as if it
    /// needed no key.
    @Test func aSealedLinkToAnotherWorkerAddressIsReportedAsMissingItsKey() throws {
        let suite = "sukusho.cloud-links-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var items: [String: String] = [:]
        let keys = CloudShareKeys(read: { items[$0] }, write: { items[$0] = $1; _ = $2; return true },
                                  delete: { items[$0] = nil }, list: { [] })
        let sealed = CloudSealedUploads(defaults: defaults)
        let context = CloudShareLinks.Context(worker: Self.worker, sealed: sealed, keys: keys,
                                              unsavedKey: { _ in nil }, isEncrypted: { _ in false })
        let before = "https://before.example.com"
        let old = try #require(CloudShareID(worker: before, uploadID: "sealedold"))
        let key = CloudShareSeal.encodedKey(SymmetricKey(data: Data(repeating: 5, count: 32)))
        sealed.insert(CloudShareKeys.account(for: old))
        #expect(keys.save(key, for: old))

        var warned = 0
        let copied = CloudShareLinks.links([(before + "/sealedold", nil, false)], context: context) { warned += $0 }
        #expect(copied == [before + "/sealedold"], "the key stays with the address Settings names")
        #expect(warned == 1)
        // A link that was never sealed, at that same address, needs no key and no alert.
        let plain = CloudShareLinks.links([(before + "/plainold", nil, false)], context: context) { warned += $0 }
        #expect(plain == [before + "/plainold"] && warned == 1)
    }

    // MARK: Copy Screenshot’s Link

    private func clip(library: String?, links: [String] = []) -> ClipboardEntry {
        var entry = ClipboardEntry(id: UUID().uuidString, kind: .image, text: nil, title: nil, imageURL: nil, libraryPath: library,
                                   byteSize: 0, pixelWidth: 1440, pixelHeight: 900, sourceBundleID: nil, isRemote: false,
                                   firstCopiedAt: .now, lastCopiedAt: .now, timesCopied: 1, pinnedAt: nil)
        entry.cloudLinks = links
        return entry
    }

    /// A clip of a shared screenshot offers the screenshot's link as the screenshot has it now; a clip of an unshared
    /// one, or of none, offers nothing, and a link Copy Link already has isn't offered twice.
    @Test func aClipOfASharedScreenshotOffersTheScreenshotsLink() {
        let link = Self.worker + "/shot1"
        let shared = LinkedCapture(id: "a", path: "/History/shared.png", savedAt: nil, cloudURL: link)
        let unshared = LinkedCapture(id: "b", path: "/History/unshared.png", savedAt: nil)
        let loaded = [clip(library: shared.path), clip(library: shared.path, links: [Self.worker + "/own1"]),
                      clip(library: unshared.path), clip(library: nil)]
        var clips = ClipboardList.linked(loaded, to: [shared, unshared])
        #expect(ClipboardList.screenshotLinks([clips[0]]) == [link])
        #expect(ClipboardList.screenshotLinks([clips[1]]) == [link], "a clip shared on its own still offers its screenshot's")
        #expect(ClipboardList.screenshotLinks([clips[2]]).isEmpty && ClipboardList.screenshotLinks([clips[3]]).isEmpty)
        #expect(ClipboardList.screenshotLinks(clips) == [link], "two copies of one screenshot offer its link once")
        #expect(ClipboardList.screenshotLinks([clips[0]], offered: [link]).isEmpty)

        // Read live: the screenshot shared again, or no longer, changes what its clips offer.
        let reshared = LinkedCapture(id: "a", path: shared.path, savedAt: nil, cloudURL: Self.worker + "/shot2")
        clips = ClipboardList.linked(loaded, to: [reshared, unshared])
        #expect(ClipboardList.screenshotLinks([clips[0]]) == [Self.worker + "/shot2"])
        clips = ClipboardList.linked(loaded, to: [LinkedCapture(id: "a", path: shared.path, savedAt: nil), unshared])
        #expect(ClipboardList.screenshotLinks([clips[0]]).isEmpty)
    }

    @Test func aDeleteTheWorkerRefusesStillFails() async {
        for status in [401, 500] {
            LinksURLProtocol.configure { _ in (status, #"{"error":"no"}"#) }
            await #expect(throws: CloudUploadError.self) {
                try await CloudUploadList.delete(uploadID: "x1", workerBase: Self.worker, token: "t", session: LinksURLProtocol.session)
            }
        }
    }
}
