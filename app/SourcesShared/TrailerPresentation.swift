import SwiftUI

private enum HomeTrailerFocusKey: EnvironmentKey {
    static let defaultValue: TrailerFocus? = nil
}

extension EnvironmentValues {
    var homeTrailerFocus: TrailerFocus? {
        get { self[HomeTrailerFocusKey.self] }
        set { self[HomeTrailerFocusKey.self] = newValue }
    }
}

/// A single, already mounted video surface. Expansion has no resolver, network or transport API.
@MainActor final class TrailerPresentation: ObservableObject {
    @Published private(set) var expanded = false
    @Published var videoSize = CGSize.zero
    var show: (() -> Bool)?
    var hide: (() -> Void)?
    private var focus: TrailerFocus?
    private var audibleAtExpansion = false

    func expand(focus: TrailerFocus?, audible: Bool, current: () -> Bool) {
        guard !expanded, let show, current() else { return }
        focus?.hold()
        guard show() else { focus?.release(); return }
        self.focus = focus
        audibleAtExpansion = audible
        expanded = true
    }

    func soundAllowed(inline: Bool) -> Bool { expanded ? audibleAtExpansion : inline }

    func close() {
        guard expanded else { return }
        expanded = false
        hide?()
        focus?.release()
        focus = nil
    }

    func retire() {
        close()
        show = nil
        hide = nil
    }
}

struct TrailerExpandAction: Equatable, Sendable {
    let owner: ObjectIdentifier
    let audible: Bool
    let perform: @MainActor @Sendable () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.owner == rhs.owner && lhs.audible == rhs.audible }
}

struct TrailerExpandKey: PreferenceKey {
    static let defaultValue: TrailerExpandAction? = nil
    static func reduce(value: inout TrailerExpandAction?, nextValue: () -> TrailerExpandAction?) {
        if let next = nextValue() { value = next }
    }
}

extension View {
    /// The TV remote keeps its current poster seat. No focusable control is added above the rails.
    func trailerExpandControl(trailing: CGFloat = 16) -> some View {
        modifier(TrailerExpandControl(trailing: trailing))
    }
}

private struct TrailerExpandControl: ViewModifier {
    let trailing: CGFloat
    @State private var action: TrailerExpandAction?

    #if os(tvOS)
    private var expandCommand: (() -> Void)? {
        guard action != nil else { return nil }
        return { action?.perform() }
    }
    #endif

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(TrailerExpandKey.self) { [binding = $action] in binding.wrappedValue = $0 }
            .onDisappear { action = nil }
            #if os(tvOS)
            .onPlayPauseCommand(perform: expandCommand)
            .accessibilityActions {
                if let action { Button("Expand preview") { action.perform() } }
            }
            .overlay(alignment: .topTrailing) {
                if action != nil {
                    Label("Expand preview", systemImage: "playpause.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 20).padding(.vertical, 10).background(.black.opacity(0.82), in: Capsule())
                        .padding(32).allowsHitTesting(false).trailerChrome()
                }
            }
            #else
            .overlay(alignment: .topTrailing) {
                if let action {
                    Button { action.perform() } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.body.weight(.semibold)).foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(.black.opacity(0.82), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Expand preview")
                    .help("Expand preview")
                    .padding(.top, 16).padding(.trailing, trailing)
                }
            }
            #endif
    }
}

extension View {
    /// Only the Metal plane travels. The scrim, label, idle clock and source owner stay in the hero.
    func trailerViewport(_ presentation: TrailerPresentation) -> some View {
        TrailerViewport(plane: TrailerPlane(presentation: presentation, video: self))
    }
}

private struct TrailerPlane<Video: View>: View {
    @ObservedObject var presentation: TrailerPresentation
    let video: Video
    @AppStorage(BrowseRendering.framingKey) private var mode = "fill"
    @AppStorage(BrowseRendering.focalKey) private var focal = "center"

    var body: some View {
        GeometryReader { viewport in
            let framing = TrailerFraming(mode: presentation.expanded ? "fit" : mode, focal: focal)
            // The native plane already fills and centers. Keep its full drawable resolution by default.
            let rect = framing.mode == "fill" && focal == "center"
                ? CGRect(origin: .zero, size: viewport.size)
                : framing.frame(video: presentation.videoSize, viewport: viewport.size)
            // Scaling at composition time bounds the drawable itself to the visible viewport,
            // even for a portrait clip zoomed into a wide TV hero.
            let magnification = max(1, rect.width / max(1, viewport.size.width), rect.height / max(1, viewport.size.height))
            video
                .frame(width: rect.width / magnification, height: rect.height / magnification)
                .scaleEffect(magnification)
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .background(.black)
        .clipped()
        .ignoresSafeArea()
        .overlay(alignment: .topTrailing) {
            if presentation.expanded {
                Button { presentation.close() } label: {
                    Label("Close preview", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.body.weight(.semibold))
                        #if !os(tvOS)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18).frame(minHeight: 44)
                        .background(.black.opacity(0.85), in: Capsule())
                        #endif
                }
                #if os(tvOS)
                .onExitCommand { presentation.close() }
                .onPlayPauseCommand { presentation.close() }
                #else
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                #endif
                .padding()
            }
        }
    }
}

#if os(macOS)
private struct TrailerViewport<Video: View>: NSViewControllerRepresentable {
    let plane: TrailerPlane<Video>

    func makeNSViewController(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.install(plane)
        return anchor
    }

    func updateNSViewController(_ anchor: Anchor, context: Context) {
        anchor.host?.rootView = plane
    }

    static func dismantleNSViewController(_ anchor: Anchor, coordinator: ()) { anchor.retire() }

    final class Anchor: NSViewController {
        var host: NSHostingController<TrailerPlane<Video>>?
        private weak var previous: NSResponder?

        override func loadView() { view = NSView() }

        func install(_ plane: TrailerPlane<Video>) {
            let host = NSHostingController(rootView: plane)
            self.host = host
            addChild(host)
            move(to: view)
            plane.presentation.show = { [weak self] in
                guard let self, let window = view.window, window.isKeyWindow, window.attachedSheet == nil,
                      let root = window.contentView, let host = self.host else { return false }
                previous = window.firstResponder
                move(to: root)
                window.makeFirstResponder(host.view)
                return true
            }
            plane.presentation.hide = { [weak self] in
                guard let self else { return }
                move(to: view)
                if let previous { view.window?.makeFirstResponder(previous) }
                previous = nil
            }
        }

        private func move(to parent: NSView) {
            guard let child = host?.view else { return }
            child.removeFromSuperview()
            child.frame = parent.bounds
            child.autoresizingMask = [.width, .height]
            parent.addSubview(child)
        }

        func retire() {
            host?.rootView.presentation.retire()
            host?.view.removeFromSuperview()
            host?.removeFromParent()
            host = nil
        }
    }
}
#else
private struct TrailerViewport<Video: View>: UIViewControllerRepresentable {
    let plane: TrailerPlane<Video>

    func makeUIViewController(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.install(plane)
        return anchor
    }

    func updateUIViewController(_ anchor: Anchor, context: Context) {
        anchor.host?.rootView = plane
    }

    static func dismantleUIViewController(_ anchor: Anchor, coordinator: ()) { anchor.retire() }

    final class Anchor: UIViewController {
        var host: UIHostingController<TrailerPlane<Video>>?

        func install(_ plane: TrailerPlane<Video>) {
            let host = UIHostingController(rootView: plane)
            self.host = host
            attach()
            plane.presentation.show = { [weak self] in
                guard let self, let window = view.window, window.isKeyWindow,
                      window.rootViewController?.presentedViewController == nil,
                      let host = self.host, host.parent === self else { return false }
                detach()
                // Keep the underlying hero mounted, with all its route and visibility guards live.
                host.modalPresentationStyle = .overFullScreen
                host.isModalInPresentation = true
                present(host, animated: false)
                if host.presentingViewController == nil { attach(); return false }
                return true
            }
            plane.presentation.hide = { [weak self] in
                guard let self, let host = self.host else { return }
                host.dismiss(animated: false) { [weak self] in self?.attach() }
            }
        }

        private func attach() {
            guard let host, host.parent == nil else { return }
            addChild(host)
            host.view.frame = view.bounds
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(host.view)
            host.didMove(toParent: self)
        }

        private func detach() {
            guard let host, host.parent === self else { return }
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }

        func retire() {
            host?.rootView.presentation.retire()
            detach()
            host = nil
        }
    }
}
#endif
