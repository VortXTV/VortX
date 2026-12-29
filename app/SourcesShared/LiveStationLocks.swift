import SwiftUI

/// Only the owner may edit the policy. Every viewer of the installation, including
/// Kids, gets the same filtered inventory. No profile ID alone identifies an account.
@MainActor final class LiveStationPrivacy: ObservableObject {
    static let shared = LiveStationPrivacy()
    @Published private(set) var revision = UUID()
    private var published: LiveStationMembership?
    private var viewer: LiveStationAccess?
    var previous: LiveStationMembership? { viewer?.isCurrent == true ? published : nil }
    private var policyRevision: UUID?

    /// Invalidate stale selections and artwork only if the effective lock changed.
    func publish(_ membership: LiveStationMembership) -> Bool {
        let policy = LiveTVPreferences.shared.protectionRevision
        viewer = membership.restricted ? LiveStationAccess() : nil
        guard published != membership || policyRevision != policy else { return false }
        let changed = published?.restricted == true || membership.restricted
        published = membership
        policyRevision = policy
        if changed { revision = UUID() }
        return changed
    }

    private static var cached: (owner: String, revision: UUID, value: LiveStationProtection?)?

    static var owner: String? {
        guard let scope = CoreBridge.shared.nativeRegistryBinding?.scope, !scope.account.isEmpty,
              UUID(uuidString: scope.ownerProfileID) != nil else { return nil }
        return LiveGuideChannel.digest(scope.account + "." + scope.ownerProfileID)
    }

    static var current: LiveStationProtection? {
        guard let owner else { return nil }
        let live = LiveTVPreferences.shared
        if let cached, cached.owner == owner, cached.revision == live.layoutRevision { return cached.value }
        let value = live.protection(owner: owner)
        cached = (owner, live.layoutRevision, value)
        return value
    }

    static var settingsLocked: Bool { current?.settingsLocked != false }
    static var restrictsListings: Bool { current?.restrictsListings != false }

    static var membership: LiveStationMembership {
        let policy = current
        guard policy?.restrictsListings == true else { return .init(policy: policy) }
        return LiveStationAccess().catalogue?.visible.membership ??
            .init(policy: policy, installed: CoreBridge.shared.addons, previous: shared.previous)
    }

    /// A provider can mark the title, an episode or a trailer as a live listing.
    static func permitsTrailer(_ item: CoreMetaItem) -> Bool {
        !item.indicatesLive && !LiveTypes.contains(item.type) &&
            item.trailerStreams?.contains(where: { $0.indicatesLive || LiveTypes.contains($0.declaredType ?? "") }) != true
    }

    /// Also check the exact manifest that produced this metadata endpoint.
    static func permitsPreview(_ item: CoreMetaItem, endpoint: URL) -> Bool {
        guard permitsTrailer(item) else { return false }
        let rules = membership
        return rules.permitsPreview(id: item.id, type: item.type, endpoint: endpoint) { base in
            rules.permitsMetadata(item, from: base)
        }
    }

    static func permitsArtwork(_ data: Data, id: String, type: String, endpoint: URL) async -> Bool {
        let evidence = await Task.detached(priority: .utility) { LivePreviewEvidence.decode(data) }.value
        guard !Task.isCancelled, let evidence, !evidence.marked,
              evidence.id == nil || evidence.id?.utf8.elementsEqual(id.utf8) == true,
              evidence.type == nil || evidence.type == type else { return false }
        let rules = membership
        return rules.permitsPreview(id: id, type: type, endpoint: endpoint) { base in
            !evidence.aliases.contains { rules.withholds($0, from: base) }
        }
    }

    static func permitsLookup(type: String, id: String, provider: String?) -> Bool {
        guard LiveTypes.contains(type), restrictsListings else { return true }
        return LiveStationAccess().catalogue?.visible.permitsLookup(type: type, id: id, provider: provider) == true
    }

    static func permitsDetail(type: String, id: String, page: LiveChannelDestination?, scheduled: Bool = false,
                              metadata: CoreMetaItem? = nil, from source: @autoclosure () -> String? = nil) -> Bool {
        guard restrictsListings else { return true }
        if !LiveTypes.contains(type), !scheduled {
            guard let metadata else { return true }
            guard !LiveTypes.contains(metadata.type), !metadata.indicatesLive else { return false }
            let rules = membership
            guard let source = source() else { return !rules.withholds(id) && !rules.withholds(metadata.id) }
            return !rules.withholds(id, from: source) && rules.permitsMetadata(metadata, from: source)
        }
        guard let page, page.provider != nil, page.isCurrent else { return false }
        return page.channel.type.utf8.elementsEqual(type.utf8) && page.channel.id.utf8.elementsEqual(id.utf8)
    }

    static func isLive(_ addon: CoreDescriptor) -> Bool {
        isConverter(addon.transportUrl) || addon.manifest.catalogs.contains { LiveTypes.contains($0.type) } ||
            addon.manifest.types?.contains(where: LiveTypes.contains) == true ||
            addon.manifest.resources?.contains { $0.types?.contains(where: LiveTypes.contains) == true } == true
    }

    static func isConverter(_ address: String) -> Bool {
        URL(string: address)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "iptv.vortx.tv"
    }

    static func isLive(_ manifest: [String: Any], address: String) -> Bool {
        if isConverter(address) { return true }
        func declaresLive(_ value: Any?) -> Bool {
            (value as? [Any])?.contains { LiveTypes.contains($0 as? String ?? "") } == true
        }
        if declaresLive(manifest["types"]) { return true }
        if (manifest["catalogs"] as? [Any])?.contains(where: {
            LiveTypes.contains(($0 as? [String: Any])?["type"] as? String ?? "")
        }) == true { return true }
        return (manifest["resources"] as? [Any])?.contains {
            declaresLive(($0 as? [String: Any])?["types"])
        } == true
    }
}

/// An original Main selection, signed-in account, registry, policy revision and screen.
/// Only the scoped editor may read protected names. Playback never consults an approval.
@MainActor final class LivePINRequest: Identifiable {
    let id = UUID()
    let route: LivePINSession.Route
    let previous: LiveStationProtection?
    private let session: LivePINSession
    private let target: PlaybackMutationTarget
    private let storedPIN: String
    private let selection: UInt64
    private let catalogueID: UUID?
    private let original: LivePINSession.Context
    private let inventoryCurrent: () -> Bool
    private static var attempts: [String: LivePINAttempts] = [:]
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init?(_ route: LivePINSession.Route, inventoryCurrent: @escaping () -> Bool = { true }) {
        let core = CoreBridge.shared
        let target = PlaybackMutationTarget.capture(core: core)
        let live = LiveTVPreferences.shared
        guard let profile = ProfileStore.shared.active, let pin = profile.pin,
              core.canChallengeLiveOwner(target), let owner = LiveStationPrivacy.owner,
              let registry = core.nativeRegistryBinding, inventoryCurrent() else { return nil }
        if case .playlist(let playlist) = route {
            let access = LiveStationAccess()
            guard LiveStationPrivacy.current != nil, !core.playerActive, access.allowsAlternatives,
                  LiveStationIndex.shared.lockChoices(access).contains(playlist) else { return nil }
            catalogueID = access.catalogue?.id
        } else { catalogueID = nil }
        self.target = target
        self.route = route
        self.inventoryCurrent = inventoryCurrent
        selection = ContinueWatchingPreferences.selectionEpoch
        storedPIN = pin
        previous = LiveStationPrivacy.current
        original = .init(owner: owner, viewer: profile.id, registry: registry.generation,
                         lifetime: live.binding, revision: live.layoutRevision, route: route)
        session = LivePINSession(context: original, now: Self.now)
    }

    var isCurrent: Bool { stillCurrent(afterConfirmedRemoval: false) }

    // A confirmed removal rotates the registry. Only the exact acknowledged
    // transition may complete, with all other approval checks still in force.
    var permitsConfirmedRemoval: Bool {
        route == .settings && session.permits(original, now: Self.now) && stillCurrent(afterConfirmedRemoval: true)
    }

    private func stillCurrent(afterConfirmedRemoval: Bool) -> Bool {
        let core = CoreBridge.shared
        let live = LiveTVPreferences.shared
        guard inventoryCurrent(), original.owner == LiveStationPrivacy.owner,
              afterConfirmedRemoval || original.registry == core.nativeRegistryBinding?.generation,
              original.revision == live.layoutRevision, original.lifetime == live.binding,
              selection == ContinueWatchingPreferences.selectionEpoch,
              ProfileStore.shared.activeID == original.viewer, ProfileStore.shared.active?.pin == storedPIN,
              core.canChallengeLiveOwner(target) else { return false }
        if case .playlist = route {
            let access = LiveStationAccess()
            return !core.playerActive && access.allowsAlternatives && access.catalogue?.id == catalogueID
        }
        return true
    }

    var coolingDown: Bool { (Self.attempts[original.owner]?.retryAt ?? 0) > Self.now }

    func verify(_ input: String) -> Bool {
        guard input.count == 4, input.allSatisfy(\.isNumber), isCurrent,
              let profile = ProfileStore.shared.active else { return false }
        let now = Self.now
        return session.verify(original, now: now) {
            Self.attempts[original.owner, default: .init()].verify(at: now) { profile.pinMatches(input) }
        } && isCurrent
    }

    func permits(_ route: LivePINSession.Route) -> Bool {
        route == self.route && session.permits(original, now: Self.now) && isCurrent
    }

    func revoke() { session.revoke() }

    func save(_ playlist: LiveStationProtection.Playlist, for key: String) -> Bool {
        guard var rules = previous, permits(.playlist(key)) else { return false }
        rules.playlists[key] = playlist.empty ? nil : playlist
        return commit(rules)
    }

    func setSettingsLock(_ locked: Bool) -> Bool {
        guard permits(.settings), var rules = previous else { return false }
        rules.settingsLocked = locked
        return commit(rules)
    }

    func resetDamagedPolicy() -> Bool {
        guard permits(.settings), previous == nil else { return false }
        return commit(.init())
    }

    private func commit(_ next: LiveStationProtection) -> Bool {
        let saved = LiveTVPreferences.shared.saveProtection(next, replacing: previous,
            owner: original.owner, current: { permits(route) })
        CoreBridge.shared.refreshLiveProtection()
        session.revoke()
        return saved
    }
}

struct LiveOwnerGate<Editor: View>: View {
    let request: LivePINRequest
    @ViewBuilder let editor: () -> Editor
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @State private var approved = false
    @State private var mounted = false
    @State private var wrong = false
    @State private var input = ""
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var spokenFocus: Bool

    var body: some View {
        Group {
            if phase != .active || !request.isCurrent || (approved && !request.permits(request.route)) {
                VStack(spacing: Theme.Space.md) {
                    Text("Live TV approval has expired. Open the controls again.")
                    Button("Done") { close() }
                }
            } else if approved {
                editor()
            } else {
                ScrollView {
                    VStack(spacing: Theme.Space.md) {
                        Text("Enter the Main profile PIN").font(Theme.Typography.sectionTitle)
                            .accessibilityAddTraits(.isHeader)
                        SecureField("PIN", text: $input)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                            .padding(Theme.Space.sm)
                            .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                            .focused($focused).accessibilityFocused($spokenFocus)
                            .accessibilityLabel("Enter your four-digit PIN")
                            .onSubmit(submitPIN)
                            .onValueChange(of: input) { _ in
                                input = String(input.filter(\.isNumber).prefix(4))
                            }
                        if wrong {
                            let feedback: LocalizedStringKey = request.coolingDown ? "Too many attempts. Wait 30 seconds and try again." : "Wrong PIN"
                            Text(feedback).font(Theme.Typography.label)
                        }
                        Button("Unlock", action: submitPIN)
                            .buttonStyle(PrimaryActionStyle())
                            .disabled(input.count != 4)
                        Button("Cancel") { close() }.buttonStyle(ChipButtonStyle(selected: false))
                    }
                    .frame(maxWidth: 460)
                    .padding(Theme.Space.md)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 620, minHeight: 450, idealHeight: 630)
        #endif
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear { mounted = true; focused = true; spokenFocus = true }
        .onDisappear { mounted = false; request.revoke(); input = "" }
        .onValueChange(of: phase) { if $0 != .active { close() } }
        .task(id: approved) {
            do { try await Task.sleep(nanoseconds: 120_000_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            close()
        }
        #if os(tvOS) || os(macOS)
        .onExitCommand { close() }
        #endif
    }

    private func submitPIN() {
        guard mounted, !approved, phase == .active, input.count == 4 else { return }
        approved = request.verify(input)
        input = ""
        wrong = !approved
        focused = !approved
    }

    private func close() {
        mounted = false
        request.revoke()
        input = ""
        dismiss()
    }
}

struct LiveStationLockButton: View {
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var challenge: LivePINRequest?
    @State private var playlists: [String] = []
    @State private var choosing = false
    @State private var unavailable = false

    var body: some View {
        if profiles.active?.isOwner == true {
            Button {
                playlists = LiveStationIndex.shared.lockChoices(LiveStationAccess())
                if playlists.count == 1, let first = playlists.first { begin(first) }
                else if !playlists.isEmpty { choosing = true }
                else { unavailable = true }
            } label: { Label("Channel locks", systemImage: "lock") }
            .buttonStyle(ChipButtonStyle(selected: false))
            .accessibilityIdentifier("live.channelLocks")
            .confirmationDialog("Choose a playlist", isPresented: $choosing, titleVisibility: .visible) {
                ForEach(Array(playlists.enumerated()), id: \.element) { index, key in
                    Button("Playlist \(index + 1)") { begin(key) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $challenge) { request in
                LiveOwnerGate(request: request) {
                    if case .playlist(let key) = request.route,
                       let playlist = LiveStationIndex.shared.lockEditor(request, playlist: key) {
                        LiveStationLockEditor(request: request, playlist: playlist)
                    } else {
                        VStack(spacing: Theme.Space.md) {
                            Text("The channel list has changed. Open Live TV to choose a channel.")
                            Button("Done") { challenge = nil }
                        }
                    }
                }
            }
            .alert("Set a PIN for Main in Profiles, then open Live TV when playback has stopped and your playlists have loaded.", isPresented: $unavailable) {
                Button("Done", role: .cancel) {}
            }
        }
    }

    private func begin(_ key: String) {
        challenge = LivePINRequest(.playlist(key))
        unavailable = challenge == nil
    }
}

private struct LiveStationLockEditor: View {
    let request: LivePINRequest
    let playlist: LiveStationCatalogue.Playlist
    @Environment(\.dismiss) private var dismiss
    private let lockKeys: [String: String]
    @State private var draft: LiveStationProtection.Playlist
    @State private var groups = true
    @State private var query = ""
    @State private var failed = false
    @FocusState private var first: Bool

    init(request: LivePINRequest, playlist: LiveStationCatalogue.Playlist) {
        self.request = request
        self.playlist = playlist
        let keys = Dictionary(uniqueKeysWithValues: playlist.stations.map { ($0.id, $0.channel.lockKey) })
        lockKeys = keys
        var initial = request.previous?.playlists[playlist.id] ?? .init()
        for group in playlist.groups where initial.groups[group.id] != nil {
            initial.groups[group.id]?.formUnion(group.items.map { $0.channel.lockKey })
        }
        _draft = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Text(verbatim: playlist.name).font(Theme.Typography.cardTitle).lineLimit(1)
                Spacer()
                Button("Save") {
                    if request.save(draft, for: playlist.id) { dismiss() } else { failed = true }
                }.buttonStyle(ChipButtonStyle(selected: true))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text("Channel locks").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                    Text("Locked channels and every station in a locked group stay hidden across profiles on this device. Only Main can change locks. Other devices and the provider are unaffected.")
                        .font(Theme.Typography.label)
                    Text("While locks are set, use Live TV to find channels. Other screens hide Live results. A playlist may stay hidden until all locked groups load.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    if playlist.groups.isEmpty {
                        Text("This playlist is unavailable. Clearing its locks will make its channels visible if it returns.")
                            .font(Theme.Typography.label)
                    } else {
                        categoryControls
                    }
                    if !draft.empty {
                        Button("Clear locks for this playlist") { draft = .init() }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                    if !playlist.groups.isEmpty {
                        let entries = playlist.entries(groups: groups, layout: .init(), query: query)
                        if entries.isEmpty { Text("No matching groups or channels.") }
                        ForEach(entries) { entry in row(entry) }
                    }
                }
                .padding(Theme.Space.sm)
            }
        }
        .padding(Theme.Space.md)
        .onAppear { first = true }
        .alert("Couldn’t save channel changes. Reopen Manage channels and try again.", isPresented: $failed) {
            Button("Done") { dismiss() }
        }
    }

    @ViewBuilder private var categoryControls: some View {
        HStack {
            Button("Groups") { groups = true; query = "" }
                .buttonStyle(ChipButtonStyle(selected: groups)).focused($first)
                .accessibilityAddTraits(groups ? .isSelected : [])
            Button("Channels") { groups = false; query = "" }
                .buttonStyle(ChipButtonStyle(selected: !groups))
                .accessibilityAddTraits(groups ? [] : .isSelected)
        }
        TextField("Find a group or channel", text: $query)
            .padding(Theme.Space.sm)
            .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
    }

    private func row(_ entry: LiveStationCatalogue.Playlist.Entry) -> some View {
        let key = lockKeys[entry.id]
        let locked = groups ? draft.groups[entry.id] != nil : key.map(draft.channels.contains) == true
        let inherited = !groups && key.map { id in draft.groups.values.contains { $0.contains(id) } } == true
        let status: LocalizedStringKey = locked ? "Locked" : (inherited ? "Locked by group" : "Unlocked")
        return Button {
            guard request.permits(.playlist(playlist.id)) else { failed = true; return }
            if groups, let rail = playlist.groups.first(where: { $0.id == entry.id }) {
                draft.groups[entry.id] = locked ? nil : Set(rail.items.map { $0.channel.lockKey })
            } else if !groups, let key {
                if locked { draft.channels.remove(key) } else { draft.channels.insert(key) }
            }
        } label: {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: locked || inherited ? "lock.fill" : "lock.open").accessibilityHidden(true)
                Text(verbatim: entry.name).font(Theme.Typography.body).lineLimit(2)
                Spacer()
                Text(status).font(Theme.Typography.label)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text(verbatim: entry.name))
        .accessibilityValue(Text(status))
    }
}

/// The sparse artwork decoders deliberately discard most metadata. Keep the
/// evidence needed for admission until the originating installation is checked.
struct LivePreviewEvidence: Decodable, Sendable {
    let id: String?
    let type: String?
    let aliases: [String]
    let marked: Bool

    private struct Entry: Decodable {
        let id: String?
        let type: String?
        let behaviorHints: CoreMetaBehaviorHints?
        let flags: CoreCWItem.LiveFlag
        private enum Key: String, CodingKey { case id, type, behaviorHints }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            id = try c.decodeIfPresent(String.self, forKey: .id)
            type = try c.decodeIfPresent(String.self, forKey: .type)
            behaviorHints = try c.decodeIfPresent(CoreMetaBehaviorHints.self, forKey: .behaviorHints)
            flags = .init(from: decoder)
        }
    }

    private enum Key: String, CodingKey { case videos, trailerStreams }
    init(from decoder: Decoder) throws {
        let title = try Entry(from: decoder)
        id = title.id
        type = title.type
        let c = try decoder.container(keyedBy: Key.self)
        let videos = try c.decodeIfPresent([Entry].self, forKey: .videos) ?? []
        let trailers = try c.decodeIfPresent([Entry].self, forKey: .trailerStreams) ?? []
        let entries = [title] + videos + trailers
        aliases = entries.flatMap { [$0.id, $0.behaviorHints?.defaultVideoId, $0.behaviorHints?.featuredVideoId].compactMap { $0 } }
        // Sparse responses cannot prove an episode calendar. Reuse the detail
        // decoder only when a series would otherwise fail on its schedule hint.
        let calendar = title.type == "series" && title.behaviorHints?.hasScheduledVideos == true &&
            (try? CoreMetaItem(from: decoder))?.indicatesLive == false
        marked = title.flags.marked || LiveTypes.contains(title.type ?? "") ||
            (title.behaviorHints?.indicatesLive == true && !calendar) ||
            entries.dropFirst().contains { $0.flags.marked || $0.behaviorHints?.indicatesLive == true ||
                LiveTypes.contains($0.type ?? "") }
    }

    static func decode(_ data: Data) -> LivePreviewEvidence? {
        struct Payload: Decodable { let meta: LivePreviewEvidence }
        return try? JSONDecoder().decode(Payload.self, from: data).meta
    }
}

/// A device lock stores the members seen when it was saved. Add the current
/// members of every locked rail before any route projects this publication.
/// Nothing in this snapshot is written back to the owner's policy.
struct LiveStationMembership: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "LiveStationMembership" }
    var debugDescription: String { description }
    let restricted: Bool
    let hasPolicy: Bool
    private var denied: [String: Set<String>] = [:]
    private var unresolved = Set<String>()
    private var bases: [String: String] = [:]

    init(policy: LiveStationProtection?, rails: [LiveStationBoard.Rail] = [],
         unavailable: Set<String> = [], installed: [CoreDescriptor]? = nil, previous: Self? = nil) {
        restricted = policy?.restrictsListings != false
        hasPolicy = policy != nil
        guard restricted, let policy else { return }
        for (key, locks) in policy.playlists {
            var keys = locks.channels
            for members in locks.groups.values { keys.formUnion(members) }
            denied[key] = keys
            if !locks.groups.isEmpty { unresolved.insert(key) }
        }
        var declared: [String: [String: Int]] = [:]
        if let installed {
            for addon in installed {
                let base = addon.transportUrl
                let key = LiveGuideChannel.digest(base)
                guard let locks = policy.playlists[key] else { continue }
                bases[key] = base
                for catalog in addon.manifest.catalogs where !locks.groups.isEmpty {
                    let group = "rail." + LiveGuideChannel.digest("\(base)|\(catalog.type)|\(catalog.id)")
                    declared[key, default: [:]][group, default: 0] += 1
                }
            }
        }
        var loaded: [String: [String: Int]] = [:]
        var links: [String: [String: Set<String>]] = [:]
        for rail in rails {
            let key = rail.playlist
            guard let locks = policy.playlists[key], let base = rail.items.first?.channel.addonBase else { continue }
            bases[key] = base
            let locked = locks.groups[rail.id] != nil
            if locked { loaded[key, default: [:]][rail.id, default: 0] += 1 }
            // Link only explicit aliases, never titles. A second row can refer
            // back to a locked station or add another video to a folded entry.
            for item in rail.items {
                let aliases = item.meta.stationAliases + (rail.foldedAliases[item.id] ?? [])
                guard locked || !aliases.isEmpty else { continue }
                let station = item.channel.lockKey
                if locked { denied[key, default: []].insert(station) }
                for alias in aliases where !alias.isEmpty {
                    let video = LiveGuideChannel.lockKey(base: base, id: alias)
                    links[key, default: [:]][station, default: []].insert(video)
                    links[key, default: [:]][video, default: []].insert(station)
                }
            }
        }
        for (key, locks) in policy.playlists where !locks.groups.isEmpty {
            if locks.groups.keys.allSatisfy({ group in
                loaded[key]?[group] == 1 && !unavailable.contains(group) &&
                    (installed == nil || declared[key]?[group] == 1)
            }) { unresolved.remove(key) }
        }
        // Reuse negative evidence only during a partial refresh of this
        // viewer's unchanged policy. A complete replacement starts afresh.
        if let previous {
            for key in unresolved {
                if bases[key] == nil { bases[key] = previous.bases[key] }
                if let known = previous.denied[key] { denied[key, default: []].formUnion(known) }
            }
        }
        for (key, aliases) in links {
            var keys = denied.removeValue(forKey: key) ?? []
            var pending = Array(keys)
            while let id = pending.popLast() {
                guard let linked = aliases[id] else { continue }
                for alias in linked where keys.insert(alias).inserted { pending.append(alias) }
            }
            denied[key] = keys
        }
    }

    func unavailable(_ provider: String) -> Bool { unresolved.contains(provider) }

    func withholds(_ id: String, from base: String) -> Bool {
        guard !denied.isEmpty else { return false }
        return withholds(id, provider: LiveGuideChannel.digest(base))
    }

    /// Provider-free history has no right to reuse a known locked identity.
    /// An incomplete playlist must not conceal every unrelated saved film.
    func withholds(_ id: String, provider: String? = nil) -> Bool {
        guard !denied.isEmpty else { return false }
        if let provider {
            guard let keys = denied[provider] else { return false }
            guard !unresolved.contains(provider), let base = bases[provider] else { return true }
            return keys.contains(LiveGuideChannel.lockKey(base: base, id: id))
        }
        return bases.contains { key, base in
            denied[key]?.contains(LiveGuideChannel.lockKey(base: base, id: id)) == true
        }
    }

    func permitsPreview(id: String, type: String, endpoint: URL, check: (String) -> Bool) -> Bool {
        for (provider, base) in bases {
            guard let installation = URL(string: base) else { continue }
            let expected = installation.deletingLastPathComponent().appendingPathComponent("meta")
                .appendingPathComponent(type).appendingPathComponent(id + ".json")
            if expected == endpoint && (withholds(id, provider: provider) || !check(base)) { return false }
        }
        return true
    }

    func permitsMetadata(_ item: CoreMetaItem, from base: String) -> Bool {
        guard restricted else { return true }
        guard !item.indicatesLive, !LiveTypes.contains(item.type),
              item.trailerStreams?.contains(where: { $0.indicatesLive || LiveTypes.contains($0.declaredType ?? "") }) != true
        else { return false }
        let provider = LiveGuideChannel.digest(base)
        guard denied[provider] != nil else { return true }
        if withholds(item.id, provider: provider) { return false }
        if let video = item.behaviorHints?.defaultVideoId, withholds(video, provider: provider) { return false }
        if let video = item.behaviorHints?.featuredVideoId, withholds(video, provider: provider) { return false }
        return item.videos?.contains { withholds($0.id, provider: provider) } != true
    }
}

extension CoreMeta {
    var stationAliases: [String] {
        [previewAliasID?.value, behaviorHints?.defaultVideoId, behaviorHints?.featuredVideoId]
            .compactMap { $0 } + (stationVideos?.value?.map(\.id) ?? [])
    }
}

extension Array where Element == CoreStreamSourceGroup {
    func excludingUnboundLive(_ membership: LiveStationMembership, id: String?, titleID: String? = nil) -> Self {
        guard membership.restricted else { return self }
        return compactMap { group in
            if let id, membership.withholds(id, from: group.id) { return nil }
            if let titleID, titleID != id, membership.withholds(titleID, from: group.id) { return nil }
            let streams = group.streams.filter { !$0.indicatesLive && !LiveTypes.contains($0.declaredType ?? "") }
            guard !streams.isEmpty else { return nil }
            return .init(id: group.id, addon: group.addon, streams: streams)
        }
    }
}

extension LiveStationBoard {
    func permitsLookup(type: String, id: String, provider: String?) -> Bool {
        guard let provider else { return false }
        return rows.contains { group in
            group.playlist == provider && group.items.contains { item in
                item.channel.id.utf8.elementsEqual(id.utf8) && item.channel.type.utf8.elementsEqual(type.utf8)
            }
        }
    }
}

/// General browse, library and search carry no station capability. With a lock set,
/// only the provider-bound Live catalogue may expose live content. Filter mixed rows
/// item by item so an unrelated film can keep the same ID, pager and return target.
extension Array {
    func excludingUnboundLive(_ restricted: Bool, type: KeyPath<Element, String>) -> Self {
        restricted ? filter { !LiveTypes.contains($0[keyPath: type]) } : self
    }
}

extension Array where Element == CoreCWItem {
    func excludingUnboundLive(_ membership: LiveStationMembership, always: Bool = false) -> Self {
        guard always || membership.restricted else { return self }
        return filter { item in
            !LiveTypes.contains(item.type) && !item.indicatesLive &&
                !membership.withholds(item.id) &&
                item.state.videoId.map { membership.withholds($0) } != true &&
                item.behaviorHints?.defaultVideoId.map { membership.withholds($0) } != true &&
                item.behaviorHints?.featuredVideoId.map { membership.withholds($0) } != true
        }
    }
}

extension Array where Element == CoreSearchSuggestion {
    func excludingUnboundLive(_ membership: LiveStationMembership) -> Self {
        guard membership.restricted else { return self }
        return filter { item in
            !LiveTypes.contains(item.type) && !item.indicatesLive && !membership.withholds(item.id) &&
                item.behaviorHints?.defaultVideoId.map { membership.withholds($0) } != true &&
                item.behaviorHints?.featuredVideoId.map { membership.withholds($0) } != true
        }
    }
}

extension Array where Element == CoreMeta {
    func excludingUnboundLive(_ membership: LiveStationMembership, provider: String? = nil) -> Self {
        guard membership.restricted else { return self }
        return filter { item in
            let source = provider ?? item.listingProvider
            return !LiveTypes.contains(item.type) && !item.indicatesLive &&
                !membership.withholds(item.id, provider: source) &&
                !item.stationAliases.contains { membership.withholds($0, provider: source) }
        }
    }

    /// A locked first match must not crowd out a permitted provider with the same ID.
    func visibleSearch(_ membership: LiveStationMembership) -> Self {
        var seen = Set<[String]>()
        return excludingUnboundLive(membership).filter { seen.insert($0.catalogIdentity).inserted }
    }
}

extension Array where Element == CoreBoardRow {
    func excludingUnboundLive(_ membership: LiveStationMembership) -> Self {
        guard membership.restricted else { return self }
        return compactMap { row in
            guard !LiveTypes.contains(row.type) else { return nil }
            let base = LiveGuideChannel.base(of: row)
            let items = row.items.excludingUnboundLive(membership, provider: base.isEmpty ? nil : LiveGuideChannel.digest(base))
            if items.count == row.items.count { return row }
            guard !items.isEmpty else { return nil }
            return .init(pageGeneration: row.pageGeneration, pageFailed: row.pageFailed, pageIncomplete: row.pageIncomplete, id: row.id,
                         title: row.title, type: row.type, items: items, engineIndex: row.engineIndex)
        }
    }
}

extension CoreLibrary {
    func excludingUnboundLive(_ membership: LiveStationMembership) -> Self {
        guard membership.restricted else { return self }
        let types = selectable.types.filter { !LiveTypes.contains($0.type ?? "") }
        return .init(selectable: .init(types: types, sorts: selectable.sorts),
                     catalog: catalog.excludingUnboundLive(membership))
    }
}

extension CoreDiscover {
    func excludingUnboundLive(_ membership: LiveStationMembership) -> Self {
        guard membership.restricted else { return self }
        let types = selectable.types.filter { !LiveTypes.contains($0.type) && !LiveTypes.contains($0.request.path.type) }
        let live = selectable.types.contains { $0.selected && LiveTypes.contains($0.type) } ||
            catalog.contains { LiveTypes.contains($0.request.path.type) }
        let options = CoreDiscoverSelectable(types: types,
            catalogs: live ? [] : selectable.catalogs.filter { !LiveTypes.contains($0.request.path.type) },
            extra: live ? [] : selectable.extra,
            nextPage: live || LiveTypes.contains(selectable.nextPage?.request.path.type ?? "") ? nil : selectable.nextPage)
        let pages: [CoreCatalogPage] = live ? [] : catalog.map { page in
            guard let items = page.content?.ready else { return page }
            return CoreCatalogPage(pageGeneration: page.pageGeneration, request: page.request,
                                   content: .ready(items.excludingUnboundLive(membership, provider: LiveGuideChannel.digest(page.request.base))))
        }
        return .init(selectable: options, catalog: pages,
                     retryRequest: live || LiveTypes.contains(retryRequest?.path.type ?? "") ? nil : retryRequest)
    }
}
