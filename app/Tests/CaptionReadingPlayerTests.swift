import SwiftUI

// Isolated player ports for the production reading controller and cross-platform views.
struct PlayerLoadToken: Hashable, Sendable { let id = UUID() }
struct BindingFixture: Hashable, Sendable {
    let profileID: UUID
    let credential = ExampleCredential()
}
struct ExampleCredential: Hashable, Sendable {
    enum Scope { case account(UUID), signedOutDevice }
    var scope: Scope { .signedOutDevice }
    let namespace = "test"
}
enum PlaybackMutationTarget: Hashable, Sendable {
    case native(BindingFixture?)
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { core.current }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var current = true
    func captureNativePlaybackReadCapability(_ target: PlaybackMutationTarget) -> Permit? { current ? Permit() : nil }
}
struct Permit: Sendable { func isCurrent() -> Bool { true } }
enum LegacyWatchOwnership {
    static func captureApplicationEpoch() -> UUID? { UUID() }
    static func applicationEpochIsCurrent(_ epoch: UUID) -> Bool { true }
}
@MainActor final class ProfileStore {
    struct Active { let id: UUID; var isKids = false }
    struct Picker { let pinChallenge: UUID? }
    static let shared = ProfileStore()
    var active: Active? = Active(id: UUID())
    var activeID: UUID? { active?.id }
    var needsPicker = false
    func pickerPresentation() -> Picker { .init(pinChallenge: nil) }
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
}
@MainActor final class RecommendationFeedback {
    static let shared = RecommendationFeedback()
    func readingKey(for target: PlaybackMutationTarget) -> String? {
        let profiles = ProfileStore.shared
        return !profiles.needsPicker && !ProfileStore.activeIsKids() ? "synthetic" : nil
    }
}
@MainActor final class VortXSyncManager {
    struct Account { let id: String }
    static let shared = VortXSyncManager()
    var isSignedIn = false
    var account: Account?
    static func suppressHousekeeping(_ writes: @escaping @MainActor () -> Void) { writes() }
}
final class Lifetime: Sendable { let isCurrent = true }
@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    var playbackPositionSeconds: Double { get }
    var secondarySubtitleID: Int { get }
    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> Lifetime?
}
@MainActor class TestPlayer: PlayerEngine {
    var activeLoadToken: PlayerLoadToken? = PlayerLoadToken()
    var playbackPositionSeconds = 1.5
    var secondarySubtitleID = -1
    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> Lifetime? { token == activeLoadToken ? Lifetime() : nil }
}
enum MPVProperty {
    static let subVisibility = "sub-visibility"
    static let sid = "sid"
}
@MainActor final class MPVMetalViewController: TestPlayer {
    var mpv: Int? = 1
    var shown = true
    var chosen = 1
    var permitted = true
    var reads = 0
    var text: String? = "你好，世界"
    func callbackLoadToken(requiresLoadedFile: Bool) -> PlayerLoadToken? { activeLoadToken }
    func getFlag(_ name: String, handle: Int) -> Bool { name == "sub-visibility" && shown }
    func getInt(_ name: String, handle: Int) -> Int { name == "sid" ? chosen : -1 }
    func permitsSubtitleTrack(_ id: Int, load: PlayerLoadToken?, handle: Int) -> Bool { permitted }
    func getString(_ name: String, handle: Int) -> String? {
        precondition(name == "sub-text")
        reads += 1
        return text
    }
}
@MainActor final class AVPlayerEngineController: TestPlayer {
    struct Publication { let isRevoked: Bool }
    var alignedSubtitlePublication: Publication?
    var externalSubActive = false
    var externalSubtitlePermit: (() -> Bool)?
    var nativeSubtitleOverlayBridge: Int?
    var subtitleOverlay: SubtitleOverlayView? = SubtitleOverlayView()
    final class Player { var isExternalPlaybackActive = false }
    let player = Player()
    var isPictureInPictureActive = false
    var isPictureInPictureTransitioning = false
}
@MainActor final class AetherEngineController: TestPlayer {
    let subtitleOverlay = SubtitleOverlayView()
    struct PiP { var isPictureInPictureActive = false; var isPictureInPictureTransitioning = false }
    let pictureInPicture = PiP()
}
@MainActor final class SubtitleOverlayView {
    final class Label {
        var text: String? = "你好"
        var attributedText: NSAttributedString?
        var stringValue: String { attributedText?.string ?? text ?? "" }
        var isHidden = false
    }
    let label = Label()
}
enum SubtitleStyle {
    enum Position { case bottom, top, raised }
    struct Adjustments { func position(in size: CGSize) -> Position { .bottom } }
    struct Look { var adjustments = Adjustments(); var points = 55 }
    static var activeLook: Look { Look() }
}
#if os(tvOS)
@MainActor final class TVSubtitleTransfer: ObservableObject {
    enum Phase: Equatable { case idle, starting, waiting, checking, review(Int), closed, unavailable, unreadable }
    struct File: Sendable {
        let source: PlayerLocalSubtitleSource
        func retire() {}
    }
    var phase = Phase.idle
    var ticket: UUID? { nil }
    var qrImage: CGImage? { nil }
    func start(live: @escaping @MainActor @Sendable () -> Bool, permitsUse: @escaping @Sendable () -> Bool,
               confirmed: @escaping @MainActor (File) -> Void) {}
    func confirm(_ ticket: UUID) {}
    func cancel() {}
}
struct TVSubtitleTransferCode: View {
    let image: CGImage
    var body: some View { EmptyView() }
}
#endif

@MainActor private final class TestMask {
    @Published var blocked = false
}

@main struct CaptionReadingPlayerTests {
    @MainActor static func main() async throws {
        let player = MPVMetalViewController()
        let profiles = ProfileStore.shared
        let target = PlaybackMutationTarget.native(BindingFixture(profileID: profiles.activeID!))
        let scope = CaptionReadingSession.Scope(viewer: target, session: "test", source: 1, episode: 1,
                            video: "first", engine: ObjectIdentifier(player), load: player.activeLoadToken!)
        var changed = scope
        changed.episode += 1
        let session = CaptionReadingSession(scope: scope, player: player)!
        precondition(session.matches(scope) && !session.matches(changed))
        precondition(session.reviewText == "你好，世界")
        player.shown = false
        precondition(session.reviewText == nil && player.reads == 1)
        player.shown = true
        player.chosen = -1
        precondition(session.reviewText == nil && player.reads == 1)
        player.chosen = 1
        player.permitted = false
        precondition(session.reviewText == nil && player.reads == 1)
        player.permitted = true
        session.playback.setPinyin(true)
        session.sample(clock: 1, language: "zh")
        await session.playback.work?.value
        precondition(session.playback.pinyin == "nǐhǎo shìjiè")
        player.text = nil
        session.sample(clock: 2, language: "zh")
        precondition(session.playback.pinyin == nil)
        player.text = "你好，世界"
        let masked = CaptionReadingSession(scope: scope, player: player, mask: { text in
            text.replacingOccurrences(of: "世界", with: "••")
        })!
        precondition(masked.reviewText == "你好，••")
        let word = CaptionReading.Word(han: "世界", pinyin: "shìjiè")
        precondition(!masked.permits(word))
        masked.playback.setPinyin(true)
        masked.playback.use([.init(start: 1, end: 3, text: "世界")])
        masked.sample(clock: 1.2, language: "zh")
        await masked.playback.work?.value
        precondition(masked.playback.pinyin == "nǐhǎo")
        precondition(masked.playback.companion == "••")
        let mask = TestMask()
        let changing = CaptionReadingSession(scope: scope, player: player, mask: { _ in "" })!
        precondition(changing.reviewText == "")
        changing.observeMask(mask.$blocked) { blocked, text in blocked ? "••" : text }
        changing.playback.setPinyin(true)
        changing.playback.use([.init(start: 1, end: 3, text: "世界")])
        changing.sample(clock: 1.2, language: "zh")
        let unmaskedWork = changing.playback.work
        mask.blocked = true
        await unmaskedWork?.value
        await changing.playback.work?.value
        precondition(changing.playback.pinyin == nil && changing.reviewText == "••")
        precondition(changing.playback.companion == "••" && !changing.permits(word))
        mask.blocked = false
        await changing.playback.work?.value
        precondition(changing.playback.pinyin == "nǐhǎo shìjiè" && changing.playback.companion == "世界")
        changing.retire()
        mask.blocked = true
        precondition(!changing.playback.enabled && changing.playback.pinyin == nil)
        profiles.needsPicker = true
        precondition(!session.matches(scope) && session.reviewText == nil)
        precondition(CaptionReadingSession(scope: scope, player: player) == nil)
        profiles.needsPicker = false
        profiles.active?.isKids = true
        precondition(CaptionReadingSession(scope: scope, player: player) == nil)
        profiles.active?.isKids = false
        player.activeLoadToken = PlayerLoadToken()
        precondition(!session.matches(scope))
        precondition(CaptionReadingSession(scope: scope, player: player) == nil)
        player.activeLoadToken = scope.load
        let next = CaptionReadingSession(scope: scope, player: player)!
        CoreBridge.shared.current = false
        precondition(!next.matches(scope) && next.reviewText == nil)
        next.retire()
        CoreBridge.shared.current = true
        precondition(!next.matches(scope))
        let native = AVPlayerEngineController()
        let nativeScope = CaptionReadingSession.Scope(viewer: target, session: "test", source: 1, episode: 1,
            video: "first", engine: ObjectIdentifier(native), load: native.activeLoadToken!)
        let local = CaptionReadingSession(scope: nativeScope, player: native)!
        precondition(local.reviewText == nil)
        native.nativeSubtitleOverlayBridge = 1
        precondition(local.reviewText == "你好")
        native.nativeSubtitleOverlayBridge = nil
        native.externalSubActive = true
        native.subtitleOverlay?.label.attributedText = NSAttributedString(string: "世界")
        precondition(local.reviewText == "世界")
        native.externalSubtitlePermit = { false }
        precondition(local.reviewText == nil)
        native.externalSubtitlePermit = nil
        native.alignedSubtitlePublication = .init(isRevoked: true)
        precondition(local.reviewText == nil)
        native.alignedSubtitlePublication = nil
        native.subtitleOverlay?.label.isHidden = true
        precondition(local.reviewText == nil)
        let other = AetherEngineController()
        let otherScope = CaptionReadingSession.Scope(viewer: target, session: "test", source: 1, episode: 1,
            video: "first", engine: ObjectIdentifier(other), load: other.activeLoadToken!)
        let overlay = CaptionReadingSession(scope: otherScope, player: other)!
        precondition(overlay.reviewText == "你好")
        other.subtitleOverlay.label.isHidden = true
        precondition(overlay.reviewText == nil)
        native.player.isExternalPlaybackActive = true
        precondition(!local.matches(nativeScope))
        native.player.isExternalPlaybackActive = false
        native.isPictureInPictureTransitioning = true
        precondition(!local.matches(nativeScope))
        native.isPictureInPictureTransitioning = false
        native.isPictureInPictureActive = true
        precondition(!local.matches(nativeScope))
        print("PASS 34 player ownership, routing, masking and cue checks")
        let file = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("selected.vtt")
        try Data("WEBVTT\n\n00:00:01.500 --> 00:00:02.500\n<i>Good day</i>\n".utf8).write(to: file)
        let cues = try await CaptionReadingFile.prepare(permit: { true }) { CaptionReadingFile.local(file) }.get()
        precondition(cues.count == 1 && cues.first?.text == "Good day")
        precondition(cues.first?.start == 1.5 && cues.first?.end == 2.5)
        let absent = await CaptionReadingFile.prepare(permit: { false }) { fatalError("retired import read bytes") }
        guard case .failure(.unreadable) = absent else { fatalError("revoked file") }
        let address = URL(string: "https://example.invalid/subtitle.srt")!
        guard case .failure(.unreadable) = CaptionReadingFile.local(address) else { fatalError("accepted remote URL") }
        try Data("not a caption".utf8).write(to: file)
        guard case .failure(.unreadable) = CaptionReadingFile.local(file) else { fatalError("unchecked input") }
        let oversized = await CaptionReadingFile.prepare(permit: { true }) { .failure(.tooBig) }
        guard case .failure(.tooBig) = oversized else { fatalError("lost size error") }
        let cancelled = Task { () -> Result<[SubtitleCue], ViewerSubtitleFile.Failure> in
            await CaptionReadingFile.prepare(permit: { true }) { .success(Data()) }
        }
        cancelled.cancel()
        guard case .failure(.unreadable) = await cancelled.value else { fatalError("cancelled file") }
        print("PASS 7 local file, cancellation and timing checks")
    }
}
