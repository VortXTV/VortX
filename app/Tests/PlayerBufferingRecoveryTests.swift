import Foundation

@main
private enum PlayerBufferingRecoveryTests {
    static func main() {
        // A slow remote MKV opened 674 ms before the fallback timer expired.
        var grace = PlayerLateOpenGrace<Int>()
        precondition(!grace.take(owner: 1, now: 30))
        grace.opened(owner: 1, now: 29.326)
        precondition(!grace.take(owner: 2, now: 30))
        precondition(grace.take(owner: 1, now: 30))
        grace.opened(owner: 1, now: 30.1)
        precondition(!grace.take(owner: 1, now: 30.2))
        grace.opened(owner: 2, now: 31)
        precondition(!grace.take(owner: 2, now: 40))
        grace.opened(owner: 3, now: 42)
        precondition(!grace.take(owner: 3, now: 41))
        precondition(grace.take(owner: 3, now: 42))

        typealias Window = PlayerRepeatedBufferingWindow<Int>
        var window = Window()
        func sample(_ i: Int, _ position: Double, _ buffering: Bool = true,
                    owner: Int = 1, rate: Double = 1, delay: Double = 0) -> Bool {
            window.observe(owner: owner, now: Double(i) * 6 + delay, position: position,
                           rate: rate, buffering: buffering)
        }
        // Six-second samples, with only brief islands of motion between long waits.
        let bursts = [0.35, 1.48, 2.14, 3.68, 4.89, 4.89, 6.36]
        for i in bursts.indices {
            precondition(sample(i, bursts[i], i != 2) == (i == 6))
        }
        window.reset()
        for i in 0...6 {
            precondition(sample(i, i < 4 ? 1 : 2.7) == (i == 6))
        }
        for rate in [0.25, 0.5, 1, 1.5, 2] {
            window.reset()
            for i in 0...20 {
                precondition(!sample(i, rate * Double(i) * 6, rate: rate))
            }
        }
        // A complete freeze still belongs to the existing uninterrupted stall deadline.
        window.reset()
        for i in 0...15 { precondition(!sample(i, 1)) }
        window.reset()
        for i in 0...6 { precondition(!sample(i, min(8, Double(i) * 6), i >= 2)) }
        window.reset()
        for i in 0...15 { precondition(!sample(i, Double(i), i % 4 == 0)) }
        // Never interrupt a stream that is playing again at the decision point.
        window.reset()
        for i in 0...6 { precondition(!sample(i, Double(i), i != 6)) }
        for i in 7...15 { precondition(!sample(i, 6 + Double(i - 6) * 6, false)) }

        // A pause, seek, owner switch, rate change or missing poll breaks continuity.
        for reason in 0...5 {
            window.reset()
            for i in 0..<6 { precondition(!sample(i, Double(i + 10))) }
            if reason == 0 { window.reset() }
            let position = reason == 1 ? 100.0 : reason == 2 ? 8.0 : 16.0
            precondition(!sample(6, position, owner: reason == 3 ? 2 : 1,
                                 rate: reason == 4 ? 2 : 1, delay: reason == 5 ? 20 : 0))
        }
        precondition(!sample(7, .nan))
        precondition(!sample(8, 20, rate: 0))
        // The TV watchdog survives an in-place load. Neither load inherits the other's samples.
        for id in [22, 23] {
            for i in 0...6 { precondition(sample(i, Double(i), owner: id) == (i == 6)) }
        }
        for file in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try! String(contentsOfFile: file, encoding: .utf8)
            let handler = source.components(separatedBy: "private func recoverFromRepeatedBufferingIfNeeded()").last!
                .components(separatedBy: "\n    }").first!
            precondition(handler.contains("!currentPickWasExplicit") && handler.contains("seriesStickyKey != nil"))
            precondition(handler.contains("hopToNextSource(reason: \"repeated buffering\")"))
            precondition(!handler.contains("resumeOverride:") && !handler.contains("presentTerminalLoadFailure()"))
            if file.contains("PlayerScreen") { precondition(handler.contains("!touchOptionsVisible, !skipDBPreviewing, !skipEditActive")) }
            let action = source.components(separatedBy: "if recoverFromRepeatedBufferingIfNeeded() {").last!
                .components(separatedBy: "\n                }").first!
            precondition(action.contains("continue") && action.contains("lastObservedTime = -1"))
        }
        print("PASS  Late open, repeated buffering, ordinary freezes, healthy playback and discontinuities")
    }
}
