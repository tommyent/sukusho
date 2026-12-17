import Foundation

@MainActor
enum CloudShareLinks {
    typealias Item = (url: String, uploadID: String?, encrypted: Bool)

    struct Context {
        let worker: String?
        let sealed: CloudSealedUploads
        let keys: CloudShareKeys
        let unsavedKey: (CloudShareID) -> String?
        let isEncrypted: (CloudShareID) -> Bool

        func key(for id: CloudShareID) -> String? {
            unsavedKey(id) ?? keys.key(for: id, sealed: sealed)
        }
    }

    static func links(_ items: [Item], context: Context, warnMissingKeys: (Int) -> Void) -> [String] {
        var missing = 0
        let links = items.map { item in
            let shown = shown(item.url, uploadID: item.uploadID, encrypted: item.encrypted, context: context)
            if shown.missingKey { missing += 1 }
            return shown.link
        }
        if missing > 0 { warnMissingKeys(missing) }
        return links
    }

    static func shown(_ url: String, uploadID: String? = nil, encrypted: Bool = false,
                      context: Context) -> (link: String, missingKey: Bool) {
        guard let target = CloudShareTarget(url, worker: context.worker, uploadID: uploadID) else {
            // A link to another address than Settings names never gets a key. When this Mac sealed it there, such as
            // before the Worker's address changed, say the key is missing: the alert points at Settings.
            let sealedElsewhere = CloudShareTarget(url, worker: url, uploadID: uploadID).map { elsewhere in
                context.sealed.contains(CloudShareKeys.account(for: elsewhere.id))
                    || (context.sealed.contains(elsewhere.id.uploadID) && context.keys.legacyAccount(for: elsewhere.id) != nil)
            } ?? false
            return (CloudShareSeal.withoutFragment(url), encrypted || sealedElsewhere)
        }
        if let key = context.key(for: target.id) { return (target.link(key: key), false) }
        let needsKey = encrypted || context.sealed.contains(CloudShareKeys.account(for: target.id))
            || context.isEncrypted(target.id)
            || (context.sealed.contains(target.id.uploadID) && context.keys.legacyAccount(for: target.id) != nil)
        return (CloudShareSeal.withoutFragment(url), needsKey)
    }

    /// An upload as the Uploads page's Copy Link hands it out.
    static func item(_ upload: CloudUpload) -> Item { (upload.url, upload.id, upload.encrypted == true) }

    /// The Uploads inspector's Link row: what Copy Link copies, the key included when this Mac has it, or the bare
    /// address and a note that it's missing, as the Comments and Likes inspectors show it (bug 17).
    static func shown(_ upload: CloudUpload, context: Context) -> (link: String, missingKey: Bool) {
        let item = item(upload)
        return shown(item.url, uploadID: item.uploadID, encrypted: item.encrypted, context: context)
    }

    static func prune(keeping uploadIDs: Set<String>, worker: String?, listedSince: Date,
                      keys: CloudShareKeys, sealed: CloudSealedUploads) {
        guard let origin = worker.flatMap(CloudShareID.origin(of:)) else { return }
        let prefix = CloudShareKeys.originPrefix(origin)
        let gone = keys.prune(origin: origin, keeping: uploadIDs, listedSince: listedSince)
        sealed.remove(gone.map { account in
            account.hasPrefix(prefix) ? account : String(account.dropFirst(CloudShareKeys.accountPrefix.count))
        })
    }
}
