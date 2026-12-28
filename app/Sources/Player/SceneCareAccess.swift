import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// This is the same acknowledged, unrestricted native viewer that can keep private
/// recommendation choices. The stable binding stamp and the transient epoch do different
/// jobs: a saved edit survives relaunch, an old editor never survives a profile round trip.
@MainActor struct SceneCareAccess {
    private let viewer: RecommendationFeedback.Viewer
    private let target: PlaybackMutationTarget
    private let stamp: String
    let store: SceneCareStore

    static func locally(_ work: @escaping @MainActor () -> Void) {
        VortXSyncManager.suppressHousekeeping(work)
    }

    private init?(_ target: PlaybackMutationTarget) {
        guard let viewer = RecommendationFeedback.shared.viewer,
              case .native(let binding?) = target, Self.installed?.target == target,
              let stamp = Self.installed?.roster.stamp(for: binding.profileID, deleted: ProfileStore.shared.deletedProfileIDs),
              !VortXSyncManager.shared.accountSignInAgainRequired else { return nil }
        self.stamp = stamp
        self.viewer = viewer
        self.target = target
        self.store = SceneCareStore(profile: binding.profileID, stamp: stamp)
    }

    var current: Bool {
        guard case .native(let binding?) = target, Self.installed?.target == target,
              Self.installed?.roster.stamp(for: binding.profileID, deleted: ProfileStore.shared.deletedProfileIDs) == stamp else { return false }
        return RecommendationFeedback.shared.viewer == viewer && !VortXSyncManager.shared.accountSignInAgainRequired
            && !Self.sharedDisplay
    }

    func matches(_ other: Self) -> Bool { viewer == other.viewer && target == other.target && stamp == other.stamp && current }

    static var sharedDisplay: Bool {
        #if os(macOS)
        return NSScreen.screens.contains { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return true }
            return CGDisplayIsInMirrorSet(id.uint32Value) != 0
        }
        #else
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.contains { scene in
            if scene.screen.mirrored != nil { return true }
            if #available(iOS 17, tvOS 17, *) { return scene.traitCollection.sceneCaptureState == .active }
            return scene.screen.isCaptured
        }
        #endif
    }

    static func hasEdits(_ target: PlaybackMutationTarget) -> Bool {
        guard case .native(let binding?) = target else { return false }
        return UserDefaults.standard.object(forKey: SceneCareStore.prefix + binding.profileID.uuidString) != nil
    }

    static func input(_ playback: PlayerReplayTools.Input?, target: PlaybackMutationTarget,
                      meta: PlaybackMeta?, stream: CoreStream?, hint: String?) -> PlayerSceneCare.Input? {
        guard let playback, playback.current, let meta, let access = SceneCareAccess(target),
              PlaybackProblemViewer.inPlayer(playback.player), !sharedDisplay else { return nil }
        let signature = stream.map(StreamRanking.signature) ?? hint ?? ""
        let description = signature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty, description.lowercased() != "unknown" else { return nil }
        let hints = stream?.behaviorHints
        let items = [signature, hints?.filename ?? "", hints?.videoHash ?? "",
                     String(hints?.videoSize ?? -1), String(stream?.fileIdx ?? -1)]
        let release = items.map { String($0.utf8.count) + ":" + $0 }.joined()
        guard let title = SceneCareTitle(type: meta.type, library: meta.libraryId, video: meta.videoId,
                                         season: meta.season, episode: meta.episode, release: release,
                                         duration: playback.duration) else { return nil }
        return .init(playback: playback, title: title, access: access)
    }

    static let ownerChanged = Notification.Name("sceneCare.ownerChanged")
    private static var installed: (target: PlaybackMutationTarget, roster: SceneCareRoster,
                                   viewer: String?, lifetime: DownloadSubtitleLifetime)?

    static func seasonBinding(for target: PlaybackMutationTarget)
        -> (roster: String, viewer: String, lifetime: DownloadSubtitleLifetime)? {
        guard case .native(let binding?) = target, let installed, installed.target == target,
              let viewer = RecommendationFeedback.shared.viewer, viewer.target == target,
              viewer.stamp == installed.viewer, !VortXSyncManager.shared.accountSignInAgainRequired,
              let stamp = installed.roster.stamp(for: binding.profileID, deleted: ProfileStore.shared.deletedProfileIDs)
        else { return nil }
        return (stamp, viewer.stamp, installed.lifetime)
    }

    private static func retire() {
        guard installed != nil else { return }
        installed?.lifetime.retire()
        installed = nil
        NotificationCenter.default.post(name: ownerChanged, object: nil)
        NotificationCenter.default.post(name: DownloadSubtitleFile.changed, object: nil)
    }

    private static var verifiedAccount: UUID? {
        let sync = VortXSyncManager.shared
        guard case .account(let id) = CredentialScopeRegistry.shared.ownerMark().scope, sync.isSignedIn,
              !sync.accountSignInAgainRequired, sync.account?.id == id.uuidString.lowercased(),
              UserDefaults.standard.string(forKey: DevicePlaybackMemory.ownerKey) == sync.account?.id else { return nil }
        return id
    }

    /// Only the acknowledged roster for this device owner can remove a viewer's data.
    static func reconcile(retaining ids: Set<UUID>, state: VortxJSON, target: PlaybackMutationTarget) {
        guard case .native(let binding?) = target, target.stillOwnsCurrentContext(core: .shared) else { return }
        guard ids.contains(binding.profileID) else { retire(); return }
        switch binding.credential.scope {
        case .account(let id):
            guard verifiedAccount == id else { retire(); return }
        case .signedOutDevice:
            guard !VortXSyncManager.shared.isSignedIn, VortXSyncManager.shared.account == nil,
                  UserDefaults.standard.string(forKey: DevicePlaybackMemory.ownerKey) == DevicePlaybackMemory.signedOutOwner
            else { retire(); return }
        }
        let namespace = binding.credential.namespace
        guard let registry = CoreBridge.shared.nativeRegistryBinding, registry.scope.account == namespace,
              registry.profileID == binding.profileID.uuidString, state["activeProfileId"] == .string(registry.profileID),
              let next = SceneCareRoster(ids: ids, state: state, namespace: namespace,
                                         ownerProfileID: registry.scope.ownerProfileID) else { retire(); return }
        let viewer = RecommendationFeedback.shared.admittedStamp(for: target)
        guard installed?.target != target || installed?.roster != next || installed?.viewer != viewer else { return }
        let changed = installed?.roster != next
        installed?.lifetime.retire()
        installed = (target, next, viewer, DownloadSubtitleLifetime())
        if changed { locally { next.prune() } }
        let root = DownloadSubtitleFile.applicationSupport
        for id in next.deleted {
            OfflineLibrary.shared.retire(profile: id, namespace: namespace)
            DownloadSubtitleFile.removeProfile(id, namespace: namespace, in: root)
        }
        for id in ids {
            DownloadSubtitleFile.reconcileSeason(id, namespace: namespace, roster: next.stamps[id],
                                                viewer: id == binding.profileID ? viewer : nil, in: root)
        }
        NotificationCenter.default.post(name: ownerChanged, object: nil)
        NotificationCenter.default.post(name: DownloadSubtitleFile.changed, object: nil)
    }

    static func forget(_ deleted: Set<String>) {
        guard !deleted.isEmpty else { return }
        if case .native(let binding?)? = installed?.target, deleted.contains(binding.profileID.uuidString) {
            retire()
        }
        let scope = CredentialScopeRegistry.shared.ownerMark().scope
        switch scope {
        case .account(let id): guard verifiedAccount == id else { return }
        case .signedOutDevice:
            guard !VortXSyncManager.shared.isSignedIn, VortXSyncManager.shared.account == nil,
                  UserDefaults.standard.string(forKey: DevicePlaybackMemory.ownerKey) == DevicePlaybackMemory.signedOutOwner
            else { return }
        }
        let primary = CoreBridge.shared.nativeRegistryBinding?.scope.ownerProfileID
        locally {
            for raw in deleted {
                guard let id = UUID(uuidString: raw), id != UserProfile.ownerID, id.uuidString != primary else { continue }
                OfflineLibrary.shared.retire(profile: id, namespace: scope.storageNamespace)
                DownloadSubtitleFile.removeProfile(id, namespace: scope.storageNamespace, in: DownloadSubtitleFile.applicationSupport)
                SceneCareStore.forget(id)
            }
        }
    }
}

extension PlayerEngine {
    @MainActor var sceneCareOverlay: SubtitleOverlayView? {
        if let av = self as? AVPlayerEngineController { return av.subtitleOverlay }
        #if VORTX_AETHER_ENGINE
        if let alternate = self as? AetherEngineController { return alternate.subtitleOverlay }
        #endif
        return nil
    }

    @MainActor var sceneCareCanMute: Bool {
        #if os(macOS)
        // Muting this route would also reset the viewer's manually raised level.
        if let mpv = self as? MPVMetalViewController, mpv.macVolumeBoost != nil { return false }
        #endif
        return replayMute != nil
    }
}
