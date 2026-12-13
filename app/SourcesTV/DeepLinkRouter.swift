import SwiftUI

/// Routes an inbound `vortx://` link into the running shell.
///
/// Links come from the Top Shelf extension and from anywhere a VortX link is shared (`VortXLink`: a title,
/// optionally an episode and a time). `StremioTVApp`'s `onOpenURL` hands the URL here, the destination is parked,
/// and `RootView` presents it.
///
/// A pending destination is held rather than acted on, because a link can arrive at ANY moment,
/// including during a cold launch triggered BY the link, before the shell has mounted or a profile
/// has been picked. Parking it lets the presenter decide when it is safe to show, and lets the
/// splash and the profile picker run first.
@MainActor
final class DeepLinkRouter: ObservableObject {
    static let shared = DeepLinkRouter()
    private init() {}

    /// The title a link asked us to open, or nil. `RootView` presents this and clears it on dismiss.
    @Published var detailTarget: DeepLinkDetailTarget?
    /// The parked trailer link whose trailer has been claimed, so its title page shown again does not replay it.
    private var claimedTrailer: DeepLinkDetailTarget?

    /// Handle an inbound URL. Ignores anything that is not one of ours, so an unrelated URL handed to
    /// `onOpenURL` is a no-op.
    func handle(_ url: URL, applyInfuseImmediately: Bool) {
        // Infuse reporting where the viewer stopped (its x-success callback).
        if InfuseReturnCoordinator.handle(url, applyImmediately: applyInfuseImmediately) { return }
        // A shared VortX link: the title page, with the episode and time it names. Even a play link only opens the
        // page with Play ready; the profile, PIN and Kids rules run before it shows, and nothing starts by itself.
        if let link = VortXLink.parse(url, scheme: TopShelfSnapshot.urlScheme) {
            DiagnosticsLog.log("deeplink", "open detail type=\(link.type) episode=\(link.episode != nil) "
                + "time=\(link.startSeconds != nil) play=\(link.intent == .play)")
            detailTarget = DeepLinkDetailTarget(id: link.id, type: link.type, action: .open, parkedAt: Date(),
                                                episode: link.episode, startSeconds: link.startSeconds,
                                                intent: link.intent)
            return
        }
        // The Top Shelf's own trailer link. The shelf reader is not asked to open a title: an open link the shared
        // reader refused, for a field it cannot read, opens nothing here either, as on every other device.
        guard let link = TopShelfSnapshot.parse(url) else {
            DiagnosticsLog.log("deeplink", "ignored (not ours): \(url.scheme ?? "-")://\(url.host ?? "-")")
            return
        }
        // Every case is named and there is no catch-all, so a new kind of link cannot compile until it is
        // routed here. The log names the action and the type and never the title: a link says what a
        // viewer chose.
        switch link {
        case let .open(type, _):
            DiagnosticsLog.log("deeplink", "refused open link type=\(type)")
        case let .trailer(type, id):
            // Parked with the action it asked for. Whether that action is honoured is decided when its title page
            // would be presented, once the profile is settled. A link by itself starts no playback.
            DiagnosticsLog.log("deeplink", "trailer detail type=\(type)")
            detailTarget = DeepLinkDetailTarget(id: id, type: type, action: .trailer, parkedAt: Date())
        }
    }

    /// True once for the parked trailer link `target`, and only while it is still the parked link. The title page
    /// asks before it runs the trailer, so the page shown again for the same link, after the trailer or after a
    /// profile change, does not run it again. A new press on the shelf parks a new link.
    func claimTrailer(for target: DeepLinkDetailTarget) -> Bool {
        guard target.action == .trailer, detailTarget == target, claimedTrailer != target else { return false }
        claimedTrailer = target
        return true
    }
}

/// A detail page a deep link asked for, the action it asked for, and when it was parked, so two presses on
/// the same title are two links. Mirrors `CWDetailTarget` (the Continue Watching rail's long-press target);
/// kept separate so the router owns a type that is not tied to a rail's view.
struct DeepLinkDetailTarget: Identifiable, Hashable {
    let id: String
    let type: String
    let action: TopShelfPlan.LinkAction
    let parkedAt: Date
    /// The episode a shared link names, found on the title page by its numbers.
    var episode: VortXLink.Episode? = nil
    /// Seconds into the title or the episode, the start the page's Play offers.
    var startSeconds: Int? = nil
    /// A play link opens the page with Play ready, exactly as an open link does: playback waits for a press.
    var intent: VortXLink.Intent = .open
}
