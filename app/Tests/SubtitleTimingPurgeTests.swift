import CryptoKit
import Foundation

// The saved hand timings (`vortx.subtitleTiming.v3.<profile id>`, design 5.9) are device playback memory: the
// owner profile id is the same in every account, so a value one account saved would otherwise be read by the
// next account on the device. This gate runs the real purge (`DevicePlaybackMemory`) against the real timing
// store on a private defaults file the runner names (SUBTITLE_TIMING_PURGE_DEFAULTS, an absolute path inside
// its temporary build folder). Sign-out and account adoption both forget the class through
// `DevicePlaybackMemory.purge(defaults:)`, profile deletion through `purge(profileID:defaults:)`, and a
// profile switch calls neither (scripts/test-device-playback-memory.sh pins those call sites). Run by
// scripts/test-subtitle-timing-purge.sh; no app build, player, engine or network.

private typealias C = SubtitleTimingContract

// MARK: - Minimal dependency stubs of the stores' logging and metadata (the real symbols live in files not
// compiled into this gate), the same stubs scripts/test-device-playback-memory.sh uses.

enum DiagnosticsLog {
    static func log(_ category: String, _ message: String) {}
}

enum VXProbeRedaction {
    static func identityToken(_ raw: String) -> String { "tok" }
}

/// The guide's schedule request signs through the edge (the Live TV memory, another family of the same purge,
/// compiles beside it, unused here).
enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

struct PlaybackMeta: Hashable {
    let libraryId: String
    let videoId: String
    let type: String
    let name: String
    let poster: String?
    let season: Int?
    let episode: Int?
}

/// The active profile the per-series subtitle memory, another family of the same purge, keys its value by.
@MainActor enum SavedLinkKey { static func current() -> SymmetricKey? { nil } }
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    var activeID: UUID?
}

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: Bool) {
    checks += 1
    if condition { return }
    failures += 1
    print("FAIL  \(name)")
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (group)")
}

@MainActor
private enum Fixture {
    /// The fixed owner profile id every account shares (`UserProfile.ownerID`).
    static let owner = "00000000-0000-0000-0000-00000000A11C"
    static let second = "5B0E6A4C-3C1D-4F7B-9E2A-0D7C1B2A3F4E"
    static let scope = SubtitleTimingScope(contentKey: "imdb:tt0903747:1:1", releaseFingerprint: "1a2b3c4d5e6f")!
    static let key = SubtitleTimingKey(scope: scope, subtitleKey: "addon:3f2a9c1d")!
    static let record = SubtitleTimingRecord(handSeconds: 1.5, baseKind: .none, ratioId: nil, baseShiftMs: 0,
                                             folded: false)
    /// Another value of the same class kept under a different prefix, so the purge is seen to run at all.
    static let lastStream = LastStreamStore.keyPrefix + owner
}

@MainActor private var defaultsPath = ""

@MainActor private func freshDefaults() -> UserDefaults {
    let defaults = UserDefaults(suiteName: defaultsPath)!
    defaults.removePersistentDomain(forName: defaultsPath)
    return defaults
}

/// Saves one hand timing for each of two profiles and one other device memory value.
@MainActor private func seeded() -> UserDefaults {
    let defaults = freshDefaults()
    for profile in [Fixture.owner, Fixture.second] {
        SubtitleTimingMemory.save(Fixture.record, for: Fixture.key, profile: profile, defaults: defaults)
    }
    defaults.set("kept until the purge", forKey: Fixture.lastStream)
    return defaults
}

@MainActor private func saved(_ profile: String, _ defaults: UserDefaults) -> Bool {
    SubtitleTimingMemory.record(for: Fixture.key, profile: profile, defaults: defaults) == Fixture.record
}

@MainActor private func timingKeys(_ defaults: UserDefaults) -> [String] {
    defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(C.MEMORY_KEY_PREFIX) }.sorted()
}

@main
enum SubtitleTimingPurgeTests {
    @MainActor static func main() {
        let path = ProcessInfo.processInfo.environment["SUBTITLE_TIMING_PURGE_DEFAULTS"] ?? ""
        let preferences = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences").path
        guard path.hasPrefix("/"), !path.hasPrefix(preferences) else {
            print("FAIL  the runner names a private defaults file (SUBTITLE_TIMING_PURGE_DEFAULTS)")
            exit(1)
        }
        defaultsPath = path

        group("the saved hand timings are listed as device playback memory") {
            check("the timing prefix is one of the purged profile prefixes",
                  DevicePlaybackMemory.profileKeyPrefixes.contains(C.MEMORY_KEY_PREFIX))
            check("the timing value is keyed as the purge matches it, prefix then canonical profile id",
                  SubtitleTimingMemory.storageKey(profile: Fixture.second) == C.MEMORY_KEY_PREFIX + Fixture.second)
        }

        group("sign-out and account adoption forget every profile's hand timings") {
            let defaults = seeded()
            check("both profiles have a saved timing first", saved(Fixture.owner, defaults) && saved(Fixture.second, defaults))
            DevicePlaybackMemory.purge(defaults: defaults)
            check("the purge ran", defaults.object(forKey: Fixture.lastStream) == nil)
            check("the owner profile's timing is gone, so the next account cannot read it", !saved(Fixture.owner, defaults))
            check("every other profile's timing is gone", !saved(Fixture.second, defaults))
            check("no timing value is left on the device: \(timingKeys(defaults))", timingKeys(defaults).isEmpty)
        }

        group("deleting a profile forgets only that profile's hand timings") {
            let defaults = seeded()
            DevicePlaybackMemory.purge(profileID: UUID(uuidString: Fixture.second)!, defaults: defaults)
            check("the deleted profile's timing is gone", !saved(Fixture.second, defaults))
            check("the other profile keeps its timing", saved(Fixture.owner, defaults))
            check("the other profile's other memory stays", defaults.object(forKey: Fixture.lastStream) != nil)
        }

        group("switching profile forgets nothing and keeps each profile's timings apart") {
            let defaults = seeded()
            SubtitleTimingMemory.save(nil, for: Fixture.key, profile: Fixture.second, defaults: defaults)
            check("a profile's own reset leaves the other profile's timing", saved(Fixture.owner, defaults))
            check("and reads nothing for itself", !saved(Fixture.second, defaults))
            check("the other memory stays", defaults.object(forKey: Fixture.lastStream) != nil)
        }

        UserDefaults(suiteName: defaultsPath)?.removePersistentDomain(forName: defaultsPath)
        print("subtitle timing purge: \(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
