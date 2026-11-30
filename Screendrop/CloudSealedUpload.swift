import Foundation

nonisolated struct CloudUploadResult: Sendable {
    let id: String
    var url: String
    let filename: String
    let size: Int
    var mediaKey: String? = nil
    /// An expiry was asked for, but the Worker predates expiry.
    var expiryIgnored = false
    var omitsNarration = false
    var sharedTitle: String? = nil
    /// An encrypted upload's key, kept in the Keychain once the upload is final.
    var seal: (key: String, target: CloudShareTarget)? = nil
}

nonisolated enum CloudSealedUpload {
    /// The Worker receives the ciphertext and the owner's display name. The key stays local.
    static func sealedUpload(
        fileURL: URL, metadata: UploadMetadata, worker: String, token: String, session: URLSession = .shared,
        send: @Sendable (Data, UploadMetadata) async throws -> CloudUploadResult
    ) async throws -> CloudUploadResult {
        guard CloudShareID.origin(of: worker) != nil else { throw CloudUploadError.encryptedLinkUnverified }
        let size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= CloudShareSeal.maxFileBytes else { throw CloudUploadError.encryptedTooLarge }
        let sealed = try CloudShareSeal.seal(Data(contentsOf: fileURL, options: .mappedIfSafe),
                                             filename: metadata.filename, contentType: metadata.contentType)
        let encrypted = UploadMetadata(
            filename: metadata.filename, contentType: "application/octet-stream", mediaType: metadata.mediaType,
            width: nil, height: nil, duration: nil, title: metadata.title, socialEnabled: metadata.socialEnabled,
            expiresAt: metadata.expiresAt, allowAnonymousComments: metadata.allowAnonymousComments,
            password: metadata.password, encrypted: true
        )
        var result = try await send(sealed.combined, encrypted)
        guard let target = CloudShareTarget(result.url, worker: worker, uploadID: result.id) else {
            let request = CloudGalleryAPI.deleteUploadRequest(workerBase: worker, token: token, uploadID: result.id)
            // Cleanup still runs if the upload task was cancelled after receiving its reply.
            let removed = await Task.detached {
                await CloudGalleryAPI.verifiedDeletion(request, kind: .upload, session: session)
            }.value
            if removed { throw CloudUploadError.encryptedLinkRemoved }
            throw CloudUploadError.encryptedLinkCleanupUnconfirmed(id: result.id, name: metadata.filename)
        }
        result.url = target.url
        result.seal = (sealed.key, target)
        return result
    }

    static func checkResponseURL(_ replyURL: URL?, requestURL: URL?, metadata: UploadMetadata,
                                 replacingUploadID: String?) throws {
        guard replyURL != requestURL else { return }
        if metadata.password != nil {
            throw CloudUploadError.passwordCleanupUnconfirmed(share: "upload", id: replacingUploadID, name: metadata.filename)
        }
        if metadata.encrypted {
            throw CloudUploadError.encryptedLinkCleanupUnconfirmed(id: nil, name: metadata.filename)
        }
    }
}
