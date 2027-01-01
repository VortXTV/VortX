import Foundation

@main @MainActor enum PlayerOutputDelayTests {
    static func main() throws {
        let suite = "VortX-delay-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var ports = [["BluetoothA2DP", "test-speaker-A"]]
        func read() -> PlayerOutputDelay? {
            PlayerOutputDelay(defaults: defaults, route: { PlayerOutputDelay.key(for: ports) })
        }
        precondition(PlayerOutputDelay.key(for: []) == nil)
        precondition(PlayerOutputDelay.key(for: [["BluetoothA2DP", ""]]) == nil)
        precondition(PlayerOutputDelay.key(for: [["", "Device"]]) == nil)
        let a = ["A", "B"], b = ["C", "D"]
        precondition(PlayerOutputDelay.key(for: [a, b]) == PlayerOutputDelay.key(for: [b, a]))
        precondition(PlayerOutputDelay.key(for: [a, b]) != PlayerOutputDelay.key(for: [a]))
        precondition(PlayerOutputDelay.key(for: [a, b]) != PlayerOutputDelay.key(for: [["A", "BC"], ["D", "E"]]))
        precondition(PlayerOutputDelay.key(for: [a]) != PlayerOutputDelay.key(for: [["C", "B"]]))
        guard let first = read() else { fatalError("missing speaker") }
        precondition(first.seconds == nil && first.choices(for: 0).isEmpty)
        precondition(first.choices(for: .infinity).isEmpty && first.choices(for: .nan).isEmpty)
        precondition(!first.save(.nan) && !first.save(61))
        let save = first.choices(for: -0.30000000001)
        precondition(save.count == 1 && save[0].seconds == -0.3 && !save[0].clears)
        precondition(defaults.persistentDomain(forName: suite)?.isEmpty != false)
        precondition(save[0].save() && !save[0].save())
        precondition(read()?.seconds == -0.3)
        let key = PlayerOutputDelay.key(for: ports)!
        let domain = defaults.persistentDomain(forName: suite)!
        precondition(domain.count == 1 && !key.contains("test-speaker-A") && !key.contains("Bluetooth"))
        precondition(domain[key] as? Int == -3)
        let old = read()!.choices(for: 0.2)
        precondition(old.count == 2 && old[1].clears)
        ports[0][1] = "test-speaker-B"
        precondition(!old[0].save() && !old[1].save() && read()?.seconds == nil)
        precondition(read()!.save(0.4))
        ports = [["HDMI", "TV"]]
        precondition(read()?.seconds == nil)
        ports = [["BluetoothA2DP", "test-speaker-A"]]
        precondition(read()?.seconds == -0.3)
        let change = read()!.choices(for: 0.2)
        precondition(change[0].save() && !change[1].save() && read()?.seconds == 0.2)
        let clear = read()!.choices(for: 0.2)
        precondition(clear.count == 1 && clear[0].clears && clear[0].save() && read()?.seconds == nil)
        precondition(defaults.object(forKey: key) == nil)
        for corrupt: Any in [true, 0, -601, 601, 3.4, "7", Data()] {
            defaults.set(corrupt, forKey: key)
            precondition(read()?.seconds == nil)
        }
        precondition(read()!.save(-60) && read()?.seconds == -60)
        precondition(read()!.save(60) && read()?.seconds == 60)
        precondition(read()!.save(0) && read()?.seconds == nil)
        ports[0][1] = "test-speaker-B"
        precondition(read()?.seconds == 0.4)
        // The shared value follows the speaker, and a local preference (even
        // zero) takes priority for just that viewer on just that speaker.
        func scoped(_ viewer: String) -> PlayerOutputDelay {
            PlayerOutputDelay(defaults: defaults, profile: viewer, route: { PlayerOutputDelay.key(for: ports) })!
        }
        let firstViewer = scoped("viewerA"), otherViewer = scoped("viewerB")
        precondition(firstViewer.seconds == 0.4 && otherViewer.seconds == 0.4)
        let actions = firstViewer.choices(for: -0.2)
        precondition(actions.map(\.scope) == [.profile, .shared, .shared])
        precondition(actions[0].save() && !actions[1].save())
        precondition(scoped("viewerA").seconds == -0.2 && scoped("viewerB").seconds == 0.4)
        precondition(otherViewer.save(0.1, for: .shared))
        precondition(scoped("viewerA").seconds == -0.2 && scoped("viewerB").seconds == 0.1)
        let mute = scoped("viewerA").choices(for: 0).first!
        precondition(mute.scope == .profile && !mute.clears && mute.save())
        precondition(scoped("viewerA").seconds == 0 && scoped("viewerB").seconds == 0.1)
        let stale = scoped("viewerA")
        ports[0][1] = "test-speaker-A"
        precondition(scoped("viewerA").seconds == nil && !stale.save(0.2, for: .profile))
        precondition(scoped("viewerA").save(0.2, for: .profile))
        precondition(scoped("viewerA").seconds == 0.2 && scoped("viewerB").seconds == nil)
        ports[0][1] = "test-speaker-B"
        precondition(scoped("viewerA").seconds == 0)
        let forget = scoped("viewerA").choices(for: 0).first { $0.scope == .profile && $0.clears }
        precondition(forget?.save() == true && scoped("viewerA").seconds == 0.1)
        let previous = scoped("viewerB")
        precondition(scoped("viewerA").save(0, for: .shared))
        precondition(!previous.save(0.9, for: .profile))
        precondition(scoped("viewerA").seconds == nil && scoped("viewerB").seconds == nil)
        precondition(!read()!.save(0.1, for: .profile))
        precondition(scoped("viewerB").choices(for: 0).isEmpty)
        print("PASS personal and shared output offsets, zero override, fallback and stale scope guards")
        ports = []
        precondition(read() == nil)
        print("PASS output isolation, signed tenths, reload, stale routes and menus, corrupt defaults and clear")
    }
}
