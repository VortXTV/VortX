// test-prepared-episode-retention.sh appends the actual touch/Mac admission check to this
// file. Profile and picker state live in RAM, as do the real sticky policy's preferences.
import Foundation

private struct RailItem {
    let id: String
    let cwUpNext: Bool
}

private extension ProfileStore {
    struct FixtureProfile {
        var id: UUID
        var pin: String?
        var isKids: Bool
    }
    static var fixture: FixtureProfile?
    static var pickerOwed = false
    var active: FixtureProfile? { Self.fixture }
    var needsPicker: Bool { Self.pickerOwed }
    static func activeIsKids() -> Bool { fixture?.isKids ?? false }
}

@main
private enum AppleCWPendingStartTests {
    @MainActor
    static func main() async {
        let profiles = ProfileStore.shared
        let id = UUID()
        profiles.activeID = id
        let series = "fixture"
        @MainActor func suspendedStart(_ name: String, upNext: Bool = true, pickerAtPress: Bool = false,
                            presenting: Bool = false, allowed: Bool,
                            change: @escaping @MainActor () -> Void) async {
            ProfileStore.fixture = .init(id: id, pin: "1234", isKids: false)
            ProfileStore.pickerOwed = pickerAtPress
            SeriesSourceSticky.record(seriesKey: series, addon: "First", bingeGroup: "A", resolution: 1080)
            let item = RailItem(id: series, cwUpNext: upNext)
            let start = iOSContinueWatchingStart(for: item, profiles: profiles)
            let frozen = SeriesSourceSticky.currentSnapshot(for: series)
            // A non-cooperative refresh returns after the live context changed. The task-local
            // choice deliberately stays frozen so only a fresh admission can see the change.
            let accepted = await SeriesSourceSticky.$resolvingChoice.withValue(frozen) {
                await withCheckedContinuation { (wait: CheckedContinuation<Void, Never>) in
                    Task { @MainActor in
                        change()
                        wait.resume()
                    }
                }
                return start.isCurrent(profiles: profiles, playerPresented: presenting)
            }
            precondition(accepted == allowed, "late Up next admission: " + name)
            print("PASS: pending start " + name)
        }
        await suspendedStart("unchanged", allowed: true) {}
        await suspendedStart("same ID becomes Kids", allowed: false) { ProfileStore.fixture?.isKids = true }
        await suspendedStart("same ID changes PIN", allowed: false) { ProfileStore.fixture?.pin = "5678" }
        await suspendedStart("same ID removes PIN", allowed: false) { ProfileStore.fixture?.pin = nil }
        await suspendedStart("picker owed", allowed: false) { ProfileStore.pickerOwed = true }
        await suspendedStart("picker already owed at press", pickerAtPress: true, allowed: false) {
            ProfileStore.pickerOwed = false
        }
        await suspendedStart("new keep-source choice", allowed: false) {
            SeriesSourceSticky.record(seriesKey: series, addon: "Second", bingeGroup: "B", resolution: 2160)
        }
        await suspendedStart("another player presented", presenting: true, allowed: false) {}
        await suspendedStart("ordinary resume blocked by picker", upNext: false, allowed: false) {
            ProfileStore.pickerOwed = true
        }
        await suspendedStart("ordinary resume after PIN change", upNext: false, allowed: false) {
            ProfileStore.fixture?.pin = "5678"
        }
        await suspendedStart("ordinary resume after Kids change", upNext: false, allowed: false) {
            ProfileStore.fixture?.isKids = true
        }
        await suspendedStart("ordinary resume", upNext: false, allowed: true) {
            SeriesSourceSticky.record(seriesKey: series, addon: "Second", bingeGroup: "B", resolution: 2160)
        }
    }
}
