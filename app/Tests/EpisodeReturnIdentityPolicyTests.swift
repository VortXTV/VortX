import Foundation

@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

@main
@MainActor
private enum EpisodeReturnIdentityPolicyTests {
    static func main() {
        let available: Set<String> = ["series:2:1", "series:2:2", "series:2:3"]

        check(
            "S2E2 to accepted S2E3 returns to E3 despite delayed E2 history",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series", isVideoAvailable: available.contains,
                committedLibraryID: "series", committedVideoID: "series:2:3",
                engineVideoID: "series:2:2", attemptedLibraryID: "series",
                attemptedVideoID: "series:2:2"
            ) == "series:2:3"
        )

        check(
            "committed first-frame episode outranks delayed engine history",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series",
                isVideoAvailable: available.contains,
                committedLibraryID: "series",
                committedVideoID: "series:2:1",
                engineVideoID: "series:2:2"
            ) == "series:2:1"
        )

        check(
            "failed-before-first-frame returns to the attempted episode before stale engine history",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series",
                isVideoAvailable: available.contains,
                committedLibraryID: nil,
                committedVideoID: nil,
                engineVideoID: "series:4:4",
                attemptedLibraryID: "series",
                attemptedVideoID: "series:2:1"
            ) == "series:2:1"
        )

        check(
            "a committed first-frame episode outranks the attempted request target",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series",
                isVideoAvailable: available.contains,
                committedLibraryID: "series",
                committedVideoID: "series:2:2",
                engineVideoID: "series:2:3",
                attemptedLibraryID: "series",
                attemptedVideoID: "series:2:1"
            ) == "series:2:2"
        )

        check(
            "identity from another series cannot move this detail page",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series",
                isVideoAvailable: available.contains,
                committedLibraryID: "other-series",
                committedVideoID: "series:2:1",
                engineVideoID: "series:2:2"
            ) == "series:2:2"
        )

        check(
            "committed episode absent from inventory falls back to known engine episode",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series",
                isVideoAvailable: available.contains,
                committedLibraryID: "series",
                committedVideoID: "series:9:9",
                engineVideoID: "series:2:3"
            ) == "series:2:3"
        )

        check(
            "foreign or inventory-missing attempted targets fall back to known engine history",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series",
                isVideoAvailable: available.contains,
                committedLibraryID: nil,
                committedVideoID: nil,
                engineVideoID: "series:2:3",
                attemptedLibraryID: "other-series",
                attemptedVideoID: "series:2:1"
            ) == "series:2:3"
                && EpisodeReturnIdentityPolicy.resolve(
                    libraryID: "series",
                    isVideoAvailable: available.contains,
                    committedLibraryID: nil,
                    committedVideoID: nil,
                    engineVideoID: "series:2:3",
                    attemptedLibraryID: "series",
                    attemptedVideoID: "series:9:9"
                ) == "series:2:3"
        )

        check(
            "missing attempted target falls back to known engine history",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series",
                isVideoAvailable: available.contains,
                committedLibraryID: nil,
                committedVideoID: nil,
                engineVideoID: "series:2:3",
                attemptedLibraryID: nil,
                attemptedVideoID: nil
            ) == "series:2:3"
        )

        check(
            "unknown identities do not invent a return target",
            EpisodeReturnIdentityPolicy.resolve(
                libraryID: "series",
                isVideoAvailable: available.contains,
                committedLibraryID: "series",
                committedVideoID: "series:9:9",
                engineVideoID: "series:8:8"
            ) == nil
        )

        var receipt = EpisodeReturnReceiptState<Int, String>()
        receipt.begin(requestID: 1)
        check(
            "receipt lifecycle rejects a stale callback from another request",
            !receipt.record("series:2:2", requestID: 0)
                && receipt.close(requestID: 1) == nil
        )

        receipt.begin(requestID: 2)
        check(
            "receipt lifecycle publishes the exact committed identity only when its request closes",
            receipt.record("series:2:1", requestID: 2)
                && receipt.close(requestID: 2) == "series:2:1"
                && receipt.closedReceipt?.requestID == 2
        )

        receipt.begin(requestID: 6)
        check(
            "receipt lifecycle publishes an attempted target even without a first frame",
            receipt.recordAttempt("series:2:1", requestID: 6)
                && receipt.close(requestID: 6) == nil
                && receipt.closedAttempt?.requestID == 6
                && receipt.closedAttempt?.meta == "series:2:1"
        )

        receipt.begin(requestID: 7)
        check(
            "a trailer or metadata-less request has no attempted target",
            receipt.recordAttempt(nil, requestID: 7)
                && receipt.close(requestID: 7) == nil
                && receipt.closedAttempt?.requestID == 7
                && receipt.closedAttempt?.meta == nil
        )

        receipt.begin(requestID: 3)
        check(
            "receipt lifecycle clears an older close receipt when a newer request begins",
            receipt.closedReceipt == nil
                && receipt.close(requestID: 3) == nil
        )

        receipt.begin(requestID: 4)
        _ = receipt.record("series:2:3", requestID: 4)
        receipt.begin(requestID: 5)
        check(
            "receipt lifecycle cannot close a superseded request into the newer session",
            receipt.close(requestID: 4) == nil
                && receipt.activeRequestID == 5
                && receipt.closedReceipt == nil
        )

        receipt.begin(requestID: 8)
        _ = receipt.recordAttempt("series:2:2", requestID: 8)
        receipt.begin(requestID: 9)
        check(
            "a newer request clears the older attempted target and fences its close",
            receipt.close(requestID: 8) == nil
                && receipt.activeRequestID == 9
                && receipt.closedAttempt == nil
        )

        check(
            "nil request close cannot publish an attempted target",
            receipt.close(requestID: 9) == nil
                && receipt.closedAttempt == nil
        )

        // A manual recovery is a new page. The outgoing first-frame receipt still owns ordinary Back.
        typealias Target = FailedEpisodeSourceTarget
        let first = Target.Row(id: "E1", season: 2, episode: 1)
        let next = Target.Row(id: "next-provider-id", season: 2, episode: 2)
        let changed = Target.Row(id: "next-provider-id", season: 2, episode: 3)
        let alias = Target.Row(id: "other", season: 2, episode: 2)
        let request = Target(titleID: "series", videoID: next.id, rows: [first, next])
        check("the page selects the failed episode using its real video ID even after the catalog reorders",
              request?.index(in: [next, first]) == 0 && request?.index(in: [first, next]) == 1)
        check("a different episode at the same coordinate cannot inherit the request",
              request?.index(in: [first, alias]) == nil && request?.index(in: [changed]) == nil)
        check("duplicate coordinates or video IDs are ambiguous at capture or lookup",
              request?.index(in: [first, next, alias]) == nil && request?.index(in: [next, changed]) == nil
              && Target(titleID: "series", videoID: next.id, rows: [next, alias]) == nil
              && Target(titleID: "series", videoID: next.id, rows: [next, next]) == nil)
        check("an incomplete snapshot cannot fall back to the outgoing file or an empty ID",
              Target(titleID: "series", videoID: next.id, rows: [first]) == nil
              && Target(titleID: "series", videoID: "", rows: [first]) == nil)
        let opaque = Target.Row(id: next.id, season: nil, episode: nil)
        check("the failed player's exact coordinates survive an incomplete catalog row",
              Target(titleID: "series", videoID: next.id, rows: [opaque], attempted: [next])?.video == next)
        check("a changed opaque episode coordinate is refused in either direction",
              Target(titleID: "series", videoID: next.id, rows: [changed], attempted: [next]) == nil
              && Target(titleID: "series", videoID: next.id, rows: [next], attempted: [changed]) == nil)
        check("conflicting attempts, an alias and a stale ID in a nonempty catalog are not recovery evidence",
              Target(titleID: "series", videoID: next.id, rows: [opaque], attempted: [next, changed]) == nil
              && Target(titleID: "series", videoID: next.id, rows: [opaque, alias], attempted: [next]) == nil
              && Target(titleID: "series", videoID: next.id, rows: [first], attempted: [next]) == nil)
        check("the issued launch is sufficient before the initial inventory arrives",
              Target(titleID: "series", videoID: next.id, rows: [], attempted: [next])?.video == next)
        let special = Target.Row(id: "bonus", season: 0, episode: 1)
        check("an exact special can be recovered across the season boundary",
              Target(titleID: "series", videoID: special.id, rows: [first, special])?.index(in: [special]) == 0)
        check("a fresh prepared launch can recover its own episode without borrowing an old source panel",
              Target.failure(resolution: nil, issued: nil, preparedLaunch: "E2", current: "E2", hasAlternates: false) == "E2"
              && Target.failure(resolution: nil, issued: nil, preparedLaunch: "E1", current: "E2", hasAlternates: false) == nil
              && Target.failure(resolution: nil, issued: nil, preparedLaunch: "E2", current: "E2", hasAlternates: true) == nil)
        check("failed or issued E2 wins over E1, even when E1 has alternatives",
              Target.failure(resolution: "E2", issued: nil, preparedLaunch: "E1", current: "E1", hasAlternates: true) == "E2"
              && Target.failure(resolution: nil, issued: "E2", preparedLaunch: "E1", current: "E1", hasAlternates: true) == "E2")
        check("a conflicting issued episode never wins by accident",
              Target.failure(resolution: "E3", issued: "E2", preparedLaunch: nil, current: "E1", hasAlternates: false) == nil)

        if failures > 0 {
            print("FAILED: \(failures)")
            exit(1)
        }

        print("ALL PASS")
    }
}
