#if os(iOS) || os(macOS)
import SwiftUI

/// The newest VortX link the app was handed, parked until the shell can show it. A link can arrive at any moment,
/// including a cold launch started by the link itself, before the profile picker or a PIN has run, so it waits here
/// and `iOSDeepLinkHost` decides when its title page may show.
@MainActor
final class VortXLinkInbox: ObservableObject {
    static let shared = VortXLinkInbox()
    private init() {}

    /// One received link. Two taps on the same link are two parked links.
    struct Parked: Identifiable, Equatable {
        let id = UUID()
        let link: VortXLink
    }

    @Published private(set) var parked: Parked?

    /// Parks `url` when it is a VortX link and reports whether it was one; anything else is left alone. The log names
    /// what the link carries and never the title: a link says what a viewer chose.
    @discardableResult
    func receive(_ url: URL) -> Bool {
        guard let link = VortXLink.parse(url, scheme: TopShelfSnapshot.urlScheme) else { return false }
        DiagnosticsLog.log("deeplink", "open detail type=\(link.type) episode=\(link.episode != nil) "
            + "time=\(link.startSeconds != nil) play=\(link.intent == .play)")
        parked = Parked(link: link)
        return true
    }

    /// Forgets `link` only while it is still the parked one, so a newer link is never lost.
    func clear(_ link: Parked) {
        guard parked == link else { return }
        parked = nil
    }
}

/// Shows a parked VortX link's title page as a sheet over the shell, the same way the playback queue shows its
/// titles. The page opens on the episode and time the link names and never starts playback by itself: Play is
/// ready, and the viewer presses it. The link waits behind the profile picker and a PIN, never interrupts a playing
/// title, and a Kids profile only opens titles in its own Continue Watching, as on Apple TV.
@MainActor
struct iOSDeepLinkHost: ViewModifier {
    /// True while the profile picker, or the PIN behind it, is still owed. A link waits until both are done.
    let pickerOwed: Bool

    /// How long a link may wait for a Kids profile's Continue Watching before it is dropped, and how often it is
    /// looked at again meanwhile. The same limits as Apple TV.
    private static let holdLimit: TimeInterval = 10
    private static let holdPoll: TimeInterval = 1

    @ObservedObject private var inbox = VortXLinkInbox.shared
    @ObservedObject private var queue = PlaybackTitleQueue.shared
    @ObservedObject private var gate = FullscreenPlaybackGate.shared
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var core: CoreBridge
    @State private var presented: VortXLinkInbox.Parked?
    @State private var dismissing: VortXLinkInbox.Parked?
    @State private var hold: (link: VortXLinkInbox.Parked, since: Date)?

    func body(content: Content) -> some View {
        content
            .sheet(item: presentation, onDismiss: didDismiss) { parked in
                NavigationStack {
                    iOSDetailView(id: parked.link.id, type: parked.link.type, title: "",
                                  initialResumeSeconds: parked.link.startSeconds.map(Double.init),
                                  linkEpisode: parked.link.episode)
                }
                .interactiveDismissDisabled(gate.playerActive)
                #if os(macOS)
                .frame(minWidth: 760, minHeight: 600)
                #endif
            }
            .onAppear { synchronize() }
            .onValueChange(of: inbox.parked) { _ in synchronize() }
            .onValueChange(of: pickerOwed) { _ in synchronize() }
            .onValueChange(of: profiles.needsPicker) { _ in synchronize() }
            .onValueChange(of: profiles.activeID) { _ in synchronize() }
            .onValueChange(of: gate.activePlayers) { _ in synchronize() }
            .onValueChange(of: queue.change) { _ in synchronize() }
    }

    private var presentation: Binding<VortXLinkInbox.Parked?> {
        let expected = presented?.id
        return Binding(get: { presented }, set: { value in
            // SwiftUI writes nil for an interactive dismissal; only this presentation is acknowledged.
            guard case nil = value, let current = presented, current.id == expected else { return }
            dismissing = current
            presented = nil
            inbox.clear(current)
        })
    }

    private func synchronize() {
        // A playing title keeps its page; the link shows once the player closes.
        guard !gate.playerActive else { return }
        let desired = waitingForTheShell ? nil : decided()
        if let current = presented {
            guard current.id != desired?.id else { return }
            dismissing = current
            presented = nil
            return
        }
        guard case nil = dismissing else { return }
        presented = desired
    }

    /// The picker and PIN run first, and the playback queue's own title page keeps the one sheet slot.
    private var waitingForTheShell: Bool {
        pickerOwed || profiles.needsPicker || queue.route != nil || queue.editorID != nil
    }

    /// The parked link if it may show now. Decided here, once the profile is settled, because the link may have
    /// arrived before the picker or a PIN ran. Waits for a Kids profile's Continue Watching, then drops a title
    /// that is not in it.
    private func decided() -> VortXLinkInbox.Parked? {
        guard let parked = inbox.parked else { return nil }
        let isKids = profiles.active?.isKids == true
        let kids = isKids ? kidsContinueWatching(parked.link) : (loaded: false, contains: false)
        switch TopShelfPlan.linkDecision(requested: .open, isKids: isKids, selectionLoaded: kids.loaded,
                                         isInContinueWatching: kids.contains, isPublishedRecommendation: false,
                                         trailersEnabled: false) {
        case .present:
            hold = nil
            return parked
        case .hold:
            holdLink(parked)
            return nil
        case .drop:
            dropLink(parked)
            return nil
        }
    }

    /// Whether the active Kids profile's own Continue Watching has loaded, and whether it holds the link's title. One
    /// that is not current for the profile, or still empty, has not loaded yet.
    private func kidsContinueWatching(_ link: VortXLink) -> (loaded: Bool, contains: Bool) {
        let snapshot = HomeContinueWatchingSelection.current(core: core, profiles: profiles)
        guard snapshot.intent.isCurrent(core: core, profiles: profiles), !snapshot.selection.items.isEmpty else {
            return (loaded: false, contains: false)
        }
        let contains = snapshot.selection.items.contains { (item: CoreCWItem) -> Bool in
            item.type == link.type && item.id == link.id
        }
        return (loaded: true, contains: contains)
    }

    /// Keeps `link` parked while a Kids profile's Continue Watching loads, looking again every second, and drops it
    /// once it has waited longer than the limit. The wait starts at the first hold, not when the link arrived.
    private func holdLink(_ link: VortXLinkInbox.Parked) {
        guard let current = hold, current.link == link else {
            hold = (link: link, since: Date())
            let delays: [TimeInterval] = Array(stride(from: Self.holdPoll, to: Self.holdLimit, by: Self.holdPoll))
                + [Self.holdLimit + 0.5]
            for delay in delays {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    guard hold?.link == link else { return }
                    synchronize()
                }
            }
            return
        }
        guard Date().timeIntervalSince(current.since) > Self.holdLimit else { return }
        dropLink(link)
    }

    private func dropLink(_ link: VortXLinkInbox.Parked) {
        hold = nil
        DiagnosticsLog.log("deeplink", "dropped for a Kids profile")
        inbox.clear(link)
    }

    /// The viewer's own dismissal already forgot the link (see `presentation`). A dismissal by the shell, for the
    /// picker or a newer link, keeps it parked, so it shows again once the profile is settled.
    private func didDismiss() {
        guard dismissing != nil else { return }
        dismissing = nil
        synchronize()
    }
}
#endif
