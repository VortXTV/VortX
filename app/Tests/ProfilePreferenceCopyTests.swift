import Foundation

private final class RejectedWrite: UserDefaults {
    override func set(_ value: Any?, forKey defaultName: String) {}
}

@main
enum ProfilePreferenceCopyTests {
    @MainActor static func main() async throws {
        let suite = "PreferenceCopyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = "https://example.invalid/secret|movie|one"
        let second = "https://example.invalid/secret|series|two"
        let third = "https://example.invalid/secret|movie|three"
        let keys = [first, second, third]
        let rows = keys.map(HomeCatalogueLayout.catalogue)
        let discovery = ProfileDiscoveryPreferences(
            hiddenCatalogs: [second, "unknown"], catalogOrder: [second, third, first, second],
            hiddenHubCategories: ["genre:Drama", "secret", "genre:Drama"],
            regionOverride: "GB", filtersData: Data("secret".utf8), selectedProviders: [12], providerOrder: [12],
            tabVisibilityCaptured: true, hideLiveTab: true, hideLibraryTab: true, showCollectionsHome: false,
            continueWatchingSource: "trakt", continueWatchingWindow: "80")
        let source = UserProfile(name: "Source", avatar: "S", accentID: "rose", oled: true, textScale: 1.2,
            email: "secret", isOwner: true, familyEdit: true, discovery: discovery,
            disabledAddons: [first], addonPreferences: .init(disabledAddonURLsOverride: [first]))
        let draft = UserProfile(name: "New", avatar: "N", accentID: "ocean")
        var home = HomeCatalogueLayout()
        let folder = home.createFolder("secret")!
        home.place(rows[0], in: folder)
        home.visibility[folder] = false
        home.pins[rows[2]] = true
        home.setGenre(.init(value: "Drama", source: rows[1]), for: rows[2])
        home.watching.recent = true
        let sourceKey = HomeCatalogueLayout.storageKey(account: suite, profile: source.id)
        let targetKey = HomeCatalogueLayout.storageKey(account: suite, profile: draft.id)
        defaults.set(try home.encoded(), forKey: sourceKey)
        func preview(_ profile: UserProfile, active: UUID? = nil, authenticated: Bool = true) -> ProfilePreferenceCopy? {
            .init(source: profile, selectedID: active ?? source.id, authenticated: authenticated,
                  accents: ["rose", "ocean", "ember"], categories: ["genre:Drama"], installedKeys: keys, home: home)
        }
        precondition(preview(source, authenticated: false) == nil && preview(source, active: UUID()) == nil)
        var restricted = source
        restricted.isKids = true
        precondition(preview(restricted) == nil)
        restricted.isKids = false
        restricted.pin = "1234"
        precondition(preview(restricted) == nil)
        restricted.pin = nil
        restricted.accentID = "secret"
        precondition(preview(restricted)?.appearance == nil)
        restricted = source
        restricted.usesOwnAccount = true
        precondition(preview(restricted)?.catalogues == nil)
        let copy = preview(source)!
        var unsafe = draft
        unsafe.accentID = "https://example.invalid/secret"
        let safeAccent = UserProfile(name: "", avatar: "🎬").accentID
        let rejectedAccent = copy.applying([.layout], to: unsafe)?.accentID == safeAccent
        for path in ["SourcesShared/ProfilesView.swift", "SourcesTV/SettingsView.swift", "SourcesiOS/iOSSettingsView.swift"] {
            let entry = try String(contentsOfFile: "app/" + path, encoding: .utf8)
            precondition(entry.contains("= ProfilePreferenceCopy.newDraft()"))
            precondition(!entry.contains(#"UserProfile(name: "", avatar: "🎬", accentID: theme.accentID)"#))
        }
        let fresh = ProfilePreferenceCopy.newDraft()
        precondition(fresh.id != ProfilePreferenceCopy.newDraft().id && fresh.accentID == safeAccent)
        func colour(_ viewer: UserProfile, _ destination: UserProfile, _ selected: UUID?, _ chosen: String? = nil) -> String {
            ProfilePreferenceCopy.draftAccent(for: destination, chosen: chosen, source: viewer,
                authorisedID: selected, accents: ["rose", "ocean", "ember"])
        }
        precondition(colour(source, fresh, source.id) == "rose")
        precondition(colour(source, fresh, nil) == safeAccent && colour(source, fresh, UUID()) == safeAccent)
        var protectedSource = source
        protectedSource.accentID = unsafe.accentID
        precondition(colour(protectedSource, fresh, source.id) == safeAccent)
        protectedSource = source
        protectedSource.isKids = true
        precondition(colour(protectedSource, fresh, source.id) == safeAccent)
        protectedSource.isKids = false
        protectedSource.pin = "1234"
        precondition(colour(protectedSource, fresh, source.id) == safeAccent)
        var protectedDraft = fresh
        protectedDraft.isKids = true
        precondition(colour(source, protectedDraft, source.id) == safeAccent)
        protectedDraft.isKids = false
        protectedDraft.pin = "1234"
        precondition(colour(source, protectedDraft, source.id) == safeAccent)
        precondition(colour(source, protectedDraft, source.id, "ocean") == "ocean")
        precondition(colour(source, protectedDraft, source.id, "secret") == safeAccent)
        var separate = draft
        separate.usesOwnAccount = true
        precondition(copy.applying([.catalogues], to: separate) == nil)
        precondition(copy.applying([.layout], to: separate)?.usesOwnAccount == true)
        precondition(copy.applying([], to: draft) == draft)
        precondition(copy.applying([.layout], to: source) == nil)
        var child = draft
        child.isKids = true
        precondition(copy.applying([.layout], to: child) == nil)
        child.isKids = false
        child.pin = "1234"
        precondition(copy.applying([.appearance], to: child) == nil)
        let look = copy.applying([.appearance], to: draft)!
        precondition(look.accentID == "rose" && look.oled && look.textScale == 1.2 && look.discovery == nil)
        let tabs = copy.applying([.layout], to: draft)!
        precondition(tabs.accentID == "ocean" && tabs.discovery?.hiddenHubCategories == ["genre:Drama"])
        precondition(tabs.discovery?.hideLiveTab == true && tabs.discovery?.showCollectionsHome == false)
        precondition(tabs.discovery?.providerOrder == nil && tabs.discovery?.selectedProviders == nil)
        precondition(tabs.discovery?.catalogOrder == nil && tabs.discovery?.hiddenCatalogs == nil)
        precondition(tabs.discovery?.continueWatchingSource == nil && tabs.discovery?.filtersData == nil)
        precondition(tabs.discovery?.regionOverride == nil && tabs.playback == nil && tabs.email == nil)
        precondition(!tabs.familyEdit && !tabs.isOwner && tabs.disabledAddons == nil && tabs.addonPreferences == draft.addonPreferences)
        precondition(tabs.id == draft.id && tabs.name == draft.name && tabs.avatar == draft.avatar)
        precondition(copy.applying([.catalogues], to: draft) == draft)
        let allowed = copy.catalogues!
        precondition(allowed.ordered(rows) == [rows[2], rows[0], rows[1]])
        precondition(!allowed.visible(rows[1]) && !allowed.visible(rows[0]) && allowed.visible(rows[2]))
        precondition(allowed.folders.isEmpty && allowed.members.isEmpty && allowed.genres.isEmpty && !allowed.watching.recent)
        let encoded = try allowed.encoded()
        precondition(!String(decoding: encoded, as: UTF8.self).contains("secret"))
        let rawDiscovery = try JSONDecoder().decode(VortxJSON.self, from: JSONEncoder().encode(discovery))
        let id = source.id.uuidString
        let host: VortxJSON = .object(["scope": .string(suite), "ownerProfileId": .string(id),
            "profiles": .object([id: .object(["fields": .object([
            "discovery": .object(["value": rawDiscovery])])])])])
        func snapshot(kids: Bool = false, pin: VortxJSON = .null, occupied: Bool = false,
                      ceiling: VortxJSON? = nil, missingKids: Bool = false, mode: String = "local_only",
                      grant: String = "own", matchingID: Bool = true, deleted: Bool = false, locked: Bool = false,
                      parentalPin: VortxJSON = .null, parentalLock: VortxJSON = .bool(false)) -> VortxJSON {
            var parental: [String: VortxJSON] = ["kids": .bool(kids)]
            parental["locked"] = parentalLock
            parental["pin"] = parentalPin
            if missingKids { parental.removeValue(forKey: "kids") }
            if let ceiling { parental["maturityCeiling"] = ceiling }
            var roster: [String: VortxJSON] = [id: .object([
                "id": .string(matchingID ? id : draft.id.uuidString), "deleted": .bool(deleted),
                "name": .string(source.name), "owner": .bool(true), "pin": pin, "locked": .bool(locked), "addons": .string(grant),
                "parental": .object(parental), "account": .object(["kind": .string(mode)]),
                "settings": .object(["accent": .string("rose"), "oled": .bool(true), "textScale": .integer(1200)])
            ])]
            if occupied { roster[draft.id.uuidString] = .object(["deleted": .bool(true)]) }
            return .object(["activeProfileId": .string(id), "roster": .object(["profiles": .object(roster)])])
        }
        func admits(_ state: VortxJSON, _ fields: VortxJSON) -> Bool {
            ProfilePreferenceCopy.admits(source: source, destination: draft.id, state: state, host: fields)
        }
        precondition(admits(snapshot(), host))
        precondition(admits(snapshot(ceiling: .null), host))
        let forbidden = [snapshot(locked: true), snapshot(parentalPin: .string("set")),
                         snapshot(parentalLock: .bool(true)), snapshot(parentalLock: .integer(0)), snapshot(ceiling: .string("PG")), snapshot(ceiling: .bool(false)), snapshot(missingKids: true),
                         snapshot(mode: "pending_own"), snapshot(mode: "shared"), snapshot(mode: "own"),
                         snapshot(grant: "unverified"), snapshot(matchingID: false), snapshot(deleted: true)]
        guard !forbidden.contains(where: { admits($0, host) }) else {
            print("FAIL admitted restricted, malformed or mismatched active profile")
            exit(1)
        }
        var main = source
        let digest = "sha256:" + String(repeating: "a", count: 64)
        main.pin = digest
        let pinned = snapshot(pin: .string(digest))
        precondition(UnrestrictedProfileAccess.permitsLivePINChallenge(main, state: pinned, host: host))
        precondition(!UnrestrictedProfileAccess.allows(main, state: pinned, host: host))
        for denied in [snapshot(), snapshot(pin: .string("invalid")), snapshot(kids: true, pin: .string(digest)),
                       snapshot(pin: .string(digest), ceiling: .string("PG")),
                       snapshot(pin: .string(digest), locked: true), snapshot(pin: .string(digest), deleted: true),
                       snapshot(pin: .string(digest), parentalLock: .bool(true)),
                       snapshot(pin: .string(digest), parentalPin: .string(digest))] {
            precondition(!UnrestrictedProfileAccess.permitsLivePINChallenge(main, state: denied, host: host))
        }
        main.isOwner = false
        precondition(!UnrestrictedProfileAccess.permitsLivePINChallenge(main, state: pinned, host: host))
        print("PASS Live PIN challenge checks the acknowledged owner, PIN and all parental restrictions")
        let preview = AdultPreviewFixture()
        let target = preview.install(source, state: snapshot(ceiling: .null), host: host, scope: suite)
        precondition(preview.isUnrestrictedActiveAdult(target))
        for denied in forbidden + [snapshot(kids: true), snapshot(pin: .string("locked"))] {
            preview.facade.state = denied
            precondition(!preview.isUnrestrictedActiveAdult(target))
            let selectedID = preview.isUnrestrictedActiveAdult(target) ? source.id : nil
            precondition(colour(source, fresh, selectedID) == safeAccent)
        }
        preview.facade.state = snapshot(ceiling: .null)
        ProfileStore.shared.needsPicker = true
        precondition(!preview.isUnrestrictedActiveAdult(target))
        ProfileStore.shared.needsPicker = false
        preview.facade.generation = UUID()
        precondition(!preview.isUnrestrictedActiveAdult(target))
        let changedAccount = preview.install(source, state: snapshot(ceiling: .null), host: host, scope: "different")
        precondition(!preview.isUnrestrictedActiveAdult(changedAccount))

        let member = UserProfile(name: "Member", avatar: "M")
        let memberID = member.id.uuidString
        func shared(_ grant: String, owner: String, bindingKind: String = "shared") -> VortxJSON {
            let account: VortxJSON = .object(["kind": .string("shared"), "value": .string(owner)])
            let expected = bindingKind == "shared" ? account : .object(["kind": .string(bindingKind)])
            let activeBinding: VortxJSON = .object(["account": expected, "transactionId": .null, "revision": .integer(0)])
            let record: VortxJSON = .object(["id": .string(memberID), "owner": .bool(false), "name": .string(member.name),
                "deleted": .bool(false), "account": account, "addons": .string(grant),
                "parental": .object(["kids": .bool(false)]), "pin": .null])
            let ownerRecord = snapshot(ceiling: .null)["roster"]!["profiles"]![id]!
            return .object(["activeProfileId": .string(memberID),
                "roster": .object(["profiles": .object([id: ownerRecord, memberID: record])]),
                "nativeSync": .object(["scope": .string(suite), "ownerProfileId": .string(id),
                    "accountSlots": .object([memberID: .object(["activeBinding": activeBinding])])])])
        }
        let sharedState = shared("share_primary", owner: id)
        let memberTarget = preview.install(member, state: sharedState, host: host, scope: suite)
        precondition(preview.isUnrestrictedActiveAdult(memberTarget))
        precondition(ProfilePreferenceCopy.admits(source: member, destination: draft.id, state: sharedState, host: host))
        for denied in [shared("own", owner: id), shared("share_primary", owner: UUID().uuidString),
                       shared("share_primary", owner: id, bindingKind: "pending_own")] {
            preview.facade.state = denied
            precondition(!preview.isUnrestrictedActiveAdult(memberTarget))
            precondition(!ProfilePreferenceCopy.admits(source: member, destination: draft.id, state: denied, host: host))
        }
        print("PASS live preview and queue share the active adult, maturity, PIN, owner, shared grant and credential checks")
        precondition(!admits(snapshot(kids: true), host) && !admits(snapshot(pin: .string("locked")), host))
        precondition(!admits(snapshot(occupied: true), host) && !admits(snapshot(), .object([:])))
        precondition(!admits(.object([:]), host))
        var locked = source
        locked.pin = "1234"
        guard !ProfilePreferenceCopy.admits(source: locked, destination: draft.id, state: snapshot(), host: host) else {
            print("FAIL queued copy accepted a locked source")
            exit(1)
        }
        var saves = 0
        let all: Set<ProfilePreferenceCopy.Group> = [.appearance, .layout, .catalogues]
        let stale = await copy.create(draft, groups: all, account: suite, defaults: defaults, current: { false }) { _ in
            preconditionFailure("retired")
        }
        precondition(!stale && defaults.object(forKey: targetKey) == nil)
        let refused = await copy.create(draft, groups: all, account: suite, defaults: RejectedWrite(suiteName: suite)!,
                                        current: { true }) { _ in preconditionFailure("local write rejected") }
        precondition(!refused && defaults.object(forKey: targetKey) == nil)
        var checks = 0
        let retired = await copy.create(draft, groups: all, account: suite, defaults: defaults, current: {
            checks += 1
            return checks == 1
        }) { _ in preconditionFailure("source retired after staging") }
        precondition(!retired && checks == 2 && defaults.object(forKey: targetKey) == nil)
        let failed = await copy.create(draft, groups: all, account: suite, defaults: defaults, current: { true }) { _ in
            precondition(defaults.data(forKey: targetKey).flatMap(HomeCatalogueLayout.read) == allowed)
            saves += 1
            throw CocoaError(.fileWriteUnknown)
        }
        precondition(!failed && saves == 1 && defaults.object(forKey: targetKey) == nil)
        let replaced = await copy.create(draft, groups: all, account: suite, defaults: defaults, current: { true }) { _ in
            defaults.set("existing", forKey: targetKey)
            throw CocoaError(.fileWriteUnknown)
        }
        precondition(!replaced && defaults.string(forKey: targetKey) == "existing")
        let existing = await copy.create(draft, groups: all, account: suite, defaults: defaults, current: { true }) { _ in
            preconditionFailure("existing profile")
        }
        precondition(!existing && defaults.string(forKey: targetKey) == "existing")
        let staleLayout = await copy.create(draft, groups: [.appearance], account: suite, defaults: defaults, current: { true }) { _ in }
        guard rejectedAccent, !staleLayout else {
            print("FAIL layout-only validated inherited accent = \(rejectedAccent), appearance-only refused occupied layout = \(!staleLayout)")
            exit(1)
        }
        defaults.removeObject(forKey: targetKey)
        var stored: Data?
        let saved = await copy.create(draft, groups: all, account: suite, defaults: defaults, current: { true }) { submitted in
            stored = try JSONEncoder().encode(submitted)
            saves += 1
        }
        precondition(saved && saves == 2)
        let restored = try JSONDecoder().decode(UserProfile.self, from: stored!)
        precondition(restored == copy.applying(all, to: draft))
        let request = try VortxNativeProfiles.AccountRebindRequest.initial(
            scope: suite, ownerProfileID: id, transactionID: UUID().uuidString, target: .shared)
        let (actions, edit) = try VortxNativeProfiles.mutation(restored, previous: nil, ownerID: id, rebind: request)
        precondition(actions.map { $0["type"] } == [.string("add_profile"), .string("patch_profile"), .string("rebind_profile_account")])
        precondition(edit.profileID == draft.id.uuidString)
        let wire = try JSONEncoder().encode(VortxJSON.object(edit.fields))
        precondition(!String(decoding: wire, as: UTF8.self).contains("secret"))
        let fields = edit.fields.mapValues { VortxJSON.object(["value": $0]) }
        let edits = actions[1]["edits"]!.array!
        func patch(_ field: String) -> VortxJSON { edits.first { $0["field"] == .string(field) }!["value"]! }
        precondition(!edits.contains { $0["field"] == .string("pin") })
        let record: VortxJSON = .object(["name": patch("name"), "owner": .bool(false), "pin": .null,
            "account": .object(["kind": .string("shared"), "value": .string(id)]),
            "parental": .object(["kids": patch("kids"), "familyEdit": patch("familyEdit")]),
            "settings": .object(["accent": patch("accent"), "oled": patch("oled"), "textScale": patch("textScale")])])
        let destinationID = draft.id.uuidString
        let projected = try VortxNativeProfiles.project(
            state: .object(["roster": .object(["profiles": .object([destinationID: record])])]),
            host: .object(["profiles": .object([destinationID: .object(["fields": .object(fields)])])]), baseline: []).first!
        precondition(projected.id == draft.id && projected.accentID == "rose" && projected.oled && projected.textScale == 1.2)
        precondition(projected.discovery == tabs.discovery && !projected.familyEdit && projected.avatar == "N")
        ProfileDiscoveryPreferencesStore.apply(source.discovery, resetUnset: true, to: defaults)
        ProfileDiscoveryPreferencesStore.apply(projected.discovery, resetUnset: true, to: defaults)
        let flattened = ProfileDiscoveryPreferencesStore.capture(from: defaults)
        precondition(flattened.hideLibraryTab == true && flattened.hideLiveTab == true && flattened.showCollectionsHome == false)
        precondition(flattened.catalogOrder == [] && flattened.hiddenCatalogs == [] && flattened.continueWatchingSource == "local")
        precondition(defaults.data(forKey: targetKey).flatMap(HomeCatalogueLayout.read) == allowed)
        ProfileDiscoveryPreferencesStore.apply(source.discovery, resetUnset: true, to: defaults)
        precondition(ProfileDiscoveryPreferencesStore.capture(from: defaults).catalogOrder == discovery.catalogOrder)
        precondition(defaults.data(forKey: sourceKey).flatMap(HomeCatalogueLayout.read) == home)
        print("PASS selective creation, authority, protected defaults, accent validation, private fields, occupied slots, local row order and visibility, failed writes and profile switching")
    }
}


// Exercise the production Bridge predicate against a synthetic, replaceable local publication.
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    var active: UserProfile?
    var needsPicker = false
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
    func nativePreferenceProjectionMatches(_ target: PlaybackMutationTarget) -> Bool { active != nil }
}

enum PlaybackMutationTarget {
    enum Scope { case account, signedOut }
    struct Credential { let scope: Scope; let namespace: String }
    struct Binding { let profileID: UUID; let credential: Credential; let accountGeneration: UUID? }
    case native(Binding?)
}

@MainActor final class AdultPreviewFixture {
    struct Scope: Equatable { let account: String; let ownerProfileID: String }
    struct Registry: Equatable { let scope: Scope; let profileID: String }
    final class Facade {
        var registryBinding: Registry?
        var viewerBinding: Registry? { registryBinding }
        var generation = UUID()
        var state = VortxJSON.null
        var host = VortxJSON.null
        func profileSnapshot() -> (state: VortxJSON, host: VortxJSON, generation: UUID)? { (state, host, generation) }
    }
    var enginePublicationBlocked = false
    let facade = Facade()
    func nativeViewerBinding(_ target: PlaybackMutationTarget) -> (Facade, UUID)? { nativePlaybackBinding(target) }
    func nativePlaybackBinding(_ target: PlaybackMutationTarget) -> (Facade, UUID)? {
        guard case .native(let binding?) = target else { return nil }
        return (facade, binding.profileID)
    }
    func install(_ profile: UserProfile, state: VortxJSON, host: VortxJSON, scope: String) -> PlaybackMutationTarget {
        facade.registryBinding = Registry(scope: Scope(account: scope, ownerProfileID: host["ownerProfileId"]!.stringValue!),
                                          profileID: profile.id.uuidString)
        facade.state = state
        facade.host = host
        ProfileStore.shared.active = profile
        return .native(.init(profileID: profile.id, credential: .init(scope: .account, namespace: scope),
                             accountGeneration: facade.generation))
    }
}
