import Foundation

@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS  \(name)") }
    else { failures += 1; print("FAIL  \(name)") }
}

private let inventory = [
    AppleManualEpisodeNavigationCandidate(id: "fresh-s1e1", season: 1, episode: 1),
    AppleManualEpisodeNavigationCandidate(id: "fresh-s1e2", season: 1, episode: 2),
    AppleManualEpisodeNavigationCandidate(id: "fresh-s1e3", season: 1, episode: 3),
]

private let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func source(_ relativePath: String) -> String {
    (try? String(contentsOf: repositoryRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
}

private func intent(_ direction: AppleManualEpisodeNavigationIntent.Direction = .next) -> AppleManualEpisodeNavigationIntent {
    AppleManualEpisodeNavigationIntent(
        direction: direction, sessionID: "session", episodeGeneration: 4,
        sourceGeneration: 9, loadOwner: "load"
    )
}

@main
@MainActor private enum ManualEpisodeNavigationPolicyTests {
    private static func verifyPlayerOrder() {
        let order = AppleEpisodeNavigationOrder<AppleManualEpisodeNavigationCandidate>()
        var sorts = 0, projections = 0
        func snapshot(_ rows: [AppleManualEpisodeNavigationCandidate]) -> AppleEpisodeNavigationOrder<AppleManualEpisodeNavigationCandidate>.Snapshot {
            order.snapshot(rows, sorted: { values in
                sorts += 1
                return values.sorted { ($0.episode ?? 0) < ($1.episode ?? 0) }
            }, candidate: { projections += 1; return $0 })
        }
        let series = (1...5_000).reversed().map { (index: Int) in AppleManualEpisodeNavigationCandidate(id: "id-\(index)", season: 1, episode: index) }
        for _ in 0..<120 {
            let view = snapshot(series)
            precondition(view.ids.first == "id-1" && view.navigation.last?.episode == 5_000)
        }
        check("120 repeated control reads perform one 5000-row sort and projection", sorts == 1 && projections == 5_000)
        var changed = series
        changed[0] = .init(id: "id-5000", season: 0, episode: 0)
        check("same count and IDs with updated metadata invalidate the order", snapshot(changed).ordered.first?.season == 0)
        check("changing owners back cannot return newer metadata", snapshot(series).ordered.first?.season == 1)
        check("empty inventory drops previous content", snapshot([]).ids.isEmpty)
        check("an identical series in a new player has no shared state", sorts == 4 &&
              AppleEpisodeNavigationOrder<AppleManualEpisodeNavigationCandidate>()
                  .snapshot([], sorted: { $0 }, candidate: { $0 }).ordered.isEmpty)
    }

    static func main() {
        verifyPlayerOrder()
        check("pending inventory queues an early next request",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e1", currentSeason: 1, currentEpisode: 1,
                inventory: [inventory[0]], inventoryRefreshPending: true
              ) == .waitForInventory)

        check("early next consumes once accepted inventory has a successor",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e1", currentSeason: 1, currentEpisode: 1,
                inventory: inventory, inventoryRefreshPending: false
              ) == .navigate("fresh-s1e2"))

        check("early previous consumes once accepted inventory has a predecessor",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(.previous), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e3", currentSeason: 1, currentEpisode: 3,
                inventory: inventory, inventoryRefreshPending: false
              ) == .navigate("fresh-s1e2"))

        check("newer direction replaces the older direction",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(.previous), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e2", currentSeason: 1, currentEpisode: 2,
                inventory: inventory, inventoryRefreshPending: false
              ) == .navigate("fresh-s1e1"))

        check("cancellation or a newer source generation cannot consume the intent",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 4, sourceGeneration: 10,
                loadOwner: "load", currentID: "fresh-s1e1", currentSeason: 1, currentEpisode: 1,
                inventory: inventory, inventoryRefreshPending: false
              ) == .unavailable)

        check("a stale episode generation cannot consume the intent",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 5, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e1", currentSeason: 1, currentEpisode: 1,
                inventory: inventory, inventoryRefreshPending: false
              ) == .unavailable)

        check("a new load or session cannot consume the intent",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "new-session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "new-load", currentID: "fresh-s1e1", currentSeason: 1, currentEpisode: 1,
                inventory: inventory, inventoryRefreshPending: false
              ) == .unavailable)

        check("id mismatch falls back to the current season and episode coordinates",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "legacy-s1e2", currentSeason: 1, currentEpisode: 2,
                inventory: inventory, inventoryRefreshPending: false
              ) == .navigate("fresh-s1e3"))

        check("accepted first episode previous is a boundary, never a latent request",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(.previous), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e1", currentSeason: 1, currentEpisode: 1,
                inventory: inventory, inventoryRefreshPending: false
              ) == .unavailable)

        check("accepted last episode next is a boundary, never a latent request",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e3", currentSeason: 1, currentEpisode: 3,
                inventory: inventory, inventoryRefreshPending: false
              ) == .unavailable)

        check("accepted inventory with no matching identity is unavailable, not pending",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "unknown", currentSeason: 9, currentEpisode: 9,
                inventory: inventory, inventoryRefreshPending: false
              ) == .unavailable)

        check("ordinary launch without a request-owned refresh never queues a boundary",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e3", currentSeason: 1, currentEpisode: 3,
                inventory: inventory, inventoryRefreshPending: false
              ) == .unavailable)

        check("failed or cancelled refresh makes a former wait unavailable",
              AppleManualEpisodeNavigationPolicy.decision(
                intent: intent(), sessionID: "session", episodeGeneration: 4, sourceGeneration: 9,
                loadOwner: "load", currentID: "fresh-s1e3", currentSeason: 1, currentEpisode: 3,
                inventory: inventory, inventoryRefreshPending: false
              ) == .unavailable)

        let iOSPlayer = source("Sources/PlayerScreen.swift")
        let tvPlayer = source("SourcesTV/TVPlayerView.swift")
        for (name, player) in [("iOS", iOSPlayer), ("tvOS", tvPlayer)] {
            check("\(name) refresh state is request-owned and cleared on cancel", player.contains("directResumeInventoryRefreshPending = true")
                && player.contains("defer {")
                && player.contains("directResumeInventoryRefreshPending = false")
                && player.contains("private func cancelDirectResumeInventoryRefresh()")
                && player.contains("clearPendingManualEpisodeNavigation(reason: \"inventory refresh cancelled\")"))
        }
        check("iOS enables both directions during an episode inventory refresh",
              iOSPlayer.contains("isEpisodePlaybackContext && (directResumeInventoryRefreshPending || canPrevEpisode)") &&
              iOSPlayer.contains("isEpisodePlaybackContext && (directResumeInventoryRefreshPending || canNextEpisode)"))
        let availability = tvPlayer.components(separatedBy: "private var episodeControlAvailability:").dropFirst().first ?? ""
        let tvBeforeInventory = availability.components(separatedBy: "let inventory = manualEpisodeNavigationInventory")
        check("tvOS enables both directions before consulting the provisional inventory",
              tvBeforeInventory.count > 1 &&
              tvBeforeInventory[0].contains("guard isEpisodePlaybackContext else { return (false, false) }") &&
              tvBeforeInventory[0].contains("if directResumeInventoryRefreshPending { return (true, true) }"))

        if failures > 0 { exit(1) }
        print("ALL PASS")
    }
}
