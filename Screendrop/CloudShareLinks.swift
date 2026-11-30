//
//  CloudShareLinks.swift
//  Screendrop
//
//  Every place the app copies, opens or shares a cloud link goes through
//  here, so an encrypted upload's link carries its key after `#`.
//

import AppKit

extension CloudShareKeys {
    static let live = CloudShareKeys(
        read: { CloudCredentialStore.getKeychainItem(key: $0) },
        write: { CloudCredentialStore.setKeychainItem(key: $0, value: $1, label: $2) },
        delete: { CloudCredentialStore.deleteKeychainItem(key: $0) },
        list: { CloudCredentialStore.keychainItems(prefix: CloudShareKeys.accountPrefix) }
    )
}

enum CloudShareLinks {
    typealias Item = (url: String, uploadID: String?, encrypted: Bool)

    /// Keys the Keychain refused, for this run only, so the links handed out now still carry them.
    private static var unsavedKeys: [CloudShareID: String] = [:]

    /// Each link with its key when this Mac has one. A sealed upload whose key isn't here,
    /// such as one shared from the other Mac, goes without it, and an alert says so. `encrypted`
    /// is the upload's own record, from its list or feed item; this Mac's record of what it
    /// sealed and the Cloud list also count.
    static func links(_ items: [Item]) -> [String] {
        var missing = 0
        let links = items.map { item in
            let shown = shown(item.url, uploadID: item.uploadID, encrypted: item.encrypted)
            if shown.missingKey { missing += 1 }
            return shown.link
        }
        if missing > 0 { warnMissingKeys(missing) }
        return links
    }

    /// Links from this Mac's own captures: its record of what it sealed and the Cloud list decide.
    static func links(_ urls: [String]) -> [String] {
        links(urls.map { ($0, nil, false) })
    }

    /// The link to show or hand out, and whether it lacks a key it needs; no alert.
    static func shown(_ url: String, uploadID: String? = nil, encrypted: Bool = false) -> (link: String, missingKey: Bool) {
        guard let target = CloudShareTarget(url, worker: CloudUploader.shared.workerBase, uploadID: uploadID) else {
            return (CloudShareSeal.withoutFragment(url), encrypted)
        }
        let key = key(for: target)
        let needsKey = encrypted || CloudSealedUploads().contains(CloudShareKeys.account(for: target.id))
            || CloudSealedUploads().contains(target.id.uploadID)
            || CloudLibraryModel.shared.isEncrypted(target.id)
        return (key.map { target.link(key: $0) } ?? CloudShareSeal.withoutFragment(url), key == nil && needsKey)
    }

    static func key(for target: CloudShareTarget) -> String? {
        unsavedKeys[target.id] ?? CloudShareKeys.live.key(for: target.id)
    }

    static func open(_ url: String, uploadID: String? = nil, encrypted: Bool = false) {
        if let url = links([(url, uploadID, encrypted)]).first.flatMap(URL.init(string:)) { NSWorkspace.shared.open(url) }
    }

    /// `message`, the note Share Options drafted, goes above the links, so one paste fills the email.
    static func copy(_ items: [Item], message: String? = nil, feedback: ActionFeedback? = nil) {
        guard !items.isEmpty else { return }
        NSPasteboard.general.clearContents()
        let written = NSPasteboard.general.setString(clipboardText(links: links(items), message: message), forType: .string)
        feedback?.confirmLinkCopy(count: items.count, written: written)
    }

    static func copy(_ urls: [String], message: String? = nil, feedback: ActionFeedback? = nil) {
        copy(urls.map { ($0, nil, false) }, message: message, feedback: feedback)
    }

    nonisolated static func clipboardText(links: [String], message: String?) -> String {
        let note = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", joined = links.joined(separator: "\n")
        return note.isEmpty ? joined : note + "\n\n" + joined
    }

    /// Keeps a new encrypted upload's key before its link is handed out. When the Keychain
    /// refuses it, the user can try again or see the whole link once; until the app quits,
    /// the links it hands out still carry the key.
    static func keep(_ key: String, for target: CloudShareTarget) {
        CloudSealedUploads().insert(CloudShareKeys.account(for: target.id))
        while !CloudShareKeys.live.save(key, for: target.id) {
            unsavedKeys[target.id] = key
            guard CloudUploader.shared.workerBase.flatMap(CloudShareID.origin(of:)) == target.id.origin else { return }
            let alert = NSAlert()
            alert.messageText = "This link’s key couldn’t be saved"
            alert.informativeText = "The Keychain refused it, so this Mac can’t add the key to the link later. Try again, or show the whole link once and keep it somewhere safe."
            alert.addButton(withTitle: "Try Again")
            alert.addButton(withTitle: "Show Link")
            if alert.runModal() == .alertFirstButtonReturn { continue }
            guard CloudUploader.shared.workerBase.flatMap(CloudShareID.origin(of:)) == target.id.origin else { return }
            let shown = NSAlert()
            shown.messageText = "The full link to the encrypted file"
            shown.informativeText = "It won’t be shown again. Until Sukusho quits, links it copies still carry the key."
            let field = NSTextField(wrappingLabelWithString: target.link(key: key))
            field.isSelectable = true
            field.frame = NSRect(x: 0, y: 0, width: 360, height: 48)
            shown.accessoryView = field
            shown.runModal()
            return
        }
        unsavedKeys[target.id] = nil
    }

    /// Deleting an upload deletes its key and this Mac's record of it.
    static func forget(uploadID: String, worker: String? = nil) {
        // When the deletion's Worker is unknown, let a complete list reconcile keys.
        guard let id = CloudShareID(worker: worker, uploadID: uploadID) else { return }
        CloudShareKeys.live.remove(id)
        CloudSealedUploads().remove([CloudShareKeys.account(for: id)])
        unsavedKeys[id] = nil
    }

    /// After a complete Cloud list of `worker`, asked for at `listedSince`: drops the keys of
    /// its uploads that are gone, such as expired ones.
    static func prune(keeping uploadIDs: Set<String>, worker: String?, listedSince: Date) {
        guard let origin = worker.flatMap(CloudShareID.origin(of:)) else { return }
        let prefix = CloudShareKeys.originPrefix(origin)
        let gone = CloudShareKeys.live.prune(origin: origin, keeping: uploadIDs, listedSince: listedSince)
        CloudSealedUploads().remove(gone.map { prefix + $0 })
    }

    /// Shown after the link is copied or opened, not in its way.
    private static func warnMissingKeys(_ count: Int) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = count == 1 ? "Sukusho couldn’t add this link’s key" : "Sukusho couldn’t add these links’ keys"
            alert.informativeText = "Check that Settings points to the Worker that hosts the upload. Copy the link on the Mac that shared it."
            alert.runModal()
        }
    }
}
