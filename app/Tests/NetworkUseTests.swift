import Foundation

@main enum NetworkUseTests {
    static func main() {
        typealias Cost = NetworkUse.Cost
        precondition(NetworkUse.Mode(stored: nil) == .usual)
        precondition(NetworkUse.Mode(stored: "bad") == .usual)
        for cost in [Cost.unknown, .offline, .metered, .limited, .unmetered] {
            precondition(!NetworkUse(mode: .usual, cost: cost).saving)
            precondition(NetworkUse(mode: .always, cost: cost).saving)
        }
        let wifi = Cost(online: true, constrained: false, expensive: false, cellular: false)
        let mobile = Cost(online: true, constrained: false, expensive: false, cellular: true)
        let hotspot = Cost(online: true, constrained: false, expensive: true, cellular: false)
        let lowData = Cost(online: true, constrained: true, expensive: true, cellular: true)
        let offline = Cost(online: false, constrained: true, expensive: true, cellular: true)
        precondition([wifi, mobile, hotspot, lowData, offline] == [.unmetered, .metered, .metered, .limited, .offline])
        var use = NetworkUse(mode: .metered)
        precondition(use.saving)
        var changes: [Bool] = []
        for path in [wifi, mobile, hotspot, offline, lowData, wifi] {
            use.cost = path
            changes.append(use.saving)
        }
        precondition(changes == [false, true, true, true, true, false])
        use.mode = .always
        precondition(use.saving)
        use.mode = .usual
        precondition(!use.saving)
        print("Network use modes, handovers, Low Data Mode and restoration passed")
    }
}
