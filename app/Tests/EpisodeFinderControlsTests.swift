import AppKit
import SwiftUI

/// Run against the actual shared controls with an in-memory theme. No app or profile is loaded.
@main @MainActor enum EpisodeFinderControlsTests {
    static func main() {
        var initial = EpisodeNavigator()
        initial.search("#23")
        var changes = [EpisodeNavigator]()
        let controls = EpisodeNavigationControls(navigation: initial, sections: [], showSort: true,
                                                canRank: true, change: { changes.append($0) })
        let binding = controls.orderSelection
        for order in EpisodeNavigator.Order.allCases {
            binding.wrappedValue = order
            precondition(changes.last?.order == order && changes.last?.text == "#23")
        }
        precondition(changes.count == 6 && Set(EpisodeNavigator.Order.allCases.map(\.label)).count == 6)
        let compact = EpisodeNavigationControls(navigation: initial, sections: [], showSort: true, change: { _ in })
        precondition(!compact.orders.contains(.rating) && controls.orders.contains(.rating))
        precondition(compact.orders.contains(.unwatchedFirst) && compact.orders.contains(.oldestAirDate)
                     && compact.orders.contains(.newestAirDate))
        var selected = [RandomPickPolicy.Shuffle]()
        let picker = EpisodeShuffleButton(season: 3) { selected.append($0) }
        let specials = EpisodeShuffleButton(season: 0) { selected.append($0) }
        precondition(picker.choices.count == 4 && specials.choices.count == 2)
        for choice in picker.choices { picker.choose(choice) }
        precondition(selected == picker.choices && specials.choices.allSatisfy { $0.season == nil })
        precondition(selected.filter { $0.avoidRepeats }.count == 2 && selected.filter { $0.season == 3 }.count == 2)
        for scheme in [ColorScheme.dark, .light] {
            let controls = VStack { compact; picker }.environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: controls.frame(width: 320))
            host.layoutSubtreeIfNeeded()
            precondition(host.fittingSize.width == 320 && host.fittingSize.height >= 44)
        }
        precondition(changes.count == 6 && selected.count == 4, "rendering never executes a pick")
        print("PASS SwiftUI order bindings, filter retention, score visibility, scope actions and compact layouts")
    }
}
