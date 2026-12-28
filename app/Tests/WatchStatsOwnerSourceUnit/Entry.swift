import Foundation

@main struct WatchStatsOwnerFixtureEntry {
    @MainActor static func main() async {
        await WatchStatsModel.fixtureRun()
        print("PASS Watch Stats visit, owner changes, renewed source, cancelled work and same-owner erasure")
    }
}
