#if (os(iOS) || os(tvOS)) && VORTX_AETHER_ENGINE
import AVKit
import Combine

/// One attachment to the active Aether display layer. AVKit owns visibility,
/// Aether owns playback, and the app owns the request latch and chat policy.
@MainActor
final class AetherPictureInPicture: ObservableObject {
    @Published private(set) var state = AVPlayerPictureInPictureState()
    var pictureInPictureGeneration: UInt64 { state.generation }
    var isPictureInPicturePossible: Bool { state.isAvailable }
    var isPictureInPictureActive: Bool { state.isActive }
    var isPictureInPictureTransitioning: Bool { state.isTransitioning }
    var pictureInPictureTransition: AVPlayerPictureInPictureState.Transition? { state.transition }

    private var controller: AVPictureInPictureController?
    private var delegate: AVPlayerPiPDelegateBridge?
    private var observations: [NSKeyValueObservation] = []
    private var update: ((AVPictureInPictureController, Bool) -> Bool)?

    func attach(_ source: AVPictureInPictureController,
                update: @escaping (AVPictureInPictureController, Bool) -> Bool) {
        guard controller !== source else { return }
        invalidate()
        let callback = AVPlayerPiPDelegateBridge(controllerID: ObjectIdentifier(source)) { [weak self] event in
            self?.receive(event)
        }
        controller = source
        delegate = callback
        self.update = update
        source.delegate = callback
        #if os(iOS)
        // Explicit starts only. Background audio outside PiP keeps its own setting.
        source.canStartPictureInPictureAutomaticallyFromInline = false
        #endif
        let generation = state.attach(supported: true, possible: source.isPictureInPicturePossible,
                                      active: source.isPictureInPictureActive)
        callback.activate(generation: generation)
        observations = [
            source.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak callback] value, _ in
                callback?.observe(value, generation: generation)
            },
            source.observe(\.isPictureInPictureActive, options: [.initial, .new]) { [weak callback] value, _ in
                callback?.observe(value, generation: generation)
            }
        ]
    }

    func invalidate() {
        guard let source = controller else { return }
        #if os(tvOS)
        let stopping = state.transition == .stopping
        #else
        let shouldStop = source.isPictureInPictureActive || state.isTransitioning
        #endif
        delegate?.retire()
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        source.delegate = nil
        delegate = nil
        controller = nil
        let retiredUpdate = update
        update = nil
        state.invalidate()
        _ = retiredUpdate?(source, false)
        #if os(tvOS)
        source.retireTVPictureInPicture(stopping: stopping)
        #else
        if shouldStop { source.stopPictureInPicture() }
        #endif
    }

    func startPictureInPicture() -> Bool {
        guard let source = controller, source.isPictureInPicturePossible,
              !source.isPictureInPictureActive, state.requestStart() != nil else { return false }
        // Arm synchronously before AVKit can background the app. The normal
        // callback mailbox may be one main-queue turn behind will-start.
        guard update?(source, true) == true, controller === source else {
            if controller === source { invalidate() }
            return false
        }
        source.startPictureInPicture()
        return true
    }

    func stopPictureInPicture() -> Bool {
        guard let source = controller, source.isPictureInPictureActive,
              state.requestStop() != nil else { return false }
        source.stopPictureInPicture()
        return true
    }

    private func receive(_ event: AVPlayerPiPDelegateBridge.Event) {
        guard let source = controller, event.controllerID == ObjectIdentifier(source),
              state.generation == event.generation else { return }
        var next = state
        let generation = event.generation
        switch event.kind {
        case .willStart: next.willStart(generation: generation)
        case .didStart(let possible, let active):
            next.didStart(possible: possible, active: active, generation: generation)
        case .willStop: next.willStop(generation: generation)
        case .didStop(let possible, let active):
            next.didStop(possible: possible, active: active, generation: generation)
        case .failedToStart: next.failStart(generation: generation)
        case .observed(let possible, let active):
            next.observe(possible: possible, active: active, generation: generation)
        }
        guard next != state else { return }
        let active = next.isActive || next.isTransitioning
        guard update?(source, active) == true, controller === source else {
            if controller === source { invalidate() }
            return
        }
        state = next
    }
}
#endif
