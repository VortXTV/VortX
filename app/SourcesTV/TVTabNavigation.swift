import SwiftUI

/// The root of each tab registers its own stack. A focused tab button, a SwiftUI focus proxy
/// and a temporarily empty focus system all leave the same navigation history in place.
@MainActor protocol TVTabStack: AnyObject {
    var depth: Int { get }
    var isFrontmost: Bool { get }
    func popOne(ifCurrent: @escaping @MainActor () -> Bool)
}

@MainActor final class TVTabNavigation: ObservableObject {
    private struct Entry {
        weak var stack: (any TVTabStack)?
    }

    @Published private var entries: [Int: Entry] = [:]
    @Published private(set) var homeHasDestination = false

    func attach(_ stack: any TVTabStack, tab: Int) {
        if entries[tab]?.stack !== stack { entries[tab] = Entry(stack: stack) }
        refresh(stack, tab: tab)
    }

    func refresh(_ stack: any TVTabStack, tab: Int) {
        guard tab == 0, entries[tab]?.stack === stack else { return }
        let pushed = stack.depth > 0
        if homeHasDestination != pushed { homeHasDestination = pushed }
    }

    func reset(tab: Int) {
        entries.removeValue(forKey: tab)
        if tab == 0, homeHasDestination { homeHasDestination = false }
    }

    func hasDestination(tab: Int) -> Bool {
        (entries[tab]?.stack?.depth ?? 0) > 0
    }

    /// A delayed visibility repair belongs only to the selected, still-mounted root.
    func canRestoreMenu(_ stack: any TVTabStack, tab: Int) -> Bool {
        entries[tab]?.stack === stack && stack.depth == 0 && stack.isFrontmost
    }

    /// A nil action leaves the native Menu behaviour intact at Home. Re-read depth on every
    /// press, including repeated presses between SwiftUI updates. Never pop a replaced stack.
    func exitAction(tab: Int, available: @autoclosure @escaping () -> Bool,
                    returnHome: @escaping () -> Void) -> (() -> Void)? {
        guard available() else { return nil }
        if tab == 7 { return { if available() { returnHome() } } } // The room has no navigation stack.
        guard let stack = entries[tab]?.stack, tab != 0 || stack.depth > 0 else { return nil }
        let current = { @MainActor [weak self, weak stack] in
            guard let self, let stack else { return false }
            return self.entries[tab]?.stack === stack && stack.isFrontmost && available()
        }
        return { [weak stack] in
            guard let stack, current() else { return }
            if stack.depth > 0 {
                stack.popOne(ifCurrent: current)
            } else if tab != 0 {
                returnHome()
            }
        }
    }
}

/// Request focus once per visible control as a page loads. A directional move ends the
/// handoff so a later source or metadata response cannot steal focus from the viewer.
@MainActor final class TVDetailEntryFocus {
    enum Slot { case loading, retry, series, finding, watch, empty }
    var userMoved = false
    private var last: Slot?

    func claim(_ slot: Slot, enabled: Bool, cancelled: Bool) -> Bool {
        guard enabled, !cancelled, !userMoved, slot != last else { return false }
        last = slot
        return true
    }
}

#if os(tvOS)
import UIKit

extension EnvironmentValues {
    @Entry var tvTabNavigation: TVTabNavigation? = nil
    @Entry var tvShellCovered = false
    @Entry var tvDetailEntry: TVDetailEntryFocus? = nil
}

private extension TVTabNavigation {
    func mayRequestFocus(_ slot: TVDetailEntryFocus.Slot) -> Bool {
        for entry in entries.values {
            guard let stack = entry.stack as? UINavigationController, stack.isFrontmost,
                  let page = stack.topViewController else { continue }
            // The series grid may already have placed focus on the current episode.
            if slot == .series, let focused = UIFocusSystem.focusSystem(for: page)?.focusedItem,
               page.contains(focused) { return false }
            return true
        }
        return false
    }
}

extension UINavigationController: TVTabStack {
    var depth: Int { max(0, viewControllers.count - 1) }

    var isFrontmost: Bool {
        guard viewIfLoaded?.window?.isKeyWindow == true,
              let selected = tabBarController?.selectedViewController else { return false }
        var current = topViewController
        var selectedTab = false
        while let page = current {
            if page.presentedViewController != nil || page.isBeingDismissed { return false }
            if page === selected { selectedTab = true }
            current = page.parent
        }
        return selectedTab
    }

    func popOne(ifCurrent: @escaping @MainActor () -> Bool) {
        guard depth > 0, let page = topViewController else { return }
        // UIKit rejects overlapping transitions. A press during a push belongs only to the
        // incoming page, even if another push, modal or tab switch wins before completion.
        if let transitionCoordinator, transitionCoordinator.animate(alongsideTransition: nil, completion: {
            [weak self, weak page] context in
            guard !context.isCancelled, let self, let page, self.topViewController === page,
                  ifCurrent(), self.depth > 0 else { return }
            self.popViewController(animated: true)
        }) { return }
        popViewController(animated: true)
    }
}

/// Place on the content INSIDE each tab's NavigationStack. Only a first push or a last pop
/// changes whether Home needs a handler. Deeper pushes are read directly at command time.
/// This uses public containment and appearance callbacks and leaves SwiftUI's delegate alone.
struct TVTabStackAnchor: UIViewControllerRepresentable {
    let tab: Int
    @Environment(\.tvTabNavigation) private var navigation
    @Environment(\.tvShellCovered) private var covered

    func makeUIViewController(context: Context) -> Observer {
        let observer = Observer()
        observer.tabTag = tab
        observer.owner = navigation
        return observer
    }

    func updateUIViewController(_ observer: Observer, context: Context) {
        observer.owner = navigation
        observer.covered = covered
    }

    final class Observer: UIViewController {
        weak var owner: TVTabNavigation?
        var tabTag = 0
        var covered = false
        private var returning = false
        private var repair: Task<Void, Never>?

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            record(appearing: true)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            record(appearing: true)
            guard returning, let stack = navigationController else { return }
            returning = false
            // The pop can finish before UIKit commits the final tab-bar layout. Recheck
            // after the transition, without changing selection or moving poster focus.
            repair?.cancel()
            repair = Task { @MainActor [weak self, weak stack] in
                for pass in 0...1 {
                    if pass == 0 { await Task.yield() }
                    else { do { try await Task.sleep(for: .milliseconds(400)) } catch { return } }
                    guard !Task.isCancelled, let self, let stack else { return }
                    guard !self.covered, self.navigationController === stack,
                          self.viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
                          self.owner?.canRestoreMenu(stack, tab: self.tabTag) == true,
                          let tabs = stack.tabBarController else { continue }
                    TabBarHealer.restoreRoot(tabs, settled: pass == 1)
                }
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            repair?.cancel()
            repair = nil
            returning = true
            record(appearing: false)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            record(appearing: false)
        }

        private func record(appearing: Bool) {
            guard let stack = navigationController, stack.tabBarController != nil else { return }
            // UIKit can call into the observer during a SwiftUI update. Let the stack finish
            // changing its controller array before publishing the root/destination edge.
            Task { @MainActor [weak self, weak stack, weak owner, tabTag] in
                guard let stack, let owner else { return }
                if appearing {
                    guard self != nil, stack.viewIfLoaded?.window != nil else { return }
                    owner.attach(stack, tab: tabTag)
                } else {
                    owner.refresh(stack, tab: tabTag)
                }
            }
        }
    }
}

private struct TVDetailEntryFocusModifier<Value: Hashable>: ViewModifier {
    let binding: FocusState<Value>.Binding
    let target: Value
    let slot: TVDetailEntryFocus.Slot
    @Environment(\.isEnabled) private var enabled
    @Environment(\.tvShellCovered) private var covered
    @Environment(\.scenePhase) private var phase
    @Environment(\.tvTabNavigation) private var navigation
    @Environment(\.tvDetailEntry) private var entry

    func body(content: Content) -> some View {
        content
            .defaultFocus(binding, target)
            .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
                guard let entry, !entry.userMoved,
                      let update = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
                      !update.focusHeading.isEmpty else { return }
                entry.userMoved = true
            }
            .task(id: enabled && !covered && phase == .active ? slot : nil) {
                guard let entry, enabled, !covered, phase == .active else { return }
                // Wait for the newly mounted control to join the focus system. SwiftUI cancels
                // this task on replacement, dismissal or another push.
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                guard entry.claim(slot, enabled: navigation?.mayRequestFocus(slot) ?? true,
                                  cancelled: Task.isCancelled) else { return }
                binding.wrappedValue = target
            }
    }
}

extension View {
    func tvDetailEntryFocus<Value: Hashable>(_ binding: FocusState<Value>.Binding,
                                               _ target: Value, slot: TVDetailEntryFocus.Slot) -> some View {
        modifier(TVDetailEntryFocusModifier(binding: binding, target: target, slot: slot))
    }
}
#endif
