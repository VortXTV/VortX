// swiftc -swift-version 6 app/SourcesTV/TVTabNavigation.swift app/Tests/TVTabNavigationTests.swift -o tv-tab-tests
import Foundation

@MainActor
private final class Stack: TVTabStack {
    var pages: [String]
    var isFrontmost = true
    var depth: Int { pages.count - 1 }
    var pops = 0

    init(_ pages: String...) { self.pages = pages }

    func popOne(ifCurrent: @escaping @MainActor () -> Bool) {
        guard ifCurrent(), depth > 0 else { return }
        pages.removeLast()
        pops += 1
    }
}

@main
private struct TVTabNavigationTests {
    @MainActor static func main() {
        var failures = 0, checks = 0
        func check(_ passed: Bool, _ why: String) {
            checks += 1
            if !passed { failures += 1; print("FAIL \(why)") }
        }
        let router = TVTabNavigation()
        var homes = 0
        func back(_ tab: Int, available: Bool = true) -> (() -> Void)? {
            router.exitAction(tab: tab, available: available) { homes += 1 }
        }

        // Neither a tab-bar focus item nor a transient lack of focus supplies a navigation controller.
        let home = Stack("Home row 5")
        router.attach(home, tab: 0)
        check(back(0) == nil, "The genuine Home root has no handler")
        home.pages.append("movie loading")
        router.refresh(home, tab: 0)
        check(router.homeHasDestination, "First Home push installs a shell handler")
        back(0)?()
        check(home.pages == ["Home row 5"] && homes == 0, "Loading movie returns to the original Home row")
        router.refresh(home, tab: 0)
        check(!router.homeHasDestination && back(0) == nil, "Popping the last page restores native exit")

        home.pages = ["Home row 5", "series", "episode loading"]
        router.refresh(home, tab: 0)
        let homePress = back(0)
        homePress?()
        check(home.pages == ["Home row 5", "series"], "Episode goes back to series")
        homePress?()
        check(home.pages == ["Home row 5"] && home.pops == 3, "The next press pops one title, preserving Home")
        router.refresh(home, tab: 0)
        check(back(0) == nil && homes == 0, "Back at Home can leave the app")

        let discover = Stack("Discover", "collection", "movie")
        let search = Stack("Search query", "series", "episode")
        router.attach(discover, tab: 1)
        router.attach(search, tab: 4)
        let searchPress = back(4)
        searchPress?()
        check(search.pages == ["Search query", "series"] && homes == 0, "Search pops the episode without losing the query")
        check(discover.depth == 2 && home.depth == 0, "Dormant tabs are untouched")
        searchPress?()
        check(search.pages == ["Search query"] && homes == 0, "Search returns to the result row")
        searchPress?()
        check(homes == 1, "Only the Search root returns to Home")
        check(back(0) == nil, "A dormant Discover stack cannot intercept Home Back")

        discover.isFrontmost = false
        back(1)?()
        check(discover.pops == 0 && homes == 1, "Modal, system keyboard or detached navigation protects the underlying tab")
        discover.isFrontmost = true
        check(back(1, available: false) == nil, "Covered, inactive or playing shells hand off Back")
        var active = true
        let pending = router.exitAction(tab: 1, available: active) { homes += 1 }
        active = false
        pending?()
        check(discover.pops == 0, "A handler installed before a player or cover cannot pop behind it")
        discover.pages = ["Discover", "collection", "movie"]
        discover.pops = 0
        let stale = back(1)
        router.reset(tab: 1)
        let replacement = Stack("Discover", "other title")
        router.attach(replacement, tab: 1)
        stale?()
        check(discover.pops == 0 && replacement.pops == 0 && homes == 1, "A stale handler cannot mutate either tab generation")
        back(1)?()
        check(replacement.depth == 0 && homes == 1, "Remounted tab gets its own live stack")
        back(7)?()
        check(homes == 2, "A tab without a navigation stack still returns Home")

        let late = Stack("retired", "old page")
        router.attach(late, tab: 0)
        router.reset(tab: 0)
        router.attach(home, tab: 0)
        router.refresh(late, tab: 0)
        check(!router.homeHasDestination && back(0) == nil, "A late disappearance cannot arm a replacement Home")
        weak var retained: Stack?
        do {
            let shortLived = Stack("Home", "loading")
            retained = shortLived
            router.attach(shortLived, tab: 0)
        }
        check(retained == nil && back(0) == nil, "Discarded stacks cannot trap the remote")

        for tag in [1, 2, 3, 4, 5, 6] {
            let tab = Stack("Root", "collection", "series", "episode loading")
            router.attach(tab, tab: tag)
            let prior = homes
            for remaining in (0...2).reversed() {
                back(tag)?()
                check(tab.depth == remaining && homes == prior, "Tab \(tag) pops to depth \(remaining) before changing selection")
            }
            back(tag)?()
            check(homes == prior + 1, "Tab \(tag) root goes Home")
            router.reset(tab: tag)
        }

        let restored = Stack("Home")
        router.attach(restored, tab: 0)
        check(router.canRestoreMenu(restored, tab: 0), "Back may restore the visible root after layout")
        restored.pages.append("new details")
        check(!router.canRestoreMenu(restored, tab: 0), "A second push cancels a late menu repair")
        restored.pages.removeLast()
        restored.isFrontmost = false
        check(!router.canRestoreMenu(restored, tab: 0), "No menu repair underneath a modal or another tab")
        restored.isFrontmost = true
        router.attach(home, tab: 0)
        check(!router.canRestoreMenu(restored, tab: 0), "A replaced stack cannot move the current menu")

        let focus = TVDetailEntryFocus()
        check(focus.claim(.finding, enabled: true, cancelled: false), "Finding sources has an initial focus target")
        check(!focus.claim(.finding, enabled: true, cancelled: false), "Progress updates cannot repeatedly steal focus")
        check(focus.claim(.watch, enabled: true, cancelled: false), "Focus follows finding sources into Watch")
        focus.userMoved = true
        check(!focus.claim(.empty, enabled: true, cancelled: false), "A late empty state respects remote movement")
        let fresh = TVDetailEntryFocus()
        check(!fresh.claim(.loading, enabled: true, cancelled: true), "A cancelled task never takes focus after Back")
        check(!fresh.claim(.loading, enabled: false, cancelled: false), "A covered title never takes focus from an overlay")
        check(fresh.claim(.loading, enabled: true, cancelled: false), "Visible title loading receives focus")
        check(fresh.claim(.series, enabled: true, cancelled: false), "Series actions receive the spinner handoff")

        print("\(checks - failures)/\(checks) tvOS navigation and loading focus checks passed")
        if failures > 0 { exit(1) }
    }
}
