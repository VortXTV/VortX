import Foundation

/// When a parked VortX link's title page may show on iPhone, iPad and Mac. Plain values only, so every wait is
/// tested without a view (app/Tests/VortXLinkAdmissionTests.swift); `iOSDeepLinkHost` feeds it what the shell knows.
/// Apple TV decides in `RootView.syncShellCover` with the same Kids rule, `TopShelfPlan.linkDecision`.
enum VortXLinkAdmission {
    /// What the host does with the parked link now.
    enum Outcome: Equatable, Sendable {
        /// Nothing changes yet: a playing title keeps the screen, and a page already showing stays.
        case unchanged
        /// The profile picker, a PIN or the playback queue's own title page comes first. The link stays parked and
        /// its page, if one is showing, closes until they are done.
        case wait
        /// The title page shows.
        case present
        /// A Kids profile's Continue Watching is still loading: the link stays parked and is looked at again.
        case hold
        /// A Kids profile whose own Continue Watching does not hold the title: the link is forgotten.
        case drop
    }

    /// The outcome for the parked link.
    ///
    /// - `pickerOwed`: the launch picker, or the PIN behind it, is still owed.
    /// - `needsPicker`: the profile store has no settled profile yet.
    /// - `playerActive`: a title is playing.
    /// - `queueBusy`: the playback queue shows its own title page or its editor.
    /// - `kidsContinueWatching`: whether the Kids profile's own Continue Watching has loaded and holds the title.
    ///   Asked only for a Kids profile, and only once nothing else comes first.
    ///
    /// A link has no trailer here, so the Apple TV rule is asked for an open link only.
    static func decide(pickerOwed: Bool, needsPicker: Bool, playerActive: Bool, queueBusy: Bool, isKids: Bool,
                       kidsContinueWatching: () -> (loaded: Bool, contains: Bool)) -> Outcome {
        if playerActive { return .unchanged }
        if pickerOwed || needsPicker || queueBusy { return .wait }
        let kids = isKids ? kidsContinueWatching() : (loaded: false, contains: false)
        switch TopShelfPlan.linkDecision(requested: .open, isKids: isKids, selectionLoaded: kids.loaded,
                                         isInContinueWatching: kids.contains, isPublishedRecommendation: false,
                                         trailersEnabled: false) {
        case .present: return .present
        case .hold: return .hold
        case .drop: return .drop
        }
    }
}

/// The one sheet a parked link's title page shows in, kept as plain state so the hand-over from link to link is
/// tested without SwiftUI.
///
/// SwiftUI reports a dismissal only for a sheet that appeared, and quietly refuses a sheet while another one holds
/// the screen (the update prompt, say). So a page is waited on only once it has appeared: one that never appeared is
/// let go at once, and one still not on screen a moment after it was asked for is let go and offered again.
struct VortXLinkSheet<Page: Identifiable & Equatable> {
    /// The page the sheet is asked to show.
    private(set) var presented: Page?
    /// Whether `presented` has appeared on screen.
    private(set) var appeared = false
    /// A page that appeared and is closing; the next page waits for its dismissal.
    private(set) var closing: Page?

    init() {}

    /// Moves the sheet toward `desired`, nil for no page. Returns the page it has just asked for, which the host
    /// checks on a moment later (`letGoIfNotShown`), or nil when nothing new was asked for.
    mutating func show(_ desired: Page?) -> Page? {
        if let current = presented {
            guard current.id != desired?.id else { return nil }
            presented = nil
            if appeared {
                // Its dismissal is reported, and brings the next page.
                appeared = false
                closing = current
                return nil
            }
            // It never appeared, so no dismissal will be reported: nothing to wait for.
        }
        guard closing == nil, let desired else { return nil }
        presented = desired
        appeared = false
        return desired
    }

    /// The page `id` is on screen.
    mutating func didAppear(_ id: Page.ID) {
        guard presented?.id == id else { return }
        appeared = true
    }

    /// SwiftUI reported the sheet closed. True when the host should look again for the next page.
    mutating func didDismiss() -> Bool {
        guard closing != nil else { return false }
        closing = nil
        return true
    }

    /// The viewer closed page `id`. Returns it, so the host forgets its link, or nil when that page was not on screen:
    /// a page that never appeared was refused rather than closed, so its link stays parked to be offered again.
    mutating func viewerClosed(_ id: Page.ID) -> Page? {
        guard let current = presented, current.id == id else { return nil }
        presented = nil
        guard appeared else { return nil }
        appeared = false
        closing = current
        return current
    }

    /// A moment after page `id` was asked for: when it is still asked for and has not appeared, another sheet held
    /// the screen, so it is let go, and true asks the host to offer it again.
    mutating func letGoIfNotShown(_ id: Page.ID) -> Bool {
        guard let current = presented, current.id == id, !appeared else { return false }
        presented = nil
        return true
    }
}
