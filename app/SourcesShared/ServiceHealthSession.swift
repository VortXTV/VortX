import Combine
import Foundation

/// Admit collection only for the current unlocked, acknowledged profile. The history sees
/// a random visit, never the profile, an account, a credential or an installed add-on.
@MainActor
final class ServiceHealthSession: ObservableObject {
    static let shared = ServiceHealthSession()
    @Published private(set) var owner: UUID?
    @Published private(set) var accessRevision: UInt64 = 0

    private struct Installation: Equatable {
        let selection: UUID
        let installation: UUID
        let accountEpoch: UUID
        let credentialGeneration: UInt64
    }

    private var installation: Installation?
    private var subscriptions: Set<AnyCancellable> = []

    func start() {
        guard subscriptions.isEmpty else { return }
        let profiles = ProfileStore.shared
        let sync = VortXSyncManager.shared
        let core = CoreBridge.shared
        // Published sends from willSet. Revoke synchronously even on a round trip
        // within a single render, and only read settled state after publication.
        func watch<P: Publisher>(_ publisher: P) where P.Failure == Never {
            publisher.dropFirst().sink { [weak self] _ in self?.retire() }.store(in: &subscriptions)
        }
        watch(profiles.$activeID.removeDuplicates())
        watch(profiles.$pickedThisLaunch)
        profiles.$profiles.dropFirst().sink { [weak self] incoming in
            let next = incoming.first { $0.id == profiles.activeID }
            let current = profiles.active
            if next?.isKids != current?.isKids || next?.hasPin != current?.hasPin
                || next?.usesEngineHistory != current?.usesEngineHistory {
                self?.retire()
            }
        }.store(in: &subscriptions)
        watch(sync.$accountRestoreState.removeDuplicates())
        watch(sync.accountReconnectChanges)
        watch(sync.$nativeOwnAccountResyncUnavailable.removeDuplicates())
        watch(sync.$isSignedIn.removeDuplicates())
        for notice in [LegacyWatchOwnership.sessionDidChange, VortXSyncManager.credentialScopeDidChangeNote] {
            NotificationCenter.default.publisher(for: notice)
                .sink { [weak self] _ in self?.retire() }.store(in: &subscriptions)
        }
        // A passive read racing a sign-in or sign-out deliberately returns unknown.
        // Re-evaluate after the final boundary closes, without polling credentials.
        for notice in [TraktAuth.sessionDidSettle, SIMKLAuth.sessionDidSettle] {
            NotificationCenter.default.publisher(for: notice)
                .sink { [weak self] _ in self?.accessRevision &+= 1 }.store(in: &subscriptions)
        }
        core.homeProfilePublished.sink { [weak self] _ in self?.reconcile() }.store(in: &subscriptions)
        TraktAuthBoundary.observe(key: "service-health") { [weak self] _ in
            ServiceHealthHistory.shared.retire([.trakt])
            Task { @MainActor in self?.accessRevision &+= 1 }
        }
        SIMKLAuthBoundary.observe(key: "service-health") { [weak self] _ in
            ServiceHealthHistory.shared.retire([.simkl])
            Task { @MainActor in self?.accessRevision &+= 1 }
        }
        reconcile()
    }

    private func retire() {
        ServiceHealthHistory.shared.activate(nil)
        installation = nil
        if owner != nil { owner = nil }
        Task { @MainActor [weak self] in self?.reconcile() }
    }

    private func currentInstallation() -> Installation? {
        let profiles = ProfileStore.shared
        let sync = VortXSyncManager.shared
        guard let profile = profiles.active, !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              !profile.isKids, sync.accountRestoreState != .restoring,
              sync.accountRestoreState != .failed, !sync.accountReconnectRequired,
              !sync.nativeOwnAccountResyncUnavailable.contains(profile.id),
              let selection = LegacyWatchOwnership.captureApplicationEpoch() else { return nil }
        let target = CoreBridge.shared.captureNativePlaybackTarget()
        guard case .native(let binding?) = target, let epoch = binding.accountGeneration,
              binding.profileID == profile.id, profiles.nativePreferenceProjectionMatches(target) else { return nil }
        return Installation(selection: selection, installation: binding.sessionGeneration, accountEpoch: epoch,
                            credentialGeneration: binding.credential.generation)
    }

    private func reconcile() {
        let current = ProfileStore.activeIsKids() ? nil : currentInstallation()
        guard current != installation else { return }
        installation = current
        let next = current == nil ? nil : UUID()
        ServiceHealthHistory.shared.activate(next)
        owner = next
    }

    func isCurrent(_ expected: UUID) -> Bool {
        guard owner == expected, let installation,
              installation.selection == LegacyWatchOwnership.captureApplicationEpoch() else { return false }
        let target = CoreBridge.shared.captureNativePlaybackTarget()
        guard case .native(let binding?) = target,
              binding.sessionGeneration == installation.installation,
              binding.accountGeneration == installation.accountEpoch,
              binding.credential.generation == installation.credentialGeneration else { return false }
        return ProfileStore.shared.nativePreferenceProjectionMatches(target)
    }
}
