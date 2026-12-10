import CryptoKit
import Foundation

/// The app-side rules of the Apple TV Top Shelf: what a profile may put on the Home screen, and which titles.
///
/// The shelf is visible to anyone in the room without opening VortX and without passing the profile picker,
/// and on some installs the folder it is published into can be read by other apps. So every decision about
/// what may be written there is taken here, as a function of its arguments alone: nothing in this file reads
/// a preference, a file, the clock, the bundle or the network. That is what lets one slice test prove each
/// rule, and what makes a publication the same whenever its inputs are the same. The one question it puts to
/// the snapshot contract is whether a title's link is valid, which has one answer for every viewer of an app.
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

    // MARK: Recommended titles

    /// Where the recommended titles of a publication came from. A closed vocabulary, safe to print in a log
    /// line and to store.
    enum RecommendationSource: String, Codable, Sendable { case forYou, catalogs }

    /// One title that could be recommended, as its source supplied it. It holds plain values only, so a list
    /// of them can be handed from the screen that owns a source to the writer, and can be stored.
    ///
    /// `releaseInfo` is the source's own release text (a year, a range of years or a date). It is used to
    /// leave out a title that is not out yet and is never shown.
    struct RecommendationCandidate: Equatable, Sendable, Codable {
        let id, type, title: String
        let poster, background, summary, genre, releaseInfo: String?
    }

    /// The titles of several rows as one list: the first title of each row in row order, then the second of
    /// each, and so on, so that no single row fills the shelf. It only orders. Nothing is dropped here, and a
    /// title that two rows share stays twice until `select` removes the repeat.
    static func roundRobin(_ rows: [[RecommendationCandidate]]) -> [RecommendationCandidate] {
        let longest = rows.map(\.count).max() ?? 0
        var ordered: [RecommendationCandidate] = []
        for position in 0..<longest {
            for row in rows where position < row.count { ordered.append(row[position]) }
        }
        return ordered
    }

    /// Films and series in turn, a film first. When one list ends the other carries on alone.
    static func interleave(films: [RecommendationCandidate],
                           series: [RecommendationCandidate]) -> [RecommendationCandidate] {
        roundRobin([films, series])
    }

    /// The recommended titles of one publication, at most `TopShelfSnapshot.maxRecommended` of them, and the
    /// source they came from. No titles means no source.
    ///
    /// Every publication calls this with whatever candidates are in hand, a list kept from an earlier launch
    /// included, so nothing that passed once is ever shown again without passing again.
    ///
    /// - Scope `none`: nothing, from either list.
    /// - Scope `all`: For You when it is allowed and any of its titles passes, otherwise the built-in catalog
    ///   when it is allowed and any of its titles passes, otherwise nothing. The two are never mixed, so a
    ///   short For You list is not topped up. A title passes when it is listable (`isListable`), its poster
    ///   is an https address, it is not in the Continue Watching part by type and id, and its id is not in
    ///   the watched set. A title is returned exactly as it was given.
    /// - Scope `common`: the list of `commonList`, when the built-in catalog is allowed. In this scope
    ///   `forYou`, `forYouAllowed`, `continueWatching` and `watchedIDs` are not looked at.
    ///
    /// In every scope a type and id is listed once, the first time it passes, and a title that does not pass
    /// never takes the place of one that does: the cap is applied last.
    static func select(forYou: [RecommendationCandidate], catalogs: [RecommendationCandidate],
                       scope: RecommendationScope, forYouAllowed: Bool, catalogsAllowed: Bool,
                       excluding continueWatching: [TopShelfSnapshot.Item], watchedIDs: Set<String>,
                       currentYear: Int) -> (source: RecommendationSource?, items: [RecommendationCandidate]) {
        switch scope {
        case .none:
            return (nil, [])
        case .common:
            guard catalogsAllowed else { return (nil, []) }
            let titles = commonList(from: catalogs, currentYear: currentYear)
            if titles.isEmpty { return (nil, []) }
            return (.catalogs, titles)
        case .all:
            let inProgress = Set(continueWatching.map { (row: TopShelfSnapshot.Item) -> TitleKey in
                TitleKey(type: row.type, id: row.id)
            })
            func passing(_ candidates: [RecommendationCandidate]) -> [RecommendationCandidate] {
                firstUnique(candidates.filter { (candidate: RecommendationCandidate) -> Bool in
                    isListable(candidate, currentYear: currentYear)
                        && isSecureAddress(candidate.poster)
                        && !inProgress.contains(TitleKey(type: candidate.type, id: candidate.id))
                        && !watchedIDs.contains(candidate.id)
                })
            }
            if forYouAllowed {
                let titles = passing(forYou)
                if !titles.isEmpty { return (.forYou, titles) }
            }
            if catalogsAllowed {
                let titles = passing(catalogs)
                if !titles.isEmpty { return (.catalogs, titles) }
            }
            return (nil, [])
        }
    }

    /// The recommended titles for a group other apps can read: the same titles, in the same order, with the
    /// same text and the same poster addresses for every viewer of the same catalog.
    ///
    /// It is built from the built-in catalog list and the year, and from nothing else. This function is never
    /// handed the watched ids, the Continue Watching part or For You, so no difference between two viewers'
    /// history or interests can change a byte of what it returns: a title the viewer has finished, or is
    /// part-way through, stays in the list.
    ///
    /// A title is listed when it is listable (`isListable`) and its id has the public form that
    /// `commonPoster(forID:)` accepts. Its poster is always that derived address and never the string that
    /// came with the candidate, and the background that came with it is not carried at all. The title, the
    /// summary, the genre and the release text are the catalog's own public text.
    private static func commonList(from catalogs: [RecommendationCandidate], currentYear: Int) -> [RecommendationCandidate] {
        firstUnique(catalogs.compactMap { (candidate: RecommendationCandidate) -> RecommendationCandidate? in
            guard isListable(candidate, currentYear: currentYear),
                  let derived = commonPoster(forID: candidate.id) else { return nil }
            return RecommendationCandidate(id: candidate.id, type: candidate.type, title: candidate.title,
                                           poster: derived, background: nil, summary: candidate.summary,
                                           genre: candidate.genre, releaseInfo: candidate.releaseInfo)
        })
    }

    /// The poster address for a title whose id has the public form, built from the id alone. Nil for any
    /// other id.
    ///
    /// The public form is `tt` followed by digits and nothing else. Holding the id to exactly that keeps an
    /// id private to one add-on out of the common list, and means the address is always well formed: the id
    /// cannot add a path step, a query or a space to it.
    static func commonPoster(forID id: String) -> String? {
        let bytes = Array(id.utf8)
        guard bytes.count > 2, bytes[0] == 0x74, bytes[1] == 0x74,
              bytes.dropFirst(2).allSatisfy({ (byte: UInt8) -> Bool in (0x30...0x39).contains(byte) })
        else { return nil }
        return "https://images.metahub.space/poster/medium/\(id)/img"
    }

    /// A title is one type and one id: a film and a series may share an id.
    private struct TitleKey: Hashable {
        let type, id: String
    }

    /// The only types the shelf recommends. Live channels and every other type stay off it, whatever the
    /// link grammar accepts now or later.
    private static let recommendedTypes: Set<String> = ["movie", "series"]

    /// What follows the four digits of a release text that starts with a year: nothing, a hyphen, either long
    /// dash, a space or a slash. The two long dashes are written as escapes so that this file holds neither.
    private static let yearBoundaries: Set<Character> = ["-", "\u{2013}", "\u{2014}", " ", "/"]

    /// What every recommended title must be, whoever is watching: a film or a series, with a title to show,
    /// an id that the shelf's link can carry there and back, and a release that is not later than this year.
    private static func isListable(_ candidate: RecommendationCandidate, currentYear: Int) -> Bool {
        recommendedTypes.contains(candidate.type)
            && !candidate.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && TopShelfSnapshot.hasValidAction(type: candidate.type, id: candidate.id)
            && !startsAfter(candidate.releaseInfo, year: currentYear)
    }

    /// Whether a release text starts with a year later than `year`. A catalog often gives a year or a range
    /// of years where a date would be, so the first four digits decide, and only when they stand alone or
    /// are followed by one of `yearBoundaries`. Text that does not start that way says nothing about the
    /// year, and the title is kept.
    private static func startsAfter(_ releaseInfo: String?, year: Int) -> Bool {
        guard let release = releaseInfo?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        let digits = release.prefix(4)
        guard digits.utf8.count == 4,
              digits.utf8.allSatisfy({ (byte: UInt8) -> Bool in (0x30...0x39).contains(byte) }),
              let first = Int(digits) else { return false }
        if let next = release.dropFirst(4).first, !yearBoundaries.contains(next) { return false }
        return first > year
    }

    /// The reader's rule for a remote poster: an https address with a host.
    private static func isSecureAddress(_ address: String?) -> Bool {
        guard let address, let url = URL(string: address) else { return false }
        return url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
    }

    /// The candidates with each type and id once, the first one kept, cut to the most one publication carries.
    private static func firstUnique(_ candidates: [RecommendationCandidate]) -> [RecommendationCandidate] {
        var seen = Set<TitleKey>()
        let unique = candidates.filter { (candidate: RecommendationCandidate) -> Bool in
            seen.insert(TitleKey(type: candidate.type, id: candidate.id)).inserted
        }
        return Array(unique.prefix(TopShelfSnapshot.maxRecommended))
    }
}
