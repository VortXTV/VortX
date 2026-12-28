// Run with bash scripts/test-addon-card-moves.sh. No engine or network.
import Foundation
import SwiftUI

@MainActor final class IPTVPlaylistStore {
    var playlists: [IPTVPlaylist] = []
    var phases: [String: IPTVPlaylist.RemovalPhase] = [:]
    var journal: [IPTVPlaylist.Registration] = []
    var slotFree = true
    func pendingRegistrations(owner: Data) -> [IPTVPlaylist.Registration]? {
        journal.filter { $0.belongs(to: owner) }
    }
    func registrationSlotAvailable(_ slug: String) -> Bool {
        slotFree && !playlists.contains { $0.id == slug }
    }
    func stageRegistration(_ receipt: IPTVPlaylist.Registration) -> Bool {
        guard canSave, registrationSlotAvailable(receipt.slug),
              !journal.contains(where: { $0.slug == receipt.slug }) else { return false }
        journal.append(receipt)
        return true
    }
    func finishRegistration(_ receipt: IPTVPlaylist.Registration, owner: Data, isCurrent: () -> Bool) -> Bool {
        guard canFinish, receipt.belongs(to: owner), isCurrent(), journal.contains(receipt) else { return false }
        journal.removeAll { $0 == receipt }
        return true
    }
    var canFinish = true
    var canSave = true
    func removalPhase(_ item: IPTVPlaylist, owner: Data) -> IPTVPlaylist.RemovalPhase? {
        phases[item.removalKey(owner: owner)!]
    }
    func markRemoval(_ phase: IPTVPlaylist.RemovalPhase, for item: IPTVPlaylist, owner: Data,
                     isCurrent: () -> Bool) -> Bool {
        guard canSave, isCurrent(), playlists.filter({ $0.id == item.id }) == [item] else { return false }
        phases[item.removalKey(owner: owner)!] = phase
        return true
    }
    func finishRemoval(_ item: IPTVPlaylist, owner: Data, isCurrent: @escaping () -> Bool) -> Bool {
        guard canFinish, isCurrent(), playlists == [item], removalPhase(item, owner: owner) == .revoked else { return false }
        phases.removeValue(forKey: item.removalKey(owner: owner)!)
        playlists = []
        return true
    }
}
@MainActor enum IPTVConverterClient {
    static var revoked: [String] = []
    static var whileRevoking: (() -> Void)?
    static var serviceConfirmed = true
    @discardableResult static func revoke(slug: String) async -> Bool {
        revoked.append(slug)
        whileRevoking?()
        return serviceConfirmed
    }
}

@MainActor enum LiveStationPrivacy {
    static var settingsLocked = false
    static func isLive(_ addon: CoreDescriptor) -> Bool { addon.transportUrl.contains("iptv.") }
    static func isLive(_ manifest: [String: Any], address: String) -> Bool { address.contains("iptv.") }
}

struct CoreDescriptor {
    let transportUrl: String
    let name = "Same title"
    var disabled = false
    var isProtected = false
}

enum VortXSyncManager {
    @MainActor static var applied: [String] = []
    @MainActor static func orderedByApplied<T>(_ rows: [T], url: (T) -> String) -> [T] {
        ProfileAddonPreferencesPolicy.sorted(rows, order: applied, key: url)
    }
}

typealias PlaybackMutationTarget = UUID
typealias UserProfile = ProfileStore.Profile
enum VortxNativeError: Error { case invalidSnapshot }
final class CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    var onValidate: (() -> Void)?
    func isCurrent(_ token: UUID) -> Bool {
        let hook = onValidate
        onValidate = nil
        hook?()
        return true
    }
}

// Only the storage and queue are synthetic. Admission, bucket choice and wire action are production.
final class VortxNativeCoreFacade: @unchecked Sendable {
    struct Scope: Equatable {
        var ownerProfileID = ""
        var account = "fixture"
        var authenticatedData: Data { Data((account + "\u{0}" + ownerProfileID).utf8) }
    }
    struct Session { var scope = Scope() }
    struct RegistryBinding: Equatable { let scope: Scope; let profileID: String; let generation: UUID }
    let lock = NSRecursiveLock()
    var session = Session()
    var values: [String: VortxJSON] = [:]
    var addonInventories: [String: [VortxJSON]] = [:]
    var registryGeneration = UUID()
    var resourceRegistryValid = true
    var checkpointReopenRequired = false
    var closed = false
    var pendingProfileTransitions = 0
    var writes: [([String], UUID)] = []
    var beforeFIFO: (() -> Void)?
    var accountEpoch = UUID()
    private var addonOperation = UUID()
    private var addonConfirmation: AddonConfirmation?
    var watchlistProfileGeneration = UUID()
    private var addonRemoval: (operation: UUID, account: UUID, profile: String, previous: UUID, registry: UUID, url: String)?
    var onRemoval: (() -> Bool)?
    func settleNativeMutations() async {}
    var removals: [String] = []
    func remove(_ url: String, generation: String? = nil) -> Bool {
        dispatchAddonMutation(subaction: "UninstallAddonLocal", args: Self.descriptor(url),
                              expectedRegistry: generation.map(VortxJSON.string))
    }
    static func descriptor(_ url: String, version: String = "1") -> VortxJSON {
        .object(["transportUrl": .string(url), "manifest": .object([
            "id": .string("same"), "name": .string("Same title"), "version": .string(version),
            "future": .object(["enabled": .bool(true)])])])
    }
    func removeReplacedDescriptor(_ url: String) -> Bool {
        dispatchAddonMutation(subaction: "UninstallAddonLocal", args: Self.descriptor(url, version: "past"))
    }
    func profileSnapshot() -> (state: VortxJSON, generation: UUID)? {
        values["native_state"].map { ($0, registryGeneration) }
    }
    func string(_ value: VortxJSON?) -> String? { if case .string(let text) = value { return text }; return nil }
    func fail(_ code: String) -> Bool { false }
    func enqueueMutation(type: String, raw: String, actions: [String]? = nil,
                         admission: (@Sendable () throws -> Bool)? = nil,
                         completion: (@Sendable (Result<VortxJSON, Error>) -> Void)? = nil) -> Bool {
        beforeFIFO?()
        beforeFIFO = nil
        if let admission, (try? admission()) != true { return false }
        let action = try! JSONDecoder().decode(VortxJSON.self, from: Data(raw.utf8))
        if type == "remove_addon" {
            precondition(action["type"] == .string("remove_addon"))
            removals.append(string(action["transportUrl"])!)
            if let onRemoval {
                if onRemoval() { completion?(.success(.null)) }
                else { completion?(.failure(CancellationError())) }
            }
            return true
        }
        precondition(action["type"] == .string("reorder_addons"))
        writes.append((try! action["transportUrls"]!.decode([String].self), UUID(uuidString: string(action["profileId"])!)!))
        return true
    }
    func acknowledge(_ profile: UserProfile, account: String, addons: String, rows: [CoreDescriptor],
                     kids: Bool = false, conflictingSlot: Bool = false) {
        let id = profile.id.uuidString
        if profile.isOwner { session.scope.ownerProfileID = id }
        var mode: [String: VortxJSON] = ["kind": .string(account)]
        if account == "shared" { mode["value"] = .string(session.scope.ownerProfileID) }
        if account == "own" { mode["value"] = .string("fixture-viewer") }
        let record: VortxJSON = .object(["owner": .bool(profile.isOwner), "deleted": .bool(false),
            "account": .object(mode), "addons": .string(addons), "parental": .object(["kids": .bool(kids)])])
        var state: [String: VortxJSON] = ["activeProfileId": .string(id),
            "roster": .object(["profiles": .object([id: record])])]
        if conflictingSlot {
            let slot: VortxJSON = .object(["account": .object(["kind": .string("pending_own")]),
                                           "revision": .integer(0), "transactionId": .null])
            state["nativeSync"] = .object(["accountSlots": .object([id: .object(["activeBinding": slot])])])
        }
        values["native_state"] = .object(state)
        addonInventories[addons == "share_primary" ? session.scope.ownerProfileID : id] =
            rows.map { Self.descriptor($0.transportUrl) }
        registryGeneration = UUID()
    }
}

@MainActor final class CoreBridge {
    struct NativeNavigationTarget { let generation: UUID }
    static let shared = CoreBridge()
    let nativeFacadeStorage: VortxNativeCoreFacade? = VortxNativeCoreFacade()
    var nativeFacade: VortxNativeCoreFacade? { nativeFacadeStorage }
    let nativeFacadeLock = NSLock()
    let nativeCredentialCapture: UUID? = UUID()
    var enginePublicationBlocked = false
    var writes: [([String], UUID)] { nativeFacade!.writes }
    var session = UUID()
    var generation = UUID()
    var available = true
    var restoring = false
    var addonsForManagement: [CoreDescriptor] = []
    func uninstallAddon(_ addon: CoreDescriptor, presented: NativeAddonEditTarget) {
        _ = dispatchNativeRemoval(addon, target: presented)
    }
    var confirmation: AddonInstallOutcome = .installed
    var installedURLs: [String] = []
    var batchReceipts: [AddonInstallOutcome] = []
    var batchCalls: [String] = []
    var afterReceipt: (() -> Void)?
    func installAddonConfirmed(urlString: String) async -> AddonInstallOutcome {
        batchCalls.append(urlString)
        await Task.yield()
        let receipt = batchReceipts.removeFirst()
        afterReceipt?()
        return receipt
    }
    var duringInstall: (() -> Void)?
    func installAddonConfirmed(urlString: String, presented: NativeAddonEditTarget,
                               requireExactIdentity: Bool) async -> AddonInstallOutcome {
        precondition(requireExactIdentity)
        precondition(nativeAddonEditorIsCurrent(presented))
        installedURLs.append(urlString)
        duringInstall?()
        return confirmation
    }
    func capturePublicationToken() -> UUID { generation }
    func addonMutationStillAllowed(_ token: UUID) -> Bool { available && generation == token }
    var rawAddonsByUrl: [String: [String: Any]] {
        Dictionary(uniqueKeysWithValues: addonsForManagement.map { ($0.transportUrl, ["transportUrl": $0.transportUrl]) })
    }
    func addonMutationAction(_ action: String, local: String) -> String { local }
    func dispatchCtx(_ action: [String: Any]) -> Bool {
        guard action["action"] as? String == "UninstallAddonLocal", let descriptor = action["args"] as? [String: Any],
              let url = descriptor["transportUrl"] as? String, let expected = action["expectedRegistry"] as? String
        else { return false }
        return nativeFacade!.remove(url, generation: expected)
    }
    func captureNativePlaybackTarget() -> PlaybackMutationTarget { session }
    func nativePlaybackTargetIsCurrent(_ target: PlaybackMutationTarget) -> Bool { available && !restoring && session == target }
    func captureNativeNavigationTarget() -> NativeNavigationTarget? {
        available ? NativeNavigationTarget(generation: generation) : nil
    }
    func nativeNavigationTargetIsCurrent(_ target: NativeNavigationTarget) -> Bool { generation == target.generation }
}

@MainActor final class ProfileStore {
    struct Profile {
        let id: UUID
        var isOwner = false
        var usesOwnAccount = false
        var isKids = false
        var addonPreferences: ProfileAddonPreferences?
    }
    static let shared = ProfileStore()
    var active: Profile? = Profile(id: UUID(), isOwner: true)
    var activeID: UUID? { active?.id }
    var needsPicker = false
    var updates: [Profile] = []
    func addonPreferences(for profile: Profile) -> ProfileAddonPreferences {
        profile.addonPreferences ?? .init(disabledAddonURLsOverride: ["off"])
    }
    func effectiveAddonRanking(for profile: Profile) -> ProfileAddonRanking {
        .init(sourceTypeOrder: ["direct"], useAddonOrder: true)
    }
    func update(_ profile: Profile) { updates.append(profile) }
}

@main enum AddonCardMoveTests {

    @MainActor private static func registrationChecks(_ item: IPTVPlaylist, main: UserProfile) async {
        let core = CoreBridge(), store = IPTVPlaylistStore(), facade = core.nativeFacade!
        let other = ProfileStore.Profile(id: UUID(), usesOwnAccount: true)
        func reset(_ urls: [String] = []) {
            core.addonsForManagement = urls.map { CoreDescriptor(transportUrl: $0) }
            facade.acknowledge(main, account: "local_only", addons: "own", rows: core.addonsForManagement)
        }
        reset()
        let owner = facade.session.scope.authenticatedData
        typealias Admission = IPTVPlaylistAdmission
        func capture() -> Admission.RegistrationContext { Admission.captureRegistration(core: core, store: store)! }
        var saves = 0, saveOK = true
        func install(_ context: Admission.RegistrationContext, url: String? = nil) async -> String? {
            await Admission.install(slug: item.id, url: url ?? item.transportUrl,
                                    context: context, core: core, store: store) { receipt in
                precondition(store.journal == [receipt] && receipt.belongs(to: owner))
                saves += 1
                guard saveOK else { return false }
                store.playlists = [item]
                return store.finishRegistration(receipt, owner: owner, isCurrent: { true })
            }
        }
        func retry(_ receipt: IPTVPlaylist.Registration) async -> Bool {
            await Admission.retryRegistration(receipt, target: core.captureNativeAddonEditTarget()!,
                                              core: core, store: store)
        }
        let before = IPTVConverterClient.revoked
        defer {
            IPTVConverterClient.revoked = before
            IPTVConverterClient.serviceConfirmed = true
            IPTVConverterClient.whileRevoking = nil
        }
        core.duringInstall = {
            precondition(store.journal.count == 1 && store.journal[0].belongs(to: owner),
                         "Cleanup must be confirmed before invoking the native installer")
        }
        store.canSave = false
        let unrecorded = await install(capture())
        precondition(unrecorded != nil && core.installedURLs.isEmpty && store.journal.isEmpty)
        store.canSave = true
        let invalid = await install(capture(), url: item.transportUrl + "#untrusted")
        precondition(invalid != nil && core.installedURLs.isEmpty && store.journal.isEmpty)
        let stale = capture()
        facade.session.scope.account = "another"
        core.generation = UUID()
        let drift = await install(stale)
        precondition(drift != nil && core.installedURLs.isEmpty && store.journal.count == 1)
        let receipt = store.journal[0]
        precondition(item.id == receipt.slug && !String(reflecting: receipt).contains(item.id))
        precondition(!String(reflecting: item).contains(item.id))
        precondition(receipt.belongs(to: owner) && store.pendingRegistrations(owner: facade.session.scope.authenticatedData) == [])
        let wrongOwner = await retry(receipt)
        precondition(!wrongOwner && IPTVConverterClient.revoked == before)
        facade.session.scope.account = "fixture"
        reset()
        let duplicate = await install(capture())
        precondition(duplicate != nil && store.journal == [receipt] && core.installedURLs.isEmpty)

        let alias = item.transportUrl.replacingOccurrences(of: "feed_1", with: "feed%5F1") + "?copy"
        for url in [item.transportUrl, alias] {
            reset([url])
            let used = await retry(receipt)
            precondition(!used && store.journal == [receipt])
        }
        reset()
        // Profile inventories include disabled add-ons outside the published Main list.
        let state = facade.values["native_state"]!
        let id = main.id.uuidString, secondary = other.id.uuidString
        facade.values["native_state"] = .object(["activeProfileId": .string(id),
            "roster": .object(["profiles": .object([id: state["roster"]!["profiles"]![id]!,
                secondary: .object(["deleted": .bool(false), "addons": .string("own")])])])])
        let unknown = await retry(receipt)
        precondition(!unknown)
        facade.addonInventories[secondary] = [VortxNativeCoreFacade.descriptor(alias)]
        let shared = await retry(receipt)
        precondition(!shared && facade.removals.isEmpty)
        facade.addonInventories.removeValue(forKey: secondary)
        reset()
        store.slotFree = false
        let credentialConflict = await retry(receipt)
        store.slotFree = true
        store.playlists = [IPTVPlaylist(id: "other", name: "Sibling", kind: .m3u,
                                       transportUrl: alias, createdAt: Date())]
        let localConflict = await retry(receipt)
        store.playlists = []
        precondition(!credentialConflict && !localConflict && IPTVConverterClient.revoked == before)
        IPTVConverterClient.serviceConfirmed = false
        let offline = await retry(receipt)
        precondition(!offline && store.journal == [receipt] && IPTVConverterClient.revoked == before + [item.id])
        IPTVConverterClient.serviceConfirmed = true
        let done = await retry(receipt)
        precondition(done && store.journal.isEmpty && IPTVConverterClient.revoked == before + [item.id, item.id])

        core.confirmation = .failed(retryable: false, message: "Redirected " + item.transportUrl)
        let failed = await install(capture())
        precondition(failed?.contains("cleanup") == true && failed?.contains(item.id) == false)
        precondition(saves == 0 && store.journal.count == 1)
        let replacement = store.journal[0]
        let old = await retry(receipt)
        precondition(!old && replacement != receipt && store.journal == [replacement])
        IPTVConverterClient.whileRevoking = { core.generation = UUID() }
        let switched = await retry(replacement)
        precondition(!switched && store.journal == [replacement])
        IPTVConverterClient.whileRevoking = nil
        let recovered = await retry(replacement)
        precondition(recovered && store.journal.isEmpty)
        let count = IPTVConverterClient.revoked.count
        core.confirmation = .alreadyInstalled
        let existing = await install(capture())
        precondition(existing != nil && store.journal.isEmpty && saves == 0)
        core.confirmation = .installed
        core.duringInstall = { core.generation = UUID() }
        let late = await install(capture())
        precondition(late != nil && store.journal.count == 1 && saves == 0)
        reset([item.transportUrl])
        let installed = await retry(store.journal[0])
        precondition(!installed && IPTVConverterClient.revoked.count == count && facade.removals.isEmpty)
        let previous = capture()
        reset()
        store.journal = []
        let reused = await install(previous)
        precondition(reused != nil && store.journal.isEmpty)
        core.duringInstall = nil
        saveOK = false
        let diskFailure = await install(capture())
        precondition(diskFailure != nil && saves == 1 && store.journal.count == 1)
        store.journal = []
        saveOK = true
        let saved = await install(capture())
        precondition(saved == nil && saves == 2 && store.journal.isEmpty && store.playlists == [item])
        let duplicateLocal = await install(capture())
        precondition(duplicateLocal != nil && saves == 2 && IPTVConverterClient.revoked.count == count)
        let spare = IPTVPlaylist.Registration(slug: "unused", owner: owner)!
        let last = IPTVPlaylist.Registration(slug: "another", owner: owner)!
        store.journal = [receipt, spare]
        let partial = await Admission.retryRegistrations(store.journal, target: core.captureNativeAddonEditTarget()!,
                                                         core: core, store: store)
        precondition(!partial && store.journal == [receipt] && IPTVConverterClient.revoked.last == spare.slug)
        precondition(IPTVConverterClient.revoked.count == count + 1)
        store.journal = [spare, last]
        IPTVConverterClient.whileRevoking = { core.generation = UUID() }
        let staleBatch = await Admission.retryRegistrations(store.journal, target: core.captureNativeAddonEditTarget()!,
                                                            core: core, store: store)
        precondition(!staleBatch && store.journal == [spare, last])
        precondition(IPTVConverterClient.revoked.count == count + 2 && IPTVConverterClient.revoked.last == spare.slug)
        print("IPTV registration staging, original owner retry and shared inventory checks passed")
    }
    @MainActor private static func dedicatedEditorChecks() {
        let core = CoreBridge(), profiles = ProfileStore(), facade = core.nativeFacade!
        let main = profiles.active!, viewer = ProfileStore.Profile(id: UUID())
        let installed = ["One", "one", "third"].map { CoreDescriptor(transportUrl: "https://fixture.invalid/\($0)/manifest.json") }
        core.addonsForManagement = installed
        facade.acknowledge(main, account: "local_only", addons: "own", rows: installed)
        profiles.active = viewer
        func publish(_ rows: [CoreDescriptor]) {
            core.addonsForManagement = rows
            facade.acknowledge(viewer, account: "shared", addons: "share_primary", rows: rows)
        }
        var revision = 0
        func capture() -> AddonCardOrder { AddonCardOrder(core: core, profiles: profiles, revision: revision) }
        func drag(_ editor: AddonCardOrder, _ offsets: IndexSet = [0], to target: Int = 3, signedIn: Bool = true) {
            editor.move(from: offsets, to: target, core: core, profiles: profiles, revision: revision, signedIn: signedIn)
        }
        func remote(_ editor: AddonCardOrder) -> AddonCardOrder.PendingFocus? {
            editor.move(at: 0, by: 1, core: core, profiles: profiles, revision: revision, signedIn: true)
        }
        func reject(_ editor: AddonCardOrder) {
            drag(editor)
            precondition(remote(editor) == nil && profiles.updates.isEmpty && core.writes.isEmpty)
        }

        publish(installed)
        let original = capture()
        var replacement = installed
        replacement[1] = CoreDescriptor(transportUrl: "https://replacement.invalid/manifest.json")
        publish(replacement)
        precondition(original.rows.map(\.id) != capture().rows.map(\.id))
        reject(original) // A same-count replacement must invalidate both the drag and the remote action.
        let previous = capture()
        publish(replacement)
        reject(previous) // Same installations, different registry generation.
        let beforeSwitch = capture()
        profiles.active = main
        reject(beforeSwitch)
        profiles.active = viewer
        core.session = UUID()
        precondition(beforeSwitch.editorViewer != capture().editorViewer)
        reject(beforeSwitch)
        let staleList = capture()
        VortXSyncManager.applied = replacement.reversed().map(\.transportUrl)
        reject(staleList) // Applied order can change before the observer fires.
        VortXSyncManager.applied = []
        revision += 1
        reject(staleList)
        let current = capture()
        drag(current, [], to: 1)
        drag(current, [3], to: 0)
        drag(current, [0], to: 4)
        drag(current, [0], to: 1)
        drag(current, signedIn: false)
        precondition(profiles.updates.isEmpty)
        drag(current, [0, 2], to: 3)
        let expected = [replacement[1], replacement[0], replacement[2]].map(\.transportUrl)
        precondition(profiles.updates.count == 1 && profiles.updates.last?.addonPreferences?.rankingOverride?.addonOrder == expected)
        let opaque = Data(SHA256.hash(data: Data(replacement[0].transportUrl.utf8))).base64EncodedString()
        precondition(remote(current)?.control == .down(opaque))
        precondition(profiles.updates.count == 2 && profiles.updates.last?.addonPreferences?.rankingOverride?.addonOrder == expected)
        precondition(core.writes.isEmpty, "Dedicated shared editors can only update the viewer's ranking")

        // With two rows, moving the first down must wait until its Up control exists and is enabled.
        let pair = Array(installed.prefix(2))
        publish(pair)
        let displayed = capture()
        let first = displayed.rows[0].focusID
        let request = remote(displayed)!
        var pending: AddonCardOrder.PendingFocus? = request
        func observe(_ order: AddonCardOrder.FocusOrder?) -> AddonReorderMove.Control? {
            AddonCardOrder.PendingFocus.take(&pending, after: order)
        }
        precondition(!AddonReorderMove.upEnabled(index: 0, count: 2))
        precondition(observe(capture().focusOrder) == nil && pending != nil, "An unchanged redraw is too early")
        publish(Array(pair.reversed()))
        let applied = capture()
        precondition(applied.rows[1].focusID == first && AddonReorderMove.upEnabled(index: 1, count: 2))
        precondition(observe(applied.focusOrder) == .up(first) && pending == nil)
        precondition(observe(applied.focusOrder) == nil, "Repeated publication must not reclaim focus")

        func rejectFocus(_ stale: AddonCardOrder.FocusOrder?) {
            pending = request
            precondition(observe(stale) == nil && pending == nil)
            precondition(observe(applied.focusOrder) == nil, "A stale request cannot be revived")
        }
        rejectFocus(nil) // Sign-out, picker or disabled editor.
        publish([pair[0], replacement[1]])
        rejectFocus(capture().focusOrder) // Same count, different installation.
        publish(pair)
        rejectFocus(capture().focusOrder) // Superseded generation with unchanged rows.
        publish(Array(pair.reversed()))
        core.session = UUID()
        rejectFocus(capture().focusOrder) // Even the expected order belongs to the previous viewer.
    }

    @MainActor static func main() async throws {
        dedicatedEditorChecks()
        let core = CoreBridge.shared, profiles = ProfileStore.shared, facade = core.nativeFacade!
        let a = "https://fixture.invalid/Config,A/manifest.json"
        let b = "https://fixture.invalid/config,A/manifest.json"
        let c = "https://other.invalid/manifest.json"
        let main = profiles.active!
        let secondary = ProfileStore.Profile(id: UUID())
        let installed = [CoreDescriptor(transportUrl: a), CoreDescriptor(transportUrl: b, disabled: true),
                         CoreDescriptor(transportUrl: c)]
        core.addonsForManagement = installed
        facade.acknowledge(main, account: "local_only", addons: "own", rows: installed)
        var revision = 0
        func capture() -> AddonCardOrder { AddonCardOrder(core: core, profiles: profiles, revision: revision) }
        func press(_ order: AddonCardOrder, _ index: Int, _ delta: Int, signedIn: Bool = true) {
            order.move(at: index, by: delta, core: core, profiles: profiles, revision: revision, signedIn: signedIn)
        }
        let cards = capture()
        precondition(cards.canMove && cards.rows.count == 3 && Set(cards.rows.map(\.id)).count == 3)
        precondition(cards.rows[1].addon.disabled)
        press(cards, 0, -1)
        press(cards, 2, 1)
        press(cards, 1, 2)
        press(cards, -1, 1)
        press(cards, 1, 1, signedIn: false)
        precondition(core.writes.isEmpty && profiles.updates.isEmpty)
        press(cards, 1, -1)
        precondition(core.writes.count == 1 && core.writes[0].0 == [b, a, c] && core.writes[0].1 == main.id)

        // A later account or inherited profile never receives the outgoing card action.
        profiles.active = secondary
        press(cards, 1, 1)
        profiles.active = main
        core.generation = UUID()
        press(cards, 1, 1)
        let account = capture()
        core.session = UUID()
        press(account, 1, 1)
        let owned = capture()
        profiles.active?.isOwner = false
        press(owned, 1, 1)
        profiles.active = secondary
        facade.acknowledge(secondary, account: "shared", addons: "share_primary", rows: installed)
        let shared = capture()
        precondition(!facade.remove(a), "Shared viewers cannot remove Main's installations")
        precondition(!facade.reorderAddonURLs([b, a, c], profileID: secondary.id.uuidString),
                     "A shared ordering belongs to the viewer, never the installation bucket")

        profiles.needsPicker = true
        precondition(!capture().canMove)
        press(shared, 1, 1)
        profiles.needsPicker = false
        profiles.active?.isKids = true
        precondition(!capture().canMove)
        press(shared, 1, 1)
        profiles.active?.isKids = false
        core.available = false
        precondition(!capture().canMove)
        press(shared, 1, 1)
        core.available = true
        core.restoring = true
        precondition(!capture().canMove, "Wait for an admitted mutation target before offering Move")
        press(shared, 1, 1)
        core.restoring = false
        precondition(core.writes.count == 1 && profiles.updates.isEmpty)

        // A remote update can arrive before the published wake counter catches up.
        VortXSyncManager.applied = [c, b, a]
        press(shared, 1, 1)
        let remote = capture()
        precondition(remote.rows.map(\.addon.transportUrl) == [c, b, a])
        precondition(remote.rows[2].id == cards.rows[0].id)
        VortXSyncManager.applied = []
        revision += 1
        press(shared, 1, 1)
        VortXSyncManager.applied = [c, b, a]
        press(remote, 1, 1)
        let refreshed = capture()
        core.addonsForManagement[1] = CoreDescriptor(transportUrl: "https://replacement.invalid/manifest.json")
        press(refreshed, 1, 1)
        core.addonsForManagement = installed
        precondition(core.writes.count == 1 && profiles.updates.isEmpty)
        press(capture(), 1, 1)
        precondition(profiles.updates.count == 1 && profiles.updates[0].id == secondary.id)
        let prefs = profiles.updates[0].addonPreferences
        precondition(prefs?.rankingOverride?.addonOrder == [c, a, b])
        precondition(prefs?.rankingOverride?.sourceTypeOrder == ["direct"] && prefs?.disabledAddonURLsOverride == ["off"])

        // An own-account viewer may still use Main's installations. Never reorder Main for them.
        let personal = ProfileStore.Profile(id: UUID(), usesOwnAccount: true)
        profiles.active = personal
        facade.acknowledge(personal, account: "own", addons: "share_primary", rows: installed)
        precondition(!capture().canMove, "An independent account can still share Main's add-ons")
        press(capture(), 1, 1)
        facade.acknowledge(personal, account: "pending_own", addons: "own", rows: installed)
        precondition(!capture().canMove)
        facade.acknowledge(personal, account: "own", addons: "own", rows: installed, conflictingSlot: true)
        precondition(!capture().canMove)
        facade.acknowledge(personal, account: "own", addons: "own", rows: installed, kids: true)
        precondition(!capture().canMove)
        facade.acknowledge(personal, account: "own", addons: "own", rows: installed)
        facade.resourceRegistryValid = false
        precondition(!capture().canMove)
        facade.resourceRegistryValid = true
        facade.pendingProfileTransitions = 1
        precondition(!capture().canMove)
        facade.pendingProfileTransitions = 0
        let previous = capture()
        precondition(previous.canMove)
        facade.acknowledge(personal, account: "own", addons: "share_primary", rows: installed)
        press(previous, 1, 1)
        facade.acknowledge(personal, account: "own", addons: "own", rows: installed)
        press(previous, 1, 1) // Same restored binding, older generation.
        let stale = capture()
        facade.acknowledge(personal, account: "own", addons: "own", rows: installed.reversed())
        press(stale, 1, 1)
        precondition(!capture().canMove, "Management cards have not caught up with native inventory")
        facade.acknowledge(personal, account: "own", addons: "own", rows: installed)
        CredentialScopeRegistry.shared.onValidate = {
            facade.acknowledge(personal, account: "own", addons: "share_primary", rows: installed)
        }
        press(capture(), 1, 1) // New binding between card validation and enqueue.
        precondition(CredentialScopeRegistry.shared.onValidate == nil)
        facade.acknowledge(personal, account: "own", addons: "own", rows: installed)
        facade.beforeFIFO = { facade.registryGeneration = UUID() }
        press(capture(), 1, 1)
        precondition(facade.beforeFIFO == nil && core.writes.count == 1 && profiles.updates.count == 1)
        press(capture(), 1, 1)
        precondition(core.writes.count == 2 && core.writes.last?.0 == [c, a, b] && core.writes.last?.1 == personal.id)
        profiles.active = main
        facade.acknowledge(main, account: "local_only", addons: "share_primary", rows: installed)
        press(capture(), 1, 1)
        precondition(core.writes.count == 3 && core.writes.last?.1 == main.id)

        func remove(_ cards: AddonCardOrder, _ index: Int, signedIn: Bool = true) {
            cards.remove(at: index, core: core, profiles: profiles, revision: revision, signedIn: signedIn)
        }
        remove(shared, 0)
        remove(capture(), 0, signedIn: false)
        let replaced = capture()
        facade.acknowledge(main, account: "local_only", addons: "own", rows: installed)
        remove(replaced, 1)
        let unchangedOwner = capture()
        core.generation = UUID()
        remove(unchangedOwner, 1)
        let reordered = capture()
        revision += 1
        remove(reordered, 2)
        precondition(facade.removals.isEmpty, "Only the presenting viewer can remove a card")

        precondition(!facade.removeReplacedDescriptor(a), "Never remove a changed installation at the same URL")
        facade.beforeFIFO = { facade.registryGeneration = UUID() }
        precondition(!facade.remove(a), "Removal cannot follow a replacement at the same URL")
        facade.beforeFIFO = { facade.accountEpoch = UUID() }
        precondition(!facade.remove(a), "Removal cannot switch accounts")
        facade.beforeFIFO = {
            facade.acknowledge(secondary, account: "shared", addons: "share_primary", rows: installed)
        }
        precondition(!facade.remove(a), "A pending click cannot remove a later profile's installation")
        facade.acknowledge(main, account: "local_only", addons: "own", rows: installed)
        precondition(facade.removals.isEmpty && facade.remove(b) && facade.removals == [b],
                     "Transport path case chooses the correct installation even with identical titles")

        for invalid in [a, "https://FIXTURE.invalid/Config,A/manifest.json", "  "] {
            core.addonsForManagement = installed + [CoreDescriptor(transportUrl: invalid)]
            facade.acknowledge(main, account: "local_only", addons: "own", rows: core.addonsForManagement)
            let duplicate = capture()
            precondition(!duplicate.canMove && Set(duplicate.rows.map(\.id)).count == 4)
            press(duplicate, 2, 1)
            remove(duplicate, 0)
            precondition(facade.removals == [b], "Ambiguous installation keys must not remove either entry")
        }
        core.addonsForManagement = [installed[0]]
        precondition(!capture().canMove && core.writes.count == 3 && profiles.updates.count == 1)
        facade.acknowledge(main, account: "local_only", addons: "own", rows: core.addonsForManagement)
        core.addonsForManagement[0].isProtected = true
        remove(capture(), 0)
        precondition(facade.removals == [b])
        core.addonsForManagement[0].isProtected = false
        remove(capture(), 0)
        precondition(facade.removals == [b, a], "A sole installation is removable without being movable")
        let stored = installed[1]
        func loadEditor() -> CoreBridge.NativeAddonEditTarget {
            core.addonsForManagement = installed
            facade.acknowledge(main, account: "local_only", addons: "own", rows: installed)
            return core.captureNativeAddonEditTarget()!
        }
        func didRemove() -> Bool {
            facade.acknowledge(main, account: "local_only", addons: "own", rows: [installed[0], installed[2]])
            return true
        }
        let first = loadEditor()
        let offered = capture().editTarget(at: 1, core: core, profiles: profiles, revision: revision, signedIn: true)!
        precondition(core.nativeAddonEditTargetIsCurrent(offered))
        let second = loadEditor()
        precondition(!core.nativeAddonEditTargetIsCurrent(offered), "An open URL editor cannot follow a reinstall")
        precondition(!core.nativeAddonEditTargetIsCurrent(first), "Same URL, new installation")
        precondition(!facade.remove(b, generation: first.generation.uuidString))
        precondition(core.nativeAddonEditTargetIsCurrent(second))
        core.generation = UUID()
        let staleClick = await core.uninstallAddonConfirmed(stored, target: second)
        precondition(!staleClick && facade.removals == [b, a])
        let editor = loadEditor()
        facade.onRemoval = { _ = didRemove(); return false }
        let rejected = await core.uninstallAddonConfirmed(stored, target: editor)
        precondition(!rejected, "Absence without the matching successful acknowledgement is insufficient")
        let owner = loadEditor()
        facade.onRemoval = { core.generation = UUID(); return didRemove() }
        let switched = await core.uninstallAddonConfirmed(stored, target: owner)
        precondition(!switched)
        let updated = loadEditor()
        facade.onRemoval = { facade.acknowledge(main, account: "local_only", addons: "own", rows: installed); return true }
        let stillPresent = await core.uninstallAddonConfirmed(stored, target: updated)
        precondition(!stillPresent)
        let final = loadEditor()
        facade.onRemoval = didRemove
        let confirmed = await core.uninstallAddonConfirmed(stored, target: final)
        precondition(confirmed && core.nativeAddonRemovalIsCurrent(b, target: final))
        precondition(!core.nativeAddonRemovalIsCurrent(a, target: final))
        facade.checkpointReopenRequired = true
        precondition(!core.nativeAddonRemovalIsCurrent(b, target: final))
        facade.checkpointReopenRequired = false
        _ = loadEditor()
        precondition(!core.nativeAddonRemovalIsCurrent(b, target: final), "A reinstall during revoke retains the local copy")
        profiles.active = secondary
        facade.acknowledge(secondary, account: "shared", addons: "share_primary", rows: installed)
        precondition(core.captureNativeAddonEditTarget() == nil, "A shared viewer may still sort their personal list")
        profiles.active = main
        let store = IPTVPlaylistStore()
        let playlist = IPTVPlaylist(id: "feed_1", name: "Channels", kind: .m3u,
                                    transportUrl: "https://iptv.vortx.tv/c/feed_1/manifest.json", createdAt: Date())
        await registrationChecks(playlist, main: main)
        store.playlists = [playlist]
        let disabled = CoreDescriptor(transportUrl: playlist.transportUrl, disabled: true)
        func removePlaylist(_ item: IPTVPlaylist = playlist) async -> Bool {
            core.addonsForManagement = [disabled]
            facade.acknowledge(main, account: "local_only", addons: "own", rows: [disabled])
            store.playlists = [item]
            return await IPTVPlaylistAdmission.remove(item, target: core.captureNativeAddonEditTarget()!, core: core, store: store)
        }
        LiveStationPrivacy.settingsLocked = true
        core.addonsForManagement = [disabled, installed[0]]
        facade.acknowledge(main, account: "local_only", addons: "own", rows: core.addonsForManagement)
        let blockedOrder = capture()
        guard let lockedIndex = blockedOrder.rows.firstIndex(where: { $0.addon.transportUrl == playlist.transportUrl }),
              !blockedOrder.canMove, blockedOrder.editTarget(at: lockedIndex, core: core, profiles: profiles,
              revision: revision, signedIn: true) == nil else {
            print("FAIL a locked source can be moved or edited from the generic add-on list")
            exit(1)
        }
        let withheld = await removePlaylist()
        guard !withheld, store.playlists == [playlist], IPTVConverterClient.revoked.isEmpty,
              IPTVPlaylistAdmission.captureRegistration(core: core, store: store) == nil else {
            print("FAIL a protected playlist admitted removal or registration without approval")
            exit(1)
        }
        LiveStationPrivacy.settingsLocked = false
        print("PASS playlist protection fences registration and removal at submission")
        facade.onRemoval = {
            LiveStationPrivacy.settingsLocked = true
            return didRemove()
        }
        let changedDuringRemoval = await removePlaylist()
        guard !changedDuringRemoval, store.playlists == [playlist], IPTVConverterClient.revoked.isEmpty,
              store.removalPhase(playlist, owner: facade.session.scope.authenticatedData) == .uninstalled else {
            print("FAIL changing protection during removal still revoked the playlist")
            exit(1)
        }
        LiveStationPrivacy.settingsLocked = false
        print("PASS a protection change after native removal preserves the exact pending receipt for Main")
        let wrong = IPTVPlaylist(id: "feed_2", name: "Channels", kind: .m3u, transportUrl: playlist.transportUrl, createdAt: Date())
        facade.onRemoval = didRemove
        let malformed = await removePlaylist(wrong)
        precondition(!malformed && IPTVConverterClient.revoked.isEmpty && store.playlists == [wrong])
        facade.onRemoval = { _ = didRemove(); return false }
        let refused = await removePlaylist()
        precondition(!refused && IPTVConverterClient.revoked.isEmpty && store.playlists == [playlist])
        facade.onRemoval = { store.playlists[0].name = "New"; return didRemove() }
        let replacedLocally = await removePlaylist()
        precondition(!replacedLocally && IPTVConverterClient.revoked.isEmpty && store.playlists.first?.name == "New")
        facade.onRemoval = didRemove
        IPTVConverterClient.whileRevoking = { core.generation = UUID() }
        let previousViewer = await removePlaylist()
        precondition(!previousViewer && IPTVConverterClient.revoked == ["feed_1"] && store.playlists == [playlist])
        IPTVConverterClient.whileRevoking = nil
        let removedPlaylist = await removePlaylist()
        precondition(removedPlaylist && IPTVConverterClient.revoked == ["feed_1", "feed_1"] && store.playlists.isEmpty)
        IPTVConverterClient.serviceConfirmed = false
        let offlineRemoval = await removePlaylist()
        guard !offlineRemoval && store.playlists == [playlist] else {
            print("Unconfirmed service removal must retain the local playlist for retry")
            exit(1)
        }
        func retry(_ item: IPTVPlaylist = playlist) async -> Bool {
            core.addonsForManagement = [installed[0], installed[2], CoreDescriptor(transportUrl: "https://iptv.vortx.tv/c/other/manifest.json")]
            facade.acknowledge(main, account: "local_only", addons: "own", rows: core.addonsForManagement)
            return await IPTVPlaylistAdmission.remove(item, target: core.captureNativeAddonEditTarget()!, core: core, store: store)
        }
        let serviceCount = IPTVConverterClient.revoked.count
        let uninstallCount = facade.removals.count
        let retryOwner = facade.session.scope.authenticatedData
        precondition(store.removalPhase(playlist, owner: retryOwner) == .uninstalled)
        IPTVConverterClient.serviceConfirmed = true
        facade.session.scope.account = "replacement"
        let wrongAccount = await retry()
        precondition(!wrongAccount && IPTVConverterClient.revoked.count == serviceCount)
        facade.session.scope.account = "fixture"
        var replacement = playlist
        replacement.name = "Replacement"
        store.playlists = [replacement]
        let wrongItem = await retry(replacement)
        precondition(!wrongItem && IPTVConverterClient.revoked.count == serviceCount)
        store.playlists = [playlist]
        let changedCase = CoreDescriptor(transportUrl: playlist.transportUrl.replacingOccurrences(of: "iptv.", with: "IPTV."))
        core.addonsForManagement = [changedCase]
        facade.acknowledge(main, account: "local_only", addons: "own", rows: core.addonsForManagement)
        let aliasRemoval = await IPTVPlaylistAdmission.remove(playlist, target: core.captureNativeAddonEditTarget()!, core: core, store: store)
        precondition(!aliasRemoval && IPTVConverterClient.revoked.count == serviceCount)
        for url in [playlist.transportUrl + "?copy=1", playlist.transportUrl + "#copy",
                    playlist.transportUrl.replacingOccurrences(of: ".tv/", with: ".tv:443/"),
                    playlist.transportUrl.replacingOccurrences(of: "/c/", with: "/archive/%2e%2e/c/"),
                    playlist.transportUrl.replacingOccurrences(of: "feed_1", with: "feed%5F1")] {
            let other = CoreDescriptor(transportUrl: url)
            for rows in [[other], [disabled, other]] {
                core.addonsForManagement = rows
                facade.acknowledge(main, account: "local_only", addons: "own", rows: rows)
                let result = await IPTVPlaylistAdmission.remove(playlist, target: core.captureNativeAddonEditTarget()!, core: core, store: store)
                guard !result, IPTVConverterClient.revoked.count == serviceCount, facade.removals.count == uninstallCount else {
                    print("Another installation still needs the same converter playlist")
                    exit(1)
                }
            }
        }
        store.canFinish = false
        let diskFailure = await retry()
        precondition(!diskFailure && store.playlists == [playlist] && IPTVConverterClient.revoked.count == serviceCount + 1)
        precondition(store.removalPhase(playlist, owner: retryOwner) == .revoked)
        store.canFinish = true
        let finished = await retry()
        precondition(finished && store.playlists.isEmpty && store.phases.isEmpty)
        precondition(IPTVConverterClient.revoked.count == serviceCount + 1 && facade.removals.count == uninstallCount)
        store.playlists = [playlist]
        let missingReceipt = await retry()
        precondition(!missingReceipt && IPTVConverterClient.revoked.count == serviceCount + 1)
        store.canSave = false
        let unsaved = await removePlaylist()
        precondition(!unsaved && facade.removals.count == uninstallCount)
        store.canSave = true
        facade.onRemoval = { _ = didRemove(); return false }
        let unconfirmed = await removePlaylist()
        let merelyMissing = await retry()
        precondition(!unconfirmed && !merelyMissing && IPTVConverterClient.revoked.count == serviceCount + 1)
        let view = try String(contentsOfFile: "app/SourcesShared/IPTVSettingsView.swift", encoding: .utf8)
        precondition(!view.contains("core.installAddon(urlString: reg.manifestURL)"),
                     "An already installed slug is not a new playlist installation")
        precondition(view.contains("IPTVPlaylistAdmission.remove(playlist, target: target"))
        precondition(view.contains("IPTVPlaylistAdmission.install(slug: reg.slug, url: reg.manifestURL"))
        precondition(view.contains("IPTVPlaylistAdmission.retryRegistrations("))
        precondition(view.contains("store.saveRegistration("))
        precondition(!view.contains("Your details stay on this device"))
        precondition(view.contains("Task { @MainActor [m3uURL, xtreamHost, xtreamUser, xtreamPass] in"),
                     "Capture source fields at the tap before the registration task starts")
        precondition(view.contains("addSection.disabled(isWorking)"), "Do not clear edits made during registration")
        precondition(view.components(separatedBy: "IPTVConverterClient.revoke(").count == 3)
        let bridge = try String(contentsOfFile: "app/SourcesShared/CoreBridge.swift", encoding: .utf8)
        precondition(bridge.contains("if !requireExactIdentity, let cached = takeCachedManifest(normalized)"))
        precondition(bridge.contains("if requireExactIdentity && (normalized != urlString || finalURL.absoluteString != urlString)"))
        precondition(bridge.contains("if editing { action[\"expectedRegistry\"] = target.generation.uuidString }"))
        let source = try String(contentsOfFile: "app/SourcesShared/AddonsView.swift", encoding: .utf8)
        for token in ["ForEach(cards.rows)", ".contextMenu", ".accessibilityActions", "Label(\"Move Up\"",
                      "Label(\"Move Down\"", "cards.move(at:", "AddonReorderMove.upEnabled(",
                      "AddonReorderMove.downEnabled(", ".onMove {", "focused = next", "cards.remove(at:", "cards.editTarget(at:", "nativeAddonEditTargetIsCurrent(target)"] {
            precondition(source.contains(token), "Missing card or existing editor wiring: \(token)")
        }

        let editors = source.components(separatedBy: "struct AddonReorderView: View {")[1]
            .components(separatedBy: "/// Configure a configurable add-on.")[0]
        precondition(!editors.contains("core.addonsForManagement.count") && !editors.contains("editorProfileID"))
        precondition(editors.components(separatedBy: "let cards = AddonCardOrder(").count == 3)
        precondition(editors.contains("cards.move(from:") && editors.contains("cards.move(at:"))
        precondition(editors.contains(".onValueChange(of: editable ? cards.focusOrder : nil)"))
        precondition(editors.contains("PendingFocus.take(&pendingFocus, after:") && editors.contains("focused = nil"))
        precondition(editors.contains("pendingFocus = cards.move(at:") && editors.contains(".onDisappear { pendingFocus = nil }"))

        func batch(_ text: String) -> AddonManifestBatch {
            AddonManifestBatch(owner: loadEditor(), text: text)
        }
        let linkOne = "https://fixture.invalid/?v=one"
        let alias = "https://FIXTURE.invalid/manifest.json?v=one#other"
        let linkTwo = "https://fixture.invalid/?v=two"
        let queued = batch("  \(linkOne)  \n\n\(alias)\n\(linkTwo)\n\(c)")
        core.batchReceipts = [.alreadyInstalled, .installed, .failed(retryable: true, message: "Please retry.")]
        core.afterReceipt = { facade.registryGeneration = UUID() }
        let report = await queued.install(using: core)
        precondition(core.batchCalls == [linkOne, linkTwo, c], "Fold aliases but preserve configured links in order")
        precondition(report?.text == c && report?.hasFailures == true, "Retry only the failed link")
        precondition(report?.summary?.contains("1 already installed") == true &&
                     report?.summary?.contains("Added 1 add-on.") == true &&
                     report?.summary?.contains("Please retry.") == true)
        precondition(report?.summary?.contains("fixture.invalid") == false, "Never echo a configured URL in the result")
        core.batchReceipts = [.alreadyInstalled]
        let retry = await report?.install(using: core)
        precondition(retry?.text.isEmpty == true && retry?.hasFailures == false)
        precondition(retry?.summary == "1 already installed.", "An existing entry is not a new installation")
        core.batchCalls = []
        let staleBatch = batch(linkOne)
        core.generation = UUID()
        let skipped = await staleBatch.install(using: core)
        precondition(skipped == nil && core.batchCalls.isEmpty, "Do not submit a former viewer's draft")
        let interrupted = batch("\(a)\n\(b)")
        core.batchReceipts = [.installed]
        core.afterReceipt = { core.generation = UUID() }
        let switchedBatch = await interrupted.install(using: core)
        precondition(switchedBatch == nil && core.batchCalls == [a], "A profile switch must stop the batch")
        core.batchCalls = []
        core.batchReceipts = [.alreadyInstalled]
        core.afterReceipt = { profiles.needsPicker = true }
        let picker = await batch("\(a)\n\(b)").install(using: core)
        precondition(picker == nil && core.batchCalls == [a])
        profiles.needsPicker = false
        core.batchCalls = []
        core.batchReceipts = [.failed(retryable: true, message: "Later")]
        core.afterReceipt = { withUnsafeCurrentTask { $0?.cancel() } }
        let cancelled = await Task { @MainActor in await batch("\(a)\n\(b)").install(using: core) }.value
        precondition(cancelled == nil && core.batchCalls == [a], "Leaving cancels work even after the first failure")
        core.afterReceipt = nil
        for screen in ["StremioImportView", "NuvioImportView"] {
            let text = try String(contentsOfFile: "app/SourcesShared/\(screen).swift", encoding: .utf8)
            precondition(text.contains("AddonManifestBatchForm()") && !text.contains("await core.installAddon("))
        }
        let form = try String(contentsOfFile: "app/SourcesShared/StremioImportView.swift", encoding: .utf8)
        precondition(form.contains("work?.cancel()") && form.contains(".onDisappear { clear() }"))
        let installer = bridge.components(separatedBy: "func installAddonConfirmed(")[1]
            .components(separatedBy: "let installConfirmed = await")[0]
        let guards = installer.components(separatedBy: "guard !Task.isCancelled, addonPairingIsCurrent(), addonMutationStillAllowed(mutationToken)")
        precondition(guards.count == 4 && guards[1].contains("await AddonURLGuard.fetch(url)")
                     && guards[3].contains("dispatchCtx(action, beforeDispatch: clearTombstoneBeforeDispatch)"),
                     "Check cancellation, the pairing and the owner at entry, after fetching and before dispatch")
        print("Both add-on import screens preserve typed receipts, failed links and the original editor")
        print("Installed add-on card order, duplicate handling, live owner, remote reorder and existing controls passed")
    }
}
