import Foundation

/// Synthetic sessions only. No browser, account or relay interaction.
@main
private enum AddonPairingPageTests {
    @MainActor static func main() {
        typealias Client = AddonPairingClient
        let viewer = AddonPairingReducer.Viewer(profileID: UUID(), profileGeneration: UUID(),
            accountGeneration: UUID(), installation: UUID(), credentialGeneration: 1,
            publicationEpoch: 1, permissionEpoch: UUID())
        let presentation = Client.begin(for: viewer)
        defer { Client.retireViewer() }
        let token = String(repeating: "A", count: 24)
        let page = "https://add.vortx.tv/p#" + token
        func session(_ url: String) -> Client.Session {
            .init(token: token, pageUrl: url, expiresAtMs: 60_000, generation: 1, authoritySession: "relay-issued")
        }
        let active = session(page)
        var state = AddonPairingReducer.State()
        var tests = 0
        func check(_ condition: Bool) { precondition(condition); tests += 1 }
        func target(_ offered: Client.Session, at time: TimeInterval = 1, live: Client.Session? = nil) -> URL? {
            Client.pageForOpening(offered, current: live ?? offered, presentation: presentation,
                                  viewer: viewer, state: state, now: Date(timeIntervalSince1970: time))
        }
        Client.persist(active, for: presentation)
        check(target(active)?.absoluteString == page)
        check(target(active, at: 60) == nil)
        check(target(active, live: session(page + "B")) == nil)
        for rejected in [page + "B", "http://add.vortx.tv/p#" + token, "https://example.invalid/p#" + token,
                         "https://add.vortx.tv/p?a#" + token, "https://add.vortx.tv/p#%41" + token.dropFirst()] {
            let invalid = session(rejected)
            Client.persist(invalid, for: presentation)
            check(target(invalid) == nil)
        }
        Client.persist(active, for: presentation)
        state.closedSessions.insert(token)
        check(target(active) == nil)
        state.closedSessions.remove(token)
        state.releasedSessions.insert(token)
        check(target(active) == nil)
        state = .init()
        check(Client.pageForOpening(active, current: active, presentation: presentation,
                                    viewer: nil, state: state, now: Date(timeIntervalSince1970: 1)) == nil)
        Client.clearPersistedSession(for: presentation, token: token)
        check(target(active) == nil)
        Client.persist(active, for: presentation)
        _ = Client.begin(for: viewer)
        check(target(active) == nil)
        print("AddonPairingPageTests \(tests) passed")
    }
}
