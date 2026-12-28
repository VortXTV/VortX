import Foundation

/// The UI profile omits maturity limits. Both a preview and a queued write need the
/// acknowledged active record, including its parental and account binding evidence.
enum UnrestrictedProfileAccess {
    static func allows(_ profile: UserProfile, state: VortxJSON, host: VortxJSON) -> Bool {
        !profile.hasPin && allows(profile, state: state, host: host, requiredPIN: nil)
    }

    /// Only admits a local PIN prompt for Main. Other adult-only actions still reject
    /// protected profiles, and a match here does not answer the prompt.
    static func permitsLivePINChallenge(_ profile: UserProfile, state: VortxJSON, host: VortxJSON) -> Bool {
        guard profile.isOwner, let pin = profile.pin, pin.utf8.count == 71, pin.hasPrefix("sha256:"),
              pin.dropFirst(7).allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return false }
        return allows(profile, state: state, host: host, requiredPIN: pin)
    }

    private static func allows(_ profile: UserProfile, state: VortxJSON, host: VortxJSON, requiredPIN: String?) -> Bool {
        let id = profile.id.uuidString
        guard !profile.isKids, !profile.usesOwnAccount,
              let ownerID = host["ownerProfileId"]?.stringValue, UUID(uuidString: ownerID)?.uuidString == ownerID,
              let account = host["scope"]?.stringValue, !account.isEmpty,
              profile.isOwner == (ownerID == id), state["activeProfileId"] == .string(id),
              let records = state["roster"]?["profiles"],
              let owner = records[ownerID], owner["id"] == .string(ownerID),
              owner["owner"] == .bool(true), owner["deleted"] == .bool(false),
              let record = records[id], record["id"] == .string(id), record["deleted"] == .bool(false),
              record["owner"] == .bool(profile.isOwner), record["parental"]?["kids"] == .bool(false),
              (record["pin"] ?? .null) == (requiredPIN.map(VortxJSON.string) ?? .null),
              record["locked"] == nil || record["locked"] == .bool(false),
              record["parental"]?["pin"] == nil || record["parental"]?["pin"] == .null,
              record["parental"]?["locked"] == nil || record["parental"]?["locked"] == .bool(false),
              let binding = try? VortxNativeProfiles.expectedBinding(state: state, profileID: profile.id),
              record["account"] == binding.account else { return false }
        let ceiling = record["parental"]?["maturityCeiling"]
        guard ceiling == nil || ceiling == .null else { return false }
        if let sync = state["nativeSync"] {
            guard sync["scope"] == .string(account), sync["ownerProfileId"] == .string(ownerID) else { return false }
        }
        switch (profile.isOwner, binding.account["kind"], record["addons"]) {
        case (true, .string("local_only"), .string("own")),
             (true, .string("local_only"), .string("share_primary")),
             (false, .string("local_only"), .string("share_primary")):
            return true
        case (false, .string("shared"), .string("share_primary")):
            return binding.account["value"] == .string(ownerID)
        default:
            return false
        }
    }
}

/// A preview contains only choices the destination may inherit. It is never a roster snapshot.
struct ProfilePreferenceCopy: Equatable, Sendable {
    enum Group: Hashable { case appearance, layout, catalogues }
    struct Appearance: Equatable, Sendable {
        let accent: String
        let oled: Bool
        let scale: Double
    }

    /// Start from ordinary profile defaults, never from the live theme or an imported palette.
    static func newDraft() -> UserProfile { UserProfile(name: "", avatar: "🎬") }
    private static let defaultAccent = newDraft().accentID

    /// A protected draft keeps its own explicit choice, but cannot inherit even a known colour.
    /// An absent authorised selection includes the picker, a retired viewer and a signed-out device.
    static func draftAccent(for draft: UserProfile, chosen: String?, source: UserProfile?,
                            authorisedID: UUID?, accents: Set<String>) -> String {
        if let chosen, accents.contains(chosen) { return chosen }
        guard !draft.isKids, !draft.hasPin, let source, source.id == authorisedID,
              !source.hasPin, !source.isKids, !source.usesOwnAccount, source.id != draft.id, accents.contains(source.accentID)
        else { return defaultAccent }
        return source.accentID
    }

    private let sourceID: UUID
    private let accents: Set<String>
    let appearance: Appearance?
    let layout: ProfileDiscoveryPreferences
    let catalogues: HomeCatalogueLayout?
    let rowCount: Int

    init?(source: UserProfile, selectedID: UUID?, authenticated: Bool, accents: Set<String>,
          categories: Set<String>, installedKeys: [String], home: HomeCatalogueLayout?) {
        guard authenticated, selectedID == source.id, !source.hasPin, !source.isKids, !source.usesOwnAccount else { return nil }
        sourceID = source.id
        self.accents = accents
        appearance = accents.contains(source.accentID) && (0.8...1.4).contains(source.textScale)
            ? Appearance(accent: source.accentID, oled: source.oled, scale: source.textScale) : nil
        let prefs = source.discovery
        let hidden = categories.intersection(prefs?.hiddenHubCategories ?? []).sorted()
        layout = .init(hiddenHubCategories: hidden, tabVisibilityCaptured: true,
                       hideLiveTab: prefs?.hideLiveTab ?? false, hideDiscoverTab: prefs?.hideDiscoverTab ?? false,
                       hideLibraryTab: prefs?.hideLibraryTab ?? false, hideSearchTab: prefs?.hideSearchTab ?? false,
                       showCollectionsHome: prefs?.showCollectionsHome ?? true,
                       showCollectionsDiscover: prefs?.showCollectionsDiscover ?? true)
        // Legacy row keys include private transport addresses. Resolve them locally, never
        // assign them to the new profile or its synced discovery register.
        catalogues = home?.rowPresentation(
            installed: installedKeys, hidden: prefs?.hiddenCatalogs ?? [], ranked: prefs?.catalogOrder ?? [])
        rowCount = catalogues == nil ? 0 : Set(installedKeys).count
    }

    func applying(_ groups: Set<Group>, to draft: UserProfile) -> UserProfile? {
        guard !groups.isEmpty else { return draft }
        guard draft.id != sourceID, draft.id != UserProfile.ownerID, !draft.isOwner, !draft.isKids,
              !draft.hasPin, !groups.contains(.catalogues) || (!draft.usesOwnAccount && catalogues != nil)
        else { return nil }
        var result = draft
        if !accents.contains(result.accentID) { result.accentID = Self.defaultAccent }
        if groups.contains(.appearance) {
            guard let appearance else { return nil }
            result.accentID = appearance.accent
            result.oled = appearance.oled
            result.textScale = appearance.scale
        }
        if groups.contains(.layout) { result.discovery = layout }
        return result
    }

    /// Recheck the acknowledged source and the absence of any destination, including tombstones,
    /// in the native write queue. Bridge admission also checks the exact credential and installation.
    static func admits(source: UserProfile, destination: UUID, state: VortxJSON, host: VortxJSON) -> Bool {
        guard UnrestrictedProfileAccess.allows(source, state: state, host: host),
              source.id != destination, destination != UserProfile.ownerID,
              state["roster"]?["profiles"]?[destination.uuidString] == nil,
              host["profiles"]?[destination.uuidString] == nil,
              let profiles = try? VortxNativeProfiles.project(state: state, host: host, baseline: []),
              let current = profiles.first(where: { $0.id == source.id }),
              !current.hasPin, !current.isKids, current.name == source.name,
              current.usesOwnAccount == source.usesOwnAccount, current.isOwner == source.isOwner,
              current.accentID == source.accentID, current.oled == source.oled,
              current.textScale == source.textScale, current.discovery == source.discovery else { return false }
        return true
    }

    /// Write only the fresh, still-inactive layout slot before submitting the single profile
    /// transaction. A rejected save removes just our own bytes, never a superseding write.
    @MainActor
    func create(_ draft: UserProfile, groups: Set<Group>, account: String, defaults: UserDefaults = .standard,
                current: () -> Bool, commit: (UserProfile) async throws -> Void) async -> Bool {
        guard !groups.isEmpty, !Task.isCancelled, current(), let profile = applying(groups, to: draft) else { return false }
        let key = HomeCatalogueLayout.storageKey(account: account, profile: draft.id)
        guard defaults.object(forKey: key) == nil else { return false }
        var staged: Data?
        var acknowledged = false
        defer {
            if !acknowledged, let staged, defaults.data(forKey: key) == staged {
                defaults.removeObject(forKey: key)
            }
        }
        if groups.contains(.catalogues) {
            guard let catalogues, let data = try? catalogues.encoded() else { return false }
            staged = data
            defaults.set(data, forKey: key)
            guard defaults.data(forKey: key) == data else { return false }
        }
        guard !Task.isCancelled, current() else { return false }
        do {
            try await commit(profile)
            acknowledged = true
            return !Task.isCancelled && (staged == nil || defaults.data(forKey: key) == staged)
        } catch { return false }
    }
}
