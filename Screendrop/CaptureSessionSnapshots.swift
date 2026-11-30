import CryptoKit
import Foundation

nonisolated struct CaptureSessionSnapshot: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let openedAt: Date
    let fingerprint: String
    let baseExtension: String?
    var version = 1

    var title: String {
        "Opened \(openedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute().second()))"
    }
}

/// Only complete UUID directories are published; an interrupted staging copy
/// cannot become a menu entry or displace one of the five kept sessions.
nonisolated struct CaptureSessionSnapshots {
    let directory: URL
    private static let metadataLimit = 64 * 1024
    private static let documentLimit = RecordingSidecarQuarantine.maxBytes

    static func encode<T: Encodable>(_ document: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }

    /// Decodes ISO-8601 snapshots, falling back to default numeric dates for legacy snapshots.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let iso = JSONDecoder()
        iso.dateDecodingStrategy = .iso8601
        do {
            return try iso.decode(type, from: data)
        } catch let isoError {
            do {
                return try JSONDecoder().decode(type, from: data)
            } catch {
                throw isoError
            }
        }
    }

    func entries() throws -> [CaptureSessionSnapshot] {
        Array(try allEntries(strict: false).prefix(5))
    }

    /// Cleanup must account for every retained folder, including failed prunes.
    func strictEntries() throws -> [CaptureSessionSnapshot] {
        try allEntries(strict: true)
    }

    private func allEntries(strict: Bool) throws -> [CaptureSessionSnapshot] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        guard RecordingOverlayMedia.isRealDirectoryNoFollow(at: directory) else {
            throw RecordingSidecarQuarantine.QuarantineError.unsafePackageDirectory(directory.lastPathComponent)
        }
        return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .compactMap { folder -> CaptureSessionSnapshot? in
                guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
                if strict {
                    guard id.uuidString == folder.lastPathComponent else { throw CocoaError(.fileReadCorruptFile) }
                    return try metadata(for: id)
                }
                guard id.uuidString == folder.lastPathComponent else { return nil }
                return try? metadata(for: id)
            }
            .sorted {
                $0.openedAt == $1.openedAt ? $0.id.uuidString > $1.id.uuidString : $0.openedAt > $1.openedAt
            }
    }

    @discardableResult
    func keep(document: Data, baseImage: URL? = nil, openedAt: Date) throws -> [CaptureSessionSnapshot] {
        guard document.count <= Self.documentLimit else {
            throw RecordingSidecarQuarantine.QuarantineError.oversizedSourceFile("document.json")
        }
        let fingerprint = SHA256.hash(data: document).map { String(format: "%02x", $0) }.joined()
        let existing = try allEntries(strict: false)
        if let newest = existing.first, newest.fingerprint == fingerprint {
            if let baseImage, let ext = newest.baseExtension {
                let previousBase = folder(for: newest.id).appendingPathComponent("base.\(ext)")
                if FileManager.default.contentsEqual(atPath: baseImage.path, andPath: previousBase.path) {
                    return prune(existing)
                }
            } else if baseImage == nil, newest.baseExtension == nil {
                return prune(existing)
            }
        }

        let ext = baseImage.map { $0.pathExtension.isEmpty ? "png" : $0.pathExtension.lowercased() }
        let entry = CaptureSessionSnapshot(id: UUID(), openedAt: openedAt, fingerprint: fingerprint, baseExtension: ext)
        try validate(entry)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".pending-\(entry.id.uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        if let baseImage, let ext {
            try ScreenshotEditFileTransaction.apply(replacements: [(baseImage, staging.appendingPathComponent("base.\(ext)"))])
        }
        try document.write(to: staging.appendingPathComponent("document.json"), options: .atomic)
        // Keep full IEEE-754 timestamp precision in session.json so `openedAt != sessionOpenedAt`
        // reliably excludes the current session and preserves sub-second ordering.
        let sessionEncoder = JSONEncoder()
        sessionEncoder.outputFormatting = [.sortedKeys]
        let metadata = try sessionEncoder.encode(entry)
        guard metadata.count <= Self.metadataLimit else {
            throw RecordingSidecarQuarantine.QuarantineError.oversizedSourceFile("session.json")
        }
        try metadata.write(to: staging.appendingPathComponent("session.json"), options: .atomic)
        try manager.moveItem(at: staging, to: folder(for: entry.id))
        return prune(([entry] + existing).sorted {
            $0.openedAt == $1.openedAt ? $0.id.uuidString > $1.id.uuidString : $0.openedAt > $1.openedAt
        })
    }

    func read(_ entry: CaptureSessionSnapshot) throws -> (document: Data, baseImage: URL?) {
        let folder = folder(for: entry.id)
        let stored = try metadata(for: entry.id)
        guard stored == entry else { throw CocoaError(.fileReadCorruptFile) }
        let base = stored.baseExtension.map { folder.appendingPathComponent("base.\($0)") }
        if let base, !FileManager.default.fileExists(atPath: base.path) { throw CocoaError(.fileReadNoSuchFile) }
        let document = try RecordingSidecarQuarantine.readBounded(named: "document.json", in: entry.id,
            under: directory, limit: Self.documentLimit)
        return (document, base)
    }

    private func folder(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func metadata(for id: UUID) throws -> CaptureSessionSnapshot {
        let data = try RecordingSidecarQuarantine.readBounded(named: "session.json", in: id,
            under: directory, limit: Self.metadataLimit)
        let entry = try Self.decode(CaptureSessionSnapshot.self, from: data)
        guard entry.id == id else { throw CocoaError(.fileReadCorruptFile) }
        try validate(entry)
        return entry
    }

    private func validate(_ entry: CaptureSessionSnapshot) throws {
        guard entry.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
        if let ext = entry.baseExtension {
            guard !ext.isEmpty, ext.count <= 10, ext.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    private func prune(_ entries: [CaptureSessionSnapshot]) -> [CaptureSessionSnapshot] {
        for entry in entries.dropFirst(5) { try? FileManager.default.removeItem(at: folder(for: entry.id)) }
        return Array(entries.prefix(5))
    }
}
