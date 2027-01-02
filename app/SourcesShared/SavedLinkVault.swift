import CryptoKit
import Foundation

/// The address each episode or movie last played, so Continue Watching reopens that exact link after a break
/// or a relaunch instead of searching every add-on again.
///
/// An address can carry an add-on's or a server's access token, so the record is sealed with a key only this
/// device's Keychain holds. It sits under `LastStreamStore.keyPrefix`, which sign-out, an account change and a
/// profile's removal already purge, and which settings sync and backups already leave on the device.
@MainActor
enum SavedLinkVault {
    struct Link: Codable, Equatable {
        let title: String
        let video: String
        /// The play this address belongs to. A later play of the same episode retires it.
        let presentedAt: Date
        /// Empty for a file that is reopened without its old address: a service link, a torrent, a public file.
        let url: String
        let headers: [String: String]?
        /// What the add-on wrote about that file. Free text, so it is sealed with the address.
        var row: LastStreamStore.Entry.SourceRow?
    }

    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    static let maximumLinks = 40
    static let maximumLinkBytes = 8 * 1024
    /// Apple TV gives an app little preference storage in total.
    static let maximumBytes = 64 * 1024
    /// The newest plays keep their row whatever their addresses take up.
    static let protectedRows = 10

    private static var opened: [UUID: [Link]] = [:]

    static func storageKey(_ profile: UUID) -> String {
        LastStreamStore.keyPrefix + profile.uuidString + ".links"
    }

    static func link(title: String, video: String, presentedAt: Date, profile: UUID, at now: Date) -> Link? {
        links(profile)?.first {
            $0.title == title && $0.video == video && $0.presentedAt == presentedAt
                && (0..<maximumAge).contains(max(0, now.timeIntervalSince($0.presentedAt)))
        }
    }

    /// Replaces what this episode had. A play with nothing that lasts only forgets the earlier one.
    static func save(_ url: String?, headers: [String: String]?, row: LastStreamStore.Entry.SourceRow?,
                     title: String, video: String, presentedAt: Date, profile: UUID) {
        guard let current = links(profile) else { return }
        var kept = current.filter { $0.title != title || $0.video != video }
        if url.map(lasts) ?? (row != nil) {
            var link = Link(title: title, video: video, presentedAt: presentedAt, url: url ?? "",
                            headers: url != nil && headers?.isEmpty == false ? headers : nil, row: row)
            func fits() -> Bool { (try? JSONEncoder().encode(link).count).map { $0 <= maximumLinkBytes } == true }
            if !fits() { link.row = nil }
            if fits(), !link.url.isEmpty || link.row != nil { kept.append(link) }
        }
        guard kept != current else { return }
        kept.sort { $0.presentedAt > $1.presentedAt }
        while kept.count > maximumLinks { kept.remove(at: oldestWithoutAddress(kept) ?? kept.count - 1) }
        write(kept, profile: profile)
    }

    /// An older play that only holds a description gives up its place before any title gives up its link.
    private static func oldestWithoutAddress(_ links: [Link]) -> Int? {
        links.indices.dropFirst(protectedRows).last { links[$0].url.isEmpty }
    }

    private static func lasts(_ url: String) -> Bool {
        guard let address = URL(string: url), address.user == nil, address.password == nil else { return false }
        return ReceiverURLPolicy.permitsExternalHandoff(address)
    }

    static func forget(titles: Set<String>, profile: UUID) {
        guard let current = links(profile) else {
            // A record that cannot be opened now keeps the other titles. These go before it is next read.
            let waiting = removals(profile).union(titles)
            UserDefaults.standard.set(waiting.sorted(), forKey: removalsKey(profile))
            return
        }
        let kept = current.filter { !titles.contains($0.title) }
        if kept.count != current.count { write(kept, profile: profile) }
    }

    static func invalidateCache() { opened.removeAll() }

    /// Titles removed while the Keychain could not answer. Beside the record, so whatever purges that takes them too.
    private static func removalsKey(_ profile: UUID) -> String { storageKey(profile) + ".removed" }

    private static func removals(_ profile: UUID) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: removalsKey(profile)) ?? [])
    }

    private static func clear(_ profile: UUID) {
        opened[profile] = []
        UserDefaults.standard.removeObject(forKey: storageKey(profile))
        UserDefaults.standard.removeObject(forKey: removalsKey(profile))
    }

    /// Nil while the Keychain cannot answer, which is not the same as an empty record.
    private static func links(_ profile: UUID) -> [Link]? {
        if let links = opened[profile] { return links }
        guard let sealed = UserDefaults.standard.data(forKey: storageKey(profile)) else {
            opened[profile] = []
            return []
        }
        // Before the first unlock the Keychain can refuse. Leave the record alone and ask again later.
        guard let key = SavedLinkKey.current() else { return nil }
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data(profile.uuidString.utf8)),
              let links = try? JSONDecoder().decode([Link].self, from: plain) else {
            clear(profile)
            return []
        }
        let removed = removals(profile)
        let kept = links.filter { !removed.contains($0.title) }
        opened[profile] = kept
        if !removed.isEmpty, kept.count == links.count || write(kept, profile: profile) {
            UserDefaults.standard.removeObject(forKey: removalsKey(profile))
        }
        return kept
    }

    @discardableResult
    private static func write(_ links: [Link], profile: UUID) -> Bool {
        var links = links
        let encoder = JSONEncoder()
        while let plain = try? encoder.encode(links), plain.count > maximumBytes {
            // An older title gives up its row before any title gives up its link.
            if let empty = oldestWithoutAddress(links) {
                links.remove(at: empty)
            } else if let spare = links.indices.dropFirst(protectedRows).last(where: { links[$0].row != nil }) {
                links[spare].row = nil
            } else { links.removeLast() }
        }
        guard !links.isEmpty else {
            clear(profile)
            return true
        }
        guard let key = SavedLinkKey.current(), let plain = try? encoder.encode(links),
              let sealed = try? AES.GCM.seal(plain, using: key,
                                             authenticating: Data(profile.uuidString.utf8)).combined else { return false }
        opened[profile] = links
        UserDefaults.standard.set(sealed, forKey: storageKey(profile))
        return true
    }
}
