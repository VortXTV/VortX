import Combine
import Foundation

/// The controller may be reused across files. File-local options are discarded
/// at unload even if the old view only receives its teardown after a new mount.
@MainActor final class SessionPicture: ObservableObject {
    @MainActor struct Target {
        weak var player: MPVMetalViewController?
        let visit: PlayerVideoVisit
        private let load: PlayerLoadToken

        init?(player: MPVMetalViewController?, visit: PlayerVideoVisit) {
            guard let player, let load = player.activeLoadToken else { return nil }
            self.player = player
            self.visit = visit
            self.load = load
        }

        func matches(_ current: Self?) -> Bool {
            guard let player, let current else { return false }
            return current.player === player && load == current.load && player.activeLoadToken == load && visit == current.visit
        }

        func write(_ channel: PlaybackPicture.Channel, _ value: Int) -> Bool {
            guard let player, player.activeLoadToken == load else { return false }
            var accepted = false
            player.command("set", args: ["file-local-options/" + channel.rawValue, String(value)],
                           checkForErrors: false) { accepted = $0 >= 0 }
            return accepted
        }
    }

    @Published private(set) var selection: PlaybackPicture? = PlaybackPicture()
    @Published private(set) var failed = false
    private var transaction = PictureTransaction()
    private var owner: Target?

    func apply(_ next: PlaybackPicture, to shown: Target, current: Target?) {
        guard shown.matches(current) else { return }
        if let previous = owner, !previous.matches(current) {
            retire()
            guard owner == nil else { return }
        }
        owner = shown
        failed = !transaction.apply(next, write: shown.write)
        selection = transaction.selection
    }

    func retire() {
        guard let owner else { return }
        if owner.matches(owner), !transaction.restore(write: owner.write) {
            selection = nil
            failed = true
            return
        }
        self.owner = nil
        transaction = PictureTransaction()
        selection = transaction.selection
        failed = false
    }
}
