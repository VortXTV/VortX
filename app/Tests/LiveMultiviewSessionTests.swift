import Foundation

@MainActor
private final class Screen: LiveMultiviewOutput {
    var muted = true
    var stopped = false
    var played = false
    var report: ((LiveMultiviewSession.Event) -> Bool)?
    var observe: () -> Void = {}

    func start(_ report: @escaping @MainActor (LiveMultiviewSession.Event) -> Bool) {
        precondition(!played && muted)
        self.report = report
        played = true
    }
    func setMuted(_ value: Bool) {
        precondition(!stopped)
        muted = value
        observe()
    }
    func stop() {
        precondition(muted && !stopped)
        stopped = true
    }

    @discardableResult func send(_ event: LiveMultiviewSession.Event) -> Bool { report?(event) ?? false }
}

@main
@MainActor
struct LiveMultiviewSessionTests {
    private static var count = 0
    private static func check(_ value: Bool, line: Int = #line) {
        precondition(value, "Failed at line \(line)")
        count += 1
    }
    static func main() {
        final class Environment { var allowed = true; var hardware = 4 }
        let environment = Environment()
        var screens: [Screen] = []
        let gate = FullscreenPlaybackGate.shared
        let session = LiveMultiviewSession(current: { environment.allowed }, hardware: { environment.hardware }) { channel in
            guard channel != "hidden" else { return nil }
            let screen = Screen()
            screen.observe = { precondition(screens.filter { !$0.muted }.count <= 1) }
            screens.append(screen)
            return screen
        }
        check(!gate.playerActive && session.limit == 1 && session.count == 2 && screens.isEmpty)
        check(!session.play("hidden", in: 0) && !session.play("one", in: -1) && !session.play("one", in: 2))
        check(!session.confirm(0) && !session.confirm(5))
        session.select(1)
        check(screens.isEmpty && !gate.playerActive)
        let external = UUID()
        gate.playerDidAppear(external)
        check(!session.play("one", in: 0) && screens.isEmpty)
        gate.playerDidDisappear(external)
        check(LiveViewerLease.shared.claim(external))
        check(!session.play("one", in: 0) && screens.isEmpty)
        LiveViewerLease.shared.release(external)
        check(session.play("one", in: 0) && gate.activePlayers == 1)
        check(!LiveViewerLease.shared.claim(external))
        let one = screens[0]
        check(one.played && one.muted && session.panes[0]?.status == .resolving)
        check(!one.send(.playing) && one.muted)
        check(one.send(.direct(identity: "A", limit: nil)))
        check(!session.play("two", in: 1) && screens.count == 1)
        check(one.send(.playing) && !one.muted)
        check(session.confirm(4) && session.setCount(4))
        check(!session.play("one", in: 1) && !session.play("one", in: 0))
        check(session.play("two", in: 1) && one.muted)
        let two = screens[1]
        check(!session.play("three", in: 2)) // No second lookup until the first budget is known.
        session.select(0)
        check(!one.muted && two.muted)
        check(two.send(.direct(identity: "B", limit: 3)) && session.limit == 3)
        check(!session.play("three", in: 2) && screens.count == 2)
        check(two.send(.buffering))
        check(!session.play("three", in: 2) && screens.count == 2)
        check(two.send(.playing) && two.muted && !one.muted && session.selected == 0)
        check(!session.confirm(4))
        session.select(1)
        check(one.muted && !two.muted)
        session.toggleMute()
        check(one.muted && two.muted)
        session.toggleMute()
        check(!two.muted)
        session.suspendAudio(true)
        check(one.muted && two.muted)
        check(two.send(.buffering) && two.send(.playing) && two.muted)
        session.suspendAudio(false)
        check(!two.muted)
        check(two.send(.buffering) && two.muted)
        check(two.send(.playing) && !two.muted)
        session.toggleExpanded()
        check(session.expanded)
        session.toggleExpanded()
        check(!session.expanded)
        session.swapWithFirst()
        check(session.selected == 0 && session.panes[0]?.channel == "two" && !two.muted)
        check(session.play("three", in: 2))
        let three = screens[2]
        check(!three.send(.direct(identity: "A", limit: nil)) && three.stopped) // Same URL in another slot.
        check(!session.setCount(2))
        check(session.play("three", in: 2))
        let retry = screens[3]
        check(!three.send(.playing) && retry.muted)
        check(retry.send(.direct(identity: "C", limit: nil)) && retry.send(.playing))
        check(!session.play("four", in: 3) && screens.count == 4)
        check(session.play("new", in: 2) && retry.stopped)
        let replacement = screens[4]
        check(!retry.send(.playing) && replacement.muted)
        check(!replacement.send(.direct(identity: "D", limit: 1)) && replacement.stopped)
        check(session.limit == 1 && [one,two].filter { !$0.stopped }.count == 1)
        check(!session.confirm(2))
        session.remove(2)
        check(session.setCount(2))
        environment.hardware = 0
        session.recheck()
        check(screens.allSatisfy { $0.stopped } && !gate.playerActive && session.limit == 0)
        environment.hardware = 4
        session.recheck()
        check(session.limit == 1 && screens.count == 5)
        check(session.play("new", in: 0))
        let active = screens[5]
        check(active.send(.direct(identity: "D", limit: nil)) && active.send(.playing))
        environment.allowed = false
        check(!active.send(.checkpoint) && active.stopped && !gate.playerActive)
        check(session.ended && session.panes.allSatisfy { $0 == nil })
        environment.allowed = true
        check(!active.send(.playing) && !session.play("new", in: 0))
        session.close()
        check(LiveViewerLease.shared.claim(external))
        LiveViewerLease.shared.release(external)

        var second: LiveMultiviewSession? = LiveMultiviewSession(current: { true }, hardware: { 4 }) { _ in Screen() }
        check(second!.confirm(4) && second!.setCount(4))
        for index in 0..<4 {
            check(second!.play("channel-\(index)", in: index))
            let screen = second!.output(at: index) as! Screen
            check(screen.send(.direct(identity: "feed-\(index)", limit: nil)))
            check(screen.send(.playing))
        }
        check(!second!.confirm(2))
        let retired = second!.output(at: 1) as! Screen
        second!.remove(1)
        check(retired.stopped && !retired.send(.playing))
        let failed = second!.output(at: 3) as! Screen
        check(!failed.send(.failed(.unavailable)) && failed.stopped)
        check(second!.panes[3]?.status == .failed(.unavailable))
        let first = second!.output(at: 0) as! Screen
        check(first.send(.limit(1)) && second!.limit == 1 && second!.active == 1)
        second!.select(0)
        second!.suspendAudio(true)
        gate.playerDidAppear(external)
        second!.suspendAudio(false)
        check(first.muted)
        second!.recheck()
        check(second!.ended && gate.activePlayers == 1)
        gate.playerDidDisappear(external)
        second = nil
        check(!gate.playerActive)
        var created = 0
        let capped = LiveMultiviewSession(current: { true }, hardware: { 4 },
            allowance: { $0 == "small" ? 1 : ($0 == "denied" ? 0 : nil) }) { _ in created += 1; return Screen() }
        check(capped.confirm(4))
        check(!capped.play("denied", in: 0) && created == 0)
        check(capped.play("other", in: 0))
        let started = capped.output(at: 0) as! Screen
        check(started.send(.direct(identity: "X", limit: nil)) && started.send(.playing))
        check(!capped.play("small", in: 1) && created == 1)
        check(capped.play("small", in: 0) && created == 2)
        check(capped.limit == 1)
        capped.close()
        print("Multiview session passed \(count) checks")
    }
}
