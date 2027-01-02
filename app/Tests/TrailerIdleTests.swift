import AppKit
import SwiftUI

/// Records what a page mounted under a moving preview is told once nobody touches the remote.
@MainActor private final class PageReport {
    var idle = false
    var faded = false
}

private struct PageProbe: View {
    let report: PageReport
    @Environment(\.trailerIdle) private var idle
    @Environment(\.trailerChromeReceded) private var receded

    var body: some View {
        Color.clear
            .preference(key: TrailerBackdropMovingKey.self, value: true)
            .onValueChange(of: idle) { if $0 { report.idle = true } }
            .onValueChange(of: receded) { if $0 { report.faded = true } }
    }
}

/// A page whose trailers follow one another, and every change of its fade.
@MainActor private final class Chain: ObservableObject {
    @Published var moving: Bool
    @Published var continues = true
    var fades: [Bool] = []
    init(moving: Bool) { self.moving = moving }
}

private struct ChainProbe: View {
    @ObservedObject var chain: Chain
    @Environment(\.trailerChromeReceded) private var receded

    var body: some View {
        Color.clear
            .preference(key: TrailerBackdropMovingKey.self, value: chain.moving)
            .preference(key: TrailerContinuesKey.self, value: chain.continues)
            .onValueChange(of: receded) { chain.fades.append($0) }
    }
}

@main struct TrailerIdleTests {
    /// Mount a page in a hidden window, leave it alone past the five second delay and report what changed.
    @MainActor private static func leaveAlone(_ page: some View) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: page.environment(\.scenePhase, .active))
        window.orderBack(nil)
        return window
    }

    @MainActor private static func checkPages() {
        let details = PageReport(), home = PageReport(), pushed = PageReport()
        let chain = Chain(moving: true), waiting = Chain(moving: false)
        let windows = [
            leaveAlone(PageProbe(report: details).trailerIdleScope()),
            leaveAlone(PageProbe(report: home).trailerIdleScope(fadesPage: true)),
            // Details opened over an idle Home must not inherit a faded page.
            leaveAlone(PageProbe(report: pushed).trailerIdleScope().trailerIdleScope(fadesPage: true)),
            leaveAlone(ChainProbe(chain: chain).trailerIdleScope(fadesPage: true)),
            leaveAlone(ChainProbe(chain: waiting).trailerIdleScope(fadesPage: true)),
        ]
        RunLoop.main.run(until: .now + 6.5)
        precondition(home.idle && home.faded, "an untouched Home preview gets the screen and its sound")
        precondition(details.idle, "a title page preview still gets its sound")
        precondition(!details.faded, "a title page never hides its controls or its source search behind a trailer")
        precondition(pushed.idle && !pushed.faded, "a title page never inherits the fade of the page beneath it")
        precondition(chain.fades == [true] && waiting.fades.isEmpty, "only a moving trailer fades the page")
        for moving in [false, true, false] {
            chain.moving = moving
            RunLoop.main.run(until: .now + 0.4)
        }
        precondition(chain.fades == [true], "the page does not flash between two trailers")
        chain.continues = false
        RunLoop.main.run(until: .now + 0.4)
        precondition(chain.fades == [true, false], "without a next trailer the page comes back")
        windows.forEach { $0.close() }
    }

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
            let active = TrailerIdleClock.canFade(moving: mask & 1 != 0, activeScene: mask & 2 != 0,
                                                 voiceOver: mask & 4 != 0, highContrast: mask & 8 != 0,
                                                 reduceTransparency: mask & 16 != 0, reduceMotion: mask & 32 != 0)
            precondition(active == (mask == 3), "only a moving, active preview can fade with standard accessibility")
        }
        checkPages()
        print("Apple trailer backdrop delay, activity and accessibility checks passed")
    }
}
