import Foundation

@main enum NetworkUseTests {
    static func main() {
        typealias Cost = NetworkUse.Cost
        precondition(NetworkUse.Mode(stored: nil) == .usual)
        precondition(NetworkUse.Mode(stored: "bad") == .usual)
        for cost in [Cost.unknown, .offline, .metered, .limited, .unmetered] {
            precondition(!NetworkUse(mode: .usual, cost: cost).pausesAutomaticTrailers)
            precondition(NetworkUse(mode: .always, cost: cost).pausesAutomaticTrailers)
        }
        // A registered default or a command-line override is not a viewer gesture.
        let domain = "network-check-" + UUID().uuidString
        let store = UserDefaults(suiteName: domain)!
        defer { store.removePersistentDomain(forName: domain) }
        store.register(defaults: [NetworkUse.settingKey: "always"])
        func choice() -> NetworkUse.Mode { .deviceChoice(in: store, domain: domain) }
        precondition(choice() == .usual)
        store.set("metered", forKey: NetworkUse.settingKey)
        precondition(choice() == .metered)
        store.set("always", forKey: NetworkUse.settingKey)
        precondition(choice() == .always)
        store.set(false, forKey: NetworkUse.settingKey)
        precondition(choice() == .usual)
        store.set("usual", forKey: NetworkUse.settingKey)
        precondition(choice() == .usual)
        let wifi = Cost(online: true, constrained: false, expensive: false, cellular: false)
        let mobile = Cost(online: true, constrained: false, expensive: false, cellular: true)
        let hotspot = Cost(online: true, constrained: false, expensive: true, cellular: false)
        let lowData = Cost(online: true, constrained: true, expensive: true, cellular: true)
        let offline = Cost(online: false, constrained: true, expensive: true, cellular: true)
        precondition([wifi, mobile, hotspot, lowData, offline] == [.unmetered, .metered, .metered, .limited, .offline])
        var use = NetworkUse(mode: .metered)
        precondition(use.pausesAutomaticTrailers)
        var changes: [Bool] = []
        for path in [wifi, mobile, hotspot, offline, lowData, wifi] {
            use.cost = path
            changes.append(use.pausesAutomaticTrailers)
        }
        precondition(changes == [false, true, true, true, true, false])
        use.mode = .always
        precondition(use.pausesAutomaticTrailers)
        use.mode = .usual
        precondition(!use.pausesAutomaticTrailers)
        print("Network use modes, handovers, Low Data Mode and restoration passed")
    }
}
