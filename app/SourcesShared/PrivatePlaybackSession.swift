import Foundation

/// A single local presentation of one direct source. The request deliberately has no library
/// identity, tracker position, queue token or next episode. Retiring it never enables writes:
/// even callbacks queued before dismissal still carry the private session.
@MainActor
final class PrivatePlaybackSession: Identifiable {
    nonisolated let id = UUID()
    let url: URL
    let sourceHint: String
    let headers: [String: String]?
    private let current: @MainActor () -> Bool
    private enum State { case offered, playing, ended }
    private var state = State.offered

    init?(stream: CoreStream, url: URL, current: @escaping @MainActor () -> Bool) {
        // Never turn a bound, unresolved, server or provider-specific row into an ordinary URL.
        guard stream.url.flatMap({ URL(string: $0) }) == url, ReceiverURLPolicy.permits(url),
              stream.archive == nil, stream.mediaServerSelectionID == nil, stream.mediaServerPlaybackURL == nil,
              stream.mediaServerResumeID == nil, stream.mediaServerEditionDigest == nil,
              stream.mediaServerGrantRevision == nil, stream.mediaServerLinkedFile == nil,
              !stream.isUsenet, !stream.isTorrent, !stream.isYouTubeTrailer, stream.infoHash == nil,
              stream.externalUrl == nil, !stream.isCommunityJavaScriptProvider,
              stream.installedServiceID == nil, stream.vortxProvider == nil,
              stream.communityPlaybackGrant == nil, stream.indexerEvidence == nil, current() else { return nil }
        self.url = url
        sourceHint = StreamRanking.signature(stream)
        headers = stream.requestHeaders
        self.current = current
    }

    func claim(routeCurrent: Bool) -> Bool {
        guard state == .offered else { return false }
        guard routeCurrent, !Task.isCancelled, current() else { end(); return false }
        state = .playing
        return true
    }

    var isCurrent: Bool {
        guard state == .playing else { return false }
        guard current() else { end(); return false }
        return true
    }

    func end() { state = .ended }
}
