import Foundation

/// A bounded queue of catalog identities. Resolved URLs, headers and leases never enter this model or its
/// durable snapshot. A cold restore always returns every entry to pending state; no ticket is reusable.
struct PlaybackTitleQueuePolicy {
    static let capacity = 100

    struct Candidate: Equatable, Sendable {
        let contentID: String
        let type: String
        let title: String
        let videoIDHint: String?
        let episodeLabel: String?

        init?(contentID: String, type: String, title: String,
              videoIDHint: String? = nil, episodeLabel: String? = nil) {
            guard Self.validID(contentID), ["movie", "series"].contains(type),
                  Self.valid(title, limit: 512),
                  videoIDHint.map(Self.validID) ?? true,
                  episodeLabel.map({ Self.valid($0, limit: 512) }) ?? true,
                  episodeLabel == nil || type == "series",
                  type == "series" || videoIDHint == nil || videoIDHint == contentID else { return nil }
            self.contentID = contentID
            self.type = type
            self.title = title
            self.videoIDHint = videoIDHint
            self.episodeLabel = episodeLabel
        }

        // Some older playlists store coordinates alone. Keep them removable,
        // but never treat a missing episode ID as an instruction to play the series.
        var hasPlaybackIdentity: Bool { episodeLabel == nil || videoIDHint != nil }

        private static func validID(_ id: String) -> Bool {
            valid(id, limit: 1_024) && !id.contains(where: \.isWhitespace)
                && !id.contains(where: { "/?#@%=".contains($0) }) && !id.contains("..")
        }

        // Catalog values may come from an add-on or a saved document. A credential or
        // locator in a display field is as private as one in the identity itself.
        private static let unsafeText = try! NSRegularExpression(
            pattern: #"(?i)//|www\.|%[0-9a-f]{2}|\b(?:magnet|data|file|javascript):|(?:auth(?:orization)?|token|api[_-]?key|password|passphrase|secret|cookie|session|credentials?)\s*[:=]|\bbearer\s+"#
        )

        static func valid(_ value: String, limit: Int) -> Bool {
            guard value.utf8.count <= limit, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
            return unsafeText.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil
        }
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let id: UUID
        let candidate: Candidate
    }

    struct Ticket: Equatable, Sendable {
        let id: UUID
        let entryID: UUID
        let revision: UUID
    }

    struct Active: Equatable, Sendable {
        let ticket: Ticket
        let entry: Entry
    }

    enum Placement { case next, last }

    private(set) var upcoming: [Entry] = []
    private(set) var active: Active?
    private(set) var revision = UUID()
    var count: Int { upcoming.count + (active == nil ? 0 : 1) }
    var durableEntries: [Entry] {
        active.map { [$0.entry] + upcoming } ?? upcoming
    }

    /// Install a fully validated cold snapshot only into pristine state. A previously active entry is encoded
    /// at the head by durableEntries, but is intentionally pending after relaunch so the ordinary detail/source
    /// path must mint fresh route authority and observe a real first frame again.
    @discardableResult
    mutating func restorePending(_ entries: [Entry]) -> Bool {
        guard active == nil, upcoming.isEmpty,
              entries.count <= Self.capacity,
              Set(entries.map(\.id)).count == entries.count else { return false }
        upcoming = entries
        revision = UUID()
        return true
    }

    @discardableResult
    mutating func enqueue(_ candidate: Candidate, placement: Placement, id: UUID = UUID()) -> Bool {
        guard candidate.hasPlaybackIdentity, count < Self.capacity, active?.entry.id != id,
              !upcoming.contains(where: { $0.id == id }) else { return false }
        let entry = Entry(id: id, candidate: candidate)
        switch placement {
        case .next: upcoming.insert(entry, at: 0)
        case .last: upcoming.append(entry)
        }
        revision = UUID()
        return true
    }

    /// Atomically append one already-validated catalog batch. IDs are minted locally so a cloud playlist's
    /// durable item identity can never become queue route/ticket authority. Every candidate and fresh ID is
    /// staged before live order or revision changes; capacity or identity failure therefore changes nothing.
    @discardableResult
    mutating func appendCandidates(
        _ candidates: [Candidate],
        placement: Placement = .last,
        makeID: () -> UUID = { UUID() }
    ) -> Bool {
        guard !candidates.isEmpty, candidates.count <= Self.capacity - count,
              candidates.allSatisfy(\.hasPlaybackIdentity) else { return false }
        var knownIDs = Set(durableEntries.map(\.id))
        var appended: [Entry] = []
        appended.reserveCapacity(candidates.count)
        for candidate in candidates {
            let id = makeID()
            guard knownIDs.insert(id).inserted else { return false }
            appended.append(.init(id: id, candidate: candidate))
        }
        switch placement {
        case .last: upcoming.append(contentsOf: appended)
        case .next: upcoming.insert(contentsOf: appended, at: 0)
        }
        revision = UUID()
        return true
    }

    @discardableResult
    mutating func remove(_ id: UUID) -> Bool {
        guard let index = upcoming.firstIndex(where: { $0.id == id }) else { return false }
        upcoming.remove(at: index)
        revision = UUID()
        return true
    }

    @discardableResult
    mutating func move(_ id: UUID, by delta: Int) -> Bool {
        guard delta == -1 || delta == 1,
              let index = upcoming.firstIndex(where: { $0.id == id }) else { return false }
        let destination = index + delta
        guard upcoming.indices.contains(destination) else { return false }
        upcoming.swapAt(index, destination)
        revision = UUID()
        return true
    }

    @discardableResult
    mutating func makeNext(_ id: UUID) -> Bool {
        guard let index = upcoming.firstIndex(where: { $0.id == id }), index > 0 else { return false }
        let entry = upcoming.remove(at: index)
        upcoming.insert(entry, at: 0)
        revision = UUID()
        return true
    }

    func nextTicket(id: UUID = UUID()) -> Ticket? {
        guard active == nil, let first = upcoming.first, first.candidate.hasPlaybackIdentity else { return nil }
        return Ticket(id: id, entryID: first.id, revision: revision)
    }

    func accepts(_ ticket: Ticket) -> Bool {
        active == nil && ticket.revision == revision && upcoming.first?.id == ticket.entryID
    }

    /// Call only after the ordinary player has accepted the actual first frame and asset identity.
    /// Source-resolution failures and presenter refusal therefore leave the head available to retry.
    @discardableResult
    mutating func acceptStarted(_ ticket: Ticket) -> Bool {
        guard accepts(ticket) else { return false }
        active = Active(ticket: ticket, entry: upcoming.removeFirst())
        revision = UUID()
        return true
    }

    /// This is not an EOF detector. Its caller must provide the existing player's proven completion.
    @discardableResult
    mutating func finish(_ ticketID: UUID) -> Bool {
        guard active?.ticket.id == ticketID else { return false }
        active = nil
        revision = UUID()
        return true
    }

    /// A failed/closed active item remains explicit work. Retry never changes its stable entry ID.
    @discardableResult
    mutating func retryActive() -> Bool {
        guard let active else { return false }
        upcoming.insert(active.entry, at: 0)
        self.active = nil
        revision = UUID()
        return true
    }

    mutating func clearUpcoming() {
        guard !upcoming.isEmpty else { return }
        upcoming.removeAll()
        revision = UUID()
    }
}
