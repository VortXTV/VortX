// Standalone synthetic ports for the shared controls. No player, account, clipboard or service is opened.
import SwiftUI

struct PlaybackInfoOwner: Equatable {
    let key: Int
}
@MainActor protocol PlayerEngine: AnyObject {}
@MainActor final class AVPlayerEngineController: PlayerEngine {
    var isPictureInPictureActive = false
    var isPictureInPictureTransitioning = false
}
@MainActor final class MPVMetalViewController: PlayerEngine {}
@MainActor final class AetherEngineController: PlayerEngine {
    let pictureInPicture = AVPlayerEngineController()
}
@MainActor final class OtherPlayer: PlayerEngine {}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    static let xperienceContextChangedNote = Notification.Name("context")
    var generation = 0
}
@MainActor enum VortXSyncManager {
    static let credentialScopeDidChangeNote = Notification.Name("credential")
}
struct PlaybackMutationTarget {
    let generation: Int
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { generation == core.generation }
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile { let id = 1; var isKids = false }
    struct Picker { var pinChallenge: Int? }
    @Published var activeID: Int? = 1
    @Published var profiles: [Profile] = [.init()]
    @Published var pickedThisLaunch = true
    var active: Profile? { profiles.first }
    var needsPicker = false
    var pin: Int?
    var kids = false
    func pickerPresentation() -> Picker { .init(pinChallenge: pin) }
    static func activeIsKids() -> Bool { shared.kids }
}

@main @MainActor private enum PlaybackProblemControlsTests {
    static func main() {
        let profile = ProfileStore.shared
        let owner = PlaybackMutationTarget(generation: 0)
        func allowed() -> Bool { PlaybackProblemViewer.allows(owner) }
        precondition(allowed())
        profile.needsPicker = true
        precondition(!allowed())
        profile.needsPicker = false
        profile.pin = 1
        precondition(!allowed())
        profile.pin = nil
        profile.profiles = []
        precondition(!allowed())
        profile.profiles = [.init(isKids: true)]
        precondition(!allowed())
        profile.profiles = [.init()]
        profile.kids = true
        precondition(!allowed())
        profile.kids = false
        let video = AVPlayerEngineController()
        precondition(PlaybackProblemViewer.inPlayer(video))
        video.isPictureInPictureTransitioning = true
        precondition(!PlaybackProblemViewer.inPlayer(video))
        video.isPictureInPictureTransitioning = false
        video.isPictureInPictureActive = true
        precondition(!PlaybackProblemViewer.inPlayer(video))
        #if VORTX_AETHER_ENGINE && (os(iOS) || os(tvOS))
        let secondary = AetherEngineController()
        secondary.pictureInPicture.isPictureInPictureActive = true
        precondition(!PlaybackProblemViewer.inPlayer(secondary))
        #endif
        print("PASS  leaving the player for picture in picture prevents capture")
        CoreBridge.shared.generation += 1
        precondition(!allowed())
        print("PASS  missing, locked, kids and retired viewers cannot record")
        precondition(PlaybackProblemRoute(nil) == .unknown)
        precondition(PlaybackProblemRoute(AVPlayerEngineController()) == .system)
        precondition(PlaybackProblemRoute(MPVMetalViewController()) == .integrated)
        #if VORTX_AETHER_ENGINE
        precondition(PlaybackProblemRoute(AetherEngineController()) == .integrated)
        #endif
        precondition(PlaybackProblemRoute(OtherPlayer()) == .unknown)
        print("PASS  known routes categorised, unknown routes remain unknown")
        let recorder = PlaybackProblemSession()
        for state: PlaybackProblemState in [.starting, .playing, .paused, .seeking, .buffering, .stalled, .recovering] {
            precondition(!recorder.offersTVShortcut(state: state, controlsHidden: true))
            precondition(!recorder.offersTVShortcut(state: state, controlsHidden: false))
        }
        precondition(recorder.offersTVShortcut(state: .failed, controlsHidden: false))
        var permitted = true
        func reading() -> PlaybackProblemInput<PlaybackInfoOwner>? {
            guard permitted else { return nil }
            return .init(mount: .init(key: 91234567), state: .playing, route: .system, position: 12.5)
        }
        recorder.accept(.start, at: 1700000000, read: reading)
        precondition(recorder.offersTVShortcut(state: .recovering, controlsHidden: true))
        precondition(!recorder.offersTVShortcut(state: .starting, controlsHidden: false))
        recorder.accept(.mark, at: 1700000001.125, read: reading)
        precondition(recorder.reviewText(allowed: permitted) == nil)
        recorder.accept(.stop, at: 1700000002, read: reading)
        precondition(recorder.offersTVShortcut(state: .buffering, controlsHidden: true))
        precondition(!recorder.offersTVShortcut(state: .playing, controlsHidden: false))
        print("PASS  Down stays with navigation until a failure or a deliberate recording")
        let lines = recorder.rows.map(\.reviewLine)
        let text = recorder.reviewText(allowed: permitted)
        precondition(text == lines.joined(separator: "\n"))
        precondition(lines.count == 3 && lines[1].contains("00:01.125") && lines[1].contains("00:12.500"))
        precondition(text?.contains("91234567") == false && text?.contains("170000000") == false)
        permitted = false
        precondition(recorder.reviewText(allowed: permitted) == nil)
        print("PASS  copy only the reviewed rows, with monotonic offsets and no mount or clock")
    }
}
