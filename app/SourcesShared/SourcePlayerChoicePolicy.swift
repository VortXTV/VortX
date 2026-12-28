import Foundation

/// Ordinary header-free HTTP(S) handoffs retain LAN/NAS/Tailscale add-on compatibility. Only resolved
/// torrents need the explicitly selected server's media origin/path. Cast preflight applies its own
/// stricter receiver policy; eligibility for an installed external player does not authorize Cast.
enum SourcePlayerChoicePolicy {
    static func canHandOffExternally(
        url: URL?,
        isTorrent: Bool,
        isUsenet: Bool,
        requestHeaders: [String: String]?,
        selectedServerURL: URL? = nil
    ) -> Bool {
        guard !isUsenet, requestHeaders?.isEmpty ?? true, let url else { return false }
        return isTorrent
            ? ReceiverURLPolicy.permitsTorrent(url, selectedServer: selectedServerURL)
            : ReceiverURLPolicy.permitsExternalHandoff(url)
    }

    struct HandoffRoute: Equatable, Sendable {
        let generation: Int
        var episodeGeneration: Int? = nil
    }

    /// Each mounted source list owns one pending tap. A source may still be in the
    /// model after dismissal or after another player takes over the same row.
    @MainActor
    final class Handoff {
        typealias Check = @MainActor @Sendable () -> Bool
        private var visible = false
        private var generation = 0

        func appear() { visible = true }
        func disappear() {
            visible = false
            retire()
        }
        func retire() { generation &+= 1 }

        func activate(_ eligible: @escaping Check, route: @escaping Check = { true }) -> Check? {
            guard visible, route(), eligible() else { return nil }
            retire()
            let tap = generation
            return { [weak self] in
                self?.generation == tap && route() && eligible()
            }
        }
    }

    /// Bind an already eligible menu choice before the tap. Infuse may suspend while preparing
    /// its return link. A reselected server at the same address is a new choice.
    @MainActor
    static func captureHandoff(
        url: URL, isTorrent: Bool,
        selectedServer: @escaping @MainActor @Sendable () -> (id: UUID, url: URL?),
        sourceIsCurrent: @escaping @MainActor @Sendable () -> Bool
    ) -> @MainActor @Sendable () -> Bool {
        let selection = isTorrent ? selectedServer().id : nil
        return {
            guard !Task.isCancelled, sourceIsCurrent() else { return false }
            guard let selection else { return ReceiverURLPolicy.permitsExternalHandoff(url) }
            let server = selectedServer()
            return selection == server.id && ReceiverURLPolicy.permitsTorrent(url, selectedServer: server.url)
        }
    }
}
