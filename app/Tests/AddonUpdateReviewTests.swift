// Built by scripts/test-addon-update-review.sh. Only the editor state, network and engine are synthetic.
import Foundation

@MainActor enum AddonURLGuard {
    struct Rejection: Error { let message: String }
    static var calls = 0
    static var redirect: URL?
    static var duringFetch: (() -> Void)?
    static func fetch(_ url: URL) async -> Result<(Data, URL), Rejection> {
        calls += 1
        duringFetch?()
        return .success((Data(#"{"id":"fixture","name":"Updated"}"#.utf8), redirect ?? url))
    }
}

@MainActor enum LiveStationPrivacy {
    static var settingsLocked = false
    static func isLive(_ addon: CoreDescriptor) -> Bool { addon.transportUrl.contains("iptv.") }
    static func isLive(_ manifest: [String: Any], address: String) -> Bool { address.contains("iptv.") }
}

struct CoreDescriptor {
    struct Hints { var configurationRequired = false }
    struct Manifest { var behaviorHints: Hints? }
    let transportUrl: String
    var manifest = Manifest()
    var isProtected = false
}
struct CredentialScopeRegistry {
    static let shared = Self()
    func capture() -> Int { 1 }
}
enum AddonTombstones {
    static func forget(_ url: String) { fatalError("Native edit cleared a local removal") }
    static func tombstone(_ url: String) { fatalError("Native edit wrote a local removal") }
}
struct VortXSyncManager {
    static let shared = Self()
    func replaceInAppAddonOrder(oldTransportURL: String, newTransportURL: String) { fatalError() }
}

// These are direct editor actions. Pairing tests supply their own live sheet.
enum AddonPairingClient {
    static let previewPresentation: UUID? = nil
    static func isCurrent(_ presentation: UUID, viewer: UUID) -> Bool {
        fatalError("An ordinary edit attempted to use pairing")
    }
}

@MainActor final class CoreBridge {
    func captureAddonPairingViewer() -> UUID { viewer }
    static var shared = CoreBridge()
    typealias NativeNavigationTarget = UUID
    var viewer = UUID(), registry = UUID()
    var available = true
    var addonsForManagement: [CoreDescriptor] = []
    var rawAddonsByUrl: [String: [String: Any]] = [:]
    var actions: [[String: Any]] = []
    var manifestPreviewCache: [String: Bool] = [:]
    let usesNativeProfileState = true
    static let addonNeedsConfigurationMessage = "Configure first."
    func captureNativeAddonEditTarget(requirePublishedOrder: Bool = true) -> NativeAddonEditTarget? {
        available ? .init(viewer: viewer, generation: registry) : nil
    }
    func nativeNavigationTargetIsCurrent(_ target: UUID) -> Bool { viewer == target }
    func nativeAddonEditorIsCurrent(_ target: NativeAddonEditTarget) -> Bool { available && target.viewer == viewer }
    func capturePublicationToken() -> UUID { viewer }
    func addonMutationStillAllowed(_ token: UUID) -> Bool { viewer == token }
    func addonMutationFailureMessage(_ token: UUID, credential: Int) -> String { "Expired" }
    func takeCachedManifest(_ url: String) -> (manifest: [String: Any], canonicalURL: String)? { nil }
    static func isRetryable(_ rejection: AddonURLGuard.Rejection) -> Bool { false }
    func addonMutationAction(_ action: String, local: String) -> String { local }
    func dispatchCtx(_ action: [String: Any], beforeDispatch: (() -> Void)?) -> Bool {
        beforeDispatch?()
        actions.append(action)
        registry = UUID()
        return true
    }
    func awaitAddonInstalled(_ identity: String, replacingManifest: [String: Any]?,
                             expectedManifest: [String: Any]?) async -> Bool { true }
}

@MainActor final class AddonForm {
    let core = CoreBridge()
    var newAddonURL = "https://fixture.invalid/manifest.json?profile=one"
    var installOwner: CoreBridge.NativeAddonEditTarget?
    var installWork: Task<Void, Never>?
    var installing: Bool { installWork != nil }
    var installFailed = false
    var installMessage: String?
    var updateReview: CoreBridge.AddonUpdateReview?
    var addonSheet: String?
    var showPairing = false
    #if os(tvOS)
    var directEntryRequested = false
    var manifestFocused = false
    #endif
    var visibilityOperation = UUID()
    var visibilityUpdate: String?
    var visibilityMessages: [String: String] = [:]

    init() {
        AddonURLGuard.calls = 0
        AddonURLGuard.redirect = nil
        AddonURLGuard.duringFetch = nil
        core.addonsForManagement = [CoreDescriptor(transportUrl: newAddonURL)]
        core.rawAddonsByUrl[newAddonURL] = [
            "transportUrl": newAddonURL, "manifest": ["id": "fixture", "name": "Reviewed", "version": "1"],
        ]
        field.wrappedValue = newAddonURL
    }
    var field: Binding<String> { installField(core.captureNativeAddonEditTarget(requirePublishedOrder: false)) }
    func installAction() -> () -> Void {
        let editor = core.captureNativeAddonEditTarget(requirePublishedOrder: false)
        let text = field.wrappedValue
        return { self.install(editor, text: text) }
    }
    func submitDraft() { installAction()() }
    func settle() async {
        while installing { await Task.yield() }
    }
}

struct StoreAddon {
    let transportUrl = "https://store.invalid/manifest.json"
}

@MainActor final class AddonStoreForm {
    let core = CoreBridge()
    var installing: Set<String> = []
    func submit() { installStore(StoreAddon()) }
    func settle() async {
        while !installing.isEmpty { await Task.yield() }
    }
}

@MainActor final class AddonEditor {
    let addon: CoreDescriptor
    let target: CoreBridge.NativeAddonEditTarget
    var working = false, dismissed = false
    var message: String?
    var url: String
    init(_ form: AddonForm, address: String?) {
        CoreBridge.shared = form.core
        addon = form.core.addonsForManagement[0]
        target = form.core.captureNativeAddonEditTarget()!
        url = address ?? addon.transportUrl
    }
    func dismiss() { dismissed = true }
    func submit() async {
        update()
        while working { await Task.yield() }
    }
}

@main @MainActor enum AddonReviewTests {
    static func main() async {
        let protected = AddonForm()
        let station = "https://iptv.invalid/manifest.json"
        AddonURLGuard.duringFetch = { LiveStationPrivacy.settingsLocked = true }
        let result = await protected.core.installAddonConfirmed(urlString: station)
        guard case .failed = result, protected.core.actions.isEmpty else {
            print("FAIL locked Live installation dispatched after protection changed during fetch")
            exit(1)
        }
        LiveStationPrivacy.settingsLocked = false
        print("PASS Live installation rechecks protection after manifest fetch")
        for event in ["account", "session", "picker"] {
            let form = AddonForm()
            form.addonSheet = "edit"
            form.showPairing = true
            form.picker(true)
            form.leave()
            precondition(form.addonSheet == "edit" && form.showPairing, "presenting a sheet closed it")
            form.visibilityUpdate = "pending"
            form.visibilityMessages = ["row": "old"]
            let operation = form.visibilityOperation
            form.core.viewer = UUID()
            switch event {
            case "account": form.accountChanged()
            case "session": form.sessionChanged()
            default: form.picker(false)
            }
            precondition(form.addonSheet == nil && !form.showPairing, "\(event) left the previous viewer's add-on sheet open")
            precondition(form.visibilityOperation != operation && form.visibilityUpdate == nil && form.visibilityMessages.isEmpty)
            print("PASS \(event) retires open sheets and previous viewer's row messages")
        }
        let queuedCard = AddonStoreForm()
        queuedCard.submit()
        queuedCard.core.viewer = UUID()
        await queuedCard.settle()
        precondition(queuedCard.core.actions.isEmpty && AddonURLGuard.calls == 0,
                     "queued store install adopted a different account")
        print("PASS queued store install retires before fetching on an account change")
        queuedCard.submit()
        queuedCard.submit()
        queuedCard.core.registry = UUID()
        await queuedCard.settle()
        precondition(queuedCard.core.actions.count == 1 && AddonURLGuard.calls == 1)
        print("PASS new account can install once after an unrelated registry publication")
        AddonURLGuard.calls = 0
        let unavailable = AddonStoreForm()
        unavailable.core.available = false
        unavailable.submit()
        unavailable.core.available = true
        await unavailable.settle()
        precondition(unavailable.core.actions.isEmpty && AddonURLGuard.calls == 0)
        print("PASS a store tap while picking a viewer cannot apply after unlock")
        let pending = AddonForm()
        pending.core.addonsForManagement = []
        pending.core.rawAddonsByUrl = [:]
        pending.submitDraft()
        pending.core.viewer = UUID()
        await pending.settle()
        precondition(pending.core.actions.isEmpty && AddonURLGuard.calls == 0,
                     "queued install submitted a prior viewer's configured address")
        print("PASS new owner cannot inherit a queued install")
        let rebound = AddonForm()
        let oldField = rebound.field
        let oldAction = rebound.installAction()
        rebound.core.viewer = UUID()
        precondition(oldField.wrappedValue.isEmpty && rebound.field.wrappedValue.isEmpty)
        let freshAddress = "https://fresh.invalid/manifest.json?profile=two"
        rebound.field.wrappedValue = freshAddress
        oldField.wrappedValue = "https://fixture.invalid/manifest.json?profile=stale"
        oldAction()
        precondition(rebound.field.wrappedValue == freshAddress && oldField.wrappedValue.isEmpty)
        precondition(!rebound.installing && rebound.updateReview == nil && AddonURLGuard.calls == 0)
        rebound.core.registry = UUID()
        rebound.submitDraft()
        await rebound.settle()
        let installed = rebound.core.actions.first?["args"] as? [String: Any]
        precondition(installed?["transportUrl"] as? String == freshAddress && rebound.newAddonURL.isEmpty)
        print("PASS same-profile account change hides the link and retires stale bindings and buttons")
        let interrupted = AddonForm()
        interrupted.field.wrappedValue = freshAddress
        AddonURLGuard.duringFetch = { interrupted.core.viewer = UUID() }
        interrupted.submitDraft()
        await interrupted.settle()
        precondition(AddonURLGuard.calls == 1 && interrupted.core.actions.isEmpty)
        precondition(interrupted.newAddonURL.isEmpty && interrupted.installOwner == nil && interrupted.installMessage == nil)
        print("PASS account change during download clears the draft and suppresses late success")
        let cancelled = AddonForm()
        cancelled.field.wrappedValue = freshAddress
        cancelled.submitDraft()
        let former = cancelled.installWork!
        cancelled.leave()
        await former.value
        precondition(former.isCancelled && cancelled.newAddonURL.isEmpty && cancelled.installOwner == nil)
        precondition(cancelled.core.actions.isEmpty && AddonURLGuard.calls == 0 && cancelled.installMessage == nil)
        print("PASS leaving cancels the pending single-link install")
        func reject(_ name: String, fetches: Int = 0, cleared: Bool = false, _ change: (AddonForm) -> Void) async {
            let form = AddonForm()
            let tap = form.prompt()
            change(form)
            tap()
            await form.settle()
            precondition(form.core.actions.isEmpty, "\(name) dispatched an unintended mutation")
            precondition(AddonURLGuard.calls == fetches, name)
            if cleared {
                precondition(form.newAddonURL.isEmpty && form.installMessage == nil && form.installOwner == nil, name)
            } else {
                precondition(form.installFailed && !form.newAddonURL.isEmpty, name)
                precondition(form.installMessage?.contains("profile=") == false, "Never echo configured addresses")
            }
            print("PASS \(name)")
        }
        await reject("sync removal while confirming") { form in
            form.core.addonsForManagement = []
            form.core.rawAddonsByUrl = [:]
            form.core.registry = UUID()
        }
        await reject("same-address reinstall") { $0.core.registry = UUID() }
        await reject("viewer changed", cleared: true) { $0.core.viewer = UUID() }
        await reject("access revoked", cleared: true) { $0.core.available = false }
        await reject("configured URL edited") { $0.newAddonURL += "changed" }
        await reject("descriptor changed") { form in
            form.core.rawAddonsByUrl[form.newAddonURL]?["manifest"] = ["id": "fixture", "name": "Other"]
        }
        await reject("redirect to a new configuration", fetches: 1) { _ in
            AddonURLGuard.redirect = URL(string: "https://fixture.invalid/manifest.json?profile=two")
        }
        await reject("redirect to another installed configuration", fetches: 1) { form in
            let other = "https://fixture.invalid/manifest.json?profile=other"
            form.core.addonsForManagement.append(CoreDescriptor(transportUrl: other))
            form.core.rawAddonsByUrl[other] = ["transportUrl": other, "manifest": ["id": "other"]]
            AddonURLGuard.redirect = URL(string: other)
        }
        await reject("registry advanced during download", fetches: 1) { form in
            AddonURLGuard.duringFetch = { form.core.registry = UUID() }
        }
        await reject("descriptor withdrawn during download", fetches: 1) { form in
            AddonURLGuard.duringFetch = { form.core.rawAddonsByUrl = [:] }
        }
        let queued = AddonForm()
        queued.prompt()()
        queued.core.registry = UUID()
        await queued.settle()
        precondition(queued.installFailed && queued.core.actions.isEmpty && AddonURLGuard.calls == 0)
        print("PASS registry advanced between tap and task")
        let form = AddonForm()
        let original = form.core.registry
        form.prompt()()
        await form.settle()
        precondition(form.core.actions.count == 1 && !form.installFailed && form.newAddonURL.isEmpty)
        let action = form.core.actions[0]
        precondition(action["action"] as? String == "ReplaceAddonLocal")
        precondition(action["expectedRegistry"] as? String == original.uuidString)
        print("PASS current review refreshes the same installation")
        let fresh = await form.core.installAddonConfirmed(urlString: "https://fresh.invalid/manifest.json")
        precondition(fresh == .installed && form.core.actions.last?["action"] as? String == "InstallAddonLocal")
        print("PASS ordinary install")
        let edit = AddonForm()
        let existing = await edit.core.installAddonConfirmed(urlString: edit.newAddonURL)
        precondition(existing == .alreadyInstalled && AddonURLGuard.calls == 0)
        let changed = await edit.core.installAddonConfirmed(urlString: "https://fixture.invalid/manifest.json?profile=two",
                                                           replacingDescriptor: edit.core.addonsForManagement[0])
        precondition(changed == .installed && edit.core.actions.last?["action"] as? String == "ReplaceAddonLocal")
        print("PASS ordinary duplicate detection and explicit Change URL")
        let other = "https://fixture.invalid/manifest.json?profile=two"
        for address: String? in [nil, "  https://FIXTURE.invalid/?profile=one#preview  "] {
            let form = AddonForm()
            let editor = AddonEditor(form, address: address)
            AddonURLGuard.redirect = URL(string: other)
            await editor.submit()
            precondition(form.core.actions.isEmpty, "editor refresh followed a redirect into an unreviewed installation")
            precondition(!editor.dismissed && editor.message?.contains("profile=") == false && AddonURLGuard.calls == 1)
            print("PASS editor rejects a redirected refresh")
        }
        for address: String? in [nil, other] {
            let form = AddonForm()
            let editor = AddonEditor(form, address: address)
            await editor.submit()
            precondition(editor.dismissed && editor.message == nil && form.core.actions.count == 1)
            let args = form.core.actions[0]["args"] as? [String: [String: Any]]
            precondition(args?["old"]?["transportUrl"] as? String == form.newAddonURL)
            precondition(args?["new"]?["transportUrl"] as? String == (address ?? form.newAddonURL))
            print("PASS editor applies only the requested address")
        }
    }
}
