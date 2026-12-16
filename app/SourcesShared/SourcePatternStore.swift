import Combine
import CryptoKit
import Foundation

/// Sync consent and exceptions never enter the shared register. A remote update replaces
/// only the shared list. The editor retains its original register until the user reviews it.
@MainActor
final class SourcePatternStore: ObservableObject {
    static let shared = SourcePatternStore()

    struct State {
        let id: UUID
        let owner: CoreBridge.SourcePatternOwner
        let key: String
        let kids: Bool
        let enabled: Bool
        let exceptions: SourcePatternTerms?
        let baseline: VortxJSON?
        let saved: SourcePatternTerms?
    }

    @Published private(set) var state: State?
    private var operation: CoreBridge.NativeXperienceTarget?
    private var cancellables = Set<AnyCancellable>()

    private init() {
        ProfileStore.shared.$activeID.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.retire()
        }.store(in: &cancellables)
        // Published emits before the picker actually changes. Revoke immediately on lock and
        // wait for the selected profile to be committed before loading anything on unlock.
        ProfileStore.shared.$pickedThisLaunch.dropFirst().sink { [weak self] picked in
            if picked { Task { @MainActor [weak self] in self?.refresh() } }
            else { self?.retire() }
        }.store(in: &cancellables)
        for name in [CoreBridge.xperienceContextChangedNote, VortXSyncManager.credentialScopeDidChangeNote] {
            NotificationCenter.default.publisher(for: name).sink { @Sendable [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.checkOwner() }
                } else {
                    Task { @MainActor [weak self] in self?.checkOwner() }
                }
            }.store(in: &cancellables)
        }
    }

    private func checkOwner() {
        if let state, !CoreBridge.shared.sourcePatternOwnerIsCurrent(state.owner) { retire() }
    }

    private func retire() {
        if let operation { CoreBridge.shared.retireNativeXperienceTarget(operation) }
        state = nil
        SourcePreferences.shared.publishPatternTerms([])
    }

    func refresh() {
        let core = CoreBridge.shared
        guard let owner = core.sourcePatternOwner(), let profile = ProfileStore.shared.active else { retire(); return }
        if let state, !core.sourcePatternOwnerIsCurrent(state.owner) || state.kids != profile.isKids { retire() }
        let digest = SHA256.hash(data: Data((owner.namespace + "|" + owner.profile.uuidString).utf8))
        let key = "vortx.streams.sourceLimits.patternSync." + owner.profile.uuidString + "." + digest.map { String(format: "%02x", $0) }.joined()
        let defaults = UserDefaults.standard
        let enabled = defaults.bool(forKey: key)
        let exceptions = SourcePatternTerms.localExceptions(defaults.object(forKey: key + ".except"))
        var baseline: VortxJSON?
        var saved: SourcePatternTerms?
        if enabled {
            do {
                baseline = try core.sourcePatternRegister(owner)
                switch baseline?["value"] {
                case .string(let raw): saved = try SourcePatternTerms.decode(raw)
                case .null: saved = .empty
                case nil where baseline == nil: saved = .empty
                default: break
                }
            } catch { saved = nil }
        }
        guard core.sourcePatternOwnerIsCurrent(owner) else { retire(); return }
        let id = state.flatMap { $0.enabled == enabled ? $0.id : nil } ?? UUID()
        state = State(id: id, owner: owner, key: key, kids: profile.isKids, enabled: enabled,
                      exceptions: exceptions, baseline: baseline, saved: saved)
        let active = saved?.active(except: exceptions ?? .empty, enabled: enabled, kids: profile.isKids) ?? []
        SourcePreferences.shared.publishPatternTerms(active)
    }

    private func current(_ original: State) -> Bool {
        guard let state else { return false }
        return state.id == original.id && !original.kids && ProfileStore.shared.active?.isKids == false &&
            CoreBridge.shared.sourcePatternOwnerIsCurrent(original.owner)
    }

    func enable(_ enabled: Bool, original: State) {
        guard current(original), original.enabled != enabled else { return }
        if let operation { CoreBridge.shared.retireNativeXperienceTarget(operation) }
        UserDefaults.standard.set(enabled, forKey: original.key)
        refresh()
    }

    func toggleException(_ term: String, original: State) throws {
        guard current(original), original.enabled, let local = original.exceptions,
              state?.exceptions == local, state?.baseline == original.baseline,
              SourcePatternTerms.localExceptions(UserDefaults.standard.object(forKey: original.key + ".except")) == local,
              original.saved?.terms.contains(term) == true || local.terms.contains(term) else {
            throw SourcePatternTerms.Failure.changed
        }
        let exceptions = try local.toggling(term)
        UserDefaults.standard.set(exceptions.wire, forKey: original.key + ".except")
        refresh()
    }

    func save(_ terms: SourcePatternTerms, original: State) async throws {
        let core = CoreBridge.shared
        guard current(original), operation == nil, original.enabled, original.saved != nil,
              state?.baseline == original.baseline, terms != original.saved,
              UserDefaults.standard.bool(forKey: original.key) else { throw SourcePatternTerms.Failure.changed }
        let target = try core.captureNativeXperienceTarget()
        operation = target
        defer {
            core.retireNativeXperienceTarget(target)
            operation = nil
            refresh()
        }
        try await core.saveSourcePatterns(terms, owner: original.owner, baseline: original.baseline, target: target)
    }
}
