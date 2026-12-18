import Combine
import Foundation
import os

/// The roster is authoritative for explicit profile edits. Local backups and profile
/// publication can change the presentation without ever authoring such an edit.
@MainActor final class NativeBadgeProjection: ObservableObject {
    static let shared = NativeBadgeProjection()
    private nonisolated static let supported: Bool = {
        guard let runtime = try? VortxNativeRuntime(abi: VortxCABI(), ownerID: "profile", ownerName: "Profile") else { return false }
        defer { _ = runtime.close() }
        guard let reply = try? runtime.resolve(#"{"kind":"profile_features"}"#) else { return false }
        return NativeBadgeRecord.accepts(reply)
    }()
    nonisolated static var enabled: Bool {
        RemoteConfig.snapshot.isFeatureOn("profileBadgeSync", default: false) && supported
    }

    struct Basis: Equatable, Sendable {
        let target: PlaybackMutationTarget
        let record: NativeBadgeRecord
        let viewer: SourceBadgeViewer
        let generation: UInt64
    }

    private struct Edit {
        let basis: Basis
        let previous: SourceBadgeChoice
        let next: SourceBadgeChoice
    }

    @Published private(set) var basis: Basis?
    private let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let defaults: UserDefaults
    private var observations = Set<AnyCancellable>()
    private var candidate: (PlaybackMutationTarget, NativeBadgeRecord)?
    private var applied: Basis?
    private var pending: Edit?
    private var draining = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let profiles = ProfileStore.shared
        func observe<P: Publisher>(_ publisher: P) where P.Failure == Never {
            publisher.dropFirst().sink { [weak self] _ in
                guard let self else { return }
                generation.withLock { $0 &+= 1 }
                pending = nil
                basis = nil
                // @Published fires before the picker or roster has actually changed.
                Task { @MainActor [weak self] in self?.reconcile() }
            }.store(in: &observations)
        }
        struct Member: Equatable { let id: UUID; let child: Bool }
        observe(profiles.$profiles.map { $0.map { Member(id: $0.id, child: $0.isKids) } }.removeDuplicates())
        observe(profiles.$activeID.removeDuplicates())
        observe(profiles.$pickedThisLaunch)
    }

    func publish(state: VortxJSON, target: PlaybackMutationTarget,
                 acknowledging receipt: (previous: NativeBadgeRecord, change: SourceBadgePatch)? = nil) {
        if Self.enabled, case .native(let binding?) = target, case .account = binding.credential.scope,
           let record = NativeBadgeRecord(state: state, id: binding.profileID.uuidString) {
            candidate = (target, record)
        } else {
            candidate = nil
        }
        if let receipt, candidate?.1.confirms(receipt.previous, change: receipt.change) == true {
            reconcile(acknowledging: receipt.previous)
        } else { reconcile() }
    }

    func reconcile(acknowledging previous: NativeBadgeRecord? = nil) {
        let profiles = ProfileStore.shared
        guard let (target, record) = candidate, Self.enabled, !profiles.needsPicker, profiles.active?.isKids == false,
              case .native(let binding?) = target, profiles.nativePreferenceProjectionMatches(target),
              let viewer = profiles.sourceBadgeViewer, viewer.profile == record.id,
              viewer.prefix == SourceBadgeChoice.ownerPrefix(binding.credential.namespace) else {
            if basis != nil { basis = nil }
            pending = nil
            return
        }
        let current = Basis(target: target, record: record, viewer: viewer, generation: generation.withLock { $0 })
        guard basis != current else { return }
        let old = applied.flatMap { $0.viewer == viewer ? $0.record.values : nil }
        let local = SourceBadgeChoice.read(viewer.key, defaults: defaults)
        var next = record.values.difference(from: old).applied(to: local)
        // Only a confirmed predecessor from this picker can advance an in-flight slider edit.
        // An independent revision must not implicitly authorise a rewrite of the new value.
        if let queued = pending, queued.basis.record == previous,
           queued.basis.viewer == viewer, queued.basis.target == target,
           queued.basis.generation == current.generation, queued.next == local {
            let followUp = SourceBadgePatch(from: queued.previous, to: queued.next)
            let baseline = record.values.difference(from: old).applied(to: queued.previous)
            next = followUp.applied(to: baseline)
            pending = Edit(basis: current, previous: baseline, next: next)
        } else { pending = nil }
        applied = current
        basis = current
        if local != next {
            VortXSyncManager.suppressHousekeeping { [defaults, next] in
                SourceBadgeChoice.store(next, profile: viewer.key, defaults: defaults)
            }
        }
    }

    func choose(_ value: SourceBadgeChoice, from previous: SourceBadgeChoice, viewer: SourceBadgeViewer, basis captured: Basis?) {
        let profiles = ProfileStore.shared
        guard value != previous, viewer == profiles.sourceBadgeViewer, !profiles.needsPicker,
              captured == basis, SourceBadgeChoice.read(viewer.key, defaults: defaults) == previous else { return }
        if let captured {
            guard captured.viewer == viewer, profiles.active?.isKids == false,
                  profiles.nativePreferenceProjectionMatches(captured.target) else { return }
        }
        SourceBadgeChoice.store(value, profile: viewer.key, defaults: defaults)
        guard let captured, Self.enabled else { return }
        pending = Edit(basis: captured, previous: pending?.previous ?? previous, next: value)
        guard !draining else { return }
        draining = true
        Task { await drain() }
    }

    private func drain() async {
        defer { draining = false }
        while pending != nil {
            // Coalesce a colour slider's intermediate picks without delaying local display.
            try? await Task.sleep(for: .milliseconds(100))
            guard let edit = pending else { return }
            pending = nil
            let expected = edit.basis
            let change = SourceBadgePatch(from: edit.previous, to: edit.next)
            let profiles = ProfileStore.shared
            guard expected == basis, Self.enabled, expected.viewer == profiles.sourceBadgeViewer,
                  !profiles.needsPicker, profiles.active?.isKids == false, profiles.nativePreferenceProjectionMatches(expected.target),
                  SourceBadgeChoice.read(expected.viewer.key, defaults: defaults) == edit.next,
                  !change.isEmpty else { continue }
            do {
                try await CoreBridge.shared.saveNativeSourceBadges(change, expected: expected.record, target: expected.target) { [generation] in
                    generation.withLock { $0 == expected.generation } && Self.enabled
                }
            } catch {
                // A stale or rejected edit stays local. Never retry it against a replacement profile.
                continue
            }
        }
    }
}
