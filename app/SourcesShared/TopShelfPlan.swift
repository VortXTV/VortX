import CryptoKit
import Foundation

/// The app-side rules of the Apple TV Top Shelf: what a profile may put on the Home screen, and which titles.
///
/// The shelf is visible to anyone in the room without opening VortX and without passing the profile picker,
/// and on some installs the folder it is published into can be read by other apps. So every decision about
/// what may be written there is taken here, as a function of its arguments alone: nothing in this file reads
/// a preference, a file, the clock, the bundle or the network. That is what lets one slice test prove each
/// rule, and what makes a publication the same whenever its inputs are the same. What it asks of the snapshot
/// contract is answered from arguments alone as well: whether a title's link is valid, which slots a
/// spotlight has, and what the extension shows for a given content.
///
/// The extension does NOT compile this file. What the reader needs lives in `TopShelfSnapshot.swift`; this
/// file holds only what the app decides before it writes. It imports nothing with a user interface, so every
/// Apple target that compiles `SourcesShared` can compile it.
enum TopShelfPlan {

    // Only closed diagnostic reasons reach Settings. Never include group names, paths or titles.
    static func settingsIssue(_ input: GateInput, source: String, decision: String) -> String? {
        if source == "signedMalformed" {
            return "Couldn’t read the extension’s signing information. Top Shelf needs the Full app with its extension intact."
        }
        if decision == "containerDenied" {
            return "Apple TV denied access to shared storage. This install can’t share titles with the extension."
        }
        guard decision == "selected", input.group != .none else {
            return "This install has no shared App Group. Top Shelf needs the Full app and its extension to share storage."
        }
        guard gate(input).isClosed else { return nil }
        if input.profileHasPIN && !input.pinOptInOn {
            return "PIN privacy is on. Choose Show for this profile to include it on Apple TV Home."
        }
        if input.isKids && input.showRecommended {
            return "Kids profiles can only use Continue Watching. Choose Show to include that row."
        }
        return "Both rows are set to Hide. Choose Show for a row to include it on Apple TV Home."
    }

    static func settingsPublication(_ status: TopShelfSnapshot.ReadStatus, last: TopShelfSnapshot.ProviderReceipt?,
                                    written: TopShelfSnapshot.PublicationID? = nil,
                                    read: TopShelfSnapshot.PublicationID? = nil) -> String {
        switch status {
        case .noContainer:
            return "Shared storage is unavailable. This install can’t share titles with the Top Shelf extension."
        case .empty:
            if let last, last.output == .empty, last.matches(written: written, read: read) {
                return "No eligible titles. The extension read this empty update."
            }
            return "No eligible titles yet. Refresh after watching a title or updating your recommendations."
        case .ready:
            guard let written, let read else {
                return "Earlier shelf format. The extension’s response can’t be matched until the titles change."
            }
            guard let last else { return "VortX saved titles. No recent response from the extension." }
            guard last.publicationID != nil else {
                switch last.output {
                case .fileUnavailable:
                    return "VortX saved titles. The extension couldn’t open the file on its last attempt. Return to Apple TV Home to retry."
                case .invalidSnapshot:
                    return "VortX saved titles. The extension’s last read found invalid data. Choose Refresh and return to Apple TV Home."
                case .unavailable:
                    return "VortX saved titles. The shelf was unavailable on the extension’s last attempt. Return to Apple TV Home to retry."
                default:
                    return "VortX saved titles. The extension’s last response didn’t identify an update."
                }
            }
            guard last.matches(written: written, read: read) else {
                return "VortX saved titles. The last response was for a different update."
            }
            switch last.output {
            case .rows, .spotlight:
                return "The extension read this update and prepared titles. Check Apple TV Home to see the result."
            case .empty, .unavailable, .fileUnavailable, .invalidSnapshot, .noUsableTitles:
                return "The extension read this update but found no usable titles."
            }
        default:
            return "Couldn’t read the saved titles. Refresh and check shared storage."
        }
    }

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

    /// Only the app can check the viewer, local preferences and active provider. A movie outlives the
    /// current network path, so either Save Data choice conservatively keeps the system shelf on artwork.
    static func permitsPreview(_ input: GateInput, autoplay: Bool, savesData: Bool, systemAllows: Bool,
                               requiresSelection: Bool) -> Bool {
        !gate(input).isClosed && !input.isKids && (input.group == .canonical || input.group == .dedicated)
            && autoplay && !savesData && systemAllows && !requiresSelection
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
    /// itself when the PIN is changed or removed. It does not tell accounts apart: the owner profile has the
    /// same id on every account and a stored PIN depends only on that id and the digits, so another account's
    /// owner with the same digits would give the same marker. That case is closed by `clear()`, which removes
    /// every choice and the salt when an account signs out, so the next account starts under a new salt. Each
    /// part is preceded by its length, so no two different triples share one input to the digest. The digest
    /// cannot be read back into the PIN it was made from.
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

    /// Whether a stored opt-in must be removed: it is not the marker of the profile's current PIN under this
    /// install's salt. Such a marker reads off already, but kept it would read on again once the same PIN is set
    /// after being removed or changed, against the rule that removing or changing the PIN ends the choice.
    static func pinOptInIsStale(storedMarker: String, profileID: String, pin: String?, salt: String?) -> Bool {
        !pinOptInIsOn(storedMarker: storedMarker, profileID: profileID, pin: pin, salt: salt)
    }

    // MARK: Empty publications

    /// Why a publication carries no titles. A closed vocabulary, safe to print in a log line.
    enum EmptyReason: String, Sendable { case gateClosed, staleIntent, historyUnavailable, nothingToShow, authBoundary, explicitClear }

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

    /// Whether the pictures of a wiped signer folder may wait in the app's own storage instead of being made again.
    /// Only while the selection is momentarily not current. Every other reason empties that storage as well.
    static func sheltersWideArt(onEmpty reason: EmptyReason, group: TopShelfSnapshot.AppGroupSource) -> Bool {
        group == .signer && reason == .staleIntent
    }

    /// Whose titles the stored pictures were published for. `account` names one stay of one account on the device,
    /// because the owner profile has the same id on every account. The whole gate input is part of it, so a PIN, a
    /// Kids choice or a hidden part that changed meanwhile makes a different holder.
    struct WideHolder: Equatable, Sendable {
        let profileID, account: String
        let gate: GateInput
    }

    /// Whether pictures kept for `kept` may be shown for `current`: the same holder, under an open gate.
    static func returnsWideArt(keptFor kept: WideHolder?, to current: WideHolder) -> Bool {
        kept == current && !gate(current.gate).isClosed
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

    /// The recommended titles and source of one publication. Reapply every filter to
    /// retained candidates before selecting the daily spotlight or classic rows.
    ///
    /// - Scope `none`: nothing, from either list.
    /// - Scope `all`: prefer the built-in catalog for daily spotlights and For You
    ///   for classic shelves. Try the other source only if no eligible titles remain. A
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
                       currentYear: Int, spotlightDay: Int? = nil)
        -> (source: RecommendationSource?, items: [RecommendationCandidate]) {
        switch scope {
        case .none:
            return (nil, [])
        case .common:
            guard catalogsAllowed else { return (nil, []) }
            let titles = commonList(from: catalogs, currentYear: currentYear)
            if titles.isEmpty { return (nil, []) }
            return (.catalogs, dailySelection(titles, day: spotlightDay))
        case .all:
            let inProgress = Set(continueWatching.map { (row: TopShelfSnapshot.Item) -> TitleKey in
                TitleKey(type: row.type, id: row.id)
            })
            func passing(_ candidates: [RecommendationCandidate]) -> [RecommendationCandidate] {
                let eligible = firstUnique(candidates.filter { (candidate: RecommendationCandidate) -> Bool in
                    isListable(candidate, currentYear: currentYear)
                        && isSecureAddress(candidate.poster)
                        && !inProgress.contains(TitleKey(type: candidate.type, id: candidate.id))
                        && !watchedIDs.contains(candidate.id)
                })
                return dailySelection(eligible, day: spotlightDay)
            }
            if spotlightDay != nil && catalogsAllowed {
                let titles = passing(catalogs)
                if !titles.isEmpty { return (.catalogs, titles) }
            }
            if forYouAllowed {
                let titles = passing(forYou)
                if !titles.isEmpty { return (.forYou, titles) }
            }
            if spotlightDay == nil && catalogsAllowed {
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
        return Array(unique.prefix(100))
    }

    /// Keep row order for classic shelves. Rotate only the eligible pool, after all
    /// per-scope privacy, feedback and release checks, with reserves for failed art.
    private static func dailySelection(_ eligible: [RecommendationCandidate], day: Int?) -> [RecommendationCandidate] {
        guard let day else { return Array(eligible.prefix(TopShelfSnapshot.maxRecommended)) }
        func rotate(_ type: String) -> [RecommendationCandidate] {
            let titles = eligible.filter { $0.type == type }
            guard !titles.isEmpty else { return [] }
            let step = titles.count.isMultiple(of: 7) ? 1 : 7
            let offset = (max(0, day) % titles.count) * step % titles.count
            return Array(titles.dropFirst(offset) + titles.prefix(offset))
        }
        let mixed = interleave(films: rotate("movie"), series: rotate("series"))
        return Array(mixed.prefix(TopShelfSnapshot.maxSpotlightPool))
    }

    // MARK: Wide art

    /// One slot of a spotlight as the wide-art pass sees it: the title, the part of the publication it
    /// belongs to, and the addresses its 16:9 image may be asked from, in the order they are tried.
    ///
    /// It carries nothing that changes while a title is being watched, so a publication that only moves a
    /// progress value names the same slots and starts no new pass.
    struct WideSlot: Equatable, Sendable {
        let id, type: String
        let kind: TopShelfSnapshot.SpotlightKind
        let candidates: [String]
        var title: String? = nil
    }

    /// The most addresses one slot is ever asked from.
    static let maxWideCandidates = 2

    /// The addresses one slot's wide image may be asked from: https only, at most `maxWideCandidates`, each
    /// listed once, and never the title's poster, which is a portrait image.
    ///
    /// `source` is nil for a Continue Watching slot and otherwise says where a recommended title came from.
    /// `derived` is the address built from the title's id, `routeHint` the one that arrived with the title on
    /// the For You route, and `supplied` the one that the title's own record or the viewer's focus holds.
    ///
    /// - A Continue Watching slot: `derived`, then `supplied`. The scope decides which recommended titles a
    ///   publication may carry and changes nothing about a slot of the viewer's own row.
    /// - A recommended slot from the built-in catalog, scope `all`: `derived`, then `supplied`.
    /// - A recommended slot from For You, scope `all`: `routeHint`, then `supplied`. `derived` is never
    ///   listed, so the host that serves id-derived art is not told about a title that was chosen from the
    ///   viewer's interests.
    /// - A recommended slot, scope `common`: `derived` and nothing else. What a viewer's own focus has left
    ///   behind differs from one viewer to the next, and nothing about the common list may. A For You title
    ///   has no place in that scope and is given no address.
    /// - A recommended slot, scope `none`: nothing. That scope has no recommended part.
    static func wideCandidates(source: RecommendationSource?, scope: RecommendationScope, derived: String?,
                               routeHint: String?, supplied: String?, poster: String?) -> [String] {
        let offered: [String?]
        if let source {
            switch (scope, source) {
            case (.none, _), (.common, .forYou): offered = []
            case (.common, .catalogs): offered = [derived]
            case (.all, .catalogs): offered = [derived, supplied]
            case (.all, .forYou): offered = [routeHint, supplied]
            }
        } else {
            offered = [derived, supplied]
        }
        var listed: [String] = []
        for case let address? in offered where isSecureAddress(address) && address != poster && !listed.contains(address) {
            listed.append(address)
        }
        return Array(listed.prefix(maxWideCandidates))
    }

    /// How the fetch of one address ended. A closed vocabulary.
    ///
    /// - `accepted`: the image was stored.
    /// - `refusedStatus`, `refusedType`, `refusedShape`, `refusedSize`: a response arrived and was refused,
    ///   for its status, for not being an image, for its pixel size or proportions, or for its byte count.
    /// - `transportError`, `cancelled`, `budgetEnded`, `notReached`: nothing was learned about the image.
    ///   The request failed or timed out, the pass was cancelled, the pass ran out of time during this
    ///   fetch, or the pass ended before this address was tried.
    enum WideFetchEnd: Equatable, Sendable {
        case accepted, refusedStatus, refusedType, refusedShape, refusedSize
        case transportError, cancelled, budgetEnded, notReached
    }

    /// How one slot ended: its image is in place, every address it could ask was refused, or nothing is
    /// known yet. A closed vocabulary, safe to count in a log line.
    enum WideOutcome: String, Sendable { case stored, rejected, undecided }

    /// Whether an address is remembered as failed, so that it is not asked again for a while.
    ///
    /// Only a refusal is, because the same address would be refused again. A fetch that died while the
    /// device was offline or the app was being suspended says nothing about the image, so it is never held
    /// against the address.
    static func entersFailedList(_ end: WideFetchEnd) -> Bool {
        switch end {
        case .refusedStatus, .refusedType, .refusedShape, .refusedSize: return true
        case .accepted, .transportError, .cancelled, .budgetEnded, .notReached: return false
        }
    }

    /// The outcome of one slot, from how each address that was tried for it ended.
    ///
    /// Stored when any address was accepted. Rejected when every address that was tried was refused, and
    /// also when there was no address to try: asking again would change nothing. Undecided otherwise, so a
    /// slot whose fetch was cut short is tried again and a shelf does not stay rows because of one bad moment.
    static func wideOutcome(_ ends: [WideFetchEnd]) -> WideOutcome {
        if ends.contains(.accepted) { return .stored }
        return ends.allSatisfy({ (end: WideFetchEnd) -> Bool in entersFailedList(end) }) ? .rejected : .undecided
    }

    /// The most bytes one downloaded wide image may have, before it is encoded again for storing.
    static let maxWideSourceBytes = 8 * 1024 * 1024

    /// The narrowest image that is accepted as wide art, in pixels.
    static let minWidePixelWidth = 1280

    /// The proportions accepted as wide art: a width between 1.6 and 1.9 times the height. That admits 16:9
    /// and its near neighbours and refuses a poster, a square and an ultrawide strip.
    private static let wideAspectRange: ClosedRange<Double> = 1.6...1.9

    /// How a fetch whose response was read ends: `accepted`, or the refusal of the first rule the response
    /// breaks, in the order status, type, size, shape.
    ///
    /// The status must be 2xx. The type must be an image type and the body must have bytes. The body may
    /// have at most `maxWideSourceBytes`. The pixel size, with any rotation already applied, must be at least
    /// `minWidePixelWidth` wide with a width between 1.6 and 1.9 times the height, so a portrait image that
    /// was merely stored sideways does not pass.
    static func wideFetchEnd(statusCode: Int, mimeType: String?, byteCount: Int, pixelWidth: Int,
                             pixelHeight: Int) -> WideFetchEnd {
        guard (200..<300).contains(statusCode) else { return .refusedStatus }
        guard byteCount > 0, mimeType?.lowercased().hasPrefix("image/") == true else { return .refusedType }
        guard byteCount <= maxWideSourceBytes else { return .refusedSize }
        guard pixelWidth >= minWidePixelWidth, pixelHeight > 0,
              wideAspectRange.contains(Double(pixelWidth) / Double(pixelHeight)) else { return .refusedShape }
        return .accepted
    }

    /// Whether a downloaded image may be stored as wide art: exactly when `wideFetchEnd` ends `accepted`.
    static func acceptsWideArtwork(statusCode: Int, mimeType: String?, byteCount: Int, pixelWidth: Int,
                                   pixelHeight: Int) -> Bool {
        wideFetchEnd(statusCode: statusCode, mimeType: mimeType, byteCount: byteCount, pixelWidth: pixelWidth,
                     pixelHeight: pixelHeight) == .accepted
    }

    /// How long an undecided slot waits, after a pass ends, before another pass is started for it.
    static let widePassRetryCooldown: TimeInterval = 60

    /// Whether the wide-art pass has to be started for the slots of the publication just composed.
    ///
    /// `previous` is the slot list the last pass was started for, whether it is still running or has ended,
    /// and `outcomes` says how that pass left each of those slots, in the same order. A slot it has no
    /// outcome for counts as undecided. `storedFilesPresent` is false when an image that pass stored is no
    /// longer on disk, which happens when the system empties the cache folder.
    ///
    /// - No slots: never, there is nothing to fetch.
    /// - Slots that differ from the last pass's in a title, the order or an address: always, a running pass
    ///   included, because that pass is fetching for another list.
    /// - The same slots while their pass is running: never.
    /// - The same slots after their pass: when a stored image is missing; or when a slot is undecided and
    ///   the cooldown has passed, no pass has ended yet, or `ignoreCooldown` is set, as it is when the app
    ///   becomes active. A wait that reads negative means the clock was set back and counts as passed.
    ///
    /// So with every slot stored or rejected and every image in place nothing is started: a publication that
    /// only moves progress, or publishes the same titles again, costs no request.
    static func requiresWidePassRestart(previous: [WideSlot]?, current: [WideSlot], outcomes: [WideOutcome],
                                        storedFilesPresent: Bool, passRunning: Bool,
                                        secondsSinceLastPassEnded: TimeInterval?, ignoreCooldown: Bool) -> Bool {
        guard !current.isEmpty else { return false }
        guard let previous, previous == current else { return true }
        if passRunning { return false }
        if !storedFilesPresent { return true }
        let anyUndecided = current.indices.contains { (index: Int) -> Bool in
            index >= outcomes.count || outcomes[index] == .undecided
        }
        guard anyUndecided else { return false }
        if ignoreCooldown { return true }
        guard let waited = secondsSinceLastPassEnded else { return true }
        return !(0..<widePassRetryCooldown).contains(waited)
    }

    /// What a wide-art pass waits for. A closed vocabulary, safe to print in a log line.
    enum WidePassWait: String, Sendable { case player, preview, merge }

    /// Why the pass may not run now, or nil when it may.
    ///
    /// A full player and a moving preview each hold hundreds of megabytes, and an account merge ends with a new
    /// selection. A player or preview that is still mounted while the app is in the background shows nothing, so it
    /// does not count there: a viewer who leaves from the player after hours of episodes gets the pictures then.
    static func widePassWait(playerOpen: Bool, previewMoving: Bool, inBackground: Bool,
                             mergePending: Bool) -> WidePassWait? {
        if playerOpen && !inBackground { return .player }
        if previewMoving && !inBackground { return .preview }
        return mergePending ? .merge : nil
    }

    // MARK: Layout

    /// Why a publication has the layout it has. A closed vocabulary, safe to print in a log line, so that a
    /// shelf which is rows by design can be told from a defect.
    ///
    /// - `spotlight`: the publication is a spotlight.
    /// - `viewerChoice`: the viewer chose rows.
    /// - `remoteOff`: the remote switch for the spotlight is off.
    /// - `serviceSource`: the Continue Watching rows come from a service, and those rows get no wide art.
    /// - `noWideForContinue`: none of the in-progress slots has a stored wide image.
    /// - `belowMinimum`: fewer slots have a stored wide image than a spotlight is shown with.
    /// - `widePending`: the stored images do not make a spotlight yet, and a slot is still undecided.
    /// - `empty`: there is nothing to show.
    enum LayoutReason: String, Sendable {
        case spotlight, viewerChoice, remoteOff, serviceSource, noWideForContinue, belowMinimum, widePending, empty
    }

    /// The layout a publication asks for, and why.
    ///
    /// A spotlight is asked for only when the extension would show one for the same two parts. That is not a
    /// second copy of the extension's rule: the answer is `TopShelfSnapshot.presentation(for:)` itself, asked
    /// about this content under the spotlight layout. So the app never asks for a spotlight the extension
    /// would turn into rows, and never settles for rows when the stored images already make a spotlight. For
    /// that to hold, a `wide` value in `content` has to name an image that is on disk now. The layout that
    /// `content` itself carries is not looked at.
    ///
    /// Rows are forced, and the reason is the first of these that applies: there is nothing to show, the
    /// viewer chose rows, the remote switch is off, there are Continue Watching rows and they come from a
    /// service. `anySlotUndecided` never changes the layout. It only words the reason of a shelf that is
    /// rows for want of wide images: `widePending` while a slot may still get one, otherwise what is missing.
    static func layout(requested: TopShelfSnapshot.Layout, remoteSpotlightOn: Bool, continueWatchingIsLocal: Bool,
                       content: TopShelfSnapshot.Content, anySlotUndecided: Bool)
        -> (layout: TopShelfSnapshot.Layout, reason: LayoutReason) {
        guard !content.items.isEmpty || !content.recommended.isEmpty else { return (.rows, .empty) }
        guard requested == .spotlight else { return (.rows, .viewerChoice) }
        guard remoteSpotlightOn else { return (.rows, .remoteOff) }
        guard continueWatchingIsLocal || content.items.isEmpty else { return (.rows, .serviceSource) }
        let asked = TopShelfSnapshot.ReadResult(status: .ready, items: content.items, recommended: content.recommended,
                                                layout: .spotlight, labels: content.labels)
        if case .spotlight = TopShelfSnapshot.presentation(for: asked) { return (.spotlight, .spotlight) }
        if anySlotUndecided { return (.rows, .widePending) }
        let slots = TopShelfSnapshot.spotlightOrder(continueWatching: content.items, recommended: content.recommended)
        let inProgressSlotLacksWide = slots.contains { (entry: TopShelfSnapshot.SpotlightEntry) -> Bool in
            entry.kind == .continueWatching && entry.item.wide == nil
        }
        return (.rows, inProgressSlotLacksWide ? .noWideForContinue : .belowMinimum)
    }

    /// The content of one publication, and the reason for its layout.
    ///
    /// Each part is cut to the most titles a publication carries and is otherwise written exactly as it was
    /// given. Nothing is filtered or reordered here, so the recommended part does not depend on the progress
    /// or the poster of an in-progress title. The layout and the reason are those of `layout` for the titles
    /// that are written. With no title in either part the content is that of a cleared shelf, without section
    /// titles, so composing nothing over a cleared shelf changes nothing.
    static func compose(continueWatching: [TopShelfSnapshot.Item], recommended: [TopShelfSnapshot.Item],
                        labels: TopShelfSnapshot.Labels, requested: TopShelfSnapshot.Layout, remoteSpotlightOn: Bool,
                        continueWatchingIsLocal: Bool, anySlotUndecided: Bool)
        -> (content: TopShelfSnapshot.Content, reason: LayoutReason) {
        let items = Array(continueWatching.prefix(TopShelfSnapshot.maxItems))
        let titles = Array(recommended.prefix(TopShelfSnapshot.recommendationLimit(for: requested)))
        let written: TopShelfSnapshot.Labels? = items.isEmpty && titles.isEmpty ? nil : labels
        let parts = TopShelfSnapshot.Content(items: items, recommended: titles, layout: .rows, labels: written)
        let decided = layout(requested: requested, remoteSpotlightOn: remoteSpotlightOn,
                             continueWatchingIsLocal: continueWatchingIsLocal, content: parts,
                             anySlotUndecided: anySlotUndecided)
        let published = Array(titles.prefix(TopShelfSnapshot.recommendationLimit(for: decided.layout)))
        return (TopShelfSnapshot.Content(items: items, recommended: published, layout: decided.layout, labels: written),
                decided.reason)
    }

    // MARK: Retained recommendations

    /// The raw candidates one profile's two sources last gave, kept so that a publication made before the
    /// sources have answered again still has titles to select from.
    ///
    /// It holds what the sources said, never what was selected from it: every use goes through `select`
    /// again, under the scope, the settings and the watch history of that moment.
    struct RetainedRecommendations: Codable, Equatable, Sendable {
        let profileID: String
        let savedAt: Date
        let forYou: [RecommendationCandidate]
        let catalogs: [RecommendationCandidate]
    }

    /// What one source has said since the app was opened: nothing yet, or its list, which may be empty.
    enum Freshness: Sendable { case pending, answered([RecommendationCandidate]) }

    /// The most candidates of one list that are kept.
    static let maxRetainedCandidates = 24

    /// How long after it was saved a retained copy may still be used.
    static let retentionLifetime: TimeInterval = 7 * 24 * 60 * 60

    /// How much newer an unchanged copy has to be before it is saved again.
    static let retentionRefreshInterval: TimeInterval = 24 * 60 * 60

    /// An offer as `resolve` may be handed it: the offer itself when it was made for the active profile, and
    /// `pending` when it was made for another profile, for none, or while no profile is active.
    ///
    /// An offer can outlive a profile switch. Counted as an answer it would be shown to the wrong viewer, and
    /// `resolve` would save it under the active profile's name. Counted as pending it is neither used nor
    /// saved, and it clears nothing the active profile has retained.
    static func currentOffer(_ offer: Freshness, madeFor offerProfileID: String?, activeProfileID: String) -> Freshness {
        guard let offerProfileID, !activeProfileID.isEmpty, offerProfileID == activeProfileID else { return .pending }
        return offer
    }

    /// The two raw lists one publication selects from, and the copy to keep for a later one.
    ///
    /// It only chooses lists. A source that has answered uses its answer, whole and unfiltered. A source that
    /// is still pending uses the retained list of the same name, when the copy is for this profile and was
    /// saved at most `retentionLifetime` before `now`, and otherwise nothing. A copy dated after `now` is not
    /// used, because its age cannot be known. It takes no scope and no setting and decides nothing about
    /// what may be shown: its two lists are the `forYou` and `catalogs` arguments of `select`, every time.
    ///
    /// `save` is the copy to store, or nil when there is nothing to store:
    /// - Nil when neither source has answered, and when there is no profile to keep it under.
    /// - Otherwise the two lists as they now stand, each cut to `maxRetainedCandidates`. A source that
    ///   answered with nothing leaves an empty list, which is how a list is cleared.
    /// - It is dated `now`, unless it carries a retained list for a pending source, in which case it keeps the
    ///   retained copy's date. So a list is never used more than `retentionLifetime` after its own source
    ///   gave it, however often the other source answers.
    /// - Nil again when both lists equal the usable retained copy's and the date would move by less than
    ///   `retentionRefreshInterval`, so publishing the same titles over and over writes nothing.
    static func resolve(forYou: Freshness, catalogs: Freshness, retained: RetainedRecommendations?, profileID: String,
                        now: Date)
        -> (forYou: [RecommendationCandidate], catalogs: [RecommendationCandidate], save: RetainedRecommendations?) {
        let kept = usableCopy(retained, profileID: profileID, now: now)
        let first = list(forYou, retained: kept?.forYou ?? [])
        let second = list(catalogs, retained: kept?.catalogs ?? [])
        guard first.isAnswer || second.isAnswer, !profileID.isEmpty else { return (first.used, second.used, nil) }

        let carriesRetainedList = (!first.isAnswer && !first.used.isEmpty) || (!second.isAnswer && !second.used.isEmpty)
        let savedAt: Date
        if let kept, carriesRetainedList { savedAt = kept.savedAt } else { savedAt = now }
        let next = RetainedRecommendations(profileID: profileID, savedAt: savedAt,
                                           forYou: Array(first.used.prefix(maxRetainedCandidates)),
                                           catalogs: Array(second.used.prefix(maxRetainedCandidates)))
        if let kept, next.forYou == kept.forYou, next.catalogs == kept.catalogs,
           next.savedAt.timeIntervalSince(kept.savedAt) < retentionRefreshInterval {
            return (first.used, second.used, nil)
        }
        return (first.used, second.used, next)
    }

    /// The retained copy when it may be used for this profile at this moment, with each list cut to the most
    /// candidates a copy keeps, so a file that holds more is never read past that.
    private static func usableCopy(_ retained: RetainedRecommendations?, profileID: String,
                                   now: Date) -> RetainedRecommendations? {
        guard let retained, !profileID.isEmpty, retained.profileID == profileID,
              (0...retentionLifetime).contains(now.timeIntervalSince(retained.savedAt)) else { return nil }
        return RetainedRecommendations(profileID: retained.profileID, savedAt: retained.savedAt,
                                       forYou: Array(retained.forYou.prefix(maxRetainedCandidates)),
                                       catalogs: Array(retained.catalogs.prefix(maxRetainedCandidates)))
    }

    /// The list one source contributes: its answer, or the retained list of the same name while it is pending.
    private static func list(_ freshness: Freshness,
                             retained: [RecommendationCandidate]) -> (used: [RecommendationCandidate], isAnswer: Bool) {
        switch freshness {
        case let .answered(answer): return (answer, true)
        case .pending: return (retained, false)
        }
    }

    // MARK: Links

    /// What a link from the shelf asked for, named after the link's host.
    enum LinkAction: String, Sendable { case open, trailer }

    /// What the app does with a parked link at the moment its title page would be presented: present the page,
    /// with its trailer run once for `.trailer`; keep the link parked and decide again later; or forget it.
    enum LinkDecision: Equatable, Sendable { case present(LinkAction), hold, drop }

    /// The decision for a parked link, taken once the profile is settled.
    ///
    /// Any app on the device can call the scheme, so a trailer is run only for a title this app itself last
    /// published as recommended, and only while trailers are switched on; otherwise the link opens the title page.
    /// A Kids profile never gets a title page from a link unless the title is in its own Continue Watching, and then
    /// only the page: a recommended title published for another profile must not open by switching to Kids. Until
    /// that profile's selection has loaded the link waits. An ordinary profile never waits.
    static func linkDecision(requested: LinkAction, isKids: Bool, selectionLoaded: Bool, isInContinueWatching: Bool,
                             isPublishedRecommendation: Bool, trailersEnabled: Bool) -> LinkDecision {
        if isKids {
            guard selectionLoaded else { return .hold }
            return isInContinueWatching ? .present(.open) : .drop
        }
        guard requested == .trailer, isPublishedRecommendation, trailersEnabled else { return .present(.open) }
        return .present(.trailer)
    }
}
