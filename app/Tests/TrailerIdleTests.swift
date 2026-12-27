import Foundation

@main struct TrailerIdleTests {
    @MainActor static func main() {
        let clock = TrailerIdleClock()
        let start = ContinuousClock.now
        clock.wake(at: start)
        precondition(clock.deadline == start + .seconds(5))
        let beforeSleep = start + .milliseconds(4999)
        precondition(!clock.didIdle(at: beforeSleep))
        precondition(clock.didIdle(at: start + .seconds(5)))
        clock.wake(at: beforeSleep)
        precondition(!clock.didIdle(at: start + .seconds(5)), "activity supersedes an outstanding sleep")
        precondition(clock.didIdle(at: beforeSleep + .seconds(5)))
        for mask in 0..<64 {
            let active = TrailerIdleClock.canFade(audible: mask & 1 != 0, activeScene: mask & 2 != 0,
                                                 voiceOver: mask & 4 != 0, highContrast: mask & 8 != 0,
                                                 reduceTransparency: mask & 16 != 0, reduceMotion: mask & 32 != 0)
            precondition(active == (mask == 3), "only an audible, active preview can fade with standard accessibility")
        }
        print("Apple trailer backdrop delay, activity and accessibility checks passed")
    }
}
