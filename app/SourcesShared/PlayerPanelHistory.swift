/// Navigation belongs to a single playback and permission context. Never retain row closures,
/// source lists or a player here. A return renders the parent's current choices.
struct PlayerPanelOwner<Viewer: Equatable, Load: Equatable>: Equatable {
    let viewer: Viewer
    let session: String
    let source: Int
    let episode: Int
    let load: Load?
    let failed: Bool
    let revision: UInt64
    let canEdit: Bool
}

struct PlayerPanelHistory<Page: Equatable, Owner: Equatable> {
    struct Entry {
        let page: Page
        let row: String
    }

    enum Dialog { case problem, watchParty, streamQR, ear, skip }
    private var suspended: (dialog: Dialog, entry: Entry)?
    private var ancestors: [Entry] = []
    private var visible: Page?
    private var owner: Owner?

    mutating func reset() {
        self = Self()
    }

    mutating func invalidate(unless current: Owner?) {
        if current == nil || current != owner { reset() }
    }

    /// A source picker reserves its own generation before resolving the choice. It still
    /// shows the original media until a replacement is accepted or the request is cancelled.
    mutating func claimSelection(from prior: Owner?, to current: Owner?) {
        guard let prior, owner == prior, let current else { reset(); return }
        owner = current
    }

    /// Only an activated row drills in. Toolbar and controller shortcuts replace the panel.
    /// Returning after a choice (e.g. Remove from queue) consumes the same parent as Back.
    mutating func show(_ page: Page, from current: Page?, invoking row: String?, owner: Owner?) {
        suspended = nil
        defer {
            visible = page
            self.owner = owner
        }
        guard let owner, self.owner == owner, let current, visible == current else {
            ancestors.removeAll()
            return
        }
        if ancestors.last?.page == page {
            ancestors.removeLast()
        } else if let row, current != page {
            ancestors.append(Entry(page: current, row: row))
        } else if row == nil {
            ancestors.removeAll()
        }
    }

    /// Native dialogs own their own focus. Only an explicit Back may resume an interrupted panel.
    mutating func suspend(_ dialog: Dialog, from page: Page, invoking row: String, owner: Owner?) {
        guard let owner, self.owner == owner, visible == page else { reset(); return }
        suspended = (dialog, Entry(page: page, row: row))
    }

    func canResume(_ dialog: Dialog, owner: Owner?) -> Bool {
        owner != nil && self.owner == owner && suspended?.dialog == dialog
    }

    mutating func resume(_ dialog: Dialog, owner: Owner?) -> Entry? {
        guard canResume(dialog, owner: owner) else { return nil }
        defer { suspended = nil }
        return suspended?.entry
    }

    func parent(of page: Page, owner: Owner?) -> Entry? {
        guard let owner, self.owner == owner, visible == page else { return nil }
        return ancestors.last
    }
}
