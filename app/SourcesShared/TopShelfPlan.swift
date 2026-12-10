import CryptoKit
import Foundation

/// The app-side rules of the Apple TV Top Shelf: what a profile may put on the Home screen, and which titles.
///
/// The shelf is visible to anyone in the room without opening VortX and without passing the profile picker,
/// and on some installs the folder it is published into can be read by other apps. So every decision about
/// what may be written there is taken here, as a function of its arguments alone: nothing in this file reads
/// a preference, a file, the clock, the bundle or the network. That is what lets one slice test prove each
/// rule, and what makes a publication the same whenever its inputs are the same.
///
/// The extension does NOT compile this file. What the reader needs lives in `TopShelfSnapshot.swift`; this
/// file holds only what the app decides before it writes. It imports nothing with a user interface, so every
/// Apple target that compiles `SourcesShared` can compile it.
enum TopShelfPlan {

    // MARK: Gate

    /// Everything the gate looks at. The two show values are the effective settings (see
    /// `effectiveShowRecommended`), `pinOptInOn` is the answer of `pinOptInIsOn`, and `group` is the class of
    /// the App Group the publication would be written into.
    struct GateInput: Equatable, Sendable {
        let showContinueWatching: Bool
        let showRecommended: Bool
        let profileHasPIN: Bool
        let pinOptInOn: Bool
        let isKids: Bool
        let group: TopShelfSnapshot.AppGroupSource
    }

    /// Which recommended titles a publication may carry.
    ///
    /// - `none`: no recommended part.
    /// - `common`: only the list that is the same for every viewer, built from the built-in catalog with no
    ///   filter that depends on this viewer. It is the only scope a group other apps can read ever gets.
    /// - `all`: every source and every filter, for a group no other app can read.
    enum RecommendationScope: Sendable { case none, common, all }

    /// What the active profile may publish. A closed gate publishes nothing at all.
    struct Gate: Equatable, Sendable {
        let continueWatching: Bool
        let recommendations: RecommendationScope
        /// Neither part may be shown, so the shelf is the static banner.
        var isClosed: Bool { !continueWatching && recommendations == .none }
    }

    /// The one decision about what the active profile may put on the Home screen. It is evaluated before any
    /// title is selected or requested, so a refusal here costs no lookup and leaves nothing behind.
    ///
    /// - Without a group there is nowhere to publish: closed.
    /// - A profile with a PIN publishes nothing until it has opted in under its current PIN, because the
    ///   shelf is visible without that PIN: closed.
    /// - Continue Watching follows its own setting.
    /// - Recommended titles need their setting on and a profile that is not Kids, since no source of them is
    ///   filtered for children. They are `all` on a canonical or dedicated group and `common` on a signer
    ///   group, so nothing derived from this viewer's history or interests is added to a folder other apps
    ///   can read.
    static func gate(_ input: GateInput) -> Gate {
        let closed = Gate(continueWatching: false, recommendations: .none)
        guard input.group != .none else { return closed }
        if input.profileHasPIN && !input.pinOptInOn { return closed }
        guard input.showRecommended, !input.isKids else {
            return Gate(continueWatching: input.showContinueWatching, recommendations: .none)
        }
        let scope: RecommendationScope
        switch input.group {
        case .canonical, .dedicated: scope = .all
        case .signer: scope = .common
        case .none: scope = .none
        }
        return Gate(continueWatching: input.showContinueWatching, recommendations: scope)
    }

    // MARK: Default of the recommended setting

    /// Whether recommended titles are shown, from the two stored settings (nil means never stored).
    ///
    /// A stored value is returned as it is. With none stored, a viewer who had already stored Hide for
    /// Continue Watching gets Hide here as well: that Hide meant the static banner, and an update must not
    /// put titles back on a screen the viewer cleared. Everyone else gets Show.
    static func effectiveShowRecommended(stored: Bool?, showContinueWatchingStored: Bool?) -> Bool {
        if let stored { return stored }
        return showContinueWatchingStored != false
    }

    /// Whether the Hide that `effectiveShowRecommended` derived should now be stored as an explicit choice.
    ///
    /// True only for a Hide derived from the other setting's stored Hide. Stored once, it syncs like any
    /// choice and no longer flips when Continue Watching is shown again. A derived Show is never stored, so
    /// a Hide that arrives later from another device is still respected.
    static func persistsDerivedHide(stored: Bool?, showContinueWatchingStored: Bool?) -> Bool {
        stored == nil && showContinueWatchingStored == false
    }

    // MARK: PIN opt-in

    /// Separates this digest from any other use of the same hash over the same values.
    private static let pinOptInDomain = "vortx.topShelf.pinOptIn.v1"

    /// The value stored when a profile with a PIN chooses to appear on the Home screen: a SHA-256 digest of
    /// the per-install salt, the profile id and the profile's stored PIN, as 64 lower-case hexadecimal
    /// characters.
    ///
    /// It is a change detector, not a secret. Binding the choice to these three values means it ends by
    /// itself when the PIN is changed or removed, and that a profile of another account that happens to carry
    /// the same id does not inherit it. Each part is preceded by its length, so no two different triples
    /// share one input to the digest. The digest cannot be read back into the PIN it was made from.
    static func pinOptInMarker(profileID: String, pin: String, salt: String) -> String {
        var input = Data(pinOptInDomain.utf8)
        for part in [salt, profileID, pin] {
            let bytes = Data(part.utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { input.append(contentsOf: $0) }
            input.append(bytes)
        }
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a profile's opt-in still counts: only while the stored marker is exactly the marker of the
    /// profile's current PIN under this install's salt.
    ///
    /// A missing or empty marker, PIN, salt or profile id reads as off, and so does any stored value that is
    /// not the marker itself. The answer is therefore off after the PIN is removed or changed, on another
    /// install, and for a plain flag written in the marker's place.
    static func pinOptInIsOn(storedMarker: String?, profileID: String, pin: String?, salt: String?) -> Bool {
        guard let storedMarker, !storedMarker.isEmpty, !profileID.isEmpty,
              let pin, !pin.isEmpty,
              let salt, !salt.isEmpty else { return false }
        return storedMarker == pinOptInMarker(profileID: profileID, pin: pin, salt: salt)
    }

    // MARK: Empty publications

    /// Why a publication carries no titles. A closed vocabulary, safe to print in a log line.
    enum EmptyReason: String, Sendable { case gateClosed, staleIntent, nothingToShow, authBoundary, explicitClear }

    /// Whether an empty publication also removes the stored wide art.
    ///
    /// A wide file's name identifies a title. On a signer group other apps can read the folder, so every
    /// empty publication wipes it, whatever the reason. On a canonical or dedicated group no other app can
    /// read it: there the files are kept only when the selection is momentarily not current, so the next
    /// publication is a spotlight at once, and every other reason wipes them.
    static func wipesWideFolder(onEmpty reason: EmptyReason, group: TopShelfSnapshot.AppGroupSource) -> Bool {
        switch group {
        case .canonical, .dedicated: return reason != .staleIntent
        case .signer, .none: return true
        }
    }
}
