// Run the actual tvOS criteria methods against a manager that copies every write.
// A second renderer may replace or clear the stored copy anywhere between calls.
import Foundation
import os

private extension Notification.Name {
    static let AVDisplayManagerModeSwitchStart = Notification.Name("Start")
    static let AVDisplayManagerModeSwitchEnd = Notification.Name("End")
}
private enum DiagnosticsLog {
    static func logSync(_ tag: String, _ text: String) {}
}

@MainActor final class AVDisplayCriteria {
    func value(forKey key: String) -> Any? { nil }
}
@MainActor final class AVDisplayManager {
    var isDisplayModeSwitchInProgress = false
    var isDisplayCriteriaMatchingEnabled = true
    var accepts = true
    var startDuringAssignment = false
    private var stored: AVDisplayCriteria?
    private(set) var writes = 0
    var preferredDisplayCriteria: AVDisplayCriteria? {
        get { stored }
        set {
            writes += 1
            if accepts { stored = newValue.map { _ in AVDisplayCriteria() } }
            if accepts && newValue != nil && startDuringAssignment {
                NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchStart, object: self)
            }
        }
    }
}
@MainActor final class UIWindow {
    let manager = AVDisplayManager()
}
// The television's own answer. It may be read for the log only.
private enum AVPlayer {
    struct HDRMode: OptionSet {
        let rawValue: Int
        static let hlg = HDRMode(rawValue: 1), hdr10 = HDRMode(rawValue: 2), dolbyVision = HDRMode(rawValue: 4)
    }
    @MainActor static var availableHDRModes: HDRMode = [.hlg, .hdr10]
}
enum DisplayFixture {
    @MainActor static var fallbackWindow: UIWindow?
    static let userHintNotification = Notification.Name("test")
    static let matchFrameRateEnabled = true
    @MainActor static var matchRangeHintPosted = false
    @MainActor static var matchFrameRateHintPosted = false
    @MainActor static var notes: [String] = []
    @MainActor static var builtRates: [Float] = []
    static func note(_ value: String) {
        if Thread.isMainThread { MainActor.assumeIsolated { notes.append(value) } }
    }
    @MainActor static func displayManager(of window: UIWindow) -> AVDisplayManager? { window.manager }
    @MainActor static func makeCriteria(range: ContentDynamicRange, rate: Float, width: Int, height: Int) -> AVDisplayCriteria? {
        builtRates.append(rate)
        return AVDisplayCriteria()
    }
    // PRODUCTION
}

@main @MainActor
enum TVDisplayOwnershipTests {
    static func main() async {
        let window = UIWindow(), manager = window.manager
        func request(_ width: Int = 3840, range: ContentDynamicRange = .dolbyVision) -> Bool {
            DisplayFixture.request(range, fps: 23.976, width: width, height: 1744, in: window)
        }
        precondition(request() && request(3836) && manager.writes == 1)
        DisplayFixture.reset(in: UIWindow())
        precondition(request() && manager.writes == 1, "an unrelated window must not release this mode")
        manager.preferredDisplayCriteria = nil
        precondition(request() && manager.preferredDisplayCriteria != nil, "a cleared mode must be eligible again")
        manager.preferredDisplayCriteria = AVDisplayCriteria()
        let replacement = manager.preferredDisplayCriteria
        manager.accepts = false
        precondition(!request(), "a different renderer's criteria are not the previous success")
        manager.accepts = true
        DisplayFixture.reset(in: window)
        precondition(manager.preferredDisplayCriteria === replacement, "retirement must preserve a foreign write")
        let native = AVDisplayCriteria()
        precondition(DisplayFixture.applyNativePreferredCriteria(native, in: window))
        let held = manager.preferredDisplayCriteria
        precondition(held != nil && held !== native)
        precondition(DisplayFixture.applyNativePreferredCriteria(native, in: window))
        precondition(manager.preferredDisplayCriteria === held, "an accepted copy is deduplicated")
        manager.preferredDisplayCriteria = AVDisplayCriteria()
        let foreign = manager.preferredDisplayCriteria
        precondition(DisplayFixture.applyNativePreferredCriteria(native, in: window))
        let nativeAgain = manager.preferredDisplayCriteria
        precondition(nativeAgain !== foreign, "native deduplication must follow the stored copy")
        precondition(request() && manager.preferredDisplayCriteria !== nativeAgain)
        let remux = manager.preferredDisplayCriteria
        precondition(DisplayFixture.applyNativePreferredCriteria(native, in: window))
        precondition(manager.preferredDisplayCriteria !== remux, "native and remux decisions cannot mask each other")
        precondition(request() && manager.preferredDisplayCriteria != nil)
        manager.preferredDisplayCriteria = AVDisplayCriteria()
        let other = manager.preferredDisplayCriteria
        DisplayFixture.reset(in: window)
        precondition(manager.preferredDisplayCriteria === other)
        precondition(request())
        DisplayFixture.reset(in: window)
        precondition(manager.preferredDisplayCriteria == nil, "release the owned copy")
        // TVPlayerView stops the old controller on swap. SwiftUI dismantles it
        // a second time after the successor has claimed the same window.
        let av = NSObject(), mpv = NSObject()
        DisplayFixture.claimDisplay(for: av)
        precondition(DisplayFixture.applyNativePreferredCriteria(native, in: window))
        DisplayFixture.releaseDisplay(for: av, in: nil)
        precondition(manager.preferredDisplayCriteria == nil, "first AV stop releases native criteria")
        DisplayFixture.claimDisplay(for: mpv)
        precondition(request(range: .hdr10))
        let next = manager.preferredDisplayCriteria
        DisplayFixture.releaseDisplay(for: av, in: nil)
        precondition(next != nil && manager.preferredDisplayCriteria === next, "late AV dismantle must preserve mpv")
        precondition(request(range: .hdr10) && manager.preferredDisplayCriteria === next, "late stop must preserve request memory")
        DisplayFixture.releaseDisplay(for: mpv, in: window)
        precondition(manager.preferredDisplayCriteria == nil, "first mpv stop releases its mode")
        DisplayFixture.claimDisplay(for: av)
        precondition(DisplayFixture.applyNativePreferredCriteria(native, in: window))
        let returned = manager.preferredDisplayCriteria
        DisplayFixture.releaseDisplay(for: mpv, in: window)
        precondition(returned != nil && manager.preferredDisplayCriteria === returned, "late mpv dismantle must preserve AV")
        DisplayFixture.releaseDisplay(for: av, in: nil)
        precondition(manager.preferredDisplayCriteria == nil, "a reused controller can release its next session")
        print("PASS tvOS display ownership across native, remux and third-party replacements")

        // The television has no 48 or 120. Asking for them would lose the HDR part of the request too.
        func ask(_ fps: Double, _ range: ContentDynamicRange = .hdr10) -> Bool {
            DisplayFixture.request(range, fps: fps, width: 3840, height: 2160, in: window)
        }
        for (file, display) in [(23.976, 24_000.0 / 1_001), (24, 24), (47.952, 60_000.0 / 1_001), (48, 60), (100, 50), (120, 60)] {
            precondition(ask(file) && DisplayFixture.builtRates.last == Float(display), "\(file) must ask for \(display)")
            DisplayFixture.reset(in: window)
        }
        // The container and the decoded track spell one rate differently. That is one mode and one HDMI switch.
        var writes = manager.writes
        precondition(ask(23.976) && ask(24_000.0 / 1_001) && ask(23.976216) && manager.writes == writes + 1)
        precondition(ask(24) && manager.writes == writes + 2, "24 is a mode of its own")
        // No rate to ask for: HDR waits, SDR gives the television back.
        writes = manager.writes
        for broken in [0, -1, Double.nan, 240] {
            precondition(!ask(broken) && manager.writes == writes && manager.preferredDisplayCriteria != nil)
        }
        precondition(ask(240, .sdr) && manager.preferredDisplayCriteria == nil)
        print("PASS only rates the television has reach it, and one rate is one request")

        // One line per playback and wish with what the television says, whatever it says.
        func lines() -> [String] { DisplayFixture.notes.filter { $0.hasPrefix("television lists") } }
        DisplayFixture.notes = []
        DisplayFixture.claimDisplay(for: av)
        precondition(ask(48) && ask(48) && lines().count == 1)
        precondition(lines()[0].contains("hdr10+hlg") && lines()[0].contains("wanted hdr10 @60.0 (file 48.0)"), lines()[0])
        DisplayFixture.claimDisplay(for: av)
        AVPlayer.availableHDRModes = []
        precondition(ask(48) && lines().count == 2 && lines()[1].contains("lists no HDR"), "the next film on the same player")
        manager.isDisplayCriteriaMatchingEnabled = false
        DisplayFixture.claimDisplay(for: av)
        precondition(!ask(48) && lines().count == 3 && lines()[2].contains("match content off"))
        manager.isDisplayCriteriaMatchingEnabled = true
        precondition(DisplayFixture.applyNativePreferredCriteria(native, in: window) && lines().count == 4)
        DisplayFixture.releaseDisplay(for: av, in: nil)
        print("PASS the television's own list is logged once per playback and changes nothing")

        // Start can post synchronously while the copy setter is on stack.
        // HLS reads the shared lock directly, without a manager progress flag.
        for nativeRequest in [true, false] {
            manager.startDuringAssignment = true
            let applied = nativeRequest
                ? DisplayFixture.applyNativePreferredCriteria(native, in: window)
                : request(range: .hdr10)
            precondition(applied && !DisplayFixture.isSwitchSettled)
            manager.startDuringAssignment = false
            try! await Task.sleep(for: .milliseconds(1150))
            precondition(!DisplayFixture.isSwitchSettled, "the no-Start timer replaced a real HDMI Start")
            // A new accepted request must also respect a switch already in flight.
            precondition(request(range: .dolbyVision))
            try! await Task.sleep(for: .milliseconds(1150))
            precondition(!DisplayFixture.isSwitchSettled)
            NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchEnd, object: manager)
            precondition(!DisplayFixture.isSwitchSettled)
            for _ in 0..<100 where !DisplayFixture.isSwitchSettled { try! await Task.sleep(for: .milliseconds(20)) }
            precondition(DisplayFixture.isSwitchSettled)
            DisplayFixture.reset(in: window)
        }
        print("PASS synchronous HDMI Starts survive both native and remux setters and later reassertion")
        precondition(request() && !DisplayFixture.isSwitchSettled)
        for _ in 0..<100 where !DisplayFixture.isSwitchSettled { try! await Task.sleep(for: .milliseconds(20)) }
        precondition(DisplayFixture.isSwitchSettled, "an accepted request without Start must still settle")
        print("PASS a panel already in mode still takes the bounded no-switch path")
    }
}
