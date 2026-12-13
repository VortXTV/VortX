#if os(iOS) || os(macOS)
import SwiftUI
#if os(macOS)
import AppKit
private typealias ControllerAnchorBase = NSView
#else
import UIKit
private typealias ControllerAnchorBase = UIView
#endif

/// Only an uncovered root in the navigation stack volunteers for the opening shortcut.
struct ControllerMenuShortcutKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension View {
    func controllerMenuShortcut(when available: Bool) -> some View {
        preference(key: ControllerMenuShortcutKey.self, value: available)
    }
}

struct ControllerMenuOpener: View {
    let open: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        ControllerMenuInput { event in
            // An idle screen consumes the first press. The held direction must not open the menu.
            NotificationCenter.default.post(name: Notification.Name("vortx.browseControllerActivity"), object: nil)
            if enabled && ControllerMenuStep.opens(event) { open() }
        }
        .frame(width: 0, height: 0)
    }
}

/// A native sheet keeps touch, keyboard and accessibility focus away from the content underneath.
/// The highlight is separate from the current tab. Only confirming a row can change destinations.
struct ControllerDestinationMenu: View {
    struct Item: Identifiable {
        let id: Int
        let title: String
        let icon: String
    }
    let items: [Item]
    let current: Int
    let choose: (Int) -> Void
    let cancel: () -> Void
    private static let cancelID = -1 // tab ids are non-negative

    @State private var highlight: Int?
    @FocusState private var keyboardFocus: Int?
    @AccessibilityFocusState private var spokenFocus: Int?
    @State private var family: ControllerGlyphFamily?
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Main navigation").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .focused($keyboardFocus, equals: Self.cancelID)
                    .accessibilityFocused($spokenFocus, equals: Self.cancelID)
                    .overlay {
                        if highlight == Self.cancelID {
                            RoundedRectangle(cornerRadius: 8).strokeBorder(.primary, lineWidth: 2).padding(-4)
                        }
                    }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(items) { item in
                            Button { choose(item.id) } label: {
                                HStack {
                                    Label(item.title, systemImage: item.icon)
                                    Spacer()
                                    if current == item.id { Image(systemName: "checkmark").accessibilityHidden(true) }
                                }
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                                .contentShape(Rectangle())
                                .background {
                                    if highlight == item.id {
                                        RoundedRectangle(cornerRadius: 12).strokeBorder(.primary, lineWidth: 2)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .focused($keyboardFocus, equals: item.id)
                            .accessibilityFocused($spokenFocus, equals: item.id)
                            .accessibilityAddTraits(current == item.id ? [.isSelected] : [])
                            .id(item.id)
                        }
                    }
                }
                .onValueChange(of: highlight) { id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
            Text(hint(spoken: false)).font(.footnote).accessibilityLabel(hint(spoken: true))
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 340, idealWidth: 400, minHeight: 320, idealHeight: 510)
        #endif
        .accessibilityAction(.escape) { cancel() }
        .background {
            ControllerMenuInput { event in
                guard enabled else { return }
                switch ControllerMenuStep.next(event, focused: highlight, visible: [Self.cancelID] + items.map(\.id)) {
                case .focus(let id): focus(id)
                case .choose(Self.cancelID): cancel()
                case .choose(let id): choose(id)
                case .dismiss: cancel()
                case .none: break
                }
            }
            .frame(width: 0, height: 0)
        }
        .onAppear {
            family = PlayerControllerPad.connectedFamily()
            focus(current)
        }
        .onReceive(PlayerControllerPad.changes) { _ in
            family = PlayerControllerPad.connectedFamily()
        }
        .onValueChange(of: keyboardFocus) { id in if let id { highlight = id } }
        .onValueChange(of: spokenFocus) { id in if let id { highlight = id } }
    }

    private func focus(_ id: Int) {
        highlight = id
        keyboardFocus = id
        spokenFocus = id
    }

    private func hint(spoken: Bool) -> String {
        let choose = PlayerControllerCopy.buttonName(.a, family: family ?? .generic, spoken: spoken)
        let back = PlayerControllerCopy.buttonName(.b, family: family ?? .generic, spoken: spoken)
        return String(localized: "Move with the D-pad or left stick. \(choose) chooses and \(back) cancels.")
    }
}

/// The shared pad hub has one owner at a time. Bind only in the actual key window, including
/// after a Mac sheet or a second iPad window takes focus. Never become the first responder.
@MainActor
private final class ControllerMenuAnchor: ControllerAnchorBase {
    private let input = GameControllerInput(context: .browse)
    var handle: ((ControllerInputEvent) -> Void)? {
        didSet { refresh() }
    }

    #if os(macOS)
    // A poster's contextual menu can track with the same key window and first responder.
    private var trackingDepth = 0
    private var menuTracking: Bool { trackingDepth > 0 }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watch(NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification)
        guard window != nil else { return }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(menuOpened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuClosed(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
    }

    @objc private func menuOpened(_ note: Notification) {
        trackingDepth += 1
        releasePad()
    }

    @objc private func menuClosed(_ note: Notification) {
        guard menuTracking else { return }
        trackingDepth -= 1
        refresh()
    }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        watch(UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification)
    }

    private func covered(_ controller: UIViewController) -> Bool {
        if controller.presentedViewController != nil { return true }
        return controller.children.contains { $0.viewIfLoaded?.window === window && covered($0) }
    }

    private func editing(_ view: UIView) -> Bool {
        if view.isFirstResponder && view is UIKeyInput { return true }
        return view.subviews.contains(where: editing)
    }
    #endif

    private func watch(_ gained: Notification.Name, _ lost: Notification.Name) {
        detach()
        guard let window else { return }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(becameKey(_:)), name: gained, object: window)
        center.addObserver(self, selector: #selector(resignedKey(_:)), name: lost, object: window)
        refresh()
    }

    @objc private func becameKey(_ note: Notification) { refresh() }
    @objc private func resignedKey(_ note: Notification) { releasePad() }

    private func refresh() {
        guard let window, window.isKeyWindow, handle != nil else { releasePad(); return }
        #if os(macOS)
        guard !menuTracking else { return }
        #endif
        input.onAction = { [weak self] event in
            guard let self, self.isFrontmost else { return }
            self.handle?(event)
        }
        input.start()
    }

    private var isFrontmost: Bool {
        guard let window, window.isKeyWindow else { return false }
        #if os(macOS)
        return NSApp.isActive && !menuTracking && window.attachedSheet == nil
            && (NSApp.modalWindow == nil || NSApp.modalWindow === window)
            && !(window.firstResponder is NSText) && !(window.firstResponder is NSTextField)
        #else
        guard window.windowScene?.activationState == .foregroundActive,
              var top = window.rootViewController else { return false }
        while let presented = top.presentedViewController { top = presented }
        guard let front = top.viewIfLoaded, !top.isBeingDismissed, !top.isBeingPresented else { return false }
        return isDescendant(of: front) && !covered(top) && !editing(front)
        #endif
    }

    private func releasePad() {
        input.onAction = nil
        input.stop()
    }

    func detach() {
        releasePad()
        NotificationCenter.default.removeObserver(self)
        #if os(macOS)
        trackingDepth = 0
        #endif
    }
}

private struct ControllerMenuInput {
    let handle: (ControllerInputEvent) -> Void
}

#if os(macOS)
extension ControllerMenuInput: NSViewRepresentable {
    func makeNSView(context: Context) -> ControllerMenuAnchor { ControllerMenuAnchor(frame: .zero) }
    func updateNSView(_ view: ControllerMenuAnchor, context: Context) { view.handle = handle }
    static func dismantleNSView(_ view: ControllerMenuAnchor, coordinator: ()) { view.handle = nil; view.detach() }
}
#else
extension ControllerMenuInput: UIViewRepresentable {
    func makeUIView(context: Context) -> ControllerMenuAnchor { ControllerMenuAnchor(frame: .zero) }
    func updateUIView(_ view: ControllerMenuAnchor, context: Context) { view.handle = handle }
    static func dismantleUIView(_ view: ControllerMenuAnchor, coordinator: ()) { view.handle = nil; view.detach() }
}
#endif
#endif
