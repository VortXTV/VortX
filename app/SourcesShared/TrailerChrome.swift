import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A burst of pointer moves or remote swipes only extends one deadline.
/// The visible view changes twice, when the deadline expires and on the first
/// subsequent interaction. The clock holds no event, title or profile data.
@MainActor
final class TrailerIdleClock {
    private(set) var deadline = ContinuousClock.now

    func wake(at now: ContinuousClock.Instant = .now) {
        deadline = now + .seconds(5)
    }

    func didIdle(at now: ContinuousClock.Instant = .now) -> Bool { now >= deadline }

    static func canFade(moving: Bool, activeScene: Bool, voiceOver: Bool, highContrast: Bool,
                        reduceTransparency: Bool, reduceMotion: Bool) -> Bool {
        moving && activeScene && !voiceOver && !highContrast && !reduceTransparency && !reduceMotion
    }
}

private enum TrailerChromeKey: EnvironmentKey {
    static let defaultValue = false
}

private enum TrailerIdleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The viewer has left a moving preview alone for five seconds, so its sound may start.
    /// This says nothing about the page around it. See `trailerChromeReceded`.
    var trailerIdle: Bool {
        get { self[TrailerIdleKey.self] }
        set { self[TrailerIdleKey.self] = newValue }
    }

    /// Only a page that opted in with `fadesPage` gives its controls up to an idle preview.
    var trailerChromeReceded: Bool {
        get { self[TrailerChromeKey.self] }
        set { self[TrailerChromeKey.self] = newValue }
    }
}

private struct TrailerChrome: ViewModifier {
    @Environment(\.trailerChromeReceded) private var receded

    func body(content: Content) -> some View {
        content
            #if os(tvOS)
            // Preserve the remote focus target while the trailer fills the screen.
            .opacity(receded ? 0.02 : 1)
            #else
            .opacity(receded ? 0.55 : 1)
            #endif
            .animation(receded ? .easeOut(duration: 0.4) : nil, value: receded)
    }
}

extension View {
    /// Apply only to a foreground element or the gradient above a preview.
    func trailerChrome() -> some View { modifier(TrailerChrome()) }

    /// `fadesPage` is for Home and Discover, where the viewer is only looking around. Every other
    /// page keeps its controls and source search readable for as long as it is open.
    func trailerIdleScope(fadesPage: Bool = false,
                          onPlaying: @escaping @MainActor (Bool) -> Void = { _ in }) -> some View {
        modifier(TrailerIdleScope(fadesPage: fadesPage, onPlaying: onPlaying))
    }
}

private struct TrailerIdleScope: ViewModifier {
    let fadesPage: Bool
    let onPlaying: @MainActor (Bool) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var moving = false
    @State private var continues = false
    @State private var audible = false
    @State private var expanded = false
    @State private var bufferingHold = false
    @State private var receded = false
    @State private var clock = TrailerIdleClock()

    func body(content: Content) -> some View {
        // All previews start silently. Waiting for audible output here would prevent
        // the transition that opens the audio gate.
        let preview = moving
        let active = TrailerIdleClock.canFade(moving: preview || (continues && receded), activeScene: scenePhase == .active,
                                              voiceOver: voiceOver, highContrast: contrast == .increased,
                                              reduceTransparency: reduceTransparency, reduceMotion: reduceMotion)
        content
            .environment(\.trailerIdle, active && receded)
            .environment(\.trailerChromeReceded, fadesPage && active && receded)
            .onPreferenceChange(TrailerBackdropMovingKey.self) { [binding = $moving] in
                binding.wrappedValue = $0
            }
            .onPreferenceChange(TrailerContinuesKey.self) { [binding = $continues] in
                binding.wrappedValue = $0
            }
            .onPreferenceChange(TrailerBackdropPlayingKey.self) { [binding = $audible] in
                binding.wrappedValue = $0
            }
            .onPreferenceChange(TrailerExpandedKey.self) { [binding = $expanded] in
                binding.wrappedValue = $0
            }
            .onPreferenceChange(TrailerBackdropBufferingHoldKey.self) { [binding = $bufferingHold] in
                binding.wrappedValue = $0
            }
            // Hold the featured title through the idle delay, even when a slow start
            // left less than five seconds before the next automatic rotation.
            .onValueChange(of: active || audible || expanded || bufferingHold) { playing in onPlaying(playing) }
            .onDisappear {
                onPlaying(false)
                moving = false
                continues = false
                audible = false
                expanded = false
                bufferingHold = false
                wake()
            }
            #if os(iOS)
            .onContinuousHover { phase in
                if active, case .active = phase { wake() }
            }
            #endif
            .background {
                if active {
                    inputProbe
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("vortx.browseControllerActivity"))
                            .receive(on: DispatchQueue.main)) { _ in wake() }
                        .task(id: receded) {
                            guard !receded else { return }
                            clock.wake()
                            while !Task.isCancelled {
                                do { try await Task.sleep(until: clock.deadline, clock: .continuous) }
                                catch { return }
                                guard !Task.isCancelled else { return }
                                if clock.didIdle() { receded = true; return }
                            }
                        }
                        .onDisappear { wake() }
                }
            }
    }

    private var inputProbe: some View {
        #if os(macOS)
        TrailerWindowProbe(onActivity: wake)
        #else
        AmbientActivityProbe(onActivity: wake)
            .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
                // Artwork and list updates also produce focus notifications while the viewer is idle.
                guard let update = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
                      !update.focusHeading.isEmpty else { return }
                wake()
            }
            #if os(iOS)
            // Follow momentum and external trackpad scrolling after the initial touch.
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY.rounded() } action: { _ in wake() }
            #endif
        #endif
    }

    private func wake() {
        clock.wake()
        if receded { receded = false }
    }
}

#if os(macOS)
/// Observe only this preview's key window. No key values are read or stored,
/// and the first gesture still reaches the button or scroll view under it.
private struct TrailerWindowProbe: NSViewRepresentable {
    let onActivity: @MainActor () -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onActivity = onActivity
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) { view.onActivity = onActivity }
    static func dismantleNSView(_ view: ProbeView, coordinator: ()) { view.retire() }

    final class ProbeView: NSView {
        var onActivity: (@MainActor () -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            retire()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged, .scrollWheel,
                .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved, .magnify, .swipe, .rotate]) {
                [weak self] event in
                if let self, let window = self.window, event.window === window, window.isKeyWindow {
                    self.onActivity?()
                }
                return event
            }
        }

        func retire() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
#endif
