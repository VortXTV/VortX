import Foundation
typealias PlayerLoadToken = Int

/// Compile with SeekPreviewTuning and SessionPicture only. This records native commands without a renderer.
@MainActor final class MPVMetalViewController {
    var activeLoadToken: Int? = 1
    var writes: [[String]] = []
    var rejects: String?
    func command(_ name: String, args: [String?], checkForErrors: Bool, returnValueCallback: (Int32) -> Void) {
        precondition(name == "set" && args.count == 2 && !checkForErrors)
        writes.append(args.compactMap { $0 })
        returnValueCallback(args[0] == rejects ? -1 : 0)
    }
}

struct PlayerVideoVisit: Equatable {
    var viewer = 1, session = 1, source = 1, episode = 1
}

@main @MainActor private enum SessionPictureTests {
    static func main() {
        let player = MPVMetalViewController(), other = MPVMetalViewController()
        let visit = PlayerVideoVisit()
        let target = SessionPicture.Target(player: player, visit: visit)!
        let session = SessionPicture()
        session.apply(.init(brightness: 11), to: target, current: nil)
        session.apply(.init(brightness: 11), to: target, current: .init(player: other, visit: visit))
        session.apply(.init(brightness: 11), to: target, current: .init(player: player, visit: .init(viewer: 2)))
        session.apply(.init(brightness: 11), to: target, current: .init(player: player, visit: .init(session: 2)))
        session.apply(.init(brightness: 11), to: target, current: .init(player: player, visit: .init(source: 2)))
        session.apply(.init(brightness: 11), to: target, current: .init(player: player, visit: .init(episode: 2)))
        precondition(player.writes.isEmpty && other.writes.isEmpty)
        session.apply(.init(brightness: 11), to: target, current: target)
        precondition(player.writes == [["file-local-options/brightness", "11"]])
        player.rejects = "file-local-options/contrast"
        session.apply(PlaybackPicture.Preset.cinema.values, to: target, current: target)
        precondition(session.selection?[.brightness] == 11 && session.failed)
        precondition(player.writes.last == ["file-local-options/brightness", "11"])
        player.rejects = nil
        session.retire()
        precondition(player.writes.last == ["file-local-options/brightness", "0"])
        precondition(session.selection == PlaybackPicture())
        session.apply(PlaybackPicture.Preset.night.values, to: target, current: target)
        player.rejects = "file-local-options/brightness"
        session.retire()
        precondition(session.failed && session.selection == nil)
        precondition(player.writes.suffix(2) == [["file-local-options/contrast", "0"], ["file-local-options/saturation", "0"]])
        player.rejects = nil
        session.apply(PlaybackPicture(), to: target, current: target)
        precondition(session.selection == PlaybackPicture() && !session.failed)
        session.apply(PlaybackPicture.Preset.night.values, to: target, current: target)
        let old = player.writes
        player.activeLoadToken = 2
        session.retire()
        session.apply(PlaybackPicture.Preset.cinema.values, to: target, current: target)
        precondition(player.writes == old && other.writes.isEmpty)
        print("PASS  Renderer identity, per-file colour properties, rollback and visit reset")
    }
}
