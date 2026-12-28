import Foundation

/// A recording and a multiview session must not spend the same stream allowance.
/// A delayed dismissal can release only its own presentation.
@MainActor
final class LiveViewerLease {
    static let shared = LiveViewerLease()
    private var owner: UUID?

    private init() {}

    func claim(_ id: UUID) -> Bool {
        guard owner == nil || owner == id else { return false }
        owner = id
        return true
    }

    func release(_ id: UUID) {
        if owner == id { owner = nil }
    }
}
