import Combine
import CryptoKit
import Foundation

/// A local negative preference. No catalog ID, locator, artwork or credential is saved.
@MainActor final class RecommendationFeedback: ObservableObject {
    static let shared = RecommendationFeedback()
    static let limit = 100
    private static let detailPrefix = "vortx.local.detailPresentation.v1."
    private static let readingPrefix = "vortx.local.readingGlossary.v1."
    private static let prefix = "vortx.local.hiddenRecommendations.v1."
    private static let drawPrefix = "vortx.local.discoverDraws.v1."
    private static let rewindPrefix = "vortx.local.rewindCaptions.v1."
    private static let postPlayPrefix = "vortx.local.postPlay.v1."
    private static let tripPrefix = "vortx.local.downloadTrips.v1."
    private static let episodeLinksPrefix = "vortx.local.episodeLinks.v1."
    static let videoShelfPrefix = "vortx.local.videoShelf.v1."
    private static let introPrefix = "vortx.local.cinemaIntro.v1."

    struct Viewer: Equatable {
        let target: PlaybackMutationTarget
        let stamp: String
        fileprivate let key: String
        fileprivate let epoch: UInt64
        let drawKey: String
    }

    struct Entry: Codable, Identifiable, Equatable {
        let id: String
        let name: String
        let type: String
    }

    struct Undo {
        fileprivate let viewer: Viewer
        fileprivate let before: [Entry]
        fileprivate let after: [Entry]
        fileprivate let revision: UInt64
    }

    struct Mask {
        fileprivate let ids: Set<String>
        func allows(type: String, id: String) -> Bool {
            ids.isEmpty || !ids.contains(RecommendationFeedback.identity(type: type, id: id))
        }
        func visible(_ items: [MetaPreview]) -> [MetaPreview] {
            ids.isEmpty ? items : items.filter { allows(type: $0.type, id: $0.id) }
        }
    }

    private struct Document: Codable {
        let stamp: String
        let entries: [Entry]
    }

    @Published private(set) var revision: UInt64 = 0
    private var epoch: UInt64 = 0
    private var roster: Set<UUID>?
    private let defaults: UserDefaults
    private var installation: (target: PlaybackMutationTarget, stamp: String, key: String)?
    private var cache: (data: Data, document: Document)?
    private var observations = Set<AnyCancellable>()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Revoke a menu synchronously even on a round-trip within one render pass.
        func observe<P: Publisher>(_ values: P) where P.Failure == Never {
            values.dropFirst().sink { [weak self] _ in self?.invalidate() }.store(in: &observations)
        }
        let profiles = ProfileStore.shared
        struct Member: Equatable {
            let id: UUID
            let child: Bool
            let pin: String?
            let own: Bool
        }
        observe(profiles.$profiles.map {
            $0.map { Member(id: $0.id, child: $0.isKids, pin: $0.pin, own: $0.usesOwnAccount) }
        }.removeDuplicates())
        observe(profiles.$activeID.removeDuplicates())
        observe(profiles.$pickedThisLaunch)
        let sync = VortXSyncManager.shared
        observe(sync.$isSignedIn.removeDuplicates())
        observe(sync.accountReconnectChanges)
        observe(sync.backupUploadReconnectChanges)
        observe(sync.$nativeOwnAccountResyncUnavailable.removeDuplicates())
        observe(sync.$accountRestoreState.removeDuplicates())
        NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .sink { [weak self] _ in self?.invalidate() }.store(in: &observations)
    }

    /// A deleted viewer also retires their guide, agenda, live viewing and exact station layout
    /// slots. Do not match alternate stations or unrelated suffixes under this prefix.
    private static func auxiliaryProfile(_ key: String) -> UUID? {
        let live = "vortx.live.layout."
        let audio = "vortx.audio.savedPreset."
        if key.hasPrefix(audio) {
            let suffix = key.dropFirst(audio.count)
            let tail = suffix.dropFirst(36)
            guard tail.isEmpty || tail == ".sound.v1" else { return nil }
            return UUID(uuidString: String(suffix.prefix(36)))
        }
        let previews = "vortx.local.seekPreviews.v1."
        if key.hasPrefix(previews) { return UUID(uuidString: String(key.dropFirst(previews.count))) }
        let intro = "vortx.autoSkipIntro."
        if key.hasPrefix(intro) {
            // A per-title choice is distinct from the profile's default intro switch.
            let fields = key.dropFirst(intro.count).split(separator: ".", omittingEmptySubsequences: false)
            guard fields.count == 5, fields[1] == "titleChoices", fields[2] == "v1",
                  !fields[3].isEmpty, !fields[4].isEmpty else { return nil }
            return UUID(uuidString: String(fields[0]))
        }
        let recents = "vortx.live.recents."
        if key.hasPrefix(recents) { return UUID(uuidString: String(key.dropFirst(recents.count))) }
        let prefix: String
        if key.hasPrefix(rewindPrefix) { return UUID(uuidString: String(key.dropFirst(rewindPrefix.count))) }
        if key.hasPrefix(postPlayPrefix) { return UUID(uuidString: String(key.dropFirst(postPlayPrefix.count))) }
        if key.hasPrefix(drawPrefix) { prefix = drawPrefix }
        else if key.hasPrefix(detailPrefix) { prefix = detailPrefix }
        else if key.hasPrefix(readingPrefix) { prefix = readingPrefix }
        else if key.hasPrefix(tripPrefix) { prefix = tripPrefix }
        else if key.hasPrefix(episodeLinksPrefix) { prefix = episodeLinksPrefix }
        else if key.hasPrefix(videoShelfPrefix) { prefix = videoShelfPrefix }
        else if key.hasPrefix(introPrefix) { prefix = introPrefix }
        else if key.hasPrefix(live) { prefix = live }
        else { return nil }
        let fields = key.dropFirst(prefix.count).split(separator: ".", maxSplits: 1)
        guard fields.count == 2 else { return nil }
        if prefix == live {
            let slot = fields[1].split(separator: ".", omittingEmptySubsequences: false)
            guard slot.count == 1 || slot.count == 2 else { return nil }
            if fields[1] == "stationHistoryOff" || (slot.count == 2 && slot[0] == "stationPlayback" && !slot[1].isEmpty) {
                return UUID(uuidString: String(fields[0]))
            }
            if slot.count == 2, slot[1] == "agenda" || slot[1] == "guide" || slot[1] == "viewing" {
                return UUID(uuidString: String(fields[0]))
            }
            guard slot.count == 1 || slot[1] == "groups", slot[0].utf8.count == 64,
                  slot[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        }
        return UUID(uuidString: String(fields[0]))
    }

    func removeDeleted(_ deleted: Set<String>) {
        let ids = Set(deleted.compactMap(UUID.init(uuidString:)))
        guard !ids.isEmpty else { return }
        if defaults === UserDefaults.standard {
            for id in ids { LiveRecordingStorage.retire(profileID: id) }
        }
        if case .native(let active?)? = installation?.target, ids.contains(active.profileID) { retire() }
        let stale = defaults.dictionaryRepresentation().keys.filter { key in
            Self.auxiliaryProfile(key).map(ids.contains) ?? false
        }
        guard !stale.isEmpty else { return }
        VortXSyncManager.suppressHousekeeping { [defaults] in
            for key in stale { defaults.removeObject(forKey: key) }
        }
    }

    /// Remote removals can bypass the on-device delete button. Forget inactive slots too,
    /// before an identifier can reappear in a later acknowledged roster.
    func reconcile(retaining profiles: Set<UUID>) {
        guard profiles.isEmpty || profiles != roster else { return }
        MovieWatchCounts.shared.reconcile(retaining: profiles)
        if defaults === UserDefaults.standard {
            LiveRecordingStorage.reconcile(retaining: profiles)
            CaptionLookStorage.reconcile(retaining: profiles)
        }
        roster = profiles
        if case .native(let active?)? = installation?.target, !profiles.contains(active.profileID) { retire() }
        let live = Set(profiles.flatMap { [Self.prefix + $0.uuidString, Self.postPlayPrefix + $0.uuidString] })
        let stale = defaults.dictionaryRepresentation().keys.filter { key in
            if let id = Self.auxiliaryProfile(key) { return !profiles.contains(id) }
            return (key.hasPrefix(Self.prefix) || key.hasPrefix(Self.postPlayPrefix)) && !live.contains(key)
        }
        guard !stale.isEmpty else { return }
        VortXSyncManager.suppressHousekeeping { [defaults] in
            for key in stale { defaults.removeObject(forKey: key) }
        }
        cache = nil
    }

    func retire() {
        guard installation != nil else { return }
        installation = nil
        invalidate()
    }

    private func invalidate() {
        epoch &+= 1
        cache = nil
        revision &+= 1
    }

    /// The immutable slot and the acknowledged binding transaction distinguish replacements
    /// within the same profile. A re-open of the same durable binding keeps its choices.
    func install(target: PlaybackMutationTarget, binding: String) {
        guard case .native(let active?) = target, target.stillOwnsCurrentContext(core: .shared) else { return }
        let key = Self.prefix + active.profileID.uuidString
        let stamp = Self.digest(active.credential.namespace + "/" + active.profileID.uuidString + "/" + binding)
        guard installation?.target != target || installation?.stamp != stamp else { return }
        MovieWatchCounts.shared.install(profileID: active.profileID, stamp: stamp)
        if defaults === UserDefaults.standard {
            CaptionLookStorage.reconcile(binding: (active.profileID, stamp))
        }
        installation = (target, stamp, key)
        let slots = [Self.drawPrefix, Self.introPrefix, Self.readingPrefix, Self.tripPrefix, Self.detailPrefix, Self.episodeLinksPrefix, Self.videoShelfPrefix].map { $0 + active.profileID.uuidString + "." }
            + ["vortx.live.layout." + active.profileID.uuidString + ".stationPlayback."]
        let guide = "vortx.live.layout." + active.profileID.uuidString + "."
        let replaced = defaults.dictionaryRepresentation().keys.filter { key in
            slots.contains { key.hasPrefix($0) && key != $0 + stamp } ||
                (key.hasPrefix(guide) && key.hasSuffix(".guide") && key != guide + stamp + ".guide") ||
                (key.hasPrefix(guide) && key.hasSuffix(".viewing") && key != guide + stamp + ".viewing")
        }
        if !replaced.isEmpty {
            VortXSyncManager.suppressHousekeeping { [defaults] in
                for key in replaced { defaults.removeObject(forKey: key) }
            }
        }
        for prefix in [Self.postPlayPrefix, Self.rewindPrefix] {
            let consent = prefix + active.profileID.uuidString
            if let saved = defaults.string(forKey: consent), saved != stamp,
               !(prefix == Self.postPlayPrefix && saved == "off." + stamp) {
                VortXSyncManager.suppressHousekeeping { [defaults] in defaults.removeObject(forKey: consent) }
            }
        }
        if let data = defaults.data(forKey: key), read(data, stamp: stamp) == nil {
            // A later return to the same slot cannot resurrect a replaced viewer's labels.
            VortXSyncManager.suppressHousekeeping { [defaults] in defaults.removeObject(forKey: key) }
        }
        invalidate()
    }

    /// A stable, opaque slot for roster reconciliation. Live access still requires viewer.
    func admittedStamp(for target: PlaybackMutationTarget) -> String? {
        installation?.target == target ? installation?.stamp : nil
    }

    private func detailKey(for owner: Viewer) -> String? {
        guard viewer == owner, case .native(let binding?) = owner.target else { return nil }
        return Self.detailPrefix + binding.profileID.uuidString + "." + owner.stamp
    }

    func detailData(for owner: Viewer) -> Data? {
        guard let key = detailKey(for: owner), let raw = defaults.object(forKey: key) else { return nil }
        // Missing settings opt in to defaults. A present, malformed record keeps both covers.
        return raw as? Data ?? Data()
    }

    func saveDetailData(_ data: Data, for owner: Viewer) -> Bool {
        guard data.count <= 1024, let key = detailKey(for: owner) else { return false }
        VortXSyncManager.suppressHousekeeping { [defaults] in defaults.set(data, forKey: key) }
        guard detailData(for: owner) == data else { return false }
        objectWillChange.send()
        return true
    }

    func readingKey(for target: PlaybackMutationTarget) -> String? {
        guard let viewer, viewer.target == target, case .native(let binding?) = target else { return nil }
        return Self.readingPrefix + binding.profileID.uuidString + "." + viewer.stamp
    }

    var viewer: Viewer? {
        let profiles = ProfileStore.shared
        let sync = VortXSyncManager.shared
        guard let installation, case .native(let binding?) = installation.target,
              let profile = profiles.active, profile.id == binding.profileID,
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              profile.pin?.isEmpty != false, !profile.isKids, !ProfileStore.activeIsKids(),
              profiles.nativePreferenceProjectionMatches(installation.target),
              sync.accountRestoreState != .restoring, sync.accountRestoreState != .failed,
              !sync.accountReconnectRequired, !sync.nativeOwnAccountResyncUnavailable.contains(profile.id) else { return nil }
        let recorded = defaults.string(forKey: DevicePlaybackMemory.ownerKey)
        switch binding.credential.scope {
        case .account(let id):
            guard sync.isSignedIn, sync.account?.id == id.uuidString.lowercased(),
                  recorded == sync.account?.id else { return nil }
        case .signedOutDevice:
            guard !sync.isSignedIn, sync.account == nil, recorded == DevicePlaybackMemory.signedOutOwner else { return nil }
        }
        return Viewer(target: installation.target, stamp: installation.stamp, key: installation.key, epoch: epoch,
                      drawKey: Self.drawPrefix + binding.profileID.uuidString + "." + installation.stamp)
    }

    private nonisolated static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    /// IDs are opaque, including case, colons and Unicode byte sequences. Never split or
    /// coerce an add-on ID, or use the display name to infer that two cards are the same.
    private nonisolated static func identity(type: String, id: String) -> String {
        digest(String(type.utf8.count) + ":" + type + id)
    }

    private static func label(_ input: String) -> String? {
        let value = input.prefix(512).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let title = String(value.prefix(120))
        guard !title.isEmpty, title.utf8.count <= 480,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              title.range(of: #"(?i)://|www\.|(?:auth(?:orization)?|token|api[_-]?key|password|secret)\s*[:=]|bearer\s+"#,
                          options: .regularExpression) == nil else { return nil }
        return title
    }

    private func read(_ data: Data, stamp: String) -> Document? {
        if let cache, cache.data == data, cache.document.stamp == stamp { return cache.document }
        guard data.count <= 96 * 1024, let doc = try? JSONDecoder().decode(Document.self, from: data),
              doc.stamp == stamp, doc.entries.count <= Self.limit,
              Set(doc.entries.map(\.id)).count == doc.entries.count,
              doc.entries.allSatisfy({ ($0.type == "movie" || $0.type == "series")
                  && Data(base64Encoded: $0.id)?.count == 32 && Self.label($0.name) == $0.name }) else { return nil }
        cache = (data, doc)
        return doc
    }

    func entries(for owner: Viewer) -> [Entry] {
        guard viewer == owner, let data = defaults.data(forKey: owner.key) else { return [] }
        return read(data, stamp: owner.stamp)?.entries ?? []
    }

    /// The opt-in stores only this binding's stamp. Track identity stays in the current player.
    func rewindCaptionsEnabled(for owner: Viewer) -> Bool {
        guard viewer == owner, case .native(let active?) = owner.target else { return false }
        return defaults.string(forKey: Self.rewindPrefix + active.profileID.uuidString) == owner.stamp
    }

    func setRewindCaptions(_ enabled: Bool, for owner: Viewer) {
        guard viewer == owner, case .native(let active?) = owner.target else { return }
        let key = Self.rewindPrefix + active.profileID.uuidString
        VortXSyncManager.suppressHousekeeping { [defaults] in
            if enabled { defaults.set(owner.stamp, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        revision &+= 1
    }

    func postPlayEnabled(for owner: Viewer) -> Bool {
        guard viewer == owner, case .native(let active?) = owner.target else { return false }
        let value = defaults.string(forKey: Self.postPlayPrefix + active.profileID.uuidString)
        return value == nil || value == owner.stamp
    }

    func setPostPlay(_ enabled: Bool, for owner: Viewer) {
        guard viewer == owner, case .native(let active?) = owner.target else { return }
        let key = Self.postPlayPrefix + active.profileID.uuidString
        VortXSyncManager.suppressHousekeeping { [defaults] in
            // Preserve old affirmative stamps and make an explicit Off survive restart.
            defaults.set(enabled ? owner.stamp : "off." + owner.stamp, forKey: key)
        }
        revision &+= 1
    }

    var mask: Mask? {
        guard let viewer else { return nil }
        return Mask(ids: Set(entries(for: viewer).map(\.id)))
    }

    func visible(_ items: [MetaPreview]) -> [MetaPreview] { mask?.visible(items) ?? [] }

    func hide(_ item: MetaPreview, for owner: Viewer) -> Undo? {
        guard viewer == owner, item.type == "movie" || item.type == "series", !item.id.isEmpty else { return nil }
        let existing = entries(for: owner)
        let id = Self.identity(type: item.type, id: item.id)
        let title = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let placeholder = title.isEmpty || title == item.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = Self.label(placeholder ? String(localized: "Untitled") + " · " + id.prefix(6) : title) else { return nil }
        let entry = Entry(id: id, name: name, type: item.type)
        let next = [entry] + existing.prefix(Self.limit - 1)
        guard !existing.contains(where: { $0.id == entry.id }), save(next, for: owner) else { return nil }
        return Undo(viewer: owner, before: existing, after: next, revision: revision)
    }

    func undo(_ action: Undo) -> Bool {
        guard action.revision == revision, entries(for: action.viewer) == action.after else { return false }
        return save(action.before, for: action.viewer)
    }

    func restore(_ entry: Entry, for owner: Viewer, expectedRevision: UInt64) -> Bool {
        guard expectedRevision == revision else { return false }
        let existing = entries(for: owner)
        guard existing.contains(entry) else { return false }
        return save(existing.filter { $0.id != entry.id }, for: owner)
    }

    private func save(_ entries: [Entry], for owner: Viewer) -> Bool {
        guard viewer == owner, let data = try? JSONEncoder().encode(Document(stamp: owner.stamp, entries: entries)),
              data.count <= 96 * 1024 else { return false }
        VortXSyncManager.suppressHousekeeping { [defaults] in
            if entries.isEmpty { defaults.removeObject(forKey: owner.key) }
            else { defaults.set(data, forKey: owner.key) }
        }
        guard viewer == owner, defaults.data(forKey: owner.key) == (entries.isEmpty ? nil : data) else { return false }
        cache = nil
        revision &+= 1
        #if os(tvOS)
        TopShelfSnapshotWriter.recommendationsDidChange()
        #endif
        return true
    }
}
