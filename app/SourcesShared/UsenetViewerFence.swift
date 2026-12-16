#if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER) || VORTX_PROTECTED_CONTROL_TEST
import Combine
import Foundation
import os

/// Picker presentation and child status can change without replacing the playback
/// profile. Retire the captured operation synchronously, before any actor hop.
@MainActor final class UsenetViewerFence {
    private nonisolated let live = OSAllocatedUnfairLock(initialState: true)
    private var observers = Set<AnyCancellable>()

    private init() {}

    /// The original row and its add-on must remain available through the last
    /// file write. Never grant a replacement row access to the selected files.
    static func captureSource(epoch: Int, events: AnyPublisher<Int, Never>,
                              installed: AnyPublisher<Bool, Never>,
                              selection: @escaping ProtectedNzbControl.Current) -> ProtectedNzbControl.Current? {
        let fence = UsenetViewerFence(), live = fence.live
        var received = false
        events.combineLatest(installed).sink { next, present in
            received = true
            if next != epoch || !present { live.withLock { $0 = false } }
        }.store(in: &fence.observers)
        guard received, live.withLock({ $0 }), selection() else { return nil }
        return { fence.live.withLock { $0 } && selection() }
    }

    static func capture() -> ProtectedNzbControl.Current? {
        let profiles = ProfileStore.shared
        guard !profiles.needsPicker, let viewer = profiles.active, !viewer.isKids,
              profiles.activeID == viewer.id else { return nil }
        let fence = UsenetViewerFence()
        let live = fence.live, id = viewer.id, disabled = viewer.disabledAddons
        profiles.$activeID.dropFirst().sink { next in
            if next != id { live.withLock { $0 = false } }
        }.store(in: &fence.observers)
        // A manual picker on a single-profile device can publish false twice.
        profiles.$pickedThisLaunch.dropFirst().sink { picked in
            if !picked { live.withLock { $0 = false } }
        }.store(in: &fence.observers)
        profiles.$profiles.dropFirst().sink { roster in
            guard let active = roster.first(where: { $0.id == id }), !active.isKids,
                  active.disabledAddons == disabled, profiles.pickedThisLaunch || roster.count == 1 else {
                live.withLock { $0 = false }
                return
            }
        }.store(in: &fence.observers)
        return { fence.live.withLock { $0 } }
    }
}
#endif
