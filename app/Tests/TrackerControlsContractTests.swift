import Foundation

/// Presentation wiring only. TrackerActionTests and TrackerRatingsStoreTests exercise the underlying behavior.
@main struct TrackerControlsContractTests {
    static func main() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ name: String) throws -> String {
            try String(contentsOf: app.appendingPathComponent(name + ".swift"), encoding: .utf8)
        }
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        for name in ["SourcesiOS/iOSDetailView", "SourcesTV/DetailView"] {
            let detail = try source(name)
            check(detail.components(separatedBy: "TrackerActionsButton(").count >= 3, "Title and episode choices on " + name)
            check(detail.contains("TrackerLibraryAction(") && detail.contains("TrackerLibrarySelection.$intent.withValue("),
                  "Library destination frozen before persistence on " + name)
        }
        for name in ["SourcesiOS/iOSRootView", "SourcesTV/SharedUI"] {
            let card = try source(name)
            check(card.contains(".trackerLibraryConfirmation(")
                && card.components(separatedBy: "TrackerLibrarySelection.$intent.withValue(").count >= 3,
                  "Poster menus use confirmed destinations on " + name)
        }
        let service = try source("SourcesShared/SIMKLService")
        check(service.contains("if TrackerViewer.origin != nil { throw error }") &&
              service.contains("if status == 401 {") && !service.contains("status == 401 || status == 403"),
              "Incomplete SIMKL readback and forbidden scopes must preserve interrupted actions")
        let chip = try source("SourcesShared/TraktRatingControl")
        check(chip.contains("selection.metaPath.id == expectedID") && chip.contains("stream.id == videoID") &&
              chip.contains("selection.liveProvider == nil") && chip.contains("target.matches(videoID:") &&
              chip.contains("!playback.playerActive") && chip.contains("phase == .active"), "Displayed video and viewer gates")
        for control in [chip, try source("SourcesShared/TraktCheckinChip")] {
            check(control.contains("let meta = details.advisoryMetadata,") &&
                  control.contains("meta.showDetailCredits, meta.permitsRelease,") &&
                  control.contains("$0.permitsDetailPreview && $0.permitsRelease && $0.labelScope.allows(expectedID)"),
                  "Retained or unavailable metadata cannot authorize a tracker action")
        }
        let sheet = try source("SourcesShared/SIMKLRatingControl")
        check(sheet.contains("destination.submit(") && sheet.contains("destination.reconcile(") &&
              sheet.contains("role: .destructive") && sheet.contains(".onDisappear") &&
              sheet.contains("request?.cancel()"), "Service selection, confirmation, retries and cancellation")
        let settings = try source("SourcesShared/ExternalServicesSettingsView")
        for service in ["trakt", "simkl"] {
            check(settings.contains("TrackerDeliveryStatus(service: ." + service) &&
                  settings.contains("$ratings.tracking(ExternalSyncToggle." + service + "Ratings)") &&
                  settings.contains("$watchlist.tracking(ExternalSyncToggle." + service + "Watchlist)"),
                  service + " status and permission invalidation")
        }
        check(settings.contains("!profiles.needsPicker, TrackerViewer.capture() != nil") &&
              settings.contains("guard let viewer, viewer.isCurrent(), let displayed,") &&
              settings.contains("$importWatched.tracking(ExternalSyncToggle.traktImportWatched)") &&
              settings.contains("$importWatched.tracking(ExternalSyncToggle.simklImportWatched)"),
              "Tracking settings require an unlocked owner and the displayed account")
        let coordinator = try source("SourcesShared/ScrobbleCoordinator")
        check(coordinator.contains("guard let selected = TrackerLibrarySelection.intent,") &&
              !coordinator.contains("TrackerLibrarySelection.intent ??"), "Missing destination proof cannot authorize a watchlist change")
        let trakt = try source("SourcesShared/TraktService")
        check(trakt.contains("allowRefresh: playback && TraktPlaybackRetry.profileID == nil"),
              "Manual submissions and retries cannot obtain new credentials")
        let toggle = try source("SourcesShared/ExternalSyncToggleSync")
        let backup = try source("SourcesShared/SettingsBackup")
        check(toggle.contains("t.wire == \"watchlist\"") &&
              ["simklWatchlist", "traktWatchlist", "traktRatings", "simklRatings"].allSatisfy {
                  backup.contains("destination == ExternalSyncToggle." + $0)
              }, "Restored permissions invalidate open actions")
        check(settings.contains("revokeAndSignOut(expected:") && settings.contains("SIMKLAuth.shared.signOut(expected:") &&
              settings.contains("SIMKLAuth.sessionDidSettle"), "Disconnect uses the confirmed credential")
        let checkin = try source("SourcesShared/TraktCheckinChip")
        check(checkin.contains("Check in on Trakt") && checkin.contains("End Trakt check-in?"), "Trakt check-in identifies destination and confirms cancellation")
        check(checkin.contains("TrackerRatingTarget(catalogID: expectedID") && checkin.contains("target.matches(videoID:")
              && checkin.contains("selection.liveProvider == nil") && checkin.contains("!playback.playerActive")
              && coordinator.contains("if manual {") && coordinator.contains("TrackerRatingTarget(catalogID: libraryId"),
              "Check-ins require an exact, visible movie or primary episode and a canonical provider identity")
        if !failures.isEmpty { print(failures.joined(separator: "\n")); exit(1) }
        print("PASS Apple tracker controls, read-only status and provider-scoped confirmations")
    }
}
