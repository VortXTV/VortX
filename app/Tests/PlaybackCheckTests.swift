// swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library
//   app/SourcesShared/PlaybackCheck.swift app/Tests/PlaybackCheckTests.swift -o "$OUT/check"
import Foundation

enum PlaybackSettings { enum Key { static let videoUpscaling = "stremiox.videoUpscaling" } }
enum PGSOCRPolicy { static let overrideKey = "vortx.pgsSubtitleOCR" }

@main struct PlaybackCheckTests {
    @MainActor private final class Admission { var current = true }
    private final class RejectingDefaults: UserDefaults, @unchecked Sendable {
        var refusing: String?
        override func set(_ value: Any?, forKey key: String) {
            if key != refusing { super.set(value, forKey: key) }
        }
        override func set(_ value: Bool, forKey key: String) {
            if key != refusing { super.set(value, forKey: key) }
        }
    }

    @MainActor static func main() throws {
        typealias Check = PlaybackCheck
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--relaunch" {
            let suite = CommandLine.arguments[2]
            guard suite.hasPrefix("PlaybackCheckTests-"), UUID(uuidString: String(suite.dropFirst("PlaybackCheckTests-".count))) != nil,
                  let account = UUID(uuidString: CommandLine.arguments[3]), let profile = UUID(uuidString: CommandLine.arguments[4]),
                  let store = UserDefaults(suiteName: suite) else { exit(2) }
            let check = Check(account: account, profile: profile, defaults: store) { true }
            let undo = check.preview(.init(constrained: false, lowPower: false, hot: false, preferLight: false))!
            guard undo.undo.map(\.option) == [.scaling, .recognition], check.restore(undo),
                  store.string(forKey: PlaybackSettings.Key.videoUpscaling) == "highQuality",
                  store.object(forKey: PGSOCRPolicy.overrideKey) == nil,
                  store.object(forKey: Check.undoKey) == nil else { exit(3) }
            return
        }
        let suite = "PlaybackCheckTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = UUID(), profile = UUID()
        let admission = Admission()
        let video = PlaybackSettings.Key.videoUpscaling, captions = PGSOCRPolicy.overrideKey
        let key = Check.undoKey
        let restricted = Check.Conditions(constrained: false, lowPower: true, hot: false, preferLight: false)
        let normal = Check.Conditions(constrained: false, lowPower: false, hot: false, preferLight: false)
        let check = Check(account: account, profile: profile, defaults: defaults) { admission.current }
        func verify(_ condition: Bool, _ message: String) {
            precondition(condition, message)
            print("PASS  " + message)
        }
        func absent(_ key: String) -> Bool { defaults.object(forKey: key) == nil }
        defaults.set(true, forKey: "stremiox.directLinksOnly")
        defaults.set("stereo", forKey: "stremiox.audioOutputMode")
        let initial = defaults.persistentDomain(forName: suite)! as NSDictionary
        verify(check.preview(normal)?.choices.isEmpty == true, "no workload concern means no unsolicited change")
        let draft = check.preview(restricted)!
        verify(draft.choices.map(\.option) == [.scaling, .recognition] && draft.undo.isEmpty,
               "low-power advice offers two independently selectable costs")
        verify(check.preview(.init(constrained: false, lowPower: false, hot: false, preferLight: true))?.choices == draft.choices,
               "a lower workload is also an explicit goal")
        verify(check.preview(.init(constrained: true, lowPower: false, hot: false, preferLight: false))?.choices.map(\.option) == [.recognition],
               "never replace the constrained device's automatic performance scaler")
        var forcedPlayer = restricted
        forcedPlayer.mayUseRecognition = false
        verify(check.preview(forcedPlayer)?.choices.map(\.option) == [.scaling],
               "a forced player without image recognition gets no irrelevant OCR advice")
        verify(!check.apply([], from: draft, current: restricted) && !check.apply([.scaling], from: draft, current: normal),
               "empty selection and stale conditions fail closed")
        verify(initial.isEqual(defaults.persistentDomain(forName: suite)), "preview and cancellation leave preferences alone")
        admission.current = false
        verify(check.preview(restricted) == nil && !check.apply([.recognition], from: draft, current: restricted),
               "loss of authority hides preview and prevents delayed apply")
        admission.current = true
        defaults.set("standard", forKey: video)
        verify(!check.apply([.recognition, .scaling], from: draft, current: restricted) && absent(captions),
               "an explicit default is a real edit even if it looks the same")
        defaults.removeObject(forKey: video)
        verify(check.apply([.scaling], from: check.preview(restricted)!, current: restricted)
               && defaults.string(forKey: video) == "performance" && absent(captions),
               "only selected playback settings are written")
        let fresh = Check(account: account, profile: profile, defaults: UserDefaults(suiteName: suite)!) { admission.current }
        let saved = fresh.preview(restricted)!
        verify(saved.undo.map(\.option) == [.scaling] && saved.choices.map(\.option) == [.recognition],
               "a fresh store reopens the undo and leaves the remaining option available")
        verify(!String(decoding: defaults.data(forKey: key)!, as: UTF8.self).contains(account.uuidString),
               "the saved receipt has no raw account ID")
        for other in [Check(account: UUID(), profile: profile, defaults: defaults) { true },
                      Check(account: account, profile: UUID(), defaults: defaults) { true }] {
            verify(other.preview(normal)?.undo.isEmpty == true && !other.restore(saved)
                   && defaults.string(forKey: video) == "performance", "another viewer cannot read or restore the saved values")
        }
        admission.current = false
        verify(!fresh.restore(saved) && !absent(key), "an ineligible viewer cannot consume undo")
        admission.current = true
        verify(fresh.apply([.recognition], from: saved, current: restricted)
               && !absent(captions) && !defaults.bool(forKey: captions), "selective batches preserve earlier undo")
        verify(!fresh.restore(saved), "an old Undo button cannot consume a later receipt")
        let all = fresh.preview(normal)!
        verify(all.undo.count == 2 && fresh.restore(all) && initial.isEqual(defaults.persistentDomain(forName: suite)),
               "relaunch undo restores absent keys and leaves filters, routes and unrelated settings alone")

        defaults.set("highQuality", forKey: video)
        defaults.set(true, forKey: captions)
        verify(check.apply([.scaling, .recognition], from: check.preview(restricted)!, current: restricted),
               "explicit prior values can be changed together")
        let review = check.preview(normal)!
        defaults.set("standard", forKey: video)
        verify(!check.restore(review) && defaults.string(forKey: video) == "standard" && !defaults.bool(forKey: captions),
               "changing a setting after review invalidates that confirmation")
        let remainder = check.preview(normal)!
        verify(remainder.undo.map(\.option) == [.recognition] && check.restore(remainder)
               && defaults.bool(forKey: captions) && defaults.string(forKey: video) == "standard",
               "a refreshed undo only restores untouched settings")
        let old = check.preview(restricted)!
        verify(check.apply([.scaling, .recognition], from: old, current: restricted), "both changes applied")
        Check.manualEdit(.scaling, defaults: defaults)
        defaults.set("highQuality", forKey: video)
        Check.manualEdit(.scaling, defaults: defaults)
        defaults.set("performance", forKey: video)
        let afterABA = check.preview(normal)!
        verify(afterABA.undo.map(\.option) == [.recognition] && check.restore(afterABA)
               && defaults.string(forKey: video) == "performance", "manual edits back to the same value retire only that option")
        defaults.set("unrecognized", forKey: video)
        defaults.removeObject(forKey: captions) // NSNumber(1) compares equal to an existing true.
        defaults.set(1, forKey: captions)
        verify(check.preview(restricted)?.choices.isEmpty == true, "unknown or malformed preferences are preserved")
        defaults.set(Data([1, 2, 3]), forKey: key)
        verify(check.preview(normal)?.undo.isEmpty == true && !check.restore(review),
               "malformed receipts grant no authority")
        let sample = Check.LocalFile(account: account, profile: profile, isComplete: true, isInternal: true, isProgressive: true)
        verify(check.permits(sample), "a completed local copy is eligible to enter normal playback")
        verify(Check.progressiveExtension("MKV") && Check.progressiveExtension("mp4")
               && !Check.progressiveExtension("m3u8") && !Check.progressiveExtension("mpd")
               && !Check.progressiveExtension("movpkg") && !Check.progressiveExtension(""),
               "only managed video extensions can enter a local format test")
        for bad in [Check.LocalFile(account: nil, profile: profile, isComplete: true, isInternal: true, isProgressive: true),
                    .init(account: UUID(), profile: profile, isComplete: true, isInternal: true, isProgressive: true),
                    .init(account: account, profile: UUID(), isComplete: true, isInternal: true, isProgressive: true),
                    .init(account: account, profile: nil, isComplete: false, isInternal: true, isProgressive: true),
                    .init(account: account, profile: nil, isComplete: true, isInternal: false, isProgressive: true),
                    .init(account: account, profile: nil, isComplete: true, isInternal: true, isProgressive: false)] {
            verify(!check.permits(bad), "reject unowned, mismatched or unavailable local media")
        }
        let failureSuite = "PlaybackCheckTests-" + UUID().uuidString
        let rejecting = RejectingDefaults(suiteName: failureSuite)!
        defer { rejecting.removePersistentDomain(forName: failureSuite) }
        let failed = Check(account: account, profile: profile, defaults: rejecting) { true }
        rejecting.refusing = key
        verify(!failed.apply([.scaling], from: failed.preview(restricted)!, current: restricted)
               && rejecting.object(forKey: video) == nil, "a failed undo write cannot precede preference changes")
        rejecting.refusing = captions
        verify(!failed.apply([.scaling, .recognition], from: failed.preview(restricted)!, current: restricted)
               && failed.preview()?.undo.map(\.option) == [.scaling],
               "a partial write retains undo only for its successful edit")
        rejecting.refusing = nil
        verify(failed.restore(failed.preview()!) && rejecting.object(forKey: video) == nil,
               "partial changes can be undone without another device report")

        let restartSuite = "PlaybackCheckTests-" + UUID().uuidString
        let restarted = UserDefaults(suiteName: restartSuite)!
        defer { restarted.removePersistentDomain(forName: restartSuite) }
        restarted.set("highQuality", forKey: video)
        let previous = Check(account: account, profile: profile, defaults: restarted) { true }
        let warm = Check.Conditions(constrained: false, lowPower: false, hot: true, preferLight: false)
        verify(previous.apply([.scaling, .recognition], from: previous.preview(warm)!, current: warm),
               "thermal pressure allows an explicit selection")
        let next = Process()
        next.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        next.arguments = ["--relaunch", restartSuite, account.uuidString, profile.uuidString]
        try next.run()
        next.waitUntilExit()
        verify(next.terminationStatus == 0, "a new process restores both an explicit preset and an absent key")

        admission.current = false
        verify(!check.permits(sample), "a stale file action cannot open a player")
    }
}
