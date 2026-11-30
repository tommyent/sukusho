import Foundation
import UniformTypeIdentifiers

/// Full uploads fetched for Quick Look from the Worker's media routes, one
/// folder per upload in Caches, capped in size with the least recently
/// viewed going first. Only password-protected uploads send the owner's
/// token, and only to the Worker's own origin (`CloudUploadList.mediaRequest`).
nonisolated struct CloudPreviewCache: Sendable {
    let folder: URL
    let limit: Int64

    static let shared = CloudPreviewCache(
        folder: URL.cachesDirectory
            .appending(path: Bundle.main.bundleIdentifier ?? "Screendrop", directoryHint: .isDirectory)
            .appending(path: "Cloud Previews", directoryHint: .isDirectory),
        limit: 1 << 30
    )

    /// The share link's origin with /api/media/:id for recordings and sealed
    /// shares, or /api/image/:id for screenshots, the routes the share page reads.
    static func mediaURL(for upload: CloudUpload) -> URL? {
        guard isSafeID(upload.id), let link = URL(string: upload.url),
              var components = URLComponents(url: link, resolvingAgainstBaseURL: false),
              components.scheme == "https" || components.scheme == "http",
              components.host?.isEmpty == false else { return nil }
        components.path = (upload.isVideo || upload.encrypted == true ? "/api/media/" : "/api/image/") + upload.id
        components.queryItems = upload.mediaKey.map { [URLQueryItem(name: "v", value: $0)] }
        components.fragment = nil
        return components.url
    }

    /// IDs name a folder here, so only the Worker's own alphabet gets through.
    static func isSafeID(_ id: String) -> Bool {
        CloudShareID.isSafeID(id)
    }

    /// The upload's name, safe as a file name, so Quick Look's title reads well.
    static func fileName(for upload: CloudUpload) -> String {
        let name = upload.title.flatMap { $0.isEmpty ? nil : $0 } ?? (upload.filename as NSString).deletingPathExtension
        let safe = String(name.map { "/:\\".contains($0) || $0.isNewline ? "-" : $0 }.prefix(100))
            .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        return safe.isEmpty ? upload.id : safe
    }

    /// `touching` marks it recently viewed, as Quick Look does; a card's thumbnail doesn't.
    func cachedFile(for upload: CloudUpload, touching: Bool = true) throws -> URL? {
        guard Self.isSafeID(upload.id) else { throw CloudPreviewError.badLink }
        let manager = FileManager.default
        let directory = folder.appending(path: upload.id, directoryHint: .isDirectory)
        let revisionURL = directory.appending(path: ".media-key")
        if let mediaKey = upload.mediaKey, manager.fileExists(atPath: directory.path),
           (try? String(contentsOf: revisionURL, encoding: .utf8)) != mediaKey {
            try manager.removeItem(at: directory)
        }
        if let cached = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ).first {
            if upload.isReceived {
                do {
                    if try cached.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties == nil {
                        try ReceivedFiles.quarantine(cached)
                    }
                } catch {
                    try? manager.removeItem(at: directory)
                    throw error
                }
            }
            // Recently viewed, so trimming takes it last.
            if touching { try? manager.setAttributes([.modificationDate: Date.now], ofItemAtPath: cached.path) }
            return cached
        }
        return nil
    }

    /// The cached file, downloaded first if it isn't here. `progress` gets
    /// the fraction downloaded about ten times a second. Trimming afterwards
    /// spares `kept`, the uploads being previewed together. A sealed share is
    /// opened with `shareKey`, this Mac's copy of its key.
    func file(for upload: CloudUpload, keeping kept: Set<String> = [],
              owner: (workerBase: String, token: String)? = nil, shareKey: String? = nil,
              progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        guard let source = Self.mediaURL(for: upload) else { throw CloudPreviewError.badLink }
        if let cached = try cachedFile(for: upload) { return cached }
        if upload.encrypted == true, shareKey == nil { throw CloudPreviewError.missingKey }
        let manager = FileManager.default
        let directory = folder.appending(path: upload.id, directoryHint: .isDirectory)
        let request = CloudUploadList.mediaRequest(source, workerBase: owner?.workerBase,
                                                   token: upload.hasPassword == true || upload.isReceived ? owner?.token : nil)
        let sealed = upload.encrypted == true
        let sealedLimit = CloudShareSeal.maxSealedBytes
        let limit = sealed ? sealedLimit : upload.isReceived ? Int(CloudFileRequestAPI.maxFileBytes) : CloudTransport.previewBytes
        let file = try await CloudTransport.download(for: request, limit: limit, workingMemory: sealed ? 3 * sealedLimit : 0,
                                                     expectedSize: upload.size, progress: progress) { download, response in
            let status = response.statusCode
            guard status == 200 else {
                // An expired upload's media answers 404 until the daily clean-up deletes it.
                throw CloudPreviewError.status(upload.expiresAt.map { $0 <= .now } == true ? 410 : status)
            }
            let opened = try (upload.encrypted == true ? shareKey : nil).map { try CloudShareSeal.open(Data(contentsOf: download), key: $0) }
            let named = ((opened?.filename ?? upload.filename) as NSString).pathExtension.filter { $0.isLetter || $0.isNumber }
            // A received file is served as application/octet-stream; its own name says what it is.
            let ext = ((upload.isReceived || opened != nil) && !named.isEmpty ? named : nil)
                ?? response.mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }
                ?? (named.isEmpty ? (upload.isVideo ? "mp4" : "png") : named)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(path: Self.fileName(for: upload) + "." + ext)
            do {
                if let opened {
                    try opened.bytes.write(to: file)
                    if upload.isReceived { try ReceivedFiles.quarantine(file) }
                } else {
                    if upload.isReceived { try ReceivedFiles.quarantine(download) }
                    try manager.moveItem(at: download, to: file)
                }
                if let mediaKey = upload.mediaKey {
                    try mediaKey.write(to: directory.appending(path: ".media-key"), atomically: true, encoding: .utf8)
                }
            } catch {
                try? manager.removeItem(at: directory)
                throw error
            }
            return file
        }
        progress(1)
        trim(keeping: kept.union([upload.id]))
        return file
    }

    /// Keeps a copy of a file downloaded elsewhere (a received file saved to Downloads), so Quick
    /// Look and the card's thumbnail use it. On APFS the copy is a clone.
    func adopt(_ file: URL, for upload: CloudUpload) throws {
        guard try cachedFile(for: upload, touching: false) == nil else { return }
        let manager = FileManager.default
        let directory = folder.appending(path: upload.id, directoryHint: .isDirectory)
        let ext = file.pathExtension
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let cached = directory.appending(path: Self.fileName(for: upload) + (ext.isEmpty ? "" : "." + ext))
            try manager.copyItem(at: file, to: cached)
            if upload.isReceived { try ReceivedFiles.quarantine(cached) }
            if let mediaKey = upload.mediaKey {
                try mediaKey.write(to: directory.appending(path: ".media-key"), atomically: true, encoding: .utf8)
            }
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
        trim(keeping: [upload.id])
    }

    /// Drops the least recently viewed uploads until the folder fits the
    /// cap, never one in `kept`.
    func trim(keeping kept: Set<String>) {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .contentModificationDateKey]
        let directories = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let entries = directories.compactMap { directory -> (directory: URL, size: Int64, used: Date)? in
            guard let file = try? manager.contentsOfDirectory(
                      at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
                  ).first,
                  let values = try? file.resourceValues(forKeys: keys) else { return nil }
            return (directory, Int64(values.totalFileAllocatedSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        for entry in entries.sorted(by: { $0.used < $1.used })
        where total > limit && !kept.contains(entry.directory.lastPathComponent) {
            try? manager.removeItem(at: entry.directory)
            total -= entry.size
        }
    }

    /// Forgets a deleted upload.
    func remove(_ id: String) {
        guard Self.isSafeID(id) else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: id, directoryHint: .isDirectory))
    }
}

nonisolated enum CloudPreviewError: LocalizedError {
    case badLink
    case status(Int)
    case missingKey

    var errorDescription: String? {
        switch self {
        case .badLink: "Its link doesn’t point to a Worker."
        case .missingKey: "It’s encrypted, and this Mac doesn’t have its key."
        case .status(404): "It’s no longer in the cloud."
        case .status(410): "Its link has expired."
        case .status(let code): "The Worker answered with HTTP \(code)."
        }
    }
}
