import Combine
import Foundation

// The presenter only needs the identity and launch metadata for a non-download request.
typealias PlaybackMeta = String
enum PlaybackSettings { static let torrentsDisabled = false }
struct PlaybackRequest {
    let id = UUID()
    let meta: PlaybackMeta?
    var torrent = false
    var privatePlayback: Bool?
}

@main @MainActor
enum TVPlayerPresenterTests {
    static func main() {
        let presenter = PlayerPresenter()
        var changes = 0
        var closures: [(PlaybackMeta?, PlaybackMeta?)] = []
        let invalidations = presenter.objectWillChange.sink { changes += 1 }
        let requests = presenter.$request.dropFirst().sink { request in
            // Published sends before didSet. The committed and attempted identities must
            // already belong to the closing request when a nil request is delivered.
            if request == nil {
                closures.append((presenter.playbackCloseReceipt, presenter.playbackCloseAttempt))
            }
        }
        defer { invalidations.cancel(); requests.cancel() }

        let first = PlaybackRequest(meta: "episode-1")
        presenter.request = first
        let opened = changes
        presenter.recordCommittedPlayback("episode-2", requestID: first.id)
        precondition(changes == opened && presenter.playbackCloseReceipt == nil)
        precondition(presenter.close(requestID: first.id))
        precondition(closures.count == 1 && closures[0] == ("episode-2", "episode-1"))
        print("Presenter invalidations on open \(opened), close \(changes - opened)")
        precondition(opened == 1 && changes == 2, "Each request transition should invalidate the shell once")

        let retry = PlaybackRequest(meta: first.meta)
        presenter.request = retry
        precondition(changes == 3 && presenter.playbackCloseReceipt == nil && presenter.playbackCloseAttempt == nil)
        presenter.recordCommittedPlayback("episode-3", requestID: first.id)
        precondition(!presenter.close(requestID: first.id) && presenter.request?.id == retry.id && changes == 3)
        precondition(presenter.close(requestID: retry.id))
        precondition(changes == 4 && closures.count == 2 && closures[1] == (nil, "episode-1"))

        let trailer = PlaybackRequest(meta: nil)
        presenter.request = trailer
        precondition(presenter.close(requestID: trailer.id))
        precondition(changes == 6 && closures.count == 3 && closures[2] == (nil, nil))
        presenter.request = PlaybackRequest(meta: nil, privatePlayback: true)
        presenter.request = nil
        precondition(changes == 8 && presenter.closedPrivatePlayback)
        precondition(presenter.playbackCloseReceipt == nil && presenter.playbackCloseAttempt == nil)
        print("PASS TV presenter request publication, close ordering, same-title retry, stale close and private exit")
    }
}
