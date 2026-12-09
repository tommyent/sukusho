import Foundation

/// One upload on the Worker, as GET /api/uploads lists it. Uploads listed
/// from History instead, for a Worker without that route, have no size,
/// views or remote thumbnail, and no share settings.
nonisolated struct CloudUpload: Identifiable, Hashable, Sendable, Decodable {
    let id: String
    let url: String
    let title: String?
    let filename: String
    let mediaType: String
    let size: Int?
    let duration: Double?
    let createdAt: Date
    let views: Int?
    let thumbnailUrl: String?
    var mediaKey: String? = nil
    /// Nil: the link never expires.
    var expiresAt: Date? = nil
    var allowAnonymousComments: Bool? = nil
    var socialEnabled: Bool? = nil
    var hasPassword: Bool? = nil
    /// Nil from a Worker that doesn't count comments.
    var commentCount: Int? = nil
    /// Nil from a Worker that doesn't count likes.
    var likeCount: Int? = nil
    /// The Worker lists `expiresAt` (null included), so it can also change
    /// the expiry and anonymous comments. Older Workers leave it out.
    var supportsShareSettings = false
    /// The file request a client sent this through; nil for the owner's own
    /// uploads and from Workers before file requests.
    var requestId: String? = nil
    /// Sealed with CryptoKit: the link opens it only with the key this app adds after `#`.
    var encrypted: Bool? = nil
    /// The gallery this image belongs to; nil from Workers before galleries.
    var galleryId: String? = nil
    /// A gallery's images, in order; nil for every upload that isn't a gallery.
    var galleryItemIDs: [String]? = nil

    var isVideo: Bool { mediaType == "video" }
    /// Several images behind one link (CloudGallery), listed beside the uploads.
    var isGallery: Bool { galleryItemIDs != nil }
    /// Shared from the Library's Files page rather than captured.
    var isFile: Bool { mediaType == "file" }
    /// Sent by a client: private, so it has no share link and downloads only with the token.
    var isReceived: Bool { requestId != nil }
    var name: String {
        guard let title, !title.isEmpty else { return filename }
        return title
    }
    var kindTitle: String { isGallery ? "Gallery" : isReceived ? "Received file" : isFile ? "File" : isVideo ? "Recording" : "Screenshot" }
}

extension CloudUpload {
    private nonisolated enum CodingKeys: String, CodingKey {
        case id, url, title, filename, mediaType, size, duration, createdAt, views, thumbnailUrl
        case mediaKey, expiresAt, allowAnonymousComments, socialEnabled, hasPassword, commentCount, likeCount, requestId, encrypted
        case galleryId
    }

    /// Without format characters, which can reorder or hide what a name shows (a U+202E in
    /// "invoice?fdp.exe" makes it read "invoiceexe.pdf"). The joiners that emoji and some
    /// scripts need stay. Workers before the name check stripped them may still send some.
    nonisolated static func shown(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter {
            $0.properties.generalCategory != .format || $0.value == 0x200C || $0.value == 0x200D
        })
        return String(scalars)
    }

    nonisolated init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            url: try c.decode(String.self, forKey: .url),
            title: try c.decodeIfPresent(String.self, forKey: .title).map(Self.shown),
            filename: Self.shown(try c.decode(String.self, forKey: .filename)),
            mediaType: try c.decode(String.self, forKey: .mediaType),
            size: try c.decodeIfPresent(Int.self, forKey: .size),
            duration: try c.decodeIfPresent(Double.self, forKey: .duration),
            createdAt: try c.decode(Date.self, forKey: .createdAt),
            views: try c.decodeIfPresent(Int.self, forKey: .views),
            thumbnailUrl: try c.decodeIfPresent(String.self, forKey: .thumbnailUrl),
            mediaKey: try c.decodeIfPresent(String.self, forKey: .mediaKey),
            expiresAt: try c.decodeIfPresent(Date.self, forKey: .expiresAt),
            allowAnonymousComments: try c.decodeIfPresent(Bool.self, forKey: .allowAnonymousComments),
            socialEnabled: try c.decodeIfPresent(Bool.self, forKey: .socialEnabled),
            hasPassword: try c.decodeIfPresent(Bool.self, forKey: .hasPassword),
            commentCount: try c.decodeIfPresent(Int.self, forKey: .commentCount),
            likeCount: try c.decodeIfPresent(Int.self, forKey: .likeCount),
            supportsShareSettings: c.contains(.expiresAt),
            requestId: try c.decodeIfPresent(String.self, forKey: .requestId),
            encrypted: try c.decodeIfPresent(Bool.self, forKey: .encrypted),
            galleryId: try c.decodeIfPresent(String.self, forKey: .galleryId)
        )
    }
}

/// How long a new share link lasts. Expired links stop working, and the
/// Worker deletes them daily.
nonisolated enum CloudExpiry: Int, CaseIterable, Identifiable, Sendable {
    case never = 0, day = 1, week = 7, month = 30

    var id: Int { rawValue }
    var title: String { self == .never ? "Never" : rawValue == 1 ? "1 day" : "\(rawValue) days" }

    /// When a link made at `now` stops working; nil for never.
    func date(from now: Date = .now) -> Date? {
        self == .never ? nil : now.addingTimeInterval(Double(rawValue) * 86_400)
    }
}

/// The request and response of GET /api/uploads, apart from the app so the
/// request can be checked without a real token or Worker.
nonisolated enum CloudUploadList {
    struct Page: Decodable {
        let uploads: [CloudUpload]
        let next: Int?
    }

    static let pageSize = 500

    /// `workerBase` is the normalized Worker origin, such as
    /// "https://screendrop-worker.example.workers.dev". `received` lists only
    /// the files clients sent through file requests.
    static func request(workerBase: String, token: String, offset: Int, received: Bool = false) -> URLRequest? {
        var components = URLComponents(string: workerBase + "/api/uploads")
        components?.queryItems = [
            URLQueryItem(name: "limit", value: String(pageSize)),
            URLQueryItem(name: "offset", value: String(offset)),
        ] + (received ? [URLQueryItem(name: "received", value: "1")] : [])
        guard let url = components?.url, url.host != nil else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func decode(_ data: Data) throws -> Page {
        try decoder.decode(Page.self, from: data)
    }

    static func list(workerBase: String, token: String, received: Bool, session: URLSession = .shared) async throws -> [CloudUpload] {
        let uploads = try await offsetList(session: session, unavailable: .listUnavailable) { offset in
            request(workerBase: workerBase, token: token, offset: offset, received: received)
        } decode: { data in
            let page = try decode(data)
            return (page.uploads, page.next)
        }
        return deduplicated(uploads)
    }

    static func offsetList<Item>(session: URLSession = .shared, unavailable: CloudUploadError? = nil,
                                 request: (Int) -> URLRequest?,
                                 decode: (Data) throws -> (items: [Item], next: Int?)) async throws -> [Item] {
        var items: [Item] = []
        var offset: Int? = 0
        var budget = CloudTransport.Pages()
        while let current = offset {
            try budget.start()
            guard let request = request(current) else { throw CloudUploadError.invalidURL }
            let (data, response) = try await CloudTransport.data(for: request, session: session)
            if (response as? HTTPURLResponse)?.statusCode == 404, let unavailable { throw unavailable }
            try CloudGalleryAPI.expect(200, data, response)
            let page = try decode(data)
            try budget.append(items: page.items.count, bytes: data.count, pageSize: pageSize)
            items += page.items
            // A stale or repeated offset ends the list.
            offset = page.next.flatMap { $0 > current ? $0 : nil }
        }
        return items
    }

    /// Offset pages can repeat an upload when a new one arrives between requests.
    static func deduplicated(_ uploads: [CloudUpload]) -> [CloudUpload] {
        var seen: Set<String> = []
        return uploads.filter { seen.insert($0.id).inserted }
    }

    /// One upload, as PATCH /api/upload/:id answers.
    static func decodeUpload(_ data: Data) throws -> CloudUpload {
        try decoder.decode(CloudUpload.self, from: data)
    }

    static func decodeUpdatedUpload(_ data: Data, id: String, password: String??) throws -> CloudUpload? {
        let upload = try? decodeUpload(data)
        let matched = upload?.id == id ? upload : nil
        if let password, matched?.hasPassword != (password != nil) {
            throw CloudUploadError.passwordChangeUnconfirmed
        }
        return matched
    }

    static func updatedUpload(_ request: URLRequest, id: String, password: String??,
                              session: URLSession = .shared) async throws -> CloudUpload? {
        let (data, response) = try await CloudTransport.data(for: request, session: session)
        guard let http = response as? HTTPURLResponse else { throw CloudUploadError.invalidResponse }
        if password != nil, http.url != request.url { throw CloudUploadError.passwordChangeUnconfirmed }
        if http.statusCode == 404 || http.statusCode == 405 { throw CloudUploadError.shareSettingsUnavailable }
        guard http.statusCode == 200 else {
            throw CloudUploadError.serverError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return try decodeUpdatedUpload(data, id: id, password: password)
    }

    /// DELETE /api/upload/:id: the upload's files, its row, its comments, likes and views. True when the Worker had it;
    /// false when it says it has no such upload (expired, or deleted from the other Mac), which counts as deleted for a
    /// link on this Worker (bug 9). Any other answer, a bare 404 included, throws.
    @discardableResult
    static func delete(uploadID: String, workerBase: String, token: String, session: URLSession = .shared) async throws -> Bool {
        guard CloudPreviewCache.isSafeID(uploadID), let url = URL(string: "\(workerBase)/api/upload/\(uploadID)") else {
            throw CloudUploadError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await CloudTransport.data(for: request, session: session)
        guard let http = response as? HTTPURLResponse else { throw CloudUploadError.invalidResponse }
        if http.statusCode == 200 { return true }
        // Only the Worker's own answer, from the address asked, as CloudGalleryAPI.verifiedDeletion takes it: a route
        // this address doesn't serve answers 404 too.
        struct Reply: Decodable { let error: String? }
        if http.statusCode == 404, http.url == request.url,
           (try? JSONDecoder().decode(Reply.self, from: data))?.error == "Upload not found" {
            return false
        }
        throw CloudUploadError.serverError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
    }

    static func shouldApplySettingsReply(from worker: String?, currentWorker: String?, password: String??) throws -> Bool {
        guard worker != currentWorker else { return true }
        if password != nil { throw CloudUploadError.passwordChangeWorkerChanged }
        return false
    }

    /// ISO 8601 dates, with or without fractional seconds: JavaScript's
    /// `toISOString()` writes milliseconds.
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
                ?? (try? Date.ISO8601FormatStyle().parse(text)) {
                return date
            }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an ISO 8601 date: \(text)"))
        }
        return decoder
    }

    /// PUT /api/upload headers for the share settings. No expiry header
    /// means the link never expires; no password header, no password.
    static func applyShareSettings(to request: inout URLRequest, expiresAt: Date?, allowAnonymousComments: Bool,
                                   password: String? = nil) {
        if let expiresAt { request.setValue(expiresAt.formatted(.iso8601), forHTTPHeaderField: "X-Expires-At") }
        request.setValue(allowAnonymousComments ? "true" : "false", forHTTPHeaderField: "X-Allow-Anonymous-Comments")
        if let password, let encoded = encodedPassword(password) {
            request.setValue(encoded, forHTTPHeaderField: "X-Password")
        }
    }

    /// Passwords are 1 to 128 code points, taken as typed (spaces count).
    static func isValidPassword(_ password: String) -> Bool {
        !password.isEmpty && password.unicodeScalars.count <= 128
    }

    /// The password as UTF-8, percent-encoded as JavaScript's
    /// `encodeURIComponent` does, so any character fits in a header.
    static func encodedPassword(_ password: String) -> String? {
        guard isValidPassword(password) else { return nil }
        return password.addingPercentEncoding(withAllowedCharacters: CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"
        ))
    }

    static func confirmsPassword(_ data: Data) -> Bool {
        struct Reply: Decodable { let hasPassword: Bool }
        return (try? JSONDecoder().decode(Reply.self, from: data).hasPassword) == true
    }

    /// An expiry was asked for, but the upload response doesn't carry one:
    /// a Worker from before expiry ignored the header, so the link won't expire.
    static func expiryIgnored(requested: Date?, response: [String: Any]?) -> Bool {
        requested != nil && !(response?["expiresAt"] is String)
    }

    /// Bearer PATCH /api/upload/:id. `expiresAt` and `password` are left
    /// out when nil; `.some(nil)` clears them, so the link never expires
    /// or opens without a password.
    static func patchRequest(workerBase: String, token: String, id: String,
                             expiresAt: Date?? = nil, allowAnonymousComments: Bool? = nil,
                             password: String?? = nil) -> URLRequest? {
        guard CloudPreviewCache.isSafeID(id),
              let url = URL(string: workerBase + "/api/upload/" + id), url.host != nil else { return nil }
        var body: [String: Any] = [:]
        if let expiresAt { body["expiresAt"] = expiresAt.map { $0.formatted(.iso8601) } ?? NSNull() }
        if let allowAnonymousComments { body["allowAnonymousComments"] = allowAnonymousComments }
        if let password {
            if let password, !isValidPassword(password) { return nil }
            body["password"] = password ?? NSNull()
        }
        guard !body.isEmpty, let data = try? JSONSerialization.data(withJSONObject: body, options: .sortedKeys) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "PATCH"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        return request
    }

    /// A GET for one of the Worker's media routes. With `token` it carries
    /// the owner's Bearer, which password-protected uploads need, but only
    /// when `url` is on the configured Worker's own origin: a link that
    /// points anywhere else never receives the token.
    static func mediaRequest(_ url: URL, workerBase: String?, token: String?) -> URLRequest {
        var request = URLRequest(url: url)
        if let token, !token.isEmpty, let workerBase, let base = URL(string: workerBase),
           url.scheme?.lowercased() == base.scheme?.lowercased(),
           let host = url.host?.lowercased(), host == base.host?.lowercased(),
           url.port == base.port {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// The upload ID in a share link, its last path component.
    static func uploadID(of link: String?) -> String? {
        guard let link, let id = URL(string: link)?.lastPathComponent, !id.isEmpty, id != "/" else { return nil }
        return id
    }

    /// A saved link may belong to a previously configured Worker.
    static func replacementID(of link: String?, workerBase: String?) -> String? {
        // The Worker's links leave out its scheme's own port, which an address in Settings may spell out.
        func port(_ url: URL) -> Int? { url.port ?? ["https": 443, "http": 80][url.scheme?.lowercased() ?? ""] }
        guard let link, let workerBase, let url = URL(string: link), let base = URL(string: workerBase),
              url.scheme?.lowercased() == base.scheme?.lowercased(),
              url.host?.lowercased() == base.host?.lowercased(), port(url) == port(base),
              let id = uploadID(of: link), CloudPreviewCache.isSafeID(id), url.path == "/" + id else { return nil }
        return id
    }

    /// After a complete list of `workerBase`'s uploads: which of the links held before it was asked for are gone
    /// (expired, or deleted elsewhere). A link on another Worker isn't this list's to judge.
    static func goneLinks(_ held: Set<String>, listed: Set<String>, workerBase: String?) -> Set<String> {
        held.filter { link in replacementID(of: link, workerBase: workerBase).map { !listed.contains($0) } ?? false }
    }

    /// Whether the Uploads page lists this upload on the page for `files` or `received`. A gallery's
    /// images show inside their gallery, not on their own.
    static func isListed(_ upload: CloudUpload, files: Bool, received: Bool) -> Bool {
        upload.galleryId == nil && (received ? upload.isReceived : !upload.isReceived && upload.isFile == files)
    }
}

// MARK: - Errors

enum CloudUploadError: LocalizedError {
    case notConfigured
    case invalidURL
    case networkError(Error)
    case serverError(Int, String)
    case invalidResponse
    case listUnavailable
    case otherWorker
    case shareSettingsUnavailable
    case passwordUnsupported
    case passwordChangeUnconfirmed
    case passwordChangeWorkerChanged
    case passwordCleanupUnconfirmed(share: String, id: String?, name: String? = nil)
    case commentsUnavailable
    case likesUnavailable
    case invalidPassword
    case multipartUnavailable
    case encryptionUnavailable
    case encryptedTooLarge
    case encryptionUnsupported
    case encryptionUnsupportedNotRemoved
    case encryptedLinkUnverified
    case encryptedLinkRemoved
    case encryptedLinkCleanupUnconfirmed(id: String?, name: String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Cloud upload is not configured. Set your worker URL and upload token in Settings."
        case .invalidURL:
            "Invalid worker URL."
        case .networkError(let error):
            "Network error: \(error.localizedDescription)"
        case .serverError(let code, let body):
            "Server error (\(code)): \(body)"
        case .invalidResponse:
            "Invalid response from server."
        case .listUnavailable:
            "This Worker can't list uploads yet. Update it to manage every upload from the Library."
        case .otherWorker:
            "The Worker in Settings › Cloud doesn’t have this upload. Its link is on another address, so it may still be shared there: to delete it, set Settings › Cloud to the address in its link."
        case .commentsUnavailable:
            "This Worker can’t list comments yet. Update it to read your share pages’ comments in the Library."
        case .likesUnavailable:
            "This Worker can’t list likes yet. Update it to see your share pages’ likes in the Library."
        case .passwordUnsupported:
            "The Worker didn’t confirm password protection. Sukusho removed the share. Update the Worker, or share without a password."
        case .passwordChangeUnconfirmed:
            "The Worker didn’t confirm this upload’s password change. Check the share before relying on the new password settings."
        case .passwordChangeWorkerChanged:
            "The configured Worker changed during the request, so Sukusho couldn’t confirm this upload’s password change. Check the share on the original Worker before relying on the password settings."
        case .passwordCleanupUnconfirmed(let share, let id, let name):
            "The Worker didn’t confirm password protection or removal. The \(share)\(id.map { " " + $0 } ?? name.map { " “" + $0 + "”" } ?? "") may still be open. Find it on the Library’s Uploads page and delete it."
        case .invalidPassword:
            "Passwords can be 1 to 128 characters."
        case .multipartUnavailable:
            "This Worker can’t take files yet. Update the Worker to share files."
        case .encryptionUnavailable:
            CloudShareSeal.unavailableNote
        case .encryptedTooLarge:
            "End-to-end encryption is for files up to 32 MB for now, because the whole file is decrypted in the viewer’s browser. Share this one without it."
        case .encryptionUnsupported:
            "This Worker doesn’t support end-to-end encryption yet, so the upload was removed. Update the Worker, or share without encryption."
        case .encryptionUnsupportedNotRemoved:
            "This Worker doesn’t support end-to-end encryption yet, and removing the upload failed, so it may still be published as a page nobody can open. Delete it from the Library’s Cloud page, then update the Worker."
        case .encryptedLinkUnverified:
            "Sukusho couldn’t verify an HTTPS share link for this upload on the configured Worker."
        case .encryptedLinkRemoved:
            "Sukusho couldn’t verify the encrypted share link and removed the upload."
        case .encryptedLinkCleanupUnconfirmed(let id, let name):
            "Sukusho couldn’t verify the encrypted share link or confirm removal. The upload \(id ?? "“" + name + "”") may still be on the Worker. Find it on the Library’s Uploads page and delete it."
        case .shareSettingsUnavailable:
            "The Worker couldn’t change this upload. Update the Worker if it predates link expiry; otherwise the upload is no longer there."
        }
    }
}

/// What an upload sends alongside its bytes: the same headers on PUT /api/upload and POST /api/multipart.
nonisolated struct UploadMetadata: Sendable {
    let filename: String
    let contentType: String
    let mediaType: String
    let width: Int?
    let height: Int?
    let duration: Double?
    let title: String?
    let socialEnabled: Bool
    let expiresAt: Date?
    let allowAnonymousComments: Bool
    let password: String?
    /// The body is a sealed share (CloudShareSeal).
    var encrypted = false

    /// URLSession drops header bytes outside ASCII, so such names (and any `%`)
    /// go percent-encoded; the Worker decodes once. Plain ASCII names stay as
    /// they are, which older Workers still read.
    static func headerFilename(_ name: String) -> String {
        let plain = CharacterSet(charactersIn: Unicode.Scalar(0x20)...Unicode.Scalar(0x7E)).subtracting(CharacterSet(charactersIn: "%"))
        guard !name.unicodeScalars.allSatisfy(plain.contains) else { return name }
        return name.addingPercentEncoding(withAllowedCharacters: plain.subtracting(CharacterSet(charactersIn: " "))) ?? name
    }

    func apply(to request: inout URLRequest) throws {
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(Self.headerFilename(filename), forHTTPHeaderField: "X-Filename")
        request.setValue(mediaType, forHTTPHeaderField: "X-Media-Type")

        if let width { request.setValue(String(width), forHTTPHeaderField: "X-Width") }
        if let height { request.setValue(String(height), forHTTPHeaderField: "X-Height") }
        if let duration { request.setValue(String(duration), forHTTPHeaderField: "X-Duration") }
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let encoded = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? title
            request.setValue(encoded, forHTTPHeaderField: "X-Title")
        }
        request.setValue(socialEnabled ? "true" : "false", forHTTPHeaderField: "X-Social-Enabled")
        if encrypted { request.setValue("1", forHTTPHeaderField: "X-Encrypted") }
        if let password, !CloudUploadList.isValidPassword(password) { throw CloudUploadError.invalidPassword }
        CloudUploadList.applyShareSettings(to: &request, expiresAt: expiresAt, allowAnonymousComments: allowAnonymousComments,
                                           password: password)
    }
}

/// A capture keeps its History identity and recording package through the upload.
enum LibraryUploadSource<Capture> {
    case capture(Capture, url: URL)
    case file(URL)

    var url: URL {
        switch self {
        case .capture(_, let url), .file(let url): url
        }
    }

    func identity(historyID: (Capture) async throws -> UUID) async rethrows -> (id: UUID, asFile: Bool) {
        switch self {
        case .capture(let capture, _): (try await historyID(capture), false)
        case .file: (UUID(), true)
        }
    }
}

/// Clamped progress and status label for the Library status bar while a capture uploads.
nonisolated struct LibraryUploadProgress: Equatable {
    static let maxDisplayedFraction = 0.99

    let fraction: Double
    let label: String

    init(progress: Double, title: String) {
        let valid = progress.isFinite ? max(progress, 0) : 0
        self.fraction = min(valid, Self.maxDisplayedFraction)
        self.label = valid >= 1 ? "Finishing upload…" : title
    }
}
