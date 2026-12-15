import Foundation

/// Which live screen receives game controller presses.
///
/// GameController keeps one handler per button of each controller, so screens cannot each install their own: the
/// newest screen would take the buttons, and an older one stopping later would clear them from under it. SwiftUI
/// often starts a replacing player (the next episode, say) before it stops the one it replaces, which made exactly
/// that happen. One shared list decides instead: the most recently started screen that has not stopped gets the
/// presses, and when it stops the screen started before it takes over again. Screens are held weakly, so one freed
/// without stopping is simply forgotten.
final class ControllerInputOwners<Owner: AnyObject> {
    private struct Entry {
        weak var owner: Owner?
    }

    private var entries: [Entry] = []

    /// The screen that receives presses now.
    var current: Owner? {
        forgetFreed()
        return entries.last?.owner
    }

    /// Every live screen, oldest first: all of them redraw their button hints when a controller changes.
    var all: [Owner] {
        forgetFreed()
        return entries.compactMap(\.owner)
    }

    var isEmpty: Bool { all.isEmpty }

    /// Put `owner` on top. Returns the screen it took the presses from, which must let go of anything it was
    /// holding (a held seek, a repeating move); nil when `owner` already had them or nobody did.
    @discardableResult
    func start(_ owner: Owner) -> Owner? {
        let previous = current
        entries.removeAll { $0.owner === owner }
        entries.append(Entry(owner: owner))
        return previous === owner ? nil : previous
    }

    /// Take `owner` off the list. Returns the screen that gets the presses back when `owner` had them; nil when
    /// `owner` was not the one receiving presses, or nobody is left.
    @discardableResult
    func stop(_ owner: Owner) -> Owner? {
        let wasCurrent = current === owner
        entries.removeAll { $0.owner === owner }
        return wasCurrent ? current : nil
    }

    private func forgetFreed() {
        entries.removeAll { $0.owner == nil }
    }
}
