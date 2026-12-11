//
//  CloudUploader.swift
//  Screendrop
//
//  Uploads screenshots to R2 via the Screendrop Cloud worker.
//
//  Flow:
//  1. PUT /api/upload with the raw file body + metadata headers
//  2. Worker streams the body directly to R2 via binding (no buffering)
//  3. Worker creates the D1 metadata row, returns the shareable short URL
//
//  The user only needs a worker URL and upload token - no S3 credentials.
//

import AppKit
import AVFoundation
@preconcurrency import CoreMedia
import ImageIO
import UniformTypeIdentifiers

@MainActor
@Observable
final class CloudUploader: NSObject {
    static let shared = CloudUploader()

    /// Upload progress keyed by preview item ID.
    private(set) var uploadProgress: [UUID: Double] = [:]

    /// Set of item IDs currently uploading.
    private(set) var uploadingItems: Set<UUID> = []

    /// Completed upload URLs keyed by preview item ID.
    private(set) var uploadedURLs: [UUID: String] = [:]

    /// Set of item IDs whose upload failed (cleared after shake animation).
    private(set) var failedItemIDs: Set<UUID> = []

    /// One cancellable operation covers preparation and transport. Its ID
    /// keeps a cancelled completion from clearing a newer retry's state.
    private var activeTasks: [UUID: (id: UUID, task: Task<(CloudUploadResult, URL, Data?, Data?, [RecordingRedaction]?, CloudShareText.Payload?), any Error>)] = [:]

    private override init() {
        super.init()
    }

    var isConfigured: Bool {
        CloudCredentialStore.shared.isConfigured
    }

    func upload(
        itemID: UUID,
        fileURL: URL,
        title: String? = nil,
        titleIsSuggested: Bool = false,
        socialEnabled: Bool = true,
        expiresAt: Date? = nil,
        allowAnonymousComments: Bool? = nil,
        password: String? = nil,
        replacingUploadID: String? = nil,
        chapterData: Data? = nil,
        asFile: Bool = false,
        encrypt: Bool = false
    ) async throws -> CloudUploadResult {
        let allowAnonymousComments = allowAnonymousComments ?? CloudUploadPreferences.lastAnonymousComments
        try Task.checkCancellation()
        guard isConfigured else {
            throw CloudUploadError.notConfigured
        }
        let creds = CloudCredentialStore.shared.snapshot()
        if let replacingUploadID, !CloudPreviewCache.isSafeID(replacingUploadID) { throw CloudUploadError.invalidURL }
        let createdAt = Self.videoShareDate(itemID: itemID, fileURL: fileURL)
        var replacementSnapshot: URL?
        defer {
            if let replacementSnapshot { try? FileManager.default.removeItem(at: replacementSnapshot) }
        }

        // The Dock mirrors the whole span - the deliverable render (when
        // one is needed) plus the upload itself.
        let dockProgressID = DockExportProgressCoordinator.shared.start()
        let operationID = UUID()
        activeTasks[itemID]?.task.cancel()
        uploadingItems.insert(itemID)
        uploadProgress[itemID] = 0
        failedItemIDs.remove(itemID)

        let uploadTask = Task { [weak self] () throws -> (CloudUploadResult, URL, Data?, Data?, [RecordingRedaction]?, CloudShareText.Payload?) in
            guard let self else { throw CancellationError() }
            try Task.checkCancellation()

            // The task is registered before this render can suspend.
            var fileURL = fileURL
            let sessionDirectory = fileURL.deletingLastPathComponent()
            let recording = RecordingSession.isSessionDirectory(sessionDirectory) ? RecordingSession(directoryURL: sessionDirectory) : nil
            if let recording {
                fileURL = try await RecordingSessionRenderer.ensureDeliverable(for: recording)
            }
            // Settings › Optimize › Optimize before sharing to Cloud: a screenshot goes up as a smaller file with
            // the same pixels, and the capture on disk is not touched. Inside this task, which is registered
            // before it can suspend, so stopping the upload also stops the optimizer.
            let optimized = asFile || replacingUploadID != nil ? nil : await CaptureOptimizer.forCloud(fileURL)
            defer { optimized?.discard() }
            if let optimized { fileURL = optimized.url }
            try Task.checkCancellation()

            let fileName = VideoFileActions.handOutFileName(for: fileURL)
            let mimeType = self.mimeTypeForFile(fileURL)
            let isVideo = mimeType.hasPrefix("video/")
            let recordingDocument = recording.flatMap { CloudSidecarUploader.recordingDocument(for: $0, uploadedFileURL: fileURL) }
            let omitsNarration = recordingDocument?.omitsNarration == true
            let shareTitle = CloudSidecarUploader.resolvedTitle(title, isSuggested: titleIsSuggested,
                                                               omittingNarration: omitsNarration, createdAt: createdAt)
            let transcriptData = isVideo && recording != nil
                ? CloudSidecarUploader.transcriptData(sessionDirectory: sessionDirectory, uploadedFileURL: fileURL)
                : nil
            let frozenChapters = isVideo && recording != nil
                ? CloudSidecarUploader.chapterData(sessionDirectory: sessionDirectory, uploadedFileURL: fileURL)
                    ?? (omitsNarration ? nil : chapterData)
                : chapterData
            let redactions = RecordingSession.isSessionDirectory(sessionDirectory)
                ? RecordingSession(directoryURL: sessionDirectory).loadRenderStamp()?.redactions : nil
            let shareText = isVideo && !encrypt && recording != nil
                ? CloudSidecarUploader.shareText(sessionDirectory: sessionDirectory, uploadedFileURL: fileURL) : nil
            if replacingUploadID != nil {
                // Studio may invalidate final.mov while transport or sidecars suspend.
                let snapshot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("shared-\(UUID().uuidString).\(fileURL.pathExtension)")
                try FileManager.default.copyItem(at: fileURL, to: snapshot)
                replacementSnapshot = snapshot
                fileURL = snapshot
            }
            let dimensions: (width: Int, height: Int)?
            let duration: Double?

            if isVideo {
                let videoMeta = await self.videoDimensions(at: fileURL)
                dimensions = videoMeta.dimensions
                duration = videoMeta.duration
            } else {
                dimensions = self.imageDimensions(at: fileURL)
                duration = nil
            }

            let metadata = UploadMetadata(
                filename: fileName,
                contentType: mimeType,
                mediaType: asFile ? "file" : isVideo ? "video" : "image",
                width: dimensions?.width,
                height: dimensions?.height,
                duration: duration,
                title: shareTitle,
                socialEnabled: socialEnabled,
                expiresAt: expiresAt,
                allowAnonymousComments: allowAnonymousComments,
                password: password
            )
            let progress: @Sendable (Double) -> Void = { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard self?.activeTasks[itemID]?.id == operationID else { return }
                    self?.uploadProgress[itemID] = fraction
                    DockExportProgressCoordinator.shared.update(
                        dockProgressID,
                        progress: fraction
                    )
                }
            }
            if encrypt {
                // Recordings stay plaintext: their poster, storyboard and seeking need the clear file.
                guard replacingUploadID == nil, asFile || !isVideo else { throw CloudUploadError.encryptionUnavailable }
                var result = try await CloudSealedUpload.sealedUpload(
                    fileURL: fileURL, metadata: metadata, worker: Self.normalizeWorkerURL(creds.workerURL),
                    token: creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines)
                ) { data, metadata in
                    try await Self.streamUpload(data: data, metadata: metadata, replacingUploadID: nil,
                                                creds: creds, progress: progress)
                }
                result.omitsNarration = omitsNarration
                result.sharedTitle = shareTitle
                return (result, fileURL, nil, nil, nil, nil)
            }
            // Past Cloudflare's 100 MB request cap a body goes up in parts. Files
            // always do, so an older Worker refuses them instead of mislabelling them.
            let size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            var result: CloudUploadResult
            if replacingUploadID == nil, asFile || size >= Self.multipartThreshold {
                do {
                    result = try await Self.multipartUpload(fileURL: fileURL, size: size, metadata: metadata,
                                                            creds: creds, progress: progress)
                } catch CloudUploadError.multipartUnavailable where !asFile {
                    result = try await Self.streamUpload(data: Data(contentsOf: fileURL, options: .mappedIfSafe),
                        metadata: metadata, replacingUploadID: nil, creds: creds, progress: progress)
                }
            } else {
                result = try await Self.streamUpload(data: Data(contentsOf: fileURL, options: .mappedIfSafe),
                    metadata: metadata, replacingUploadID: replacingUploadID, creds: creds, progress: progress)
            }

            result.omitsNarration = omitsNarration
            result.sharedTitle = shareTitle
            return (result, fileURL, transcriptData, frozenChapters, redactions, shareText)
        }

        activeTasks[itemID] = (operationID, uploadTask)
        defer {
            DockExportProgressCoordinator.shared.finish(dockProgressID)
            if activeTasks[itemID]?.id == operationID {
                activeTasks.removeValue(forKey: itemID)
                uploadingItems.remove(itemID)
                uploadProgress.removeValue(forKey: itemID)
            }
        }

        do {
            let (result, uploadedFileURL, transcriptData, frozenChapters, redactions, shareText) = try await withTaskCancellationHandler {
                try await uploadTask.value
            } onCancel: {
                uploadTask.cancel()
            }
            guard !Task.isCancelled, !uploadTask.isCancelled,
                  activeTasks[itemID]?.id == operationID else {
                // A response in hand means the server accepted the upload.
                // Cleanup must outlive this cancelled task and use its worker.
                if replacingUploadID == nil {
                    Task.detached(priority: .utility) {
                        try? await Self.performDelete(uploadID: result.id, creds: creds)
                    }
                }
                throw CancellationError()
            }
            if replacingUploadID != nil {
                guard let mediaKey = result.mediaKey, result.id == replacingUploadID else { throw CloudUploadError.invalidResponse }
                CloudPreviewCache.shared.remove(result.id)
                CloudThumbnails.remove(uploadID: result.id)
                try await CloudSidecarUploader.uploadVideoSidecars(uploadID: result.id, uploadedFileURL: uploadedFileURL,
                    transcriptData: transcriptData, chapterData: frozenChapters, createdAt: createdAt, customTitle: result.sharedTitle,
                    mediaKey: mediaKey, replacingVideo: true, omitsNarration: result.omitsNarration, shareText: shareText, creds: creds)
                try Task.checkCancellation()
                guard activeTasks[itemID]?.id == operationID else { throw CancellationError() }
            }
            if let seal = result.seal { CloudShareLinks.keep(seal.key, for: seal.target) }
            uploadedURLs[itemID] = result.url
            if result.expiryIgnored { showExpiryIgnoredNotice() }
            if replacingUploadID == nil, !asFile, mimeTypeForFile(uploadedFileURL).hasPrefix("video/") {
                scheduleSidecarUpload(uploadID: result.id, fileURL: uploadedFileURL, createdAt: createdAt,
                                      transcriptData: transcriptData, chapterData: frozenChapters,
                                      shareText: shareText, sealed: result.seal != nil, title: result.sharedTitle, mediaKey: result.mediaKey, creds: creds)
            }
            ScreenshotHistoryStore.shared.recordCloudUpload(id: itemID, fileURL: fileURL, cloudURL: result.url,
                                                           redactions: redactions, omitsNarration: result.omitsNarration)
            // The Uploads list and the storage bar (bug 18); a video's sidecars land in the next reading.
            CloudLibraryModel.shared.refresh()
            return result
        } catch {
            switch error as? CloudUploadError {
            case .passwordCleanupUnconfirmed, .encryptedLinkCleanupUnconfirmed: throw error
            default: break
            }
            if uploadTask.isCancelled || Task.isCancelled || error is CancellationError
                || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if activeTasks[itemID]?.id == operationID {
                failedItemIDs.insert(itemID)
            }
            throw error
        }
    }

    static func videoShareDate(itemID: UUID?, fileURL: URL) -> Date {
        let history = ScreenshotHistoryStore.shared
        let item = itemID.flatMap { id in history.items.first { $0.id == id } } ?? history.item(for: fileURL)
        return item?.createdAt ?? RecordingDeliverable.session(for: fileURL)?.loadCaptureManifest()?.createdAt
            ?? VideoFileActions.recordingDate(for: fileURL)
    }

    /// Ships the share-page extras (poster, title, transcript) after the
    /// video itself is up. Best-effort and detached: the share link is
    /// already usable, sidecars enrich the page when they land.
    private func scheduleSidecarUpload(uploadID: String, fileURL: URL, createdAt: Date, transcriptData: Data?, chapterData: Data?,
                                       shareText: CloudShareText.Payload?, sealed: Bool, title: String?, mediaKey: String?, creds: CloudCredentials) {
        Task.detached(priority: .utility) {
            do {
                try await CloudSidecarUploader.uploadVideoSidecars(
                    uploadID: uploadID,
                    uploadedFileURL: fileURL,
                    transcriptData: transcriptData,
                    chapterData: chapterData,
                    createdAt: createdAt,
                    customTitle: title,
                    mediaKey: mediaKey,
                    shareText: shareText,
                    sealed: sealed,
                    creds: creds
                )
            } catch { print("Sidecar upload failed for \(uploadID): \(error)") }
        }
    }

    func cancelUpload(for itemID: UUID) {
        activeTasks[itemID]?.task.cancel()
        activeTasks.removeValue(forKey: itemID)
        uploadingItems.remove(itemID)
        uploadProgress.removeValue(forKey: itemID)
    }

    func clearUploadState(for itemID: UUID) {
        cancelUpload(for: itemID)
        uploadedURLs.removeValue(forKey: itemID)
        failedItemIDs.remove(itemID)
    }

    func clearFailed(for itemID: UUID) {
        failedItemIDs.remove(itemID)
    }

    // MARK: - Delete

    /// Deletes an upload from the cloud entirely: R2 files (main file, poster,
    /// transcript, storyboard) plus its D1 row and comments/likes/view events.
    /// Irreversible - the share link 404s immediately after.
    /// Deletes the upload behind `link` on the Worker in Settings. A link on another address may be this Worker under
    /// another name (its workers.dev address beside a custom domain) or another Worker, so when this one has no such
    /// upload, the link isn't taken for gone.
    func deleteFromCloud(link: String) async throws {
        guard let uploadID = CloudUploadList.uploadID(of: link) else { throw CloudUploadError.invalidURL }
        guard try await deleteFromCloud(uploadID: uploadID)
                || CloudUploadList.replacementID(of: link, workerBase: workerBase) != nil else {
            throw CloudUploadError.otherWorker
        }
    }

    /// True when the Worker had the upload; false when it says it has none (`CloudUploadList.delete`).
    @discardableResult
    func deleteFromCloud(uploadID: String) async throws -> Bool {
        let creds = CloudCredentialStore.shared.snapshot()
        guard creds.isConfigured else {
            throw CloudUploadError.notConfigured
        }
        let existed = try await Self.performDelete(uploadID: uploadID, creds: creds)
        CloudShareLinks.forget(uploadID: uploadID, worker: Self.normalizeWorkerURL(creds.workerURL))
        return existed
    }

    /// The link is up and works, but an older Worker dropped its expiry.
    /// Shown after the call site has copied the link, not in its way.
    private func showExpiryIgnoredNotice() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "Update your Worker to use link expiry"
            alert.informativeText = "The upload worked, but this Worker doesn’t support expiry yet, so the link won’t expire. After updating the Worker, set the expiry in the Library’s Cloud page."
            alert.runModal()
        }
    }

    /// The configured Worker and token, for the owner's reads of
    /// password-protected thumbnails and media.
    var ownerAccess: (workerBase: String, token: String)? {
        let creds = CloudCredentialStore.shared.snapshot()
        guard creds.isConfigured else { return nil }
        return (Self.normalizeWorkerURL(creds.workerURL), creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Share settings

    /// Changes an upload's expiry or anonymous comments through Bearer
    /// PATCH /api/upload/:id. `expiresAt: .some(nil)` makes the link last
    /// for good. Password changes require the Worker to confirm the resulting state.
    func updateUpload(id: String, expiresAt: Date?? = nil, allowAnonymousComments: Bool? = nil,
                      password: String?? = nil) async throws -> CloudUpload? {
        let creds = CloudCredentialStore.shared.snapshot()
        guard creds.isConfigured else {
            throw CloudUploadError.notConfigured
        }
        guard let request = CloudUploadList.patchRequest(
            workerBase: Self.normalizeWorkerURL(creds.workerURL),
            token: creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines),
            id: id, expiresAt: expiresAt, allowAnonymousComments: allowAnonymousComments, password: password
        ) else {
            throw CloudUploadError.invalidURL
        }
        return try await CloudUploadList.updatedUpload(request, id: id, password: password)
    }

    // MARK: - List

    /// Every upload on the Worker, newest first. Throws `.listUnavailable`
    /// when the Worker predates GET /api/uploads. `received` asks for only
    /// what clients sent; a Worker before file requests lists everything.
    func listUploads(received: Bool = false) async throws -> [CloudUpload] {
        let creds = CloudCredentialStore.shared.snapshot()
        guard creds.isConfigured else {
            throw CloudUploadError.notConfigured
        }
        let workerBase = Self.normalizeWorkerURL(creds.workerURL)
        let token = creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await CloudUploadList.list(workerBase: workerBase, token: token, received: received)
    }

    // MARK: - Comments

    /// Every comment on this Worker's share pages, newest first. Throws
    /// `.commentsUnavailable` when the Worker predates GET /api/comments.
    func listComments() async throws -> [CloudComment] {
        try await listFeed(unavailable: .commentsUnavailable) { base, token, offset in
            CloudCommentList.request(workerBase: base, token: token, offset: offset)
        } decode: { data in
            let page = try CloudCommentList.decode(data)
            return (page.comments, page.next)
        }
    }

    /// Every like on this Worker's share pages, newest first. Throws
    /// `.likesUnavailable` when the Worker predates GET /api/likes.
    func listLikes() async throws -> [CloudLike] {
        try await listFeed(unavailable: .likesUnavailable) { base, token, offset in
            CloudLikeList.request(workerBase: base, token: token, offset: offset)
        } decode: { data in
            let page = try CloudLikeList.decode(data)
            return (page.likes, page.next)
        }
    }

    /// What the Worker's bucket holds, or nil when the Worker predates
    /// GET /api/usage.
    func usage() async throws -> CloudUsage? {
        let creds = CloudCredentialStore.shared.snapshot()
        guard creds.isConfigured else {
            throw CloudUploadError.notConfigured
        }
        return try await CloudUsage.fetch(
            workerBase: Self.normalizeWorkerURL(creds.workerURL),
            token: creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// Every page of one owner feed, newest first, without repeats. A 404
    /// means the Worker predates the feed.
    private func listFeed<Item: CloudFeedItem>(
        unavailable: CloudUploadError,
        request makeRequest: (String, String, Int) -> URLRequest?,
        decode: (Data) throws -> (items: [Item], next: Int?)
    ) async throws -> [Item] {
        let creds = CloudCredentialStore.shared.snapshot()
        guard creds.isConfigured else {
            throw CloudUploadError.notConfigured
        }
        return try await Self.listFeed(
            workerBase: Self.normalizeWorkerURL(creds.workerURL),
            token: creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines),
            unavailable: unavailable, request: makeRequest, decode: decode
        )
    }

    /// The paging loop on its own, so a check can run it against a local
    /// Worker without the keychain.
    static func listFeed<Item: CloudFeedItem>(
        workerBase: String,
        token: String,
        unavailable: CloudUploadError,
        request makeRequest: (String, String, Int) -> URLRequest?,
        decode: (Data) throws -> (items: [Item], next: Int?)
    ) async throws -> [Item] {
        let items = try await CloudUploadList.offsetList(unavailable: unavailable) { offset in
            makeRequest(workerBase, token, offset)
        } decode: { data in
            try decode(data)
        }
        // Offsets aren't a snapshot: an item added between pages repeats.
        var seen: Set<String> = []
        return items.filter { seen.insert($0.id).inserted }
    }

    /// Removes one comment from its share page, with the owner's route.
    /// One that's already gone counts as removed.
    func deleteComment(uploadID: String, commentID: String) async throws {
        let creds = CloudCredentialStore.shared.snapshot()
        guard creds.isConfigured else {
            throw CloudUploadError.notConfigured
        }
        guard let request = CloudCommentList.deleteRequest(
            workerBase: Self.normalizeWorkerURL(creds.workerURL),
            token: creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines),
            uploadID: uploadID, commentID: commentID
        ) else {
            throw CloudUploadError.invalidURL
        }
        let (responseData, response) = try await CloudTransport.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudUploadError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) || http.statusCode == 404 else {
            let body = String(data: responseData, encoding: .utf8) ?? ""
            throw CloudUploadError.serverError(http.statusCode, body)
        }
    }

    /// The configured Worker's address, for keeping read state per Worker.
    var workerBase: String? {
        let creds = CloudCredentialStore.shared.snapshot()
        return creds.isConfigured ? Self.normalizeWorkerURL(creds.workerURL) : nil
    }

    @discardableResult
    nonisolated private static func performDelete(uploadID: String, creds: CloudCredentials) async throws -> Bool {
        try await CloudUploadList.delete(uploadID: uploadID, workerBase: normalizeWorkerURL(creds.workerURL),
                                         token: creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Streaming Upload

    /// Sends the raw file bytes as the request body to PUT /api/upload.
    /// Metadata (filename, dimensions, etc.) is passed via headers so the
    /// Worker can stream the body directly to R2 without buffering.
    nonisolated private static func streamUpload(
        data: Data,
        metadata: UploadMetadata,
        replacingUploadID: String?,
        creds: CloudCredentials,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> CloudUploadResult {
        let workerBase = normalizeWorkerURL(creds.workerURL)
        let token = creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines)

        let path = replacingUploadID.map { "/api/upload/" + $0 } ?? "/api/upload"
        guard let url = URL(string: workerBase + path) else {
            throw CloudUploadError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 300
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        try metadata.apply(to: &request)

        let (responseData, response) = try await CloudTransport.data(for: request, upload: data) { sent, expected in
            guard expected > 0 else { return }
            progress?(min(1, Double(sent) / Double(expected)))
        }

        guard let http = response as? HTTPURLResponse else {
            throw CloudUploadError.invalidResponse
        }

        try CloudSealedUpload.checkResponseURL(http.url, requestURL: request.url, metadata: metadata,
                                               replacingUploadID: replacingUploadID)
        guard http.statusCode == (replacingUploadID == nil ? 201 : 200) else {
            let body = String(data: responseData, encoding: .utf8) ?? ""
            throw CloudUploadError.serverError(http.statusCode, body)
        }

        progress?(1)
        return try await uploadResult(responseData, metadata: metadata, creds: creds,
                                      expectedID: replacingUploadID, canDelete: replacingUploadID == nil)
    }

    /// The upload's JSON answer, the same from PUT /api/upload and a completed multipart upload.
    nonisolated private static func uploadResult(_ responseData: Data, metadata: UploadMetadata, creds: CloudCredentials,
                                                 expectedID: String?, canDelete: Bool = true) async throws -> CloudUploadResult {
        let expiresAt = metadata.expiresAt
        let json = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any]
        let id = json?["id"] as? String
        let matchedID = id.flatMap { CloudPreviewCache.isSafeID($0) && (expectedID == nil || $0 == expectedID) ? $0 : nil }
        if metadata.password != nil, matchedID == nil || !CloudUploadList.confirmsPassword(responseData) {
            let workerBase = normalizeWorkerURL(creds.workerURL)
            let token = creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines)
            throw await CloudGalleryAPI.unprotectedShareError(.upload, id: expectedID ?? matchedID,
                workerBase: workerBase, token: token, canDelete: canDelete, name: metadata.filename)
        }
        guard let id = matchedID,
              let shareURL = json?["url"] as? String ?? (metadata.encrypted ? "" : nil),
              let name = json?["filename"] as? String,
              let fileSize = json?["size"] as? Int else {
            throw CloudUploadError.invalidResponse
        }

        // A Worker from before encrypted links publishes the sealed bytes as a page nobody can open.
        if metadata.encrypted, json?["encrypted"] as? Bool != true {
            do { try await performDelete(uploadID: id, creds: creds) } catch { throw CloudUploadError.encryptionUnsupportedNotRemoved }
            throw CloudUploadError.encryptionUnsupported
        }

        return CloudUploadResult(id: id, url: shareURL, filename: name, size: fileSize, mediaKey: json?["mediaKey"] as? String,
                                 expiryIgnored: CloudUploadList.expiryIgnored(requested: expiresAt, response: json))
    }

    // MARK: - Multipart Upload

    nonisolated static let multipartThreshold = 90_000_000
    /// R2 wants equal parts but the last, each at least 5 MiB; 50 MiB stays under the 100 MB request cap.
    nonisolated static let multipartPartSize = 50 * 1024 * 1024

    /// POST /api/multipart, one PUT per part read from disk, then complete.
    /// Any failure, cancellation included, aborts the parts on the Worker.
    nonisolated static func multipartUpload(
        fileURL: URL,
        size: Int,
        metadata: UploadMetadata,
        creds: CloudCredentials,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> CloudUploadResult {
        let workerBase = normalizeWorkerURL(creds.workerURL)
        let token = creds.uploadToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let createURL = URL(string: workerBase + "/api/multipart") else { throw CloudUploadError.invalidURL }

        var create = URLRequest(url: createURL)
        create.httpMethod = "POST"
        create.timeoutInterval = 60
        create.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        try metadata.apply(to: &create)
        create.setValue(String(size), forHTTPHeaderField: "X-Size")
        let (createData, createResponse) = try await CloudTransport.data(for: create)
        let createStatus = (createResponse as? HTTPURLResponse)?.statusCode
        if createStatus == 404 { throw CloudUploadError.multipartUnavailable }
        guard createStatus == 201 else {
            throw CloudUploadError.serverError(createStatus ?? 0, String(data: createData, encoding: .utf8) ?? "")
        }
        guard let created = try JSONSerialization.jsonObject(with: createData) as? [String: Any],
              let id = created["id"] as? String, CloudPreviewCache.isSafeID(id),
              let uploadBase = URL(string: workerBase + "/api/multipart/" + id) else {
            throw CloudUploadError.invalidResponse
        }

        var completionSent = false
        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var parts: [[String: Any]] = []
            var sent = 0
            repeat {
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: multipartPartSize) ?? Data()
                // Only a 0-byte file sends an empty part; a file cut short while it went up stops here.
                if chunk.isEmpty, size > 0 { throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: fileURL]) }
                let partNumber = parts.count + 1
                var request = URLRequest(url: uploadBase.appending(path: String(partNumber)))
                request.httpMethod = "PUT"
                request.timeoutInterval = 300
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                let alreadySent = sent
                let (data, response) = try await sendPart(request, chunk) { partSent, _ in
                    guard size > 0 else { return }
                    progress?(min(1, Double(alreadySent + Int(partSent)) / Double(size)))
                }
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let etag = json["etag"] as? String else {
                    throw CloudUploadError.serverError((response as? HTTPURLResponse)?.statusCode ?? 0,
                                                       String(data: data, encoding: .utf8) ?? "")
                }
                parts.append(["partNumber": partNumber, "etag": etag])
                sent += chunk.count
            } while sent < size

            var complete = URLRequest(url: uploadBase.appending(path: "complete"))
            complete.httpMethod = "POST"
            complete.timeoutInterval = 120
            complete.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            complete.setValue("application/json", forHTTPHeaderField: "Content-Type")
            complete.httpBody = try JSONSerialization.data(withJSONObject: ["parts": parts])
            completionSent = true
            let (data, response) = try await CloudTransport.data(for: complete)
            guard (response as? HTTPURLResponse)?.statusCode == 201 else {
                throw CloudUploadError.serverError((response as? HTTPURLResponse)?.statusCode ?? 0,
                                                   String(data: data, encoding: .utf8) ?? "")
            }
            progress?(1)
            if metadata.password != nil, response.url != complete.url {
                throw await CloudGalleryAPI.unprotectedShareError(.upload, id: id, workerBase: workerBase, token: token)
            }
            return try await uploadResult(data, metadata: metadata, creds: creds, expectedID: id)
        } catch {
            // Detached so a cancelled upload still frees its parts. Once complete
            // went out the Worker may have published it, so take that down too.
            Task.detached(priority: .utility) { [completionSent] in
                var abort = URLRequest(url: uploadBase)
                abort.httpMethod = "DELETE"
                abort.timeoutInterval = 30
                abort.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                _ = try? await CloudTransport.data(for: abort)
                if completionSent { _ = try? await performDelete(uploadID: id, creds: creds) }
            }
            throw error
        }
    }

    /// The same PUT can replace its own part in R2, so gateway and network
    /// failures don't discard the parts the upload has already sent.
    nonisolated private static func sendPart(_ request: URLRequest, _ chunk: Data,
                                             progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (Data, URLResponse) {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                let result = try await CloudTransport.data(for: request, upload: chunk, onUpload: progress)
                guard attempt < 3, let response = result.1 as? HTTPURLResponse,
                      [502, 503, 504].contains(response.statusCode) else { return result }
            } catch let error as URLError where error.code != .cancelled && attempt < 3 {}
            attempt += 1
            try await Task.sleep(for: .seconds(2 * attempt))
        }
    }

    // MARK: - Helpers

    nonisolated private static func normalizeWorkerURL(_ raw: String) -> String {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.lowercased().hasPrefix("http") ? trimmed : "https://\(trimmed)"
    }

    private func mimeTypeForFile(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "heic": return "image/heic"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        default: return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    private func imageDimensions(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (width, height)
    }

    nonisolated private func videoDimensions(at url: URL) async -> (dimensions: (width: Int, height: Int)?, duration: Double?) {
        let asset = AVURLAsset(url: url)
        var dims: (width: Int, height: Int)?
        var dur: Double?

        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            let size = try? await track.load(.naturalSize)
            let transform = try? await track.load(.preferredTransform)
            if let size, let transform {
                let transformed = size.applying(transform)
                dims = (width: Int(abs(transformed.width)), height: Int(abs(transformed.height)))
            } else if let size {
                dims = (width: Int(size.width), height: Int(size.height))
            }
        }

        if let loadedDuration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(loadedDuration)
            if seconds.isFinite, seconds > 0 {
                dur = seconds
            }
        }

        return (dimensions: dims, duration: dur)
    }
}

extension CloudGalleryShare {
    /// A gallery share to the configured Worker; images too big for one PUT go up in parts, as single uploads do.
    static func configured() -> CloudGalleryShare? {
        guard let owner = CloudUploader.shared.ownerAccess else { return nil }
        let creds = CloudCredentialStore.shared.snapshot()
        return CloudGalleryShare(workerBase: owner.workerBase, token: owner.token, large: (CloudUploader.multipartThreshold, { file, size, metadata in
            let result = try await CloudUploader.multipartUpload(fileURL: file, size: size, metadata: metadata, creds: creds, progress: nil)
            return CloudGalleryShare.Item(id: result.id, url: result.url, mediaKey: result.mediaKey)
        }))
    }
}
