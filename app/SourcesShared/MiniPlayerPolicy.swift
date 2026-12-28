import Foundation
import CoreGraphics

struct MiniPlayerAccess {
    var signedIn: Bool
    var unrestricted: Bool
    var ownsPlayer: Bool
    var ordinaryVideo: Bool
    var local: Bool
    var settled: Bool
    var party: Bool

    var allowed: Bool { signedIn && unrestricted && ownsPlayer && ordinaryVideo && local && settled && !party }
}

enum MiniPlayerAction: Int, CaseIterable {
    case restore, playPause, close
}

/// A request names the physical item too. Retrying on a new item of the same logical load
/// or selecting the same profile after a switch must not transfer the old controls.
struct MiniPlayerVisit<Media: Equatable>: Equatable {
    var screen: UUID
    var viewer: UUID
    var media: Media
    var source: Int
    var episode: Int

    func accepts(_ current: Self?, access: MiniPlayerAccess) -> Bool {
        access.allowed && current == self
    }

    /// Route a command to the mounted playback owner. No action resumes implicitly.
    func perform(_ action: MiniPlayerAction, current: Self?, access: MiniPlayerAccess,
                 restore: () -> Void, toggle: () -> Void, close: () -> Void) -> Bool {
        guard accepts(current, access: access) else { return false }
        switch action {
        case .restore: restore()
        case .playPause: toggle()
        case .close: close()
        }
        return true
    }
}

/// Preserve the original level only while our exact window still has the level we installed.
struct MiniPlayerPin {
    private var claim: (host: ObjectIdentifier, lease: UUID, original: Int, floating: Int)?
    var active: Bool { claim != nil }

    mutating func claim(host: ObjectIdentifier, lease: UUID, level: Int, floating: Int, allowed: Bool) -> Bool {
        guard allowed, !active, level < floating else { return false }
        claim = (host, lease, level, floating)
        return true
    }

    mutating func restore(host: ObjectIdentifier, lease: UUID, level: Int) -> Int? {
        guard let claim, claim.host == host, claim.lease == lease else { return nil }
        self.claim = nil
        return claim.floating == level ? claim.original : nil
    }
}

/// The video and the browsing controls share this geometry. Resizing the window or
/// rotating the phone changes the proposal to the existing surface, never its identity.
struct MiniPlayerLayout {
    let video: CGRect
    let controls: CGRect
    let browser: CGRect

    init(size: CGSize, remote: Bool) {
        let width = max(1, size.width), height = max(1, size.height)
        if !remote && width >= 540 && height < 500 {
            let split = min(width * 0.41, 370)
            let w = max(1, min(split - 64, (height - 100) * 16 / 9))
            let h = w * 9 / 16
            let y = max(0, (height - h - 60) / 2)
            video = CGRect(x: split - w - 8, y: y, width: w, height: h)
            controls = CGRect(x: video.minX, y: video.maxY + 4, width: w, height: 48)
            browser = CGRect(x: split, y: 0, width: max(1, width - split - 42), height: height)
        } else if width < 560 {
            let top = min(60, height * 0.105)
            let w = max(1, min(width - 20, height * 0.31 * 16 / 9))
            video = CGRect(x: (width - w) / 2, y: top, width: w, height: w * 9 / 16)
            controls = CGRect(x: 0, y: video.maxY, width: width, height: 52)
            browser = CGRect(x: 0, y: controls.maxY, width: width, height: max(1, height - controls.maxY))
        } else {
            let inset: CGFloat = remote ? 66 : 24
            let top: CGFloat = remote ? 52 : 36
            let w = min(width * 0.5, height * 0.31 * 16 / 9)
            video = CGRect(x: inset, y: top, width: w, height: w * 9 / 16)
            controls = CGRect(x: video.maxX + inset, y: top, width: max(1, width - video.maxX - inset * 2),
                              height: video.height)
            let split = video.maxY + (remote ? 24 : 14)
            browser = CGRect(x: 0, y: split, width: width, height: max(1, height - split))
        }
    }
}

#if os(macOS)
import Combine
import CoreAudio

/// Observe the output boundary without polling, opening a device or retaining its identity.
/// Queued notices from an old mount cannot dismiss a replacement presentation.
@MainActor final class MiniPlayerOutputMonitor: ObservableObject {
    typealias Event = @MainActor @Sendable () -> Void
    @Published private(set) var subscribed = false
    private var generation: UUID?
    private var subscription: AnyCancellable?

    func start(observe: @MainActor (@escaping Event) -> AnyCancellable? = MiniPlayerOutputMonitor.observe,
               lost: @escaping () -> Void) {
        stop()
        let owner = UUID()
        generation = owner
        subscription = observe { [weak self] in
            guard self?.generation == owner, self?.subscribed == true else { return }
            lost()
        }
        subscribed = subscription != nil
    }

    func stop() {
        generation = nil
        subscription = nil
        subscribed = false
    }

    private static func observe(_ event: @escaping Event) -> AnyCancellable? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated { event() } }
        var property = address
        guard AudioObjectAddPropertyListenerBlock(system, &property, .main, listener) == noErr else { return nil }
        return AnyCancellable {
            var property = address
            AudioObjectRemovePropertyListenerBlock(system, &property, .main, listener)
        }
    }
}
#endif
