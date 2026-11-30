//
//  CloudShareSeal.swift
//  Screendrop
//
//  Encrypted share links. The file is sealed here with CryptoKit and opened
//  in the recipient's browser with WebCrypto (the Worker's
//  src/lib/sealed-share.ts); nothing else touches the cipher.
//
//  Format, version 1:
//  - Key: a new SymmetricKey(size: .bits256) per upload, base64url without
//    padding (43 characters), after `#` in the share link. Browsers never
//    send the fragment, so the Worker never sees it.
//  - Uploaded object: AES.GCM.SealedBox.combined, which is the 12-byte nonce,
//    the ciphertext, then the 16-byte tag. No additional authenticated data.
//  - Plaintext: a 4-byte big-endian length N, N bytes of UTF-8 JSON
//    {"contentType": …, "filename": …}, then the file's bytes.
//

import CryptoKit
import Foundation

nonisolated enum CloudShareSeal {
    /// One seal is decrypted whole, in memory, in the recipient's tab.
    static let maxFileBytes = 32 * 1024 * 1024
    static let maxHeaderBytes = 4096
    static let maxSealedBytes = maxFileBytes + maxHeaderBytes + 4 + 12 + 16
    /// Shown where the option can't be used: Studio, recordings, and files over the cap.
    static let unavailableNote = "End-to-end encryption is for images and files up to 32 MB for now."

    struct Sealed: Sendable {
        let combined: Data
        /// base64url, the part of the link after `#`.
        let key: String
    }

    struct Opened: Sendable, Equatable {
        let filename: String
        let contentType: String
        let bytes: Data
    }

    enum Failure: LocalizedError, Equatable {
        case tooLarge, wrongKey, unreadable

        var errorDescription: String? {
            switch self {
            case .tooLarge: CloudShareSeal.unavailableNote
            case .wrongKey: "This Mac’s key for it doesn’t match."
            case .unreadable: "It couldn’t be decrypted."
            }
        }
    }

    /// `key` and `nonce` are only given by tests; every upload gets new ones.
    static func seal(_ file: Data, filename: String, contentType: String,
                     key: SymmetricKey = SymmetricKey(size: .bits256),
                     nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> Sealed {
        guard file.count <= maxFileBytes else { throw Failure.tooLarge }
        let box = try AES.GCM.seal(try framed(file, filename: filename, contentType: contentType), using: key, nonce: nonce)
        // Only nil for a nonce that isn't 12 bytes.
        guard let combined = box.combined else { throw Failure.unreadable }
        return Sealed(combined: combined, key: encodedKey(key))
    }

    /// A wrong key and altered bytes fail alike, by GCM's tag.
    static func open(_ combined: Data, key: String) throws -> Opened {
        guard combined.count <= maxSealedBytes else { throw Failure.tooLarge }
        guard let keyData = decodedKey(key) else { throw Failure.wrongKey }
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: SymmetricKey(data: keyData))
        } catch {
            throw Failure.wrongKey
        }
        return try unframed(plaintext)
    }

    static func framed(_ file: Data, filename: String, contentType: String) throws -> Data {
        let header = try JSONSerialization.data(withJSONObject: ["filename": filename, "contentType": contentType],
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        guard header.count <= maxHeaderBytes else { throw Failure.unreadable }
        var plaintext = Data(capacity: 4 + header.count + file.count)
        withUnsafeBytes(of: UInt32(header.count).bigEndian) { plaintext.append(contentsOf: $0) }
        plaintext.append(header)
        plaintext.append(file)
        return plaintext
    }

    /// The same checks as the browser's parseFraming.
    static func unframed(_ plaintext: Data) throws -> Opened {
        let bytes = [UInt8](plaintext.prefix(4))
        guard bytes.count == 4 else { throw Failure.unreadable }
        let length = bytes.reduce(0) { $0 << 8 | Int($1) }
        guard length <= maxHeaderBytes, 4 + length <= plaintext.count else { throw Failure.unreadable }
        guard plaintext.count - 4 - length <= maxFileBytes else { throw Failure.tooLarge }
        let start = plaintext.startIndex
        let header = plaintext[(start + 4)..<(start + 4 + length)]
        guard String(data: header, encoding: .utf8) != nil,
              let fields = try? JSONSerialization.jsonObject(with: header) as? [String: Any],
              let filename = fields["filename"] as? String, !filename.isEmpty, filename.utf16.count <= 255,
              let contentType = fields["contentType"] as? String, contentType.utf16.count <= 255
        else { throw Failure.unreadable }
        return Opened(filename: filename, contentType: contentType, bytes: Data(plaintext[(start + 4 + length)...]))
    }

    static func encodedKey(_ key: SymmetricKey) -> String {
        key.withUnsafeBytes { Data($0) }.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 43 base64url characters, or nil.
    static func decodedKey(_ text: String) -> Data? {
        guard text.count == 43, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        guard let data = Data(base64Encoded: base64), data.count == 32 else { return nil }
        return data
    }

    /// Why these files can't be shared encrypted, or nil when they can: recordings
    /// stay plaintext, and one seal holds at most `maxFileBytes`.
    static func unavailableReason(fileURLs: [URL], isRecording: Bool = false) -> String? {
        let tooLarge = fileURLs.contains {
            ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > maxFileBytes
        }
        return isRecording || tooLarge ? unavailableNote : nil
    }

    static func withoutFragment(_ url: String) -> String {
        String(url.prefix { $0 != "#" })
    }
}

nonisolated struct CloudShareID: Hashable, Sendable {
    let origin: String
    let uploadID: String

    init?(worker: String?, uploadID: String) {
        guard Self.isSafeID(uploadID), let worker, let origin = Self.origin(of: worker) else { return nil }
        self.origin = origin
        self.uploadID = uploadID
    }

    static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func origin(of url: String) -> String? {
        guard let components = URLComponents(string: url), components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = components.encodedHost?.lowercased(), !host.isEmpty,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_:[]".contains($0)) }) else { return nil }
        let port = components.port ?? 443
        guard (1...65535).contains(port) else { return nil }
        return "https://" + host + (port == 443 ? "" : ":\(port)")
    }
}

/// The only URL that can receive a locally stored share key.
nonisolated struct CloudShareTarget: Sendable {
    let id: CloudShareID
    let url: String

    init?(_ url: String, worker: String?, uploadID: String? = nil) {
        guard let components = URLComponents(string: url) else { return nil }
        let path = components.percentEncodedPath
        let uploadID = uploadID ?? String(path.dropFirst())
        guard let id = CloudShareID(worker: worker, uploadID: uploadID),
              CloudShareID.origin(of: url) == id.origin, path == "/" + uploadID else { return nil }
        self.id = id
        self.url = id.origin + path + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    func link(key: String?) -> String {
        key.map { url + "#" + $0 } ?? url
    }
}

/// Each encrypted upload's key in the Keychain, scoped to its Worker's HTTPS origin.
struct CloudShareKeys {
    var read: (String) -> String?
    /// Account, key, label; false when the Keychain refused it.
    var write: (String, String, String) -> Bool
    var delete: (String) -> Void
    /// Every item's account, label and creation date.
    var list: () -> [(account: String, label: String, created: Date)]

    static let accountPrefix = "cloud_share_key_"

    static func originPrefix(_ origin: String) -> String {
        accountPrefix + "v2|" + origin + "|"
    }

    static func account(for id: CloudShareID) -> String {
        originPrefix(id.origin) + id.uploadID
    }

    /// The host label used by older keys and file-request links.
    nonisolated static func host(of url: String) -> String? {
        guard let components = URLComponents(string: url), let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        return components.port.map { "\(host):\($0)" } ?? host
    }

    /// False when the Keychain refused it, so the link must not be handed out as if it were kept.
    func save(_ key: String, for id: CloudShareID) -> Bool {
        write(Self.account(for: id), key, id.origin)
    }

    func key(for id: CloudShareID, sealed: CloudSealedUploads? = nil) -> String? {
        if let value = read(Self.account(for: id)), CloudShareSeal.decodedKey(value) != nil { return value }
        let account = Self.accountPrefix + id.uploadID
        guard let value = read(account), CloudShareSeal.decodedKey(value) != nil,
              legacyAccount(for: id) == account else { return nil }
        if save(value, for: id) {
            if let sealed, sealed.contains(id.uploadID) {
                sealed.insert(Self.account(for: id))
                sealed.remove([id.uploadID])
            }
            delete(account)
        }
        return value
    }

    func remove(_ id: CloudShareID, sealed: CloudSealedUploads? = nil) {
        let scoped = Self.account(for: id)
        delete(scoped)
        if let account = legacyAccount(for: id) {
            delete(account)
            sealed?.remove([scoped, id.uploadID])
        } else {
            sealed?.remove([scoped])
        }
    }

    /// The configured origin establishes the namespace. The old label can only rule out a match.
    func legacyAccount(for id: CloudShareID) -> String? {
        let account = Self.accountPrefix + id.uploadID
        guard let label = list().first(where: { $0.account == account })?.label,
              Self.legacyLabel(label, matches: id.origin) else { return nil }
        return account
    }

    private static func legacyLabel(_ label: String, matches origin: String) -> Bool {
        let url = "https://" + label
        guard let components = URLComponents(string: url),
              components.percentEncodedPath.isEmpty, components.query == nil, components.fragment == nil,
              CloudShareID.origin(of: url) == origin else { return false }
        return true
    }

    /// How much older than the list a key must be to go. The file keychain stores creation times
    /// in whole seconds, so a key saved while the list was in flight can look older than its
    /// start; a key kept by this margin goes at a later refresh if its upload is still gone.
    static let pruneMargin: TimeInterval = 60

    /// After a complete list of one Worker's uploads, drops the keys of its uploads that are gone
    /// (expired, or deleted elsewhere). Keys made within `pruneMargin` of the list's request,
    /// other Workers' keys and keys without a matching origin label stay. Returns removed accounts.
    func prune(origin: String, keeping uploadIDs: Set<String>, listedSince: Date) -> [String] {
        let prefix = Self.originPrefix(origin)
        let cutoff = listedSince.addingTimeInterval(-Self.pruneMargin)
        let gone = list().compactMap { item -> String? in
            guard item.created < cutoff else { return nil }
            let id: String
            if item.account.hasPrefix(prefix) {
                id = String(item.account.dropFirst(prefix.count))
            } else if item.account.hasPrefix(Self.accountPrefix), Self.legacyLabel(item.label, matches: origin) {
                id = String(item.account.dropFirst(Self.accountPrefix.count))
            } else {
                return nil
            }
            guard CloudShareID.isSafeID(id), !uploadIDs.contains(id) else { return nil }
            return item.account
        }
        gone.forEach(delete)
        return gone.sorted()
    }
}

/// Sealed-upload markers kept apart from their keys so a missing key can still be reported.
/// Older versions stored the bare upload ID instead of the scoped account.
struct CloudSealedUploads {
    var defaults = UserDefaults.standard
    static let defaultsKey = "cloudSealedUploadIDs"

    private var ids: Set<String> { Set(defaults.stringArray(forKey: Self.defaultsKey) ?? []) }

    func contains(_ id: String) -> Bool {
        ids.contains(id)
    }

    func insert(_ id: String) {
        defaults.set(Array(ids.union([id])).sorted(), forKey: Self.defaultsKey)
    }

    func remove(_ removed: some Sequence<String>) {
        defaults.set(Array(ids.subtracting(removed)).sorted(), forKey: Self.defaultsKey)
    }
}
