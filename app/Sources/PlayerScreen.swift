import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if os(macOS)
import CoreAudio
#endif
#if os(iOS) || os(macOS)
import AVKit
import AVFoundation
#endif
#if os(iOS)
import UIKit
#endif

#if os(iOS) || os(macOS)
@MainActor private protocol PlayerPictureInPictureControlling: ObservableObject {
    var isPictureInPicturePossible: Bool { get }
    var isPictureInPictureActive: Bool { get }
    var isPictureInPictureTransitioning: Bool { get }
    var pictureInPictureTransition: AVPlayerPictureInPictureState.Transition? { get }
    func startPictureInPicture() -> Bool
    func stopPictureInPicture() -> Bool
}

extension AVPlayerEngineController: PlayerPictureInPictureControlling {}
#if os(iOS) && VORTX_AETHER_ENGINE
extension AetherPictureInPicture: PlayerPictureInPictureControlling {}
#endif
#endif

#if os(iOS)
/// `UIApplication.isIdleTimerDisabled` is process-wide. A late SwiftUI disappearance from an older
/// presentation may release only its own owner, never a newer player's keep-awake lease.
@MainActor private enum IOSPlaybackIdleTimer {
    static var lease = PlaybackIdleTimerLease<UUID>()

    private static weak var adjustedScreen: UIScreen?
    private static var brightness = PlayerBrightnessLease()

    static func claim(_ owner: UUID) {
        if !lease.owns(owner) { restoreScreen() }
        lease.claim(owner)
    }

    static func adjustBrightness(_ owner: UUID, screen: UIScreen, level: Double) {
        guard lease.owns(owner) else { return }
        if adjustedScreen !== screen { restoreScreen() }
        let previous = Double(screen.brightness)
        screen.brightness = CGFloat(level)
        brightness.record(previous: previous, applied: Double(screen.brightness))
        adjustedScreen = screen
    }

    static func restoreBrightness(_ owner: UUID) {
        if lease.owns(owner) { restoreScreen() }
    }

    private static func restoreScreen() {
        if let screen = adjustedScreen, let level = brightness.takeRestore(current: Double(screen.brightness)) {
            screen.brightness = CGFloat(level)
        }
        adjustedScreen = nil
        brightness = PlayerBrightnessLease()
    }
    static func update(_ owner: UUID, preventIdle: Bool) {
        guard lease.owns(owner) else { return }
        UIApplication.shared.isIdleTimerDisabled = preventIdle
    }
    static func release(_ owner: UUID) {
        guard lease.release(owner) else { return }
        restoreScreen()
        UIApplication.shared.isIdleTimerDisabled = false
    }
}
#endif

/// Full-screen native libmpv player for iOS / Mac, brought to parity with the tvOS `TVPlayerView`:
/// transport (play/pause, seek, skip ±10s), in-player SOURCE SWITCHING (hop to another loaded source
/// without backing out), grouped Audio / Subtitle panels (with sync + style controls), an Aspect/zoom
/// control, a playback-info overlay, skip-intro/outro pills, accent-themed chrome, and bounded
/// auto-recovery (stall watchdog + source failover) so a frozen / black-screen stream recovers in
/// place instead of dying. Observes `ThemeManager` so accent + app-text-size repaint it live.
/// A season episode the in-player Next / Prev / list navigates between. `label` is the display
/// string (e.g. "E2 · The Kingsroad"); `id` matches the stream/video id `PlaybackMeta` carries.
struct PlayerEpisodeRef: Identifiable, Equatable {
    let id: String
    let label: String
    let season: Int?
    let episode: Int?
    let released: String?

    let thumbnail: String?
    let overview: String?

    init(id: String, label: String, season: Int? = nil, episode: Int? = nil, released: String? = nil,
         thumbnail: String? = nil, overview: String? = nil) {
        self.thumbnail = thumbnail
        self.overview = overview
        self.id = id
        self.label = label
        self.season = season
        self.episode = episode
        self.released = released
    }
}

/// A resolved, ready-to-play episode handed back by the caller's `loadEpisode` closure: the picked
/// stream + its playable URL, the `PlaybackMeta` to record against, the chrome title, and the saved
/// resume offset. The caller owns the heavy lifting (load meta, rank, prime torrent, resume); the
/// player only hot-swaps to it in place, so there is no cover teardown between episodes.
struct PlayerEpisodeStream {
    let stream: CoreStream
    let url: URL
    let meta: PlaybackMeta
    let title: String
    let resume: Double
    var debridRef: DebridPlaybackRef? = nil
    var engineAddonBase: String? = nil
    var preparationRequest: NextEpisodePreparationRequest? = nil
    var torrentPreparationLease: PreparedTorrentEngineLease? = nil
    var preparedRemux: VortXPreparedRemuxAttachment? = nil
    /// The original group that supplied the prepared winner, retained across link refreshes.
    var supplyingAddon: String? = nil
    /// Bounded, already ranked alternatives for the first frame, before source hydration can run.
    var preparedAlternatives: [CoreStreamSourceGroup] = []
    /// The final media URL this value's warm was redirected to, for libmpv to open at the advance. In memory
    /// only; `url` stays the identity everywhere.
    var transport: PreparedTransport? = nil
}

extension PlayerEpisodeStream {
    /// The source this value streams from, independent of the link minted for it. A refresh may renew the
    /// link of the retained value but never change this identity.
    var preparedSourceIdentity: PreparedSourceIdentity {
        PreparedSourceIdentity(
            sourceURL: stream.url ?? stream.usenetURLs.first,
            infoHash: stream.infoHash,
            fileIdx: stream.fileIdx,
            debridService: debridRef?.service.rawValue,
            debridInfoHash: debridRef?.infoHash,
            debridFileIdx: debridRef?.fileIdx,
            debridFileId: debridRef?.fileId,
            playbackURL: url.absoluteString
        )
    }

    /// A raw P2P torrent streamed through the local engine: no debrid ref and no add-on link, only a hash. Its
    /// engine holds no demand between warm reads, so a retained one is kept warm near the credits.
    var isRawTorrent: Bool {
        debridRef == nil && stream.url == nil && stream.infoHash?.isEmpty == false
    }
}

/// What a same-source re-warm of the retained next-episode value found (iOS and macOS).
enum PreparedEpisodeRewarm {
    /// The retained source answered again; the value carries its renewed link and transport.
    case refreshed(PlayerEpisodeStream)
    /// The retained raw source no longer meets the bounded warm requirement.
    case rejectedTorrent
    /// Nothing was proved. `failureStatus` is the HTTP status of a refused range warm; nil for a timeout, a
    /// cancellation, a transport error or a source that could not be re-resolved.
    case unconfirmed(failureStatus: Int?)

    var refreshed: PlayerEpisodeStream? {
        if case .refreshed(let value) = self { return value }
        return nil
    }

    var failureStatus: Int? {
        if case .unconfirmed(let status) = self { return status }
        return nil
    }
}

/// High-frequency playback position lives outside PlayerScreen's observed state. Only the small clock
/// leaves below subscribe to these ticks, so engine time updates do not invalidate the full player hierarchy.
private final class TimePosClock: ObservableObject {
    @Published var position: Double = 0
}

/// The buffered-ahead edge for the seek bar's grey band. mpv reports it about twice a second; like
/// TimePosClock it lives outside PlayerScreen's observed state and only the band leaves draw it.
private final class PlaybackBufferClock: ObservableObject {
    @Published private(set) var bufferedTime: Double = 0

    func update(_ seconds: Double) {
        guard seconds != bufferedTime else { return }
        bufferedTime = seconds
    }
}

/// Where the pointer hovers over the seek bar (macOS). Every pointer move rewrites it, so only the
/// preview overlay leaf observes it; PlayerScreen holds it without observing.
private final class SeekHoverPreview: ObservableObject {
    @Published var time: Double?
    @Published var ratio: CGFloat?
}

private struct PlayerTimeLabel: View {
    @ObservedObject var clock: TimePosClock
    var opacity: Double = 1
    var showWhenPositive = false

    var body: some View {
        Text(formattedTime(clock.position))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(opacity))
            .vortxPlayerTimeLabelProtection()
            .opacity(!showWhenPositive || clock.position > 0 ? 1 : 0)
    }

    private func formattedTime(_ time: Double) -> String {
        guard time.isFinite, time >= 0 else { return "0:00" }
        let total = Int(time), hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }
}

private struct PlayerClockSlider: View {
    @ObservedObject var clock: TimePosClock
    @Binding var scrubbing: Bool
    @Binding var scrubTarget: Double
    let duration: Double
    let onScrubChanged: (Double) -> Void
    let onEditingChanged: (Bool) -> Void

    var body: some View {
        Slider(
            value: Binding(
                get: { scrubbing ? scrubTarget : clock.position },
                set: { scrubTarget = $0; onScrubChanged($0) }
            ),
            in: 0...max(duration, 1),
            onEditingChanged: onEditingChanged
        )
    }
}

/// Shared geometry for the visual track, touch input and VoiceOver. Unknown/invalid durations
/// remain non-seekable; neither a narrow layout nor an out-of-bounds drag can produce NaN.
private enum PlayerSeekInteractionPolicy {
    static func animates(requested: Bool, scrubbing: Bool, reduceMotion: Bool) -> Bool {
        requested && !scrubbing && !reduceMotion
    }

    static func target(x: CGFloat, width: CGFloat, duration: Double) -> Double? {
        guard x.isFinite, width.isFinite, duration.isFinite, duration > 0, width > 20 else { return nil }
        return min(1, max(0, Double((x - 10) / (width - 20)))) * duration
    }

    static func fraction(_ position: Double, duration: Double) -> Double {
        guard position.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(1, max(0, position / duration))
    }

    static func adjusted(_ position: Double, duration: Double, forward: Bool) -> Double? {
        guard position.isFinite, duration.isFinite, duration > 0 else { return nil }
        return min(duration, max(0, position + (forward ? 10 : -10)))
    }
}

/// Only this small leaf observes time ticks and the seek-style preference. The decorative Canvas
/// never owns input: this surface keeps the full 44pt drag target and VoiceOver adjustment action.
private struct PlayerStyledSeekSlider: View {
    @ObservedObject var clock: TimePosClock
    @Binding var scrubbing: Bool
    @Binding var scrubTarget: Double
    @AppStorage(SeekBarStyle.storageKey) private var styleRaw = SeekBarStyle.classic.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var gestureActive = false
    @State private var dragActive = false
    @ObservedObject var buffer: PlaybackBufferClock
    let duration: Double
    let width: CGFloat
    let accent: Color
    let animated: Bool
    let onScrubChanged: (Double) -> Void
    let onEditingChanged: (Bool) -> Void

    var selectedStyle: SeekBarStyle { SeekBarStyle(rawValue: styleRaw) ?? .classic }
    var position: Double { scrubbing ? scrubTarget : clock.position }
    var progress: Double { PlayerSeekInteractionPolicy.fraction(position, duration: duration) }
    var artwork: SeekBarTrack {
        SeekBarTrack(style: selectedStyle, progress: progress, accent: accent,
                     buffered: scrubbing ? 0 : PlayerSeekInteractionPolicy.fraction(buffer.bufferedTime, duration: duration),
                     animated: PlayerSeekInteractionPolicy.animates(requested: animated, scrubbing: scrubbing, reduceMotion: reduceMotion))
    }

    var body: some View {
        ZStack(alignment: .leading) {
            artwork
                .frame(height: 18)
                .padding(.horizontal, 10)
                .allowsHitTesting(false)
            Circle().fill(.white)
                .frame(width: scrubbing ? 14 : 10, height: scrubbing ? 14 : 10)
                .position(x: 10 + CGFloat(progress) * max(1, width - 20), y: 22)
                .allowsHitTesting(false)
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($gestureActive) { _, active, _ in active = true }
            .onChanged { value in
                guard let target = PlayerSeekInteractionPolicy.target(x: value.location.x, width: width, duration: duration) else { return }
                if !dragActive { dragActive = true; onEditingChanged(true) }
                scrubTarget = target
                onScrubChanged(target)
            }
            .onEnded { _ in finishDrag() })
        .onValueChange(of: gestureActive) { active in
            // SwiftUI also resets GestureState when a drag is cancelled by the system.
            if !active { finishDrag() }
        }
        .onDisappear { finishDrag() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PlayerTimeChrome.control("Playback position"))
        .accessibilityValue(accessibilityTime)
        .accessibilityHint(PlayerTimeChrome.control("Swipe up or down to seek ten seconds"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjust(forward: true)
            case .decrement: adjust(forward: false)
            @unknown default: break
            }
        }
        .disabled(!duration.isFinite || duration <= 0)
    }

    private var accessibilityTime: String {
        let value = progress * (duration.isFinite ? max(0, duration) : 0)
        return "\(Int(value) / 60):\(String(format: "%02d", Int(value) % 60))"
    }

    private func finishDrag() {
        guard dragActive else { return }
        dragActive = false
        onEditingChanged(false)
    }

    func adjust(forward: Bool) {
        guard let target = PlayerSeekInteractionPolicy.adjusted(position, duration: duration, forward: forward) else { return }
        onEditingChanged(true)
        scrubTarget = target
        onScrubChanged(target)
        onEditingChanged(false)
    }
}

private struct PlayerBufferedBand: View {
    @ObservedObject var clock: TimePosClock
    @ObservedObject var buffer: PlaybackBufferClock
    let duration: Double
    let trackWidth: CGFloat
    let sliderInset: CGFloat
    let height: CGFloat

    var body: some View {
        if duration > 0 {
            let head = min(1, max(0, clock.position / duration))
            let ahead = min(1, max(0, buffer.bufferedTime / duration))
            if ahead > head {
                let sx = sliderInset + CGFloat(head) * trackWidth
                let width = CGFloat(ahead - head) * trackWidth
                Capsule().fill(.white.opacity(VortXGlass.seekBuffered))
                    .frame(width: max(1, width), height: 3)
                    .position(x: sx + max(1, width) / 2, y: height / 2)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// A concrete boundary between the seek slider and its decorative overlays. In build 254,
/// constructing all of these as one GeometryReader expression overflowed the iOS main-thread
/// stack while resolving Swift generic metadata, before either playback engine could mount.
/// Keep the transport bindings and callbacks owned by PlayerScreen; only split rendering types.
private struct PlayerSeekSliderSurface: View {
    let clock: TimePosClock
    @Binding var scrubbing: Bool
    @Binding var scrubTarget: Double
    let duration: Double
    let buffer: PlaybackBufferClock
    let size: CGSize
    let chapterFractions: [Double]
    let accent: Color
    let animated: Bool
    let onScrubChanged: (Double) -> Void
    let onEditingChanged: (Bool) -> Void
    let onHoverPreviewChanged: (Double?) -> Void

    private let sliderInset: CGFloat = 10
    private var trackWidth: CGFloat { max(1, size.width - sliderInset * 2) }

    var body: some View {
        #if os(iOS) || os(macOS)
        PlayerStyledSeekSlider(clock: clock, scrubbing: $scrubbing, scrubTarget: $scrubTarget,
                               buffer: buffer, duration: duration, width: size.width,
                               accent: accent, animated: animated,
                               onScrubChanged: onScrubChanged, onEditingChanged: onEditingChanged)
            .onContinuousHover { phase in
                #if os(iOS)
                guard UIDevice.current.userInterfaceIdiom == .pad else { return }
                #endif
                guard !scrubbing else { return }
                switch phase {
                case .active(let location):
                    let ratio = min(max(0, (location.x - sliderInset) / trackWidth), 1)
                    onHoverPreviewChanged(Double(ratio))
                case .ended:
                    onHoverPreviewChanged(nil)
                }
            }
            .overlay {
                PlayerChapterMarkers(fractions: chapterFractions, trackWidth: trackWidth,
                                     sliderInset: sliderInset, height: size.height)
            }
        #else
        PlayerClockSlider(clock: clock, scrubbing: $scrubbing, scrubTarget: $scrubTarget,
                          duration: duration, onScrubChanged: onScrubChanged,
                          onEditingChanged: onEditingChanged)
            .tint(accent)
            .overlay {
                if !scrubbing {
                    PlayerBufferedBand(clock: clock, buffer: buffer, duration: duration,
                                       trackWidth: trackWidth, sliderInset: sliderInset, height: size.height)
                }
            }
            .overlay {
                PlayerChapterMarkers(fractions: chapterFractions, trackWidth: trackWidth,
                                     sliderInset: sliderInset, height: size.height)
            }
        #endif
    }
}

private struct PlayerChapterMarkers: View {
    let fractions: [Double]
    let trackWidth: CGFloat
    let sliderInset: CGFloat
    let height: CGFloat

    var body: some View {
        ForEach(fractions, id: \.self) { fraction in
            Capsule().fill(.white.opacity(0.88))
                .frame(width: 2, height: 8)
                .position(x: sliderInset + CGFloat(fraction) * trackWidth, y: height / 2)
        }
        .allowsHitTesting(false)
    }
}

#if !os(tvOS)
private struct PlayerSkipTimelineBands: View {
    let segments: [SkipSegment]
    let duration: Double
    let size: CGSize

    var body: some View {
        if duration > 0 {
            let trackWidth = max(1, size.width - 20)
            ForEach(segments) { segment in
                let start = CGFloat(segment.start / duration)
                let end = CGFloat(segment.end / duration)
                let x = 10 + start * trackWidth
                let width = max(2, (end - start) * trackWidth)
                Capsule().fill(segment.kind == .intro ? Color.cyan.opacity(VortXGlass.seekSegment)
                               : segment.kind == .recap ? Color.yellow.opacity(VortXGlass.seekSegment)
                               : segment.kind == .credits ? Color.purple.opacity(VortXGlass.seekSegment)
                               : Color.orange.opacity(VortXGlass.seekSegment))
                    .frame(width: width, height: 5)
                    .position(x: x + width / 2, y: size.height / 2)
            }
            .allowsHitTesting(false)
        }
    }
}

private struct PlayerEditedSegmentMarkers: View {
    let visible: Bool
    let duration: Double
    let start: Double
    let end: Double
    let size: CGSize

    var body: some View {
        if visible, duration > 0 {
            let trackWidth = max(1, size.width - 20)
            let x = 10 + CGFloat(start / duration) * trackWidth
            let endX = 10 + CGFloat(end / duration) * trackWidth
            let width = max(2, endX - x)
            let y = size.height / 2
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.white.opacity(0.72))
                    .frame(width: width, height: 6)
                    .position(x: x + width / 2, y: y)
                Capsule().fill(Color.white)
                    .frame(width: 3, height: 14)
                    .position(x: x, y: y)
                Capsule().fill(Color.white)
                    .frame(width: 3, height: 14)
                    .position(x: endX, y: y)
            }
            .allowsHitTesting(false)
        }
    }
}
#endif

/// GeometryReader returns this named, non-generic view, rather than exposing the complete
/// slider/buffer/chapter/skip/editor/preview type to the bottom-bar's own generic metadata.
private struct PlayerSeekTimelineTrack: View {
    let clock: TimePosClock
    @Binding var scrubbing: Bool
    @Binding var scrubTarget: Double
    let duration: Double
    let buffer: PlaybackBufferClock
    let size: CGSize
    let chapterFractions: [Double]
    let accent: Color
    let animated: Bool
    let skipSegments: [SkipSegment]
    let showSkipEditor: Bool
    let skipEditStart: Double
    let skipEditEnd: Double
    let hover: SeekHoverPreview
    let thumbnails: ScrubThumbnailsStore
    let onScrubChanged: (Double) -> Void
    let onEditingChanged: (Bool) -> Void
    let onHoverPreviewChanged: (Double?) -> Void
    let preview: (Double, CGFloat) -> AnyView

    var body: some View {
        PlayerSeekSliderSurface(clock: clock, scrubbing: $scrubbing, scrubTarget: $scrubTarget,
                                duration: duration, buffer: buffer, size: size,
                                chapterFractions: chapterFractions, accent: accent, animated: animated, onScrubChanged: onScrubChanged,
                                onEditingChanged: onEditingChanged, onHoverPreviewChanged: onHoverPreviewChanged)
            #if !os(tvOS)
            .overlay { PlayerSkipTimelineBands(segments: skipSegments, duration: duration, size: size) }
            .overlay {
                PlayerEditedSegmentMarkers(visible: showSkipEditor, duration: duration,
                                           start: skipEditStart, end: skipEditEnd, size: size)
            }
            #endif
            .overlay(alignment: .bottomLeading) {
                PlayerSeekPreviewOverlay(hover: hover, thumbnails: thumbnails, scrubbing: scrubbing,
                                         scrubTarget: scrubTarget, width: size.width, preview: preview)
            }
    }
}

/// Previous/next chapter in the skip editor. Which chapters exist depends on the playback position, so
/// this leaf follows the clock itself instead of re-rendering the player body on every tick.
private struct PlayerChapterStepButtons: View {
    @ObservedObject var clock: TimePosClock
    let boundaries: [Double]
    let seek: (Double, String) -> Void

    var body: some View {
        let previous = boundaries.last(where: { $0 < clock.position - 1.0 })
        let next = boundaries.first(where: { $0 > clock.position + 0.5 })
        HStack(spacing: 2) {
            Button {
                if let previous { seek(previous, "chapter-previous") }
            } label: {
                Image(systemName: "backward.end.fill").font(.caption)
                    .foregroundStyle(previous != nil ? .white : .white.opacity(0.3))
                    .padding(4)
            }
            .buttonStyle(.plain).disabled(previous == nil)
            .skipDBTooltip("Previous chapter")
            Button {
                if let next { seek(next, "chapter-next") }
            } label: {
                Image(systemName: "forward.end.fill").font(.caption)
                    .foregroundStyle(next != nil ? .white : .white.opacity(0.3))
                    .padding(4)
            }
            .buttonStyle(.plain).disabled(next == nil)
            .skipDBTooltip("Next chapter")
        }
        .vortxGlassControl(in: RoundedRectangle(cornerRadius: 6))
    }
}

/// The trickplay bubble above the seek bar: the only view that follows hover moves and newly decoded
/// preview frames, so neither re-renders the bottom bar or the player body.
private struct PlayerSeekPreviewOverlay: View {
    @ObservedObject var hover: SeekHoverPreview
    @ObservedObject var thumbnails: ScrubThumbnailsStore
    let scrubbing: Bool
    let scrubTarget: Double
    let width: CGFloat
    let preview: (Double, CGFloat) -> AnyView

    var body: some View {
        if scrubbing || hover.time != nil {
            preview(hover.time ?? scrubTarget, width)
        }
    }
}

/// The build-255 failure was in the OUTER bottom-bar metadata, not only the slider.
/// These non-generic view boundaries keep each toolbar button and optional editor section's
/// glass/conditional tree out of its parent's metadata. Keep transport ownership in PlayerScreen.
///
/// Player controls intentionally own their glass and shape. SwiftUI's default macOS Button style can
/// paint a rectangular native button surface around a circular/pill label; that surface is the dark
/// rectangle visible outside the control in the profile-accent screenshots. Keeping the presentation in
/// one player-only modifier makes the plain-button contract explicit without changing shared browse/TV
/// button styles or the global glass presets.
private enum PlayerControlReduceTransparencyOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private enum PlayerControlContrastOverrideKey: EnvironmentKey {
    static let defaultValue: ColorSchemeContrast? = nil
}

private extension EnvironmentValues {
    /// Testable player-only override; production callers inherit the system accessibility setting.
    var playerControlReduceTransparencyOverride: Bool? {
        get { self[PlayerControlReduceTransparencyOverrideKey.self] }
        set { self[PlayerControlReduceTransparencyOverrideKey.self] = newValue }
    }

    var playerControlContrastOverride: ColorSchemeContrast? {
        get { self[PlayerControlContrastOverrideKey.self] }
        set { self[PlayerControlContrastOverrideKey.self] = newValue }
    }
}

private struct PlayerControlSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let prominent: Bool
    let active: Bool

    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.hasGlassAncestor) private var onGlass
    @Environment(\.playerControlReduceTransparencyOverride) private var reduceTransparencyOverride
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.playerControlContrastOverride) private var contrastOverride
    @Environment(\.isEnabled) private var isEnabled
    @AppStorage(VisualEffects.glassKey) private var glassChoice = VisualEffects.auto

    private var reduceTransparency: Bool {
        reduceTransparencyOverride ?? systemReduceTransparency
    }

    private var contrast: ColorSchemeContrast { contrastOverride ?? systemContrast }

    func body(content: Content) -> some View {
        let opaque = VortXPlayerChromePolicy.requiresContrast(
            reduceTransparency: reduceTransparency, highContrast: contrast == .increased,
            glassEnabled: VisualEffects.glass(stored: glassChoice, reduced: false))
        let selected = active && isEnabled && !opaque
        let tint = selected ? VortXGlass.selectedFace(Theme.Palette.accent)
                            : Theme.Palette.accent.opacity(VortXGlass.playerControlTint)
        return content
            .foregroundStyle(selected ? Theme.Palette.onAccent : foreground)
            .vortxGlassInk(!selected)
            .background {
                if opaque {
                    shape.fill(neutral)
                } else if onGlass || (VisualEffects.reducedForAuto && glassChoice != "on") {
                    shape.fill(tint)
                } else if #available(iOS 26.0, macOS 26.0, tvOS 26.0, *) {
                    VortXGlass.liquidGlass(Color.clear, in: shape, interactive: isEnabled, tint: tint)
                } else {
                    shape.fill(.ultraThinMaterial).opacity(VortXGlass.frostOpacity)
                        .overlay { shape.fill(tint) }
                }
            }
            .overlay {
                shape.strokeBorder(border, lineWidth: active || contrast == .increased ? 2 : 0.7)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .shadow(color: .black.opacity(isEnabled ? 0.22 : 0.08), radius: 4, y: 2)
    }

    // Reserve the solid face for explicit accessibility or glass-off settings.
    private var neutral: Color { Color(.sRGB, white: 0.08, opacity: 1) }

    private var foreground: Color {
        isEnabled ? .white : .white.opacity(contrast == .increased ? 0.65 : 0.45)
    }

    private var border: LinearGradient {
        let edge = active && isEnabled ? Theme.Palette.playerGlassAccent : Color.white
        let strong = contrast == .increased || (active && isEnabled)
        return LinearGradient(colors: [edge.opacity(strong ? 1 : prominent ? 0.46 : 0.38),
                                       edge.opacity(strong ? 0.72 : 0.08),
                                       edge.opacity(strong ? 0.94 : 0.18)],
                              startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

private extension View {
    /// Player-only profile glass. Callers still decide the visual size/tap target before the modifier.
    func playerControlSurface<S: InsettableShape>(in shape: S,
                                                   prominent: Bool = false,
                                                   active: Bool = false) -> some View {
        modifier(PlayerControlSurfaceModifier(shape: shape, prominent: prominent, active: active))
    }
}

private struct PlayerUpNextCard: View {
    let nextEpisodeLabel: String?
    let creditSeconds: Int?
    let upNextRemaining: Int?
    let watchCredits: () -> Void
    let goToNextEpisode: () -> Void

    var body: some View {
        let details = VStack(alignment: .leading, spacing: 2) {
            Text("UP NEXT").font(.caption2.weight(.bold)).tracking(1).foregroundStyle(.white.opacity(0.94))
            if let label = nextEpisodeLabel {
                Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
            }
            if let seconds = creditSeconds {
                Text("Skipping credits in \(seconds)s")
                    .font(.caption).foregroundStyle(.white.opacity(0.94))
            } else if let r = upNextRemaining {
                Text("Playing in \(String(r))s").font(.caption).foregroundStyle(.white.opacity(0.94))
            }
        }
        let credits = Button(action: watchCredits) {
            Text("Watch Credits").font(.subheadline.weight(.bold)).foregroundStyle(Theme.Palette.onAccent)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .frame(minHeight: 44)
                .vortxGlassControl(in: RoundedRectangle(cornerRadius: 16, style: .continuous), active: true)
        }
        .buttonStyle(.plain)
        let play = Button(action: goToNextEpisode) {
            Label("Play Now", systemImage: "play.fill").font(.subheadline.weight(.bold))
                .foregroundStyle(Theme.Palette.onAccent)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .frame(minHeight: 44)
                .vortxGlassProminent(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)

        // Preserve complete action labels when the title, text size or language needs more room.
        let actions = HStack(spacing: 12) {
            credits
            play
        }
        .fixedSize(horizontal: true, vertical: false)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                details.frame(minWidth: 128, idealWidth: 168, maxWidth: .infinity, alignment: .leading)
                actions
            }
            VStack(alignment: .leading, spacing: 12) {
                details.frame(idealWidth: 160, maxWidth: .infinity, alignment: .leading)
                actions.frame(maxWidth: .infinity, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 10) {
                details
                credits
                play
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .vortxUpNextPanel(radius: 18)
        .frame(maxWidth: 480)
    }
}

private struct PlayerControlButton: View {
    let icon: String
    let title: String
    var active = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            #if os(iOS)
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
                .playerControlSurface(in: Circle(), active: active)
                .contentShape(Rectangle())
            #else
            HStack(spacing: 7) {
                #if os(macOS)
                Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                Text(title).font(.system(size: 16, weight: .medium))
                #else
                Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                Text(title).font(.subheadline.weight(.medium))
                #endif
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(minHeight: 44)
            .playerControlSurface(in: RoundedRectangle(cornerRadius: 11, style: .continuous), active: active)
            #endif
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

private enum PlayerSourceAvailability {
    static func hasAlternates(_ groups: [CoreStreamSourceGroup], playable: (CoreStream) -> Bool) -> Bool {
        var foundOne = false
        for group in groups {
            for stream in group.streams where playable(stream) {
                if foundOne { return true }
                foundOne = true
            }
        }
        return false
    }
}

private struct PlayerChapterInventoryOwner: Equatable {
    let engine: ObjectIdentifier
    let loadToken: PlayerLoadToken
    let itemGeneration: UInt64?
    let sourceGeneration: Int
}

private struct PlayerTransportToolbar: View {
    let speed: PlayerControlButton
    let subtitles: PlayerControlButton
    let audio: PlayerControlButton?
    let aspect: PlayerControlButton
    let quality: PlayerControlButton?
    let sources: PlayerControlButton?
    let episodes: PlayerControlButton?
    let chapters: PlayerControlButton?
    let watchParty: PlayerControlButton?
    let partyChat: PlayerControlButton?
    let grab: PlayerControlButton
    let sleep: PlayerControlButton

    #if os(iOS)
    // Size the row against the actual video pane, which can shrink when chat opens.
    // Reserve a whole slot for More only if an action would otherwise be clipped.
    static func inlineCount(width: CGFloat, count: Int) -> Int {
        guard width.isFinite, width > 0, count > 0 else { return 0 }
        if width >= CGFloat(count) * 50 - 6 { return count }
        let slots = max(1, Int((width + 6) / 50))
        return slots - 1
    }

    // The full row gets two thumb groups. A narrow pane keeps every target at 44 pt,
    // including the overflow action, before giving spare width to the middle gap.
    static func buttonGap(width: CGFloat, slots: Int) -> CGFloat {
        guard slots > 1, width.isFinite else { return 0 }
        return min(16, max(6, (width - 44 * CGFloat(slots)) / CGFloat(slots - 1)))
    }

    private var touchButtons: [PlayerControlButton] {
        [watchParty, partyChat, subtitles, audio, speed, sources, episodes, quality, chapters].compactMap { $0 }
    }
    #endif

    var body: some View {
        #if os(iOS)
        GeometryReader { bounds in
            let controls = touchButtons
            let inline = Self.inlineCount(width: bounds.size.width, count: controls.count)
            let slots = inline + (inline < controls.count ? 1 : 0)
            let split = (slots + 1) / 2
            let gap = Self.buttonGap(width: bounds.size.width, slots: slots)
            HStack(spacing: 0) {
                ForEach(controls.prefix(inline).indices, id: \.self) { index in
                    if index == split {
                        Spacer(minLength: gap)
                    } else if index > 0 {
                        Color.clear.frame(width: gap).allowsHitTesting(false)
                    }
                    controls[index]
                }
                if inline < controls.count {
                    if inline == split {
                        Spacer(minLength: gap)
                    } else if inline > 0 {
                        Color.clear.frame(width: gap).allowsHitTesting(false)
                    }
                    Menu {
                        ForEach(controls.dropFirst(inline), id: \.icon) { button in
                            Button(action: button.action) { Label(button.title, systemImage: button.icon) }
                        }
                    } label: {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 18, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .playerControlSurface(in: Circle())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(PlayerTimeChrome.control("More playback controls"))
                }
            }
            .frame(maxWidth: 880)
            .frame(maxWidth: .infinity)
        }
        .frame(height: 44)
        #else
        ViewThatFits(in: .horizontal) {
            desktopButtons
            ScrollView(.horizontal, showsIndicators: false) {
                desktopButtons.fixedSize(horizontal: true, vertical: false)
            }
            .accessibilityLabel(PlayerTimeChrome.control("Playback controls"))
            .accessibilityHint(PlayerTimeChrome.control("Scroll for more playback controls"))
        }
        #endif
    }

    #if !os(iOS)
    private var desktopButtons: some View {
        HStack(spacing: 0) {
            if let watchParty { watchParty; Spacer() }
            if let partyChat { partyChat; Spacer() }
            speed
            Spacer()
            subtitles
            if let audio { Spacer(); audio }
            Spacer()
            aspect
            if let quality { Spacer(); quality }
            if let sources { Spacer(); sources }
            if let episodes { Spacer(); episodes }
            if let chapters { Spacer(); chapters }
            Spacer()
            grab
            Spacer()
            sleep
        }
        .padding(.horizontal, 8)
    }
    #endif
}

private struct PlayerLiveIndicator: View {
    let clock: TimePosClock

    var body: some View {
    HStack(spacing: 10) {
        HStack(spacing: 7) {
            Circle().fill(.red).frame(width: 9, height: 9)
            Text("LIVE").font(.caption.weight(.heavy)).foregroundStyle(.white).tracking(1)
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        // Live position indicator (in place of the scrubber) on the shared VortX glass pill, upgrading to
        // Liquid Glass on OS 26. Background only; the red dot stays a plain fill and playback state is unchanged.
        .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.pillFillAlpha, shadow: .pill)
        Spacer()
        PlayerTimeLabel(clock: clock, showWhenPositive: true)
    }
    }
}

private struct PlayerBottomTimeline: View {
    let clock: TimePosClock
    /// The cycling time label's inputs; its own leaf observes the clock, so a tick never redraws this row.
    let readout: PlayerTimeReadout
    /// Observed here (not by PlayerScreen) so a decoded preview frame only re-renders the timeline.
    @ObservedObject var thumbnails: ScrubThumbnailsStore
    let track: (CGSize) -> PlayerSeekTimelineTrack

    private var hasThumbnail: Bool { thumbnails.image != nil }

    var body: some View {
        #if os(iOS)
        VStack(spacing: 0) {
            GeometryReader { geo in track(geo.size) }
                .frame(height: 44)
            HStack(spacing: 12) {
                PlayerTimeLabel(clock: clock)
                Spacer(minLength: 8)
                PlayerCyclingTimeLabel(clock: clock, readout: readout)
            }
            .padding(.horizontal, 10)
        }
        #else
        HStack(spacing: 12) {
            PlayerTimeLabel(clock: clock)
            GeometryReader { geo in track(geo.size) }
                #if os(macOS)
                .frame(height: 44)
                #else
                .frame(height: 24)
                #endif
                .animation(.easeOut(duration: 0.12), value: hasThumbnail)
            PlayerCyclingTimeLabel(clock: clock, readout: readout)
        }
        #endif
    }
}

/// What the cycling time label needs besides the position, which it observes itself.
private struct PlayerTimeReadout {
    let duration: Double
    /// The playback speed, so Time left and Ends at count real minutes.
    let rate: Double
    let segments: [PlayerTimeLabelCore.Segment]
    /// The seek bar's scrub state. While the viewer scrubs, Time left and Ends at count from the knob.
    let scrubbing: Binding<Bool>
    let scrubTarget: Binding<Double>
    /// A tap on the label is player input: it keeps the controls up for a full wait.
    let touched: () -> Void
}

/// The time beside the iPhone, iPad and Mac progress bar: Total, Time left or Ends at at the playback speed, with
/// the credits time beside it when a credits segment lies ahead (PlayerTimeLabelCore). It observes the playback
/// clock itself, so a position tick redraws only this leaf, and it redraws once a second only while it shows a
/// time of day, so Ends at keeps moving while the picture is paused. While the viewer scrubs it counts from the
/// knob, as the Apple TV label does. A tap or a click moves it to the next mode, kept for next time on this device.
private struct PlayerCyclingTimeLabel: View {
    @ObservedObject var clock: TimePosClock
    let readout: PlayerTimeReadout
    /// Observed here, not by the timeline row, so a drag redraws only this label.
    @Binding private var scrubbing: Bool
    @Binding private var scrubTarget: Double
    @AppStorage(PlayerTimeLabelCore.Keys.timeLabelMode) private var modeRaw = PlayerTimeLabelCore.defaultMode.rawValue

    init(clock: TimePosClock, readout: PlayerTimeReadout) {
        _clock = ObservedObject(wrappedValue: clock)
        self.readout = readout
        _scrubbing = readout.scrubbing
        _scrubTarget = readout.scrubTarget
    }

    private var mode: PlayerTimeLabelCore.Mode { PlayerTimeLabelCore.parseTimeLabelMode(modeRaw) }

    var body: some View {
        if PlayerTimeChrome.needsWallClockTick(mode: mode, showClock: false) {
            TimelineView(.periodic(from: .now, by: 1)) { context in content(now: context.date) }
        } else {
            content(now: Date())
        }
    }

    @ViewBuilder private func content(now: Date) -> some View {
        if let label = PlayerTimeChrome.deviceLabel(mode: mode, position: scrubbing ? scrubTarget : clock.position,
                                                    duration: readout.duration, rate: readout.rate,
                                                    segments: readout.segments, now: now) {
            #if os(iOS)
            HStack(spacing: 8) {
                credits(label)
                cycle(label)
            }
            #else
            VStack(alignment: .trailing, spacing: 1) {
                cycle(label)
                credits(label)
            }
            #endif
        }
    }

    private func cycle(_ label: PlayerTimeLabelCore.LabelText) -> some View {
        Button { PlayerTimeChrome.cycleMode(); readout.touched() } label: {
            Text(label.text).font(.caption.monospacedDigit()).foregroundStyle(.white)
                .vortxPlayerTimeLabelProtection()
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .help(PlayerTimeChrome.text("LABEL_HINT"))
        #endif
        .accessibilityLabel(label.accessibility)
        .accessibilityHint(PlayerTimeChrome.text("LABEL_HINT"))
    }

    @ViewBuilder private func credits(_ label: PlayerTimeLabelCore.LabelText) -> some View {
        if let credits = label.credits {
            Text(credits).font(.caption2.monospacedDigit()).foregroundStyle(.white)
                .vortxPlayerTimeLabelProtection()
                .accessibilityLabel(label.creditsAccessibility ?? credits)
        }
    }
}

/// The time of day under the player's top bar when Settings > Show clock is on, in the device's 12 or 24 hour
/// style. The controls stay up while paused, so the paused picture shows it too. Redraws at each new minute.
private struct PlayerClockReadout: View {
    var body: some View {
        TimelineView(.everyMinute) { context in
            let clock = PlayerTimeChrome.deviceClock(now: context.date)
            Text(clock.text).font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
                .vortxPlayerTimeLabelProtection()
                .accessibilityLabel(clock.accessibility)
        }
    }
}

/// The speed a press and hold plays at, shown at the top of the picture while the hold lasts.
private struct PlayerHoldSpeedPill: View {
    let hold: PlayerHoldSpeed

    var body: some View {
        Label(hold.pill.text, systemImage: "forward.fill")
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .vortxGlassInk().vortxGlassToast(in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(hold.pill.accessibility)
    }
}

/// Delayed, local erasure is restricted to the three skip-editor sections. A closure prevents
/// constructing a hidden editor, and each section resolves its own metadata independently.
private struct PlayerSkipEditorSection: View {
    let content: () -> AnyView
    var body: some View { content() }
}

private struct PlayerSkipEditorLayout: View {
    let typeControls: () -> AnyView
    let timeControls: () -> AnyView
    let actions: () -> AnyView
    let note: String?
    let error: String?

    var body: some View {
        VStack(spacing: 6) {
            #if os(iOS)
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 12) {
                    PlayerSkipEditorSection(content: typeControls)
                    PlayerSkipEditorSection(content: timeControls)
                    PlayerSkipEditorSection(content: actions)
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: 44)
            }
            #else
            HStack(spacing: 8) {
                PlayerSkipEditorSection(content: typeControls)
                Spacer()
                PlayerSkipEditorSection(content: timeControls)
                Spacer()
                PlayerSkipEditorSection(content: actions)
            }
            #endif
            if let note {
                Text(note).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error).font(.caption2).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .vortxGlass(in: RoundedRectangle(cornerRadius: 10, style: .continuous),
                    fillAlpha: VortXGlass.pillFillAlpha, shadow: .pill)
        .padding(.horizontal, 8)
    }
}

/// The chrome stays mounted when faded, so its measured height is available before the pointer reveals it.
private struct PlayerBottomBarHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private enum PlayerSkipChromePolicy {
    static func showsPrompt(controlsVisible: Bool, sharesChrome: Bool) -> Bool {
        sharesChrome || !controlsVisible
    }

    // Moving the Mac pointer reveals the bar. Reserve its measured height even
    // while it is faded so that Skip stays under the pointer through the click.
    static func bottomPadding(sharesChrome: Bool, chromeHeight: Double) -> Double {
        guard sharesChrome, chromeHeight.isFinite else { return 40 }
        return max(40, chromeHeight + 12)
    }
}

private struct PlayerBottomBarLayout: View {
    let isLive: Bool
    let live: PlayerLiveIndicator
    let timeline: PlayerBottomTimeline
    let editor: PlayerSkipEditorLayout?
    let toolbar: PlayerTransportToolbar

    var body: some View {
        #if os(iOS)
        VStack(spacing: 10) {
            if isLive { live } else { timeline }
            if let editor { editor }
            toolbar
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
        #else
        VStack(spacing: 14) {
            if isLive { live } else { timeline }
            if let editor { editor }
            toolbar
        }
        .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 12)
        .vortxPlayerBottomBackplate()
        .padding(.horizontal, 16).padding(.bottom, 16)
        #endif
    }
}

/// Pinch is a mode change for this picture only. It never rewrites the saved aspect setting.
/// Recognizer samples are cumulative from contact, not deltas from the preceding sample.
private struct PlayerVideoSizeGesturePolicy<Owner: Equatable> {
    private var owner: Owner?
    private var committed: CGFloat = 1
    private var active = false

    mutating func begin(for owner: Owner) {
        if self.owner != owner { committed = 1 }
        self.owner = owner
        active = true
    }

    mutating func update(_ scale: CGFloat, for owner: Owner, commit: Bool = false) -> CGFloat? {
        guard active, self.owner == owner, scale.isFinite, scale > 0 else { return nil }
        let next = min(3, max(1, committed * scale))
        if commit { committed = next; active = false }
        return next
    }

    mutating func cancel() -> (owner: Owner, scale: CGFloat)? {
        guard active, let owner else { return nil }
        active = false
        return (owner, committed)
    }
}

private enum PlayerPictureAdjustment {
    enum Side { case brightness, volume }

    static func side(x: Double, width: Double, dx: Double, dy: Double) -> Side? {
        guard width.isFinite, width > 0, dx.isFinite, dy.isFinite, abs(dy) >= 10,
              abs(dy) > abs(dx) * 1.5, x >= 24, x <= width - 24, abs(x - width / 2) > 16 else { return nil }
        return x < width / 2 ? .brightness : .volume
    }

    static func level(_ side: Side, from start: Double, dy: Double, height: Double) -> Double? {
        guard (0...1).contains(start), height.isFinite, height > 0, dy.isFinite else { return nil }
        return min(1, max(side == .brightness ? 0.05 : 0, start - dy / height))
    }

    static func pointerStep(dx: Double, dy: Double) -> Int? {
        guard dx.isFinite, dy.isFinite, abs(dy) >= 1, abs(dy) > abs(dx) * 1.5 else { return nil }
        return dy < 0 ? 1 : -1
    }
}

private struct PlayerBrightnessLease {
    private var original: Double?
    private var last: Double?

    mutating func record(previous: Double, applied: Double) {
        if last != previous { original = previous }
        last = applied
    }

    mutating func takeRestore(current: Double) -> Double? {
        defer { self = Self() }
        return current == last ? original : nil
    }
}

private struct PlayerMomentaryKey {
    private var held: UInt16?

    mutating func press(_ code: UInt16, repeating: Bool, start: () -> Bool) -> Bool {
        if let held { return held == code }
        guard !repeating, start() else { return false }
        held = code
        return true
    }

    mutating func release(_ code: UInt16? = nil) -> Bool {
        guard let held, code == nil || code == held else { return false }
        self.held = nil
        return true
    }
}

/// An exclusive recognizer prevents a completed pinch from also toggling controls. It lives below
/// the chrome, so slider drags and control taps retain their own independent targets.
private struct PlayerVideoTouchPolicy<TouchID: Hashable> {
    private(set) var cycle: UInt64 = 0
    private var activeTouches: Set<TouchID> = []
    private var multiTouchOwned = false
    private var holdOwned = false
    private var swipeOwned = false
    private var tapDelivered = false
    private var pinchDelivered = false
    private(set) var pinchInterrupted = false

    mutating func began(_ touches: Set<TouchID>) -> UInt64 {
        guard !touches.isEmpty else { return cycle }
        if activeTouches.isEmpty {
            cycle &+= 1
            multiTouchOwned = false
            holdOwned = false
            swipeOwned = false
            tapDelivered = false
            pinchDelivered = false
            pinchInterrupted = false
        } else if multiTouchOwned {
            pinchInterrupted = true
        }
        activeTouches.formUnion(touches)
        if activeTouches.count > 2 { pinchInterrupted = true }
        if activeTouches.count > 1 { multiTouchOwned = true }
        return cycle
    }

    mutating func finished(_ touches: Set<TouchID>) {
        activeTouches.subtract(touches)
        // Keep ownership through the ended/cancelled delivery order. Only a NEW touch
        // cycle may reset it; a failed pinch must not strand the next ordinary tap.
    }

    mutating func claimSwipe() -> UInt64? {
        guard activeTouches.count == 1, !multiTouchOwned, !holdOwned, !swipeOwned else { return nil }
        swipeOwned = true
        return cycle
    }

    func ownsSwipe(_ expected: UInt64) -> Bool {
        cycle == expected && swipeOwned && !multiTouchOwned && !holdOwned
    }

    mutating func claimPinch() -> UInt64? {
        guard cycle != 0, !swipeOwned, !pinchInterrupted else { return nil }
        multiTouchOwned = true
        return cycle
    }

    mutating func consumePinch(_ expectedCycle: UInt64) -> Bool {
        guard expectedCycle == cycle, multiTouchOwned, !pinchDelivered, !pinchInterrupted else { return false }
        pinchDelivered = true
        return true
    }

    /// Press and hold for speed: only one finger still down may hold, and the hold owns its cycle so letting go
    /// is never also a tap that toggles the controls.
    mutating func claimHold() -> UInt64? {
        guard cycle != 0, activeTouches.count == 1, !multiTouchOwned, !swipeOwned else { return nil }
        holdOwned = true
        return cycle
    }

    /// The player turned the hold down (it already plays at the hold speed, say), so the press gives its cycle
    /// back and letting go is still the tap that toggles the controls. A release from an older cycle does nothing.
    mutating func releaseHold(_ expectedCycle: UInt64) {
        guard expectedCycle == cycle else { return }
        holdOwned = false
    }

    mutating func consumeTap(_ expectedCycle: UInt64) -> Bool {
        guard cycle != 0, expectedCycle == cycle, !multiTouchOwned, !holdOwned, !swipeOwned, !tapDelivered else { return false }
        tapDelivered = true
        return true
    }

    mutating func invalidate() {
        cycle &+= 1
        activeTouches.removeAll()
        multiTouchOwned = true
        holdOwned = true
        tapDelivered = true
        pinchDelivered = true
    }
}

#if os(iOS)
@MainActor private struct PlayerKeyboardShortcuts: ViewModifier {
    let handle: @MainActor (PlayerKeyboardAction, Bool) -> Bool
    @FocusState private var videoFocused: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content
                .focusable(interactions: .edit)
                .focused($videoFocused)
                .defaultFocus($videoFocused, true)
                .focusEffectDisabled()
                .onKeyPress(phases: [.down, .repeat]) { press in
                    let modifiers: EventModifiers = [.command, .option, .control, .shift]
                    guard press.modifiers.intersection(modifiers).isEmpty else { return .ignored }
                    let action: PlayerKeyboardAction?
                    switch press.key {
                    case .leftArrow: action = .seekBackward
                    case .rightArrow: action = .seekForward
                    case .upArrow: action = .volumeUp
                    case .downArrow: action = .volumeDown
                    case .escape: action = .back
                    case .space: action = .playPause
                    default: action = PlayerKeyboardAction(character: press.characters)
                    }
                    guard let action else { return .ignored }
                    return handle(action, press.phase == .repeat) ? .handled : .ignored
                }
        } else {
            content
        }
    }
}

/// A native retry can retain its logical load token and install a different AVPlayerItem.
private struct PlayerPictureZoomOwner: Equatable {
    let engine: ObjectIdentifier
    let token: PlayerLoadToken
    let mount: UInt64
    let captionRevision: UInt64
    let aspectRevision: UInt64
}

@MainActor private struct PlayerVideoInteractionSurface: UIViewRepresentable {
    let locked: Bool
    let pinchEnabled: Bool
    /// Press and hold for speed is listened for only where a hold can start (PlayerHoldSpeed.Conditions).
    let holdEnabled: Bool
    let inputOwner: PlayerLoadToken?
    let swipes: Bool
    let volume: Double?
    let pointerSeekEnabled: Bool
    let adjust: (PlayerLoadToken, PlayerPictureAdjustment.Side, UIScreen, Double) -> Void
    let seek: (PlayerLoadToken, Int) -> Void
    let onTap: () -> Void
    let zoomOwner: PlayerPictureZoomOwner?
    let onPinch: (PlayerPictureZoomOwner, CGFloat, Bool) -> Bool
    /// A hold is due; the player decides the speeds. Returns false when the player turned the hold down, so
    /// the press stays a tap.
    let onHoldBegan: () -> Bool
    let onHoldEnded: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isMultipleTouchEnabled = true
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.numberOfTapsRequired = 1
        tap.numberOfTouchesRequired = 1
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinched(_:)))
        // Press and hold: the same wait and wobble allowance as the web player. A finger, a pencil or the iPad
        // pointer's click and hold all count.
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = PlayerHoldSpeed.pressSeconds
        hold.allowableMovement = PlayerHoldSpeed.allowedMovement
        hold.numberOfTouchesRequired = 1
        hold.allowedTouchTypes = [UITouch.TouchType.direct, UITouch.TouchType.pencil, UITouch.TouchType.indirectPointer]
            .map { NSNumber(value: $0.rawValue) }
        let swipe = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.swiped(_:)))
        swipe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        swipe.maximumNumberOfTouches = 1
        let wheel = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.scrolled(_:)))
        wheel.allowedTouchTypes = []
        wheel.allowedScrollTypesMask = .all
        for recognizer in [tap as UIGestureRecognizer, pinch, hold, swipe, wheel] {
            recognizer.delegate = context.coordinator
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            view.addGestureRecognizer(recognizer)
        }
        context.coordinator.tap = tap
        context.coordinator.pinch = pinch
        context.coordinator.hold = hold
        context.coordinator.swipe = swipe
        context.coordinator.wheel = wheel
        context.coordinator.picture = view
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.cancelTouches),
            name: UIApplication.willResignActiveNotification, object: nil)
        view.began = { [weak coordinator = context.coordinator] touches in
            guard let coordinator else { return }
            coordinator.tapCycle = coordinator.ownership.began(touches)
            if coordinator.ownership.pinchInterrupted { coordinator.cancelPinch() }
            if coordinator.adjustment != nil { coordinator.cancelAdjustment() }
        }
        view.finished = { [weak coordinator = context.coordinator] touches in
            coordinator?.ownership.finished(touches)
        }
        view.activate = { [weak coordinator = context.coordinator] in
            guard let coordinator, coordinator.attached else { return false }
            coordinator.onTap()
            return true
        }
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        // A new playback owner or manual aspect choice retires the old contacts. The aspect
        // selection has already reset the engine, so never replay a pending preview over it.
        let coordinator = context.coordinator
        if coordinator.zoomOwner != zoomOwner {
            coordinator.zoom = .init()
            coordinator.zoomOwner = zoomOwner
            coordinator.cancelPinch()
        } else if coordinator.inputOwner != inputOwner || !pinchEnabled || locked {
            coordinator.cancelPinch()
        }
        coordinator.onTap = onTap
        coordinator.onPinch = onPinch
        coordinator.onHoldBegan = onHoldBegan
        coordinator.onHoldEnded = onHoldEnded
        coordinator.locked = locked
        coordinator.pinchEnabled = pinchEnabled
        coordinator.attached = true
        coordinator.pinch?.isEnabled = pinchEnabled && !locked
        // Turning the hold off mid press (a pause, a menu) cancels it, which ends the hold and restores the speed.
        coordinator.hold?.isEnabled = holdEnabled && !locked
        if coordinator.inputOwner != inputOwner || locked ||
            (coordinator.adjustment != nil && (!swipes || coordinator.volume != volume)) ||
            (coordinator.wheelOwner != nil && !pointerSeekEnabled) {
            coordinator.cancelAdjustment()
        }
        coordinator.inputOwner = inputOwner
        coordinator.volume = volume
        coordinator.adjust = adjust
        coordinator.seek = seek
        coordinator.swipe?.isEnabled = swipes && inputOwner != nil && !locked
        coordinator.wheel?.isEnabled = pointerSeekEnabled && inputOwner != nil && !locked &&
            UIDevice.current.userInterfaceIdiom == .pad
        view.isAccessibilityElement = true
        view.accessibilityTraits = .button
        view.accessibilityLabel = locked ? PlayerTimeChrome.control("Unlock player controls") : PlayerTimeChrome.control("Show player controls")
    }

    static func dismantleUIView(_ view: TouchView, coordinator: Coordinator) {
        coordinator.attached = false
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.cancelAdjustment()
        coordinator.adjust = nil
        coordinator.seek = nil
        coordinator.ownership.invalidate()
        coordinator.cancelPinch()
        if coordinator.holdCycle != nil { coordinator.onHoldEnded() }
        coordinator.holdCycle = nil
        coordinator.onTap = {}
        coordinator.onPinch = { _, _, _ in false }
        coordinator.onHoldBegan = { false }
        coordinator.onHoldEnded = {}
        view.began = nil
        view.finished = nil
        view.activate = nil
    }

    @MainActor final class TouchView: UIView {
        var began: ((Set<ObjectIdentifier>) -> Void)?
        var finished: ((Set<ObjectIdentifier>) -> Void)?
        var activate: (() -> Bool)?
        private var feedback: UILabel?

        func showAdjustment(_ text: String?) {
            guard let text else { feedback?.removeFromSuperview(); feedback = nil; return }
            if feedback == nil {
                let label = UILabel()
                label.textColor = .white
                let opaque = !VisualEffects.glassEnabled || UIAccessibility.isReduceTransparencyEnabled
                    || UIAccessibility.isDarkerSystemColorsEnabled
                label.backgroundColor = opaque ? .black : VortXGlass.fillUIColor(VortXGlass.normalTint)
                label.shadowColor = .black
                label.shadowOffset = CGSize(width: 0, height: 1)
                label.layer.cornerRadius = 10
                label.clipsToBounds = true
                label.font = .preferredFont(forTextStyle: .headline)
                label.translatesAutoresizingMaskIntoConstraints = false
                addSubview(label)
                NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: centerXAnchor),
                                             label.centerYAnchor.constraint(equalTo: centerYAnchor)])
                feedback = label
            }
            feedback?.text = text
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            began?(Set(touches.map(ObjectIdentifier.init)))
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            finished?(Set(touches.map(ObjectIdentifier.init)))
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            finished?(Set(touches.map(ObjectIdentifier.init)))
        }
        override func accessibilityActivate() -> Bool { activate?() ?? false }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var ownership = PlayerVideoTouchPolicy<ObjectIdentifier>()
        var tapCycle: UInt64 = 0
        var pinchCycle: UInt64?
        var holdCycle: UInt64?
        weak var tap: UITapGestureRecognizer?
        weak var pinch: UIPinchGestureRecognizer?
        weak var hold: UILongPressGestureRecognizer?
        var attached = false
        var locked = false
        var pinchEnabled = false
        var onTap: () -> Void = {}
        var zoom = PlayerVideoSizeGesturePolicy<PlayerPictureZoomOwner>()
        var zoomOwner: PlayerPictureZoomOwner?
        var onPinch: (PlayerPictureZoomOwner, CGFloat, Bool) -> Bool = { _, _, _ in false }
        var onHoldBegan: () -> Bool = { false }
        var onHoldEnded: () -> Void = {}

        weak var swipe: UIPanGestureRecognizer?
        weak var wheel: UIPanGestureRecognizer?
        weak var picture: TouchView?
        var inputOwner: PlayerLoadToken?
        var volume: Double?
        var adjust: ((PlayerLoadToken, PlayerPictureAdjustment.Side, UIScreen, Double) -> Void)?
        var seek: ((PlayerLoadToken, Int) -> Void)?
        var adjustment: (cycle: UInt64, side: PlayerPictureAdjustment.Side, start: Double, screen: UIScreen)?
        var wheelOwner: PlayerLoadToken?

        private var activeScreen: UIScreen? {
            guard attached, !locked, !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning,
                  let window = picture?.window, window.isKeyWindow, let scene = window.windowScene,
                  scene.activationState == .foregroundActive else { return nil }
            return scene.screen
        }

        @objc func cancelTouches() {
            cancelPinch()
            cancelAdjustment()
        }

        func cancelAdjustment() {
            adjustment = nil
            wheelOwner = nil
            picture?.showAdjustment(nil)
        }

        @objc func swiped(_ recognizer: UIPanGestureRecognizer) {
            guard recognizer.isEnabled, let owner = inputOwner, let view = picture, let screen = activeScreen,
                  recognizer.state == .began || recognizer.state == .changed || recognizer.state == .ended
            else { cancelAdjustment(); return }
            let delta = recognizer.translation(in: view)
            if recognizer.state == .began {
                let x = recognizer.location(in: view).x - delta.x
                guard let side = PlayerPictureAdjustment.side(x: Double(x), width: Double(view.bounds.width),
                                                              dx: Double(delta.x), dy: Double(delta.y)),
                      let start = side == .brightness ? Double(screen.brightness) : volume,
                      let cycle = ownership.claimSwipe() else { return }
                adjustment = (cycle, side, start, screen)
            }
            guard let drag = adjustment, drag.screen === screen, ownership.ownsSwipe(drag.cycle),
                  let level = PlayerPictureAdjustment.level(drag.side, from: drag.start, dy: Double(delta.y),
                                                             height: Double(view.bounds.height))
            else { cancelAdjustment(); return }
            if recognizer.state == .ended {
                cancelAdjustment()
                guard drag.side != .brightness || drag.start == Double(screen.brightness) else { return }
                adjust?(owner, drag.side, screen, level)
            } else {
                let label = drag.side == .brightness ? String(localized: "Brightness") : String(localized: "Player volume")
                view.showAdjustment("  \(label)  \(Int((level * 100).rounded()))%  ")
            }
        }

        @objc func scrolled(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began:
                wheelOwner = activeScreen != nil && adjustment == nil ? inputOwner : nil
            case .ended:
                defer { wheelOwner = nil }
                let delta = recognizer.translation(in: picture)
                guard recognizer.isEnabled, activeScreen != nil, let wheelOwner, wheelOwner == inputOwner,
                      let step = PlayerPictureAdjustment.pointerStep(dx: Double(delta.x), dy: Double(delta.y)) else { return }
                seek?(wheelOwner, step)
            case .failed, .cancelled: wheelOwner = nil
            default: break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Scrolling has no finger or button contact. A direct drag must never seek.
            gestureRecognizer !== wheel
        }

        /// The picture recognizers run side by side; the touch policy, not a failure dependency, decides which
        /// one acts for a touch cycle.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            let mine: [UIGestureRecognizer?] = [tap, pinch, hold, swipe]
            return mine.contains { $0 === gestureRecognizer } && mine.contains { $0 === other }
        }

        @objc func held(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard attached, !locked else { return }
                guard let cycle = ownership.claimHold() else { return }
                if onHoldBegan() {
                    holdCycle = cycle
                } else {
                    ownership.releaseHold(cycle)
                }
            case .ended, .cancelled, .failed:
                guard holdCycle != nil else { return }
                holdCycle = nil // The cycle stays owned: letting go is not a tap.
                onHoldEnded()
            default:
                break
            }
        }

        @objc func tapped(_ recognizer: UITapGestureRecognizer) {
            guard attached, recognizer.state == .ended, ownership.consumeTap(tapCycle) else { return }
            onTap() // The current caller chooses toggle versus locked unlock-chip behavior.
        }

        func cancelPinch() {
            guard pinchCycle != nil else { return }
            pinchCycle = nil
            if let before = zoom.cancel() { _ = onPinch(before.owner, before.scale, true) }
            picture?.showAdjustment(nil)
        }

        private func updateZoom(_ recognizer: UIPinchGestureRecognizer, commit: Bool) {
            guard attached, pinchEnabled, !locked, let pinchCycle, pinchCycle == ownership.cycle,
                  let owner = zoomOwner, owner.token == inputOwner, activeScreen != nil,
                  commit || recognizer.numberOfTouches == 2,
                  let scale = zoom.update(recognizer.scale, for: owner),
                  onPinch(owner, scale, false) else { cancelPinch(); return }
            if commit {
                _ = zoom.update(recognizer.scale, for: owner, commit: true)
                self.pinchCycle = nil
                picture?.showAdjustment(nil)
            } else {
                picture?.showAdjustment("\(Int((scale * 100).rounded()))%")
            }
        }

        @objc func pinched(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard recognizer.numberOfTouches == 2, let owner = zoomOwner, owner.token == inputOwner else { return }
                pinchCycle = ownership.claimPinch()
                guard pinchCycle != nil else { return }
                zoom.begin(for: owner)
                updateZoom(recognizer, commit: false)
            case .changed:
                updateZoom(recognizer, commit: false)
            case .ended:
                guard let pinchCycle, ownership.consumePinch(pinchCycle) else { cancelPinch(); return }
                updateZoom(recognizer, commit: true)
            case .cancelled, .failed:
                cancelPinch()
            default:
                break
            }
        }
    }
}

#endif

#if os(macOS)
/// AppKit can dispatch keys directly to the renderer. A local monitor sees them first, but
/// only the key window containing this mounted player may drive it.
@MainActor private struct MacPlayerKeyboardShortcuts: NSViewRepresentable {
    let handle: @MainActor (PlayerKeyboardAction, Bool) -> Bool

    let holdOwner: PlayerLoadToken?
    let onHoldBegan: () -> Bool
    let onHoldEnded: () -> Void

    func makeNSView(context: Context) -> ShortcutView { ShortcutView() }

    func updateNSView(_ view: ShortcutView, context: Context) {
        if view.owner != holdOwner { view.cancelHold(deferred: true) }
        view.owner = holdOwner
        view.begin = onHoldBegan
        view.end = onHoldEnded
        view.handle = handle
    }

    static func dismantleNSView(_ view: ShortcutView, coordinator: ()) {
        view.retire()
    }

    final class ShortcutView: NSView {
        var handle: ((PlayerKeyboardAction, Bool) -> Bool)?
        var owner: PlayerLoadToken?
        var begin: (() -> Bool)?
        var end: (() -> Void)?
        private var momentary = PlayerMomentaryKey()
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard let window else { return }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(lostFocus), name: NSWindow.didResignKeyNotification, object: window)
            center.addObserver(self, selector: #selector(lostFocus), name: NSApplication.didResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(lostFocus), name: NSMenu.didBeginTrackingNotification, object: nil)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self else { return event }
                // Release by physical key even if the keyboard layout, modifiers or focus changed.
                if event.type == .keyUp {
                    guard self.momentary.release(event.keyCode) else { return event }
                    self.end?()
                    return nil
                }
                guard let window = self.window, window.isKeyWindow, event.window === window,
                      !(window.firstResponder is NSText), !(window.firstResponder is NSTextField) else { return event }
                if self.owner != nil, event.charactersIgnoringModifiers?.lowercased() == "h",
                   event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                   let begin = self.begin, self.momentary.press(event.keyCode, repeating: event.isARepeat, start: begin) {
                    return nil
                }
                guard let action = Self.action(for: event),
                      self.handle?(action, event.isARepeat) == true else { return event }
                return nil
            }
        }

        @objc private func lostFocus() { cancelHold(deferred: false) }

        func cancelHold(deferred: Bool) {
            guard momentary.release(), let end else { return }
            if deferred { Task { @MainActor in end() } } else { end() }
        }

        func retire() {
            removeMonitor()
            handle = nil
            begin = nil
            end = nil
        }

        private func removeMonitor() {
            cancelHold(deferred: true)
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private static func action(for event: NSEvent) -> PlayerKeyboardAction? {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let characters = event.charactersIgnoringModifiers ?? ""
            if modifiers == .command, characters == "." { return .back }
            if modifiers == [.command, .control], characters.lowercased() == "f" { return .fullScreen }
            guard modifiers.isEmpty else { return nil }
            // AppKit virtual key codes for Space, Escape and the four arrow keys.
            switch event.keyCode {
            case 49: return .playPause
            case 53: return .back
            case 123: return .seekBackward
            case 124: return .seekForward
            case 125: return .volumeDown
            case 126: return .volumeUp
            default: return PlayerKeyboardAction(character: characters)
            }
        }
    }
}

/// The Mac picture under the controls. A click shows or hides the controls as before; a press kept still for the
/// hold wait plays at the hold speed until the mouse button comes up (PlayerPressTracker). The press is only
/// timed where a hold can start; elsewhere every click is a click, however long.
@MainActor private struct MacPlayerPressSurface: View {
    let holdEnabled: Bool
    let onTap: () -> Void
    /// Returns false when the player turned the hold down, so the press stays a click.
    let onHoldBegan: () -> Bool
    let onHoldEnded: () -> Void
    @State private var tracker = PlayerPressTracker()
    /// The mouse button is down. Stays set through a cancelled hold, so the rest of that press is not a new one.
    @State private var pressed = false
    @State private var holdTimer: Task<Void, Never>?

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !pressed { pressed = true; pressBegan() }
                    tracker.dragged(distance: Double(hypot(value.translation.width, value.translation.height)))
                }
                .onEnded { _ in pressEnded() })
            .onValueChange(of: holdEnabled) { enabled in
                if !enabled { cancelHold() }
            }
            .onDisappear { cancelHold() }
    }

    private func pressBegan() {
        let press = tracker.down()
        guard holdEnabled else { return }
        holdTimer = Task { @MainActor in
            try? await Task.sleep(for: .seconds(PlayerHoldSpeed.pressSeconds))
            guard !Task.isCancelled, tracker.holdDue(press), onHoldBegan() else { return }
            tracker.holdStarted()
        }
    }

    private func pressEnded() {
        pressed = false
        holdTimer?.cancel()
        holdTimer = nil
        switch tracker.up() {
        case .tap: onTap()
        case .holdEnded: onHoldEnded()
        case .nothing: break
        }
    }

    /// A pause, a menu or the picture going away ends a hold at once and puts the speed back. The rest of that
    /// press does nothing, not even a click.
    private func cancelHold() {
        holdTimer?.cancel()
        holdTimer = nil
        if tracker.cancel() { onHoldEnded() }
    }
}

/// Scroll over the Mac picture or the bar to seek by the skip step: up is forward, a wheel notch is one step, and
/// a trackpad has to travel a little before each step (PlayerWheelSeek). The coasting that follows a trackpad
/// flick is ignored, so one flick never runs away, and a scroll over a list or a panel scrolls that list.
@MainActor private struct MacPlayerWheelSeek: NSViewRepresentable {
    let enabled: Bool
    /// Seek one step forward (1) or back (-1). Returns whether the player took it.
    let seek: @MainActor (Int) -> Bool

    func makeNSView(context: Context) -> WheelView {
        let view = WheelView()
        update(view)
        return view
    }

    func updateNSView(_ view: WheelView, context: Context) { update(view) }

    static func dismantleNSView(_ view: WheelView, coordinator: ()) { view.retire() }

    private func update(_ view: WheelView) {
        view.enabled = enabled
        view.seek = seek
        if !enabled { view.reset() }
    }

    final class WheelView: NSView {
        var enabled = false
        var seek: ((Int) -> Bool)?
        private var wheel = PlayerWheelSeek()
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.enabled, let window = self.window, event.window === window,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)),
                      event.momentumPhase.isEmpty,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                      abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
                      !Self.overScrollView(event, in: window) else { return event }
                let step = self.wheel.step(scrollingDeltaY: Double(event.scrollingDeltaY),
                                           precise: event.hasPreciseScrollingDeltas)
                guard step != 0 else { return nil }
                return self.seek?(step) == true ? nil : event
            }
        }

        func reset() { wheel = PlayerWheelSeek() }

        func retire() {
            seek = nil
            enabled = false
            removeMonitor()
        }

        private func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// A scroll that lands on a list or any other scrolling view belongs to it, not to the seek.
        private static func overScrollView(_ event: NSEvent, in window: NSWindow) -> Bool {
            var view = window.contentView?.hitTest(event.locationInWindow)
            while let current = view {
                if current is NSScrollView { return true }
                view = current.superview
            }
            return false
        }
    }
}
#endif

private struct PlayerSizeModeFeedback: View {
    let title: String
    let clear: () -> Void

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.medium)).foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .vortxGlassInk().vortxGlassToast(in: Capsule())
            .allowsHitTesting(false)
            .task(id: title) {
                try? await Task.sleep(for: .seconds(1.6))
                guard !Task.isCancelled else { return }
                clear()
            }
    }
}


private struct PlayerTouchIconButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
                .playerControlSurface(in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct PlayerTouchAspectButton: View {
    let mode: String
    let toggle: () -> Void
    let select: (String) -> Void
    private var title: String { mode == "fill" ? "Fill" : mode == "stretch" ? "Stretch" : "Fit" }

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "aspectratio")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
                .playerControlSurface(in: Circle(), active: mode != "original")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Video size: \(title)")
        .accessibilityHint("Double tap to toggle Fit and Fill. More options includes all aspect modes.")
        .contextMenu {
            Button("Fit") { select("original") }
            Button("Fill") { select("fill") }
            Button("Stretch") { select("stretch") }
        }
    }
}

private struct PlayerTouchOptionAction: Identifiable {
    let id: String
    let title: String
    let icon: String
    let action: () -> Void
}

private struct PlayerTouchOptionsPanel: View {
    let actions: [PlayerTouchOptionAction]
    let volume: () -> AnyView
    let routePicker: () -> AnyView
    let dismiss: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Player options").font(.headline)
                    Spacer()
                    PlayerTouchIconButton(icon: "xmark", label: PlayerTimeChrome.control("Close options"), action: dismiss)
                }
                Text("Volume").font(.caption).foregroundStyle(.secondary)
                volume()
                    .frame(maxWidth: .infinity, minHeight: 44)
                routePicker()
                Divider()
                ForEach(actions) { item in
                    Button {
                        dismiss()
                        item.action()
                    } label: {
                        Label(item.title, systemImage: item.icon)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
        }
        .frame(width: 300)
        .frame(idealHeight: 380, maxHeight: 380)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }
}

private struct PlayerTouchOptionsButton: View {
    @Binding var presented: Bool
    let content: () -> PlayerTouchOptionsPanel
    let onVisibilityChanged: (Bool) -> Void

    var body: some View {
        PlayerTouchIconButton(icon: "ellipsis", label: PlayerTimeChrome.control("More player options")) { presented = true }
            .popover(isPresented: $presented, arrowEdge: .top) {
                #if os(iOS)
                if #available(iOS 16.4, *) {
                    content().vortxDialogSurface().presentationCompactAdaptation(.popover)
                } else {
                    content()
                }
                #else
                content()
                #endif
            }
            .onValueChange(of: presented, perform: onVisibilityChanged)
    }
}

private struct PlayerTouchHeader: View {
    let title: String
    let metadataPills: [PlaybackMetadataPill]
    let close: PlayerTouchIconButton
    let pictureInPicture: () -> AnyView
    let aspect: PlayerTouchAspectButton
    let fullscreen: PlayerTouchIconButton
    let options: PlayerTouchOptionsButton

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { bounds in
                HStack(spacing: bounds.size.width < 300 ? 4 : 6) {
                    close
                    Spacer(minLength: 0)
                    pictureInPicture()
                    // The options menu also offers all aspect modes in a narrow chat split.
                    if bounds.size.width >= 288 { aspect }
                    fullscreen
                    options
                }
            }
            .frame(height: 44)
            if !title.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline.weight(.semibold)).lineLimit(1)
                    if !metadataPills.isEmpty {
                        PlaybackMetadataPills(pills: metadataPills)
                            .font(.caption).foregroundStyle(.white.opacity(0.65))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 16).padding(.top, 4)
    }
}

private struct PlayerTouchTransport: View {
    let paused: Bool
    let live: Bool
    let seekStep: String
    let previous: PlayerTouchIconButton?
    let next: PlayerTouchIconButton?
    let backward: () -> Void
    let forward: () -> Void
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 12) {
                if let previous { previous }
                if !live {
                    PlayerTouchIconButton(icon: "gobackward.\(seekStep)", label: PlayerTimeChrome.seek(-(Double(seekStep) ?? 10)), action: backward)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: toggle) {
                Image(systemName: paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 32, weight: .semibold))
                    .frame(width: 64, height: 64)
                    .playerControlSurface(in: Circle(), prominent: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(paused ? PlayerTimeChrome.control("Play") : PlayerTimeChrome.control("Pause"))

            HStack(spacing: 12) {
                if !live {
                    PlayerTouchIconButton(icon: "goforward.\(seekStep)", label: PlayerTimeChrome.seek(Double(seekStep) ?? 10), action: forward)
                }
                if let next { next }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(maxWidth: 820)
        .padding(.horizontal, 10)
    }
}

/// One provider refresh belongs to one native-debrid mount.  A requested engine change joins that refresh
/// instead of constructing a new surface from the expired signed URL that triggered it.
private struct NativeDebridFreshLinkRecoveryState: Equatable {
    struct Completion: Equatable {
        let requestedEngine: Bool?
    }

    private(set) var freshLinkUsed = false
    private(set) var freshLinkInFlight = false
    private(set) var requestedEngine: Bool?
    private(set) var activeGeneration: UInt64?
    private(set) var activeLoadToken: PlayerLoadToken?
    private var nextGeneration: UInt64 = 0

    mutating func beginFreshLink(
        requestedEngine: Bool? = nil,
        loadToken: PlayerLoadToken
    ) -> UInt64? {
        guard !freshLinkUsed, !freshLinkInFlight else { return nil }
        nextGeneration &+= 1
        freshLinkUsed = true
        freshLinkInFlight = true
        self.requestedEngine = requestedEngine
        activeGeneration = nextGeneration
        activeLoadToken = loadToken
        return nextGeneration
    }

    mutating func joinEngineSwitch(_ engine: Bool) -> Bool {
        guard freshLinkInFlight else { return false }
        requestedEngine = engine
        return true
    }

    mutating func finishFreshLink(ownedBy generation: UInt64) -> Completion? {
        guard freshLinkInFlight, activeGeneration == generation else { return nil }
        freshLinkInFlight = false
        let completion = Completion(requestedEngine: requestedEngine)
        requestedEngine = nil
        activeGeneration = nil
        activeLoadToken = nil
        return completion
    }

    /// Cancellation and stale results do not consume this mount's one actual provider result. Only the
    /// transaction that owns `generation` can retire itself, so an old task cannot clear a newer recovery.
    @discardableResult
    mutating func retireFreshLinkIfOwned(by generation: UInt64) -> Bool {
        guard freshLinkInFlight, activeGeneration == generation else { return false }
        freshLinkUsed = false
        freshLinkInFlight = false
        requestedEngine = nil
        activeGeneration = nil
        activeLoadToken = nil
        return true
    }

    func isOwned(by loadToken: PlayerLoadToken) -> Bool {
        freshLinkInFlight && activeLoadToken == loadToken
    }

    mutating func reset() {
        freshLinkUsed = false
        freshLinkInFlight = false
        requestedEngine = nil
        activeGeneration = nil
        activeLoadToken = nil
    }
}

/// Let SwiftUI build the heavy player layers on separate body passes. A Group evaluates
/// its closure immediately, stacking all the transport controls on the presentation frame.
private struct PlayerLayer<Content: View>: View {
    let render: @MainActor () -> Content
    var body: some View { render() }
}

struct PlayerScreen: View {
    #if os(iOS) || os(macOS)
    private struct AVReplacementFirstFrameOwner: Equatable {
        let loadToken: PlayerLoadToken
        let itemGeneration: UInt64
    }
    private struct DirectAVNoFrameRecovery: Equatable {
        let url: URL
        let episodeGeneration: Int
        let sourceGeneration: Int
        let resumeGeneration: Int
        let attemptID: String
        let mpvLoadToken: PlayerLoadToken?
    }
    private struct AVToMPVHandoff: Equatable {
        let url: URL
        let episodeGeneration: Int
        let sourceGeneration: Int
        let resumeGeneration: Int
    }
    #endif
    let url: URL
    let title: String
    var headers: [String: String]? = nil                    // behaviorHints.proxyHeaders for header-gated CDNs
    var shareCaptions: NetworkShareCaptions? = nil
    var resumeSeconds: Double = 0                            // saved position to resume from
    var trackerResume: AcceptedTrackerResume? = nil
    var hasNext: Bool = false                               // show the Next Episode button
    // Continue-Watching / quality-continuity parity with tvOS: when set, the working link is recorded
    // into LastStreamStore once playback actually starts, so a later CW tap can resume this exact
    // stream and reopening the title auto-picks the same quality. nil for ad-hoc plays (paste-a-link),
    // which have no library item to key the memory against. Mirrors TVPlayerView.LastStreamStore.record.
    var recordMeta: PlaybackMeta? = nil
    var recordQualityText: String? = nil                    // StreamRanking.signature(stream) of the launching stream
    var recordBingeGroup: String? = nil                     // behaviorHints.bingeGroup of the launching stream (CW binge continuity)
    var recordIsTorrent: Bool = false                       // stream rides the embedded torrent engine
    var recordDebridRef: DebridPlaybackRef? = nil           // native-debrid provenance, for CW reresolve of an expired link
    var initialSourceStream: CoreStream? = nil               // exact raw torrent selector for CW before groups are resident
    var initialSourceAddon: String? = nil                   // source group's name, never the stream's transport identity
    var initialSourceInstallation: String? = nil
    /// Exact engine episode identity confirmed by the launch presenter. nil keeps series engine writes closed.
    var initialEnginePlayerVideoId: String? = nil
    /// Session-only engine route chosen on the detail/source surface. nil keeps the persisted automatic route.
    var initialEnginePreference: PlayerEngineRouter.Override? = nil
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    var isTrailer: Bool = false                             // a trailer preview: always plays in-app, never auto-routes external
    /// True when the LAUNCH source was an explicit user choice (a tapped source-list row / quality pick),
    /// false for an auto-pick (Watch Now / a Continue-Watching resume). An explicit pick is HONORED on a
    /// start-timeout: the player retries the SAME source with a longer first-buffer grace rather than
    /// silently hopping to a different, often lower-quality, source (the "picked 4K, got 480p" report).
    /// Only the auto path may auto-hop. Threaded from the presenter's PlayerLaunch; defaults to auto.
    var startedFromExplicitPick: Bool = false
    /// True when this launch is a Continue-Watching resume: play the exact stored source first (retry-in-place
    /// on a slow start like an explicit pick), but hop to a fresh source on a HARD load failure (a stale debrid
    /// link) instead of dead-ending like a manual pick. Threaded from iOSPlayerLaunch.wasResume.
    var startedFromResume: Bool = false
    var startedPreparedUpNext: Bool = false
    var initialPreparedChoice: SeriesSourceSticky.Snapshot? = nil
    /// yt-direct adaptive pair (trailers): the separate AUDIO stream mpv mounts alongside the video-only
    /// `url` (`--audio-files`). Forces the libmpv engine (AVPlayer can't merge a second remote file).
    var audioSidecarURL: URL? = nil
    /// The release group of the CURRENTLY playing stream, updated on an in-player episode switch so the
    /// recorded binge group tracks the live episode (not the stale launch value). nil = use recordBingeGroup.
    @State private var curBingeState: String? = nil
    @State private var manualSourceToRemember: (addon: String?, bingeGroup: String?)?
    @State private var observedAudioLanguage: String?
    @State private var metadataRetry = PlayerMetadataRetry<PlayerLoadToken>()
    @State private var episodeOrder = AppleEpisodeNavigationOrder<PlayerEpisodeRef>()
    @State private var pendingAutomaticAudioLanguage: String?
    @State private var incomingEpisodeChoice: SeriesSourceSticky.Snapshot?
    @State private var incomingAudioInventory = BingeAudioInventoryAdmission<PlayerLoadToken>()
    @State private var incomingAudioInventoryWaitTask: Task<Void, Never>?
    @State private var preparedEpisodeChoice: SeriesSourceSticky.Snapshot?
    @State private var languageRejectedEpisodeID: String?
    @State private var languageRejectedStreams: Set<String> = []
    @State private var resumeAfterLanguageRetry = false
    // In-player episode navigation (series only). The ordered season episodes + a closure resolving any
    // episode id to a ready-to-play stream let the player advance Next / Prev and at end-of-episode IN
    // PLACE (a smooth source hot-swap, no cover teardown). Empty for movies / ad-hoc plays. The caller
    // (iOSEpisodeStreams) owns the resolve, so ranking / direct-links / torrent-prime / resume stay in one
    // place. Declared here (right after the record-* inputs) so the call-site argument order is valid.
    // When `episodes` is non-empty the player derives Next/Prev from the CURRENT episode, ignoring the
    // legacy `hasNext` / `onNext`.
    var episodes: [PlayerEpisodeRef] = []
    var seriesInventoryAuthority: AppleCWSeriesInventory.Authority = .launch
    var loadEpisode: ((String) async -> PlayerEpisodeStream?)? = nil
    /// Exact CoreVideo metadata admitted by this player's request-owned authoritative refresh. This is
    /// deliberately separate from `loadEpisode`: the launch-ID resolver may close over an immutable list,
    /// while this path consumes a successor that was not present when the player was mounted.
    var loadEpisodeWithMetadata: ((CoreVideo) async -> PlayerEpisodeStream?)? = nil
    /// Optional background pre-heat for the next episode's source (start a torrent's peer search, pull
    /// the first bytes of a direct file), called once around the episode's halfway point. Distinct from
    /// `loadEpisode`: it must NOT touch the engine's meta/player slot (that would hijack the current
    /// episode's progress), it only warms network I/O. Series detail wires it; nil elsewhere is a no-op.
    var warmNextEpisode: ((NextEpisodePreparationRequest) async -> PlayerEpisodeStream?)? = nil
    /// Same-source re-warm of the retained next-episode value. A refresh (the late transport window or the
    /// thirty minute expiry) calls this instead of `warmNextEpisode`: it renews the link and transport of the
    /// source the viewer will advance into and never re-runs add-on fetch or ranking. nil leaves a refresh
    /// with nothing to do, so the retained value stays as it is.
    var rewarmNextEpisode: ((PlayerEpisodeStream, NextEpisodePreparationRequest) async -> PreparedEpisodeRewarm)? = nil
    /// The session target is forwarded to presenters that feed the engine, so this legacy callback
    /// boundary cannot accidentally recapture whichever profile becomes active later.
    var onProgress: (Double, Double, PlaybackMutationTarget) -> Void = { _, _, _ in }
    var onSeek: (Double, Double, PlaybackMutationTarget) -> Void = { _, _, _ in }
    var onNext: () -> Void = {}                             // advance to the next episode (legacy, non-episode callers)
    /// Navigation-only receipt for the media this exact player load actually admitted. Persistence remains
    /// owned by the captured playback target; a presenter must not infer the closing episode from lagging CW.
    var onPlaybackIdentityCommitted: (PlaybackMeta) -> Void = { _ in }
    var liveNavigation: LiveChannelNavigation? = nil
    var ownsLivePresentation: () -> Bool = { false }
    var downloadedPlayback: AppleDownloadedPlayback? = nil
    var ownsDownloadedPresentation: (() -> Bool)? = nil
    var onDownloadedAdvance: ((AppleDownloadedPlayback, @escaping @MainActor () -> Void) -> Void)? = nil
    let onClose: () -> Void

    // CoreBridge / account are read for in-player source switching (alternate loaded streams) and add-on
    // subtitles, exactly as tvOS does. The account is injected at the iOS app root. The bridge is read freely
    // but observed narrowly (`PlayerEngineChanges`): observing all of it rebuilt this screen on every engine
    // event during playback.
    private var core: CoreBridge { CoreBridge.shared }
    @StateObject private var engineChanges = PlayerEngineChanges()
    #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
    @StateObject private var googleCast = GoogleCastManager.shared
    #endif
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var theme: ThemeManager      // observe accent + textScale so the chrome repaints live
    // Compact width (iPhone portrait/landscape) shrinks the inline volume slider so the top-bar icon cluster
    // does not crowd. Regular width (iPad, Mac) keeps the full slider. macOS reports `.regular`.
    @Environment(\.horizontalSizeClass) private var hSizeClass

    /// Whether the CURRENTLY playing stream is a Live stream (tv / channel / events): live engages
    /// libmpv's live-tuned read-ahead/reconnect, shows a "LIVE" indicator in place of the scrubber, and
    /// NO-OPs resume + progress. A torrent is never a true live HLS feed, so it stays VOD. The flag
    /// tracks the active source (a source hop / switch can change torrent-ness). Mirrors tvOS
    /// `isCurrentLiveStream`.
    private var isLive: Bool {
        guard let type = recordMeta?.type, LiveTypes.contains(type) else { return false }
        return !curIsTorrent
    }
    /// The launch stream's live-ness, used before the first source hop sets `curIsTorrent`.
    private var initialIsLive: Bool {
        guard let type = recordMeta?.type, LiveTypes.contains(type) else { return false }
        return !recordIsTorrent
    }
    /// Runtime live-detection (follow-up to OrigamiSpace #94): a stream is treated as live when its meta
    /// type says so (`isLive`) OR mpv reports it as non-seekable after playback has actually begun. A VOD
    /// becomes seekable once playback starts; a true live feed stays non-seekable, so a live stream typed
    /// as VOD still gets the live treatment (no resume / progress / mark-watched / warm-next / end-of-file
    /// auto-advance). The `hasStartedPlaying` guard is CRITICAL: a still-buffering VOD also reports
    /// non-seekable, so gating on it avoids mis-flagging every movie as live (which would disable resume
    /// and progress on all VOD). Only the runtime VOD-only guards use this; the load-time mpv mode keeps
    /// the type-based `isLive`.
    private var effectivelyLive: Bool {
        if isLive { return true }
        return hasStartedPlaying && !isSeekable
    }

    // MARK: - System Now Playing (#157)

    /// What the Lock Screen / Control Center / Mac menu-bar card should show for what is playing RIGHT NOW.
    /// Built from the LIVE identity (`curTitle` / `curMeta`), never the immutable launch props, so a binge
    /// advance or an in-player source hop re-publishes the new episode. Series carry the show name +
    /// season/episode separately; a movie leaves them nil.
    private var nowPlayingItem: NowPlayingItem {
        let m = curMeta   // already falls back to the launch meta
        let isSeries = m?.usesSeriesLifecycle == true
        let displayTitle = curTitle.isEmpty ? (m?.name ?? title) : curTitle
        return NowPlayingItem(title: displayTitle,
                              showName: isSeries ? m?.name : nil,
                              season: isSeries ? m?.season : nil,
                              episode: isSeries ? m?.episode : nil,
                              artworkURL: m?.poster,
                              isLive: effectivelyLive)
    }

    /// Push the current position / state to the system Now Playing surface. Self-throttling, so it is safe on
    /// the 4 Hz tick; `force` is for the moments the system cannot extrapolate (first frame, play/pause).
    /// Engine-agnostic: it reads only the chrome's own state, which BOTH engines drive through the same
    /// property stream.
    ///
    /// `at` overrides the published position for the ONE caller that runs before `currentTime` has been
    /// assigned this tick's value: the first-frame publish. Without it a resumed title publishes 0 and is
    /// only corrected on the next tick, so the card would briefly show the start of a film resumed at 40
    /// minutes.
    private func updateNowPlaying(at elapsed: Double? = nil, force: Bool = false) {
        guard hasStartedPlaying else { return }
        NowPlayingCenter.update(item: nowPlayingItem,
                                elapsed: elapsed ?? currentTime,
                                duration: duration,
                                paused: isPaused,
                                speed: speed,
                                force: force)
    }

    // MARK: Panels

    private enum Panel: Identifiable, Equatable {
        case speed, subtitles, subtitleSettings, secondarySubtitles, subtitleLanguage(code: String, label: String), audio, audioSettings, video, sources, sourceAudio, episodes, info, playerSettings, sleep, quality, chapters, engine
        case queue, queueItem(UUID)
        var id: Int {
            switch self {
            case .speed: 0; case .subtitles: 1; case .subtitleSettings: 2; case .audio: 3
            case .audioSettings: 4; case .video: 5; case .sources: 6; case .info: 7
            case .playerSettings: 8; case .sleep: 9; case .episodes: 10; case .quality: 11
            case .chapters: 12; case .engine: 13; case .secondarySubtitles: 14
            case .subtitleLanguage: 15; case .sourceAudio: 16
            case .queue: 17; case .queueItem: 18
            }
        }
        var title: String {
            switch self {
            case .speed: "Playback Speed"; case .subtitles: "Subtitles"
            case .subtitleSettings: "Subtitle Settings"; case .secondarySubtitles: "Second Subtitle"
            case .subtitleLanguage(_, let label): label
            case .audio: "Audio"
            case .audioSettings: "Audio Settings"; case .video: "Aspect Ratio"
            case .sources: "Sources"; case .sourceAudio: "Audio"; case .info: "Playback Info"; case .playerSettings: "Player Settings"
            case .sleep: "Sleep Timer"; case .episodes: "Episodes"; case .quality: "Quality"
            case .chapters: "Chapters"; case .engine: "Player Engine"
            case .queue, .queueItem: "Playback Queue"
            }
        }
        /// These panels can lead to a file picker before a replacement stream is ready.
        var isSourcePicker: Bool {
            self == .sources || self == .quality || self == .sourceAudio
        }
        /// A track, chapter or engine choice takes effect on the tap itself.
        var dismissesAfterPick: Bool {
            switch self {
            case .subtitles, .secondarySubtitles, .subtitleLanguage, .audio, .chapters, .engine: true
            default: false
            }
        }
    }
    /// A panel row: a section header (`isHeader`, not tappable), a selectable choice (with optional
    /// right-aligned `detail`), or a drill-in. Mirrors tvOS `OptionRow`.
    private struct Row: Identifiable {
        let id = UUID()
        let label: String
        var detail: String = ""
        var selected: Bool = false
        var isHeader: Bool = false
        /// A Timing status line: read only, never capitalised, up to two lines (design 5.10).
        var isStatus: Bool = false
        /// Render the detail on its own line below the label, wrapping in full instead of truncating to
        /// one line. Used by the Info panel's filename row so a long release name stays fully readable.
        var wraps: Bool = false
        var isEnabled: Bool = true
        var accessibilityHint: String = ""
        var sourceBadges: PlayerSourceBadges?
        var apply: () -> Void = {}
    }

    private let speeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    /// Localize a display label whose English text is only known at runtime (e.g. a `SubtitleStyle` preset
    /// name). The English string doubles as the catalog key, so it resolves through `Localizable.xcstrings`
    /// and falls back to itself when no translation exists.
    private static func l10n(_ key: String) -> String { String(localized: LocalizedStringResource(stringLiteral: key)) }
    // "original" (default) = whole frame at correct aspect (panscan=0), like actual Stremio; "fill"
    // crops to fill (panscan=1); "stretch" distorts. Labels mirror tvOS's Aspect Ratio panel.
    private let sizeModes: [(raw: String, label: String, detail: String)] = [
        ("original", "Fit", "default"), ("fill", "Fill", "crop to screen"), ("stretch", "Stretch", "fill, distort")
    ]

    @StateObject private var coordinator = MPVMetalPlayerView.Coordinator()
    /// Held, not observed: hovering or scrubbing publishes preview frames several times per pointer move,
    /// and only the timeline and its preview overlay leaf render them.
    @State private var scrubThumbnails = ScrubThumbnailsStore()
    @State private var localTrickplayCaptureBreaker = TrickplayLocalCaptureBreaker()
    /// Seek-bar pointer hover. Only PlayerSeekPreviewOverlay observes it.
    @State private var seekHoverPreview = SeekHoverPreview()
    private var hoverPreviewTime: Double? {
        get { seekHoverPreview.time }
        nonmutating set { seekHoverPreview.time = newValue }
    }
    private var hoverPreviewRatio: CGFloat? {
        get { seekHoverPreview.ratio }
        nonmutating set { seekHoverPreview.ratio = newValue }
    }
    @State private var lastLocalTrickplayCapture = -1000.0
    @State private var localTrickplayCaptureInFlight = false
    @State private var localTrickplayCaptureGeneration: UInt64 = 0
    @State private var assetSanityAttempt = EpisodicAssetSanityAttempt<PlayerLoadToken>()
    @State private var assetSanityTrackListToken: PlayerLoadToken?
    @State private var assetSanityRequestedResume = 0.0
    @State private var terminalRetiredAssetSanityOwner: PlayerLoadToken?
    @State private var assetSanityDeferredStartToken: PlayerLoadToken?
    @State private var assetSanityDeferredStartPosition = 0.0
    @State private var assetSanityStartEffectsToken: PlayerLoadToken?
    @State private var historyStartEffectsToken: PlayerLoadToken?
    @State private var assetSanityObservationTask: Task<Void, Never>?
    @State private var assetSanityObservationToken: PlayerLoadToken?
    /// Wall-clock trickplay capture driver (player-agnostic backstop to the timePos-driven tick). Cancelled on
    /// disappear. See startTrickplayCaptureTimer.
    @State private var trickplayCaptureTimer: Task<Void, Never>?
    @State private var trickplayRuntimeGate = TrickplayRuntimeLookupGate()
    @State private var trickplayRuntimeTask: Task<Void, Never>?
    /// Capture cadence in seconds. Matches the local frame cache's ~10s tile interval and the community
    /// upload/vtt interval, so timer-driven and timePos-driven captures share one grid.
    private static var trickplayCaptureIntervalSecs: Double {
        Double(RemoteConfig.snapshot.captureIntervalSecs)
    }
    @AppStorage("stremiox.videoSize") private var videoSize = "original"   // whole frame, correct aspect
    @AppStorage("stremiox.seekStep") private var seekStep = "10"            // skip-button step in seconds ("10"/"15"/"30")
    // In-player volume (D5). Persisted 0...100 (libmpv `volume` scale; AVPlayer maps to 0...1) so the level
    // survives across plays; mute is a separate persisted flag so muting never loses the level. Applied to the
    // live engine at playback start and on every change. iOS/Mac only (tvOS uses the system/TV volume).
    #if os(iOS)
    @AppStorage("vortx.player.verticalSwipes") private var verticalSwipes = false
    #endif
    @AppStorage("stremiox.playerVolume") private var playerVolume = 100.0
    @AppStorage("stremiox.playerMuted") private var playerMuted = false
    @State private var appliedVolume = false               // the launch volume/mute apply runs once per load
    @State private var appliedSize = false
    @State private var trackerAttempt = TrackerResumeAttempt<PlayerLoadToken>()
    @State private var appliedInitialResume = false   // the launch-offset seek runs once; switches use nudgeResume
    @State private var markedWatched = false           // ~90%/EOF watched marker fires once per title (mirrors tvOS)
    private var watchedDwell: WatchedPlaybackDwell<PlayerLoadToken> {
        get { tickLedger.watchedDwell }
        nonmutating set { tickLedger.watchedDwell = newValue }
    }
    @State private var autoAddedThisPlayback = false    // D8/D9: the ~60s auto-add + watch-ping fires once per playback
    @AppStorage("stremiox.autoAddLibrary") private var autoAddLibrary = true   // "Auto-add watched to Library" (default ON)
    @State private var buffering = true
    /// Stored as a reference in State without observing it here. TimePosClock's leaf views own the observation.
    @State private var timePosClock = TimePosClock()
    private var currentTime: Double {
        get { timePosClock.position }
        nonmutating set {
            timePosClock.position = newValue
            refreshUpNextRemaining()
        }
    }
    @State private var duration = 0.0
    private var completionEvidence: PlaybackCompletionEvidence<PlayerLoadToken> {
        get { tickLedger.completionEvidence }
        nonmutating set { tickLedger.completionEvidence = newValue }
    }
    /// Buffered-ahead edge (seconds) for the YouTube-style grey scrubber band. Only the band leaves observe it.
    @State private var bufferClock = PlaybackBufferClock()
    private var bufferedTime: Double {
        get { bufferClock.bufferedTime }
        nonmutating set { bufferClock.update(newValue) }
    }
    /// The Up Next countdown second, written only when it changes (see PlayerTickPresentation).
    @State private var upNextRemainingSeconds: Int?
    /// This screen's identity in FullscreenPlaybackGate, so a repeated onAppear counts it once.
    @State private var playbackGateToken = UUID()
    @State private var pendingAetherSeekProgressOwner: PlayerLoadToken?
    @State private var pendingPlayerStep: PlayerSeekStep<PlayerLoadToken>?
    @State private var pendingMPVPreview = PlayerSeekPreview<PlayerLoadToken>()
    @State private var aetherProgressOwner: PlayerLoadToken?
    /// Only the existing receiver progress callback can mint this receipt. Its original
    /// source/account/load currency is rechecked before a Cast exit retires the manager.
    @State private var acceptedCastProgress: (owner: PlayerLoadToken, position: Double,
                                             duration: Double, isCurrent: @MainActor () -> Bool)?
    @State private var lastReported = -1.0     // last whole-second progress pushed to stremio-core
    @State private var isPaused = false
    @State private var speed = 1.0
    /// The press and hold under way, if any: the speed it plays at and the speed to put back (PlayerHoldSpeed).
    @State private var holdSpeedPress: PlayerHoldSpeed?
    /// Settings > Playback, kept on this device: the hold speed and the clock under the top bar. The label mode
    /// is read by the label's own leaf (PlayerCyclingTimeLabel), so a change redraws only the label.
    @AppStorage(PlayerTimeLabelCore.Keys.holdSpeed) private var storedHoldSpeed = PlayerTimeLabelCore.defaultHoldSpeed
    @AppStorage(PlayerTimeLabelCore.Keys.showClock) private var showPlayerClock = PlayerTimeLabelCore.defaultShowClock
    @State private var audioTracks: [MPVTrack] = []
    @State private var subtitleTracks: [MPVTrack] = []
    @State private var appliedAutoTracks = false
    @State private var videoWidth = 0           // from mediaSummary; resolution is by WIDTH (2.40:1 4K not mislabeled 1440p)
    @State private var videoHeight = 0          // from mediaSummary, for the metadata line (#20)
    @State private var audioCodec = ""
    @State private var audioChannels = 0
    @State private var isHDR = false
    @State private var metadataPills: [PlaybackMetadataPill] = [] // Rebuilt only on media metadata events.
    @State private var controlsVisible = true
    @State private var bottomChromeHeight: CGFloat = 0
    /// Player Lock: while true the chrome is hidden and non-interactive and a tap on the video only
    /// reveals the small unlock chip, so a pocketed phone / a handed-over device can't seek or pause by
    /// accident. Engaged from the top bar's lock button; per-playback state (never persisted).
    @State private var isLocked = false
    @State private var touchOptionsVisible = false
    @State private var videoSizeNotice: String?
    #if os(iOS)
    @State private var zoomRevision: UInt64 = 0
    #endif
    /// The transient unlock affordance a locked player shows on tap; auto-hides after a few seconds.
    @State private var unlockChipVisible = false
    @State private var unlockChipHideTask: Task<Void, Never>?
    @State private var scrubbing = false
    @State private var editingVolume = false
    @State private var scrubTarget: Double = 0   // committed scrub position while dragging; avoids timePos fighting the thumb (#32)
    @State private var refreshTask: Task<Void, Never>?   // debounced panel/track refresh; cancellable so it can't outlive the player (#20)
    /// Session audio-language filter, matching the tvOS/iOS source-picker chip (#204). On Mac the
    /// pre-play source picker runs in the embedded Stremio web UI, so this lives in the native in-player
    /// `.sources` panel instead. Non-nil is installed as `TrackPreferences.audioLanguagesOverride` (a
    /// task-local) around the source ranking so releases carrying that audio float up; nil = profile pref.
    /// Per-playback state, never persisted, exactly like the native pickers' per-detail session scope.
    @State private var sessionAudioLanguages: [String]? = nil
    #if os(macOS)
    /// Display-sleep assertion held while the player is open (macOS parity with the iOS idle-timer
    /// disable): keeps the Mac from dimming / sleeping mid-movie. Ended on disappear.
    @State private var macSleepActivity: NSObjectProtocol?
    /// Tracks whether the player's window is in native macOS fullscreen, so the toolbar glyph flips
    /// between enter/exit. Kept in sync by NSWindow's will-enter / will-exit fullscreen notifications.
    @State private var macIsFullScreen = false
    /// Observers for the fullscreen-state notifications, torn down on disappear.
    @State private var macFullScreenObservers: [NSObjectProtocol] = []
    /// Revokes already-enqueued native callbacks before observers are removed or a new presentation starts.
    @State private var macFullScreenObservationID: UUID?
    /// Whether the player's window was ALREADY in native fullscreen when the player opened. If so the app
    /// was fullscreen for browsing (the user's own choice) and we leave it that way on teardown; if not, a
    /// fullscreen the PLAYER itself entered is dropped on close so the viewer lands back in windowed browse.
    /// See `exitPlayerFullScreenIfNeeded` (item 6).
    @State private var macWasFullScreenAtOpen = false
    #endif
    @State private var panel: Panel?
    @State private var panelRows: [Row] = []   // cached so a 4×/s clock tick doesn't re-rank a thousand sources
    @State private var forcedLandscape = false
    @State private var hideTask: Task<Void, Never>?
    // Plain reference state: pointer deadlines must not invalidate this entire player on every move.
    private final class ControlsHideClock {
        var deadline = Double.infinity
        var lastPointerPresence = -Double.infinity
    }
    @State private var controlsHideClock = ControlsHideClock()
    /// How long the control bar stays up after the last touch, key or pointer move while playback runs.
    /// The same wait on every device.
    private static let controlsAutoHideSeconds: TimeInterval = 3
    /// Values written on every engine tick that no view renders. A plain reference, like ControlsHideClock:
    /// recording a tick must not invalidate this entire player. Value types and semantics are unchanged.
    private final class PlayerTickLedger {
        var completionEvidence = PlaybackCompletionEvidence<PlayerLoadToken>()
        var watchedDwell = WatchedPlaybackDwell<PlayerLoadToken>()
        var lastRawTimePos: Double = -1
        var lastRawTimePosOwner: PlayerLoadToken?
        var lastRawTimePosMountGeneration: UInt64 = 0
        var autoSkipCountdown = AutoSkipCountdownState()
    }
    @State private var tickLedger = PlayerTickLedger()
    // Sleep timer (#5): pause playback after a set time, or stop at the end of the current episode.
    @State private var sleepMinutes: Int? = nil        // nil = off (unless sleepAtEpisodeEnd)
    @State private var sleepAtEpisodeEnd = false        // stop at episode end instead of auto-advancing
    @State private var sleepDeadline: Date? = nil       // when the timed pause fires (for the countdown label)
    @State private var sleepTask: Task<Void, Never>?
    // "Still watching?" idle guard: after a long unattended stretch (no transport/seek/tap for
    // `idleWatchTimeout`, or `idleAutoAdvanceLimit` back-to-back auto-advances with zero input between them)
    // pause playback and ask, so a binge does not run all night. ANY interaction re-arms it, so an
    // actively-attended session never trips. Mirrors TVPlayerView.
    @State private var stillWatchingPrompt = false          // the modal is up (playback paused, awaiting Continue / Stop)
    /// A game controller in the player, started and stopped with it. Nothing arrives while the controller switch
    /// is off. Every button is the player's here: no focus engine turns A, B or the D-pad into moves.
    @State private var gameController = GameControllerInput(context: .player)
    // Settings toggle (#200): default ON = current behavior. Off disables BOTH triggers below; playback then
    // runs uninterrupted (no idle pause, auto-advance proceeds without asking). SAME key TVPlayerView binds.
    @AppStorage("vortx.stillWatchingPrompt") private var stillWatchingPromptEnabled = true
    // How many back-to-back auto-advances (zero input between them) before the binge guard asks "Still
    // watching?". User-configurable in Settings; clamped to >= 1 at the comparison so a stray 0 can never
    // disable the guard silently (the toggle above is the off switch).
    @AppStorage("vortx.stillWatchingAfterEpisodes") private var stillWatchingAfterEpisodes = 4
    @State private var idleDeadline = Date.distantFuture    // wall-clock idle deadline; pushed forward on every interaction
    @State private var idleWatchTask: Task<Void, Never>?    // single poll loop; started on open, cancelled on teardown
    @State private var consecutiveAutoAdvances = 0          // back-to-back auto-advances with no interaction between them
    @State private var pendingStillWatchingEpisodeId: String?  // next episode to roll to when Continue is chosen at a binge boundary
    @State private var pendingStillWatchingQueue = false
    @State private var pendingDownloadedAdvance: AppleDownloadedPlayback?
    @State private var downloadedBoundaryConsumed = false
    @State private var downloadMountAdmitted = false
    @State private var awaitingDownloadSubtitle = false
    @State private var downloadSubtitleSession: DownloadSubtitleSession?
    private var hasDownloadSubtitle: Bool {
        guard let session = downloadSubtitleSession else { return false }
        return session.lifetime.isCurrent && session.load == coordinator.player?.activeLoadToken
    }
    @State private var downloadedSuccessor: AppleDownloadedPlayback?
    @State private var downloadProfileID: UUID?
    private static let idleWatchTimeout: TimeInterval = 4 * 60 * 60   // 4h of no interaction -> "Still watching?"
    private static let idleAutoAdvanceLimit = 4                       // 4 back-to-back auto-advances, zero input -> same
    @State private var showExternalChooser = false   // "Play in another app" sheet
    /// Installed external players, looked up once per chooser opening. The dialog builders run on every
    /// body evaluation, and each lookup is a LaunchServices query per known player.
    private final class ExternalPlayerTargetCache { var targets: [ExternalPlayer.Target]? }
    @State private var externalPlayerTargets = ExternalPlayerTargetCache()
    #if !os(tvOS)
    // Skip-segment editor state (iOS/Mac only). Submits keyless to skip.vortx.tv; also to skipdb.tv
    // when the user has a community key. The editor is available for any tt####### title.
    @State private var showSkipDBEdit = false
    @State private var skipDBEditType: SkipDBSubmitView.SegmentType = .intro
    @State private var skipDBEditStart: Double = 0
    @State private var skipDBEditEnd: Double = 30
    @State private var skipDBSubmitting = false
    @State private var skipDBSubmitResult: Bool? = nil
    @State private var skipDBReceipt: String?
    @State private var skipDBEditor: SkipDBClient.Editor?
    @State private var skipDBSubmittedKeys: Set<String> = []
    @State private var skipDBPreviewing = false
    @State private var skipDBPreviewReturnPosition: Double?
    @State private var skipDBPreviewWasPaused = false
    @State private var skipDBPreviewOwner: PlayerLoadToken?
    @State private var skipDBShowEndTime = true
    @State private var skipDBIntroEndMs: Int? = nil
    @ObservedObject private var apiKeys = ApiKeys.shared
    #endif
    @State private var externalLinkDead = false      // pre-flight probe found the stream URL dead before handoff
    @State private var subtitleAlignmentNotice: String?
    @State private var subtitleLoadFailed = false    // an add-on subtitle download timed out / failed
    @State private var subtitleLoadingURL: String?   // an add-on subtitle is downloading (shows Loading… on its row)
    @State private var subtitleAlignmentPresentation: SubtitleAlignmentPresentationRequest?
    @State private var addonSubtitlePreparationTask: Task<Void, Never>?
    @State private var subtitlePresentationEpoch = UUID()
    @State private var infuseCaptionRequest: InfuseCaptionPicker.Request?
    @State private var externalRouteGeneration = UUID()
    @State private var infuseCaption: InfuseSelectedCaption?
    @State private var infusePreviewTracks = InfusePreviewTracks()
    // A viewer's own subtitle file (design S6): the picker is open; the read in flight; the pick still owed its
    // N_FILE_ADDED notice once it is on screen.
    @State private var viewerSubtitleImporterShown = false
    @State private var viewerSubtitleFileRead: UUID?
    @State private var viewerSubtitleFileAnnounce: UUID?
    // One-shot latch for the ADD-ON subtitle auto-select fallback (fires when the container has no track in
    // the preferred language chain but an add-on does). Reset with appliedAutoTracks so a source hop /
    // episode switch re-evaluates cleanly; latched after one attempt so a failure never loops.
    @State private var autoAddonSubTried = false
    // Set on ANY manual subtitle choice this load (panel Off / embedded / add-on / community row). Hard-stops
    // every later ASYNC auto-select re-application, so a list that lands after a manual pick never overrides it.
    // Reset wherever autoAddonSubTried resets. Mirror of TVPlayerView.
    @State private var userPickedSubtitle = false
    @State private var seriesSubtitleHold = SeriesSubtitleLoadHold<PlayerLoadToken>()
    // One-shot latch: the tmdb->tt resolve for the add-on/pooled query id has been kicked off this load. Reset
    // wherever autoAddonSubTried resets, so a reload can retry a failed resolve exactly once. Mirror of TVPlayerView.
    @State private var addonSubsResolveTried = false
    // An explicit in-session subtitle pick captured before an engine switch (#76, mandated check 8), re-applied
    // on the new engine's first trackList instead of the preference-derived auto pick. Consumed in
    // autoSelectTracks; only read while userPickedSubtitle is true. Mirror of TVPlayerView.
    @State private var pendingSubtitleReapply: SubtitleChoice?
    /// Audio track IDs are engine-local. Same-source recovery carries only semantic language/title identity and
    /// consumes it once when the replacement mount publishes selectable tracks.
    @State private var pendingAudioReapply: PlayerRecoveryAudioChoice?
    @State private var issuedAudio: AppleTrackRecoveryPolicy.IssuedAudio<PlayerLoadToken>?
    // A DV-remux switch that starts at 0 (forward-only, the resume seek is dropped) keeps the REAL resume
    // point here, so the periodic / exit progress writes refuse to REGRESS the account resume below it. Clears
    // once the playhead passes it. iOS port of TVPlayerView.suppressedResumeFloor.
    @State private var suppressedResumeFloor: Double?
    // A libmpv resume seek stashed by the cold-pipeline resume paths (the initial-launch duration handler and
    // nudgeResume) and applied at the first-frame commit instead of immediately. A pre-first-frame absolute seek
    // on a cold libmpv pipeline arms mpv's cache-emptying hold and wedges video output (blank + frozen timer);
    // deferring it until the first frame has rendered makes it an ordinary warm scrub, which is proven to render.
    // Only set when hasStartedPlaying is false (a warm mid-play nudge seeks immediately). Cleared at every fresh
    // mount / teardown so it can never leak onto the wrong mount. iOS port of TVPlayerView.pendingLibmpvResumeSeek.
    @State private var pendingLibmpvResumeSeek: Double?
    /// Safety net for the deferred resume seek issued at first frame. A slow / non-Range source can leave mpv
    /// parked at the pre-seek position indefinitely; the plain stall ladder then reloads at the real (low)
    /// playhead and silently drops the viewer's resume point. This abandons the offset instead and resumes
    /// playback from wherever the source actually is. Presentation reconciles to that proven position while a
    /// persistence floor preserves the last valid resume against this source-specific seek failure.
    @State private var postFrameResumeSeekWatchdog: Task<Void, Never>?
    private let postFrameResumeSeekWatchdogSeconds: Double = 12
    /// The exact deferred-resume obligation owned by this watchdog. A proven near-target raw tick must retire
    /// it before a later manual backward seek can look like a failed resume.
    @State private var postFrameResumeSeekWatchdogTarget: Double?
    @State private var postFrameResumeSeekWatchdogOwner: PlayerLoadToken?
    @State private var failedResumeSeekRetry: (owner: PlayerLoadToken, target: Double)?
    @State private var abandonedResumeRecovery: DeferredResumeSeekReconciliationPolicy.OwnedAbandonment<PlayerLoadToken>?
    @State private var pendingResumeSurfaceTransfer: DeferredResumeSeekReconciliationPolicy.SurfaceTransfer<PlayerLoadToken>?
    @State private var retiredResumePersistenceFloor: DeferredResumeSeekReconciliationPolicy.RetiredPersistenceFloor?
    /// Latest provenance-accepted engine tick, recorded before presentation gates. The deferred-resume watchdog
    /// must reconcile against the real engine position, never the optimistic resume target shown in the UI.
    private var lastRawTimePos: Double {
        get { tickLedger.lastRawTimePos }
        nonmutating set { tickLedger.lastRawTimePos = newValue }
    }
    private var lastRawTimePosOwner: PlayerLoadToken? {
        get { tickLedger.lastRawTimePosOwner }
        nonmutating set { tickLedger.lastRawTimePosOwner = newValue }
    }
    private var lastRawTimePosMountGeneration: UInt64 {
        get { tickLedger.lastRawTimePosMountGeneration }
        nonmutating set { tickLedger.lastRawTimePosMountGeneration = newValue }
    }
    @State private var warmedEpisodeID: String?      // next-episode source already warmed this episode (F6 preload)
    @State private var preparingEpisodeID: String?
    @State private var preparedEpisode: PlayerEpisodeStream?
    /// What the libmpv prefetch handoff armed for the next episode, frozen until the advance opens it.
    @State private var bingePrefetchArm: BingePrefetchArmRecord?
    /// Wall-clock time the retained value was prepared; consumption rejects it after thirty minutes.
    @State private var preparedEpisodeReadyAt: Date?
    @State private var preparedEpisodeSourceOwner: EpisodeSourceOwner?
    @State private var isolatedEpisodeSources: [String: WatchedRelease.Panel] = [:]
    @State private var isolatedEpisodeSourceOwner: EpisodeSourceOwner?
    @State private var episodeSourceHydrationTask: Task<Void, Never>?
    /// Alternate-source hydration parked by an issued advance until the incoming file's first frame (or its
    /// first load failure), so the add-on fan-out does not compete with the cold open.
    @State private var deferredEpisodeSourceHydration: (meta: PlaybackMeta, owner: EpisodeSourceOwner)?
    @State private var episodeSourceHydrationGeneration = UUID()
    @State private var nextEpisodePreparationTask: Task<Void, Never>?
    @State private var nextEpisodePreparationGeneration = 0
    @State private var nextEpisodeAttemptPolicy = PreparedEpisodeAttemptPolicy()
    @State private var showShare = false             // system share sheet
    @State private var showWatchParty = false
    @Environment(\.scenePhase) private var watchPartyScenePhase
    @State private var watchPartySleepHold = false
    @State private var watchPartyEnabled = WatchPartyPanelModel.betaEnabled
    @State private var watchPartyOwnerGeneration = UUID()
    @State private var watchPartyPanelModel: WatchPartyPanelModel?
    @ObservedObject private var partyLobby = WatchPartyLobby.shared
    /// Not observed: its sign-in publishers are subscribed explicitly (.onReceive), and observing the whole
    /// manager re-rendered this player on every sync status write during playback.
    private var watchPartyAuthOwner: VortXSyncManager { VortXSyncManager.shared }
    @State private var grabbedFrame: GrabbedFrame?   // a captured still, pending the share sheet (#24 frame grab)
    // Current-episode tracking for in-place episode switching: seeded from the launch values, updated on
    // every Next/Prev/list switch so progress, the watched marker, Continue-Watching, skip timestamps,
    // and add-on subtitles all key off the episode ACTUALLY playing (not the one first opened).
    @State private var curMetaState: PlaybackMeta? = nil
    /// Captured once for this presented player. Do not derive callback ownership from the profile
    /// selected later, because AV/mpv callbacks and datastore writes outlive profile transitions.
    @State private var playbackMutationTarget = PlaybackMutationTarget.capture(core: CoreBridge.shared)
    @State private var curTitleState: String? = nil
    @State private var enginePlayerVideoId: String? = nil
    @State private var engineAttributionInitialized = false
    @State private var curDebridRef: DebridPlaybackRef? = nil
    @State private var switchingEpisode = false       // a Next/Prev/list switch is resolving its stream
    @State private var resumeRetryGeneration = 0
    @State private var episodeSwitchGeneration = 0
    @State private var episodeResolveGeneration: Int?
    @State private var episodeResolutionTask: Task<Void, Never>?
    @State private var episodeResolutionDeadlineTask: Task<Void, Never>?
    @State private var episodeResolutionOwner: EpisodeResolutionOwner?
    @State private var episodeResolutionSourceIsCurrent: (@MainActor () -> Bool)?
    @State private var episodeResolutionTargetVideoID: String?
    @State private var episodeResolutionAdmitted = false
    /// Retain a resolver's target until its player command is accepted. On failure Retry must resolve
    /// that exact episode, not reload the outgoing episode's URL or offer its stale source list.
    @State private var failedEpisodeResolutionID: String?
    @Environment(\.chooseEpisodeSources) private var chooseEpisodeSources
    @Environment(\.choosePlayerTitle) private var choosePlayerTitle
    @State private var playerBrowser: PlayerBrowseMenu?
    @State private var failedEpisodeSources: FailedEpisodeSources?
    /// A manual Next/Previous press can arrive while a Continue Watching player still has only a partial
    /// series list. It is consumed once, only by the same physical playback after its inventory is accepted.
    @State private var pendingManualEpisodeNavigation: AppleManualEpisodeNavigationIntent?
    private static let episodeResolutionDeadlineSeconds = EpisodeResolutionBudget.maximumDuration
    @State private var playbackExited = false
    @State private var terminalFinalityRefreshTarget: AppleCWTerminalRefreshTarget?
    @State private var terminalFinalityRefreshGeneration: Int?
    @State private var terminalFinalityRefreshTask: Task<Void, Never>?
    /// Continue Watching may open a series with a partial local episode seed. Refresh it separately from
    /// terminal finality so manual Next can use a fresh successor before the current episode ends.
    @State private var directResumeInventoryRefreshTarget: AppleCWTerminalRefreshTarget?
    @State private var directResumeInventoryRefreshGeneration: Int?
    @State private var directResumeInventoryRefreshTask: Task<Void, Never>?
    /// True only after this player has issued its own direct-resume authoritative metadata request. A partial
    /// launch list alone is not permission to retain manual navigation beyond a known boundary.
    @State private var directResumeInventoryRefreshPending = false
    @State private var episodeInventoryUnavailable = false
    @State private var sourceSwitchGeneration = 0
    @State private var loadedSeriesEpisodes: [PlayerEpisodeRef] = []
    @State private var loadedSeriesVideoMetadata: [CoreVideo] = []
    @State private var authoritativeSeriesEpisodes: (id: String, type: String, rows: [PlayerEpisodeRef])?
    @State private var terminalRewindGate = AppleCWTerminalProgressGate()
    private var curMeta: PlaybackMeta? { curMetaState ?? recordMeta }
    private var curTitle: String { curTitleState ?? title }
    private var isEpisodePlaybackContext: Bool {
        let target = pendingAdvance?.meta ?? curMeta
        if let target, EpisodePlaybackIdentity.isEpisodicContext(
            type: target.type, season: target.season, episode: target.episode,
            videoID: target.videoId
        ) { return true }
        return loadEpisode != nil || !allEpisodeRefs.isEmpty
    }
    // UNIFIED CURRENT-EPISODE IDENTITY (binge-desync fix, publish-at-first-frame; mirror of
    // TVPlayerView.pendingAdvance). goToEpisode used to publish curMetaState/curTitleState the moment the
    // episode RESOLVED, before its file produced a frame, so an advance interrupted across a background
    // boundary could leave the label/selector/store naming an episode the player never actually rendered.
    // An advance now parks its identity here, and the ONE commit point is the incoming file's first frame
    // (timePos handler): display identity, the recorded binge group, and the LastStreamStore record all
    // move together. `issued` is true from creation on this platform (goToEpisode resolves FIRST, then
    // hands the load to switchStream in the same MainActor turn, so there is no pre-issue tick window);
    // `url` is what a foreground reconcile re-issues when the load died suspended. The "Loading episode…"
    // chrome already runs off `reconnecting`/`reconnectMsg`, which goToEpisode drives.
    private struct PendingEpisodeAdvance {
        let meta: PlaybackMeta
        let title: String
        let binge: String?
        let generation: Int
        /// This episode's own requested start (0, or its saved progress), never the launch resume.
        let requestedResume: Double
        var debridRef: DebridPlaybackRef?
        var url: URL? = nil
        var issued = false
        var loadToken: PlayerLoadToken? = nil
        var terminal = false
        var deferredDuration: Double? = nil
        var deferredTrackList = false
        var deferredSeekable: Bool? = nil
        var subtitleTimingScope: SubtitleTimingScope? = nil
    }
    private struct EpisodeSourceSnapshot {
        let url: URL?
        let headers: [String: String]?
        let stream: CoreStream?
        let debridRef: DebridPlaybackRef?
        let hint: String?
        let binge: String?
        let isTorrent: Bool
        let engineVideoID: String?
        let engineAddonBase: String?
    }
    private struct SupersededEpisodeAdvance {
        var pending: PendingEpisodeAdvance
        let source: EpisodeSourceSnapshot
    }
    @State private var pendingAdvance: PendingEpisodeAdvance?
    @State private var supersededAdvance: SupersededEpisodeAdvance?
    /// The requested start of the last advance that committed at its first frame. nil while the launch
    /// episode plays, whose start is the immutable `resumeSeconds` input.
    @State private var committedAdvanceResume: Double?
    /// The requested start of the episode the player owns: a loading advance's own start, then the committed
    /// advance's, then the launch resume. Retries and surfaces with no owned request fall back to this, so an
    /// advanced episode never inherits the launch episode's offset.
    private var episodeResumeOrigin: Double {
        let resumeSeconds = trackerLaunchOffset
        return RetryResumeTargetPolicy.episodeOrigin(
            pendingAdvanceResume: pendingAdvance?.requestedResume,
            committedAdvanceResume: committedAdvanceResume,
            launchResume: resumeSeconds
        )
    }
    @State private var committedLoadToken: PlayerLoadToken?
    @State private var uncommittedIdentityBlocked = false
    /// The one add-on fallback of the load that opened a prepared final URL.
    @State private var nextVideo = NextVideoPreloader(maxAge: PreparedTransportPolicy.maxAge)
    @State private var finalTransportFallback = PreparedTransportFallback<PlayerLoadToken>()
    @State private var persistenceBlockedForExit = false
    private var hasUncommittedIssuedMedia: Bool {
        uncommittedIdentityBlocked
            || pendingAdvance?.issued == true
            || supersededAdvance?.pending.issued == true
    }
    /// True while the skip-segment editor bar is open. Always false on tvOS (the editor is iOS/Mac
    /// only), so the EOF/auto-hide/up-next guards can reference it without per-call `#if` fences.
    private var skipEditActive: Bool {
        #if os(tvOS)
        return false
        #else
        return showSkipDBEdit
        #endif
    }

    // Subtitle / audio sync + style (parity with tvOS), persisted per-profile like the tvOS player.
    @State private var audioDelayRevision: UInt64 = 0
    @State private var subtitleLookRevision = 0
    @AppStorage(SubtitleStyle.Key.font) private var subFont = SubtitleStyle.defaultFont
    @AppStorage(SubtitleStyle.Key.size) private var subSize = SubtitleStyle.defaultSize
    @AppStorage(SubtitleStyle.Key.sizeScale) private var subSizeScale = 1.0
    @AppStorage(SubtitleStyle.Key.color) private var subColor = SubtitleStyle.defaultColor
    @AppStorage(SubtitleStyle.Key.background) private var subBackground = SubtitleStyle.defaultBackground
    @AppStorage(SubtitleStyle.Key.brightness) private var subBrightness = SubtitleStyle.defaultBrightness
    // External subtitles from the account's subtitle add-ons, listed beside the file's embedded tracks.
    @State private var addonSubs: [AddonSubtitle] = []
    @State private var addedSubURLs: Set<String> = []
    @State private var mountedForcedFiles = PlayerAutomaticCaptionChoice.MountedFiles()
    @State private var addonSubsKey = ""
    private struct AddonSubtitleFetchOwner: Equatable {
        let player: ObjectIdentifier
        let load: PlayerLoadToken
        let target: PlaybackMutationTarget
        let credential: CredentialScopeRegistry.Capture
        let applicationEpoch: UUID
        let query: SubtitleAddonService.QueryIdentity
    }
    @State private var addonSubsOwner: AddonSubtitleFetchOwner?
    @State private var streamSubtitleSession = UUID()
    @State private var automaticCaptionRequest = UUID()
    @State private var addonSubsLoadLifetime: SubtitlePoolClient.ContributionLoad?
    @State private var addonSubsRequests = SubtitleAddonService.DiscoveryState()
    @State private var addonSubsResolution = SubtitleAddonService.ResolutionState()


    // Community-subtitle system (pooled subs P2, sync offset P3, embedded upload P4). All fail-soft + gated.
    @State private var pooledSubs: [SubtitlePoolClient.PooledSubtitle] = []
    @State private var subtitlePoolRequests = SubtitlePoolClient.RequestOwnership()
    @State private var addedPooledIDs: Set<Int> = []      // pooled subs already loaded into the player
    @State private var embeddedUploadDone = false         // the embedded-track upload ran once this session
    @State private var embeddedContributionTask: Task<Void, Never>?
    @State private var embeddedContributionLoad: SubtitlePoolClient.ContributionLoad?
    @State private var langContributeDone = false         // the container language-index contribute ran once this session
    @State private var offsetCaptureTask: Task<Void, Never>?   // debounced postOffset on a manual sync change
    /// Stable local subtitle-timing identity. This is independent from the richer community fingerprint below.
    @State private var subtitleTimingScope: SubtitleTimingScope?
    @State private var subtitleTimingGeneration = 0
    /// Subtitle timing (design section 7): the state machine, the saved hand timings and their player effects.
    /// "Automatic subtitle timing" and the remote community gate are read at every subtitle event. The quiet
    /// candidate check (design S4) only marks subtitles that fit and writes local diagnostic lines.
    @StateObject private var subtitleTiming = SubtitleTimingCoordinator(
        settingOn: SubtitleTimingGates.settingOn, communityGate: SubtitleTimingGates.communityOpen,
        candidates: SubtitleCandidateCheck(diagnose: SubtitleTimingGates.diagnose))
    /// The automatic attempt the player runs for the timing coordinator, so the next pick can cancel it.
    @State private var subtitleTimingAttemptRequest: UInt64?
    /// One consistent release fingerprint per playback session, so fetch/upload/offset all agree. Recomputed
    /// on a source switch or once the real duration/fps land (nil until first computed).
    @State private var subFingerprint: String?
    @State private var subFingerprintKey = ""             // curURL the fingerprint was built for

    // Load failure / recovery state (mirrors TVPlayerView).
    @State private var loadFailed = false            // playback couldn't start (dead/uncached link)
    // [src-probe] Diagnostic-only: wall-clock anchor for the CURRENT load attempt, stamped at every
    // (re)load / hop / switch entry, so every probe line can print elapsedSinceLoadStart for a readable
    // startup timeline. Pure instrumentation; nothing reads this to change behaviour.
    @State private var srcProbeLoadStart = Date()
    #if os(iOS) || os(macOS)
    @State private var avEngineFailed = false        // AVPlayer couldn't open this stream; fell back to libmpv
    /// AetherEngine failed for this playback and handed the source to libmpv (`demoteAetherToMPV`). One way.
    @State private var aetherEngineFailed = false
    /// Whether this playback mounts AetherEngine, LATCHED once at start like `engineLatch`, so a RemoteConfig
    /// refresh or a failed engine load can't swap the surface mid-play. Only `demoteAetherToMPV` and a manual
    /// engine pick leave it.
    @State private var aetherLatch: Bool?
    /// Exact item observed by the surface-stall watchdog. An AVPlayer replacement advances this value, fencing
    /// a stale watchdog callback away from the new item.
    @State private var avStallWatchdogItemGeneration: UInt64?
    /// A policy-authorized same-mount AV item replacement does not issue the normal load timer. Keep an
    /// explicit owner until its replacement item renders a frame, otherwise `hasStartedPlaying = false`
    /// disables the ordinary stall watchdog and a blank replacement can persist indefinitely.
    @State private var avReplacementFirstFrameOwner: AVReplacementFirstFrameOwner?
    @State private var avReplacementFirstFrameDeadlineTask: Task<Void, Never>?
    /// No MPV surface is constructed until the retiring AV/remux route acknowledges producer unwind.
    @State private var avToMPVHandoff: AVToMPVHandoff?
    @State private var avToMPVHandoffBlocked = false
    @State private var avToMPVHandoffTask: Task<Void, Never>?
    /// A direct source gets one AVPlayer -> MPV no-frame opportunity, bound to the exact media identity.
    @State private var directAVNoFrameRecovery: DirectAVNoFrameRecovery?
    /// The engine routing decision, LATCHED once at playback start (onAppear). Routing inputs are not all
    /// constant (`PlayerEngineRouter.dvRemuxEnabled(dvDisplayCapable:)` reads a RemoteConfig snapshot that can
    /// refresh mid-session), and `useAVPlayerEngine` is re-evaluated on every body render, so an unlatched flip
    /// yanked a playing stream into the other engine minutes in (the mid-playback "auto-switch to DV" report).
    /// Engine choice happens ONLY at start; the sole later transition is the failure demotion (avEngineFailed).
    @State private var engineLatch: Bool?
    /// Source-timeline origin handed to a newly mounted AVPlayer surface. nil uses the immutable launch input;
    /// a manual engine swap replaces it with the live position before SwiftUI constructs the new host view.
    @State private var avSurfaceResumeOrigin: Double?
    /// Quality signature of what is playing RIGHT NOW (iOS port of TVPlayerView.curHint). Seeded from the
    /// launch signature (`recordQualityText`) and re-set in `switchStream` to the switched-to stream, so the
    /// DV gate (`activeAVPlayerWouldRemux`) and the DV display-mode plumbing (`contentIsDolbyVision`) judge the
    /// ACTIVE source after an in-player source switch across DV-ness, not the immutable launch source.
    @State private var curHint: String?
    /// Set when the AVPlayer engine failed and we demoted to libmpv. Error events from the dismounting
    /// AVPlayer engine can still land shortly after the swap; anything inside this grace window is stale and
    /// must not burn the fresh mpv load's retry budget (or paint the error overlay over a recovering play).
    @State private var avDemotedAt: Date?
    /// ENGINE OF ORIGIN for that grace window (W2-A item 3a). `endFileError` is a SHARED channel - the AVPlayer
    /// engine emits on it and so does libmpv - so a purely time-based grace can also swallow the INCOMING
    /// engine's own honest failure and cost the whole post-demote timeout. The demote (and the manual engine
    /// switch) captures the OUTGOING load's token here; PlayerLoadToken is UUID-backed, so it can never collide
    /// with the load that follows. Untagged events keep the old swallow: unattributable means "assume stale".
    @State private var demotedEngineLoadToken: PlayerLoadToken?
    /// Only the viewer's current AirPlay switch may redirect a startup timeout
    /// back to the local player. A source swap, episode or retry retires it.
    @State private var airPlayAttempt: (episode: Int, source: Int, retry: Int)?
    /// Transient engine notice ("Dolby Vision fallback…"), shown as a small capsule and auto-dismissed.
    @State private var engineNotice: String?
    @State private var engineNoticeTask: Task<Void, Never>?
    /// AVPlayer-only START watchdog (parity with tvOS). AVPlayer can mount its surface and present chrome yet
    /// never produce a playable frame (no item .failed, no timePos tick) for an undecodable/large DV link, so
    /// the shared 30s loadTimeout leaves the user staring at dead chrome. When AVFoundation is the active engine
    /// and no frame has arrived after `avStartWatchdogSeconds`, demote to libmpv IN PLACE on the SAME URL. A
    /// stream that IS producing frames cancels this in the timePos handler, so a genuine play is never demoted.
    /// NOT armed for libmpv (torrents legitimately warm up far longer under loadTimeout / torrent warm-up).
    @State private var avStartWatchdog: Task<Void, Never>?
    // 20s, not 5s: this watchdog only ever arms for the DV remux (non-HLS AVPlayer), and the remux must mux its
    // FIRST fragment (~1s of 4K) from the debrid source before AVPlayer can present a frame, so its first-frame
    // time over debrid routinely reaches ~10-13s (libmpv on the same link took ~13s here). A 5s deadline demoted
    // a perfectly-working DV remux to mpv HDR10 before it ever rendered. 20s covers the remux startup while still
    // catching a genuinely-dead mount (the 30s loadTimeout + AVPlayer's own .failed path remain the backstops).
    // Since the progress-aware rework this fixed wall only governs NON-remux AVPlayer mounts; a mounted remux
    // uses the stall/ceiling pair below (mirrors tvOS TVPlayerView).
    private let avStartWatchdogSeconds: Double = 20
    private let avRemuxAttachWatchdogSeconds = AppleAVStartWatchdogPolicy.remoteAttachTimeout(
        controlResourceTimeout: VortXExternalEngine.controlResourceTimeoutSeconds,
        signallingTimeout: VortXRemoteRemuxMount.signallingTimeoutSeconds)
    private let avReplacementFirstFrameDeadlineSeconds: Double = 20
    // Progress-aware remux demote thresholds (the 0.3.13 field fix, tvOS twin in TVPlayerView): demote only on
    // a TRUE stall (no new muxed bytes / segments / classify-init flips for the whole window) or at a generous
    // hard ceiling, never merely because a heavy still-downloading 4K DV source needed longer than a fixed wall
    // to first-frame. A genuinely dead source still fails fast via the remux's own open/read timeouts -> the
    // HLS 404 -> AVPlayer .failed demote, independent of this watchdog.
    private let avRemuxStallDemoteSeconds: Double = 15
    private let avRemuxStartHardCeilingSeconds: Double = 120
    /// Post-demote start budget for the libmpv leg (W2-A item 3b; tvOS twin in TVPlayerView). A demote disarms
    /// the fast progress-aware watchdog by construction, so the ONLY owner of the mpv re-load used to be the
    /// plain 30s timer: 15s of stall plus 30s of mpv on the very same url before anything marked the source dead.
    /// 12s matches the stall window that just expired and is safe to shorten because it is not a wall -
    /// `handleStartTimeout` EXTENDS by 20s whenever the buffered edge advanced since it armed, so an mpv leg
    /// that is genuinely pulling bytes keeps its long budget and only a second silent leg pays the 12s.
    private let avPostDemoteStartTimeoutSeconds: Double = 12
    /// When the AVPlayer start watchdog was armed for the current mount; drives the [dv] time-to-first-frame
    /// line when the timePos handler disarms it. Cleared (one-shot) by that handler.
    @State private var avWatchdogArmedAt: Date?
    #endif
    @State private var loadErrorMsg = ""
    /// CW-resume only: set once we've waited for a freshly-loaded source after the stored link failed, so the
    /// wait-and-hop runs at most once per playback (no unbounded loop). Reset on each new media load.
    @State private var awaitedFreshSources = false
    @State private var hasStartedPlaying = false
    @State private var firstFrameCover = PlayerFirstFrameCoverPolicy<PlayerLoadToken>()
    /// Wall-clock uptime of the genuine first-frame event (set only alongside the true `hasStartedPlaying =
    /// true` transition below, never at the "foreground re-mount was not issued, restore the playing state"
    /// site - that one never actually stopped presentation, so resetting this there would wrongly reopen the
    /// trickplay settle window). Nil until the first real frame of this playback has rendered. Drives
    /// `TrickplayPresentationReadinessPolicy` so a capture cannot land in the startup window the report ties
    /// to a drop burst (report item 8).
    @State private var firstFrameRenderedAt: TimeInterval?
    /// A per-playback token for external-sync sessions: fresh per view instance (so a rewatch of the same
    /// title scrobbles again) and re-minted on a genuine episode advance. A same-title recovery reload
    /// (source hop / demote / retry) keeps it unchanged, so the scrobble coordinator's once-latches survive
    /// and a completion recorded before the reload is never re-sent.
    @State private var playbackSessionID = UUID().uuidString
#if os(iOS)
    @State private var playbackIdleTimerOwner = UUID()
#endif
    /// Latest mpv "seekable" flag. Defaults true so a VOD is never mis-flagged live before mpv reports;
    /// only consulted by `effectivelyLive` AFTER `hasStartedPlaying`. A true live feed stays false.
    @State private var isSeekable = true
    @State private var loadTimeout: Task<Void, Never>?
    @State private var playbackDeadlineClock = PlaybackActiveTimeClock()
    @State private var recoveryPauseOwner: PlayerLoadToken?
    @State private var recoveryPauseIntent = false
    @State private var recoveryPauseTarget: Double = 0
    @State private var engineSurfaceTransfer: AppleEngineSurfaceTransfer<
        PlayerLoadToken, DeferredResumeSeekReconciliationPolicy.SurfaceContext
    >?
    @State private var reconnecting = false          // showing the "Recovering…" auto-retry state
    @State private var reconnectMsg = "Recovering…"
    @State private var autoRetryCount = 0
    @State private var autoRetryTask: Task<Void, Never>?
    private let maxAutoRetries = 2
    private let autoRetryBackoff = 1.2
    // The active stream (changes on a manual source switch or an automatic failover hop), seeded from
    // the launch url/headers in onAppear so the first load is unchanged.
    @State private var delayedLiveMount: LiveProgrammePlayback.Mount?
    @State private var liveSeekPending = false
    @State private var curURL: URL?
    @State private var curHeaders: [String: String]?
    @State private var curIsTorrent = false
    @State private var curSourceStream: CoreStream?
    @StateObject private var movieFiles = MovieFileChooser()
    @State private var torrentWarmupsUsed = 0          // bounded torrent peer-discovery warm-up rounds
    @State private var torrentStatus: TorrentWarmup.Status?
    @State private var torrentReadSeek: (source: Int, episode: Int, time: ContinuousClock.Instant)?
    // Auto-failover: when a source spends its retry / stall budget, hop to the best-ranked UNTRIED
    // source instead of dropping the viewer at the error overlay (parity with tvOS).
    @State private var exhaustedURLs: Set<URL> = []
    @State private var sourceHops = 0
    private let maxSourceHops = 4
    // Whether the CURRENTLY loading source was explicitly chosen by the user (seeded from
    // `startedFromExplicitPick`, updated on every in-player source/quality pick and auto-hop). An
    // explicit pick is retried in place on a start-timeout instead of hopping to a different source.
    @State private var currentPickWasExplicit = false
    /// The playing item reached its first frame and anchored the series (`rememberWatchedSourceClass`).
    @State private var seriesItemAnchored = false
    @State private var mountedInstallation: String?
    @State private var recoveringWatchedRelease = false
    /// True while the INITIAL source is a Continue-Watching resume (see startedFromResume). Cleared once the
    /// player switches to any other source, so only the first stored-link attempt gets resume-hop treatment.
    @State private var currentPlaybackIsResume = false
    /// One automatic quality replacement per episode, including any language retry of that advance.
    @State private var qualityFloorHopUsed = false
    /// True once this player has switched in place to another episode (prepared, end-of-episode, Next or the
    /// episode list). The player starts outside the binge, so a fresh start never meets the decoded floor.
    @State private var currentEpisodeIsInPlayerAdvance = false
    /// True once a resume has already re-selected its SAME source (re-resolved a fresh link for the same file)
    /// after a stale-link failure, so a second failure hops to a DIFFERENT source instead of looping on it.
    @State private var resumeSourceReresolved = false
    /// A native-debrid signed URL is disposable transport state. Keep its one permitted refresh fenced to the
    /// exact mount so a late provider result cannot remount an older episode/source/engine request.
    @State private var nativeDebridFreshLinkRecovery = NativeDebridFreshLinkRecoveryState()
    /// When the app was last suspended while this player stayed mounted, so the foreground hook knows HOW LONG
    /// it was away. Nothing on-device can tell a live debrid link from an expired one, and re-minting a healthy
    /// one would cost the viewer a reload for nothing, so the suspension length is the only honest gate.
    /// Mirrors TVPlayerView.
    @State private var suspendedAt: Date?
    /// The play head at that same moment. `keepPlayingInBackground` defaults ON, so the audio really does keep
    /// running while backgrounded and a position that MOVED across the suspension proves the mount survived it -
    /// the only cheap, honest evidence that a revalidation would cost the viewer a reload for nothing. nil (no
    /// stamp) is "in doubt": revalidate. Mirrors TVPlayerView.
    @State private var suspendedTimePos: Double?
    /// A suspension shorter than this leaves the mount alone: the stored debrid link is almost certainly still
    /// valid and today's recovery ladder covers the rare miss. Past it the link has plausibly expired, and
    /// re-minting here saves the stall-watchdog wait that used to precede it (diag-21).
    private let mountRevalidationSuspensionSeconds: TimeInterval = 60
    /// How far the play head must have moved across a suspension to count as "it kept playing".
    private let healthyForegroundProgressSeconds: Double = 1
    /// True once this foreground has already booked its one delayed loopback re-check, so a foreground can never
    /// queue more than one (no busy loop). Cleared on every foreground entry.
    @State private var foregroundMountRecheckArmed = false
    @State private var foregroundMountRevalidation = ForegroundMountRevalidation<PlayerLoadToken>()
    /// How long the delayed re-check waits. `VortxNativeServer` clears `publishedPort` on background and only
    /// restarts at scenePhase `.active`, which lands AFTER `willEnterForeground`, so at revalidation time
    /// `StremioServer.base` still names the dead port and the heal below can prove nothing. One re-check past
    /// the restart is what makes the heal reachable at all.
    private let foregroundMountRecheckDelay: TimeInterval = 2.0
    /// The load the mid-play failure handler has already claimed. `PlayerLoadToken` changes on every (re)load,
    /// so recording it makes a SECOND mid-play error on the same mount inert while a genuinely new mount can
    /// still fail - the once-per-load latch that keeps the handler from ping-ponging with the stall watchdog.
    @State private var midPlayFailureOwner: PlayerLoadToken?
    /// Where the viewer actually was when a MID-PLAY failure handed the load to the recovery ladder. tvOS keeps
    /// a writable `resumeSeconds` @State and simply moves it; here `resumeSeconds` is an immutable view input,
    /// so without this the ladder - which runs with `hasStartedPlaying` already cleared - would resume at THIS
    /// load's origin and restart the episode from the beginning. Read by `retryResumeTarget()` and the failover
    /// hop, and cleared the moment the next mount either first-frames or is replaced.
    @State private var midPlayFailureResume: Double?
    /// Mid-play recoveries handed to the ladder on THIS mount. Deliberately NOT cleared by the first frame:
    /// `autoRetryCount` and `recoveryDeadline` are, so a source that frames for a tick and re-dies replenished
    /// every budget it had just spent and looped at roughly a reload a second, forever (a truncated file; a
    /// debrid link that 403s after its first range). Cleared only where the mount genuinely changes: a manual
    /// source pick, and a successful hop to a DIFFERENT source. Mirrors TVPlayerView.
    @State private var midPlayRecoveryCount = 0
    /// After this many mid-play recoveries on one mount, the source itself is the problem: stop re-loading it
    /// and hop, which is bounded by `sourceHops` and ends on the error overlay.
    private let maxMidPlayRecoveries = 3
    // First-buffer grace for a big 4K remux on slow debrid: a start-timeout that fires while bytes are
    // still arriving (the demuxer-cache edge advanced since the last watchdog arm) extends the wait
    // rather than declaring the source dead. Bounded by the number of extensions and the overall
    // recovery deadline, so a genuinely stalled source still errors.
    @State private var lastBufferedAtWatchdog = -1.0
    @State private var bufferGraceUsed = 0
    private let maxBufferGraceExtensions = 3      // up to ~3×20s extra on top of the 30s watchdog, deadline-capped
    /// EVIDENCE, not a control (tvOS twin in TVPlayerView): true only while the demote about to run followed
    /// POSITIVE dead-input proof (`MountProgress.inputProvablyDead` at the start-watchdog branch), as opposed to
    /// a renderer-only failure (AVFoundation cannot demux a source libmpv handles). Only that first case earns
    /// the shortened `avPostDemoteStartTimeoutSeconds` budget; #76 says a healthy-source renderer demote MUST
    /// keep the full 30s, because libmpv legitimately needs more than 12s to first-frame a cold 4K DV url. Set
    /// immediately before the demote call and consumed (cleared) as the first statement of
    /// `demoteAVPlayerToMPV`, so it can never leak into an unrelated later demote.
    @State private var demoteFollowedDeadInput = false
    @State private var recoveryDeadline: Task<Void, Never>?
    private let maxRecoverySeconds: Double = 150
    // Mid-playback stall recovery: a watchdog reloads / hops when the position freezes while NOT
    // buffering or paused (the black-screen / hard-stall case), bounded so a dead source still errors.
    @State private var stallWatchdog: Task<Void, Never>?
    @State private var lastObservedTime = -1.0
    @State private var stalledTicks = 0
    @State private var stallRecoveries = 0
    @State private var stallStableProgressTicks = 0
    @State private var repeatedBuffering = PlayerRepeatedBufferingWindow<PlayerLoadToken>()
    @State private var repeatedBufferingNoticeOwner: PlayerLoadToken?
    @State private var localNNTPStallRecovery = LocalNNTPStallRecovery<PlayerLoadToken>()

    // Skip intro / outro (chapter-derived + crowd-sourced timings), shown as a pill while controls hide.
    @State private var skipTimeline = SkipTimeline(segments: [], protectedUntil: 0)
    @State private var skipTimingPending = false
    private var skipSegments: [SkipSegment] { skipTimeline.segments }
    @State private var chapterFractions: [Double] = []   // chapter boundary positions (0...1) for scrubber ticks
    @State private var chapterInventoryOwner: PlayerChapterInventoryOwner?
    @State private var chapterInventoryCount = 0
    @State private var upNextSuppressed = false           // user tapped Watch Credits: hide the band + don't auto-advance this episode
    @State private var apiSkipCandidates: [SegmentCandidate] = []
    @State private var currentSkip: SkipSegment?
    /// The authoritative countdown lives in the tick ledger: `advance` writes its position on every tick.
    /// Body reads the rendered copy, which changes only when something visible does.
    @State private var autoSkipCountdownShown = AutoSkipCountdownState()
    private var autoSkipCountdown: AutoSkipCountdownState {
        get { tickLedger.autoSkipCountdown }
        nonmutating set {
            tickLedger.autoSkipCountdown = newValue
            let shown = newValue.renderedState
            if shown != autoSkipCountdownShown { autoSkipCountdownShown = shown }
        }
    }
    @State private var autoSkipDelaySeconds = AutoSkipSettings.delaySeconds()
    @State private var autoSkipKinds = AutoSkipKinds()
    @State private var skipFetchOwner: SkipLookupRequestOwner<PlayerLoadToken>?
    @State private var skipFetchAttempt: UUID?
    @State private var skipFetchTask: Task<Void, Never>?

    // Playback-info overlay rows, refreshed while the Info panel is open.
    @State private var infoRows: [(String, String)] = []

    // The body is split into three chained views because Xcode 26 cannot type-check the whole modifier
    // chain in reasonable time (Xcode 27 can). Order and behaviour are unchanged.
    private var playerSceneBase: some View {
        PlayerLayer {
            // ONE full-chrome player for every stream on every platform (Gap 1). Adaptive-HLS (.m3u8) on iOS
            // used to mount the bare `HLSPlayerView` (no track selection / episode nav / skip pill / trickplay /
            // subtitle add-ons / speed / chapters / engine switch); it now flows through `mpvBody` -> the same
            // `playerSurface` the rest of the app uses, where `PlayerEngineRouter` routes HLS to the full-chrome
            // `AVPlayerEngineView` (native ABR + AirPlay + PiP) and a dead HLS link demotes to libmpv in place via
            // the engine's endFileError path (see handleProperty), matching the old bare-path onLoadFailed. macOS
            // keeps HLS on libmpv (the router's HLS rule is iOS/tvOS only; its node server transcodes HLS) and
            // tvOS routes HLS in TVPlayerView, both unchanged.
            mpvBody
        }
        // Every control in the player (panels, toggles, spinners) carries the chosen accent, however the
        // player was presented (a cover on iPhone, a window-root overlay on Mac).
        .tint(Theme.Palette.accent)
        // Ambient-hero gate: the browse UI (and any mounted in-hero trailer clip) stays alive UNDER this
        // fullscreen player, so signal "a player is up" for as long as this screen is mounted - the hero
        // views unmount their looping libmpv clip on it, instead of decoding a 1080p trailer beneath the
        // whole movie (micro stutter + audio crackle on every stream).
        .onAppear {
            FullscreenPlaybackGate.shared.playerDidAppear(playbackGateToken)
            if !isTrailer { RecentPlayback.shared.record(.begin, screen: playbackGateToken) }
            LoopbackPlaybackAssertion.begin(for: url)
        }
    }

    private var playerSceneWithPartyIdentityObservers: some View {
        playerSceneBase
        .task(id: jellyfinWatchLoad) { await syncJellyfinWatchIfNeeded() }
        .onValueChange(of: watchPartyScenePhase) { phase in
            watchPartyPanelModel?.setChatForeground(phase == .active)
            if phase == .active { restoreWatchPartyPlayer() }
        }
        .onValueChange(of: watchPartyCommittedLoad) { _ in
            invalidateWatchPartyOwner()
            restoreWatchPartyPlayer()
        }
        .onAppear { restoreWatchPartyPlayer() }
        .onReceive(WatchPartyLobby.shared.$connected.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)) { connected in
            if connected { restoreWatchPartyPlayer() }
            else if !showWatchParty, watchPartyPanelModel != nil { invalidateWatchPartyOwner() }
        }
    }

    private var playerSceneWithPartyPlaybackObservers: some View {
        playerSceneWithPartyIdentityObservers
        .onReceive(WatchPartyPendingInvite.shared.$revision) { _ in
            if WatchPartyPendingInvite.shared.hasInvite && !showWatchParty { beginWatchParty() }
        }
    }

    private var playerSceneWithWatchPartyOwnership: some View {
        playerSceneWithPartyPlaybackObservers
        .onReceive(ProfileStore.shared.$activeID.dropFirst()) { _ in invalidateWatchPartyOwner() }
        .onReceive(watchPartyAuthOwner.$account) { account in
            // Published delivers before assignment. A refreshed name is still the same account.
            if account?.id != watchPartyAuthOwner.account?.id { invalidateWatchPartyOwner() }
        }
        .onReceive(watchPartyAuthOwner.$isSignedIn) { signedIn in
            if !signedIn { invalidateWatchPartyOwner() }
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteConfig.didInstall)
            .merge(with: NotificationCenter.default.publisher(for: WatchPartyPreference.changed))) { _ in
            watchPartyEnabled = WatchPartyPanelModel.betaEnabled
            if !watchPartyEnabled { invalidateWatchPartyOwner() }
        }
        .onReceive(ProfileStore.shared.$profiles.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if watchPartyPanelModel?.profileIsCurrent == false { invalidateWatchPartyOwner() }
        }
        .onReceive(ProfileStore.shared.$pickedThisLaunch.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if watchPartyPanelModel?.profileIsCurrent == false { invalidateWatchPartyOwner() }
        }
        .onValueChange(of: speed) { value in
            if value != 1, watchPartyPanelModel != nil { invalidateWatchPartyOwner() }
        }
        .onValueChange(of: castOwnsPlayback) { casting in
            if casting, watchPartyPanelModel != nil { invalidateWatchPartyOwner() }
        }
    }

    private func playerChatTicket(eligible: @autoclosure () -> Bool) -> UUID? {
        guard partyLobby.chatTicket != nil, !showWatchParty, !isLocked, !stillWatchingPrompt,
              !playbackExited, !loadFailed, !castOwnsPlayback, watchPartyScenePhase == .active,
              eligible() else { return nil }
        return partyLobby.playerChatTicket(for: watchPartyOwnerGeneration, model: watchPartyPanelModel)
    }

    @ViewBuilder private func partyChatPane(_ ticket: UUID?) -> some View {
        if let ticket, let model = watchPartyPanelModel {
            WatchPartyPlayerChat(model: model, ticket: ticket, interaction: noteInteraction) {
                partyLobby.toggleChat(ticket)
                noteInteraction()
            }
            .background {
                // The split layout reserves the whole picture for video. Give the clear
                // sidebar real title artwork to refract without running a second video.
                Group {
                    if let poster = curMeta?.poster {
                        FallbackArtwork(urls: [poster], maxPixel: 320)
                            .scaleEffect(1.12)
                            .blur(radius: 16)
                            .opacity(0.62)
                    } else {
                        RadialGradient(colors: [Theme.Palette.textPrimary.opacity(0.08), .clear],
                                       center: .topTrailing, startRadius: 0, endRadius: 500)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .padding(8)
        }
    }

    var body: some View {
        // The keyboard can change the aspect ratio on iPad. Switch the layout
        // in place so the player, focused editor and draft keep their identity.
        GeometryReader { viewport in
            let ticket = partyLobby.chatExpanded ? playerChatTicket(eligible: currentWatchPartyContext != nil) : nil
            let size = viewport.size
            // Leave at least 300 points beside the 268-point chat for all five transport buttons.
            let stacked = size.width < 568 || size.width < size.height || (size.width < 620 && size.height >= 360)
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                PlayerLayer { playerContent }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let ticket {
                    partyChatPane(ticket)
                        .frame(width: stacked ? nil : min(380, max(268, size.width * 0.30)),
                               height: stacked ? min(400, max(200, size.height * 0.48), size.height * 0.66) : nil)
                }
            }
        }
    }

    private var playerContent: some View {
        playerSceneWithWatchPartyOwnership
        .movieFileDialog(movieFiles)
        // The timing notice and the ear bar: over the top of the picture, outside every alert, panel and
        // sheet. The notice is never focusable (design 5.10); the bar takes its own presses (design S3).
        .overlay(alignment: .top) {
            let earPress: @MainActor (SubtitleEarTool.Control) -> Void = { subtitleTiming.earPress($0) }
            let earAnswer: @MainActor (SubtitleEarTool.Answer) -> Void = { subtitleTiming.earAnswer($0) }
            let earClose: @MainActor () -> Void = { subtitleTiming.closeTool(.ear) }
            VStack(spacing: Theme.Space.sm) {
                if let ear = subtitleTiming.earTool {
                    SubtitleEarTimingBar(tool: ear, onPress: earPress, onAnswer: earAnswer, onClose: earClose)
                }
                SubtitleTimingNoticeView(notice: subtitleTiming.notice)
            }
            .padding(.top, 72)
            .animation(.easeInOut(duration: 0.2), value: subtitleTiming.notice)
            .animation(.easeInOut(duration: 0.2), value: subtitleTiming.earTool)
        }
        // A viewer's own subtitle file (design S6): the picker the subtitle list's last row opens, and on Mac a
        // file dropped onto the player window.
        .modifier(viewerSubtitleFileTargets)
        // The hand tools follow the viewer's pauses; leaving the Timing page closes the line picker unchanged.
        .onValueChange(of: isPaused) { paused in
            if paused { subtitleTiming.playbackPaused(atMs: subtitleTimingPositionMs, byTool: false) }
            else { subtitleTiming.playbackResumed() }
        }
        .onValueChange(of: panel == .subtitleSettings) { onTimingPage in
            if !onTimingPage { subtitleTiming.closeTool(.line) }
        }
        // A verdict or a step lands while the Timing page is open: its status and rows follow the machine.
        .onValueChange(of: subtitleTiming.state) { _ in
            if let open = panel, open == .subtitleSettings { panelRows = rows(for: open) }
        }
        // The fit marks of design S4 land after a quiet check; the open subtitle list shows them.
        .onValueChange(of: subtitleTiming.fits) { _ in refreshAddonSubtitleRows() }
        // Panels and the failure screen list sources, so they follow every engine change.
        .onValueChange(of: panel != nil || loadFailed) { listsSources in engineChanges.followAll(listsSources) }
        .onValueChange(of: browserExpired) { invalid in
            guard invalid else { return }
            if panel != .episodes || loadFailed { playerBrowser = nil }
            else { closePlayerBrowser() }
        }
        // A first frame, remote resume or dismissed dialog re-arms a visible bar. The original
        // one-shot timer could expire during loading/pausing and never run again until another tap.
        .onValueChange(of: controlsAutoHideEligible) { _ in refreshControlsAutoHide() }
        .onValueChange(of: core.streamsEpoch) { _ in
            establishSubtitleTimingScopeIfAvailable()
        }
        .onValueChange(of: authoritativeSeriesEpisodes?.rows) { _ in
            if playerBrowser != nil && !openPlayerBrowser(refreshing: true) { closePlayerBrowser() }
        }
        .onValueChange(of: allEpisodeRefs) { _ in
            consumePendingManualEpisodeNavigationIfReady()
        }
        // Position writes refresh the countdown themselves; a new or cleared duration must too.
        .onValueChange(of: duration) { _ in refreshUpNextRemaining() }
        .onValueChange(of: sourceSwitchGeneration) { _ in
            fetchSkipTimestamps()
            cancelDirectResumeInventoryRefresh()
            clearPendingManualEpisodeNavigation(reason: "source replacement")
            episodeInventoryUnavailable = false
            hydrateDirectResumeSeriesInventory()
        }
        .onDisappear {
            invalidateWatchPartyOwner()
            embeddedContributionLoad?.retire(); embeddedContributionLoad = nil
            embeddedContributionTask?.cancel(); embeddedContributionTask = nil
            FullscreenPlaybackGate.shared.playerDidDisappear(playbackGateToken)
            RecentPlayback.shared.record(.closed, screen: playbackGateToken)
            LoopbackPlaybackAssertion.end()
        }
    }

    #if os(iOS) || os(macOS)
    /// User-invoked mid-title engine override (P3, #76). nil = automatic (the latch/route decides); true = the
    /// viewer forced AVPlayer; false = the viewer forced libmpv. Supersedes the latch so `playerSurface`
    /// re-renders the other engine on the SAME view; `avEngineFailed` still wins (a failed manual AVPlayer pick
    /// falls back to libmpv, no loop).
    @State private var manualEngineAVPlayer: Bool?
    @State private var engineSurfaceURLOverride: URL?
    @State private var engineSurfaceHeadersOverride: [String: String]?
    @State private var engineSurfaceUsesActiveTuple = false

    /// Whether to mount the AVFoundation engine instead of libmpv for this stream. In `auto`: remote HLS routes
    /// here for native ABR + AirPlay + PiP (Gap 1: through the full chrome now, not the old bare HLSPlayerView),
    /// and a **Dolby Vision** stream in an AVPlayer-playable container (MP4/MOV/M4V) auto-routes here for true DV
    /// passthrough (libmpv only tone-maps DV to SDR). The
    /// override (Always libmpv / Prefer AVPlayer) still wins. On an AVPlayer load failure we fall back to libmpv
    /// for this stream (`avEngineFailed`). The DV flag comes from the launching stream's quality text.
    private var useAVPlayerEngine: Bool {
        if useAetherEngine { return false }
        if avEngineFailed || avToMPVHandoff != nil || avToMPVHandoffBlocked { return false }
        if let forced = manualEngineAVPlayer { return forced }   // P3: the viewer's mid-title engine pick wins over the latch
        return engineLatch ?? routedToAVPlayer
    }

    /// The viewer chose AetherEngine for this playback, in Settings or the per-source menu. Latched at start
    /// (`aetherLatch`); a failure demotes to libmpv and a manual engine pick moves to the picked engine.
    private var useAetherEngine: Bool {
        if (curURL ?? url).scheme == "vortx-plex" { return false }
        if aetherEngineFailed || manualEngineAVPlayer != nil || avToMPVHandoff != nil || avToMPVHandoffBlocked {
            return false
        }
        return aetherLatch ?? routedToAether
    }

    /// The raw AetherEngine choice, consulted once to seed `aetherLatch`. Trailers and a yt-direct adaptive pair
    /// (its separate audio needs libmpv) never take it.
    private var routedToAether: Bool {
        if (curURL ?? url).scheme == "vortx-plex" { return false }
        #if VORTX_AETHER_ENGINE
        guard downloadedPlayback?.record.isHLSOffline != true,
              !isTrailer, audioSidecarURL == nil, PlayerEngineRouter.aetherEngineAvailable else { return false }
        return (initialEnginePreference ?? PlayerEngineRouter.currentOverride) == .aether
        #else
        return false
        #endif
    }

    /// The active source can be offered to the bundled runtime without a separate audio URL.
    private var canUseAetherEngine: Bool {
        if (curURL ?? url).scheme == "vortx-plex" { return false }
        #if VORTX_AETHER_ENGINE
        return !isTrailer && ((curURL ?? url) != url || audioSidecarURL == nil)
            && PlayerEngineRouter.aetherEngineAvailable
        #else
        return false
        #endif
    }

    /// Recovery still carries a binary AVPlayer/libmpv intent. Aether stays visible while
    /// that transaction finishes, and can be selected once the current source is owned.
    private var aetherEngineSwitchReady: Bool {
        canUseAetherEngine && coordinator.player?.activeLoadToken != nil
            && pendingAdvance == nil && supersededAdvance == nil && !hasUncommittedIssuedMedia
            && !nativeDebridFreshLinkRecovery.freshLinkInFlight && !reconnecting && autoRetryTask == nil
            && avToMPVHandoff == nil && !avToMPVHandoffBlocked
    }

    /// Whether the mounted engine is AetherEngine, whose failures hand the source to libmpv (`demoteAetherToMPV`).
    private var isAetherEngineActive: Bool {
        #if VORTX_AETHER_ENGINE
        return coordinator.player is AetherEngineController
        #else
        return false
        #endif
    }

    /// AetherEngine gets the same playback inputs as the libmpv surface; it plays loopback and remote HTTP alike.
    @ViewBuilder private var aetherSurface: some View {
        #if VORTX_AETHER_ENGINE
        let mpvSurfacePlayback = self.mpvSurfacePlayback
        AetherEngineView(coordinator: coordinator)
            .play(mpvSurfacePlayback.url, headers: mpvSurfacePlayback.headers,
                  audioSidecar: mpvSurfacePlayback.audioSidecar, isDolbyVision: mpvSurfacePlayback.isDolbyVision)
            .live(mpvSurfacePlayback.live)
            .resumeOrigin(mpvSurfacePlayback.live ? 0 : (avSurfaceResumeOrigin ?? episodeResumeOrigin))
            .initiallyPaused(enginePauseForSurface(engine: .libmpv))
            .onPropertyChange { _, name, data, token in handleProperty(name, data, loadToken: token) }
            .ignoresSafeArea()
        #else
        mpvSurface
        #endif
    }

    /// Whether AVPlayer can actually PLAY the ACTIVE stream, gating the "AVPlayer" row in the engine picker.
    /// The old form forced `.avfoundation` through the router, which returns AVPlayer for ANY non-torrent URL
    /// (the override bypasses every container rule), so it offered AVPlayer for a plain non-DV MKV/AVI/TS,
    /// then a pick mounted the DV remux on non-DV content (shouldDVRemux checks container only), classify
    /// rejected, and demote-bounced the position to 0. Gate on real playability instead: an AVPlayer-native
    /// container (mp4/mov/m4v/HLS), a Dolby Vision title the DV remux lane can carry, OR (#147) a non-DV
    /// Matroska title the PLAIN remux lane can carry (which is what restores the AVPlayer pick - and with it
    /// Picture in Picture - for ordinary MKVs, this time on a lane built for them). And gate on the ACTIVE
    /// source (curURL), not the immutable LAUNCH url, so an in-player switch to a torrent no longer offers a
    /// dead AVPlayer row that would feed a loopback torrent URL into AVPlayer.
    private var canUseAVPlayerEngine: Bool {
        if audioSidecarURL != nil { return false }
        let activeURL = curURL ?? url
        let loopback = PlayerEngineRouter.isLoopbackURL(activeURL)
        if curIsTorrent || (loopback && !PlayerEngineRouter.isLocalNNTPURL(activeURL)) { return false }
        return PlayerEngineRouter.isAVPlayerContainer(activeURL) || activeAVPlayerWouldRemux
            || activeAVPlayerWouldPlainRemux
    }

    /// True when routing the ACTIVE source to AVPlayer would mount the forward-only DV remux (a Dolby Vision
    /// title in a container AVFoundation cannot demux, with the remux lane enabled for this display). Drives
    /// both the engine-picker gate and the resume-floor suppression on a switch INTO such a mount. Uses the
    /// router's non-isolated predicates (dvRemuxEngaged + isDVRemuxCandidate), i.e. the exact
    /// condition AVPlayerEngine.loadFile's shouldDVRemux evaluates, without the @MainActor wrapper.
    /// `dvRemuxEngaged` (not `dvRemuxEnabled`) so an explicit "Prefer AVPlayer" pick predicts the same DV
    /// mount the engine will actually make; mirrors TVPlayerView.activeAVPlayerWouldRemux.
    private var activeAVPlayerWouldRemux: Bool {
        let activeURL = curURL ?? url
        let isDV = StreamRanking.isDolbyVision(curHint ?? recordQualityText ?? "")
        return isDV
            && PlayerEngineRouter.dvRemuxEngaged(dvDisplayCapable: DVDisplaySupport.isCapable)
            && PlayerEngineRouter.isDVRemuxCandidate(activeURL)
    }

    /// #147: true when routing the ACTIVE source to AVPlayer would mount the forward-only PLAIN (non-DV)
    /// remux: a non-DV Matroska source with the plain lane enabled and HLS delivery live. Re-opens the
    /// engine-picker AVPlayer row for plain MKVs (so a viewer can pick AVPlayer for Picture in Picture) and
    /// feeds the same resume-floor suppression a DV remux target gets (the plain mount is equally
    /// forward-only). Mirrors AVPlayerEngine.loadFile's `wantsPlainRemux` (minus the reactive force flag).
    private var activeAVPlayerWouldPlainRemux: Bool {
        let activeURL = curURL ?? url
        let isDV = StreamRanking.isDolbyVision(curHint ?? recordQualityText ?? "")
        return !isDV
            && VortXRemuxHLSServer.deliveryEnabled
            && PlayerEngineRouter.shouldPlainRemux(url: activeURL)
    }

    /// The raw routing computation. Consulted once to seed `engineLatch` (and for the first renders before
    /// onAppear runs); never re-consulted mid-playback, so a RemoteConfig refresh can't flip the engine live.
    private var routedToAVPlayer: Bool {
        // A yt-direct adaptive pair NEEDS libmpv (the audio sidecar rides mpv --audio-files; AVPlayer
        // would play the video-only stream silent), so it bypasses AVPlayer routing entirely.
        if audioSidecarURL != nil { return false }
        // V2 (trailerClientResolverV2): the resolver's HLS-master fallback hands a googlevideo manifest as the
        // trailer URL with NO sidecar, and router rule (4) below would divert any remote .m3u8 to AVPlayer,
        // which replays it under its own UA (googlevideo 403s a UA that does not match the minting client) and
        // bypasses the mpv trailer pipeline. Trailers always play on libmpv in practice already (today's mp4
        // trailer URLs take router rule (5) there), so under the flag pin EVERY trailer to libmpv. Inert when
        // the flag is off: the resolver then never returns a manifest and the pin is skipped.
        if isTrailer, YouTubeDirectResolver.isV2Enabled { return false }
        // Hard invariant: a trailer manifest must NEVER reach the router's AVPlayer HLS diversion (it would
        // drop the mpv path and 403 on the UA binding). Trips in debug if a .m3u8 trailer ever falls through
        // to the router below; compiled out of release builds.
        assert(!(isTrailer && PlayerEngineRouter.isHLS(url)),
               "trailer manifest must route to libmpv, never AVPlayer")
        let loopback = PlayerEngineRouter.isLoopbackURL(url) && !PlayerEngineRouter.isLocalNNTPURL(url)
        let isDV = StreamRanking.isDolbyVision(recordQualityText ?? "")
        // Pass this display's DV capability so the DV mandate holds on macOS too (DV -> the remux->AVPlayer
        // lane on any DV-capable display). Evaluated once at play start (this feeds engineLatch in onAppear).
        // The live delivery flag gates rule (4b)'s Matroska half: with the HLS delivery lane rolled back a
        // plain MKV stays on libmpv instead of attempting an AVPlayer mount the engine could not remux.
        let chosen = PlayerEngineRouter.engine(for: url, isTorrent: loopback, isDolbyVision: isDV,
                                               override: initialEnginePreference ?? PlayerEngineRouter.currentOverride,
                                               dvDisplayCapable: DVDisplaySupport.isCapable,
                                               plainRemuxDelivery: VortXRemuxHLSServer.deliveryEnabled)
        // [dv] routing probe: the first line of the DV trail (route -> mount -> classify -> fallback -> demote).
        // If engine is AVPlayer on a DV source it is the true-DV lane (VideoToolbox); if it is mpv here the DV
        // source tone-maps to HDR10. Emitted through the shared DEDUPLICATED breadcrumb (b210): this property
        // is re-evaluated on every render pass before `engineLatch` is seeded in onAppear, which wrote the same
        // decision 3-4x per load into the rolling export, and the breadcrumb also gives iOS/macOS the same
        // always-on route trail tvOS already had (DiagnosticsLog still mirrors into the probe log when
        // probing is on, so nothing an export used to carry is lost).
        let candidacy = PlayerEngineRouter.dvRemuxCandidacy(url)
        // The dvRemux field carries the VALUE and its SOURCE (user toggle / remote fleet value / display
        // default / explicit AVPlayer pick), so a routing flip is never diagnosed by elimination. Mirrors tvOS.
        DVRouteBreadcrumb.log("route file=\(VXProbeRedaction.identityToken(url.lastPathComponent)) ext=\(url.pathExtension) isDV=\(isDV) dvDisplayCapable=\(DVDisplaySupport.isCapable) candidate=\(candidacy.candidate) [\(candidacy.reason)] container=\(PlayerEngineRouter.isAVPlayerContainer(url)) \(PlayerEngineRouter.dvRemuxRouteDescription(dvDisplayCapable: DVDisplaySupport.isCapable)) -> engine=\(chosen.rawValue)")
        return chosen == .avfoundation
    }
    #endif

    /// Whether the active player engine is AVFoundation. Mirrors tvOS's runtime check (the mounted controller's
    /// type), so the chrome can hide the rows AVPlayer has no equivalent for: audio sync (setAudioDelay), audio
    /// output mode, and the hardware-decoding toggle. External add-on subtitles work on both engines; subtitle
    /// sync is exposed only when the selected path reports `subtitleDelayAvailable`.
    ///
    /// The MOUNTED controller's type is the truth whenever a controller exists, in BOTH directions: the old
    /// form only checked "is AVPlayerEngineController" and otherwise fell back to the routing intent, so with
    /// libmpv actually mounted but the route/latch still saying AVPlayer, the engine label + Settings rows
    /// claimed AVPlayer while HDR10 tone-mapped pixels were rendering (the "shows AVPlayer but plays libmpv"
    /// mislabel). Falls back to the routing decision only before any controller mounts, so the gate is still
    /// correct on the first render.
    private var isAVPlayerActive: Bool {
        if let mounted = coordinator.player { return mounted is AVPlayerEngineController }
        #if os(iOS) || os(macOS)
        return useAVPlayerEngine
        #else
        return false
        #endif
    }

    private var activeNativeLease: UsenetNodeClient.OperationLease? {
        if let pendingAdvance, pendingAdvance.issued { return pendingAdvance.debridRef?.nativeUsenetLease }
        if curURL == nil { return recordDebridRef?.nativeUsenetLease }
        return curDebridRef?.nativeUsenetLease
    }

    private func bindNativeSurface() {
        coordinator.nativePlaybackLease = activeNativeLease
    }

    /// The video surface: the AVFoundation engine when routed there, otherwise libmpv. Both bind to the same
    /// Coordinator and feed the same `handleProperty`, so the surrounding overlay drives either unchanged.
    @ViewBuilder private var playerSurface: some View {
        let _ = bindNativeSurface()
        #if os(iOS) || os(macOS)
        if avToMPVHandoff != nil || avToMPVHandoffBlocked {
            Color.black.ignoresSafeArea()
        } else if useAetherEngine {
            aetherSurface
        } else if useAVPlayerEngine {
            AVPlayerEngineView(coordinator: coordinator)
                // Pass the launching stream's Dolby Vision flag (same plumbing as mpvSurface and the tvOS
                // surface). Without it the first iOS/macOS native-DV MP4/MOV mount never armed the DV
                // watchdogs (audio-over-black, hev1/dvhe repair, DV diagnostics) that key off
                // contentIsDolbyVision; source switches were already covered via loadIntoPlayer.
                //
                // RAW url + headers, NEVER the initialPlayback proxy tuple. Routing decides on the RAW url
                // (routedToAVPlayer), but the mount used to feed the StremioServer 127.0.0.1 proxy rewrite
                // whenever the stream carried headers, so shouldDVRemux saw a loopback host, the DV remux
                // lane never mounted, the raw MKV load failed (no Matroska demuxer), and every header-carrying
                // DV title silently demoted to libmpv HDR10 while the chrome briefly claimed AVPlayer.
                // AVFoundation attaches the headers itself (AVURLAssetHTTPHeaderFieldsKey in loadFile) and
                // the remux server takes them directly; only libmpv (mpvSurface below) keeps the proxy.
                .play(engineSurfacePlayback.url, headers: engineSurfacePlayback.headers,
                      isDolbyVision: StreamRanking.isDolbyVision(
                        engineSurfaceUsesActiveTuple ? (curHint ?? recordQualityText ?? "") : (recordQualityText ?? "")))
                .live(engineSurfaceUsesActiveTuple ? isLive : initialIsLive)
                .resumeOrigin(avSurfaceResumeOrigin ?? episodeResumeOrigin)
                .initiallyPaused(enginePauseForSurface(engine: .avPlayer))
                .onPropertyChange { _, name, data, token in handleProperty(name, data, loadToken: token) }
                .ignoresSafeArea()
        } else {
            mpvSurface
        }
        #else
        mpvSurface
        #endif
    }

    private var mpvStartOrigin: Double? {
        guard !hasStartedPlaying else { return nil }
        let requested = avSurfaceResumeOrigin ?? episodeResumeOrigin
        guard requested.isFinite, requested > 0 else { return requested }
        let transferring = avSurfaceResumeOrigin != nil || avEngineFailed || engineSurfaceUsesActiveTuple
            || engineSurfaceTransfer != nil || pendingAdvance != nil || committedAdvanceResume != nil
        if PlayerEngineRouter.deferEpisodeStart(url, episode: isEpisodePlaybackContext,
                live: initialIsLive, trailer: isTrailer, torrent: recordIsTorrent,
                sidecar: audioSidecarURL != nil, handoff: transferring) {
            return nil
        }
        return requested
    }

    @ViewBuilder private var mpvSurface: some View {
        let mpvSurfacePlayback = self.mpvSurfacePlayback
        MPVMetalPlayerView(coordinator: coordinator)
            // libmpv KEEPS the proxied initialPlayback tuple: the embedded server applies per-stream headers
            // server-side (the official-Stremio path picky CDNs need) and rewrites HLS playlists for mpv.
            .play(mpvSurfacePlayback.url, headers: mpvSurfacePlayback.headers,
                  audioSidecar: mpvSurfacePlayback.audioSidecar,
                  isDolbyVision: mpvSurfacePlayback.isDolbyVision)
            .live(mpvSurfacePlayback.live)
            // Open a resumed start at its origin instead of at zero plus a post-first-frame seek (~4 s on
            // a resumed 4K start). Same origin the asset-sanity attempt records for this mount, so the
            // duration handler sees an owned origin and skips the deferred libmpv resume seek.
            .startOrigin(mpvStartOrigin)
            .initiallyPaused(enginePauseForSurface(engine: .libmpv))
            .onPropertyChange { _, name, data, token in handleProperty(name, data, loadToken: token) }
            .ignoresSafeArea()
    }

    private var firstFrameCoverMetadata: PlaybackMeta? {
        pendingAdvance?.issued == true ? pendingAdvance?.meta : curMeta
    }

    private var firstFrameCoverMedia: PlayerFirstFrameMedia {
        .init(libraryID: firstFrameCoverMetadata?.libraryId, videoID: firstFrameCoverMetadata?.videoId)
    }

    private var firstFrameCoverLayer: some View {
        let metadata = firstFrameCoverMetadata
        let displayTitle = pendingAdvance?.issued == true ? (pendingAdvance?.title ?? title) : curTitle
        return PlayerFirstFrameArtwork(
            visible: firstFrameCover.showsArtwork(media: firstFrameCoverMedia, failed: loadFailed,
                exited: playbackExited, contextCurrent: playbackMutationTarget.stillOwnsCurrentContext(core: core)),
            id: metadata?.libraryId, type: metadata?.type ?? "movie", title: displayTitle, poster: metadata?.poster
        )
        .id(firstFrameCoverMedia)
    }

    private var mpvBody: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if downloadedPlayback == nil || downloadMountAdmitted {
                playerSurface
                    .environment(\.captionTransportHeight, controlsVisible && !isLocked ? bottomChromeHeight : 0)
            }

            firstFrameCoverLayer

            #if os(iOS) || os(macOS)
            if !controlsVisible, let native = coordinator.player as? AVPlayerEngineController,
               let item = native.player.currentItem {
                AirPlayVideoOverlay(player: native.player, item: item)
                    .id(ObjectIdentifier(item))
                    .foregroundStyle(.white).allowsHitTesting(false)
            }
            #endif

            // A dedicated transparent surface owns one-finger taps independently of pinch. Actual
            // buttons/panels remain above it; decorative buffering must not steal its hit tests.
            #if os(iOS)
            PlayerVideoInteractionSurface(locked: isLocked, pinchEnabled: touchPinchEnabled,
                holdEnabled: holdSpeedConditions.allowsHold,
                inputOwner: pictureInputOwner, swipes: verticalSwipes, volume: playerMuted ? nil : playerVolume / 100,
                pointerSeekEnabled: !effectivelyLive && duration.isFinite && duration > 0 && isSeekable,
                adjust: applyPictureAdjustment, seek: seekFromPointer,
                onTap: { if isLocked { revealUnlockChip() } else { toggleControls() } },
                zoomOwner: pictureZoomOwner, onPinch: handleVideoPinch,
                onHoldBegan: { beginHoldSpeed() },
                onHoldEnded: { endHoldSpeed() })
                .modifier(PlayerKeyboardShortcuts(handle: handlePlayerKeyboardAction))
                .ignoresSafeArea()
            #else
            MacPlayerPressSurface(holdEnabled: holdSpeedConditions.allowsHold,
                onTap: { if isLocked { revealUnlockChip() } else { toggleControls() } },
                onHoldBegan: { beginHoldSpeed() },
                onHoldEnded: { endHoldSpeed() })
                .ignoresSafeArea()
                .accessibilityLabel(isLocked ? PlayerTimeChrome.control("Unlock player controls") : PlayerTimeChrome.control("Show player controls"))
                .accessibilityAction { if isLocked { revealUnlockChip() } else { toggleControls() } }
            #endif

            #if os(iOS)
            if let videoSizeNotice {
                PlayerSizeModeFeedback(title: videoSizeNotice) { self.videoSizeNotice = nil }
                    .offset(y: 54)
                    .zIndex(40)
            }
            #endif

            if (buffering || reconnecting) && !loadFailed { bufferingOverlay }

            // Press and hold for speed: the pill stays at the top of the picture for as long as the hold lasts.
            if let hold = holdSpeedPress {
                PlayerHoldSpeedPill(hold: hold)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 28)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(41)
            }

            // On Mac, pointer movement reveals chrome: keep manual Skip available and lift it above the
            // measured bar. Automatic countdown eligibility remains separate while the viewer uses controls.
            // Up Next still replaces this prompt so the two end-of-episode actions never stack.
            // Suppressed while locked: the pill is a tap-to-seek affordance, and the whole point of the
            // lock is that no stray tap can move playback.
            if hasStartedPlaying, let seg = currentSkip,
               !autoSkipCountdownShown.isSuppressed(for: seg),
               PlayerSkipChromePolicy.showsPrompt(controlsVisible: controlsVisible,
                                                 sharesChrome: skipSharesChrome),
               !isLocked, panel == nil, !loadFailed, !stillWatchingPrompt,
               (!skipSharesChrome || !skipEditActive), upNextRemaining == nil {
                skipPill(seg)
                    .zIndex(1)
            }

            // Render controls UNCONDITIONALLY (just faded/non-interactive when hidden) so VoiceOver can
            // still reach them when auto-hidden - otherwise a hidden bar drops out of the a11y tree (#31).
            // A LOCKED player keeps them faded AND non-interactive regardless of controlsVisible; the
            // unlock chip below is the only interactive element until unlock.
            if !loadFailed {
                PlayerLayer { controls }.opacity(controlsVisible && !isLocked ? 1 : 0)
                    .allowsHitTesting(controlsVisible && !isLocked)
            }

            // The lock's single escape hatch: a small top-center chip, revealed by tapping the locked
            // video and auto-hidden a few seconds later. Tapping it unlocks and restores the chrome.
            if isLocked, unlockChipVisible, !loadFailed {
                VStack {
                    Button { unlock() } label: {
                        Label("Unlock", systemImage: "lock.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .vortxGlassToast(in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(PlayerTimeChrome.control("Unlock player controls"))
                    .padding(.top, 24)
                    Spacer()
                }
                .transition(.opacity)
                .zIndex(50)
            }

            if upNextRemaining != nil, panel == nil, !loadFailed, hasStartedPlaying { upNextBand }

            #if os(iOS) || os(macOS)
            // Transient engine notice, top-centred and auto-hiding.
            if let notice = engineNotice {
                VStack {
                    Text(notice)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        // Transient engine notice as the shared VortX glass toast (warm glass + soft toast
                        // shadow), upgrading to Liquid Glass on OS 26. Background only; auto-hide logic unchanged.
                        .vortxGlassToast(in: Capsule())
                        .padding(.top, 24)
                    Spacer()
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
            #endif

            // Keep the failed player parked while browsing. Closing the picker
            // returns to the error, and a failed Next never offers the old file.
            if loadFailed && (failedEpisodeResolutionID != nil || panel?.isSourcePicker != true) {
                loadErrorOverlay
            } else if panel == .episodes, playerBrowser != nil {
                PlayerBrowserView(menu: $playerBrowser, activate: activatePlayerCard, close: closePlayerBrowser)
                    .id(playerBrowser?.id)
                    .zIndex(45)
            } else if let panel {
                selectionSheet(panel)
            }

            if stillWatchingPrompt { stillWatchingOverlay }

            // Always-present escape hatch until the first frame arrives: a top-most close button so the
            // player remains closable even with the spinner covering the tap-to-restore layer.
            // Disappears once playback starts and the normal controls take over.
            if !hasStartedPlaying {
                VStack {
                    HStack {
                        Button { leavePlayback() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 17, weight: .bold))
                                // Escape-hatch close uses the same player glass surface as the visible
                                // top-bar close; its cancel shortcut and action remain unchanged.
                                .frame(width: 44, height: 44)
                                .playerControlSurface(in: Circle())
                        }
                        .buttonStyle(.plain)
                        #if os(iOS)
                        .keyboardShortcut(.cancelAction)
                        #endif
                        .accessibilityLabel(PlayerTimeChrome.control("Close player"))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(.horizontal).padding(.top, 12)
                .transition(.opacity)
                .zIndex(100)
            }

        }
        #if os(macOS)
        .background {
            MacPlayerKeyboardShortcuts(handle: handlePlayerKeyboardAction, holdOwner: speedKeyOwner,
                onHoldBegan: { speedKeyOwner != nil && beginHoldSpeed() }, onHoldEnded: { endHoldSpeed() })
                .allowsHitTesting(false)
        }
        .background {
            // Scroll over the picture or the bar to seek by the skip step, up for forward.
            MacPlayerWheelSeek(enabled: wheelSeekEnabled) { step in
                handlePlayerKeyboardAction(step > 0 ? .seekForward : .seekBackward, false)
            }
            .allowsHitTesting(false)
        }
        #endif
        .animation(.easeOut(duration: 0.3), value: upNextRemaining != nil)
        #if os(iOS)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onValueChange(of: verticalSwipes) { enabled in
            if !enabled { IOSPlaybackIdleTimer.restoreBrightness(playbackIdleTimerOwner) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            IOSPlaybackIdleTimer.restoreBrightness(playbackIdleTimerOwner)
        }
        #endif
        .tint(Theme.Palette.accent)
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        .overlay {
            GoogleCastPlaybackOverlay(manager: googleCast, close: leavePlayback,
                                      chooseSource: castSourceRecovery)
        }
        .alert("Google Cast", isPresented: Binding(
            get: { googleCast.state.message != nil },
            set: { if !$0 { googleCast.dismissMessage() } }
        )) { Button("OK") { googleCast.dismissMessage() } }
        message: { Text(googleCast.state.message ?? "") }
        #endif
        // Mac: the window buttons show and auto-hide with these controls.
        .macPlayerChromeVisible(controlsVisible && !isLocked)
        #if os(macOS)
        .onContinuousHover { phase in
            if case .active = phase { macPointerMoved() }
        }
        #endif
        .onAppear {
            refreshAutoSkipSettings()
            #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
            googleCast.attach()
            #endif
            startGameController()
            playbackExited = false
            if downloadedPlayback != nil { downloadProfileID = ProfileStore.shared.activeID }
            firstFrameCover.beginPresentation()
            persistenceBlockedForExit = false
            // Diagnostic-only: this is the player surface, so the heartbeat reports the player route.
            VXProbeState.shared.setRoute("player")
            // Mark the engine player-active so CoreBridge skips the library-branch In-Library re-decode of
            // the (possibly huge) meta_details payload while the covered detail page is not visible. Cleared
            // in onDisappear. Depth-counted, so a trailer-over-detail then a real player stays active.
            core.setPlayerActive(true)
            // Progress-only sync uploads wait while this player plays; pause and close flush them.
            VortXSyncManager.shared.holdPlaybackProgressUploads(owner: playbackGateToken)
            if let downloadedPlayback {
                #if os(macOS)
                // A rejected new mount must still unwind the original fullscreen owner correctly.
                macWasFullScreenAtOpen = downloadedPlayback.macWasFullScreenAtOpen
                    ?? (macPlayerWindow?.styleMask.contains(.fullScreen) ?? false)
                #endif
                guard downloadedPlayback.ownsCurrentContext(core: core),
                      let revalidated = downloadedPlayback.revalidated(), revalidated.url == url else {
                    leavePlayback()
                    return
                }
                guard downloadedPlayback.permitsInitialMount(revalidated: revalidated) else {
                    exitPlayerFullScreenIfNeeded()
                    onClose()
                    return
                }
                awaitingDownloadSubtitle = DownloadSubtitleOwner.capture(revalidated.record)?.slot.revision != nil
                downloadMountAdmitted = true
            }
            #if os(iOS) || os(macOS)
            // Auto-route to the user's chosen default external player (Infuse / VLC), when one is set, for a
            // header-free direct/debrid stream. Torrents, header-gated streams (external apps can't apply our
            // request headers), loopback URLs, and trailers (a direct trailer URL is structurally identical
            // to a debrid movie URL, so it would otherwise be hijacked) stay in the built-in player.
            if downloadedPlayback == nil, !isTrailer, (headers?.isEmpty ?? true),
               trackerResume?.isCurrent(for: curMeta) != false,
               let externalHandoffLoadToken = coordinator.player?.activeLoadToken {
                let externalHandoff = ExternalPlayer.HandoffIdentity(
                    url: url,
                    sessionID: playbackSessionID,
                    episodeGeneration: episodeSwitchGeneration,
                    loadToken: externalHandoffLoadToken
                )
                ExternalPlayer.routeToDefaultIfSet(url, isTorrent: recordIsTorrent, metadata: curMeta, startSeconds: resumeSeconds,
                                                   durationSeconds: assetSanityExpectedRuntimeSeconds()) { launched in
                    guard !playbackExited,
                          externalHandoff.matches(
                              url: curURL ?? url,
                              sessionID: playbackSessionID,
                              episodeGeneration: episodeSwitchGeneration,
                              loadToken: coordinator.player?.activeLoadToken
                          ) else { return }
                    if launched {
                        onClose()
                    } else {
                        showEngineNotice(ExternalPlayer.launchFailure)
                    }
                }
            }
            #endif
            curURL = url; curHeaders = headers; curIsTorrent = recordIsTorrent
            if curSourceStream == nil { curSourceStream = initialSourceStream }
            if !engineAttributionInitialized {
                enginePlayerVideoId = initialEnginePlayerVideoId
                engineAttributionInitialized = true
            }
            if curDebridRef == nil { curDebridRef = recordDebridRef }
            if curHint == nil { curHint = recordQualityText }   // seed the "playing now" signature from the launch stream
            establishSubtitleTimingScopeIfAvailable()
            currentPickWasExplicit = startedFromExplicitPick   // honor an explicit launch pick on the first start-timeout
            seriesItemAnchored = false
            if BingeAudioContinuityPolicy.shouldRecordManualSource(
                explicit: startedFromExplicitPick, resume: startedFromResume, accepted: true
            ) {
                manualSourceToRemember = (initialSourceAddon, initialSourceStream?.behaviorHints?.bingeGroup ?? recordBingeGroup)
            }
            mountedInstallation = initialSourceInstallation
            if startedPreparedUpNext {
                currentEpisodeIsInPlayerAdvance = true
                incomingEpisodeChoice = initialPreparedChoice
            }
            currentPlaybackIsResume = startedFromResume        // a resume plays exact first but hops on a HARD failure
            #if os(iOS) || os(macOS)
            if engineLatch == nil { engineLatch = routedToAVPlayer }   // engine picked ONCE per playback
            if aetherLatch == nil { aetherLatch = routedToAether }
            #endif
            // [src-probe] Load-start anchor + launch classification. `resume=Y` + `explicit=N` is the
            // Continue-Watching auto-pick path (the one that produces "Tried 5 sources, none worked");
            // `explicit=Y` is a tapped source. `debridRef=Y` means the launch URL is a native-debrid link
            // that a CW resume may need to reresolve. This is the first line of the timeline for every play.
            srcProbeLoadStart = Date()
            #if os(iOS) || os(macOS)
            let srcProbeRouteAV = routedToAVPlayer ? "Y" : "N"
            #else
            let srcProbeRouteAV = "n/a"
            #endif
            srcProbe("LOAD START host=\(url.host ?? "-") resume=\(resumeSeconds > 5 ? "Y@\(Int(resumeSeconds))s" : "N") explicit=\(startedFromExplicitPick ? "Y" : "N") debridRef=\(recordDebridRef != nil ? "Y(\(recordDebridRef!.service))" : "N") trailer=\(isTrailer ? "Y" : "N") willRouteAV=\(srcProbeRouteAV)")
            // Diagnostic-only: a notable transition (a source begins loading) surfaced in the heartbeat too.
            VXProbe.event("player", "open title=\(VXProbeRedaction.identityToken(curTitle))")
            scrubThumbnails.configure(localCacheKey: trickplayLocalCacheKey)
            configureCommunityTrickplayProvisional()
            startTrickplayCaptureTimer()   // wall-clock capture backstop (fires on both engines)
            scheduleHide(); startLoadTimeout(); startIdleWatch()
            if let downloadedPlayback {
                consecutiveAutoAdvances = downloadedPlayback.consecutiveAutoAdvances
            } else {
                hydrateDirectResumeMetadataForPlayerUI()
                hydrateDirectResumeSeriesInventory()
            }
            #if os(iOS)
            IOSPlaybackIdleTimer.claim(playbackIdleTimerOwner)
            IOSPlaybackIdleTimer.update(playbackIdleTimerOwner, preventIdle: true) // hold the screen awake while the player is open (parity with tvOS)
            if !isTrailer { PlayerOrientation.forceLandscape() }   // rotate to landscape as the stream opens, even under rotation lock
            #elseif os(macOS)
            // macOS has no idle-timer API; hold a display-sleep assertion so the Mac doesn't dim/sleep
            // mid-movie (the iOS/tvOS keep-awake parity that was missing on Mac).
            macSleepActivity = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled,
                                                                     reason: "StremioX video playback")
            observeMacFullScreen()
            #endif
        }
        .onValueChange(of: curDebridRef?.nativeUsenetLease) { oldLease, newLease in
            // Accepted source/episode replacement only; prewarm and engine remount keep this lease.
            if oldLease != newLease { oldLease?.close() }
        }
        // UserDefaults posts on the writing thread, and defaults are written off main while this player is up
        // (the usenet memory saves on its own queue after a release's first frame). Main-actor action: hop first.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            refreshAutoSkipSettings()
        }
        .onReceive(PlaybackTitleQueue.shared.$change) { _ in
            guard let open = panel else { return }
            switch open {
            case .queue, .queueItem, .playerSettings: panelRows = rows(for: open)
            default: break
            }
        }
        .onDisappear {
            invalidateWatchPartyOwner()
            embeddedContributionLoad?.retire(); embeddedContributionLoad = nil
            embeddedContributionTask?.cancel(); embeddedContributionTask = nil
            #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
            googleCast.detach()
            #endif
            stopGameController()
            invalidateSubtitleAlignmentPresentation()
            let disappearingOwner = coordinator.player?.activeLoadToken
            let shouldUploadTrickplay = assetSanityAttempt.isAccepted(owner: disappearingOwner)
                && automaticHistoryDuration(owner: disappearingOwner) != nil
            invalidateEpisodeWorkForExit()
            invalidateLocalTrickplayCapture()
            cancelAssetSanityObservationDeadline()
            core.setPlayerActive(false)   // balance the onAppear +1; re-enables the In-Library re-decode
            VortXSyncManager.shared.releasePlaybackProgressUploads(
                owner: playbackGateToken, settle: NativeForegroundSyncPolicy.PushQueue.playbackReleaseSettle)
            hideTask?.cancel(); hideTask = nil; loadTimeout?.cancel(); autoRetryTask?.cancel()
            stallWatchdog?.cancel(); recoveryDeadline?.cancel(); skipFetchTask?.cancel()
            cancelPostFrameResumeSeekWatchdog()
            refreshTask?.cancel(); sleepTask?.cancel(); trickplayCaptureTimer?.cancel(); idleWatchTask?.cancel()
            cancelTerminalFinalityRefresh()
            cancelDirectResumeInventoryRefresh()
            #if os(iOS) || os(macOS)
            engineNoticeTask?.cancel(); avStartWatchdog?.cancel()
            avReplacementFirstFrameDeadlineTask?.cancel()
            avReplacementFirstFrameDeadlineTask = nil
            avReplacementFirstFrameOwner = nil
            #endif
            pendingLibmpvResumeSeek = nil   // teardown: drop any deferred resume seek so it cannot fire on a later mount
            cancelPostFrameResumeSeekWatchdog()
            // Community trickplay: contribute this device's captured frames as a shared sprite-sheet
            // (first-writer-wins, background, gated; no-op if the community already had a set). Never
            // touches the player teardown below.
            if shouldUploadTrickplay {
                scrubThumbnails.finishAndUploadIfNeeded(srcHeight: videoHeight)   // tag the set's source height (tvOS parity)
            }
            NowPlayingCenter.clear()   // drop the Lock Screen / Control Center now-playing on close
            #if os(iOS)
            IOSPlaybackIdleTimer.release(playbackIdleTimerOwner)
            PlayerOrientation.release()                       // hand orientation back to the user's rotation lock
            #elseif os(macOS)
            if let token = macSleepActivity { ProcessInfo.processInfo.endActivity(token); macSleepActivity = nil }
            unobserveMacFullScreen()
            #endif
        }
        #if canImport(UIKit)
        // FOREGROUND RECONCILE (binge-desync fix, leg 2): an episode advance can straddle a background
        // boundary (the player stays mounted; iOS may kill the half-open incoming connection). Outside an
        // advance the published episode and the loaded file agree by construction, so only a pending
        // advance needs reconciling on return to foreground. Pairs with (never replaces) the mpv seam's
        // enterForeground, which restores video decode + play state. macOS never suspends: not wired there.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            suspendedAt = Date()   // only read on the way back in; see revalidateMountOnForeground
            suspendedTimePos = currentTime   // ... paired with the play head, so a mount that kept playing is provable
            // A backgrounded app can be killed outright (jetsam, or the user swiping it away) with no further
            // callback, and `leavePlayback` would then never run. Flush the debounced sync offset here too, so
            // the last window in which a write is still possible is the one that takes it.
            subtitleTiming.flush()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            let suspended = suspendedAt.map { Date().timeIntervalSince($0) } ?? 0
            let playHead = suspendedTimePos
            suspendedAt = nil
            suspendedTimePos = nil
            foregroundMountRecheckArmed = false   // one delayed re-check per foreground, never a queue of them
            reconcileAdvanceOnForeground()
            // The advance reconcile owns a straddled episode switch; this owns the mount underneath a playback
            // that never moved. They are mutually exclusive by their own guards (a re-issued advance clears
            // hasStartedPlaying, which is exactly what this one requires).
            revalidateMountOnForeground(suspendedFor: suspended, playHeadAtSuspension: playHead)
        }
        #endif
        .sheet(item: $infuseCaptionRequest) { InfuseCaptionPicker(request: $0).vortxDialogSurface() }
        .confirmationDialog("Play in another app", isPresented: $showExternalChooser,
                            titleVisibility: .visible) {
            ForEach(externalChooserTargets) { target in
                let open: @MainActor (InfuseSelectedCaption?) -> Void = { caption in
                    let route = UUID(), sendsToInfuse = target.id == "infuse"
                    externalRouteGeneration = route
                    let externalHandoffURL = curURL ?? url
                    let externalHandoffSessionID = playbackSessionID
                    let externalHandoffEpisodeGeneration = episodeSwitchGeneration
                    let sourceGeneration = sourceSwitchGeneration, viewer = playbackMutationTarget
                    guard let externalHandoffLoadToken = coordinator.player?.activeLoadToken,
                          viewer.stillOwnsCurrentContext(core: core), downloadedPlayback == nil,
                          externalHandoffURL.user == nil, externalHandoffURL.password == nil,
                          SourcePlayerChoicePolicy.canHandOffExternally(url: externalHandoffURL,
                              isTorrent: curIsTorrent, isUsenet: curDebridRef?.nativeUsenetLease != nil,
                              requestHeaders: curHeaders, selectedServerURL: StremioServer.isCustom ? URL(string: StremioServer.base) : nil) else {
                        showEngineNotice(ExternalPlayer.localOnly)
                        return
                    }
                    let externalHandoff = ExternalPlayer.HandoffIdentity(
                        url: externalHandoffURL,
                        sessionID: externalHandoffSessionID,
                        episodeGeneration: externalHandoffEpisodeGeneration,
                        loadToken: externalHandoffLoadToken
                    )
                    let current: @MainActor @Sendable () -> Bool = {
                        !playbackExited && sourceGeneration == sourceSwitchGeneration &&
                            (caption == nil || (sendsToInfuse && externalRouteGeneration == route
                                && selectedInfuseCaption?.id == caption?.id)) &&
                            viewer == playbackMutationTarget && viewer.stillOwnsCurrentContext(core: core) &&
                            externalHandoff.matches(url: curURL ?? url, sessionID: playbackSessionID,
                                episodeGeneration: episodeSwitchGeneration, loadToken: coordinator.player?.activeLoadToken)
                    }
                    // Pre-flight the link before handing off, so a dead debrid / CDN URL is caught here
                    // (we keep playing in the built-in player and say so) instead of bouncing the user
                    // into Infuse / VLC's own load error. Loopback torrents probe as alive instantly.
                    Task { @MainActor in
                        guard current() else { return }
                        let probeSucceeded = await ExternalPlayer.probeAlive(externalHandoff.url)
                        guard current() else { return }
                        guard probeSucceeded else { externalLinkDead = true; return }
                        let released = await caption?.release(consent: true, current: current)
                        guard current() else { return }
                        guard caption == nil || released != nil else {
                            showEngineNotice("The public subtitle changed or expired. Choose Infuse alone to send only the video.")
                            return
                        }
                        // Handed off, stop local playback so the stream isn't decoded twice.
                        // An explicit zero disables Infuse return tracking without losing display metadata.
                        let historyDuration = automaticHistoryDuration(owner: externalHandoff.loadToken) ?? 0
                        ExternalPlayer.open(target, stream: externalHandoff.url, metadata: curMeta, startSeconds: currentTime,
                                           durationSeconds: historyDuration, subtitle: released, isCurrent: current) { launched in
                            guard current() else { return }
                            if launched, !isPaused {
                                viewerPause()
                            } else if !launched {
                                showEngineNotice(ExternalPlayer.launchFailure)
                            }
                        }
                    }
                }
                Button(target.name) { open(nil) }
                if target.id == "infuse", infuseCaptionScope != nil {
                    if let caption = selectedInfuseCaption {
                        Button("Send video and selected public subtitles to Infuse") { open(caption) }
                    }
                }
            }
            if infuseCaptionScope != nil {
                Button("Preview public WebVTT or SRT in VortX") { previewInfuseCaption() }
            }
            Button("Share or open in…") { showShare = true }
            Button("Copy stream link") {
                Haptics.tap()
                #if canImport(UIKit)
                UIPasteboard.general.url = curURL ?? url
                #elseif canImport(AppKit)
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString((curURL ?? url).absoluteString, forType: .string)
                #endif
            }
            if let magnet = magnetLink {
                Button("Copy magnet link") {
                    Haptics.tap()
                    #if canImport(UIKit)
                    UIPasteboard.general.string = magnet.absoluteString
                    #elseif canImport(AppKit)
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(magnet.absoluteString, forType: .string)
                    #endif
                }
            }
            // Every playable source loaded for this title, newline-joined - handy for sending the whole
            // ranked list at once. Only shown when more than one source is actually loaded (a single
            // source is already covered by "Copy stream link").
            if hasMultipleSourceLinks {
                Button("Copy all source links") {
                    Haptics.tap()
                    let joined = allSourceLinks.joined(separator: "\n")
                    #if canImport(UIKit)
                    UIPasteboard.general.string = joined
                    #elseif canImport(AppKit)
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(joined, forType: .string)
                    #endif
                }
            }
            Button("Cancel", role: .cancel) { scheduleHide() }
        } message: {
            Text(externalChooserMessage)
        }
        .alert("Stream unavailable", isPresented: $externalLinkDead) {
            Button("OK", role: .cancel) { scheduleHide() }
        } message: {
            Text("That link is not responding right now. Try a different source.")
        }
        .alert("Subtitle unavailable", isPresented: $subtitleLoadFailed) {
            Button("OK", role: .cancel) { subtitleAlignmentNotice = nil; scheduleHide() }
        } message: {
            Text(subtitleAlignmentNotice ?? String(localized: "That subtitle source did not respond in time. Try another one."))
        }
        .sheet(isPresented: $showShare) { ShareSheet(items: [curURL ?? url]) }
        .sheet(isPresented: $showWatchParty, onDismiss: closeWatchPartyPanel) {
            if let watchPartyPanelModel {
                ScrollView {
                    WatchPartyRoomPanel(model: watchPartyPanelModel, onClose: {
                        // A proof can arrive during the sheet animation. Cancel before dismissal starts.
                        watchPartyPanelModel.closePanel()
                        showWatchParty = false
                    }, onOpenTitle: { leavePlayback() }, onChooseSource: { openPanel(.sources) })
                }
                #if os(macOS)
                .modifier(MacWatchPartySheet())
                #else
                .presentationDragIndicator(.visible)
                .vortxDialogSurface()
                #endif
            }
        }
        .sheet(item: $grabbedFrame) { ShareSheet(items: [$0.url]) }
    }

    // MARK: - Property handling

    private func terminalRoute(for loadToken: PlayerLoadToken?) -> EpisodePlaybackIdentity.TerminalEventRoute {
        EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: loadToken, activeToken: coordinator.player?.activeLoadToken,
            committedToken: committedLoadToken,
            pendingToken: pendingAdvance?.loadToken, pendingIssued: pendingAdvance?.issued == true,
            supersededToken: supersededAdvance?.pending.loadToken,
            supersededIssued: supersededAdvance?.pending.issued == true,
            switchingEpisode: switchingEpisode
        )
    }

    private func terminalAction(for loadToken: PlayerLoadToken?,
                                kind: EpisodePlaybackIdentity.TerminalEventKind)
        -> EpisodePlaybackIdentity.TerminalEventAction {
        EpisodePlaybackIdentity.terminalEventAction(
            route: terminalRoute(for: loadToken), kind: kind
        )
    }

    private func callbackBelongsToCommittedMedia(_ loadToken: PlayerLoadToken?) -> Bool {
        guard let loadToken, let committedLoadToken else { return false }
        return loadToken == committedLoadToken
            && loadToken == coordinator.player?.activeLoadToken
    }

    private func beginAssetSanityAttemptIfNeeded(
        loadToken: PlayerLoadToken,
        requestedResumeOrigin: Double
    ) {
        guard loadToken == coordinator.player?.activeLoadToken,
              assetSanityAttempt.owner != loadToken else { return }
        assetSanityAttempt.begin(owner: loadToken)
        if trackerResume != nil {
            trackerAttempt.bind(loadToken, generation: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0)
        }
        terminalRetiredAssetSanityOwner = nil
        assetSanityTrackListToken = nil
        assetSanityRequestedResume = max(0, requestedResumeOrigin)
        assetSanityDeferredStartToken = nil
        assetSanityStartEffectsToken = nil
        historyStartEffectsToken = nil
        cancelAssetSanityObservationDeadline()
    }

    private func assetSanityExpectedRuntimeSeconds(for metadata: PlaybackMeta? = nil) -> Double? {
        guard let m = metadata ?? curMeta,
              let loaded = core.metaDetails?.meta,
              loaded.id == m.libraryId,
              let seconds = loaded.runtimeSeconds,
              seconds > 0 else { return nil }
        return seconds
    }

    private struct WatchPlaybackLoad: Equatable {
        let token: PlayerLoadToken
        let duration: Double
    }

    private var jellyfinWatchLoad: WatchPlaybackLoad? {
        guard curSourceStream?.mediaServerLinkedFile == true, watchPartyScenePhase == .active,
              !playbackExited, !isLive, !castOwnsPlayback, watchPartyPanelModel?.connected != true,
              hasStartedPlaying, !loadFailed, !isTrailer, downloadedPlayback == nil, !persistenceBlockedForExit,
              !switchingEpisode, !hasUncommittedIssuedMedia, pendingAdvance == nil,
              let load = coordinator.player?.activeLoadToken, committedLoadToken == load,
              assetSanityAttempt.isAccepted(owner: load), let seconds = automaticHistoryDuration(owner: load),
              seconds.isFinite, seconds > 0 else { return nil }
        return WatchPlaybackLoad(token: load, duration: seconds)
    }

    @MainActor private func syncJellyfinWatchIfNeeded() async {
        guard let load = jellyfinWatchLoad, let stream = curSourceStream, let route = curURL, let meta = curMeta,
              let lifetime = coordinator.player?.captureSubtitleContributionLoad(for: load.token) else { return }
        let target = playbackMutationTarget
        await JellyfinWatchPlayback.run(target: target, stream: stream, route: route, meta: meta, duration: load.duration,
            loadCurrent: { lifetime.isCurrent }, current: {
                jellyfinWatchLoad == load && curMeta == meta && curURL == route && playbackMutationTarget == target
                    && curSourceStream?.mediaServerSelectionID == stream.mediaServerSelectionID
            }, position: { currentTime })
    }

    private func automaticHistoryDuration(
        owner: PlayerLoadToken?, castDurationSeconds: Double? = nil
    ) -> Double? {
        guard let metadata = curMeta, metadata.type == "movie" || metadata.usesSeriesLifecycle,
              !isLive, !isTrailer, downloadedPlayback == nil, !(curURL ?? url).isFileURL else {
            return castDurationSeconds ?? duration
        }
        let mountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
        let observed = castDurationSeconds ?? completionEvidence.observedDuration(
            owner: owner, mountGeneration: mountGeneration)
        guard ShortTitlePlaybackPolicy.allowsAutomaticHistory(
            durationSeconds: observed,
            expectedRuntimeSeconds: assetSanityExpectedRuntimeSeconds(for: metadata), isOnlineTitle: true
        ) else { return nil }
        return observed
    }

    private func assetSanityEvidence(
        loadToken: PlayerLoadToken,
        metadata: PlaybackMeta? = nil
    ) -> EpisodicAssetSanityPolicy.Evidence {
        let player = coordinator.player
        let summary = player?.mediaSummary()
        let engineDuration = player?.editionDurationSeconds() ?? 0
        // Pending properties must not borrow the outgoing episode's duration, tracks, or metadata.
        let pending = pendingAdvance.flatMap { $0.issued && $0.loadToken == loadToken ? $0 : nil }
        let observedMetadata = pending?.meta ?? metadata ?? curMeta
        let observedDuration = pending.map { $0.deferredDuration ?? engineDuration }
            ?? (duration > 0 ? duration : engineDuration)
        return .init(
            isLibMPV: !(player is AVPlayerEngineController),
            season: observedMetadata?.season,
            episode: observedMetadata?.episode,
            isLive: effectivelyLive,
            isTrailer: isTrailer,
            claimedResolutionRank: curSourceStream.map(StreamRanking.resolutionRank) ?? 0,
            actualWidth: summary?.width ?? (pending == nil ? videoWidth : 0),
            actualHeight: summary?.height ?? (pending == nil ? videoHeight : 0),
            framesPerSecond: player?.containerFrameRate() ?? 0,
            durationSeconds: observedDuration,
            trackListObserved: pending?.deferredTrackList ?? (assetSanityTrackListToken == loadToken),
            audioTrackCount: pending == nil ? audioTracks.count : (player?.tracks(ofType: "audio").count ?? 0),
            expectedRuntimeSeconds: assetSanityExpectedRuntimeSeconds(for: observedMetadata)
        )
    }

    private func audioAllowsEffects(_ loadToken: PlayerLoadToken) -> Bool {
        currentPickWasExplicit || (!decodedQualityGateApplies && pendingAdvance == nil)
            || incomingAudioInventory.permitsCommit(owner: loadToken)
    }

    /// The offered time belongs to the old cut. Wait for this file's source
    /// duration, including AV remuxes whose player clock can start at zero.
    private var trackerLaunchOffset: Double {
        guard trackerResume != nil else { return resumeSeconds }
        return trackerAttempt.applied ?? 0
    }

    private func applyTrackerResume(owner: PlayerLoadToken, duration: Double) {
        guard let trackerResume, let player = coordinator.player, player.activeLoadToken == owner,
              assetSanityDeferredStartToken == owner, pendingAdvance == nil, hasStartedPlaying,
              !effectivelyLive, !castOwnsPlayback, !isTrailer, downloadedPlayback == nil else { return }
        // If the attempt was replaced, or this source cannot seek, protect existing
        // local progress without replaying the original percentage on the successor.
        let local = trackerAttempt.protectsLocal ? trackerResume.currentLocal(for: curMeta) : nil
        let generation = (player as? AVPlayerEngineController)?.currentItemGeneration
        let target = isSeekable && permitsDecoderResumeSeek
            ? trackerAttempt.consume(trackerResume, owner: owner, generation: generation ?? 0,
                                     meta: curMeta, duration: duration)
            : nil
        let floor = max(local ?? 0, target ?? 0)
        if floor > (suppressedResumeFloor ?? 0), let media = resumeMediaIdentity(for: owner) {
            suppressedResumeFloor = floor
            retiredResumePersistenceFloor = .init(media: media, seconds: floor)
        }
        guard let target else { return }
        assetSanityRequestedResume = target
        currentTime = target
        lastReported = target
        appliedInitialResume = true
        // The controller maps source time into the current AV window or remounts
        // at the requested source time. Never seek the raw playlist directly.
        player.seekForResume(to: target)
        if (player as? AVPlayerEngineController)?.currentItemGeneration != generation { return }
        armPostFrameResumeSeekWatchdog(target: target)
    }

    private func publishAssetSanityStartEffectsIfNeeded(
        loadToken: PlayerLoadToken,
        position: Double
    ) {
        guard audioAllowsEffects(loadToken) else { return }
        // The deferred-start token exists only after the exact existing start/audio transaction.
        // Delayed acceptance must also reveal; keep this before the existing one-shot effects latch.
        if pendingAdvance == nil, assetSanityDeferredStartToken == loadToken,
           assetSanityAttempt.isAccepted(owner: loadToken) {
            firstFrameCover.acceptStart(callbackOwner: loadToken,
                activeOwner: coordinator.player?.activeLoadToken,
                mountGeneration: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0,
                media: firstFrameCoverMedia, accepted: true,
                contextCurrent: !playbackExited && playbackMutationTarget.stillOwnsCurrentContext(core: core))
        }
        guard assetSanityAttempt.isAccepted(owner: loadToken) else { return }
        if assetSanityStartEffectsToken != loadToken {
            assetSanityStartEffectsToken = loadToken
            if let meta = curMeta, pendingAdvance == nil,
               assetSanityDeferredStartToken == loadToken,
               coordinator.player?.activeLoadToken == loadToken {
                onPlaybackIdentityCommitted(meta)
            }
            localTrickplayCaptureBreaker.reset()
            attachDownloadSubtitle(load: loadToken)
        }
        // A visible frame is enough to reveal the player. Durable title effects also need the exact
        // duration receipt, which may arrive after the first frame.
        guard !playbackExited, pendingAdvance == nil, !hasUncommittedIssuedMedia,
              playbackMutationTarget.stillOwnsCurrentContext(core: core),
              assetSanityDeferredStartToken == loadToken, coordinator.player?.activeLoadToken == loadToken,
              historyStartEffectsToken != loadToken,
              let historyDuration = automaticHistoryDuration(owner: loadToken) else { return }
        historyStartEffectsToken = loadToken
        applyTrackerResume(owner: loadToken, duration: historyDuration)
        if let m = curMeta {
            _ = PlaybackTitleQueue.shared.acceptStarted(playbackQueueToken, meta: m)
            if !effectivelyLive {
                ScrobbleCoordinator.shared.playbackStarted(
                    m, position: position, duration: historyDuration, sessionToken: playbackSessionID
                )
            }
        }
        rememberAcceptedSeriesChoice()
        recordLastStream(loadToken: loadToken)
        publishAcceptedDurationSideEffectsIfNeeded(
            loadToken: loadToken, durationSeconds: duration
        )
    }

    private func publishAcceptedDurationSideEffectsIfNeeded(
        loadToken: PlayerLoadToken?,
        durationSeconds: Double
    ) {
        if let loadToken, !audioAllowsEffects(loadToken) { return }
        let acceptedOwner = assetSanityAttempt.isAccepted(owner: loadToken) ? loadToken : nil
        guard EpisodicAssetSanityPolicy.canPublishDurationSideEffects(
            callbackOwner: loadToken,
            acceptedOwner: acceptedOwner,
            durationSeconds: durationSeconds
        ), let historyDuration = automaticHistoryDuration(owner: loadToken) else { return }
        if let m = curMeta {
            scrubThumbnails.configureCommunity(
                imdbId: m.libraryId, season: m.season, episode: m.episode,
                duration: historyDuration, isRealDuration: true
            )
        }
        refreshSubFingerprint(force: true)
        fetchPooledSubtitles()
        fetchSkipTimestamps()
    }

    private func cancelAssetSanityObservationDeadline() {
        assetSanityObservationTask?.cancel()
        assetSanityObservationTask = nil
        assetSanityObservationToken = nil
    }

    private func armAssetSanityObservationDeadlineIfNeeded(
        loadToken: PlayerLoadToken
    ) {
        guard assetSanityObservationToken != loadToken,
              assetSanityDeferredStartToken == loadToken else { return }
        cancelAssetSanityObservationDeadline()
        assetSanityObservationToken = loadToken
        assetSanityObservationTask = Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(EpisodicAssetSanityPolicy.incompleteEvidenceGraceSeconds)
            )
            guard !Task.isCancelled,
                  assetSanityObservationToken == loadToken else { return }
            guard loadToken == coordinator.player?.activeLoadToken,
                  (loadToken == committedLoadToken ||
                   (pendingAdvance?.issued == true && pendingAdvance?.loadToken == loadToken)),
                  assetSanityDeferredStartToken == loadToken else {
                cancelAssetSanityObservationDeadline()
                return
            }
            srcProbe("asset sanity telemetry incomplete after bounded observation; accepting exact load")
            _ = acceptIncompleteAssetSanityIfCurrent(
                loadToken: loadToken,
                position: assetSanityDeferredStartPosition
            )
        }
    }

    @discardableResult
    private func acceptIncompleteAssetSanityIfCurrent(
        loadToken: PlayerLoadToken,
        position: Double
    ) -> Bool {
        guard audioAllowsEffects(loadToken) else { return false }
        guard loadToken == coordinator.player?.activeLoadToken,
              (loadToken == committedLoadToken ||
               (pendingAdvance?.issued == true && pendingAdvance?.loadToken == loadToken)) else { return false }
        // Preflight the parked advance before accepting or mutating anything. The old committed token can
        // still be current while a newer pending advance is unresolved; its delayed grace callback must not
        // accept old-asset evidence and then fail the commit fence after changing start/watchdog state.
        if let pending = pendingAdvance {
            guard pending.generation == episodeSwitchGeneration,
                  AppleRemuxRecoveryPolicy.canAcceptDeferredEvidence(
                    ownerCurrent: PlayerLoadProvenanceState.canCommit(
                    callbackToken: loadToken,
                    activeToken: coordinator.player?.activeLoadToken,
                    pendingToken: pending.loadToken
                    ),
                    pendingAdvanceExists: true,
                    callbackMatchesPending: true
                  ) else { return false }
        }
        // A late duration/track receipt may now prove a mismatch. Recheck it before accepting missing data.
        let latest = assetSanityAttempt.evaluate(owner: loadToken, evidence: assetSanityEvidence(loadToken: loadToken))
        if latest == .rejected || latest == .settled(.reject) {
            cancelAssetSanityObservationDeadline()
            handleRejectedEpisodicAsset(loadToken: loadToken)
            return false
        }
        let outcome = assetSanityAttempt.acceptIncompleteEvidence(owner: loadToken)
        switch outcome {
        case .accepted, .settled(.accept):
            cancelAssetSanityObservationDeadline()
            if latest == .accepted || outcome == .accepted,
               hopIfBelowQualityFloor(loadToken: loadToken, metadata: nil) {
                return false
            }
            if pendingAdvance != nil {
                recheckParkedAssetAfterTelemetry(loadToken: loadToken)
                return pendingAdvance == nil && committedLoadToken == loadToken && hasStartedPlaying
            }
            // A pending advance may have deliberately kept `hasStartedPlaying` false while telemetry was
            // incomplete. Once the bounded observation grace accepts this already-rendered frame, restore
            // the start transition and retire every no-frame watchdog; otherwise a healthy 4K fallback can
            // be mistaken for a hung load and hopped again later.
            hasStartedPlaying = true
            loadTimeout?.cancel(); loadTimeout = nil
            recoveryDeadline?.cancel(); recoveryDeadline = nil
            avStartWatchdog?.cancel(); avStartWatchdog = nil
            publishAssetSanityStartEffectsIfNeeded(
                loadToken: loadToken, position: position
            )
            return true
        case .rejected, .settled(.reject):
            cancelAssetSanityObservationDeadline()
            return false
        case .stale, .waiting, .settled(.wait):
            return false
        }
    }

    @discardableResult
    private func settleAssetSanityIfPossible(
        loadToken: PlayerLoadToken,
        position: Double,
        metadata: PlaybackMeta? = nil,
        publishStartEffects: Bool = true
    ) -> Bool {
        guard audioAllowsEffects(loadToken) else {
            recheckParkedAssetAfterTelemetry(loadToken: loadToken)
            return false
        }
        guard loadToken == coordinator.player?.activeLoadToken,
              (loadToken == committedLoadToken ||
               (pendingAdvance?.issued == true && pendingAdvance?.loadToken == loadToken)) else { return false }
        let outcome = assetSanityAttempt.evaluate(
            owner: loadToken,
            evidence: assetSanityEvidence(loadToken: loadToken, metadata: metadata),
            awaitingPicture: decodedQualityGateApplies
                && seriesStickyKey.flatMap { SeriesSourceSticky.currentSnapshot(for: $0).resolution } != nil
        )
        switch outcome {
        case .stale:
            return false
        case .waiting, .settled(.wait):
            armAssetSanityObservationDeadlineIfNeeded(loadToken: loadToken)
            return true
        case .accepted, .settled(.accept):
            cancelAssetSanityObservationDeadline()
            if outcome == .accepted, hopIfBelowQualityFloor(loadToken: loadToken, metadata: metadata) {
                return false
            }
            if publishStartEffects, pendingAdvance == nil {
                publishAssetSanityStartEffectsIfNeeded(
                    loadToken: loadToken, position: position
                )
            }
            return true
        case .rejected:
            cancelAssetSanityObservationDeadline()
            handleRejectedEpisodicAsset(loadToken: loadToken)
            return false
        case .settled(.reject):
            cancelAssetSanityObservationDeadline()
            return false
        }
    }

    /// Re-enter the single first-frame transaction after exact pending telemetry arrives. The original
    /// rendered-frame token is required; duration or tracks alone can never manufacture playback success.
    private func recheckParkedAssetAfterTelemetry(loadToken: PlayerLoadToken?) {
        guard let loadToken, coordinator.player?.activeLoadToken == loadToken,
              assetSanityDeferredStartToken == loadToken,
              !hasStartedPlaying, !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
        if pendingAdvance == nil {
            guard decodedQualityGateApplies, incomingAudioInventory.owner == loadToken else { return }
        } else {
            guard let pending = pendingAdvance, pending.issued, !pending.terminal,
                  pending.generation == episodeSwitchGeneration, pending.loadToken == loadToken else { return }
        }
        handleProperty(MPVProperty.timePos,
                       PlayerTimePositionEvent(seconds: assetSanityDeferredStartPosition, loadToken: loadToken),
                       loadToken: loadToken)
    }

    /// Whether the decoded quality floor guards the current pick (`gatesDecodedQuality`).
    private var decodedQualityGateApplies: Bool {
        recoveringWatchedRelease || EpisodicAssetSanityPolicy.gatesDecodedQuality(
            explicitPick: currentPickWasExplicit, resume: currentPlaybackIsResume,
            inPlayerAdvance: currentEpisodeIsInPlayerAdvance
        )
    }

    /// Check the accepted decoder evidence before publishing this file as the next episode.
    /// Only an eligible, untried source can replace it. A second downgrade needs a viewer choice.
    private func hopIfBelowQualityFloor(loadToken: PlayerLoadToken, metadata: PlaybackMeta?) -> Bool {
        guard loadToken == coordinator.player?.activeLoadToken, downloadedPlayback == nil,
              !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let key = seriesStickyKey else { return false }
        let choice = SeriesSourceSticky.currentSnapshot(for: key)
        let floor = max(choice.resolution ?? 0, choice.measuredResolution ?? 0)
        let evidence = assetSanityEvidence(loadToken: loadToken, metadata: metadata)
        guard EpisodicAssetSanityPolicy.qualityVerdict(
            evidence: evidence, floor: floor, automatic: decodedQualityGateApplies,
            minimumHeight: choice.displayedHeight
        ) == .reject else { return false }
        let hasAlternative = !qualityFloorHopUsed && nextUntriedStream() != nil
        let decoded = EpisodicAssetSanityPolicy.decodedResolutionClass(
            width: evidence.actualWidth, height: evidence.actualHeight
        )
        DiagnosticsLog.log("binge", "decoded quality below floor decoded=\(decoded) floor=\(floor) alternative=\(hasAlternative)")
        // A rejected frame must not backfill history, reveal the cover or act as an accepted exit.
        assetSanityAttempt.invalidate()
        assetSanityDeferredStartToken = nil
        invalidateLocalTrickplayCapture()
        cancelAssetSanityObservationDeadline()
        loadTimeout?.cancel()
        recoveryDeadline?.cancel(); recoveryDeadline = nil
        hasStartedPlaying = false
        if case .hop(let requestedResume) = EpisodicAssetSanityPolicy.recovery(
            explicitPick: currentPickWasExplicit,
            continueWatching: currentPlaybackIsResume,
            hasAlternative: hasAlternative,
            originalResumeSeconds: assetSanityRequestedResume
        ) {
            qualityFloorHopUsed = true
            let viewerWasPaused = playbackDeadlineClock.isPaused
            currentTime = 0
            if hopToNextSource(
                reason: "decoded picture below the chosen quality",
                resumeOverride: requestedResume,
                allowBeyondFailureBudget: true
            ) {
                if viewerWasPaused { coordinator.player?.pause() }
                return true
            }
        }
        // A refused replacement may already have retired this load.
        guard coordinator.player?.activeLoadToken == loadToken else { return true }
        coordinator.player?.pause()
        pendingAdvance?.terminal = true
        if pendingAdvance != nil { uncommittedIdentityBlocked = true }
        loadErrorMsg = "This stream plays below the previous episode’s resolution. Choose another source."
        presentTerminalLoadFailure()
        return true
    }

    private func handleRejectedEpisodicAsset(loadToken: PlayerLoadToken) {
        guard loadToken == coordinator.player?.activeLoadToken,
              assetSanityAttempt.isRejected(owner: loadToken) else { return }
        let originalResume = assetSanityRequestedResume
        let hasAlternative = nextUntriedStream() != nil
        let viewerWasPaused = isPaused
        srcProbe(
            "rejected mismatched asset originalResume=\(Int(originalResume))s alternative=\(hasAlternative)"
        )
        loadTimeout?.cancel()
        recoveryDeadline?.cancel()
        recoveryDeadline = nil
        invalidateLocalTrickplayCapture()
        assetSanityDeferredStartToken = nil
        cancelAssetSanityObservationDeadline()
        switch EpisodicAssetSanityPolicy.recovery(
            explicitPick: currentPickWasExplicit,
            continueWatching: currentPlaybackIsResume,
            hasAlternative: hasAlternative,
            originalResumeSeconds: originalResume
        ) {
        case .hop(let requestedResume):
            hasStartedPlaying = false
            currentTime = 0
            if hopToNextSource(
                reason: "source returned a short audio-less preview",
                resumeOverride: requestedResume,
                allowBeyondFailureBudget: true
            ) {
                if viewerWasPaused { coordinator.player?.pause() }
                return
            }
        case .showMismatch:
            break
        }
        // Keep the viewer's transport state across a synchronous source replacement. An implementation
        // pause here would survive libmpv loadfile and freeze the valid replacement despite a full cache.
        coordinator.player?.pause()
        loadErrorMsg = "This source returned a stream that does not match the selected title."
        presentTerminalLoadFailure()
    }

    private func handleProperty(_ name: String, _ data: Any?, loadToken: PlayerLoadToken? = nil) {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned { return } // the paused local decoder cannot overwrite receiver telemetry
        #endif
        // A late first-frame/EOF event cannot resurrect a terminal attempt. A deliberate retry or
        // accepted replacement reopens callbacks; the existing load-token gates still fence old events.
        guard !loadFailed else { return }
        if isAetherEngineActive, let loadToken, loadToken == coordinator.player?.activeLoadToken {
            aetherProgressOwner = loadToken
        }
        // Aether's optimistic seek clock is not rendered progress or EOF evidence.
        // Its wrapper publishes a new owned sample when the physical position settles.
        if isAetherEngineActive, name == MPVProperty.timePos,
           let event = data as? PlayerTimePositionEvent,
           event.loadToken == coordinator.player?.activeLoadToken, !event.transportSettled {
            completionEvidence.invalidateSettledPosition(owner: event.loadToken)
            watchedDwell.reset()
            return
        }
        if let loadToken, let transfer = engineSurfaceTransfer,
           transfer.accepts(observedOwner: loadToken, activeOwner: coordinator.player?.activeLoadToken,
                            currentContext: resumeSurfaceContext(engine: isAVPlayerActive ? .avPlayer : .libmpv)) {
            recoveryPauseOwner = nil
            if enginePauseForSurface(engine: isAVPlayerActive ? .avPlayer : .libmpv) {
                recoveryPauseOwner = loadToken
                recoveryPauseTarget = avSurfaceResumeOrigin ?? currentTime
                recoveryPauseIntent = true
                coordinator.player?.pause()
            }
            engineSurfaceTransfer = nil
        }
        if let loadToken, loadToken == recoveryPauseOwner,
           loadToken == coordinator.player?.activeLoadToken,
           name == MPVProperty.timePos, let event = data as? PlayerTimePositionEvent,
           event.loadToken == loadToken, event.transportSettled,
           abs(event.seconds - recoveryPauseTarget) <= 2 {
            recoveryPauseOwner = nil
            if recoveryPauseIntent { coordinator.player?.pause() }
        }
        if let loadToken, loadToken == coordinator.player?.activeLoadToken {
            adoptResumeSurfaceIfCurrent(loadToken: loadToken)
            firstFrameCover.bind(owner: loadToken,
                mountGeneration: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0,
                media: firstFrameCoverMedia)
            // AV callbacks are generation-fenced by the engine; mpv uses a fresh token per mount.
            completionEvidence.begin(owner: loadToken,
                                     mountGeneration: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0)
            beginAssetSanityAttemptIfNeeded(
                loadToken: loadToken,
                requestedResumeOrigin: avSurfaceResumeOrigin
                    ?? (hasStartedPlaying ? currentTime : episodeResumeOrigin)
            )
            if name == MPVProperty.duration, let seconds = data as? Double {
                completionEvidence.recordDuration(seconds, owner: loadToken)
                if let source = TrickplayCaptureSource(player: coordinator.player, loadToken: loadToken) {
                    scrubThumbnails.observeNativeCaptureDuration(seconds, source: source)
                }
            } else if name == MPVProperty.timePos, let event = data as? PlayerTimePositionEvent,
                      event.loadToken == loadToken {
                completionEvidence.recordPosition(
                    event.seconds, owner: loadToken, transportSettled: event.transportSettled)
            }
        }
        if pendingAdvance == nil, supersededAdvance == nil,
           let loadToken, loadToken == coordinator.player?.activeLoadToken {
            committedLoadToken = loadToken
        }
        if name == MPVProperty.duration, let value = data as? Double,
           !callbackBelongsToCommittedMedia(loadToken) {
            if pendingAdvance?.issued == true, loadToken == pendingAdvance?.loadToken {
                pendingAdvance?.deferredDuration = value
                recheckParkedAssetAfterTelemetry(loadToken: loadToken)
            } else if supersededAdvance?.pending.issued == true,
                      loadToken == supersededAdvance?.pending.loadToken {
                supersededAdvance?.pending.deferredDuration = value
            }
            return
        }
        if name == MPVProperty.trackList, !callbackBelongsToCommittedMedia(loadToken) {
            if pendingAdvance?.issued == true, loadToken == pendingAdvance?.loadToken {
                pendingAdvance?.deferredTrackList = true
                recheckParkedAssetAfterTelemetry(loadToken: loadToken)
            } else if supersededAdvance?.pending.issued == true,
                      loadToken == supersededAdvance?.pending.loadToken {
                supersededAdvance?.pending.deferredTrackList = true
            }
            return
        }
        if name == MPVProperty.seekable, let value = data as? Bool,
           !callbackBelongsToCommittedMedia(loadToken) {
            if pendingAdvance?.issued == true, loadToken == pendingAdvance?.loadToken {
                pendingAdvance?.deferredSeekable = value
            } else if supersededAdvance?.pending.issued == true,
                      loadToken == supersededAdvance?.pending.loadToken {
                supersededAdvance?.pending.deferredSeekable = value
            }
            return
        }
        switch name {
        case MPVProperty.pausedForCache:
            if let loadToken, loadToken != coordinator.player?.activeLoadToken { return }
            if let b = data as? Bool {
                if b { watchedDwell.reset() }
                buffering = b
            }
        case MPVProperty.videoParamsSigPeak:
            if let p = data as? Double { isHDR = p > 1.0 }
        case MPVProperty.videoParamsGamma:
            refreshMetadataFacts(loadToken: loadToken)
        case MPVProperty.timePos:
            if let event = data as? PlayerTimePositionEvent,
               PlayerLoadProvenanceState.accepts(
                callbackToken: event.loadToken,
                activeToken: coordinator.player?.activeLoadToken
               ) {
                let d = event.seconds
                updateWatchedDwell(with: event)
                guard d.isFinite, d >= 0 else { return }
                // An earlier request can echo its destination during a new seek. A thumb
                // preview may move immediately, but this clock also drives history and Next.
                if event.mpvSeekSettlement != nil && !event.positionSettled { return }
                if event.positionSettled {
                    lastRawTimePos = d
                    lastRawTimePosOwner = event.loadToken
                    lastRawTimePosMountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
                }
                if pendingAdvance?.issued != true, supersededAdvance == nil {
                    committedLoadToken = event.loadToken
                }
                let supersededTick = supersededAdvance?.pending.issued == true
                    && event.loadToken == supersededAdvance?.pending.loadToken
                if supersededTick { return }
                let avStartEvidence = (coordinator.player as? AVPlayerEngineController)?.playbackStartEvidence
                if pendingAdvance?.issued == true,
                   event.loadToken == pendingAdvance?.loadToken,
                   ApplePlaybackStartPolicy.shouldIgnoreIssuedAdvanceTick(
                       positionSeconds: d, positionSettled: event.transportSettled,
                       avPlayerEvidence: avStartEvidence) { return }
                if let target = postFrameResumeSeekWatchdogTarget,
                   postFrameResumeSeekWatchdogOwner == event.loadToken,
                   event.transportSettled,
                   abs(d - target) <= 5 {
                    // A source/generation-owned settled sample proves the deferred seek landed. Retire the
                    // watchdog before later manual seeking can make its old target appear to have failed.
                    cancelPostFrameResumeSeekWatchdog()
                }
                if ApplePlaybackStartPolicy.hasStarted(
                    positionSeconds: d, positionSettled: event.transportSettled,
                    avPlayerEvidence: avStartEvidence),
                   !hasStartedPlaying {
                    if let pending = pendingAdvance {
                        guard pending.issued,
                              PlayerLoadProvenanceState.canCommit(
                                callbackToken: event.loadToken,
                                activeToken: coordinator.player?.activeLoadToken,
                                pendingToken: pending.loadToken
                              ) else { return }
                    }
                    // Validate the real audio inventory before committing the next episode or reporting
                    // progress. A French/Japanese file cannot satisfy an English-audio binge preference.
                    assetSanityDeferredStartToken = event.loadToken
                    assetSanityDeferredStartPosition = d
                    guard admitIncomingEpisodeAudio(loadToken: event.loadToken) else { return }
                    DiagnosticsLog.log(
                        "playback",
                        String(
                            format: "first frame position=%.3fs lane=%@ resume=%.3fs autoSkip=%@",
                            d,
                            coordinator.player?.diagnosticLane ?? "unknown",
                            // The framed load's own requested start; the launch resume belongs to the
                            // episode the viewer opened, not to an advanced one.
                            avSurfaceResumeOrigin ?? episodeResumeOrigin,
                            autoSkipDelaySeconds > 0 ? "on" : "off"
                        )
                    )
                    BingeHandoff.recorder.mark(.frame, owner: event.loadToken)
                    scheduleBingeHandoffFinish(owner: event.loadToken)
                    // [src-probe] FIRST FRAME: the overlay/spinner is about to clear and real playback begins.
                    // The gap between LOAD START and this line is the true startup latency; if a reconnect/hop
                    // message showed during that window (see the overlay-set probes) it was a transient shown
                    // then cleared here, not a real failure.
                    srcProbe("FIRST FRAME at pos=\(String(format: "%.1f", d))s (playback started, clearing overlays)")
                    hasStartedPlaying = true
                    airPlayAttempt = nil
                    rearmAVStallWatchdogItemGenerationIfOwned(by: event.loadToken)
                    cancelAVReplacementFirstFrameDeadlineIfOwned(by: event.loadToken)
                    directAVNoFrameRecovery = nil
                    firstFrameRenderedAt = ProcessInfo.processInfo.systemUptime
                    RecentPlayback.shared.record(.started, screen: playbackGateToken)
                    if isLive, !playbackExited, !castOwnsPlayback, !isTrailer, downloadedPlayback == nil,
                       ownsLivePresentation(), coordinator.player?.activeLoadToken == event.loadToken {
                        liveNavigation?.confirmPlayback(curMeta)
                    }
                    midPlayFailureResume = nil   // a mount that is playing owns its own position again
                    // Deferred libmpv resume seek: the pipeline is now warm (first frame rendered), so this lands
                    // as an ordinary scrub instead of the cold pre-first-frame seek that wedged video output.
                    // AVPlayer never stashes one (its resume is a pre-mount remux origin), so this is a no-op there.
                    if let t = pendingLibmpvResumeSeek {
                        pendingLibmpvResumeSeek = nil
                        seekAfterFirstFrame(to: t, actualPosition: d, owner: event.loadToken)
                    }
                    // FIRST-FRAME COMMIT (binge-desync fix): the incoming episode's file actually
                    // rendered, so publish an in-flight advance NOW, before anything below
                    // (recordLastStream, the scrobble start) reads curMeta/curTitle - the store record
                    // then captures a matching (videoId, url) pair by construction.
                    let deferredDuration = pendingAdvance?.deferredDuration
                    let deferredTrackList = pendingAdvance?.deferredTrackList == true
                    let deferredSeekable = pendingAdvance?.deferredSeekable
                    let pendingAdvanceMetadata = pendingAdvance?.meta
                    let validatingPendingAdvance = pendingAdvanceMetadata != nil
                    // Validate the incoming episode while its identity is still parked. A short audio-less
                    // preview can render one frame; publishing first made the decoy current before the
                    // mismatch path could pause and hop away.
                    assetSanityDeferredStartToken = event.loadToken
                    assetSanityDeferredStartPosition = d
                    guard settleAssetSanityIfPossible(
                        loadToken: event.loadToken,
                        position: d,
                        metadata: pendingAdvanceMetadata,
                        publishStartEffects: !validatingPendingAdvance
                    ) else { return }
                    if validatingPendingAdvance {
                        guard assetSanityAttempt.isAccepted(owner: event.loadToken) else {
                            // Keep the parked identity and the start watchdog alive while telemetry is still
                            // incomplete. No first-frame commit is allowed on a mere rendered-frame receipt.
                            hasStartedPlaying = false
                            return
                        }
                        guard commitPendingAdvanceOnFirstFrame(loadToken: event.loadToken) else { return }
                        publishAssetSanityStartEffectsIfNeeded(
                            loadToken: event.loadToken, position: d
                        )
                    }
                    if let deferredDuration {
                        handleProperty(MPVProperty.duration, deferredDuration, loadToken: event.loadToken)
                    }
                    if deferredTrackList {
                        handleProperty(MPVProperty.trackList, nil, loadToken: event.loadToken)
                    }
                    if let deferredSeekable {
                        handleProperty(MPVProperty.seekable, deferredSeekable, loadToken: event.loadToken)
                    }
                    loadTimeout?.cancel()
                    // The provider resolver captures the STILL-MOUNTED item's token. A late first frame
                    // from that item therefore matches the token but must not cancel the refresh or a
                    // joined engine switch. Only a frame after the provider transaction has finished
                    // may retire ordinary retries.
                    if !nativeDebridFreshLinkRecovery.freshLinkInFlight {
                        autoRetryTask?.cancel()
                    }
                    recoveryDeadline?.cancel(); recoveryDeadline = nil
                    #if os(iOS) || os(macOS)
                    avStartWatchdog?.cancel(); avStartWatchdog = nil   // a playable frame arrived: keep AVPlayer
                    // [dv] time-to-first-frame for the watchdog trail (one-shot: armedAt self-clears). Only
                    // the remux lane logs it; the mpv lane / plain AVPlayer starts are not the diag target.
                    if let armed = avWatchdogArmedAt {
                        avWatchdogArmedAt = nil
                        if (coordinator.player as? AVPlayerEngineController)?.isRemuxMounted == true {
                            DiagnosticsLog.log("dv", String(format: "remux first frame in %.1fs (start watchdog disarmed)", Date().timeIntervalSince(armed)))
                        }
                    }
                    #endif
                    reconnecting = episodeResolveGeneration != nil || nativeDebridFreshLinkRecovery.freshLinkInFlight
                    loadFailed = false
                    autoRetryCount = 0
                    // Lock Screen / Control Center / media-key transport. Relative mpv seek so the skip always
                    // works off the LIVE position (a captured currentTime would be stale in these long-lived
                    // targets); the absolute seek is the system progress bar's own drag. play/pause are
                    // DISTINCT from the toggle now: the system sends the command it wants, so routing an
                    // explicit "play" into a toggle paused a playing film (#157).
                    NowPlayingCenter.wireCommands(
                        play: {
                            viewerPlay()
                            publishWatchPartyControl("play", position: currentTime)
                        },
                        pause: {
                            viewerPause()
                            publishWatchPartyControl("pause", position: currentTime)
                        },
                        togglePause: { viewerToggleFromWatchPartyInput() },
                        seekBy: { delta in
                            AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
                            guard delta.isFinite, currentTime.isFinite else { return }
                            if handleDeferredResumeUserSeek(.relative(delta)) {
                                pendingPlayerStep = nil
                                publishWatchPartyControl("seek", position: currentTime)
                                return
                            }
                            let step = playerStep(by: delta)
                            let target = step?.target ?? currentTime + delta
                            if let visible = currentSkip, !visible.contains(target) { currentSkip = nil }
                            cancelPendingResumeForUserSeek()
                            if let step, step.replacesPending || coordinator.player is AVPlayerEngineController {
                                coordinator.player?.seek(to: step.target)
                            } else {
                                coordinator.player?.seek(by: delta)
                            }
                            rememberDispatchedStep(step)
                            if target.isFinite { publishWatchPartyControl("seek", position: max(0, target)) }
                        },
                        seekTo: { position in
                            AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
                            guard position.isFinite else { return }
                            pendingPlayerStep = nil
                            if handleDeferredResumeUserSeek(.absolute(position)) {
                                publishWatchPartyControl("seek", position: currentTime)
                                return
                            }
                            if let visible = currentSkip, !visible.contains(position) { currentSkip = nil }
                            cancelPendingResumeForUserSeek()
                            coordinator.player?.seek(to: position)
                            publishWatchPartyControl("seek", position: position)
                        },
                        stepSeconds: seekStepSeconds,
                        canScrub: NowPlayingPolicy.allowsScrubbing(duration: duration, isLive: effectivelyLive))
                    updateNowPlaying(at: d, force: true)   // publish the card immediately, not on the next tick
                    fetchPooledSubtitles()          // community-subtitle pool (P2/P3), fail-soft + gated
                    uploadEmbeddedSubtitlesIfNeeded()   // best-effort pooling of the file's own text tracks (P4)
                    applyPersistedVolume()          // restore the saved in-player volume + mute (D5)
                    startStallWatchdog()            // arm mid-playback freeze detection
                    fetchSkipTimestamps()           // crowd intro/outro spans (disk-cached, non-blocking)
                    fetchAddonSubtitles()
                }
                if pendingMPVPreview.holds(event.loadToken),
                   let mpv = coordinator.player as? MPVMetalViewController,
                   !mpv.stillOwnsSeekPosition(event) { return }
                var landedStep = false
                if let step = pendingPlayerStep {
                    let generation = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
                    let receipt = step.receipt(owner: event.loadToken, generation: generation, position: d,
                                               physical: event.positionSettled, attributed: event.transportSettled,
                                               now: ProcessInfo.processInfo.systemUptime)
                    if receipt == .retired || receipt == .landed { pendingPlayerStep = nil }
                    guard event.positionSettled, receipt != .waiting else { return }
                    landedStep = receipt == .landed
                }
                if !scrubbing {
                    currentTime = d
                    if event.positionSettled && pendingMPVPreview.holds(event.loadToken) {
                        pendingMPVPreview.adopted(owner: event.loadToken)
                    }
                    if assetSanityDeferredStartToken == event.loadToken,
                       !assetSanityAttempt.isAccepted(owner: event.loadToken),
                       !assetSanityAttempt.isRejected(owner: event.loadToken),
                       !settleAssetSanityIfPossible(
                        loadToken: event.loadToken, position: d
                       ) {
                        return
                    }
                    // Durationless-stream fallback (mirrors TVPlayerView): many debrid direct-HTTP MKVs
                    // never DELIVER mpv's `duration` EVENT, yet the property reads fine - and the resume
                    // seek, the ~5s progress pushes, and watched-at-90% all key off `duration > 0`, so
                    // those streams never saved a watch position. Poll the engine each (coalesced) tick
                    // until a real value lands and route it through the same handling as the event.
                    if completionEvidence.observedDuration(owner: event.loadToken) == nil, !effectivelyLive,
                       let engineDur = coordinator.player?.editionDurationSeconds(), engineDur.isFinite, engineDur > 0 {
                        handleProperty(MPVProperty.duration, engineDur, loadToken: event.loadToken)
                        guard callbackBelongsToCommittedMedia(event.loadToken), !loadFailed else { return }
                    }
                    let assetSanityAccepted = assetSanityAttempt.isAccepted(owner: event.loadToken)
                    let automaticHistoryAllowed = assetSanityAccepted && automaticHistoryDuration(owner: event.loadToken) != nil
                    if automaticHistoryAllowed {
                        if historyStartEffectsToken != event.loadToken {
                            publishAssetSanityStartEffectsIfNeeded(loadToken: event.loadToken, position: d)
                        }
                        suppressedResumeFloor = DeferredResumeFloorPolicy.floorAfterAcceptedPlayback(
                            currentFloor: suppressedResumeFloor,
                            positionSeconds: d
                        )
                    }
                    #if !os(tvOS)
                    if skipDBPreviewing, d >= skipDBEditStart {
                        skipDBPreviewing = false
                        skipDBPreviewReturnPosition = nil
                        skipDBPreviewOwner = nil
                        issueSeek(to: skipDBEditEnd, reason: "preview-end")
                    }
                    #endif
                    updateCurrentSkip(at: d)
                    updateNowPlaying()
                    NowPlayingCenter.setScrubbingEnabled(
                        NowPlayingPolicy.allowsScrubbing(duration: duration, isLive: effectivelyLive))
                    // Provision the community key off meta.runtime the moment the behind-playback meta lands
                    // (idempotent; no-op once keyed), so capture starts even without a duration event.
                    if assetSanityAccepted { configureCommunityTrickplayProvisional() }
                    maybeCaptureLocalTrickplay(at: d)
                    // Live streams must NOT write a resume offset: their "position" is just elapsed
                    // wall-clock of the buffer, and persisting it would make a later open seek into a
                    // bogus offset (or drop a fake Continue-Watching entry).
                    if landedStep && !isAetherEngineActive {
                        reportSeek(d)
                    } else if !holdsSeekProgress(event.loadToken), automaticHistoryAllowed, !effectivelyLive,
                       duration > 0, landedStep || d - lastReported >= 20 || pendingAetherSeekProgressOwner == event.loadToken {   // push progress ~every 20s, the tvOS cadence
                        // Each report is a full native-engine transaction (state hydrate + validation), so a
                        // 5 s cadence kept a core busy during playback. Pause, seek and exit still report at once.
                        pendingAetherSeekProgressOwner = nil
                        lastReported = d
                        reportProgress(d)
                    }
                    // ~60s in → the user is really watching this: auto-add to the Library (D8) and send the
                    // anonymized fleet watch ping (D9), each once per playback. Both are idempotent + gated
                    // (D8 by the setting + per-profile dedup; D9 by MoatConsent + per-title/day dedup), so a
                    // resume that starts past 60s, a source hop, or an episode switch never double-fires here
                    // for the same title. Skipped for live (no library/ranking meaning) and ad-hoc plays.
                    if automaticHistoryAllowed, !autoAddedThisPlayback,
                       !effectivelyLive, d >= 60, let m = curMeta {
                        autoAddedThisPlayback = true
                        LibraryAutoAdd.addIfNeeded(meta: m, core: core, enabled: autoAddLibrary,
                                                   target: playbackMutationTarget)
                        // Resolve a tmdb:… hub/catalog id to its tt identity first (fire-and-forget on a cache
                        // miss) so those plays feed the pool too; a tt id still pings inline. Never blocks.
                        WatchSignalClient.pingResolvingTMDB(contentId: m.libraryId, type: m.type, seriesHint: m.season != nil)
                    }
                    // Halfway through a series episode, prepare and retain the NEXT episode's exact settled
                    // source. Auto-advance consumes that generation-owned value without a cold re-rank, then
                    // advances CoreBridge's episode identity before issuing the already selected stream.
                    // Past forty percent when the duration is known, or after 90 s of playback when it ISN'T
                    // (the tvOS gate): many debrid MKVs never emit mpv's `duration`, so the duration>60 trigger
                    // alone never fired for them and the next episode never pre-heated (the "next episode
                    // cold-starts" case). The attempt policy bounds retries, re-warms once late in the
                    // episode, refreshes an expired value, and reserves one final credits recovery.
                    if assetSanityAccepted, !effectivelyLive,
                       (duration <= 0 || duration > 60),
                       PreparedEpisodeAttemptPolicy.isCommitted(position: d, duration: duration) {
                        warmNextIfNeeded()
                    }
                    updateNextVideo(position: d, accepted: assetSanityAccepted)
                    // In the last 150 s, once the next episode's URL has settled, let mpv open it while this
                    // one ends, so the auto-advance adopts that open (BingePrefetchHandoff.swift).
                    if assetSanityAccepted, !effectivelyLive { armBingePrefetchIfEligible(position: d) }
                }
                if hasStartedPlaying, observedAudioLanguage == nil, incomingEpisodeChoice == nil,
                   assetSanityAttempt.isAccepted(owner: event.loadToken),
                   metadataRetry.shouldRetryAudio(owner: event.loadToken, now: ProcessInfo.processInfo.systemUptime) {
                    rememberAcceptedSeriesChoice()
                }
            }
        case MPVProperty.duration:
            if let d = data as? Double {
                if d != duration || !d.isFinite || d <= 0 { watchedDwell.reset() }
                duration = d
                retireUnusableSkipLookupDuration(loadToken: loadToken, durationSeconds: d)
                if !appliedSize, d > 0 {                 // re-apply the size mode on every (re)load
                    appliedSize = true
                    coordinator.player?.setVideoSize(videoSize)
                }
                // Resume from the LAUNCH offset only on the very first load. Source switches / stall
                // reloads resume at the live position via `nudgeResume`, so this must not fire again
                // (it would yank a mid-playback switch back to the original 0:00 launch offset).
                if !appliedInitialResume, d > 0 {
                    appliedInitialResume = true
                    let initialResume = assetSanityAttempt.owner.map { $0 == loadToken } == true ? assetSanityRequestedResume : trackerLaunchOffset
                    if initialResume.isFinite, initialResume >= d,
                       coordinator.player?.ownsEditionResumeOrigin(seconds: initialResume) == true {
                        coordinator.player?.seek(to: 0) // preserve the existing out-of-range fresh-start rule
                    }
                    if initialResume.isFinite, initialResume > 0, initialResume < d {   // this exact load's requested origin
                        // A remux resume is fulfilled before mount by rebuilding from the configured source
                        // origin. Do not seek AVPlayer into a forward-only playlist after mount. Verify the
                        // achieved keyframe origin instead; only a genuinely unreachable request needs the
                        // progress floor and an unavailable notice.
                        if coordinator.player?.ownsEditionResumeOrigin(seconds: initialResume) == true {
                            // Aether consumed this origin before load. Protect the stored position until
                            // settled playback reaches it; do not replace its start with a second seek.
                            suppressedResumeFloor = max(suppressedResumeFloor ?? 0, initialResume)
                        } else if let av = coordinator.player as? AVPlayerEngineController,
                                  let origin = av.achievedRemuxTimelineOriginSeconds {
                            let retainedFloor = DeferredResumeSeekReconciliationPolicy.floorAfterAutomaticResume(
                                currentFloor: suppressedResumeFloor, abandonment: abandonedResumeRecovery,
                                currentOwner: loadToken, proposedFloor: nil, retirement: retiredResumePersistenceFloor,
                                currentMedia: resumeMediaIdentity(for: loadToken)
                            )
                            switch RemuxResumePolicy.preStartSeek(target: initialResume, origin: origin) {
                            case .satisfied:
                                suppressedResumeFloor = retainedFloor
                                currentTime = origin
                                lastReported = origin
                            case .hidePreroll:
                                // AVPlayerEngine issues the actual corrective local seek (root-cause report
                                // section 7); this is only the UI/progress bookkeeping. Once that seek lands,
                                // the viewer sees `resumeSeconds`, not `origin`, so report that here too.
                                suppressedResumeFloor = retainedFloor
                                currentTime = initialResume
                                lastReported = initialResume
                            case .unreachable:
                                suppressedResumeFloor = max(suppressedResumeFloor ?? 0, initialResume)
                                lastReported = suppressedResumeFloor ?? initialResume
                                showEngineNotice("That resume point is unavailable for this source. Playing from the earliest available position.")
                            }
                        } else {
                            // A pre-first-frame absolute seek on a cold libmpv pipeline arms mpv's cache-emptying
                            // hold and wedges video output (blank + frozen timer); defer it to the first-frame
                            // commit so it lands as an ordinary warm scrub, which is proven to render. If the
                            // pipeline is already warm (a deferred-duration re-injection at the first frame), seek
                            // now - that is the normal scrub path.
                            let actualPosition = currentTime
                            currentTime = initialResume
                            lastReported = initialResume
                            if !hasStartedPlaying {
                                pendingLibmpvResumeSeek = initialResume
                            } else if !isAVPlayerActive, !isAetherEngineActive, let loadToken {
                                // Duration can arrive after the first frame. Use the same
                                // recovery ticket and floor regardless of event order.
                                seekAfterFirstFrame(to: initialResume, actualPosition: actualPosition, owner: loadToken)
                            } else {
                                coordinator.player?.seek(to: initialResume)
                            }
                        }
                    }
                }
                refreshSkipSegments()
                // The real duration sharpens the community trickplay key and subtitle release fingerprint,
                // but only after the exact load has passed asset sanity. A rejected short preview can share the
                // episode's local cache key, so publishing its duration here would poison the replacement load.
                publishAcceptedDurationSideEffectsIfNeeded(
                    loadToken: loadToken, durationSeconds: d
                )
                if let loadToken,
                   assetSanityDeferredStartToken == loadToken,
                   !settleAssetSanityIfPossible(
                    loadToken: loadToken,
                    position: assetSanityDeferredStartPosition
                   ) {
                    return
                }
            }
        case MPVProperty.seekable:
            // Runtime live-detection: a VOD turns seekable once playback starts, a live feed stays
            // non-seekable. `effectivelyLive` reads this only after `hasStartedPlaying`, so a transient
            // false during initial buffering can't mis-flag a movie as live.
            if let s = data as? Bool { isSeekable = s }
        case MPVProperty.demuxerCacheTime:
            // Buffered-ahead edge (absolute seconds) for the YouTube-style grey scrubber band. Fail-soft:
            // ignore non-finite / behind-playhead values so the band never runs backward or breaks the bar.
            if let d = data as? Double, d.isFinite, d >= currentTime { bufferedTime = d }
        case MPVProperty.pause:
            if let loadToken, loadToken != coordinator.player?.activeLoadToken { return }
            if let paused = data as? Bool, paused { watchedDwell.reset() }
            // play()/pause() emit MPVProperty.pause optimistically and the KVO echo then arrives with the same
            // value, so gate every side effect on a real change: the scrobble pause/resume must fire once per
            // press, not twice (this also collapses the pre-existing KVO double-fire). The now-playing write is
            // idempotent, so running it only on a real change is correct.
            if let b = data as? Bool, b != isPaused {
                isPaused = b
                if b { localNNTPStallRecovery.suspend() }
                // The engine writes position ticks at most every 30 s; make the latest one durable on pause.
                if b { core.flushNativeProgress() }
                // A pause uploads the progress held while playing once it has lasted the pause settle;
                // playing again holds it once more, so a short pause uploads nothing.
                if b {
                    VortXSyncManager.shared.releasePlaybackProgressUploads(
                        owner: playbackGateToken, settle: NativeForegroundSyncPolicy.PushQueue.playbackPauseSettle)
                } else { VortXSyncManager.shared.holdPlaybackProgressUploads(owner: playbackGateToken) }
                #if os(iOS) || os(macOS)
                if b {
                    suspendAVReplacementFirstFrameDeadline()
                } else {
                    resumeAVReplacementFirstFrameDeadlineIfOwned()
                }
                #endif
                // Reflect the play/pause state on the Lock Screen immediately (timePos stops ticking while
                // paused, so without this the now-playing rate would stay stuck at "playing").
                updateNowPlaying(force: true)
                // External sync (Trakt) live scrobble pause/resume. Scrobble ONLY: this handler persists
                // nothing else (no resume-point write). Additive + fail-soft + gated inside the coordinator;
                // a no-op with empty creds. Live content is excluded (parity with the start/stop hooks).
                // SIMKL has no live scrobble, so it is skipped by capability.
                if !holdsSeekProgress(loadToken), callbackBelongsToCommittedMedia(loadToken),
                   assetSanityAttempt.isAccepted(owner: loadToken),
                   let historyDuration = automaticHistoryDuration(owner: loadToken),
                   let m = curMeta, !effectivelyLive {
                    let pos = max(currentTime, suppressedResumeFloor ?? 0)
                    if b { ScrobbleCoordinator.shared.playbackPaused(m, position: pos, duration: historyDuration, sessionToken: playbackSessionID) }
                    else { ScrobbleCoordinator.shared.playbackResumed(m, position: pos, duration: historyDuration, sessionToken: playbackSessionID) }
                }
            }
            #if canImport(UIKit)
            // Recovery is one-shot and load/user-intent fenced, not a scrobble. An already-false echo
            // may still release deferred foreground work even if an intermediate pause was not observed.
            if let b = data as? Bool, !b { resumeDeferredForegroundMountRevalidation() }
            #endif
        case "vortx-owned-subtitle-state":
            guard callbackBelongsToCommittedMedia(loadToken) else { return }
            refreshTracks()
            if panelShowsSubtitleList { panelRows = rows(for: panel ?? .subtitles) }
        case MPVProperty.trackList:
            refreshTracks()
            if let loadToken, callbackBelongsToCommittedMedia(loadToken) {
                assetSanityTrackListToken = loadToken
            }
            let summary = coordinator.player?.mediaSummary()
            videoWidth = summary?.width ?? 0; videoHeight = summary?.height ?? 0; audioCodec = summary?.audioCodec ?? ""
            audioChannels = summary?.audioChannels ?? 0
            refreshMetadataFacts(loadToken: loadToken)
            // Gap A (#76): on AVPlayer, chapters() is [] at readyToPlay (loadChapters is async) and the engine
            // re-emits trackList precisely once they resolve, so re-pull skip candidates + chapter marks here.
            // On libmpv chapters() is already synchronous at duration, so this is a cheap no-op re-run there.
            refreshSkipSegments()
            let firstAutomaticTrackPass = !appliedAutoTracks && (!audioTracks.isEmpty || !subtitleTracks.isEmpty)
            // Audio and subtitles can arrive separately, including after a fallback to mpv.
            if firstAutomaticTrackPass || pendingAudioReapply != nil || pendingSubtitleReapply != nil {
                if firstAutomaticTrackPass { appliedAutoTracks = true }
                autoSelectTracks(applyAutomaticSelections: firstAutomaticTrackPass)
            }
            if let loadToken,
               assetSanityDeferredStartToken == loadToken,
               !settleAssetSanityIfPossible(
                loadToken: loadToken,
                position: assetSanityDeferredStartPosition
               ) {
                return
            }
        case MPVProperty.endFileError:
            switch terminalAction(for: loadToken, kind: .error) {
            case .handleCommitted:
                break
            case .handlePending:
                pendingAdvance?.terminal = true
                uncommittedIdentityBlocked = true
            case .markSupersededTerminal:
                supersededAdvance?.pending.terminal = true
                uncommittedIdentityBlocked = true
                return
            case .ignoreOutgoingError, .ignoreStale:
                return
            case .persistOutgoingCompletionOnly:
                return
            }
            if let exhaustion = data as? SeekEOFRecoveryExhaustion,
               handleExhaustedSeekEOFRecovery(exhaustion, loadToken: loadToken) { return }
            #if os(iOS) || os(macOS)
            // ANY AVPlayer failure, pre-start (a Profile 7 / TrueHD-only DV remux, a container AVPlayer
            // can't open) or MID-PLAY, demotes to libmpv IN PLACE: flipping avEngineFailed swaps
            // playerSurface to the mpv engine, which re-loads initialPlayback from scratch. A DV attempt
            // must never dead-end on the source-error screen (owner invariant).
            // A pre-first-frame failure demotes SILENTLY (no notice); a genuine mid-play decode failure keeps
            // the informative DV notice. Either way it re-loads the SAME source on libmpv, never a source hop.
            if coordinator.player is AVPlayerEngineController, !avEngineFailed {
                if retryBufferedInputIfNeeded(owner: loadToken) { return }
                let avFailureMessage = (data as? String) ?? "-"
                // A provider-issued transport URL can fail on either native engine without proving a decoder
                // fault. Re-mint this exact debrid file once before an AV -> MPV handoff, so the fallback
                // never inherits the URL that just failed to open.
                if recoverCurrentNativeDebridLink(reason: "AVPlayer failure") { return }
                // A terminal zero-packet source (the remux pre-scan proved EOF before any timestamped
                // base-video packet) can never produce a frame on libmpv either: it is the same dead bytes,
                // not a decoder problem. Hop to the next source instead of burning ~30s on a second engine
                // that is guaranteed to fail the same way. Only pre-first-frame failures qualify; a mid-play
                // failure already proves packets WERE flowing, so it keeps the existing in-place demote.
                if !hasStartedPlaying, RemuxFirstPacketFailure.isTerminalZeroPacket(avFailureMessage) {
                    guard BadSourceAutoRetrySetting.isEnabled() else {
                        loadErrorMsg = "This source did not produce playable media."
                        presentTerminalLoadFailure()
                        return
                    }
                    srcProbe("endFileError on AVPlayer -> terminal zero-packet source, hop instead of demote reason=\(avFailureMessage)")
                    if hopToNextSource(reason: "remux terminal zero-packet source") { return }
                }
                srcProbe("endFileError on AVPlayer -> demote to libmpv in place (not a hop) reason=\(avFailureMessage)")
                demoteAVPlayerToMPV(silent: !hasStartedPlaying)
                return
            }
            #if VORTX_AETHER_ENGINE
            // ANY AetherEngine failure, pre-start or mid-play, replays the SAME source on libmpv at the play
            // head. A provider link that expired is not an engine fault: re-mint it once first, as for AVPlayer,
            // unless the engine never started on this device.
            if let aether = coordinator.player as? AetherEngineController, !aetherEngineFailed {
                if retryBufferedInputIfNeeded(owner: loadToken) { return }
                if aether.player != nil, recoverCurrentNativeDebridLink(reason: "AetherEngine failure") { return }
                if demoteAetherToMPV(reason: (data as? String) ?? "-") { return }
            }
            #endif
            // Stale error from the just-dismounted AVPlayer engine (a queued event can land after the swap):
            // swallow it so it never burns the fresh mpv load's retry budget or paints the error overlay.
            // W2-A item 3a (tvOS twin in TVPlayerView): `endFileError` is a SHARED channel - libmpv emits on it
            // too - so a window keyed only on time would also eat the INCOMING engine's own fast, honest failure
            // and force the full post-demote timeout on a url libmpv already rejected. Only an event PROVEN to
            // belong to a different load than the dismounted engine's escapes; an untagged event, or a demote
            // whose outgoing token was never captured, keeps today's swallow (the fail-open direction).
            let provenFromIncomingEngine: Bool = {
                guard let loadToken, let outgoing = demotedEngineLoadToken else { return false }
                return loadToken != outgoing
            }()
            if let t = avDemotedAt, Date().timeIntervalSince(t) < 2, !provenFromIncomingEngine {
                srcProbe("endFileError SWALLOWED (stale post-demote grace <2s) reason=\((data as? String) ?? "-")")
                return
            }
            if provenFromIncomingEngine, let t = avDemotedAt, Date().timeIntervalSince(t) < 2 {
                srcProbe("endFileError inside the post-demote grace but from the INCOMING engine's own load -> handled, not swallowed reason=\((data as? String) ?? "-")")
            }
            if !hasStartedPlaying,
               let recovery = directAVNoFrameRecovery,
               recovery.url == (curURL ?? url),
               recovery.episodeGeneration == episodeSwitchGeneration,
               recovery.sourceGeneration == sourceSwitchGeneration,
               recovery.resumeGeneration == resumeRetryGeneration,
               recovery.mpvLoadToken == loadToken,
               loadToken == coordinator.player?.activeLoadToken {
                loadTimeout?.cancel()
                directAVNoFrameRecovery = nil
                DiagnosticsLog.log("playback", "fallback attempt=\(recovery.attemptID) stage=mpv-terminal outcome=no-first-frame")
                if recoverCurrentNativeDebridLink(reason: "post-AV MPV no-frame") { return }
                if currentPickWasExplicit {
                    loadErrorMsg = "This source didn't produce playable media. Choose another source."
                    presentTerminalLoadFailure()
                    return
                }
                if currentPlaybackIsResume, !resumeSourceReresolved,
                   retryResumeSameSource() { return }
                if hopToNextSource(reason: "fallback MPV produced no frame") { return }
                if loadErrorMsg.isEmpty { loadErrorMsg = "This source did not produce playable media." }
                presentTerminalLoadFailure()
                return
            }
            #endif
            if finalTransportFallback.takeFallback(failedOwner: loadToken, hasStartedPlaying: hasStartedPlaying) {
                // The prepared final URL did not open (expired, refused): reopen the add-on link once before
                // the ordinary retry and hop ladder spends any of its budget.
                srcProbe("endFileError on the prepared final URL -> reopen the add-on link once reason=\((data as? String) ?? "-")")
                DiagnosticsLog.log("binge", "final transport open failed; reopening the add-on link")
                retryLoad(resetAutoRetries: false)
                return
            }
            if !hasStartedPlaying {                  // only flag failures BEFORE playback
                srcProbe("endFileError -> handleLoadFailure reason=\((data as? String) ?? "-")")
                handleLoadFailure((data as? String) ?? "")
            } else if !isLive {
                handleMidPlayFailure((data as? String) ?? "", loadToken: loadToken)
            } else {
                srcProbe("endFileError IGNORED (live stream owns its own reconnect) reason=\((data as? String) ?? "-")")
            }
        case MPVProperty.endFileEof:
            // Only the auto-advance below opens the armed prefetch. Every other way out of this end removes the
            // appended entry before keep-open goes off, so mpv never plays what the app did not load.
            var keepsBingePrefetch = false
            defer {
                if !keepsBingePrefetch {
                    (coordinator.player as? MPVMetalViewController)?
                        .disarmBingePrefetch(owner: loadToken, reason: "end-without-advance")
                }
            }
            if let loadToken, rejectPrematureEOFIfNeeded(loadToken: loadToken,
                seekEOF: data as? SeekEOFRecoveryExhaustion) { return }
            let completionOnly: Bool
            switch terminalAction(for: loadToken, kind: .eof) {
            case .handleCommitted:
                completionOnly = false
            case .handlePending:
                if retryBufferedInputIfNeeded(owner: loadToken) { return }
                pendingAdvance?.terminal = true
                uncommittedIdentityBlocked = true
                loadTimeout?.cancel()
                handleLoadFailure("Episode ended before its first frame")
                return
            case .markSupersededTerminal:
                supersededAdvance?.pending.terminal = true
                uncommittedIdentityBlocked = true
                return
            case .persistOutgoingCompletionOnly:
                completionOnly = true
            case .ignoreOutgoingError, .ignoreStale:
                return
            }
            if !completionOnly, let loadToken {
                guard EpisodicAssetSanityPolicy.canAcceptIncompleteEvidenceAtEOF(
                    callbackOwner: loadToken,
                    deferredFirstFrameOwner: assetSanityDeferredStartToken,
                    hasStartedPlaying: hasStartedPlaying
                ) else {
                    loadTimeout?.cancel()
                    handleLoadFailure("Media ended before its first frame")
                    return
                }
                guard settleAssetSanityIfPossible(
                    loadToken: loadToken, position: currentTime
                ) else {
                    return
                }
                if !assetSanityAttempt.isAccepted(owner: loadToken) {
                    guard acceptIncompleteAssetSanityIfCurrent(
                        loadToken: loadToken, position: currentTime
                    ) else { return }
                }
            }
            // EOF completes a file. A short online file with unconfirmed runtime cannot complete its title.
            guard let historyDuration = automaticHistoryDuration(owner: loadToken) else {
                if !completionOnly { leavePlayback() }
                return
            }
            // Mark watched if the 90% tick didn't already, then advance or finish.
            if !markedWatched, !effectivelyLive, let m = curMeta {
                markedWatched = true
                core.markPlaybackWatched(m, target: playbackMutationTarget, sessionToken: playbackSessionID,
                                         allowEngineWrite: engineWritesOpen)
            }
            // External sync (Trakt/SIMKL): scrobble STOP at end-of-file (a completion). Additive + fail-soft +
            // gated + once-latched inside the coordinator (dedupes against the watched record above), no-op
            // with empty creds. Fired for the finishing episode before any in-place advance opens a new session.
            if !effectivelyLive, let m = curMeta, !holdsSeekProgress(loadToken) { ScrobbleCoordinator.shared.playbackStopped(m, position: max(currentTime, suppressedResumeFloor ?? 0), duration: historyDuration, sessionToken: playbackSessionID) }
            if completionOnly { return }
            if sleepAtEpisodeEnd {
                // Sleep timer set to "End of episode": this one finished, so stop here. Do NOT auto-advance,
                // and do NOT finishedWatching (that would clear the whole series from Continue Watching).
                sleepAtEpisodeEnd = false
                if let h = currentTorrentHash { closeTorrent(hash: h) }   // terminal exit: free the torrent engine (no-op for direct/debrid)
                DiskCacheSetting.clearCache()   // terminal: drop the finished title's on-disk buffer
                exitPlayerFullScreenIfNeeded()  // item 6: land back in windowed browse, not stranded fullscreen
                invalidateEpisodeWorkForExit()
                onClose()
            } else if upNextSuppressed {
                // User chose "Watch Credits": play through to the end, then stop here instead of
                // auto-advancing. The episode is already marked watched above, so Continue Watching
                // rolls to the next episode on its own without yanking the viewer out of the credits.
                if let h = currentTorrentHash { closeTorrent(hash: h) }   // terminal exit: free the torrent engine (no-op for direct/debrid)
                DiskCacheSetting.clearCache()   // terminal: drop the finished title's on-disk buffer
                exitPlayerFullScreenIfNeeded()  // item 6: land back in windowed browse, not stranded fullscreen
                invalidateEpisodeWorkForExit()
                onClose()
            } else if !skipEditActive, let meta = curMeta,
                      PlaybackTitleQueue.shared.ownsActive(playbackQueueToken, meta: meta) {
                if stillWatchingPromptEnabled,
                   PlaybackTitleQueue.shared.shouldConfirmAdvance(playbackQueueToken, meta: meta,
                                                                 after: stillWatchingAfterEpisodes) {
                    pendingStillWatchingQueue = true
                    presentStillWatching()
                } else if PlaybackTitleQueue.shared.completed(playbackQueueToken, meta: meta) {
                    leavePlayback()
                }
            } else if downloadedPlayback != nil, isEpisodePlaybackContext, !skipEditActive {
                let progress = loadToken.flatMap { completionEvidence.settledProgress(owner: $0) }
                finishDownloadedEpisode(eligibleEOF: DownloadRecord.permitsDownloadedAdvance(
                    position: progress?.position, duration: progress?.duration ?? 0))
            } else if canNextEpisode, let i = episodeIndex, !skipEditActive {
                guard episodeHasAired(allEpisodeRefs[i + 1].id) else { leavePlayback(); return }
                // In-place advance to the next episode: KEEP the cache (the same player keeps playing).
                // Suppressed while the skip editor is open so an end-of-credits edit isn't yanked away.
                // "Still watching?" binge guard: after N back-to-back auto-advances with zero interaction,
                // pause at this boundary and ask instead of rolling straight on (Continue resumes the roll).
                consecutiveAutoAdvances += 1
                if stillWatchingPromptEnabled, consecutiveAutoAdvances >= max(1, stillWatchingAfterEpisodes) {
                    presentStillWatching(pendingNext: allEpisodeRefs[i + 1].id)
                } else {
                    BingeHandoff.recorder.armAtEOF()
                    keepsBingePrefetch = goToEpisode(allEpisodeRefs[i + 1].id, autoAdvance: true)
                    if !keepsBingePrefetch && !loadFailed && !playbackExited { presentUnavailableEpisodeInventory() }
                }
            } else if hasNext, !skipEditActive {
                onNext()                                  // legacy non-episode caller (in-place)
            } else if !skipEditActive {
                if let m = curMeta, isEpisodePlaybackContext {
                    let decision = terminalSeriesDecision(for: m)
                    if decision == .refresh, !terminalFinalityRefreshUsed {
                        refreshTerminalSeriesInventory(for: m)
                        return
                    }
                    guard canExitAtKnownEpisodeBoundary else {
                        presentUnavailableEpisodeInventory()
                        return
                    }
                } else if let m = curMeta, terminalRewindGate.issueTerminalRewind() {
                    core.finishedWatching(libraryId: m.libraryId, target: playbackMutationTarget)
                }
                if let h = currentTorrentHash { closeTorrent(hash: h) }   // terminal exit: free the torrent engine (no-op for direct/debrid)
                DiskCacheSetting.clearCache()   // terminal: drop the finished title's on-disk buffer
                exitPlayerFullScreenIfNeeded()  // item 6: land back in windowed browse, not stranded fullscreen
                invalidateEpisodeWorkForExit()
                onClose()
            }
        default: break
        }
    }

    /// The chooser's installed players: none while it is closed, one LaunchServices pass per opening.
    private var externalChooserTargets: [ExternalPlayer.Target] {
        guard showExternalChooser else {
            externalPlayerTargets.targets = nil   // look again next time: a player may be installed meanwhile
            return []
        }
        if let cached = externalPlayerTargets.targets { return cached }
        let installed = ExternalPlayer.installed
        externalPlayerTargets.targets = installed
        return installed
    }

    /// Helper text for the "Play in another app" sheet, names installed players, or nudges the
    /// user to install one (in the Simulator none are installed, so this shows the install hint).
    private var externalChooserMessage: String {
        let names = externalChooserTargets.map(\.name)
        if names.isEmpty {
            return "Send this stream elsewhere. Install Infuse or VLC to play directly from here."
        }
        let message = "Send this stream to \(names.joined(separator: " or ")), or share it elsewhere."
        if names.contains("Infuse"), let caption = selectedInfuseCaption {
            return message + " Only the separate subtitle option shares the selected WebVTT address from "
                + (caption.proof.url.host ?? "the public site") + " with Infuse. Infuse fetches it independently."
        }
        if names.contains("Infuse"), let notice = InfuseDeepLink.captionNotice(selected: captureSubtitleChoice() != .off) {
            return message + " " + notice
        }
        return message
    }

    /// Persist the exact link that just started playing into LastStreamStore, so Continue-Watching can
    /// one-tap resume this stream and reopening the title auto-picks the same quality - the iOS/Mac twin
    // MARK: - Local trickplay capture

    private func showScrubPreview(at time: Double) {
        scrubThumbnails.showPreview(time: time) {
            guard HostedPreviewConsent.shared.grant != nil,
                  !playbackExited, !effectivelyLive, !castOwnsPlayback, !skipEditActive,
                  !loadFailed, !reconnecting, !switchingEpisode, hasStartedPlaying, !isTrailer,
                  downloadedPlayback == nil, curDebridRef == nil,
                  !hasUncommittedIssuedMedia, !persistenceBlockedForExit, pendingAdvance == nil, supersededAdvance == nil,
                  let metadata = curMeta, let load = coordinator.player?.activeLoadToken,
                  callbackBelongsToCommittedMedia(load), assetSanityAttempt.isAccepted(owner: load),
                  audioAllowsEffects(load), let source = TrickplayCaptureSource(player: coordinator.player, loadToken: load),
                  let duration = automaticHistoryDuration(owner: load),
                  playbackMutationTarget.stillOwnsCurrentContext(core: core),
                  let edition = curSourceStream?.hostedPreviewEdition(playing: curURL ?? url,
                                                                      isEpisode: isEpisodePlaybackContext) else { return nil }
            return HostedScrubClaim(target: playbackMutationTarget, metadata: metadata, source: source, duration: duration,
                                    edition: edition, playbackSessionID: playbackSessionID,
                                    sourceGeneration: sourceSwitchGeneration,
                                    episodeGeneration: episodeSwitchGeneration)
        }
    }

    private var trickplayLocalCacheKey: String {
        if let m = curMeta { return "v:\(m.libraryId):\(m.videoId)" }
        return "u:\((curURL ?? url).absoluteString)"
    }

    /// Key community trickplay EARLY off a PROVISIONAL duration from the title's `meta.runtime`, so capture
    /// begins at the first positive timePos even when mpv never emits its `duration` event (a debrid
    /// direct-HTTP MKV frequently doesn't). Fail-soft + idempotent: no-op without a tt id / parseable
    /// runtime; the real mpv duration later re-keys the exact bucket and unblocks uploads.
    private func configureCommunityTrickplayProvisional() {
        guard let m = curMeta else { return }
        if duration.isFinite, duration > 0 {
            guard let historyDuration = automaticHistoryDuration(owner: coordinator.player?.activeLoadToken) else { return }
            scrubThumbnails.configureCommunity(imdbId: m.libraryId, season: m.season, episode: m.episode,
                                               duration: historyDuration, isRealDuration: true)
            return
        }
        if let loaded = core.metaDetails?.meta, loaded.id == m.libraryId,
           let secs = loaded.runtimeSeconds, secs > 0 {
            // A tmdb-keyed hub play often carries its imdb id in the loaded meta for free
            // (behaviorHints.defaultVideoId = "tt…" / "tt…:s:e"); prefer it so the store skips its
            // network resolve. The store resolves any remaining tmdb id itself.
            let freeTT = m.libraryId.hasPrefix("tt") ? nil : CommunityTrickplay.ttPrefix(loaded.behaviorHints?.defaultVideoId)
            scrubThumbnails.configureCommunity(imdbId: freeTT ?? m.libraryId, season: m.season, episode: m.episode,
                                               duration: secs, isRealDuration: false)
            return
        }
        // The engine's metaDetails can be nil or holding ANOTHER title at play time (hub detail ->
        // add-on detail -> play replaces it, or the load raced), which silently killed the provisional
        // key: whole sessions captured frames that never became eligible to upload. Log the miss and
        // self-heal with a one-shot runtime fetch; mpv's real duration (when it does arrive) still
        // re-keys exactly as before. A tmdb-keyed play resolves its tt id FIRST (Cinemeta only speaks
        // imdb), and the resolver caches the mapping for the store's own keying. Fail-soft on every step.
        let key = "\(m.libraryId)|\(m.videoId)"
        guard let claim = trickplayRuntimeGate.begin(key: key, now: Date.timeIntervalSinceReferenceDate) else { return }
        trickplayRuntimeTask?.cancel()
        VXProbe.log("tp", "provisional key MISS: playing=\(VXProbeRedaction.identityToken(m.libraryId)) metaDetails=\(VXProbeRedaction.identityToken(core.metaDetails?.meta?.id)) (fetching runtime)")
        trickplayRuntimeTask = Task { @MainActor in
            var succeeded = false
            defer { trickplayRuntimeGate.finish(claim, now: Date.timeIntervalSinceReferenceDate, succeeded: succeeded) }
            var ttId = m.libraryId
            if !ttId.hasPrefix("tt") {
                guard ttId.lowercased().hasPrefix("tmdb"),
                      let tt = await CommunityTrickplay.resolveIMDbID(rawId: m.libraryId, seriesHint: m.season != nil) else {
                    VXProbe.log("tp", "provisional key MISS stays: unresolvable id \(VXProbeRedaction.identityToken(m.libraryId))")
                    return
                }
                ttId = tt
            }
            var secs = await Self.cinemetaRuntimeSeconds(kind: "movie", id: ttId)
            if secs <= 0 { secs = await Self.cinemetaRuntimeSeconds(kind: "series", id: ttId) }
            guard secs > 0 else {
                VXProbe.log("tp", "provisional key MISS stays: no cinemeta runtime for \(VXProbeRedaction.identityToken(ttId))")
                return
            }
            guard !Task.isCancelled, duration <= 0,
                  curMeta?.libraryId == m.libraryId, curMeta?.videoId == m.videoId else { return }
            succeeded = true
            scrubThumbnails.configureCommunity(imdbId: ttId, season: m.season, episode: m.episode,
                                               duration: secs, isRealDuration: false)
        }
    }

    /// One-shot Cinemeta runtime for the provisional trickplay key when the engine meta is unavailable
    /// or mismatched at play time. Returns 0 on any miss (network, shape, unparseable runtime).
    private static func cinemetaRuntimeSeconds(kind: String, id: String) async -> Double {
        guard let url = URL(string: "https://v3-cinemeta.strem.io/meta/\(kind)/\(id).json"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let meta = obj["meta"] as? [String: Any] else { return 0 }
        return parseRuntimeSeconds(meta["runtime"] as? String)
    }

    /// Minimal twin of CoreMeta.runtimeSeconds for a raw Cinemeta runtime string ("92 min", "1h 32m",
    /// "2:05:00"). Kept here because the raw JSON path above never decodes a full CoreMeta.
    private static func parseRuntimeSeconds(_ raw: String?) -> Double {
        guard let r = raw?.lowercased().trimmingCharacters(in: .whitespaces), !r.isEmpty else { return 0 }
        // Twin of CoreMeta.runtimeSeconds: compute in Double and cap each field so an add-on/Cinemeta garbage
        // value yields 0 rather than trapping on Int overflow. A field over 24h (86_400s) is rejected; the
        // total must be finite and positive and is clamped to a 24h ceiling.
        let maxSeconds = 86_400.0
        func field(_ rawField: Substring) -> Double? {
            guard let n = Double(rawField.trimmingCharacters(in: .whitespaces)),
                  n.isFinite, n >= 0, n <= maxSeconds else { return nil }
            return n
        }
        func finalize(_ seconds: Double) -> Double {
            guard seconds.isFinite, seconds > 0 else { return 0 }
            return min(seconds, maxSeconds)
        }
        if r.contains(":") {
            let p = r.split(separator: ":").compactMap { field($0) }
            if p.count == 3 { return finalize(p[0] * 3600 + p[1] * 60 + p[2]) }
            if p.count == 2 { return finalize(p[0] * 60 + p[1]) }
        }
        if let hRange = r.range(of: #"\d+\s*h"#, options: .regularExpression) {
            let h = Double(r[hRange].filter(\.isNumber)) ?? 0
            var mins = 0.0
            if let mRange = r.range(of: #"\d+\s*m"#, options: .regularExpression,
                                    range: hRange.upperBound..<r.endIndex) {
                mins = Double(r[mRange].filter(\.isNumber)) ?? 0
            }
            guard h <= maxSeconds, mins <= maxSeconds else { return 0 }
            return finalize(h * 3600 + mins * 60)
        }
        let minutes = Double(r.prefix { $0.isNumber }) ?? 0
        guard minutes <= maxSeconds else { return 0 }
        return finalize(minutes * 60)
    }

    private func maybeCaptureLocalTrickplay(at time: Double) {
        guard !localTrickplayCaptureBreaker.isOpen else { return }
        // Player-AGNOSTIC capture: both engines emit MPVProperty.timePos (libmpv's coalesced tick and the
        // AVPlayer engine's periodic time observer), so this drives capture on Mac/iOS for libmpv AND AVPlayer.
        // A parallel wall-clock timer (startTrickplayCaptureTimer) is the belt-and-suspenders backstop for a
        // stream whose timePos events are sparse/coalesced. Both funnel through captureTrickplayFrame.
        guard assetSanityAttempt.isAccepted(owner: coordinator.player?.activeLoadToken) else { return }
        guard TrickplayCaptureCadencePolicy.shouldCapture(
            playbackTime: time,
            lastCaptureTime: lastLocalTrickplayCapture,
            intervalSeconds: Self.trickplayCaptureIntervalSecs,
            playbackActive: !buffering && !isPaused,
            isScrubbing: scrubbing,
            captureInFlight: localTrickplayCaptureInFlight
        ) else { return }
        // A denied UHD capture never advances the success clock. Limit those
        // synchronous media queries separately, always rechecking before a grab.
        let now = ProcessInfo.processInfo.systemUptime
        guard let owner = coordinator.player?.activeLoadToken,
              metadataRetry.shouldCheckPreview(owner: owner, hdr: isHDR, now: now) else { return }
        let captureDecision = currentLocalTrickplayCaptureDecision()
        guard captureDecision.permitsLocalCapture else {
            metadataRetry.previewDenied(owner: owner, hdr: isHDR, now: now)
            return
        }
        // Report item 8: withhold capture until first frame + display settle so its GPU work cannot land in
        // the startup/renegotiation window the diagnosed drop bursts cluster in. tvOS is the platform with a
        // real HDMI display-mode renegotiation; HDRDisplayMode.isSwitchSettled is a permanently-true no-op
        // on iOS/macOS, so this reduces to the elapsed-time gate there. Checked here, after the cheap cadence
        // gate, so mediaSummary() (inside isCurrentContentUHDHDR) reads only at capture boundaries, not on
        // every timePos tick.
        guard TrickplayPresentationReadinessPolicy.isReady(
            elapsedSinceFirstFrame: firstFrameRenderedAt.map { ProcessInfo.processInfo.systemUptime - $0 },
            displaySwitchSettled: HDRDisplayMode.isSwitchSettled,
            isUltraHighDefinitionHDR: captureDecision.isUltraHighDefinitionHDR
        ) else { return }
        captureTrickplayFrame(at: time)
    }

    /// AVPlayer pulls an already-decoded pixel buffer, while libmpv captures inside the drawable path. Declare
    /// that backend explicitly so UHD HDR/DV keeps the safety gate only where the renderer can be disturbed.
    private func currentLocalTrickplayCaptureDecision() -> TrickplayLocalCaptureEligibilityPolicy.Decision {
        guard let player = coordinator.player else {
            return TrickplayLocalCaptureEligibilityPolicy.decision(
                .init(isUltraHighDefinition: false, dynamicRange: .unknown)
            )
        }
        let hint = (curHint ?? recordQualityText ?? "").lowercased()
        let dynamicRange: TrickplayLocalCaptureEligibilityPolicy.DynamicRange
        if player.contentIsDolbyVision || StreamRanking.isDolbyVision(hint) {
            dynamicRange = .dolbyVision
        } else if hint.contains("hdr10") {
            dynamicRange = .hdr10
        } else if hint.contains("hlg") {
            dynamicRange = .hlg
        } else if player.hdrAvailable || hint.contains("hdr") {
            dynamicRange = .hdr
        } else {
            dynamicRange = .unknown
        }
        let summary = player.mediaSummary()
        return TrickplayLocalCaptureEligibilityPolicy.decision(
            .init(
                isUltraHighDefinition: TVOSFramePresentationPolicy.isUltraHighDefinition(
                    width: summary.width, height: summary.height),
                dynamicRange: dynamicRange,
                captureBackend: player is AVPlayerEngineController
                    ? .avPlayerVideoOutput
                    : .libmpvInlineDrawable
            )
        )
    }

    private func invalidateLocalTrickplayCapture() {
        scrubThumbnails.retireHostedPreview()
        trickplayRuntimeTask?.cancel()
        trickplayRuntimeTask = nil
        trickplayRuntimeGate.cancel()
        localTrickplayCaptureGeneration &+= 1
        localTrickplayCaptureInFlight = false
    }

    private func ownsLocalTrickplayCapture(_ generation: UInt64) -> Bool {
        localTrickplayCaptureInFlight
            && localTrickplayCaptureGeneration == generation
    }

    /// The one place a trickplay frame is grabbed (from either capture driver). Guards the in-flight flag,
    /// stamps the cadence, and logs each stage so a silent pool can be traced from a terminal run: which gate
    /// refused, whether captureFrameJPEGData returned nil (no output attached / protected frame), and whether
    /// the frame was recorded. Engine-agnostic: uses whatever `coordinator.player` is mounted.
    private func captureTrickplayFrame(at time: Double) {
        let owner = coordinator.player?.activeLoadToken
        guard assetSanityAttempt.isAccepted(owner: owner),
              automaticHistoryDuration(owner: owner) != nil else { return }
        guard !localTrickplayCaptureInFlight else { return }
        guard let player = coordinator.player else { VXProbe.log("tp", "no player mounted at \(Int(time))s"); return }
        guard let captureSource = TrickplayCaptureSource(player: player, loadToken: player.activeLoadToken) else { return }
        lastLocalTrickplayCapture = time
        localTrickplayCaptureGeneration &+= 1
        let captureGeneration = localTrickplayCaptureGeneration
        localTrickplayCaptureInFlight = true
        let engine = player.diagnosticLane
        // In-flight watchdog: the libmpv capture is serviced on mpv's VO thread inside nextDrawable(), which
        // only ticks while the layer is actively rendering. If the VO thread is momentarily idle the handler
        // may never fire, and without this the in-flight flag would wedge true forever (every later capture
        // silently skipped). Release it after 3s so the next tick can retry. Idempotent with the real handler.
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled,
                  self.ownsLocalTrickplayCapture(captureGeneration) else { return }
            self.localTrickplayCaptureInFlight = false
            VXProbe.log("tp", "\(engine) capture at \(Int(time))s timed out - releasing guard")
        }
        player.captureFrameJPEGData(maxWidth: 480) { data in
            // MAIN-ACTOR HOP (the owner-device zero-contribution fix): the libmpv engine calls this completion
            // on its background capture queue (MPVMetalViewController.captureQueue / a Metal completion thread),
            // NOT the main thread - only the AVPlayer engine hops to main itself. On the owner's primary engine
            // (Mac 4K/HDR/DV + iOS libmpv) this closure therefore ran OFF the main actor, so the @MainActor
            // `localTrickplayCaptureInFlight` reset and `recordCapturedFrameData` (which appends to sessionFrames
            // and fires the community upload) executed on a background thread against main-actor state -> the
            // in-flight guard could wedge and the community frames never reliably accumulated, so the pool got
            // ZERO rows from libmpv plays even though the LOCAL disk cache (its own ioQueue) still worked. Hop to
            // the main actor here so BOTH engines feed record+upload identically. `data` (Data) is Sendable.
            //
            // Engine callbacks can arrive on either queue. Explicitly schedule JPEG decode and black-frame
            // inspection on a utility queue, then publish only for the capture generation that owns the result.
            guard let data else {
                Task { @MainActor in
                    watchdog.cancel()
                    guard self.ownsLocalTrickplayCapture(captureGeneration) else { return }
                    self.localTrickplayCaptureInFlight = false
                    guard let currentSource = TrickplayCaptureSource(
                        player: self.coordinator.player, loadToken: self.coordinator.player?.activeLoadToken
                    ), currentSource == captureSource,
                       self.assetSanityAttempt.isAccepted(owner: captureSource.loadToken),
                       self.automaticHistoryDuration(owner: captureSource.loadToken) != nil else { return }
                    if self.localTrickplayCaptureBreaker.recordCapture(hadData: false) {
                        VXProbe.log("tp", "local capture breaker OPEN after 3 consecutive nil frames; preserving remote/community previews")
                    }
                    VXProbe.log("tp", "\(engine) captureFrameJPEGData returned NIL at \(Int(time))s (no video output / protected / not-ready)")
                }
                return
            }
            VXProbe.log("tp", "\(engine) captured \(data.count) bytes at \(Int(time))s")
            DispatchQueue.global(qos: .utility).async {
                let decoded = ScrubThumbnailsStore.decodeCapturedFrame(data, at: time)
                Task { @MainActor in
                    watchdog.cancel()
                    guard self.ownsLocalTrickplayCapture(captureGeneration) else { return }
                    self.localTrickplayCaptureInFlight = false
                    guard let currentSource = TrickplayCaptureSource(
                        player: self.coordinator.player, loadToken: self.coordinator.player?.activeLoadToken
                    ), currentSource == captureSource,
                       self.assetSanityAttempt.isAccepted(owner: captureSource.loadToken),
                       self.automaticHistoryDuration(owner: captureSource.loadToken) != nil else { return }
                    _ = self.localTrickplayCaptureBreaker.recordCapture(hadData: true)
                    guard let decoded else { return }   // decode failed / near-black: already logged off-actor
                    self.scrubThumbnails.recordDecodedFrame(decoded, data: data, at: time,
                                                            captureSource: captureSource)
                }
            }
        }
    }

    /// Wall-clock capture driver: a repeating ~10s timer, gated on active playback, that captures a frame off
    /// the LIVE player position regardless of how often (or whether) the engine emits timePos. This is the
    /// player-agnostic guarantee the trickplay mandate needs: on a 4K/HDR/DV debrid stream where mpv coalesces
    /// or never emits a steady timePos, the timer still fires. Cheap: one capture per interval, same in-flight
    /// guard + cadence stamp as the timePos path, so the two never double-capture the same second.
    private func startTrickplayCaptureTimer() {
        trickplayCaptureTimer?.cancel()
        trickplayCaptureTimer = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.trickplayCaptureIntervalSecs))
                guard !Task.isCancelled else { return }
                guard hasStartedPlaying else { continue }
                guard let player = coordinator.player else { continue }
                let now = player.editionPositionSeconds
                let t = now > 0 ? now : currentTime
                maybeCaptureLocalTrickplay(at: t)
            }
        }
    }

    // MARK: - Volume (D5)

    /// Apply the persisted volume level + mute state to the live engine. Called once per load at playback
    /// start; the launch mount begins at the engine's default (100%), so this restores the user's chosen level
    /// (and re-applies after a source switch / engine demotion, which re-mount the engine). Idempotent per load.
    private func applyPersistedVolume() {
        guard !appliedVolume else { return }
        appliedVolume = true
        coordinator.player?.setVolume(playerVolume)
        coordinator.player?.setMuted(playerMuted)
    }

    /// Set the live volume from the slider (0...100), persist it, and un-mute if the user drags above 0 (moving
    /// the slider is an intent to hear audio). Dragging to 0 leaves `playerMuted` as-is (0 volume already silent).
    private func setPlayerVolume(_ v: Double) {
        let clamped = max(0, min(100, v))
        playerVolume = clamped
        coordinator.player?.setVolume(clamped)
        if clamped > 0, playerMuted { playerMuted = false; coordinator.player?.setMuted(false) }
    }

    /// Toggle mute on the live engine + persist. Unmuting to a 0 level bumps the volume to a sensible default so
    /// the user actually hears something (a common expectation when tapping the speaker).
    private func togglePlayerMute() {
        Haptics.tap()
        let next = !playerMuted
        playerMuted = next
        coordinator.player?.setMuted(next)
        if !next, playerVolume <= 0 { playerVolume = 100; coordinator.player?.setVolume(100) }
        scheduleHide()
    }

    /// The speaker glyph reflecting the current level / mute state, for the volume button.
    private var volumeGlyph: String {
        if playerMuted || playerVolume <= 0 { return "speaker.slash.fill" }
        if playerVolume < 34 { return "speaker.fill" }
        if playerVolume < 67 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }

    /// #24 frame grab: capture the current frame at full quality (reusing the trickplay capture path at a
    /// higher maxWidth), write it to a temp JPEG, and present the share sheet so the still can be saved or
    /// sent anywhere. iOS / Mac only - tvOS has no share sheet.
    private func grabFrame() {
        guard let player = coordinator.player, let originalLoad = player.activeLoadToken else { return }
        let originalEngine = ObjectIdentifier(player)
        let originalSource = sourceSwitchGeneration
        let raw = recordMeta?.name ?? "VortX"
        let base = raw.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined()
        let name = "VortX-\(base.isEmpty ? "frame" : base)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).jpg"
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        player.captureFrameJPEGData(maxWidth: 2560) { data in
            guard let data else { return }
            // Both engines deliver their legacy completion on the UI owner. File I/O
            // belongs on utility, and a delayed capture must not present on another load.
            DispatchQueue.global(qos: .utility).async {
                guard (try? data.write(to: target, options: .atomic)) != nil else { return }
                DispatchQueue.main.async {
                    guard !playbackExited, sourceSwitchGeneration == originalSource,
                          let current = coordinator.player,
                          ObjectIdentifier(current) == originalEngine,
                          current.activeLoadToken == originalLoad else {
                        // Only this capture's unique, generated temporary file is retired.
                        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: target) }
                        return
                    }
                    self.grabbedFrame = GrabbedFrame(url: target)
                }
            }
        }
    }

    /// A captured still awaiting the share sheet; Identifiable so it drives `.sheet(item:)`.
    private struct GrabbedFrame: Identifiable {
        let id = UUID()
        let url: URL
    }

    @ViewBuilder
    private func trickplayPopup(time: Double) -> some View {
        VStack(spacing: 4) {
            if let image = scrubThumbnails.image {
                #if canImport(AppKit)
                let img = Image(nsImage: image)
                #else
                let img = Image(uiImage: image)
                #endif
                img.resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 320, height: 180)
                    .background(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(.white.opacity(0.2), lineWidth: 1))
            }
            Text(timeString(time))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .vortxGlassInk().vortxGlassToast(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .shadow(color: .black.opacity(0.5), radius: 8, y: 4)
    }

    private func trickplayBubbleOffset(sliderWidth: CGFloat) -> CGFloat {
        // When no thumbnail, the pill is narrow (~70 pt); use that for centering/clamping.
        let popupWidth: CGFloat = scrubThumbnails.image != nil ? 320 : 70
        guard sliderWidth > 0 else { return 0 }
        let ratio: CGFloat
        if let r = hoverPreviewRatio { ratio = r }
        else if duration > 0 { ratio = CGFloat(scrubTarget / duration) }
        else { return 0 }
        return min(max(0, ratio * sliderWidth - popupWidth / 2), max(0, sliderWidth - popupWidth))
    }

    // MARK: - Continue Watching

    /// of TVPlayerView's record-on-start. Records the bare `curURL`/`curHeaders` the active source was
    /// launched with (a proxied loopback URL is rebuilt from these on resume), not the internal
    /// `initialPlayback` rewrite. No-op for ad-hoc plays with no `recordMeta` (e.g. paste-a-link).
    private func recordLastStream(loadToken: PlayerLoadToken) {
        guard !effectivelyLive, !playbackExited,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
        // Unified-identity guard (binge-desync fix): this records the (videoId, url) pair Continue Watching
        // will replay VERBATIM, so it must only ever run on a COMMITTED identity - the first-frame hook
        // commits any in-flight advance before calling here, making curMeta and curURL the same episode by
        // construction. Refuse a mid-advance call outright so no future code path can store a mixed
        // (old-episode-url under new-episode-id) or lagging entry.
        guard pendingAdvance == nil else { return }
        guard let m = curMeta else { return }
        let ref = curDebridRef
        // A raw episode torrent has no native-debrid ref. Preserve the exact Stremio selector that made its
        // loopback URL safe so a later Continue-Watching resume does not degrade into ambiguous hash-only /0.
        let rawTorrent = curIsTorrent ? currentStream : nil
        LastStreamStore.recordPresented(libraryId: m.libraryId, entry: .init(
            videoId: m.videoId, url: (curURL ?? url).absoluteString, title: curTitle,
            season: m.season, episode: m.episode, name: m.name,
            poster: m.poster, type: m.type, qualityText: curHint ?? recordQualityText,
            bingeGroup: curBingeState ?? recordBingeGroup,
            torrent: curIsTorrent, savedAt: Date(), headers: curHeaders,
            debridService: ref?.service.rawValue,
            debridOrigin: InstalledDebridAccess.shared.playbackSlot(for: ref?.installedServiceID),
            infoHash: curIsTorrent ? rawTorrent?.infoHash : ref?.infoHash,
            debridFileId: ref?.fileId, debridTorrentId: ref?.torrentId,
            fileIdx: curIsTorrent ? rawTorrent?.fileIdx : ref?.fileIdx,
            linkSavedAt: ref != nil ? Date() : nil),
            profileID: ProfileStore.shared.activeID, source: currentStream)
        if let played = currentStream, played.isUsenet {
            if UsenetReleaseMemory.shared.releaseOutcomes {
                if let player = coordinator.player as? AVPlayerEngineController, player.activeLoadToken == loadToken,
                   player.playbackStartEvidence.renderedVideoFrame {
                    UsenetReleaseMemory.shared.recordFirstFrame(playbackURL: (curURL ?? url).absoluteString,
                                                               nzbURLs: played.usenetURLs, fileIdx: played.fileIdx)
                }
            } else {
                UsenetReleaseMemory.shared.recordPlayed(nzbURLs: played.usenetURLs, postHash: nil)
            }
        }
    }

    // MARK: - Load failure / auto-recovery

    /// The play URL/headers, routed through the embedded server's proxy when the stream declares
    /// request headers (the official-Stremio path that makes picky CDNs like ok.ru play). The server
    /// applies the headers + rewrites the HLS playlist, so mpv fetches plain loopback and needs no
    /// headers of its own; everything else loads directly with mpv-applied headers.
    private var initialPlayback: (url: URL, headers: [String: String]?) {
        playback(for: url, headers: headers)
    }

    /// Seed a replacement controller with the active raw transport, not the original episode's URL.
    private var engineSurfacePlayback: (url: URL, headers: [String: String]?) {
        if engineSurfaceUsesActiveTuple {
            return (engineSurfaceURLOverride ?? url, engineSurfaceHeadersOverride)
        }
        return (url, headers)
    }

    /// A post-AV fallback must construct MPV with the source that is current at the handoff boundary.
    /// Loading the immutable launch tuple first can first-frame a previous source before a deferred correction.
    private var mpvSurfacePlayback: (url: URL, headers: [String: String]?, audioSidecar: URL?, live: Bool, isDolbyVision: Bool) {
        #if os(iOS) || os(macOS)
        let useActiveTuple = avEngineFailed || engineSurfaceUsesActiveTuple
        #else
        let useActiveTuple = false
        #endif
        let activeURL = useActiveTuple ? (curURL ?? url) : url
        let activeHeaders = useActiveTuple ? curHeaders : headers
        let input = playback(for: activeURL, headers: activeHeaders)
        return (
            input.url,
            input.headers,
            activeURL == url ? audioSidecarURL : nil,
            useActiveTuple ? isLive : initialIsLive,
            StreamRanking.isDolbyVision(useActiveTuple ? (curHint ?? recordQualityText ?? "") : (recordQualityText ?? ""))
        )
    }

    private func playback(for u: URL, headers h: [String: String]?) -> (url: URL, headers: [String: String]?) {
        if let h, !h.isEmpty, let proxied = StremioServer.proxiedURL(for: u, headers: h) {
            return (proxied, nil)
        }
        return (u, h)
    }

    /// Hand the active stream to mpv with the right proxy routing + live tuning. Used by every reload
    /// [src-probe] Diagnostic-only, side-effect-free. Emits a single `[src-probe]` NSLog line with the
    /// current attempt/hop counters + elapsed-since-load-start, so a single play (and a CW resume) produce a
    /// readable source-lifecycle timeline on Terminal stdout. Pure logging: never mutates state, never
    /// changes control flow. Remove once the error-flash / 5-source-fail root cause is understood.
    private func srcProbe(_ event: String) {
        let elapsed = Date().timeIntervalSince(srcProbeLoadStart)
        NSLog("[src-probe] %@ | loadFailed=%@ started=%@ reconnecting=%@ buffering=%@ hops=%d/%d retry=%d/%d explicit=%@ torrent=%@ av=%@ elapsed=%.2fs errMsg=%@",
              event,
              loadFailed ? "Y" : "N",
              hasStartedPlaying ? "Y" : "N",
              reconnecting ? "Y" : "N",
              buffering ? "Y" : "N",
              sourceHops, maxSourceHops,
              autoRetryCount, maxAutoRetries,
              currentPickWasExplicit ? "Y" : "N",
              curIsTorrent ? "Y" : "N",
              isAVPlayerActive ? "Y" : "N",
              elapsed,
              loadErrorMsg.isEmpty ? "-" : loadErrorMsg)
    }

    /// (retry, stall recovery, source switch), mirroring tvOS `loadIntoPlayer`.
    @discardableResult
    private func loadIntoPlayer(_ u: URL, headers h: [String: String]?, live: Bool,
                                reusing loadToken: PlayerLoadToken? = nil,
                                contentHint: String? = nil,
                                resumeOrigin: Double? = nil,
                                preservingAbandonedResume: Bool = false,
                                preservingViewerPause: Bool = false,
                                recoveryOwner: PlayerLoadToken? = nil,
                                audioRecoveryOwner: PlayerLoadToken? = nil,
                                preparedRemux: VortXPreparedRemuxAttachment? = nil,
                                expectedPreparedRemuxOwner: VortXPreparedRemuxOwnerIdentity? = nil,
                                finalTransport: URL? = nil,
                                nativeSource: UsenetNodeClient.PlaybackSource = .mounted) -> PlayerLoadToken? {
        guard nativeSource.admits(u, mounted: activeNativeLease) else { return nil }
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        googleCast.retire() // revoke the old Cast/relay before replacing any physical local load
        #endif
        // Every accepted source/rebind path funnels through this load command. Retire position telemetry from
        // the outgoing decoder while preserving per-media cancel/completion memory in the policy state.
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        currentSkip = nil
        // ENGINE-AWARE playback tuple. The AVFoundation engine must receive the RAW stream url + headers:
        // it attaches the headers itself (AVURLAssetHTTPHeaderFieldsKey) and the DV remux server takes them
        // directly, while the StremioServer proxy rewrite (playback(for:)) turns the host into 127.0.0.1,
        // which makes shouldDVRemux's loopback veto reject the DV remux lane and dead-ends a DV MKV on raw
        // AVPlayer (no Matroska demuxer -> .failed -> demote to libmpv HDR10). Only libmpv keeps the proxy
        // (server-side header injection for picky CDNs + HLS playlist rewriting). Keyed off the MOUNTED
        // controller because that is exactly who receives this loadFile; when no controller is mounted the
        // call is a no-op either way.
        // Keep the yt-direct audio sidecar ONLY when reloading the launch URL itself (a trailer retry);
        // any other target (episode/source switch) is a normal content stream and must load sidecar-free.
        let sidecar = (u == url) ? audioSidecarURL : nil
        let bufferedInput = nextVideo.openingInput(matching: finalTransport)
        let p: (url: URL, headers: [String: String]?)
        var opensFinalTransport = false
        if coordinator.player is AVPlayerEngineController {
            p = (u, h)
        } else if let local = bufferedInput?.takeForAether(active: isAetherEngineActive, source: u,
                                                          headers: h, live: live, audioSidecar: sidecar) {
            p = (local, nil)
        } else if let finalTransport, h?.isEmpty ?? true,
                  let mpv = coordinator.player as? MPVMetalViewController {
            // The prepared next episode's final media URL (PreparedTransportPolicy): libmpv opens it directly
            // instead of replaying the add-on resolve and redirect on the open and every header-read seek.
            // The controller learns the add-on link behind it for its own reopen; curURL stays the add-on link.
            mpv.configureFinalTransport(addonURL: u)
            p = (finalTransport, nil)
            opensFinalTransport = true
        } else {
            p = playback(for: u, headers: h)
        }
        // Tell the libmpv lane whether this stream is Dolby Vision (same flag the engine router uses) so a DV
        // file that lands on libmpv drives the display into DV mode instead of HDR10 (tvOS effect; harmless on
        // iOS/macOS, which have no display-mode switch).
        coordinator.player?.contentIsDolbyVision = StreamRanking.isDolbyVision(
            contentHint ?? curHint ?? recordQualityText ?? ""
        )
        // Real DV-profile evidence only ever survives from demoteAVPlayerToMPV's Coordinator handoff into a
        // FRESH mpv controller at makeController time, never through this function. Every load THIS
        // function issues targets an already-configured engine instance directly, so any evidence already
        // sitting on it belongs to a DIFFERENT prior source (or, in the demote-reissue race where curURL
        // changed underneath it, the WRONG url) and must not leak forward into this load.
        if let mpv = coordinator.player as? MPVMetalViewController {
            mpv.dolbyVisionFallbackInfo = .unknown
        }
        guard let player = coordinator.player else { return nil }
        if let owner = player.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        let retiringOwner = recoveryOwner ?? player.activeLoadToken
        clearCachedAudioOutputTruth()
        let requestedResumeOrigin = live ? 0 : (
            resumeOrigin ?? avSurfaceResumeOrigin ?? (hasStartedPlaying ? currentTime : episodeResumeOrigin)
        )
        // A load the player does not issue leaves the playing file in place, so its surface origin stays too.
        let priorSurfaceResumeOrigin = avSurfaceResumeOrigin
        avSurfaceResumeOrigin = requestedResumeOrigin
        player.configureResumeOrigin(seconds: requestedResumeOrigin)
        // Configure on the exact mounted AVPlayer controller immediately before its existing load command.
        // Re-check the live external-engine setting here because it may have changed since halfway preload;
        // a rejection abandons the local transport exactly once and the unmodified load below cold-loads once.
        if let preparedRemux {
            let mountIsOnDevice: Bool
            if case .onDevice = VortXExternalEngine.shared.mountPlan {
                mountIsOnDevice = true
            } else {
                mountIsOnDevice = false
            }
            let admission = expectedPreparedRemuxOwner.map {
                VortXPreparedRemuxCallerPolicy.admission(
                    actualOwner: preparedRemux.ownerIdentity,
                    expectedOwner: $0,
                    avPlayerActive: player is AVPlayerEngineController,
                    mountIsOnDevice: mountIsOnDevice
                )
            } ?? .abandonAndColdLoad
            if admission == .configure,
               let avPlayer = player as? AVPlayerEngineController,
               let expectedPreparedRemuxOwner {
                _ = avPlayer.configurePreparedRemuxForNextLoad(
                    preparedRemux.handle,
                    ownerIdentity: expectedPreparedRemuxOwner
                )
            } else {
                preparedRemux.abandon(reason: "iOS admission owner or engine mismatch")
            }
        }
        coordinator.prepareNativeLoad(u, lease: nativeSource.lease(mounted: activeNativeLease), on: player)
        #if VORTX_AETHER_ENGINE
        (player as? AetherEngineController)?.prepareAudioDelayRecovery(from: audioRecoveryOwner)
        #endif
        let capturedRecoveryPause = (player as? MPVMetalViewController)?.requestedPauseIntent
            ?? playbackDeadlineClock.isPaused
        (player as? AVPlayerEngineController)?.nextVideoRemuxInput = bufferedInput
        let candidateToken = player.loadFile(
            p.url, headers: p.headers, live: live, audioSidecar: sidecar,
            reusing: loadToken
        )
        let issuedToken = candidateToken == player.activeLoadToken ? candidateToken : nil
        if issuedToken != nil { RecentPlayback.shared.record(.load, screen: playbackGateToken) }
        if issuedToken == nil { avSurfaceResumeOrigin = priorSurfaceResumeOrigin }
        if let issuedToken {
            invalidateSkipLookup(retiringSource: true)
            opensFinalTransport = opensFinalTransport || bufferedInput?.adopted == true
            nextVideo.didLoad(opensFinalTransport ? finalTransport : nil)
            // Only the load that opened a final URL may fall back to the add-on link, once.
            if opensFinalTransport {
                finalTransportFallback.arm(owner: issuedToken)
            } else {
                finalTransportFallback.clear()
            }
        }
        if let issuedToken {
            let coverMetadata = pendingAdvance?.meta ?? curMeta
            firstFrameCover.bind(owner: issuedToken,
                mountGeneration: (player as? AVPlayerEngineController)?.currentItemGeneration ?? 0,
                media: .init(libraryID: coverMetadata?.libraryId, videoID: coverMetadata?.videoId))
            // Same-source recovery retains the latest viewer pause across the new file's startup.
            recoveryPauseIntent = capturedRecoveryPause
            recoveryPauseTarget = requestedResumeOrigin
            recoveryPauseOwner = (preservingAbandonedResume || preservingViewerPause) && recoveryPauseIntent
                ? issuedToken : nil
            if recoveryPauseOwner != nil { player.pause() }
            abandonedResumeRecovery = DeferredResumeSeekReconciliationPolicy.afterAdmission(
                current: abandonedResumeRecovery, retiringOwner: retiringOwner, acceptedOwner: issuedToken,
                preservingSourceChain: preservingAbandonedResume, recoveryOriginSeconds: requestedResumeOrigin
            )
            pendingResumeSurfaceTransfer = nil
            retiredResumePersistenceFloor = DeferredResumeSeekReconciliationPolicy.retirementAfterMediaAdmission(
                current: retiredResumePersistenceFloor, admittedMedia: resumeMediaIdentity(pendingAdvance?.meta ?? curMeta)
            )
            terminalRetiredAssetSanityOwner = nil
            resetRawPosition(owner: issuedToken)
            foregroundMountRevalidation.clear()
            sourceSwitchGeneration &+= 1
            beginAssetSanityAttemptIfNeeded(
                loadToken: issuedToken,
                requestedResumeOrigin: requestedResumeOrigin
            )
        }
        if let issuedToken, pendingAdvance != nil {
            pendingAdvance?.loadToken = issuedToken
            pendingAdvance?.issued = true
            pendingAdvance?.terminal = false
            pendingAdvance?.deferredDuration = nil
            pendingAdvance?.deferredTrackList = false
            pendingAdvance?.deferredSeekable = nil
            supersededAdvance = nil
            admitEpisodeResolutionIfCurrent(loadToken: issuedToken)
            BingeHandoff.recorder.bind(owner: issuedToken, transport: opensFinalTransport ? .final : .addon)
        } else if let issuedToken {
            committedLoadToken = issuedToken
        }
        return issuedToken
    }

    private func resumeMediaIdentity(_ metadata: PlaybackMeta?) -> DeferredResumeSeekReconciliationPolicy.MediaIdentity? {
        guard let metadata else { return nil }
        return .init(libraryID: metadata.libraryId, videoID: metadata.videoId)
    }

    private func resumeMediaIdentity(for owner: PlayerLoadToken?) -> DeferredResumeSeekReconciliationPolicy.MediaIdentity? {
        guard let owner else { return nil }
        if let pending = pendingAdvance, pending.issued, pending.loadToken == owner {
            return resumeMediaIdentity(pending.meta)
        }
        guard committedLoadToken == owner || assetSanityAttempt.owner == owner else { return nil }
        return resumeMediaIdentity(curMeta)
    }

    private func resumeSurfaceContext(engine: DeferredResumeSeekReconciliationPolicy.Engine)
        -> DeferredResumeSeekReconciliationPolicy.SurfaceContext {
        let metadata = pendingAdvance?.meta ?? curMeta
        return .init(episodeGeneration: episodeSwitchGeneration, sourceGeneration: sourceSwitchGeneration,
                     resumeGeneration: resumeRetryGeneration, libraryID: metadata?.libraryId,
                     videoID: metadata?.videoId, sourceURL: curURL ?? url, headers: curHeaders,
                     isLive: isLive, engine: engine)
    }

    private func updateWatchedDwell(with event: PlayerTimePositionEvent) {
        guard !markedWatched, let m = curMeta, !skipTimingPending,
              !skipTimeline.holdsAdvance(at: event.seconds),
              event.loadToken == coordinator.player?.activeLoadToken,
              committedLoadToken == event.loadToken,
              pendingAdvance == nil, supersededAdvance == nil,
              let historyDuration = automaticHistoryDuration(owner: event.loadToken) else {
            watchedDwell.reset()
            return
        }
        let watched = watchedDwell.observe(
            context: .init(owner: event.loadToken, libraryID: m.libraryId, videoID: m.videoId,
                           episodeGeneration: episodeSwitchGeneration,
                           sourceGeneration: sourceSwitchGeneration,
                           seekGeneration: event.mpvSeekSettlement?.generation),
            time: ProcessInfo.processInfo.systemUptime, position: event.seconds,
            duration: historyDuration, rate: speed,
            eligible: assetSanityAttempt.isAccepted(owner: event.loadToken)
                && hasStartedPlaying && event.positionSettled
                && !effectivelyLive && !scrubbing && !isPaused && !buffering
        )
        if watched {
            markedWatched = true
            core.markPlaybackWatched(m, target: playbackMutationTarget, sessionToken: playbackSessionID,
                                     allowEngineWrite: engineWritesOpen)
        }
    }

    private func resetRawPosition(owner: PlayerLoadToken) {
        watchedDwell.reset()
        lastRawTimePos = -1
        lastRawTimePosOwner = owner
        lastRawTimePosMountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
    }

    private func confirmedRawPosition(owner: PlayerLoadToken?) -> Double {
        DeferredResumeSeekReconciliationPolicy.confirmedPosition(
            seconds: lastRawTimePos, positionOwner: lastRawTimePosOwner, currentOwner: owner,
            positionMountGeneration: lastRawTimePosMountGeneration,
            currentMountGeneration: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
        )
    }

    private func adoptResumeSurfaceIfCurrent(loadToken: PlayerLoadToken) {
        guard loadToken == coordinator.player?.activeLoadToken else { return }
        let engine: DeferredResumeSeekReconciliationPolicy.Engine = isAVPlayerActive ? .avPlayer : .libmpv
        if let carried = DeferredResumeSeekReconciliationPolicy.consumeSurfaceTransfer(
            pending: &pendingResumeSurfaceTransfer, observedOwner: loadToken,
            activeOwner: coordinator.player?.activeLoadToken, context: resumeSurfaceContext(engine: engine)
        ) {
            abandonedResumeRecovery = carried
        }
        let mountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
        if lastRawTimePosOwner != loadToken || lastRawTimePosMountGeneration != mountGeneration {
            resetRawPosition(owner: loadToken)
        }
    }

    private func prepareResumeSurfaceTransfer(engine: DeferredResumeSeekReconciliationPolicy.Engine, origin: Double) {
        pendingResumeSurfaceTransfer = DeferredResumeSeekReconciliationPolicy.surfaceTransfer(
            current: abandonedResumeRecovery, retiringOwner: coordinator.player?.activeLoadToken,
            context: resumeSurfaceContext(engine: engine), recoveryOriginSeconds: origin
        )
    }

    private func enginePauseForSurface(engine: DeferredResumeSeekReconciliationPolicy.Engine) -> Bool {
        engineSurfaceTransfer?.startsPaused(
            requestedPause: playbackDeadlineClock.isPaused,
            currentContext: resumeSurfaceContext(engine: engine), playbackExited: playbackExited
        ) ?? false
    }

    /// Capture the resume origin owned by the exact active load before replacing it. An unframed source hop or
    /// episode advance can differ from the immutable launch resume, while a started load resumes from its live
    /// clock. The persistence floor remains authoritative when a forward-only engine has not reached it yet.
    private func retryResumeTarget(confirmedPositionOverride: Double? = nil) -> Double {
        let ownedPreviewPosition = skipDBPreviewing && pendingAdvance == nil &&
            skipDBPreviewOwner != nil &&
            skipDBPreviewOwner == coordinator.player?.activeLoadToken
            ? skipDBPreviewReturnPosition : nil
        if let confirmedPositionOverride, confirmedPositionOverride.isFinite, confirmedPositionOverride >= 0 {
            return confirmedPositionOverride   // proven premature EOF evidence, not the saved floor
        }
        if let failedResumeSeekRetry, failedResumeSeekRetry.owner == coordinator.player?.activeLoadToken {
            return failedResumeSeekRetry.target   // exact terminal resume intent, not an older saved floor
        }
        let activeLoadToken = coordinator.player?.activeLoadToken ?? terminalRetiredAssetSanityOwner
        let activeRequestedResume = RetryResumeTargetPolicy.ownedRequestedResume(
            activeOwner: activeLoadToken,
            attemptOwner: assetSanityAttempt.owner,
            terminalRetiredOwner: terminalRetiredAssetSanityOwner,
            requestedResumeSeconds: assetSanityRequestedResume
        )
        let target = RetryResumeTargetPolicy.target(
            isLive: isLive,
            hasStartedPlaying: hasStartedPlaying,
            currentTimeSeconds: ownedPreviewPosition ?? currentTime,
            // A MID-PLAY failure hands the ladder a load that had already reached the viewer's position, so the
            // position - not this load's origin - is what its retry must resume at (see midPlayFailureResume).
            // nil in every other case, which is every case that existed before, so the policy is unchanged there.
            activeRequestedResumeSeconds: midPlayFailureResume ?? activeRequestedResume,
            fallbackResumeSeconds: midPlayFailureResume ?? episodeResumeOrigin,
            persistenceFloorSeconds: DeferredResumeSeekReconciliationPolicy.recoveryEligibleFloor(
                currentFloor: suppressedResumeFloor, retirement: retiredResumePersistenceFloor,
                currentMedia: resumeMediaIdentity(for: activeLoadToken)
            )
        )
        return DeferredResumeSeekReconciliationPolicy.recoveryOrigin(
            presentationSeconds: target,
            confirmedPositionSeconds: confirmedRawPosition(owner: activeLoadToken),
            abandonment: abandonedResumeRecovery?.decision,
            abandonmentOwnerIsCurrent: abandonedResumeRecovery?.owner == activeLoadToken
        )
    }

    /// Every accepted same-source reload re-arms the generation-owned deferred seek. `resumeOrigin` alone is
    /// used as the native remux origin; libmpv also records an explicit zero for its fresh-start check.
    @discardableResult
    private func loadRetryIntoPlayer(
        _ u: URL,
        headers: [String: String]?,
        live: Bool,
        resumeTarget: Double,
        recoveryOwner: PlayerLoadToken? = nil,
        audioRecoveryOwner: PlayerLoadToken? = nil
    ) -> PlayerLoadToken? {
        guard let issuedToken = loadIntoPlayer(
            u, headers: headers, live: live, resumeOrigin: resumeTarget,
            preservingAbandonedResume: true, recoveryOwner: recoveryOwner, audioRecoveryOwner: audioRecoveryOwner
        ) else { return nil }
        if coordinator.player is MPVMetalViewController {
            // The old file may have reported a duration but no frame, or neither. Once a
            // replacement is accepted, only its ticket may seek. A refused retry above
            // leaves the original request and any viewer adjustment intact.
            pendingLibmpvResumeSeek = nil
            appliedInitialResume = true
            deferredResumeAttempt.invalidate()
            cancelPostFrameResumeSeekWatchdog()
            if !live, resumeTarget.isFinite, resumeTarget > 0 {
                nudgeResume(to: resumeTarget, allowShortResume: resumeTarget <= 5, retryOwner: issuedToken)
            }
        } else if !live && resumeTarget > 5 {
            nudgeResume(to: resumeTarget)
        }
        return issuedToken
    }

    /// A pre-playback failure (an endFileError before the first frame). For a torrent, the engine simply
    /// isn't warm yet so a quick retry won't help - warm it up (poll peers/bytes) then reload. Otherwise
    /// auto-retry a couple of times, then hop to another source, then show the manual error overlay.
    /// Now at full parity with tvOS `handleLoadFailure`, including the embedded-server torrent warm-up.
    /// Refresh the signed URL for exactly the mounted native-debrid source. One refresh is admitted per mount;
    /// an engine switch that arrives while it is pending joins the transaction so no replacement surface ever
    /// starts from the URL that just failed.
    @discardableResult
    private func recoverCurrentNativeDebridLink(
        reason: String,
        requestedEngine: Bool? = nil
    ) -> Bool {
        if nativeDebridFreshLinkRecovery.freshLinkInFlight {
            if let requestedEngine { _ = nativeDebridFreshLinkRecovery.joinEngineSwitch(requestedEngine) }
            return true
        }
        // A pending direct episode owns no provider, even when the preceding episode did.
        if pendingAdvance != nil, pendingAdvance?.debridRef == nil { return false }
        let retryRef = pendingAdvance?.debridRef ?? curDebridRef
        let retryMeta = pendingAdvance?.meta ?? curMeta
        let retrySource = currentStream
        guard !nativeDebridFreshLinkRecovery.freshLinkUsed,
              let ref = retryRef else { return false }
        let isUsenetRecovery = ref.usenetRoute != nil && retrySource?.isUsenet == true
        guard !ref.infoHash.isEmpty || isUsenetRecovery else { return false }
        // Only a route receipt for this exact mounted NZB may authorize same-source Usenet failover.
        // A bare loopback URL or an unrelated old NZB descriptor is not recovery provenance.
        if isUsenetRecovery, ref.url != curURL { return false }
        let episodeHint: DebridEpisode? = retryMeta.flatMap { meta -> DebridEpisode? in
            guard let season = meta.season, season >= 0,
                  let episode = meta.episode, episode > 0 else { return nil }
            return DebridEpisode(season: season, episode: episode)
        }
        let retryRequiresSemanticSelection = isEpisodePlaybackContext
        let retryOwner = UsenetLocalResolver.captureNativeOwner()
        let retryRevision = DebridKeys.shared.revision
        let hasExactProviderIDs = ref.service == .torBox && ref.torrentId != nil && ref.fileId != nil
        // Raw fileIdx is not a provider-array selector. Missing semantic identity may try only TorBox's exact
        // provider-ID path; the resolver closes before any re-add if that fast path fails.
        if retryRequiresSemanticSelection, episodeHint == nil, !hasExactProviderIDs { return false }
        resumeRetryGeneration &+= 1
        let generation = resumeRetryGeneration
        let targetVideoID = retryMeta?.videoId
        let retryURL = curURL
        guard let retryLoadToken = coordinator.player?.activeLoadToken else { return false }
        let retryResume = retryResumeTarget()
        let audioChoice = captureSelectedAudioChoice()
        let subtitleChoice = userPickedSubtitle ? captureSubtitleChoice() : nil
        let retryEpisodeGeneration = episodeSwitchGeneration
        let retrySourceGeneration = sourceSwitchGeneration
        guard let recoveryGeneration = nativeDebridFreshLinkRecovery.beginFreshLink(
            requestedEngine: requestedEngine,
            loadToken: retryLoadToken
        ) else { return false }
        resumeSourceReresolved = true
        pendingAudioReapply = audioChoice
        pendingSubtitleReapply = subtitleChoice
        // Fresh load state + in-place retry budget for a clean attempt at the SAME source; keep the resume offset.
        autoRetryCount = 0; bufferGraceUsed = 0; lastBufferedAtWatchdog = -1; bufferedTime = 0
        buffering = true; hasStartedPlaying = false; isSeekable = true; appliedSize = false; loadErrorMsg = ""
        reconnectMsg = isUsenetRecovery ? "Trying another Usenet route…" : "Reloading your source…"
        withAnimation { reconnecting = true }
        autoRetryTask?.cancel()
        autoRetryTask = Task { @MainActor in
            // Every exit, including task cancellation and a stale provider completion, retires only this
            // transaction. A later recovery has a distinct generation and is left untouched.
            defer { _ = nativeDebridFreshLinkRecovery.retireFreshLinkIfOwned(by: recoveryGeneration) }
            let resolvedRef: DebridPlaybackRef?
            if isUsenetRecovery, let retrySource {
                resolvedRef = try? await DebridCoordinator.shared.recoverUsenetPlayback(
                    for: retrySource, previous: ref, episode: episodeHint
                )
            } else {
                resolvedRef = try? await DebridCoordinator.shared.reresolveOwned(
                    service: ref.service, infoHash: ref.infoHash,
                    torrentId: ref.torrentId, fileId: ref.fileId, fileIdx: ref.fileIdx,
                    episode: episodeHint, requiresSemanticSelection: retryRequiresSemanticSelection,
                    inheritedOwner: retryOwner, expectedRevision: retryRevision, installedServiceID: ref.installedServiceID)
            }
            let ownerCurrent = await retryOwner.isCurrent()
            func abandonReplacement() {
                if resolvedRef?.nativeUsenetLease !== ref.nativeUsenetLease {
                    resolvedRef?.nativeUsenetLease?.close()
                }
            }
            let activeMeta = pendingAdvance?.meta ?? curMeta
            let activeRef = pendingAdvance?.debridRef ?? curDebridRef
            guard !Task.isCancelled, !playbackExited,
                  EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
                    capturedGeneration: generation, currentGeneration: resumeRetryGeneration,
                    capturedVideoID: targetVideoID, currentVideoID: activeMeta?.videoId
                  ),
                  retryEpisodeGeneration == episodeSwitchGeneration,
                  retrySourceGeneration == sourceSwitchGeneration,
                  activeRef == ref, curURL == retryURL, currentStream == retrySource,
                  coordinator.player?.activeLoadToken == retryLoadToken else { abandonReplacement(); return }
            guard let completion = nativeDebridFreshLinkRecovery.finishFreshLink(
                ownedBy: recoveryGeneration
            ) else { abandonReplacement(); return }
            let joinedEngine = completion.requestedEngine
            guard ownerCurrent, playbackMutationTarget.stillOwnsCurrentContext(core: core),
                  CredentialScopeRegistry.shared.isCurrent(retryOwner.credential),
                  DebridKeys.shared.revision == retryRevision else {
                abandonReplacement()
                reconnecting = false
                presentTerminalLoadFailure()
                return
            }
            if let freshRef = resolvedRef {
                let fresh = freshRef.url
                srcProbe("native debrid: accepted fresh same-source link reason=\(reason)")
                reconnecting = false
                curURL = fresh
                // A replacement comes from the debrid provider, not the original add-on host. Never send an
                // add-on's origin-scoped credentials to that new provider URL.
                curHeaders = nil
                if pendingAdvance != nil {
                    pendingAdvance?.url = fresh
                    pendingAdvance?.debridRef = freshRef
                } else {
                    curDebridRef = freshRef
                }
                if let target = retryMeta, let source = currentStream {
                    let succeeded = engineAddonBase(for: source).map {
                        core.loadEnginePlayer(for: source, videoId: target.videoId, libraryId: target.libraryId,
                                              base: $0, resolvedURL: fresh)
                    } ?? false
                    enginePlayerVideoId = EpisodePlaybackIdentity.boundVideoID(
                        requestedVideoID: target.videoId, bindingSucceeded: succeeded
                    )
                }
                if let requestedEngine = joinedEngine, requestedEngine != isAVPlayerActive {
                    switchPlayerEngine(toAVPlayer: requestedEngine, preservingNativeDebridRecoveryGeneration: true)
                } else {
                    coordinator.player?.invalidateLoadToken()
                    hasStartedPlaying = false; buffering = true; appliedSize = false; appliedAutoTracks = false
                    pendingLibmpvResumeSeek = nil; loadErrorMsg = ""
                    guard let issuedToken = loadRetryIntoPlayer(
                        fresh, headers: curHeaders, live: isLive, resumeTarget: retryResume,
                        recoveryOwner: retryLoadToken
                    ) else {
                        presentTerminalLoadFailure()
                        return
                    }
                    if pendingAdvance != nil { pendingAdvance?.loadToken = issuedToken }
                    // The viewer may have paused or resumed during resolution.
                    if playbackDeadlineClock.isPaused { coordinator.player?.pause() }
                    else { coordinator.player?.play() }
                    startLoadTimeout()
                }
            } else {
                srcProbe("native debrid: fresh same-source link unavailable reason=\(reason)")
                reconnecting = false
                if currentPickWasExplicit && !currentPlaybackIsResume {
                    if loadErrorMsg.isEmpty { loadErrorMsg = "This source didn't load. Choose another source." }
                    presentTerminalLoadFailure()
                } else if !hopToNextSource(reason: "native debrid source unavailable", resumeOverride: retryResume) {
                    presentTerminalLoadFailure()
                }
            }
        }
        return true
    }

    /// Compatibility entry for Continue Watching. The recovery owner is deliberately not resume-specific.
    private func retryResumeSameSource() -> Bool {
        recoverCurrentNativeDebridLink(reason: "resume")
    }

    /// A known early EOF is a source failure, not permission to mark watched or advance. Live/trailer and
    /// unknown-duration semantics are left intact. Mirrors TVPlayerView's ownership-fenced path.
    private func rejectPrematureEOFIfNeeded(loadToken: PlayerLoadToken,
                                            seekEOF: SeekEOFRecoveryExhaustion? = nil) -> Bool {
        guard loadToken == coordinator.player?.activeLoadToken else { return true }
        switch completionEvidence.consumeEOF(owner: loadToken, isLive: effectivelyLive, isTrailer: isTrailer,
                                             knownDurationFallback: seekEOF?.duration,
                                             protectedUntil: skipTimeline.terminalBoundary(pending: skipTimingPending)) {
        case .allowCompletion:
            return false
        case .ignore:
            return true
        case let .premature(position, duration):
            if let seekEOF,
               handleExhaustedSeekEOFRecovery(seekEOF, loadToken: loadToken,
                                             resumeOverride: position) { return true }
            DiagnosticsLog.log("player", "premature EOF rejected position=\(position) duration=\(duration); retaining episode")
            switch terminalAction(for: loadToken, kind: .error) {
            case .handleCommitted:
                if hasStartedPlaying {
                    handleMidPlayFailure("Source ended before the episode finished", loadToken: loadToken,
                        resumeOverride: position)
                } else {
                    handleLoadFailure("Source ended before playback started")
                }
            case .handlePending:
                if retryBufferedInputIfNeeded(owner: loadToken) { return true }
                pendingAdvance?.terminal = true
                uncommittedIdentityBlocked = true
                loadTimeout?.cancel()
                handleLoadFailure("Source ended before the episode started")
            case .markSupersededTerminal:
                supersededAdvance?.pending.terminal = true
                uncommittedIdentityBlocked = true
            case .ignoreOutgoingError, .ignoreStale, .persistOutgoingCompletionOnly:
                break
            }
            return true
        }
    }

    /// The engine has already reopened this exact seek once. Retain this episode and resume intent;
    /// do not send the same failed region through the independent startup/mid-play retry ladder again.
    private func handleExhaustedSeekEOFRecovery(_ exhaustion: SeekEOFRecoveryExhaustion,
                                               loadToken: PlayerLoadToken?,
                                               resumeOverride: Double? = nil) -> Bool {
        guard let loadToken, loadToken == coordinator.player?.activeLoadToken else { return false }
        guard case .handleCommitted = terminalAction(for: loadToken, kind: .error) else { return false }
        let action = SeekEOFRecoveryContinuationPolicy.action(exhaustion: exhaustion,
            live: effectivelyLive, trailer: isTrailer,
            explicitPick: currentPickWasExplicit, resumedPlayback: currentPlaybackIsResume)
        guard action != .ordinaryRecovery else { return false }
        // A timeout retains requested transport intent, not a fabricated confirmed-position receipt.
        let resume = resumeOverride.map { retryResumeTarget(confirmedPositionOverride: $0) }
            ?? exhaustion.target
        midPlayFailureOwner = loadToken
        midPlayFailureResume = resume
        hasStartedPlaying = false
        autoRetryTask?.cancel(); autoRetryTask = nil
        loadTimeout?.cancel(); loadTimeout = nil
        recoveryDeadline?.cancel(); recoveryDeadline = nil
        reconnecting = false
        loadErrorMsg = "This source stopped near the seek position. Choose another source or retry."
        DiagnosticsLog.log("player", "seek recovery exhausted; retaining episode and resume intent")
        if action == .tryAlternateSource,
           hopToNextSource(reason: "seek recovery exhausted", resumeOverride: resume) { return true }
        (coordinator.player as? MPVMetalViewController)?.parkAfterExhaustedSeekEOF(exhaustion)
        presentTerminalLoadFailure()
        return true
    }

    /// Preserve the actual play head, reopen the existing bounded recovery ladder, and spend its separate
    /// mid-play budget. First-frame success resets the startup budget, so that alone cannot bound repeated
    /// frame-then-die failures. Exhaustion hops sources for the same episode, then ends on the error overlay.
    private func handleMidPlayFailure(_ failureMessage: String, loadToken: PlayerLoadToken?,
                                      resumeOverride: Double? = nil) {
        // Once per load, and FAIL-CLOSED on a missing token: with no token this cannot tell a second error on
        // the same mount from a first one on a fresh mount, and doing nothing is exactly the pre-wave-1
        // behavior for a mid-play error, so the unprovable case costs no regression.
        guard let failureOwner = loadToken ?? coordinator.player?.activeLoadToken,
              midPlayFailureOwner != failureOwner else { return }
        midPlayFailureOwner = failureOwner
        // Park the play head BEFORE clearing the started flag: every lane below (`retryResumeTarget`,
        // `hopToNextSource`) reads the load's ORIGIN once `hasStartedPlaying` is false, which would restart
        // the episode from the beginning. See `midPlayFailureResume`.
        let resume = retryResumeTarget(confirmedPositionOverride: resumeOverride)
        midPlayRecoveryCount += 1
        midPlayFailureResume = resume
        hasStartedPlaying = false
        guard midPlayRecoveryCount <= maxMidPlayRecoveries else {
            DiagnosticsLog.log(
                "player",
                "mid-play failure x\(midPlayRecoveryCount) on one mount -> hop instead of another reload, at \(Int(resume))s"
            )
            srcProbe("mid-play failure budget spent (\(midPlayRecoveryCount)/\(maxMidPlayRecoveries)) -> hopToNextSource")
            loadErrorMsg = failureMessage
            reconnecting = false
            if !hopToNextSource(reason: "mid-play failure budget spent", resumeOverride: resume) {
                presentTerminalLoadFailure()
            }
            return
        }
        DiagnosticsLog.log(
            "player",
            "mid-play failure -> recovery ladder at \(Int(resume))s (\(midPlayRecoveryCount)/\(maxMidPlayRecoveries))"
        )
        srcProbe("mid-play endFileError -> handleLoadFailure reason=\(failureMessage.isEmpty ? "-" : failureMessage)")
        handleLoadFailure(failureMessage)
    }

    private func handleLoadFailure(_ msg: String) {
        guard !hasStartedPlaying, !loadFailed else {
            srcProbe("handleLoadFailure NO-OP (started=\(hasStartedPlaying ? "Y" : "N") loadFailed=\(loadFailed ? "Y" : "N")) msg=\(msg.isEmpty ? "-" : msg)")
            return
        }
        srcProbe("handleLoadFailure ENTER msg=\(msg.isEmpty ? "-" : msg)")
        // A prepared advance that fails before its first frame needs alternates for the failover hop below.
        startDeferredEpisodeSourceHydration(for: pendingAdvance?.meta.videoId)
        loadErrorMsg = msg
        loadTimeout?.cancel()
        if curIsTorrent {
            // A torrent that errors (or never starts) before the first frame usually just isn't warm
            // yet - no peers / no data. mpv's reconnect=1 would otherwise buffer it forever. Warm the
            // engine, then hand back to mpv. Bounded + capped, so a dead torrent still errors.
            srcProbe("handleLoadFailure -> torrent, warm up")
            warmUpTorrent()
            return
        }
        if isLive {
            srcProbe("handleLoadFailure -> live reconnect")
            scheduleReconnect(reason: "live load failure", message: "Reconnecting live stream…", backoff: 0.5)
            return
        }
        guard autoRetryCount < maxAutoRetries, BadSourceAutoRetrySetting.isEnabled() else {
            reconnecting = false
            // A native-debrid transport can expire during an ordinary startup or a mid-play recovery. Once the
            // normal in-place budget is spent, re-mint that exact provider file before either terminalizing an
            // explicit pick or hopping an automatic one. The transaction admits once per mount and fences its
            // callback to the current load, so a stale result cannot resurrect a retired source.
            if recoverCurrentNativeDebridLink(reason: "load failure") { return }
            // Honor an explicit user pick: a hard failure after the in-place retries surfaces a clear
            // "choose another source" error instead of silently hopping to a different (often lower-quality)
            // source. Only the auto path (Watch Now / resume) falls through to the failover hop below.
            // A Continue-Watching RESUME is not a manual pick: its stored debrid link expires, so a hard failure
            // must fall through to the failover hop + fresh-sources wait below rather than dead-ending here.
            if currentPickWasExplicit && !currentPlaybackIsResume {
                if let message = MediaServerResolve.playbackFailure(selected: curSourceStream?.mediaServerPlaybackURL, active: curURL) {
                    loadErrorMsg = message
                } else if loadErrorMsg.isEmpty {
                    loadErrorMsg = "This source didn't load. Choose another source."
                }
                srcProbe("OVERLAY SET: explicit pick failed after \(maxAutoRetries) retries -> loadFailed msg=\(loadErrorMsg)")
                presentTerminalLoadFailure()
                return
            }
            srcProbe("handleLoadFailure -> auto path, retries exhausted, trying hopToNextSource")
            if hopToNextSource(reason: "load failed") { return }
            // CW-resume of a debrid/direct stream whose stored link expired (debrid URLs are time-limited):
            // iOSDirectResume kicks off a background reload of the title's streams, but they may not have
            // arrived yet, so the hop above found nothing. Wait briefly for the fresh streams and retry the
            // hop, rather than dead-ending on the "sources didn't load" overlay and forcing a manual re-pick.
            // One wait-cycle per playback; only for a metadata-backed (resumed) non-torrent play.
            if recordMeta != nil, !curIsTorrent, !awaitedFreshSources, BadSourceAutoRetrySetting.isEnabled() {
                awaitedFreshSources = true
                srcProbe("CW-RESUME wait-and-hop: stored link failed + no untried source yet, waiting up to ~4s for fresh streams to load")
                reconnectMsg = "Finding a fresh source…"; withAnimation { reconnecting = true }
                srcProbe("OVERLAY SET (spinner): reconnect='Finding a fresh source…' (CW-resume awaiting fresh streams)")
                autoRetryTask?.cancel()
                let waitGeneration = resumeRetryGeneration
                let waitEpisode = episodeSwitchGeneration
                let waitMedia = coordinator.player?.activeLoadToken
                autoRetryTask = Task { @MainActor in
                    for i in 0 ..< 16 {   // up to ~4s for the background stream load to land
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled, !playbackExited,
                              waitGeneration == resumeRetryGeneration, waitEpisode == episodeSwitchGeneration,
                              waitMedia == coordinator.player?.activeLoadToken,
                              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
                        guard BadSourceAutoRetrySetting.isEnabled() else { break }
                        if hopToNextSource(reason: "fresh sources after wait") {
                            srcProbe("CW-RESUME wait-and-hop SUCCEEDED after ~\(String(format: "%.2f", Double(i + 1) * 0.25))s")
                            reconnecting = false; return
                        }
                    }
                    srcProbe("CW-RESUME wait-and-hop ended without a replacement -> error overlay")
                    reconnecting = false
                    srcProbe("OVERLAY SET: loadFailed=true (CW-resume, no fresh source)")
                    presentTerminalLoadFailure()
                }
                return
            }
            srcProbe("OVERLAY SET: loadFailed=true (auto path, hop budget/candidates exhausted, not eligible for CW wait-and-hop)")
            presentTerminalLoadFailure()
            return
        }
        autoRetryCount += 1
        srcProbe("handleLoadFailure -> scheduleReconnect (auto-retry \(autoRetryCount)/\(maxAutoRetries))")
        scheduleReconnect(reason: "load failure \(autoRetryCount)", message: "Recovering…", backoff: autoRetryBackoff)
    }

    /// Shared "show Recovering… then reload" path for transient pre-start hiccups and live reconnects.
    private func scheduleReconnect(reason: String, message: String, backoff: Double) {
        buffering = true
        reconnectMsg = message
        srcProbe("OVERLAY SET (spinner): reconnect='\(message)' reason=\(reason) backoff=\(backoff)s (transient reconnect, NOT the error overlay)")
        withAnimation { reconnecting = true }
        autoRetryTask?.cancel()
        autoRetryTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(backoff))
            guard !Task.isCancelled, !hasStartedPlaying, !loadFailed else { return }
            if !isLive, !BadSourceAutoRetrySetting.isEnabled() {
                guard !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
                handleLoadFailure(loadErrorMsg)
                return
            }
            retryLoad(resetAutoRetries: false)
        }
    }

    // A local input failure is not evidence against the selected source. The watchdog
    // and the terminal event share the same one-shot retry before the first frame.
    private func retryBufferedInputIfNeeded(owner: PlayerLoadToken?) -> Bool {
        guard let owner, let player = coordinator.player,
              player is AVPlayerEngineController || player is MPVMetalViewController || isAetherEngineActive,
              player.activeLoadToken == owner,
              finalTransportFallback.takeFallback(failedOwner: owner, hasStartedPlaying: hasStartedPlaying)
        else { return false }
        DiagnosticsLog.log("binge", "buffered video failed, reopening original source")
        retryLoad(resetAutoRetries: false)
        return true
    }

    /// Reload the current stream in place. Manual retries reset the auto-recovery budget; the auto-retry
    /// path passes `false` so its bounded count keeps counting down toward the overlay.
    private func retryLoad(resetAutoRetries: Bool = true) {
        guard playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
        let mountedRef = pendingAdvance == nil ? curDebridRef : pendingAdvance?.debridRef
        if !resetAutoRetries, decodedQualityGateApplies, !isLive, downloadedPlayback == nil,
           mountedRef == nil, !curIsTorrent, !WatchedRelease.admitsDirectURL(curURL ?? url) {
            reconnecting = false
            loadErrorMsg = "This link expired. Choose a source to continue."
            presentTerminalLoadFailure()
            return
        }
        if mountedRef?.nativeUsenetLease?.isClosed == true {
            loadErrorMsg = "Choose a source to start a new playback session."
            presentTerminalLoadFailure()
            return
        }
        if resetAutoRetries {
            autoRetryCount = 0; reconnecting = false
            // A deliberate manual retry re-arms the overall recovery cap: the firing deadline Task leaves
            // `recoveryDeadline` non-nil, so without this `startRecoveryDeadline`'s idempotency guard would
            // skip arming and the fresh attempt would spin uncapped. Mirrors the reset on a deliberate pick.
            recoveryDeadline?.cancel(); recoveryDeadline = nil
            // Refresh the first-buffer grace budget too, so a manual retry after an exhausted explicit pick
            // gets its full extend/retry grace back (not a single no-grace 30s attempt).
            bufferGraceUsed = 0; lastBufferedAtWatchdog = -1
        }
        autoRetryTask?.cancel()
        // A retry that actually issues a fresh player load is a new mount and earns its own one-shot signed
        // link refresh. Do not disturb a provider request already in flight; that request owns this reload.
        if !nativeDebridFreshLinkRecovery.freshLinkInFlight {
            nativeDebridFreshLinkRecovery.reset()
        }
        #if os(iOS) || os(macOS)
        avToMPVHandoffBlocked = false
        #endif
        srcProbe("retryLoad reload-in-place (resetAutoRetries=\(resetAutoRetries)) host=\((curURL ?? url).host ?? "-")")
        let resume = retryResumeTarget()
        let recoveryOwner = coordinator.player?.activeLoadToken ?? terminalRetiredAssetSanityOwner
        withAnimation { loadFailed = false }
        bufferedTime = 0   // reload: clear the buffered-ahead band so the buffer-grace watchdog re-baselines against the new fill, not the previous source's edge
        buffering = true; hasStartedPlaying = false; isSeekable = true; appliedSize = false; loadErrorMsg = ""
        invalidateSubtitlePresentationForReplacement()
        subtitleLoadingURL = nil   // self-heal: a subtitle load stranded by the old engine must not gate the reload's picks
        srcProbeLoadStart = Date()   // [src-probe] a reload is a fresh attempt: re-anchor the elapsed clock
        let replacementURL = liveMountURL()
        guard loadRetryIntoPlayer(
            replacementURL ?? url, headers: curHeaders, live: isLive, resumeTarget: resume,
            recoveryOwner: recoveryOwner, audioRecoveryOwner: recoveryOwner
        ) != nil else {
            presentTerminalLoadFailure()
            return
        }
        curURL = replacementURL
        pendingAdvance?.url = replacementURL
        startLoadTimeout()
    }

    /// REQ-260721-78 option A (surface side): the ONE way this screen publishes a terminal load
    /// failure. On a terminal native-HLS Dolby Vision failure the old code set `loadFailed` and left
    /// the AV controller live, so a delayed `preferredDisplayCriteria` completion could still switch
    /// the display mode, attach the item, and start playback BEHIND the terminal overlay. Retire the
    /// engine synchronously FIRST (stop() invalidates the load token, advances the item generation,
    /// cancels the native pre-attach task and criteria work, and tears down item/remux/observers),
    /// and only then publish: every completion minted before this moment fails the engine's
    /// ownership gate and is inert, while loadFile() rebuilds everything, so the overlay's Retry
    /// still works. Native engine only (see TerminalLoadFailurePolicy: libmpv's stop() destroys the
    /// core, which would turn Retry into a dead end, and libmpv parks no deferred display work).
    /// Idempotent: stop() and a repeated publication are both safe, so every terminal branch and a
    /// later dismissal can each call this. Same shape as the debrid-crash straddle root cause
    /// (stop-before-dismiss): engine down first, then the surface state change.
    private func presentTerminalLoadFailure() {
        failedEpisodeSources = captureEpisodeSourceRecovery()
        RecentPlayback.shared.record(.failed, screen: playbackGateToken)
        pendingAdvance?.debridRef?.nativeUsenetLease?.close()
        curDebridRef?.nativeUsenetLease?.close()
        deferredResumeAttempt.invalidate()
        autoRetryTask?.cancel(); autoRetryTask = nil
        loadTimeout?.cancel(); loadTimeout = nil
        recoveryDeadline?.cancel(); recoveryDeadline = nil
        #if os(iOS) || os(macOS)
        avStartWatchdog?.cancel(); avStartWatchdog = nil
        #endif
        reconnecting = false
        buffering = false
        TerminalLoadFailurePolicy.presentTerminal(
            retire: {
                if let mpv = coordinator.player as? MPVMetalViewController, let owner = mpv.activeLoadToken {
                    mpv.parkAfterTerminalFailure(owner: owner)
                    return
                }
                guard TerminalLoadFailurePolicy.shouldRetireBeforePublish(
                    engineIsNative: coordinator.player is AVPlayerEngineController) else { return }
                if let activeLoadToken = coordinator.player?.activeLoadToken,
                   assetSanityAttempt.owner == activeLoadToken {
                    abandonedResumeRecovery = DeferredResumeSeekReconciliationPolicy.afterAdmission(
                        current: abandonedResumeRecovery, retiringOwner: activeLoadToken, acceptedOwner: activeLoadToken,
                        preservingSourceChain: true, recoveryOriginSeconds: retryResumeTarget()
                    )
                    terminalRetiredAssetSanityOwner = activeLoadToken
                }
                srcProbe("terminal failure -> retiring AVPlayer engine BEFORE the overlay (option A)")
                coordinator.player?.stop()
            },
            publish: { withAnimation { loadFailed = true } }
        )
    }

    /// Fail (or hop) if playback never starts: covers hard hangs that don't even emit an error. The ordinary
    /// 30s budget; every caller uses this one except the post-demote mpv leg.
    private func startLoadTimeout() { startLoadTimeout(seconds: 30) }

    /// User transport alone owns this clock; a ready item's initial pause notification does not.
    private var playbackDeadlineNow: Double {
        playbackDeadlineClock.value(at: ProcessInfo.processInfo.systemUptime)
    }

    private func viewerPause() {
        repeatedBuffering.reset()
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned { googleCast.setPaused(true); return }
        #endif
        watchedDwell.reset()
        // A surface handoff may temporarily have no controller. The next mount still owes this input.
        localNNTPStallRecovery.suspend()
        recoveryPauseIntent = true
        playbackDeadlineClock.setPaused(true, now: ProcessInfo.processInfo.systemUptime)
        coordinator.player?.pause()
    }

    private func viewerPlay() {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned { googleCast.setPaused(false); return }
        #endif
        // Keep an in-flight handoff: a later Pause before construction must also reach the new surface.
        recoveryPauseIntent = false
        playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        coordinator.player?.play()
    }

    private func retryPlaybackByUser() {
        playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        if let target = failedEpisodeResolutionID {
            // goToEpisode clears the error only after admitting a resolver. If admission is unavailable,
            // retain the target and the overlay rather than retrying the finished episode by accident.
            if !goToEpisode(target, origin: .retry) {
                loadErrorMsg = "The episode's sources are not available. Go back and try again."
                presentTerminalLoadFailure()
            }
            return
        }
        localNNTPStallRecovery = .init()
        let resumeRetry = failedResumeSeekRetry.flatMap {
            $0.owner == coordinator.player?.activeLoadToken ? $0 : nil
        }
        let previousURL = curURL
        retryLoad()
        if let resumeRetry {
            if let acceptedOwner = coordinator.player?.activeLoadToken, acceptedOwner != resumeRetry.owner {
                failedResumeSeekRetry = nil
                viewerPlay()   // release only the accepted replacement from terminal parking
                if resumeRetry.target <= 5, !(coordinator.player is MPVMetalViewController) {
                    nudgeResume(to: resumeRetry.target, allowShortResume: true)
                }
            } else {
                curURL = previousURL
                loadErrorMsg = "This source could not reach your resume point. Retry or choose another source."
                presentTerminalLoadFailure()
            }
        }
    }

    private func viewerToggle() {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned { googleCast.togglePause(); return }
        #endif
        // The old controller cannot echo transport while it is being replaced.
        let paused = engineSurfaceTransfer != nil ? playbackDeadlineClock.isPaused : isPaused
        if paused { viewerPlay() } else { viewerPause() }
    }

    /// Only explicit viewer input publishes. Recovery/autoplay/system calls keep using viewerToggle().
    private func viewerToggleFromWatchPartyInput() {
        let wasPaused = engineSurfaceTransfer != nil ? playbackDeadlineClock.isPaused : isPaused
        viewerToggle()
        publishWatchPartyControl(wasPaused ? "play" : "pause", position: currentTime)
    }

    private var watchPartyCommittedLoad: WatchPartyPlayerLoad? {
        guard watchPartyEnabled, !effectivelyLive, !playbackExited, !loadFailed, !switchingEpisode,
              !stillWatchingPrompt, hasStartedPlaying, pendingAdvance == nil, supersededAdvance == nil,
              !hasUncommittedIssuedMedia, !reconnecting, !isTrailer, !castOwnsPlayback,
              speed == 1, !playbackSessionID.isEmpty, let meta = curMeta,
              let load = coordinator.player?.activeLoadToken, callbackBelongsToCommittedMedia(load),
              assetSanityAttempt.isAccepted(owner: load) else { return nil }
        return .init(target: playbackMutationTarget, load: load, session: playbackSessionID, video: meta.videoId,
                     source: sourceSwitchGeneration, episode: episodeSwitchGeneration, native: isAVPlayerActive)
    }

    private var currentWatchPartyContext: WatchPartyClientSession.ApplyContext? {
        guard WatchPartyLobby.shared.foreground, !stillWatchingPrompt, let committed = watchPartyCommittedLoad,
              WatchPartyPanelModel.eligibleViewer,
              let auth = watchPartyAuthOwner.captureWatchPartyAuth(), auth.profileID == ProfileStore.shared.activeID,
              let titleToken = WatchPartyClientSession.canonicalTitleToken(forPlaybackVideoID: committed.video),
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }
        return WatchPartyClientSession.ApplyContext(target: playbackMutationTarget, auth: auth,
            titleToken: titleToken, playbackSessionID: playbackSessionID, loadToken: committed.load,
            localOwnerGeneration: watchPartyOwnerGeneration)
    }

    private func restoreWatchPartyPlayer() {
        guard !watchPartySleepHold else { return }
        if WatchPartyPendingInvite.shared.hasInvite && !showWatchParty { beginWatchParty(); return }
        guard let model = WatchPartyLobby.shared.model, model.connected else { return }
        attachWatchPartyPlayer(model)
    }

    private func attachWatchPartyPlayer(_ model: WatchPartyPanelModel) {
        guard let witness = watchPartyCommittedLoad, currentWatchPartyContext != nil,
              watchPartyScenePhase == .active, !model.owns(watchPartyOwnerGeneration) else { return }
        let generation = watchPartyOwnerGeneration
        watchPartyPanelModel = model
        model.attach(generation, current: { [self] in
            guard generation == watchPartyOwnerGeneration, witness == watchPartyCommittedLoad else { return nil }
            return currentWatchPartyContext
        }, snapshot: { [self] in currentWatchPartyPlaybackSnapshot }, title: { [self] in
            guard let meta = curMeta else { return nil }
            return WatchPartyInviteLink.localTitle(name: meta.name, season: meta.season, episode: meta.episode)
        }, selection: { [self] in
            guard let meta = curMeta, downloadedPlayback == nil, witness == watchPartyCommittedLoad else { return nil }
            let details = core.metaDetails?.meta
            let matching = details?.id == meta.libraryId ? details : nil
            return WatchPartyCatalog.card(meta, overview: matching?.description, artwork: matching?.poster,
                                          stream: curSourceStream)
        }, performControl: { [self] in applyWatchPartyControl($0) },
           performPhoneControl: { [self] in applyWatchPartyPhoneCommand($0) })
        #if os(iOS) && VORTX_AETHER_ENGINE
        if let aether = coordinator.player as? AetherEngineController {
            model.observeChatPictureInPicture(
                aether.pictureInPicture.$state.map { $0.isActive || $0.isTransitioning }
            )
            return
        }
        #endif
        if let controller = coordinator.player as? AVPlayerEngineController {
            model.observeChatPictureInPicture(
                controller.$isPictureInPictureActive.combineLatest(controller.$pictureInPictureTransition)
                    .map { active, transition in active || transition != nil }
            )
        } else { model.setChatPictureInPicture(false) }
    }

    private var currentWatchPartyPlaybackSnapshot: WatchPartyWire.Control? {
        guard let context = currentWatchPartyContext, currentTime.isFinite,
              currentTime >= 0, currentTime <= 86_400 else { return nil }
        return WatchPartyWire.Control(action: playbackDeadlineClock.isPaused ? "pause" : "play",
            mediaId: context.titleToken, positionMs: Int64((currentTime * 1_000).rounded()))
    }

    private func beginWatchParty() {
        guard currentWatchPartyContext != nil, let room = WatchPartyLobby.shared.open() else { return }
        watchPartySleepHold = false
        attachWatchPartyPlayer(room)
        guard room.owns(watchPartyOwnerGeneration) else { return }
        watchPartyPanelModel?.setChatForeground(watchPartyScenePhase == .active)
        showWatchParty = true
    }

    private func closeWatchPartyPanel() {
        watchPartyPanelModel?.closePanel()
        if watchPartyPanelModel?.connected != true { invalidateWatchPartyOwner() }
    }

    private func invalidateWatchPartyOwner() {
        let old = watchPartyOwnerGeneration
        watchPartyOwnerGeneration = UUID()
        if let model = watchPartyPanelModel, model.owns(old) {
            if showWatchParty { model.closePanel() }
            model.detach(old)
        }
        watchPartyPanelModel = nil
        showWatchParty = false
    }

    /// The paired phone is another local input to the host. Only this panel can
    /// remain open while it acts. Other prompts keep their normal input priority.
    private func applyWatchPartyPhoneCommand(_ command: WatchPartyPhone.Command) -> Bool {
        guard watchPartyPanelModel?.isHost == true, let context = currentWatchPartyContext,
              !stillWatchingPrompt, !isLocked, !scrubbing, !editingVolume, !skipEditActive,
              !showExternalChooser, !showShare, grabbedFrame == nil, !externalLinkDead,
              !subtitleLoadFailed, panel == nil, !touchOptionsVisible, supersededAdvance == nil,
              !hasUncommittedIssuedMedia, engineSurfaceTransfer == nil,
              let target = command.position(current: currentTime, duration: duration, seekable: isSeekable)
        else { return false }
        noteInteraction()
        switch command {
        case .play:
            viewerPlay()
            publishWatchPartyControl("play", position: target)
        case .pause:
            viewerPause()
            publishWatchPartyControl("pause", position: target)
        case .back10, .forward10:
            watchedDwell.reset()
            issueSeek(to: target, reason: "watch-party")
            guard currentWatchPartyContext?.localOwnerGeneration == context.localOwnerGeneration else { return false }
            currentTime = target
            reportSeek(target)
            publishWatchPartyControl("seek", position: target)
        }
        return true
    }

    /// Called synchronously by V5 after admission. Do not await, enqueue, or publish this action again.
    private func applyWatchPartyControl(_ control: WatchPartyWire.Control) -> Bool {
        guard WatchPartyLobby.shared.foreground, let context = currentWatchPartyContext, control.mediaId == context.titleToken,
              let adjustment = WatchPartyPlaybackAdjustment(control, currentTime: currentTime, duration: duration)
        else { return false }
        if case .seek(let target) = adjustment {
            watchedDwell.reset()
            issueSeek(to: target, reason: control.action == "seek" ? "watch-party" : "watch-party-sync")
            guard currentWatchPartyContext?.localOwnerGeneration == context.localOwnerGeneration else { return false }
            currentTime = target
        }
        if control.action == "play", playbackDeadlineClock.isPaused { viewerPlay() }
        if control.action == "pause", !playbackDeadlineClock.isPaused { viewerPause() }
        return true
    }

    private func publishWatchPartyControl(_ action: String, position: Double) {
        guard let model = watchPartyPanelModel, model.owns(watchPartyOwnerGeneration), position.isFinite, position >= 0,
              position <= 86_400 else { return }
        model.send(action, positionMs: Int64((position * 1_000).rounded()))
    }

    /// Keep the existing recovery budget, but do not spend it while the viewer chose to pause.
    private func waitForPlaybackTime(_ seconds: Double) async -> Bool {
        let deadline = playbackDeadlineNow + seconds
        while !Task.isCancelled {
            let remaining = deadline - playbackDeadlineNow
            if remaining <= 0, !playbackDeadlineClock.isPaused { return true }
            do {
                try await Task.sleep(for: .seconds(min(0.25, max(0.05, remaining))))
            } catch { return false }
        }
        return false
    }


    /// `seconds` is the ordinary 30s budget for every caller except the post-demote mpv leg, which passes the
    /// shorter `avPostDemoteStartTimeoutSeconds` (W2-A item 3b). Nothing else about the timer changes.
    private func startLoadTimeout(seconds: Double) {
        loadTimeout?.cancel()
        startRecoveryDeadline()   // arms the overall pre-start cap once; later hops leave it running
        #if os(iOS) || os(macOS)
        startAVStartWatchdog()    // AVPlayer-only fast, silent, in-place demote to libmpv when it mounts but never frames
        #endif
        lastBufferedAtWatchdog = bufferedTime   // snapshot the buffered edge so the fire path can tell if bytes moved
        srcProbe("start-watchdog ARMED (\(Int(seconds))s) bufferedEdge=\(String(format: "%.1f", bufferedTime))")
        armOwnedLoadTimeout(seconds: seconds)
    }

    /// Every initial or buffer-grace timer belongs to the episode/source/retry that armed it.
    private func armOwnedLoadTimeout(seconds: Double) {
        loadTimeout?.cancel()
        let capturedEpisodeGeneration = episodeSwitchGeneration
        let capturedSourceGeneration = sourceSwitchGeneration
        let capturedResumeGeneration = resumeRetryGeneration
        let capturedLoadToken = coordinator.player?.activeLoadToken
        loadTimeout = Task { @MainActor in
            guard await waitForPlaybackTime(seconds) else { return }
            // A cancelled watchdog (superseded by a hop / reload / new load) must NOT fire: Task.sleep throws
            // CancellationError on cancel and `try?` swallows it, so without this guard the cancelled timer
            // runs handleStartTimeout immediately, and each hop arms+cancels the next, cascading through every
            // source in milliseconds ("Tried N sources") over a source that was actually still loading.
            guard !Task.isCancelled, !hasStartedPlaying, !loadFailed,
                  ApplePlaybackStartPolicy.loadTimeoutOwnerIsCurrent(
                      capturedEpisodeGeneration: capturedEpisodeGeneration,
                      currentEpisodeGeneration: episodeSwitchGeneration,
                      capturedSourceGeneration: capturedSourceGeneration,
                      currentSourceGeneration: sourceSwitchGeneration,
                      capturedResumeGeneration: capturedResumeGeneration,
                      currentResumeGeneration: resumeRetryGeneration,
                      capturedLoadToken: capturedLoadToken,
                      currentLoadToken: coordinator.player?.activeLoadToken) else { return }
            srcProbe("start-watchdog FIRED (\(Int(seconds))s elapsed, no first frame) -> handleStartTimeout")
            handleStartTimeout()
        }
    }

    /// The 30s start-watchdog fired without playback beginning. Decide between EXTEND (bytes still
    /// arriving on a slow big source), WARM (a cold torrent), HONOR (retry an explicit pick in place), or
    /// HOP (the auto path), preserving every existing recovery path:
    ///  - A cold torrent still warms up (mpv never errors a peerless torrent).
    ///  - A big 4K first-buffer that is genuinely progressing (the demuxer-cache edge advanced since the
    ///    watchdog armed) EXTENDS instead of hopping, bounded by `maxBufferGraceExtensions` and the
    ///    overall recovery deadline, so a 4K remux on slow debrid isn't declared dead mid-fill.
    ///  - An EXPLICIT pick (a user-chosen source/quality) is retried IN PLACE, never silently swapped for
    ///    a different lower-quality source; once its grace is spent it surfaces a clear "not ready" error
    ///    with the source list, rather than dropping to a 480p different source.
    ///  - Only the AUTO path (Watch Now / resume) hops to another source.
    private func handleStartTimeout() {
        #if os(iOS) || os(macOS)
        if startingAirPlayVideo {
            demoteAVPlayerToMPV(silent: true)
            return
        }
        #endif
        if let recovery = directAVNoFrameRecovery,
           recovery.url == (curURL ?? url),
           recovery.episodeGeneration == episodeSwitchGeneration,
           recovery.sourceGeneration == sourceSwitchGeneration,
           recovery.resumeGeneration == resumeRetryGeneration,
           recovery.mpvLoadToken == coordinator.player?.activeLoadToken,
           !isAVPlayerActive,
           !hasStartedPlaying {
            if !loadFailed, !isLive, let owner = recovery.mpvLoadToken,
               let mpv = coordinator.player as? MPVMetalViewController, mpv.takeLateOpenGrace(owner: owner) {
                DiagnosticsLog.log("playback", "libmpv file just opened after AV fallback, allowing one first-frame extension")
                armOwnedLoadTimeout(seconds: PlayerLateOpenGrace<PlayerLoadToken>.seconds)
                return
            }
            directAVNoFrameRecovery = nil
            DiagnosticsLog.log("playback", "source attempt route=libmpv-after-avplayer attempt=\(recovery.attemptID) outcome=no-first-frame")
            if recoverCurrentNativeDebridLink(reason: "post-AV MPV start timeout") { return }
            if currentPickWasExplicit {
                loadErrorMsg = "This source didn't produce playable media. Choose another source."
                presentTerminalLoadFailure()
                return
            }
            if currentPlaybackIsResume, !resumeSourceReresolved,
               retryResumeSameSource() { return }
            if hopToNextSource(reason: "direct AVPlayer and libmpv produced no frame") { return }
            if loadErrorMsg.isEmpty { loadErrorMsg = "This source did not produce playable media." }
            presentTerminalLoadFailure()
            return
        }
        srcProbe("handleStartTimeout ENTER bufferGraceUsed=\(bufferGraceUsed)/\(maxBufferGraceExtensions) bufferedNow=\(String(format: "%.1f", bufferedTime)) bufferedAtArm=\(String(format: "%.1f", lastBufferedAtWatchdog))")
        // THE HANG: a cold torrent never emits an end-file error (mpv reconnect=1 keeps retrying the
        // peerless loopback URL), so it would buffer forever with no recovery. Warm it up instead of
        // hopping/failing.
        if curIsTorrent { srcProbe("handleStartTimeout -> torrent warm up"); warmUpTorrent(); return }
        let avController = coordinator.player as? AVPlayerEngineController
        if ApplePlaybackStartPolicy.genericLoadTimeoutDefersToRemuxWatchdog(
            avPlayerActive: avController != nil,
            remuxPendingOrMounted: avController?.remuxStartupSignal.pendingOrMounted == true
        ) {
            DiagnosticsLog.log("dv", "generic load timeout deferred to exact-owner progress-aware remux watchdog")
            return
        }
        // Bytes still arriving on a slow (typically 4K remux) first-buffer: extend rather than give up.
        if bufferGraceUsed < maxBufferGraceExtensions, bufferedTime > lastBufferedAtWatchdog + 0.25 {
            bufferGraceUsed += 1
            srcProbe("handleStartTimeout -> EXTEND (bytes still arriving) grace \(bufferGraceUsed)/\(maxBufferGraceExtensions)")
            reconnectMsg = "Buffering… this source is large"
            srcProbe("OVERLAY SET (spinner): reconnect='Buffering… this source is large' (large-source grace, NOT error)")
            withAnimation { reconnecting = true }
            buffering = true
            lastBufferedAtWatchdog = bufferedTime
            armOwnedLoadTimeout(seconds: 20)
            return
        }
        // A no-frame timeout with no buffer progress can be an expired native-debrid transport URL. Refresh
        // that exact file once before retrying an explicit source or hopping an automatic pick.
        if retryBufferedInputIfNeeded(owner: coordinator.player?.activeLoadToken) { return }
        if recoverCurrentNativeDebridLink(reason: "start timeout") { return }
        // AetherEngine never started this source: give the same source to libmpv before any retry or hop.
        if demoteAetherToMPV(reason: "start timeout") { return }
        // Honor an explicit user pick: retry the SAME source in place (a longer grace) instead of hopping
        // to a different, possibly lower-quality, source. Once the grace is spent, surface a clear error
        // that points at the source list, not a silent quality drop.
        if currentPickWasExplicit {
            if bufferGraceUsed < maxBufferGraceExtensions, BadSourceAutoRetrySetting.isEnabled() {
                bufferGraceUsed += 1
                srcProbe("handleStartTimeout -> explicit pick, retry SAME source in place grace \(bufferGraceUsed)/\(maxBufferGraceExtensions)")
                reconnectMsg = "Still starting this source…"
                srcProbe("OVERLAY SET (spinner): reconnect='Still starting this source…' (explicit-pick in-place retry, NOT error)")
                withAnimation { reconnecting = true }
                retryLoad(resetAutoRetries: false)
                return
            }
            reconnecting = false
            if loadErrorMsg.isEmpty { loadErrorMsg = "This source isn't ready (still downloading on your debrid, or slow). Choose another source." }
            srcProbe("OVERLAY SET: explicit pick timed out, grace spent -> loadFailed msg=\(loadErrorMsg)")
            presentTerminalLoadFailure()
            return
        }
        // Auto path (Watch Now / resume): hop to the next-best untried source (quality-drop-capped inside).
        srcProbe("handleStartTimeout -> auto path, trying hopToNextSource")
        if hopToNextSource(reason: "load timeout") { return }
        if loadErrorMsg.isEmpty { loadErrorMsg = "Timed out, the source never started." }
        srcProbe("OVERLAY SET: auto-path timeout, no untried source -> loadFailed msg=\(loadErrorMsg)")
        presentTerminalLoadFailure()
    }

    private func noteTorrentReadSeek() {
        guard curIsTorrent else { return }
        let time = ContinuousClock.now
        torrentReadSeek = (sourceSwitchGeneration, episodeSwitchGeneration, time)
        torrentStatus?.sought(at: time)
    }

    /// Warm a cold torrent using verified bytes in this file. mpv with reconnect=1 buffers a peerless torrent forever instead of
    /// erroring, so without this a torrent movie hangs at "loading" with no recovery. Bounded to 2 rounds
    /// × 90s and capped by the overall recovery deadline, so a genuinely dead torrent still surfaces the
    /// error overlay. Ported from tvOS `warmUpTorrent`.
    private func warmUpTorrent() {
        let base = StremioServer.base
        let isCustom = StremioServer.isCustom
        guard torrentWarmupsUsed < 2, let playback = curURL,
              let warmup = TorrentWarmup(playback: playback, base: base, isCustom: isCustom) else {
            srcProbe("warmUpTorrent EXHAUSTED (used=\(torrentWarmupsUsed)) -> hop or error")
            reconnecting = false; torrentStatus = nil
            if hopToNextSource(reason: "torrent warm-up exhausted") { return }
            if loadErrorMsg.isEmpty { loadErrorMsg = "The torrent never started sending data. Try another source." }
            srcProbe("OVERLAY SET: torrent warm-up exhausted, no untried source -> loadFailed msg=\(loadErrorMsg)")
            presentTerminalLoadFailure()
            return
        }
        torrentWarmupsUsed += 1
        let round = UUID()
        let target = playbackMutationTarget
        let episode = episodeSwitchGeneration
        let source = sourceSwitchGeneration
        let resume = resumeRetryGeneration
        let token = coordinator.player?.activeLoadToken
        buffering = true
        reconnectMsg = "Starting torrent…"
        withAnimation { reconnecting = true }
        let lastSeek = torrentReadSeek.flatMap { $0.source == source && $0.episode == episode ? $0.time : nil }
        torrentStatus = .init(id: round, line: "Starting torrent…", lastSeek: lastSeek)
        loadTimeout?.cancel()
        autoRetryTask?.cancel()
        autoRetryTask = Task { @MainActor in
            defer { if torrentStatus?.id == round { torrentStatus = nil } }
            let current = {
                !Task.isCancelled && torrentStatus?.id == round && !hasStartedPlaying && !loadFailed
                    && !playbackExited && target == playbackMutationTarget && target.stillOwnsCurrentContext(core: core)
                    && episode == episodeSwitchGeneration && source == sourceSwitchGeneration
                    && resume == resumeRetryGeneration && token == coordinator.player?.activeLoadToken
                    && curURL == playback && StremioServer.base == base && StremioServer.isCustom == isCustom
            }
            let outcome = await warmup.run(selectedEnabled: {
                guard token != nil, curDebridRef == nil, !PlaybackSettings.torrentsDisabled,
                      let stream = curSourceStream, stream.isTorrent, StremioServer.transferStatsBase == base,
                      warmup.matchesSelection(infoHash: stream.infoHash, index: stream.fileIdx) else { return false }
                return RemoteConfig.snapshot.isFeatureOn(TorrentWarmup.feature, default: true)
            }, fromStart: {
                !scrubbing && pendingLibmpvResumeSeek == nil && pendingAetherSeekProgressOwner == nil
                    && postFrameResumeSeekWatchdogTarget == nil && retryResumeTarget() == 0
            }, seekRevision: { torrentStatus?.seekRevision ?? 0 }, publishWindow: { window, revision in
                torrentStatus?.update(window, issuedAt: revision)
            }, current: current) { line in
                torrentStatus?.line = line
            }
            guard current(), outcome != .retired else { return }
            torrentStatus = nil
            if outcome == .warm || outcome == .retry {
                srcProbe(outcome == .warm ? "torrent selected range ready" : "torrent timed retry")
                retryLoad(resetAutoRetries: true)
            } else {
                loadErrorMsg = "The torrent never started sending data. Try another source."
                reconnecting = false
                srcProbe("OVERLAY SET: torrent warm-up round finished cold (no data) -> loadFailed msg=\(loadErrorMsg)")
                presentTerminalLoadFailure()
            }
        }
    }

    /// Tell the embedded server to destroy a torrent engine (GET /{hash}/remove). Each engine holds
    /// peers, sockets, and a growing disk/RAM cache; leaving them running when we switch source, auto-fail
    /// over, advance an episode, or close the player piled them up until the server's RSS ballooned and it
    /// stopped answering (the 0.2.48 "torrents stopped playing, server went offline" regression). tvOS
    /// TVPlayerView already did this; the iOS/iPad/Mac player did not, so engines leaked here across every
    /// switch and exit. Fire-and-forget on URLSession's own queue (never blocks the main thread), guards a
    /// 40-hex hash, and is a no-op for direct/debrid playback (no hash). Symmetric with the create/warm-up.
    private func closeTorrent(hash: String) {
        let h = hash.lowercased()
        guard h.count == 40, let url = URL(string: "\(StremioServer.base)/\(h)/remove") else { return }
        DiagnosticsLog.log("torrent", "remove requested")
        URLSession.shared.dataTask(with: url).resume()
    }

    /// The 40-hex info-hash of the currently playing torrent, or nil for a direct/debrid stream. Decided by
    /// the URL SHAPE ({server}/{40-hex-hash}/{idx}) against the ACTIVE streaming server's host:port, NOT by
    /// the launch `recordIsTorrent` / `curIsTorrent` flag, which goes stale across engine-resolved episode
    /// switches. curURL is built from StremioServer.base, so comparing host+port against base is exact and
    /// also covers a custom remote server, not just a hardcoded :11470. Mirrors TVPlayerView.currentTorrentHash.
    private var currentTorrentHash: String? {
        guard let u = curURL, let serverBase = URL(string: StremioServer.base),
              u.host == serverBase.host, u.port == serverBase.port,
              u.pathComponents.count >= 2 else { return nil }
        let hash = u.pathComponents[1]
        return (hash.count == 40 && hash.allSatisfy(\.isHexDigit)) ? hash : nil
    }

    /// A re-bound raw-torrent route names a newly started local server, not merely a different authority. Create
    /// the same torrent engine before the replacement player opens it. Direct URLs and debrid links never enter.
    private func prepareRawTorrentAfterLoopbackRebind(from previous: URL?, to replacement: URL?) {
        guard curDebridRef == nil,
              let stream = currentStream,
              stream.url == nil,
              let previous, let replacement,
              isLoopback(previous), isLoopback(replacement),
              previous.port != replacement.port,
              torrentHash(in: previous) == torrentHash(in: replacement),
              torrentHash(in: replacement) != nil else { return }
        DiagnosticsLog.log("torrent", "loopback authority changed under raw torrent; recreating engine before replacement load")
        prepareTorrent(stream)
    }

    private func torrentHash(in url: URL) -> String? {
        guard url.pathComponents.count >= 2 else { return nil }
        let hash = url.pathComponents[1]
        return hash.count == 40 && hash.allSatisfy(\.isHexDigit) ? hash.lowercased() : nil
    }

    /// Idempotently ensure a raw torrent has a local engine after a recovery or foreground port rebind.
    private func prepareTorrent(_ stream: CoreStream) {
        guard !PlaybackSettings.torrentsDisabled,
              stream.url == nil,
              let hash = stream.infoHash?.lowercased(),
              let endpoint = URL(string: "\(StremioServer.base)/\(hash)/create") else { return }
        let trackers = TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)
        let body: [String: Any] = [
            "torrent": ["infoHash": hash],
            "peerSearch": ["sources": trackers, "min": 40, "max": 150]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        Task {
            await StremioServer.applyServerConfig(maxAttempts: 3)
            do {
                let status = try await TorrentCreateTransport.shared.create(url: endpoint, jsonBody: data)
                if status / 100 != 2 {
                    DiagnosticsLog.log("torrent", "create HTTP \(status) after player recovery")
                }
            } catch {
                DiagnosticsLog.log("torrent", "create request failed after player recovery")
            }
        }
    }

    /// The URL to (re)mount for the CURRENTLY playing source. Normally that is exactly what is already
    /// loaded - but a loopback mount can go stale WITHOUT the source changing: the in-process engine server is
    /// stopped on background and rebinds a FRESH ephemeral port on every foreground start, while
    /// `CoreStream.playableURL` builds its loopback URL from `StremioServer.base` AT CALL TIME. After one
    /// background cycle the stored `curURL` therefore names a port nothing is listening on, and every reload
    /// path that replayed it verbatim re-failed forever (diag-21). Re-deriving here self-heals that.
    ///
    /// Deliberately narrow, and FAIL-OPEN in every other case (MIS-260731-03 - a control that cannot prove its
    /// precondition must fall through to today's behavior, never to a new dead end):
    ///  - `StremioServer.isCustom` means the viewer pointed the app at their own remote server; its base must
    ///    never be rewritten under a playing stream.
    ///  - Both the current and the re-derived URL must be loopback AND share the same path, so this can only
    ///    ever move the AUTHORITY of one identical route. A header-gated stream keeps its raw URL in `curURL`
    ///    (`loadIntoPlayer` re-derives the `/proxy/` wrapper through `playback(for:)` on every load, so that
    ///    lane already self-heals), and swapping a proxied URL for a raw one here would strip the server-side
    ///    header injection.
    /// Returns `curURL` untouched (nil included) whenever it cannot prove a better mount, so callers keep their
    /// existing `curURL ?? url` shape and no control flow changes. Mirrors TVPlayerView.liveMountURL.
    private func liveMountURL() -> URL? {
        guard let current = curURL, !StremioServer.isCustom, isLoopback(current),
              let stream = currentStream,
              let derived = playableURL(for: stream),
              isLoopback(derived), derived != current,
              derived.path == current.path else { return curURL }
        // Exported, not just NSLog'd: `srcProbe` never reaches a diagnostics export, and this line is the one
        // that says the heal fired at all. No raw identifiers (G5) - the shape, never the URL.
        DiagnosticsLog.log("player", "mount re-derived: the embedded server moved port under the playing source")
        srcProbe("mount re-derived: the embedded server moved port under the playing source")
        return derived
    }

    /// A URL served by this device's own streaming server. Host-based, NOT port-based: the port is exactly
    /// what drifts across a background cycle, so comparing it is what went stale in the first place.
    private func isLoopback(_ u: URL) -> Bool {
        guard let host = u.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    #if canImport(UIKit)
    /// FOREGROUND MOUNT REVALIDATION (diag-21). The player is deliberately NOT torn down on background, so the
    /// same engine stays mounted across a suspension - but what it is mounted ON can die underneath it: the
    /// embedded server restarts on a fresh port, and a debrid link expires. Nothing revalidated either, so the
    /// dead mount only surfaced through the stall watchdog, which then replayed the SAME dead URL verbatim and
    /// looped. Heal it here instead, before the mpv seam's `enterForeground` play() hits a dead socket.
    ///
    /// This is a re-mount of the SAME source, never a failover: `sourceHops` and `exhaustedURLs` stay untouched,
    /// so it neither claims a source failed nor burns the hop budget the viewer needs for one that really did.
    /// Every branch that cannot prove a better mount returns and leaves exactly today's behavior in place
    /// (MIS-260731-03). Mirrors TVPlayerView.revalidateMountOnForeground; macOS never suspends, so it is not
    /// wired there (same reason the foreground reconcile is UIKit-only).
    private func revalidateMountOnForeground(suspendedFor seconds: TimeInterval,
                                             playHeadAtSuspension stamp: Double?) {
        guard hasStartedPlaying, !loadFailed, !playbackExited, pendingAdvance == nil else { return }
        guard let owner = coordinator.player?.activeLoadToken else { return }
        guard !isPaused, !playbackDeadlineClock.isPaused else {
            foregroundMountRevalidation.deferUntilPlay(owner: owner, suspendedFor: seconds,
                                                       playHeadAtSuspension: stamp)
            return
        }
        foregroundMountRevalidation.clear()
        // DEMONSTRABLY HEALTHY playback is left alone. `keepPlayingInBackground` defaults ON, so the audio
        // really does keep running while backgrounded, and a play head that MOVED across the suspension proves
        // the mount survived it. Re-minting a live debrid link then costs the viewer a reload plus a re-seek of
        // a stream that was fine, and it is what made the double-recovery race routine (the in-flight
        // re-resolve the identity guard silently drops). Every signal must agree, and with no stamp nothing is
        // proven, so the unprovable case keeps the revalidation below exactly as it is (MIS-260731-03).
        if let stamp, !isPaused, !buffering, !reconnecting,
           currentTime - stamp >= healthyForegroundProgressSeconds {
            DiagnosticsLog.log(
                "player",
                "foreground: playback kept running across the \(Int(seconds))s suspension (+\(Int(currentTime - stamp))s), mount left alone"
            )
            return
        }
        if let ref = curDebridRef, !ref.infoHash.isEmpty {
            guard seconds >= mountRevalidationSuspensionSeconds else { return }
            // `retryResumeSameSource()` already targets the play head through `retryResumeTarget()` (which
            // folds in `hasStartedPlaying`, `currentTime` and the suppressed-resume floor), so unlike the tvOS
            // twin nothing has to be moved before the call.
            resumeSourceReresolved = false   // one re-resolve per suspension, not one per playback
            if retryResumeSameSource() {
                DiagnosticsLog.log("player", "foreground: re-resolving the debrid mount after \(Int(seconds))s suspended")
                srcProbe("foreground: re-resolving the debrid mount after \(Int(seconds))s suspended")
            }
            return
        }
        healLoopbackMountOnForeground(allowRecheck: true)
    }

    private func resumeDeferredForegroundMountRevalidation() {
        guard let request = foregroundMountRevalidation.consume(
            owner: coordinator.player?.activeLoadToken,
            isPaused: isPaused || playbackDeadlineClock.isPaused
        ) else { return }
        revalidateMountOnForeground(suspendedFor: request.suspendedFor,
                                    playHeadAtSuspension: request.playHeadAtSuspension)
    }

    /// The loopback half of the foreground revalidation, split out so the ONE delayed re-check below can re-run
    /// exactly it and nothing else.
    ///
    /// The re-check is what makes this lane reachable at all: `VortxNativeServer.stopOnBackground()` clears
    /// `publishedPort`, and the restart happens at scenePhase `.active`, which lands AFTER
    /// `willEnterForeground`. At first call `StremioServer.base` therefore still names the dead port, so the
    /// re-derived URL is either nil or identical to the stale one and the heal proves nothing. One re-check
    /// past the restart sees the republished port. Bounded to a single re-arm per foreground - a watcher, not
    /// a poll - and every path still returns to today's behavior when it cannot prove a better mount.
    private func healLoopbackMountOnForeground(allowRecheck: Bool) {
        guard hasStartedPlaying, !loadFailed, !playbackExited, pendingAdvance == nil else { return }
        guard let owner = coordinator.player?.activeLoadToken else { return }
        guard !isPaused, !playbackDeadlineClock.isPaused else {
            foregroundMountRevalidation.deferUntilPlay(owner: owner, suspendedFor: 0,
                                                       playHeadAtSuspension: nil)
            return
        }
        guard let healed = liveMountURL(), healed != curURL else {
            guard allowRecheck, !foregroundMountRecheckArmed else { return }
            foregroundMountRecheckArmed = true
            DispatchQueue.main.asyncAfter(deadline: .now() + foregroundMountRecheckDelay) {
                guard coordinator.player?.activeLoadToken == owner else { return }
                healLoopbackMountOnForeground(allowRecheck: false)
            }
            return
        }
        DiagnosticsLog.log("player", "foreground: embedded server moved port, re-mounting the same source in place")
        srcProbe("foreground: embedded server moved port, re-mounting the same source in place")
        let previousURL = curURL
        curURL = healed
        prepareRawTorrentAfterLoopbackRebind(from: previousURL, to: healed)
        let resume = retryResumeTarget()
        reconnectMsg = "Recovering…"
        withAnimation { reconnecting = true }
        // Preserve an explicit in-session subtitle pick across the re-mount, the same way switchPlayerEngine
        // does for an engine switch. The reload drops external subtitle tracks and resets the embedded
        // selection, but `appliedAutoTracks` stayed set here, so nothing re-selected anything and the viewer's
        // subtitles silently vanished on every port-move re-mount. Re-arm the latch ONLY when there is a pick to
        // restore, so a mount with no explicit choice keeps exactly today's behavior.
        pendingSubtitleReapply = userPickedSubtitle ? captureSubtitleChoice() : nil
        pendingAudioReapply = captureSelectedAudioChoice()
        if pendingSubtitleReapply != nil { appliedAutoTracks = false }
        appliedSize = false; hasStartedPlaying = false; isSeekable = true; buffering = true
        srcProbeLoadStart = Date()
        let issuedToken = loadRetryIntoPlayer(
            curURL ?? url, headers: curHeaders, live: isLive, resumeTarget: resume, audioRecoveryOwner: owner
        )
        // Arm the watchdog ONLY for a load the engine actually took. A refused load leaves the OLD mount in
        // place, and the cleared flags above would then strand the viewer on a spinner nothing owns: no
        // watchdog, `hasStartedPlaying` false so no tick clears it, and `reconnecting` true forever. Put the
        // playing state back instead and let the stall watchdog - the owner this whole lane exists to pre-empt -
        // have it, which is exactly today's behavior (MIS-260731-03). `curURL` deliberately keeps the healed
        // value: the old port is provably dead, so the next reload down any path should use the re-derived one.
        guard issuedToken != nil else {
            DiagnosticsLog.log("player", "foreground re-mount was not issued; restoring the playing state")
            srcProbe("foreground re-mount NOT ISSUED -> restoring hasStartedPlaying/buffering/reconnecting")
            hasStartedPlaying = true
            buffering = false
            reconnecting = false
            // The OLD mount is still live and still carries the viewer's pick, so drop the snapshot and put the
            // latch back: re-applying it would re-add an external subtitle that was never removed.
            if pendingSubtitleReapply != nil { appliedAutoTracks = true }
            pendingAudioReapply = nil
            pendingSubtitleReapply = nil
            return
        }
        // The load was issued, so this is a FRESH mount that carries no external subtitles: drop the added-set
        // tracking so the picker is honest and the reapply above can re-add cleanly (same clear, same reason, as
        // switchPlayerEngine). Deliberately after the guard - the refused-load branch keeps the OLD mount alive,
        // and its rows are still real.
        addedSubURLs = []; addedPooledIDs = []
        startLoadTimeout()
    }
    #endif

    /// One wall-clock cap over the WHOLE pre-start recovery sequence (30s timeout × retries × 4 hops
    /// would otherwise chain into minutes of spinner on a dead title). Idempotent; reset on a fresh
    /// deliberate pick and on playback actually starting. Mirrors tvOS `startRecoveryDeadline`.
    private func startRecoveryDeadline() {
        guard recoveryDeadline == nil else { return }
        recoveryDeadline = Task { @MainActor in
            guard await waitForPlaybackTime(maxRecoverySeconds) else { return }
            guard !Task.isCancelled, !hasStartedPlaying, !loadFailed else { return }
            loadTimeout?.cancel(); autoRetryTask?.cancel(); stallWatchdog?.cancel()
            if loadErrorMsg.isEmpty { loadErrorMsg = "Couldn't start playback after trying several sources." }
            srcProbe("OVERLAY SET: overall recovery deadline (\(Int(maxRecoverySeconds))s) hit -> loadFailed msg=\(loadErrorMsg)")
            presentTerminalLoadFailure()
        }
    }

    /// Safety net for the DEFERRED resume seek issued at first frame (the warm-pipeline scrub). On a slow or
    /// non-Range source that absolute seek can leave mpv parked at the pre-seek position indefinitely; the
    /// plain stall ladder then reloads at the real (low) playhead and silently drops the viewer's resume
    /// point. At 12s an exact-owned native request retains its target through source failover; a queued
    /// 0.x nudge would overwrite a still-running Range seek. Other engines keep their reconciliation path.
    private func armPostFrameResumeSeekWatchdog(target: Double) {
        cancelPostFrameResumeSeekWatchdog()
        guard let armedToken = coordinator.player?.activeLoadToken else { return }
        let nativeTicket = (coordinator.player as? MPVMetalViewController)?
            .resumeSeekRecoveryTicket(target: target, owner: armedToken)
        postFrameResumeSeekWatchdogTarget = target
        postFrameResumeSeekWatchdogOwner = armedToken
        postFrameResumeSeekWatchdog = Task { @MainActor in
            guard await waitForPlaybackTime(postFrameResumeSeekWatchdogSeconds) else { return }
            guard !Task.isCancelled, !playbackExited, !loadFailed, !isPaused,
                  !playbackDeadlineClock.isPaused, !scrubbing, pendingAdvance == nil,
                  coordinator.player?.activeLoadToken == armedToken else { return }
            if let nativeTicket {
                // An admitted native request that is still seeking is not an invalid saved
                // offset. Preserve its destination through failover, never issue a seek to 0.x.
                guard let mpv = coordinator.player as? MPVMetalViewController,
                      let resume = mpv.failedResumeSeekTarget(
                        ticket: nativeTicket, confirmedPosition: confirmedRawPosition(owner: armedToken),
                        landingTolerance: 5) else { return }
                recoverFromUnsettledResume(target: resume, owner: armedToken)
                return
            }
            guard !Task.isCancelled,
                  let reconciliation = DeferredResumeSeekReconciliationPolicy.abandonment(
                    targetSeconds: target,
                    actualPositionSeconds: confirmedRawPosition(owner: armedToken),
                    landingToleranceSeconds: 5,
                    watchdogStillOwnsGeneration: coordinator.player?.activeLoadToken == armedToken
                  ) else { return }
            DiagnosticsLog.log(
                "playback",
                String(format: "deferred resume seek did not land in %ds (target %.1f, real pos %.1f): reconciling presentation while preserving the resume floor",
                       Int(postFrameResumeSeekWatchdogSeconds), target, reconciliation.presentationSeconds)
            )
            reconcileUnavailableResume(target: target, actualPosition: reconciliation.presentationSeconds, owner: armedToken)
        }
    }

    private func recoverFromUnsettledResume(target: Double, owner: PlayerLoadToken) {
        guard coordinator.player?.activeLoadToken == owner, !playbackExited, !loadFailed,
              !isPaused, !playbackDeadlineClock.isPaused, !scrubbing, pendingAdvance == nil else { return }
        cancelPostFrameResumeSeekWatchdog()
        pendingLibmpvResumeSeek = nil
        if hopToNextSource(reason: "resume seek did not settle", resumeOverride: target) {
            if target <= 5 { nudgeResume(to: target, allowShortResume: true) }
            return
        }
        // No accepted replacement: keep this episode/source and the exact requested origin
        // for Retry. Parking prevents a late old restart from playing behind the error overlay.
        midPlayFailureResume = target
        failedResumeSeekRetry = (owner, target)
        abandonedResumeRecovery = nil
        suppressedResumeFloor = max(suppressedResumeFloor ?? 0, target)
        lastReported = max(lastReported, target)
        hasStartedPlaying = false
        coordinator.player?.pause()
        loadErrorMsg = "This source could not reach your resume point. Retry or choose another source."
        presentTerminalLoadFailure()
    }

    private func seekAfterFirstFrame(to target: Double, actualPosition: Double, owner: PlayerLoadToken) {
        guard coordinator.player?.activeLoadToken == owner else { return }
        // A low tick or exit before the seek lands must not regress the stored resume.
        if let floor = DeferredResumeFloorPolicy.armedFloor(targetSeconds: target) {
            suppressedResumeFloor = max(suppressedResumeFloor ?? 0, floor)
            lastReported = max(lastReported, suppressedResumeFloor ?? floor)
        }
        if permitsDecoderResumeSeek {
            coordinator.player?.seekForResume(to: target)
            armPostFrameResumeSeekWatchdog(target: target)
        } else {
            reconcileUnavailableResume(target: target, actualPosition: actualPosition, owner: owner)
        }
    }

    private var permitsDecoderResumeSeek: Bool {
        DecoderResumeSeekabilityPolicy.permitsSeek(
            avPlayerActive: isAVPlayerActive, firstFrameRendered: hasStartedPlaying,
            runtimeSeekable: isSeekable
        )
    }

    private func reconcileUnavailableResume(target: Double, actualPosition: Double, owner: PlayerLoadToken) {
        guard let reconciliation = DeferredResumeSeekReconciliationPolicy.abandonment(
            targetSeconds: target, actualPositionSeconds: actualPosition, landingToleranceSeconds: 5,
            watchdogStillOwnsGeneration: coordinator.player?.activeLoadToken == owner
        ) else { return }
        pendingLibmpvResumeSeek = nil
        cancelPostFrameResumeSeekWatchdog()
        abandonedResumeRecovery = .init(owner: owner, decision: reconciliation)
        currentTime = reconciliation.presentationSeconds
        midPlayFailureResume = reconciliation.presentationSeconds
        suppressedResumeFloor = max(suppressedResumeFloor ?? 0, reconciliation.persistenceFloorSeconds)
        if let media = resumeMediaIdentity(for: owner) {
            retiredResumePersistenceFloor = .init(media: media, seconds: suppressedResumeFloor ?? reconciliation.persistenceFloorSeconds)
        }
        lastReported = max(lastReported, reconciliation.persistenceFloorSeconds)
        showEngineNotice("That resume point is unavailable for this source. Playing from the earliest available position.")
        if permitsDecoderResumeSeek {
            coordinator.player?.seekForResume(to: reconciliation.presentationSeconds + 0.1)
        }
    }

    /// Retire every part of a deferred-resume watchdog obligation together. Fresh-load and teardown paths call
    /// this too, so no old target or token can survive into another source generation.
    private func cancelPostFrameResumeSeekWatchdog() {
        postFrameResumeSeekWatchdog?.cancel()
        postFrameResumeSeekWatchdog = nil
        postFrameResumeSeekWatchdogTarget = nil
        postFrameResumeSeekWatchdogOwner = nil
    }

    private func retireAbandonedResumeForUserSeek() {
        repeatedBuffering.reset()
        if let owner = coordinator.player?.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        let pending = pendingResumeSurfaceTransfer
        let transferIsCurrent = pending.map { $0.context == resumeSurfaceContext(engine: $0.context.engine) } == true
        suppressedResumeFloor = DeferredResumeSeekReconciliationPolicy.floorAfterUserSeek(
            currentFloor: suppressedResumeFloor, abandonment: abandonedResumeRecovery,
            currentOwner: coordinator.player?.activeLoadToken ?? (transferIsCurrent ? pending?.retiring.owner : nil)
        )
        let mediaOwner = coordinator.player?.activeLoadToken ?? terminalRetiredAssetSanityOwner
        if retiredResumePersistenceFloor?.media == resumeMediaIdentity(for: mediaOwner),
           retiredResumePersistenceFloor != nil {
            suppressedResumeFloor = nil
        }
        retiredResumePersistenceFloor = nil
        abandonedResumeRecovery = nil
        pendingResumeSurfaceTransfer = nil
    }

    /// A user seek supersedes either phase of the deferred resume transaction.
    private func cancelPendingResumeForUserSeek() {
        repeatedBuffering.reset()
        if trackerResume != nil { trackerAttempt.cancel() }
        let oldTarget = pendingLibmpvResumeSeek ?? postFrameResumeSeekWatchdogTarget ?? deferredResumeAttempt.targetSeconds
        // The duration-polling phase can still be running before a deferred seek exists.
        // Retire it as well, or it can seek back to the launch offset after newer input.
        deferredResumeAttempt.invalidate()
        // A launch can be waiting for its first duration without having minted a deferred ticket.
        // User input owns the origin from now on; a later duration must not restore the old offset.
        appliedInitialResume = true
        retireAbandonedResumeForUserSeek()
        if oldTarget != nil { suppressedResumeFloor = nil }
        guard let oldTarget else { return }
        pendingLibmpvResumeSeek = nil
        if postFrameResumeSeekWatchdogTarget == oldTarget {
            cancelPostFrameResumeSeekWatchdog()
        }
    }

    private func handleDeferredResumeUserSeek(_ intent: DeferredResumeUserSeekPolicy.Intent) -> Bool {
        if trackerResume != nil { trackerAttempt.cancel() }
        watchedDwell.reset()
        let initialTarget = InitialResumeUserIntentPolicy.target(
            applied: appliedInitialResume,
            ownsRequest: assetSanityAttempt.owner.map { $0 == coordinator.player?.activeLoadToken } == true,
            requested: assetSanityRequestedResume, launch: resumeSeconds)
        let unsettled = (postFrameResumeSeekWatchdogOwner == coordinator.player?.activeLoadToken
            ? postFrameResumeSeekWatchdogTarget : nil) ?? deferredResumeAttempt.targetSeconds ?? initialTarget
        switch DeferredResumeUserSeekPolicy.decision(
            intent: intent,
            pendingTarget: pendingLibmpvResumeSeek ?? deferredResumeAttempt.targetSeconds
                ?? initialTarget,
            unsettledTarget: unsettled,
            firstFrameRendered: hasStartedPlaying, duration: duration
        ) {
        case .normal: return false
        case .ignore: return true
        case .deferred(let target):
            if let mpv = coordinator.player as? MPVMetalViewController {
                pendingMPVPreview.begin(owner: mpv.activeLoadToken)
            }
            deferredResumeAttempt.invalidate()
            appliedInitialResume = true
            retireAbandonedResumeForUserSeek()
            pendingLibmpvResumeSeek = target
            if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner {
                assetSanityRequestedResume = target
            }
            suppressedResumeFloor = nil
            currentTime = target; lastReported = target
            DiagnosticsLog.log("playback", "user seek updated deferred resume target=\(target)")
        case .absolute(let target):
            if let mpv = coordinator.player as? MPVMetalViewController {
                pendingMPVPreview.begin(owner: mpv.activeLoadToken)
            }
            cancelPendingResumeForUserSeek()
            if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner {
                assetSanityRequestedResume = target
            }
            suppressedResumeFloor = nil
            currentTime = target; lastReported = target
            coordinator.player?.seek(to: target)
        case .startAtBeginning:
            cancelPendingResumeForUserSeek()
            if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner {
                assetSanityRequestedResume = 0
            }
            suppressedResumeFloor = nil
            currentTime = 0; lastReported = 0
            // AVPlayer may already be remuxing from the old launch origin before first frame.
            // Its seek API safely retargets that pending mount; merely changing UI state cannot.
            if let av = coordinator.player as? AVPlayerEngineController { av.seek(to: 0) }
        }
        if let visible = currentSkip, !visible.contains(currentTime) { currentSkip = nil }
        return true
    }

    /// Watch for a hard stall after playback has started. Both a silent frozen surface and visible buffering
    /// need a bounded recovery owner. Buffering gets a longer allowance so an ordinary short network pause is
    /// not mistaken for a wedged player. Disabled for live, whose reconnect path owns recovery separately.
    private func startStallWatchdog() {
        repeatedBuffering.reset()
        stallWatchdog?.cancel()
        lastObservedTime = -1; stalledTicks = 0; stallStableProgressTicks = 0
        localNNTPStallRecovery.suspend()   // a fresh frame is not a fresh same-route retry budget
        stallWatchdog = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(
                    for: .seconds(PlayerMidPlaybackStallPolicy.pollIntervalSeconds)
                )
                guard !Task.isCancelled else { return }
                guard !playbackExited, !scrubbing, pendingAdvance == nil,
                      PlayerMidPlaybackStallPolicy.shouldObserve(
                    hasStartedPlaying: hasStartedPlaying,
                    isPaused: isPaused || playbackDeadlineClock.isPaused,
                    loadFailed: loadFailed,
                    isLive: isLive,
                    duration: duration,
                    buffering: buffering,
                    deferredResumeInFlight: postFrameResumeSeekWatchdogTarget != nil
                        && postFrameResumeSeekWatchdogOwner == coordinator.player?.activeLoadToken
                ) else {
                    repeatedBuffering.reset()
                    lastObservedTime = -1
                    stalledTicks = 0
                    stallStableProgressTicks = 0
                    localNNTPStallRecovery.suspend()
                    continue
                }
                if LocalNNTPBufferPolicy.isLocalNNTP(curURL ?? url),
                   let mpv = coordinator.player as? MPVMetalViewController,
                   let owner = mpv.activeLoadToken {
                    let action = localNNTPStallRecovery.observe(
                        owner: owner, sample: mpv.localNNTPPlaybackSample(owner: owner),
                        now: ProcessInfo.processInfo.systemUptime)
                    if action != .generalWatchdog {
                        lastObservedTime = -1; stalledTicks = 0; stallStableProgressTicks = 0
                        switch action {
                        case .reload:
                            DiagnosticsLog.log("player", "local NNTP: sustained empty-cache freeze; one same-source retry")
                            recoverFromStall(localNNTPStarvation: true)
                        case .failover:
                            recoverFromLocalNNTPStarvation(owner: owner)
                        case .wait, .generalWatchdog:
                            break
                        }
                        continue
                    }
                } else {
                    localNNTPStallRecovery.suspend()
                }
                if recoverFromRepeatedBufferingIfNeeded() {
                    lastObservedTime = -1
                    stalledTicks = 0
                    stallStableProgressTicks = 0
                    continue
                }
                if lastObservedTime < 0 {
                    stalledTicks = 0
                    stallStableProgressTicks = 0
                } else if abs(currentTime - lastObservedTime) < 0.25 {
                    stallStableProgressTicks = 0
                    stalledTicks += 1
                    if stalledTicks >= PlayerMidPlaybackStallPolicy.recoveryTickThreshold(
                        buffering: buffering
                    ) {
                        stalledTicks = 0
                        recoverFromStall()
                    }
                } else {
                    stalledTicks = 0
                    stallStableProgressTicks += 1
                    if PlayerMidPlaybackStallPolicy.shouldResetRecoveryBudget(
                        recoveries: stallRecoveries,
                        stableProgressTicks: stallStableProgressTicks
                    ) {
                        stallRecoveries = 0
                        stallStableProgressTicks = 0
                    }
                }
                lastObservedTime = currentTime
            }
        }
    }

    /// A trickle of frames can reset every consecutive-freeze timer.
    private func recoverFromRepeatedBufferingIfNeeded() -> Bool {
        let mediaURL = curURL ?? url
        guard !isTrailer, !curIsTorrent, !castOwnsPlayback, downloadedPlayback == nil,
              !watchPartySleepHold, watchPartyPanelModel?.connected != true,
              !switchingEpisode, !hasUncommittedIssuedMedia, pendingLibmpvResumeSeek == nil,
              panel == nil, !touchOptionsVisible, !skipDBPreviewing, !skipEditActive,
              duration - currentTime > 8,
              ["http", "https"].contains(mediaURL.scheme?.lowercased() ?? ""),
              !LocalNNTPBufferPolicy.isLocalNNTP(mediaURL),
              let owner = (coordinator.player as? MPVMetalViewController)?.activeLoadToken,
              repeatedBufferingNoticeOwner != owner else {
            repeatedBuffering.reset()
            return false
        }
        guard repeatedBuffering.observe(owner: owner, now: ProcessInfo.processInfo.systemUptime,
                                         position: currentTime, rate: speed, buffering: buffering),
              currentStream != nil, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return false }
        DiagnosticsLog.log("player", "source repeatedly buffered with very little playback progress")
        if !currentPickWasExplicit, seriesStickyKey != nil, BadSourceAutoRetrySetting.isEnabled(),
           hopToNextSource(reason: "repeated buffering") { return true }
        // A manually chosen source can still recover. Never stop it just for a slow link.
        repeatedBufferingNoticeOwner = owner
        showEngineNotice("This source keeps buffering. Try another in Sources.")
        return false
    }

    /// The view survives source, episode, foreground, and engine transitions while AVPlayer replaces its
    /// item underneath it. Re-arm the observed item generation only at the accepted first-frame commit for
    /// the active load token. A late time tick from the retired item must leave the current watchdog owner
    /// untouched, otherwise a later real stall would be retained forever as an ownership mismatch.
    private func rearmAVStallWatchdogItemGenerationIfOwned(by loadToken: PlayerLoadToken) {
        guard let avPlayer = coordinator.player as? AVPlayerEngineController else {
            avStallWatchdogItemGeneration = nil
            return
        }
        guard PlayerLoadProvenanceState.accepts(
            callbackToken: loadToken,
            activeToken: avPlayer.activeLoadToken
        ) else { return }
        avStallWatchdogItemGeneration = avPlayer.currentItemGeneration
    }

    /// A same-token AVPlayer item replacement bypasses `loadIntoPlayer`, so the standard load timeout has
    /// already been cancelled by the old item's first frame. This exact-owner deadline is the replacement
    /// item's only first-frame backstop. It cannot fire for a later item because both token and item generation
    /// must still match before it reuses the existing source-hop/terminal path.
    private func armAVReplacementFirstFrameDeadline(_ avPlayer: AVPlayerEngineController) {
        guard let loadToken = avPlayer.activeLoadToken else { return }
        let owner = AVReplacementFirstFrameOwner(
            loadToken: loadToken,
            itemGeneration: avPlayer.currentItemGeneration
        )
        avReplacementFirstFrameDeadlineTask?.cancel()
        avReplacementFirstFrameOwner = owner
        avReplacementFirstFrameDeadlineTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(avReplacementFirstFrameDeadlineSeconds))
            guard !Task.isCancelled,
                  avReplacementFirstFrameOwner == owner,
                  !playbackExited,
                  !hasStartedPlaying,
                  !isPaused,
                  let activeAVPlayer = coordinator.player as? AVPlayerEngineController,
                  activeAVPlayer.activeLoadToken == owner.loadToken,
                  activeAVPlayer.currentItemGeneration == owner.itemGeneration else { return }
            avReplacementFirstFrameOwner = nil
            avReplacementFirstFrameDeadlineTask = nil
            DiagnosticsLog.log(
                "player",
                "AVPlayer replacement first-frame deadline expired generation=\(owner.itemGeneration)"
            )
            if !hopToNextSource(reason: "AVPlayer replacement produced no frame", resumeOverride: currentTime) {
                loadErrorMsg = "Playback did not resume after recovering this source."
                presentTerminalLoadFailure()
            }
        }
    }

    /// A late tick can only retire a replacement deadline if it belongs to the replacement's active token and
    /// item generation. Leaving a new owner's deadline armed is safer than cancelling the wrong transaction.
    private func cancelAVReplacementFirstFrameDeadlineIfOwned(by loadToken: PlayerLoadToken) {
        guard let owner = avReplacementFirstFrameOwner,
              owner.loadToken == loadToken,
              let activeAVPlayer = coordinator.player as? AVPlayerEngineController,
              activeAVPlayer.activeLoadToken == owner.loadToken,
              activeAVPlayer.currentItemGeneration == owner.itemGeneration else { return }
        avReplacementFirstFrameDeadlineTask?.cancel()
        avReplacementFirstFrameDeadlineTask = nil
        avReplacementFirstFrameOwner = nil
    }

    /// A deliberate pause is a viewer-owned frozen playhead, not a failed replacement. Keep the exact owner
    /// but suspend its wall clock; the matching play transition below gives the same item a full bounded window.
    private func suspendAVReplacementFirstFrameDeadline() {
        guard avReplacementFirstFrameOwner != nil else { return }
        avReplacementFirstFrameDeadlineTask?.cancel()
        avReplacementFirstFrameDeadlineTask = nil
    }

    private func resumeAVReplacementFirstFrameDeadlineIfOwned() {
        guard !hasStartedPlaying,
              let owner = avReplacementFirstFrameOwner,
              let activeAVPlayer = coordinator.player as? AVPlayerEngineController,
              activeAVPlayer.activeLoadToken == owner.loadToken,
              activeAVPlayer.currentItemGeneration == owner.itemGeneration else { return }
        armAVReplacementFirstFrameDeadline(activeAVPlayer)
    }

    /// A second proven empty-cache freeze after the one local retry goes directly to the existing
    /// bounded source-hop path. Keep the current episode and exact resume calculation owned there.
    private func recoverFromLocalNNTPStarvation(owner: PlayerLoadToken) {
        guard !playbackExited, !isPaused, !playbackDeadlineClock.isPaused, !scrubbing,
              pendingAdvance == nil, hasStartedPlaying, !loadFailed,
              coordinator.player?.activeLoadToken == owner,
              LocalNNTPBufferPolicy.isLocalNNTP(curURL ?? url) else { return }
        let resume = retryResumeTarget()
        DiagnosticsLog.log("player", "local NNTP: empty-cache freeze repeated after retry; failing over")
        if hopToNextSource(reason: "local NNTP repeated starvation", resumeOverride: resume) {
            // The shared source-switch path normally ignores the first five seconds. This recovery
            // must not replay even that short opening when it is the exact frozen position.
            if resume > 0, resume <= 5 { nudgeResume(to: resume, allowShortResume: true) }
            return
        }
        loadErrorMsg = "Playback kept buffering on this source."
        presentTerminalLoadFailure()
    }

    private func recoverFromStall(localNNTPStarvation: Bool = false) {
        guard !playbackExited, !isPaused, !playbackDeadlineClock.isPaused, !scrubbing,
              pendingAdvance == nil, hasStartedPlaying, !loadFailed else { return }
        #if os(iOS) || os(macOS)
        if let avPlayer = coordinator.player as? AVPlayerEngineController {
            let expectedGeneration = avStallWatchdogItemGeneration ?? avPlayer.currentItemGeneration
            avStallWatchdogItemGeneration = expectedGeneration
            switch avPlayer.recoverFreshItemForProvenSurfaceStall(
                expectedItemGeneration: expectedGeneration,
                surfaceStalled: true
            ) {
            case .retain(let reason):
                // Ordinary AVPlayer rebuffering and a first frozen sample are not an authorization to reload
                // the source. The engine owns the producer evidence and keeps the existing item alive.
                DiagnosticsLog.log("player", "AVPlayer stall retained reason=\(String(describing: reason)) generation=\(expectedGeneration)")
                return
            case .replaceFreshItem:
                avStallWatchdogItemGeneration = avPlayer.currentItemGeneration
                buffering = true
                hasStartedPlaying = false
                firstFrameRenderedAt = nil
                appliedAutoTracks = true
                armAVReplacementFirstFrameDeadline(avPlayer)
                DiagnosticsLog.log("player", "AVPlayer proven surface stall replaced fresh item generation=\(avPlayer.currentItemGeneration)")
                return
            case .terminal(let proof):
                DiagnosticsLog.log("player", "AVPlayer stall terminal proof=\(String(describing: proof))")
                if !hopToNextSource(reason: "AVPlayer terminal stall", resumeOverride: currentTime) {
                    loadErrorMsg = "Playback stopped on this source."
                    presentTerminalLoadFailure()
                }
                return
            }
        }
        #endif
        let audioRecoveryOwner = coordinator.player?.activeLoadToken
        let recoveryToken = coordinator.player is AVPlayerEngineController
            ? coordinator.player?.activeLoadToken : nil
        srcProbe("recoverFromStall ENTER (mid-play freeze) stallRecoveries=\(stallRecoveries)/3 at pos=\(String(format: "%.1f", currentTime))s")
        guard stallRecoveries < 3 else {
            if localNNTPStarvation, let owner = coordinator.player?.activeLoadToken {
                recoverFromLocalNNTPStarvation(owner: owner)
                return
            }
            // Repeated stalls on one source: hop to another at the current position, falling back to
            // the error overlay once candidates run out.
            srcProbe("recoverFromStall -> stall budget exhausted, trying hopToNextSource")
            if hopToNextSource(reason: "stall budget exhausted") { return }
            loadErrorMsg = "Playback kept stalling on this source."
            srcProbe("OVERLAY SET: stall budget exhausted, no untried source -> loadFailed msg=\(loadErrorMsg)")
            presentTerminalLoadFailure()
            return
        }
        stallRecoveries += 1
        stallStableProgressTicks = 0
        reconnectMsg = "Recovering…"
        srcProbe("OVERLAY SET (spinner): recoverFromStall reconnect='Recovering…' reload-in-place (NOT error)")
        withAnimation { reconnecting = true }
        // Resume where it froze: reload in place, the seek lands once duration is known again.
        let resume = retryResumeTarget()
        appliedSize = false; hasStartedPlaying = false; isSeekable = true; buffering = true
        // The stalled mount already had a first frame; this reload earns its own. Without clearing it,
        // elapsedSinceFirstFrame (the playback-diagnostics receipt) keeps measuring from the ORIGINAL,
        // now-stale first frame across the reload instead of the fresh one this recovery is about to render.
        firstFrameRenderedAt = nil; pendingLibmpvResumeSeek = nil   // fresh mount: no deferred resume seek from the outgoing mount
        cancelPostFrameResumeSeekWatchdog()
        curURL = liveMountURL()   // self-heal a drifted embedded-server port before replaying the mount
        let issuedToken = loadIntoPlayer(
            curURL ?? url, headers: curHeaders, live: isLive,
            reusing: recoveryToken, resumeOrigin: resume, preservingAbandonedResume: true,
            audioRecoveryOwner: audioRecoveryOwner
        )
        if issuedToken == nil, localNNTPStarvation {
            // A refused local retry must not leave a cleared first-frame flag and an ownerless spinner.
            if !hopToNextSource(reason: "local NNTP retry rejected", resumeOverride: resume) {
                loadErrorMsg = "Playback could not recover this source."
                presentTerminalLoadFailure()
            } else if resume > 0, resume <= 5 {
                nudgeResume(to: resume, allowShortResume: true)
            }
            return
        }
        if issuedToken != nil { startLoadTimeout() }
        if issuedToken != nil, resume > 5 || (localNNTPStarvation && resume > 0) {
            nudgeResume(to: resume, allowShortResume: localNNTPStarvation)
        }
    }

    #if os(iOS) || os(macOS)
    /// Show a small transient notice over the video (engine demotion messages), auto-hidden after ~4s.
    private func showEngineNotice(_ text: String) {
        withAnimation { engineNotice = text }
        engineNoticeTask?.cancel()
        engineNoticeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation { engineNotice = nil }
        }
    }

    /// Demote the active AVFoundation engine to libmpv IN PLACE, re-loading the SAME stream URL. Flipping
    /// `avEngineFailed` re-renders `playerSurface` to the mpv surface on the SAME view, which re-loads
    /// `initialPlayback` from scratch. This does NOT touch `sourceHops` and never calls `hopToNextSource`, so
    /// it is not a failover attempt and the "trying another source" overlay never appears.
    /// `silent` suppresses the DV notice: the no-frame
    /// start watchdog demotes silently, while a genuine mid-play decode failure keeps the informative notice.
    private func demoteAVPlayerToMPV(silent: Bool) {
        // Consume the one-shot dead-input evidence FIRST, so it can never leak into a later demote.
        // See `demoteFollowedDeadInput`.
        let followedDeadInput = demoteFollowedDeadInput
        demoteFollowedDeadInput = false
        srcProbe("demoteAVPlayerToMPV (AVPlayer -> libmpv, SAME url, silent=\(silent), NOT a hop)")
        guard let retiringAVPlayer = coordinator.player as? AVPlayerEngineController else { return }
        let airPlayFailed = startingAirPlayVideo
        airPlayAttempt = nil
        if let owner = retiringAVPlayer.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        resumeRetryGeneration &+= 1
        if let owner = retiringAVPlayer.activeLoadToken {
            engineSurfaceTransfer = .init(retiringOwner: owner, context: resumeSurfaceContext(engine: .libmpv))
        }
        let reissueEpisodeGeneration = episodeSwitchGeneration
        let reissueSourceGeneration = sourceSwitchGeneration
        let reissueMediaGeneration = resumeRetryGeneration
        if !hasStartedPlaying {
            directAVNoFrameRecovery = DirectAVNoFrameRecovery(
                url: curURL ?? url,
                episodeGeneration: reissueEpisodeGeneration,
                sourceGeneration: reissueSourceGeneration,
                resumeGeneration: reissueMediaGeneration,
                attemptID: UUID().uuidString,
                mpvLoadToken: nil)
        }
        let directFallbackAttempt = directAVNoFrameRecovery?.attemptID
        avStartWatchdog?.cancel(); avStartWatchdog = nil
        // This timer belongs to the retiring AV load token.  It must not fire while teardown is proving the
        // old producer quiescent and misclassify the replacement MPV mount as a third attempt.
        loadTimeout?.cancel(); loadTimeout = nil
        let engineRequestedResume =
            retiringAVPlayer.pendingRequestedSourcePositionSeconds.map { local in
                retiringAVPlayer.multipartPlayback?.position(local) ?? local
            }
        // Real DV-profile evidence from the outgoing AVPlayer's own remux parse (#148), captured for the
        // SAME reason as engineRequestedResume above: stop() below tears the remux session down, so this
        // MUST read before it. Feeds the fresh mpv mount's pre-probe colour fallback via the Coordinator
        // (MPVMetalPlayerView.makeController copies it onto the new controller).
        coordinator.dolbyVisionFallbackInfo =
            retiringAVPlayer.dolbyVisionFallbackInfo
        pendingAudioReapply = captureSelectedAudioChoice()
        // The new player can fail before it publishes tracks. Preserve a
        // queued choice, including Off, until a player can actually apply it.
        if !airPlayFailed || !userPickedSubtitle || pendingSubtitleReapply == nil {
            pendingSubtitleReapply = userPickedSubtitle ? captureSubtitleChoice() : nil
        }
        // Engine of origin for the `avDemotedAt` grace (W2-A item 3a; tvOS twin in TVPlayerView). Captured
        // BEFORE stop() clears the engine's active token: this is the exact load the grace exists to swallow.
        demotedEngineLoadToken = retiringAVPlayer.activeLoadToken
        // The AV-to-mpv handoff tears down the mounted transport. A prewarmed next episode can retain a lease
        // tied to that retiring owner, so invalidate it before the replacement surface is allowed to mount.
        invalidatePreparedEpisode(reason: "AV-to-mpv handoff")
        // Capture recovery authority BEFORE stop clears the retiring token. A deliberate seek retires the
        // abandonment in its input handler; an engine's old automatic resume transaction cannot revive it.
        let resume: Double
        if let engineRequestedResume, abandonedResumeRecovery?.owner != retiringAVPlayer.activeLoadToken {
            if retiredResumePersistenceFloor == nil { suppressedResumeFloor = nil }
            resume = engineRequestedResume
        } else {
            resume = retryResumeTarget()
        }
        prepareResumeSurfaceTransfer(engine: .libmpv, origin: resume)
        avSurfaceResumeOrigin = resume
        let quiescence = retiringAVPlayer.stopForMPVFallback()
        clearCachedAudioOutputTruth()
        let handoff = AVToMPVHandoff(
            url: curURL ?? url,
            episodeGeneration: reissueEpisodeGeneration,
            sourceGeneration: reissueSourceGeneration,
            resumeGeneration: reissueMediaGeneration
        )
        avToMPVHandoff = handoff
        avToMPVHandoffTask?.cancel()
        avToMPVHandoffTask = Task { @MainActor in
            let quiescent = await quiescence.wait(timeout: .seconds(2))
            guard !Task.isCancelled,
                  avToMPVHandoff == handoff,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url) else { return }
            guard VortXRemuxHandoffPolicy.canMountMPV(
                routeStillCurrent: true,
                producerQuiescent: quiescent
            ) else {
                avToMPVHandoff = nil
                avToMPVHandoffBlocked = true
                loadErrorMsg = "Playback cleanup did not complete. Try another source."
                presentTerminalLoadFailure()
                return
            }
            // The replacement view receives the live tuple before controller creation; only then may MPV own
            // a new load token and its first-frame watchdog.
            appliedSize = false; appliedVolume = false; hasStartedPlaying = false; isSeekable = true
            buffering = true; loadFailed = false; loadErrorMsg = ""
            firstFrameRenderedAt = nil; pendingLibmpvResumeSeek = nil
            cancelPostFrameResumeSeekWatchdog()
            invalidateSubtitlePresentationForReplacement()
            subtitleLoadingURL = nil
            srcProbeLoadStart = Date()
            bufferGraceUsed = 0; lastBufferedAtWatchdog = -1; bufferedTime = 0
            avToMPVHandoff = nil
            RecentPlayback.shared.record(.load, screen: playbackGateToken)
            avEngineFailed = true
            avDemotedAt = Date()
            if airPlayFailed {
                showEngineNotice(String(localized: "AirPlay video could not start. Continuing in VortX Player."))
            } else if !silent, StreamRanking.isDolbyVision(curHint ?? "") {
                showEngineNotice("Source tagged Dolby Vision. Switching to VortX Player.")
            }
            let mounted = await awaitReplacementMPVMount(for: handoff)
            guard !Task.isCancelled,
                  !playbackExited,
                  avToMPVHandoff == nil,
                  !avToMPVHandoffBlocked,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url),
                  let mounted,
                  coordinator.player === mounted.controller,
                  mounted.controller.activeLoadToken == mounted.token else { return }
            let mpv = mounted.controller
            let token = mounted.token
            adoptResumeSurfaceIfCurrent(loadToken: token)
            // The selected rate is live SwiftUI state. Apply it only after this exact handoff has admitted
            // its mounted controller and token, before any watchdog or resume work can advance the new mount.
            mpv.setSpeed(speed)
            if let recovery = directAVNoFrameRecovery,
               recovery.url == handoff.url,
               recovery.episodeGeneration == handoff.episodeGeneration,
               recovery.sourceGeneration == handoff.sourceGeneration,
               recovery.resumeGeneration == handoff.resumeGeneration {
                directAVNoFrameRecovery = DirectAVNoFrameRecovery(
                    url: recovery.url,
                    episodeGeneration: recovery.episodeGeneration,
                    sourceGeneration: recovery.sourceGeneration,
                    resumeGeneration: recovery.resumeGeneration,
                    attemptID: recovery.attemptID,
                    mpvLoadToken: token)
            }
            DiagnosticsLog.log(
                "playback",
                "fallback attempt=\(directFallbackAttempt ?? "mid-play") stage=mpv-load outcome=issued")
            if followedDeadInput {
                startLoadTimeout(seconds: avPostDemoteStartTimeoutSeconds)
            } else {
                startLoadTimeout()
            }
            if resume > 5 { nudgeResume(to: resume) }
        }
    }

    private func awaitReplacementMPVMount(
        for handoff: AVToMPVHandoff
    ) async -> (controller: MPVMetalViewController, token: PlayerLoadToken)? {
        let deadline = ContinuousClock.now + .seconds(2)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            guard !playbackExited,
                  avToMPVHandoff == nil,
                  !avToMPVHandoffBlocked,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url) else { return nil }
            if let controller = coordinator.player as? MPVMetalViewController,
               let token = controller.activeLoadToken {
                return (controller, token)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        avToMPVHandoffBlocked = true
        loadErrorMsg = "The replacement player did not start."
        presentTerminalLoadFailure()
        return nil
    }

    /// Retire every AV remux producer before the Aether surface can open the same source.
    /// Uses the same bounded receipt and black-surface barrier as the existing MPV handoff.
    private func switchAVPlayerToAether() {
        #if VORTX_AETHER_ENGINE
        guard aetherEngineSwitchReady,
              let retiring = coordinator.player as? AVPlayerEngineController,
              let retiringOwner = retiring.activeLoadToken else { return }
        adoptResumeSurfaceIfCurrent(loadToken: retiringOwner)
        pendingAudioReapply = captureSelectedAudioChoice()
        pendingSubtitleReapply = userPickedSubtitle ? captureSubtitleChoice() : nil
        resumeRetryGeneration &+= 1
        let handoff = AVToMPVHandoff(
            url: curURL ?? url,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            resumeGeneration: resumeRetryGeneration
        )
        let resume = retryResumeTarget()
        engineSurfaceTransfer = .init(retiringOwner: retiringOwner, context: resumeSurfaceContext(engine: .libmpv))
        prepareResumeSurfaceTransfer(engine: .libmpv, origin: resume)
        demotedEngineLoadToken = retiringOwner
        invalidatePreparedEpisode(reason: "AV-to-Aether handoff")
        directAVNoFrameRecovery = nil
        avStartWatchdog?.cancel(); avStartWatchdog = nil
        loadTimeout?.cancel(); loadTimeout = nil
        cancelPostFrameResumeSeekWatchdog()
        let quiescence = retiring.stopForMPVFallback()
        clearCachedAudioOutputTruth()
        avToMPVHandoff = handoff
        avToMPVHandoffTask?.cancel()
        avToMPVHandoffTask = Task { @MainActor in
            let quiescent = await quiescence.wait(timeout: .seconds(2))
            guard !Task.isCancelled, pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia, !playbackExited,
                  avToMPVHandoff == handoff,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url) else { return }
            guard VortXRemuxHandoffPolicy.canMountMPV(routeStillCurrent: true, producerQuiescent: quiescent),
                  canUseAetherEngine, !nativeDebridFreshLinkRecovery.freshLinkInFlight,
                  !reconnecting, autoRetryTask == nil else {
                avToMPVHandoff = nil
                avToMPVHandoffBlocked = true
                loadErrorMsg = "Playback could not switch safely. Try another source."
                presentTerminalLoadFailure()
                return
            }
            // Supply the active source and origin before releasing the black-surface barrier.
            engineSurfaceURLOverride = handoff.url
            engineSurfaceHeadersOverride = curHeaders
            engineSurfaceUsesActiveTuple = true
            avSurfaceResumeOrigin = resume
            appliedSize = false; appliedVolume = false; appliedAutoTracks = false
            isSeekable = true; loadFailed = false
            srcProbeLoadStart = Date()
            addedSubURLs = []; addedPooledIDs = []
            invalidateSubtitlePresentationForReplacement()
            subtitleLoadingURL = nil
            hasStartedPlaying = false; buffering = true; loadErrorMsg = ""
            firstFrameRenderedAt = nil; pendingLibmpvResumeSeek = nil
            bufferGraceUsed = 0; lastBufferedAtWatchdog = -1; bufferedTime = 0
            avDemotedAt = Date()
            RecentPlayback.shared.record(.load, screen: playbackGateToken)
            aetherLatch = true
            aetherEngineFailed = false
            engineLatch = false
            manualEngineAVPlayer = nil
            avEngineFailed = false
            avToMPVHandoff = nil
            let mounted = await awaitReplacementAetherMount(for: handoff)
            guard !Task.isCancelled, pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia, !playbackExited, useAetherEngine,
                  avToMPVHandoff == nil, !avToMPVHandoffBlocked,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url),
                  let mounted, coordinator.player === mounted.controller,
                  mounted.controller.activeLoadToken == mounted.token,
                  mounted.token != retiringOwner else { return }
            adoptResumeSurfaceIfCurrent(loadToken: mounted.token)
            mounted.controller.setSpeed(speed)
            startLoadTimeout()
            // Aether consumes the captured origin at mount; no duplicate post-mount seek.
        }
        #endif
    }

    #if VORTX_AETHER_ENGINE
    private func awaitReplacementAetherMount(
        for handoff: AVToMPVHandoff
    ) async -> (controller: AetherEngineController, token: PlayerLoadToken)? {
        let deadline = ContinuousClock.now + .seconds(2)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            guard !playbackExited, pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia, useAetherEngine,
                  avToMPVHandoff == nil, !avToMPVHandoffBlocked,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url) else { return nil }
            if let controller = coordinator.player as? AetherEngineController,
               let token = controller.activeLoadToken {
                return (controller, token)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        // Cancellation can end the polling loop during its sleep. A stale task
        // must not publish a timeout into a newer source, route or exited player.
        guard !Task.isCancelled, pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia, !playbackExited, useAetherEngine,
              avToMPVHandoff == nil, !avToMPVHandoffBlocked,
              handoff.episodeGeneration == episodeSwitchGeneration,
              handoff.sourceGeneration == sourceSwitchGeneration,
              handoff.resumeGeneration == resumeRetryGeneration,
              handoff.url == (curURL ?? url) else { return nil }
        avToMPVHandoffBlocked = true
        loadErrorMsg = "The replacement player did not start."
        presentTerminalLoadFailure()
        return nil
    }
    #endif

    /// User-invoked mid-title engine swap (P3, #76). Generalizes `demoteAVPlayerToMPV` into a bidirectional,
    /// user-driven switch: tears the live engine down synchronously (straddle invariant) BEFORE flipping the
    /// manual override so `playerSurface` re-renders the other engine on the SAME view, carries the live
    /// position, and re-arms the one-shot latches so tracks / size / resume re-apply on the fresh mount. Speed
    /// and subtitle sync are re-applied once the new engine's controller mounts. Track choices re-derive from
    /// `TrackPreferences` via the automatic trackList -> `TrackSelector` flow (engine id spaces differ by
    /// design; matching is by lang/title). No-op when already on the requested engine.
    private func switchPlayerEngine(
        toAVPlayer: Bool,
        preservingNativeDebridRecoveryGeneration: Bool = false,
        toAether: Bool = false,
        forAirPlay: Bool = false
    ) {
        guard avToMPVHandoff == nil, !avToMPVHandoffBlocked else { close(); return }
        if toAether {
            if isAetherEngineActive { close(); return }
            // Recheck at activation: availability/source ownership may have changed since row creation.
            guard !toAVPlayer, aetherEngineSwitchReady else { close(); return }
        }
        if skipDBPreviewing, pendingAdvance == nil { stopSkipDBPreview() }
        // Re-validate against the ACTIVE source before committing: the picker row is gated by
        // canUseAVPlayerEngine, but stand down defensively if the active stream can't play on AVPlayer (a
        // non-DV MKV, or a mid-session switch to a torrent) so we never feed a dead URL into AVPlayer.
        if toAVPlayer, !canUseAVPlayerEngine {
            showEngineNotice("This source can only play on the built-in (libmpv) engine.")
            close(); return
        }
        if nativeDebridFreshLinkRecovery.freshLinkInFlight {
            _ = nativeDebridFreshLinkRecovery.joinEngineSwitch(toAVPlayer)
            close()
            return
        }
        // AetherEngine -> VortX Player is the same in-place replay its failure path uses; AetherEngine ->
        // AVPlayer takes the ordinary switch below (the manual pick retires the AetherEngine latch).
        if !toAVPlayer, !toAether, isAetherEngineActive {
            demoteAetherToMPV(reason: "viewer picked VortX Player", notify: false)
            close()
            return
        }
        guard toAether || toAVPlayer != isAVPlayerActive else { close(); return }
        if let owner = coordinator.player?.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        if (reconnecting || autoRetryTask != nil),
           recoverCurrentNativeDebridLink(reason: "engine switch", requestedEngine: toAVPlayer) {
            close()
            return
        }
        // Resolve a stale provider URL (or join its current refresh) BEFORE the physical AV→MPV handoff.
        // Otherwise the direct demotion bypasses fresh-link recovery and loads the same failed transport.
        if toAether, coordinator.player is AVPlayerEngineController {
            switchAVPlayerToAether()
            close()
            return
        }
        if !toAVPlayer, !toAether, coordinator.player is AVPlayerEngineController {
            demoteAVPlayerToMPV(silent: true)
            close()
            return
        }
        srcProbe("user engine switch -> \(toAether ? "AetherEngine" : (toAVPlayer ? "AVPlayer" : "libmpv")) (mid-title, carry position)")
        if !preservingNativeDebridRecoveryGeneration { resumeRetryGeneration &+= 1 }
        if let retiringOwner = coordinator.player?.activeLoadToken {
            engineSurfaceTransfer = .init(retiringOwner: retiringOwner,
                context: resumeSurfaceContext(engine: toAVPlayer ? .avPlayer : .libmpv))
        }
        let reissueEpisodeGeneration = episodeSwitchGeneration
        let reissueMediaGeneration = resumeRetryGeneration
        let reissuePendingVideoID = pendingAdvance?.meta.videoId
        avStartWatchdog?.cancel(); avStartWatchdog = nil
        let resume = retryResumeTarget()
        // Whether the AVPlayer mount we're switching INTO will be the forward-only DV remux: it can't honor a
        // resume seek, so it starts at 0. Capture the real position as a save floor (mirrors tvOS maybeResume)
        // so the periodic / exit saves don't regress the account resume below where the viewer actually was.
        let targetIsRemux = toAVPlayer && (activeAVPlayerWouldRemux || activeAVPlayerWouldPlainRemux)
        // Preserve an explicit in-session subtitle pick across the switch (mandated check 8): capture it NOW,
        // before the reset below, so the new engine re-applies it instead of the preference-derived auto pick.
        pendingSubtitleReapply = userPickedSubtitle ? captureSubtitleChoice() : nil
        pendingAudioReapply = captureSelectedAudioChoice()
        // Engine of origin for the grace below (W2-A item 3a). Captured before stop() clears it, for WHICHEVER
        // engine is outgoing here: a stale token from an earlier demote would make the grace treat this switch's
        // own stale error as "from the incoming engine" and stop swallowing it.
        demotedEngineLoadToken = coordinator.player?.activeLoadToken
        prepareResumeSurfaceTransfer(engine: toAVPlayer ? .avPlayer : .libmpv, origin: resume)
        coordinator.player?.stop()          // straddle invariant: old engine fully down before the surface swap
        nextVideo.didLoad(nil)
        finalTransportFallback.clear()
        clearCachedAudioOutputTruth()
        engineSurfaceURLOverride = curURL ?? url
        engineSurfaceHeadersOverride = curHeaders
        engineSurfaceUsesActiveTuple = true
        avSurfaceResumeOrigin = resume
        RecentPlayback.shared.record(.load, screen: playbackGateToken)
        aetherLatch = toAether
        if toAether {
            aetherEngineFailed = false
            // An Aether failure must uncover libmpv, not the outgoing AV route.
            engineLatch = false
        }
        manualEngineAVPlayer = toAether ? nil : toAVPlayer
        avEngineFailed = false              // a manual pick gets a fresh chance even after a prior demote
        avDemotedAt = Date()               // grace window swallows a stale event from the outgoing engine
        // Treat the new mount as a fresh load (mirrors demoteAVPlayerToMPV). The new engine loads no external
        // subtitles yet, so drop the added-set tracking so the picker is honest and reapply can re-add cleanly.
        appliedSize = false; appliedVolume = false; appliedAutoTracks = false
        addedSubURLs = []; addedPooledIDs = []
        invalidateSubtitlePresentationForReplacement()
        subtitleLoadingURL = nil   // self-heal: an in-flight subtitle load died with the old engine; a stranded latch would gate every later pick
        hasStartedPlaying = false; isSeekable = true
        buffering = true; loadFailed = false; loadErrorMsg = ""
        // Mirrors demoteAVPlayerToMPV: the outgoing engine's first frame belongs to a mount this session is
        // leaving, so elapsedSinceFirstFrame must not keep measuring from it once the new engine mounts.
        firstFrameRenderedAt = nil; pendingLibmpvResumeSeek = nil   // fresh mount: no deferred resume seek from the outgoing mount
        cancelPostFrameResumeSeekWatchdog()
        srcProbeLoadStart = Date()
        startLoadTimeout()
        if toAVPlayer { startAVStartWatchdog() }   // arm the AV no-frame demote on the new mount
        if pendingResumeSurfaceTransfer == nil, retiredResumePersistenceFloor == nil { suppressedResumeFloor = nil }
        // Remux and Aether targets consume the origin before their initial load. Native AVPlayer and
        // libmpv still need their ordinary post-mount seek.
        if forAirPlay {
            airPlayAttempt = (episodeSwitchGeneration, sourceSwitchGeneration, resumeRetryGeneration)
            if !isLive, resume > 0 { nudgeResume(to: resume, allowShortResume: true) }
        } else if resume > 5, !targetIsRemux, !toAether { nudgeResume(to: resume) }
        // Ordinary replacements already mount the active tuple. Only a pending episode needs an explicit
        // issued load to rebind its pending-token transaction to the newly constructed controller.
        if let cu = curURL, pendingAdvance?.issued == true {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                guard (toAether ? useAetherEngine : (!useAetherEngine && manualEngineAVPlayer == toAVPlayer)), !Task.isCancelled, curURL == cu,
                      reissueEpisodeGeneration == episodeSwitchGeneration,
                      reissueMediaGeneration == resumeRetryGeneration,
                      reissuePendingVideoID == pendingAdvance?.meta.videoId else { return }
                loadIntoPlayer(cu, headers: curHeaders, live: isLive, resumeOrigin: resume,
                               preservingAbandonedResume: true)
            }
        }
        // Re-apply speed once the new engine's controller is mounted (next render).
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard (toAether ? useAetherEngine : (!useAetherEngine && manualEngineAVPlayer == toAVPlayer)), !Task.isCancelled,
                  reissueEpisodeGeneration == episodeSwitchGeneration,
                  reissueMediaGeneration == resumeRetryGeneration,
                  reissuePendingVideoID == pendingAdvance?.meta.videoId else { return }
            if abs(speed - 1.0) > 0.01 { coordinator.player?.setSpeed(speed) }
        }
        close()   // dismiss the settings sheet so the video is visible during the swap
    }

    /// AetherEngine could not open or keep playing this source: replay the SAME source on libmpv in place,
    /// carrying the position, instead of hopping to another source. One way for the rest of this playback,
    /// like the AVPlayer demote, so a failure cannot bounce between engines. Mirrors
    /// `switchPlayerEngine(toAVPlayer: false)` (and the tvOS twin in TVPlayerView): the old engine is fully down
    /// before the surface swaps, and the one-shot latches, watchdog and speed re-arm for the fresh libmpv mount.
    /// Returns false when AetherEngine is not the mounted engine, so the caller runs its ordinary failure path.
    @discardableResult
    private func demoteAetherToMPV(reason: String, notify: Bool = true) -> Bool {
        #if VORTX_AETHER_ENGINE
        guard isAetherEngineActive, !aetherEngineFailed else { return false }
        srcProbe("AetherEngine -> libmpv (SAME url, carry position, NOT a hop) reason=\(reason)")
        if let owner = coordinator.player?.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        resumeRetryGeneration &+= 1
        if let retiringOwner = coordinator.player?.activeLoadToken {
            engineSurfaceTransfer = .init(retiringOwner: retiringOwner, context: resumeSurfaceContext(engine: .libmpv))
        }
        let reissueEpisodeGeneration = episodeSwitchGeneration
        let reissueMediaGeneration = resumeRetryGeneration
        let reissuePendingVideoID = pendingAdvance?.meta.videoId
        let resume = retryResumeTarget()
        pendingSubtitleReapply = userPickedSubtitle ? captureSubtitleChoice() : nil
        pendingAudioReapply = captureSelectedAudioChoice()
        // Engine of origin for the post-demote grace, captured before stop() clears it.
        demotedEngineLoadToken = coordinator.player?.activeLoadToken
        prepareResumeSurfaceTransfer(engine: .libmpv, origin: resume)
        coordinator.player?.stop()          // straddle invariant: old engine fully down before the surface swap
        nextVideo.didLoad(nil)
        finalTransportFallback.clear()
        clearCachedAudioOutputTruth()
        engineSurfaceURLOverride = curURL ?? url
        engineSurfaceHeadersOverride = curHeaders
        engineSurfaceUsesActiveTuple = true
        avSurfaceResumeOrigin = resume
        RecentPlayback.shared.record(.load, screen: playbackGateToken)
        aetherEngineFailed = true           // useAetherEngine now reads false: playerSurface mounts libmpv
        avDemotedAt = Date()                // grace window swallows a stale event from the outgoing engine
        appliedSize = false; appliedVolume = false; appliedAutoTracks = false
        addedSubURLs = []; addedPooledIDs = []
        invalidateSubtitlePresentationForReplacement()
        subtitleLoadingURL = nil
        hasStartedPlaying = false; isSeekable = true
        buffering = true; loadFailed = false; loadErrorMsg = ""
        firstFrameRenderedAt = nil; pendingLibmpvResumeSeek = nil
        cancelPostFrameResumeSeekWatchdog()
        srcProbeLoadStart = Date()
        startLoadTimeout()
        if pendingResumeSurfaceTransfer == nil, retiredResumePersistenceFloor == nil { suppressedResumeFloor = nil }
        if resume > 5 { nudgeResume(to: resume) }
        if notify {
            showEngineNotice(String(localized: "AetherEngine couldn't play this source, so VortX Player took over."))
        }
        // Ordinary replacements already mount the active tuple. Only a pending episode needs an explicit
        // issued load to rebind its pending-token transaction to the newly constructed controller.
        if let cu = curURL, pendingAdvance?.issued == true {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                guard aetherEngineFailed, !Task.isCancelled, curURL == cu,
                      reissueEpisodeGeneration == episodeSwitchGeneration,
                      reissueMediaGeneration == resumeRetryGeneration,
                      reissuePendingVideoID == pendingAdvance?.meta.videoId else { return }
                loadIntoPlayer(cu, headers: curHeaders, live: isLive, resumeOrigin: resume,
                               preservingAbandonedResume: true)
            }
        }
        // Re-apply speed once the libmpv controller is mounted (next render).
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard aetherEngineFailed, !Task.isCancelled,
                  reissueEpisodeGeneration == episodeSwitchGeneration,
                  reissueMediaGeneration == resumeRetryGeneration,
                  reissuePendingVideoID == pendingAdvance?.meta.videoId else { return }
            if abs(speed - 1.0) > 0.01 { coordinator.player?.setSpeed(speed) }
        }
        return true
        #else
        return false
        #endif
    }

    /// AVPlayer-only START watchdog (see `avStartWatchdogSeconds`). If AVFoundation is the active engine and no
    /// playable frame has arrived after the deadline, demote SILENTLY and IN PLACE to libmpv on the SAME URL,
    /// not a source hop. Cancelled the instant the first frame lands (the timePos handler) or the view goes
    /// away. NOT armed for libmpv (torrents warm up far longer, covered by loadTimeout / torrent warm-up).
    private func startAVStartWatchdog() {
        avStartWatchdog?.cancel()
        guard useAVPlayerEngine, !avEngineFailed else { return }
        // HLS belongs on AVPlayer (native ABR quality selector; libmpv has no equivalent), and a slow-network
        // HLS start can legitimately take more than the short watchdog to first-frame. Never demote HLS on the
        // no-frame timer: a genuinely-dead HLS link is still recovered by AVPlayer's own .failed path. The
        // watchdog exists only for the DV/remux mount-but-never-frames case, which is never HLS.
        if PlayerEngineRouter.isHLS(curURL ?? url) { return }
        let capturedEpisodeGeneration = episodeSwitchGeneration
        let capturedSourceGeneration = sourceSwitchGeneration
        let capturedResumeGeneration = resumeRetryGeneration
        avWatchdogArmedAt = Date()
        avStartWatchdog = Task { @MainActor in
            // A hosted remux mounts asynchronously. Poll until it attaches, then monitor input/output
            // progress. A one-shot pre-mount sample must not send a healthy DV source to the direct timer.
            let armed = playbackDeadlineNow
            var nativeDecodeClock = AppleAVStartWatchdogPolicy.NativeDecodeClock(
                uptime: ProcessInfo.processInfo.systemUptime, activeTime: armed)
            let surfaceRemuxExpected = activeAVPlayerWouldRemux || activeAVPlayerWouldPlainRemux
            var watchedController = coordinator.player as? AVPlayerEngineController
            var watchedLoadToken = watchedController?.activeLoadToken
            var monitoringRemux = false
            var lastProgressAt = armed
            var last: VortXMKVRemuxStream.MountProgress?
            var lastHoldLogAt = armed
            while true {
                guard await waitForPlaybackTime(0) else { return }
                guard !Task.isCancelled, !hasStartedPlaying, !loadFailed,
                      ApplePlaybackStartPolicy.loadTimeoutOwnerIsCurrent(
                        capturedEpisodeGeneration: capturedEpisodeGeneration,
                        currentEpisodeGeneration: episodeSwitchGeneration,
                        capturedSourceGeneration: capturedSourceGeneration,
                        currentSourceGeneration: sourceSwitchGeneration,
                        capturedResumeGeneration: capturedResumeGeneration,
                        currentResumeGeneration: resumeRetryGeneration,
                        capturedLoadToken: watchedLoadToken,
                        currentLoadToken: (coordinator.player as? AVPlayerEngineController)?.activeLoadToken
                      ) else { return }
                let now = playbackDeadlineNow
                let current = coordinator.player as? AVPlayerEngineController
                if watchedController == nil, let current {
                    watchedController = current
                    watchedLoadToken = current.activeLoadToken
                }
                if watchedLoadToken == nil { watchedLoadToken = current?.activeLoadToken }
                let ownerCurrent = watchedController == nil || (
                    current === watchedController
                        && (watchedLoadToken == nil || current?.activeLoadToken == watchedLoadToken))
                let remuxSignal = current?.remuxStartupSignal
                let remuxExpectedNow = surfaceRemuxExpected || remuxSignal?.pendingOrMounted == true
                let elapsed = now - armed
                let nativePhase = current?.nativeStartupPhase ?? .notRequired
                let nativeDecodeElapsed = nativeDecodeClock.elapsed(
                    phase: nativePhase, uptime: ProcessInfo.processInfo.systemUptime, activeTime: now)
                let awaitingDecision = AppleAVStartWatchdogPolicy.awaitingMountDecision(
                    elapsed: elapsed, ownerCurrent: ownerCurrent,
                    remuxMounted: remuxSignal?.mounted == true,
                    remuxExpected: remuxExpectedNow,
                    directTimeout: avStartWatchdogSeconds,
                    remuxAttachTimeout: avRemuxAttachWatchdogSeconds,
                    nativePhase: nativePhase,
                    nativeDecodeElapsed: nativeDecodeElapsed)
                if awaitingDecision == .cancel { return }
                if !monitoringRemux {
                    switch awaitingDecision {
                    case .cancel:
                        return
                    case .keepWaiting:
                        try? await Task.sleep(for: .milliseconds(250))
                        continue
                    case .monitorRemux:
                        monitoringRemux = true
                        lastProgressAt = now
                        last = current?.remuxMountProgress
                        DiagnosticsLog.log("dv", "start watchdog transitioned to progress-aware remux monitoring (attached after \(String(format: "%.1f", elapsed))s)")
                    case .demote:
                        guard current != nil else { return }
                        if ownerCurrent, retryBufferedInputIfNeeded(owner: watchedLoadToken) { return }
                        let reason = remuxExpectedNow
                            ? "expected remux did not attach within \(Int(avRemuxAttachWatchdogSeconds))s"
                            : "direct AVPlayer produced no frame within \(Int(avStartWatchdogSeconds))s"
                        DiagnosticsLog.log("player", "AVPlayer start watchdog demoting (\(reason))")
                        srcProbe("AV start-watchdog FIRED (\(reason)) -> silent demote to libmpv")
                        demoteAVPlayerToMPV(silent: true)
                        return
                    }
                }
                guard let current else { return }
                if let cur = current.remuxMountProgress {
                    // Progress = any monotonic counter moved since the last poll. A FAILED mount never counts;
                    // its demote belongs to the HLS-404 -> .failed path, and if that somehow never fires the
                    // stall window below still bounds it.
                    let progressed = last.map { prev in
                        cur.producedBytes > prev.producedBytes
                            || cur.segmentCount > prev.segmentCount
                            || (cur.initPublished && !prev.initPublished)
                            || (cur.signalingPublished && !prev.signalingPublished)
                            || (cur.ended && !prev.ended)
                            // Input liveness is progress too: during avformat_open_input (a 10s rw_timeout) plus
                            // find_stream_info nothing has been MUXED yet, so the output counters above all sit
                            // at zero while the source is still legitimately opening. Count growing input bytes
                            // so a slow-but-alive open does not accrue the stall window and get demoted blind.
                            || ((cur.inputBytesRead ?? 0) > (prev.inputBytesRead ?? 0))
                    } ?? true
                    if progressed, !cur.failed { lastProgressAt = now }
                    last = cur
                }
                // `failed=true` is a terminal producer receipt. Do not wait for the ordinary stall window:
                // log13 had a failed, zero-output remux held as “progressing” for 15s. Keep the decision
                // shared with tvOS and require the exact watchdog owner before mutating the player.
                if let terminal = last {
                    if terminal.failed, ownerCurrent, retryBufferedInputIfNeeded(owner: watchedLoadToken) { return }
                    switch AppleRemuxRecoveryPolicy.terminalDecision(
                        failed: terminal.failed,
                        inputProvablyDead: terminal.inputProvablyDead,
                        ownerCurrent: ownerCurrent,
                        hasStartedPlaying: hasStartedPlaying
                    ) {
                    case .cancel:
                        break
                    case .hopSource:
                        DiagnosticsLog.log("dv", "remux terminal failure -> source hop")
                        if hopToNextSource(reason: "remux terminal failure") { return }
                        DiagnosticsLog.log("dv", "remux terminal failure had no source hop; demoting engine")
                        demoteFollowedDeadInput = true
                        demoteAVPlayerToMPV(silent: true)
                        return
                    case .demoteEngine:
                        DiagnosticsLog.log("dv", "remux terminal failure -> libmpv demote")
                        demoteAVPlayerToMPV(silent: true)
                        return
                    }
                }
                let stalled = (now - lastProgressAt)
                // W2-A: the input-side receipts ride the same line as the output counters, so the exportable
                // trail shows WHY a stall was called dead (or not) instead of only that it was called.
                let inBytes: String = {
                    guard let bytes = last.flatMap({ $0.inputBytesRead }) else { return "-" }
                    return "\(bytes)"
                }()
                let state = "produced=\(last?.producedBytes ?? -1)B segs=\(last?.segmentCount ?? -1) init=\(last?.initPublished ?? false) classify=\(last?.signalingPublished ?? false) failed=\(last?.failed ?? false) inBytes=\(inBytes) inOpen=\(last?.inputOpened ?? false) inOpening=\(last?.inputOpenInFlight ?? false)"
                // A stall while an input open is still in flight is not a true stall: the source is legitimately
                // blocked inside avformat_open_input / find_stream_info and has produced no output yet. Do not
                // demote on that; the hard ceiling below still bounds a source that stays inOpening forever, so
                // a genuinely dead source always fails soft to libmpv eventually.
                let trueStall = stalled >= avRemuxStallDemoteSeconds && !(last?.inputOpenInFlight ?? false)
                if trueStall || elapsed >= avRemuxStartHardCeilingSeconds {
                    if ownerCurrent, retryBufferedInputIfNeeded(owner: watchedLoadToken) { return }
                    let why = trueStall
                        ? "TRUE STALL, no remux progress for \(Int(stalled))s"
                        : "hard ceiling \(Int(avRemuxStartHardCeilingSeconds))s with no playable frame"
                    // W2-A item 2 (tvOS twin in TVPlayerView.startAVStartWatchdog): a demote re-loads the SAME
                    // url on libmpv, which cannot help when the shared upstream fetch delivered nothing at all.
                    // Branch to a SOURCE-level failure ONLY on the positively-evidenced dead-input case; any
                    // input byte, a completed open, an open attempt still in flight, or a delivery with no input
                    // receipts keeps today's demote (MIS-260731-03: any doubt fails open, and a hop is strictly
                    // more destructive - it spends a source hop, exhausts the url and books a provider penalty,
                    // all of which hopToNextSource already owns as the single failure choke point).
                    let inputDead = stalled >= avRemuxStallDemoteSeconds && last?.inputProvablyDead == true
                    if inputDead {
                        DiagnosticsLog.log(
                            "dv",
                            "remux input dead (no input bytes, no open, none in flight) -> source hop instead of "
                                + "an engine demote (\(state))")
                        if hopToNextSource(reason: "remux input dead") { return }
                        DiagnosticsLog.log(
                            "dv",
                            "remux input dead but no source hop was issued; falling back to the engine demote")
                    }
                    NSLog("%@", "[Player] AVPlayer start watchdog demoting (remux mounted=true, \(why), elapsed=\(Int(elapsed))s, \(state)), demoting to libmpv in place")
                    srcProbe("AV start-watchdog FIRED (remux, \(why)) -> silent demote to libmpv")
                    DiagnosticsLog.log("dv", "remux demoted: \(why) -> libmpv")
                    // Carry the dead-input verdict INTO the demote: only a leg whose upstream provably delivered
                    // nothing pays the shortened post-demote budget (this is the hop-was-refused fallback, so the
                    // same url is about to be handed to libmpv). Every other demote keeps the full 30s.
                    demoteFollowedDeadInput = inputDead
                    demoteAVPlayerToMPV(silent: true)
                    return
                }
                // Past the old fixed wall and still holding: say WHY (progress is flowing), every ~10s.
                if elapsed >= avStartWatchdogSeconds, (now - lastHoldLogAt) >= 10 {
                    lastHoldLogAt = now
                    DiagnosticsLog.log("dv", "start watchdog holding: remux progressing (elapsed=\(Int(elapsed))s, quiet=\(Int(stalled))s, \(state))")
                }
                guard await waitForPlaybackTime(1) else { return }
            }
        }
    }
    #endif

    /// Restore a source-timeline position after an in-place load. A remux consumes that origin before mount,
    /// so this waits for its authoritative achieved keyframe and never seeks into forward-only bytes. Other
    /// engines keep the ordinary post-load absolute seek.
    @State private var deferredResumeAttempt = DeferredResumeAttempt()
    private func nudgeResume(to seconds: Double, allowShortResume: Bool = false, retryOwner: PlayerLoadToken? = nil) {
        let ticket = deferredResumeAttempt.begin(targetSeconds: seconds)
        if let floor = DeferredResumeFloorPolicy.armedFloor(
            targetSeconds: ticket.targetSeconds, allowShortResume: allowShortResume
        ) {
            suppressedResumeFloor = max(suppressedResumeFloor ?? 0, floor)
            lastReported = max(lastReported, suppressedResumeFloor ?? floor)
        }
        if coordinator.player?.ownsEditionResumeOrigin(seconds: ticket.targetSeconds) == true {
            // In-place Aether loads already received this exact origin in loadIntoPlayer.
            // Settlement, including a paused landing, still comes from the owned time event.
            _ = deferredResumeAttempt.complete(ticket)
            return
        }
        Task { @MainActor in
            for _ in 0..<DeferredResumePolicy.maximumPollCount {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, deferredResumeAttempt.owns(ticket) else { return }
                if let retryOwner, coordinator.player?.activeLoadToken != retryOwner {
                    _ = deferredResumeAttempt.complete(ticket)
                    return
                }
                if let av = coordinator.player as? AVPlayerEngineController, av.isRemuxMounted {
                    guard let origin = av.achievedRemuxTimelineOriginSeconds else { continue }
                    let retainedFloor = DeferredResumeSeekReconciliationPolicy.floorAfterAutomaticResume(
                        currentFloor: suppressedResumeFloor, abandonment: abandonedResumeRecovery,
                        currentOwner: av.activeLoadToken, proposedFloor: nil, retirement: retiredResumePersistenceFloor,
                        currentMedia: resumeMediaIdentity(for: av.activeLoadToken)
                    )
                    // A5 mirror: a carried head at or past this asset's own duration is out of range for THIS
                    // stream (a wrong or much shorter replacement), so start from the beginning rather than land
                    // at the tail; A5b's sanity policy routes a true decoy to a working source. Clamp otherwise
                    // to 5s from the end. Only clamp once a real duration is known so an unknown-duration mount
                    // fails open.
                    if duration > 0, ticket.targetSeconds >= duration {
                        suppressedResumeFloor = retainedFloor
                        currentTime = 0
                        lastReported = 0
                        _ = deferredResumeAttempt.complete(ticket)
                        return
                    }
                    switch RemuxResumePolicy.preStartSeek(
                        target: ticket.targetSeconds, origin: origin
                    ) {
                    case .satisfied:
                        suppressedResumeFloor = retainedFloor
                        let landed = duration > 0 ? min(max(0, origin), max(0, duration - 5)) : max(0, origin)
                        currentTime = landed
                        lastReported = landed
                    case .hidePreroll:
                        // AVPlayerEngine issues the actual corrective local seek (root-cause report section 7,
                        // "apply to resume + stall-recovery remounts too" - this IS the stall-recovery remount
                        // path); this is only the UI/progress bookkeeping. Once that seek lands, the viewer
                        // sees `ticket.targetSeconds`, not `origin`, so report that here too.
                        suppressedResumeFloor = retainedFloor
                        let landed = duration > 0
                            ? min(max(0, ticket.targetSeconds), max(0, duration - 5))
                            : max(0, ticket.targetSeconds)
                        currentTime = landed
                        lastReported = landed
                    case .unreachable:
                        let floor = duration > 0
                            ? min(max(0, ticket.targetSeconds), max(0, duration - 5))
                            : max(0, ticket.targetSeconds)
                        suppressedResumeFloor = max(suppressedResumeFloor ?? 0, floor)
                        lastReported = suppressedResumeFloor ?? floor
                        showEngineNotice("That resume point is unavailable for this source. Playing from the earliest available position.")
                    }
                    _ = deferredResumeAttempt.complete(ticket)
                    return
                }
                var resumeDuration = duration
                if let owner = recoveryPauseOwner, recoveryPauseIntent,
                   let mpv = coordinator.player as? MPVMetalViewController {
                    guard let loadedDuration = mpv.durationForPausedRecovery(owner: owner) else { continue }
                    resumeDuration = loadedDuration
                } else if let retryOwner {
                    // The display and decoder can both still report the previous file’s
                    // duration. Accept only this load’s event or a loaded-file witness.
                    if let observed = completionEvidence.observedDuration(owner: retryOwner) {
                        resumeDuration = observed
                    } else if let mpv = coordinator.player as? MPVMetalViewController,
                              mpv.durationForPausedRecovery(owner: retryOwner) != nil {
                        resumeDuration = mpv.editionDurationSeconds()
                    } else {
                        continue
                    }
                }
                let decision = DeferredResumePolicy.decision(
                    targetSeconds: ticket.targetSeconds,
                    observedDurationSeconds: resumeDuration,
                    engineDurationSeconds: retryOwner == nil ? coordinator.player?.editionDurationSeconds() ?? 0 : 0,
                    deadlineReached: false,
                    allowShortResume: allowShortResume
                )
                switch decision {
                case .wait:
                    continue
                case .seek(let target):
                    // A pre-first-frame absolute seek on a cold libmpv pipeline arms mpv's cache-emptying hold
                    // and wedges video output (blank + frozen timer); defer it to the first-frame commit so it
                    // lands as an ordinary warm scrub, which is proven to render. A mid-play nudge (a stall or
                    // source-switch reload after the first frame) is already warm, so it seeks immediately.
                    if let owner = recoveryPauseOwner, owner == coordinator.player?.activeLoadToken,
                       recoveryPauseIntent {
                        if let mpv = coordinator.player as? MPVMetalViewController {
                            guard mpv.seekForPausedRecovery(to: target, owner: owner) else { continue }
                        } else {
                            coordinator.player?.seekForResume(to: target)
                        }
                        recoveryPauseTarget = target
                        pendingLibmpvResumeSeek = nil
                    } else if hasStartedPlaying, let retryOwner {
                        _ = deferredResumeAttempt.complete(ticket)
                        let actualPosition = lastRawTimePosOwner == retryOwner ? lastRawTimePos : currentTime
                        currentTime = target
                        seekAfterFirstFrame(to: target, actualPosition: actualPosition, owner: retryOwner)
                        return
                    } else if hasStartedPlaying {
                        coordinator.player?.seek(to: target)
                    } else {
                        pendingLibmpvResumeSeek = target
                    }
                    currentTime = target
                case .clear:
                    break
                }
                let ownedFloor = suppressedResumeFloor == ticket.targetSeconds
                suppressedResumeFloor = DeferredResumeFloorPolicy.floorAfterDecision(
                    currentFloor: suppressedResumeFloor,
                    targetSeconds: ticket.targetSeconds,
                    decision: decision
                )
                if decision == .clear, ownedFloor {
                    lastReported = currentTime
                }
                _ = deferredResumeAttempt.complete(ticket)
                return
            }
            guard deferredResumeAttempt.owns(ticket),
                  DeferredResumePolicy.decision(
                    targetSeconds: ticket.targetSeconds,
                    observedDurationSeconds: duration,
                    engineDurationSeconds: coordinator.player?.editionDurationSeconds() ?? 0,
                    deadlineReached: true,
                    allowShortResume: allowShortResume
                  ) == .clear else { return }
            let ownedFloor = suppressedResumeFloor == ticket.targetSeconds
            suppressedResumeFloor = DeferredResumeFloorPolicy.floorAfterDecision(
                currentFloor: suppressedResumeFloor,
                targetSeconds: ticket.targetSeconds,
                decision: .clear
            )
            if ownedFloor {
                lastReported = currentTime
            }
            _ = deferredResumeAttempt.complete(ticket)
        }
    }

    /// The pinned source for this title (#15), so failover keeps hopping to the pinned provider/quality
    /// when one is available, and falls back to plain ranking once it is exhausted.
    private var sourcePin: ResolvedPin? {
        guard let m = recordMeta else { return nil }
        return SourcePinStore.shared.effectivePin(SourcePinContext(metaId: m.libraryId, isSeries: m.type == "series"))
    }

    /// The key a remembered manual source pick is stored and looked up under (`SeriesSourceSticky`). It is the
    /// SAME identity `sourcePin` above uses - `libraryId`, the SHOW's id, which every episode of a series shares
    /// (the per-episode identity is `videoId`, which would give a "sticky" that reset every episode and defeat
    /// the whole point). Series only: the durable per-show memory is what the binge loop needs, and keying
    /// movies here would spend the store's per-profile cap on titles that never get a next episode.
    /// Mirrors TVPlayerView.seriesStickyKey (which reads `curMeta ?? meta`, the same launch/live pair that
    /// `sourcePin` reads on each surface).
    private var seriesStickyKey: String? {
        guard let m = curMeta, m.type == "series" else { return nil }
        return m.libraryId
    }

    /// The remembered manual pick for this show, in the shape `StreamRanking.best` / `rankedCandidates` take.
    private var seriesSticky: (addon: String?, bingeGroup: String?)? {
        seriesStickyKey.flatMap { SeriesSourceSticky.preference(for: $0) }
    }

    private func rememberAcceptedSeriesChoice() {
        guard !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let key = seriesStickyKey,
              automaticHistoryDuration(owner: coordinator.player?.activeLoadToken) != nil else { return }
        if let choice = manualSourceToRemember, currentPickWasExplicit {
            SeriesSourceSticky.record(seriesKey: key, addon: choice.addon, bingeGroup: choice.bingeGroup,
                                      resolution: (curHint ?? recordQualityText).flatMap(StreamRanking.knownResolution))
            manualSourceToRemember = nil
            invalidatePreparedEpisode(reason: "accepted manual source")
        }
        rememberWatchedSourceClass(seriesKey: key)
        refreshTracks()
        if !appliedAutoTracks, !audioTracks.isEmpty {
            appliedAutoTracks = true
            autoSelectTracks()
        }
        // Language codes only: which audio the loaded file offers and which one playback selected.
        let loadedAudio = coordinator.player?.tracks(ofType: "audio") ?? []
        DiagnosticsLog.log("binge", "audio inventory=\(loadedAudio.map { $0.lang.isEmpty ? "?" : $0.lang }) selected=\(loadedAudio.first(where: { $0.selected })?.lang ?? "-") desired=\(seriesStickyKey.flatMap { SeriesSourceSticky.currentSnapshot(for: $0).audioLanguage } ?? "-")")
        // The inventory above was read after automatic selection.
        if let selected = loadedAudio.first(where: { $0.selected && $0.isSelectable }),
           pendingAutomaticAudioLanguage == nil || TrackSelector.matches(selected.lang, pendingAutomaticAudioLanguage ?? "") {
            rememberSeriesAudio(selected.lang, explicit: false)
        }
    }

    /// The owner's source-class rule: remember whether the episode that just rendered plays peer to peer, so the
    /// next automatic binge pick keeps a non-P2P series off raw torrents. A downloaded file says nothing about it.
    private var mountedOrigin: (addon: String, installation: String)? {
        guard isEpisodePlaybackContext, seriesStickyKey != nil, downloadedPlayback == nil,
              let profile = ProfileStore.shared.activeID?.uuidString else { return nil }
        let ref = pendingAdvance == nil ? curDebridRef : pendingAdvance?.debridRef
        return WatchedRelease.mountedOrigin(
            stream: currentStream, url: curURL, resolvedHash: ref?.infoHash ?? currentTorrentHash,
            groups: mountedSourceEvidence, profile: profile, selectedInstallation: mountedInstallation
        )
    }

    // A superseded load may need restoration between panel refresh and first frame.
    // Only its attribution can use retained rows. Source selection still uses the live panel.
    private var mountedSourceEvidence: [CoreStreamSourceGroup] {
        guard let meta = pendingAdvance?.meta ?? curMeta,
              let panel = isolatedEpisodeSources[meta.videoId] else { return currentSourceGroups }
        guard panel.titleID == meta.libraryId, isolatedEpisodeSourceOwner?.isCurrent == true else { return [] }
        return panel.evidence
    }

    private var ownsWatchedRelease: Bool {
        guard let key = seriesStickyKey, let origin = mountedOrigin, seriesItemAnchored || decodedQualityGateApplies else { return false }
        let choice = SeriesSourceSticky.currentSnapshot(for: key)
        guard origin.installation == choice.installation, currentStream?.behaviorHints?.bingeGroup == choice.bingeGroup,
              choice.bingeGroup?.isEmpty == false else { return false }
        return EpisodeSourceOwner(core: core, account: account).watchedRelease(choice) != nil
    }

    private func rememberWatchedSourceClass(seriesKey key: String) {
        guard downloadedPlayback == nil else { return }
        let origin = mountedOrigin
        if let origin { mountedInstallation = origin.installation }
        seriesItemAnchored = origin != nil
        let observed = SeriesSourceSticky.watchedClass(
            isTorrent: currentStream?.isTorrent == true, debridResolved: curDebridRef != nil,
            servedByTorrentEngine: currentTorrentHash != nil
        )
        let summary = coordinator.player?.mediaSummary()
        let decoded = EpisodicAssetSanityPolicy.decodedFloor(
            width: summary?.width ?? 0, height: summary?.height ?? 0
        )
        let stream = currentStream
        // The decoded picture is what was watched. The label caps an automatic floor, so the release on screen
        // stays admissible next episode, and seeds a first anchor of unknown size.
        let label = stream.flatMap { StreamRanking.knownResolution(StreamRanking.signature($0)) }
        let file = stream.map(StreamRanking.episodeFile)
        guard SeriesSourceSticky.recordWatchedClass(
            seriesKey: key, watchedClass: observed, explicit: currentPickWasExplicit,
            decodedResolution: decoded, labelResolution: label, addon: origin?.addon,
            bingeGroup: stream?.behaviorHints?.bingeGroup, installation: origin?.installation ?? "",
            displayedHeight: summary?.height, sourceGrade: file?.grade?.rawValue,
            releaseTeamKey: file?.teamKey, numberedFileKey: file?.numberedFileKey
        ) else { return }
        if incomingEpisodeChoice != nil { incomingEpisodeChoice = SeriesSourceSticky.currentSnapshot(for: key) }
        invalidatePreparedEpisode(reason: "watched source class changed")
        DiagnosticsLog.log("binge", "accepted continuity class=\(observed.rawValue) manualSource=\(currentPickWasExplicit)")
    }

    private func rememberSeriesAudio(_ language: String, explicit: Bool) {
        guard !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let key = seriesStickyKey, let language = BingeAudioContinuityPolicy.canonical(language),
              explicit || (observedAudioLanguage == nil && incomingEpisodeChoice == nil) else { return }
        observedAudioLanguage = language
        let old = SeriesSourceSticky.currentSnapshot(for: key)
        SeriesSourceSticky.recordAudio(seriesKey: key, language: language)
        let choice = SeriesSourceSticky.currentSnapshot(for: key)
        if old != choice {
            invalidatePreparedEpisode(reason: "selected audio changed")
            if explicit { restartEpisodeResolutionForAudioChoice(choice) }
        }
        DiagnosticsLog.log("binge", "accepted continuity audio=\(language) addon=\(VXProbeRedaction.identityToken(choice.addon ?? "")) release=\(VXProbeRedaction.identityToken(choice.bingeGroup ?? "")) manualAudio=\(explicit)")
    }

    private func restartEpisodeResolutionForAudioChoice(_ choice: SeriesSourceSticky.Snapshot) {
        // A cold resolver has no pendingAdvance yet. Retain its exact requested episode, not Next/EOF.
        let target = pendingAdvance?.meta.videoId
            ?? (episodeResolveGeneration != nil ? episodeResolutionTargetVideoID : nil)
        incomingEpisodeChoice = choice
        guard let target else { return }
        invalidateEpisodeResolution()
        episodeSwitchGeneration &+= 1
        resumeRetryGeneration &+= 1
        episodeResolveGeneration = nil
        if pendingAdvance?.issued == true {
            resumeAfterLanguageRetry = resumeAfterLanguageRetry || !isPaused
            coordinator.player?.pause()
            coordinator.player?.invalidateLoadToken()
            loadTimeout?.cancel()
            recoveryDeadline?.cancel(); recoveryDeadline = nil
            hasStartedPlaying = false
            uncommittedIdentityBlocked = true
        }
        pendingAdvance = nil
        supersededAdvance = nil
        DiagnosticsLog.log("binge", "audio choice restarted exact episode=\(VXProbeRedaction.identityToken(target))")
        if !goToEpisode(target, origin: .languageRecovery) {
            failedEpisodeResolutionID = target
            loadErrorMsg = "Couldn't reload this episode with your selected audio language. Retry to find its sources again."
            presentTerminalLoadFailure()
        }
    }

    private func admitIncomingEpisodeAudio(loadToken: PlayerLoadToken) -> Bool {
        if let pending = pendingAdvance {
            guard pending.loadToken == loadToken else { return false }
            guard !pending.terminal else { return false }
        } else if !decodedQualityGateApplies {
            return true
        }
        guard !currentPickWasExplicit else { return true }
        guard !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              coordinator.player?.activeLoadToken == loadToken else { return false }
        guard let choice = incomingEpisodeChoice, SeriesSourceSticky.admits(choice),
              choice.installation == mountedInstallation,
              let desired = EpisodeSourceOwner(core: core, account: account).watchedRelease(choice)?.language else {
            coordinator.player?.pause()
            coordinator.player?.invalidateLoadToken()
            loadErrorMsg = "Your source choice changed. Choose a source to continue."
            presentTerminalLoadFailure()
            return false
        }
        let tracks = coordinator.player?.tracks(ofType: "audio").filter(\.isSelectable) ?? []
        if incomingAudioInventory.owner != loadToken {
            incomingAudioInventoryWaitTask?.cancel(); incomingAudioInventoryWaitTask = nil
        }
        let admission = AppleTrackRecoveryPolicy.admissionAudio(
            desired: desired, tracks: tracks, pending: pendingAudioReapply,
            issuedID: issuedAudio?.currentID(owner: loadToken, tracks: tracks))
        let decision = incomingAudioInventory.evaluate(
            owner: loadToken, languages: admission.waitingForMix ? [] : tracks.map(\.lang), desired: desired,
            now: ProcessInfo.processInfo.systemUptime
        )
        if decision == .waiting {
            if incomingAudioInventoryWaitTask == nil {
                DiagnosticsLog.log("binge", "audio inventory pending; holding exact episode admission")
                incomingAudioInventoryWaitTask = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(BingeAudioInventoryAdmission<PlayerLoadToken>.observationGraceSeconds)) }
                    catch { return }
                    guard !Task.isCancelled, incomingAudioInventory.owner == loadToken,
                          coordinator.player?.activeLoadToken == loadToken,
                          pendingAdvance == nil || pendingAdvance?.loadToken == loadToken else { return }
                    incomingAudioInventoryWaitTask = nil
                    recheckParkedAssetAfterTelemetry(loadToken: loadToken)
                }
            }
            return false
        }
        incomingAudioInventoryWaitTask?.cancel(); incomingAudioInventoryWaitTask = nil
        if decision == .accepted {
            if let id = admission.restoredID {
                issuedAudio = .init(owner: loadToken, track: tracks.first { $0.id == id })
                pendingAudioReapply = nil
            }
            if let id = admission.id {
                coordinator.player?.setAudioTrack(id)
                guard coordinator.player?.activeLoadToken == loadToken else { return false }
            }
            return true
        }
        let newlyRejected = currentStream.map { languageRejectedStreams.insert($0.id).inserted } ?? false
        let automaticRetry = BadSourceAutoRetrySetting.isEnabled()
        let retry = automaticRetry && BingeAudioContinuityPolicy.shouldRetry(
            newlyRejected: newlyRejected, rejectedCount: languageRejectedStreams.count)
        DiagnosticsLog.log("binge", "audio inventory rejected target=\(VXProbeRedaction.identityToken(pendingAdvance?.meta.videoId ?? curMeta?.videoId ?? "")) desired=\(desired) reason=\(decision) rejected=\(languageRejectedStreams.count) retry=\(retry)")
        resumeAfterLanguageRetry = resumeAfterLanguageRetry || !isPaused
        coordinator.player?.pause()
        coordinator.player?.invalidateLoadToken()
        loadTimeout?.cancel()
        recoveryDeadline?.cancel(); recoveryDeadline = nil
        hasStartedPlaying = false
        guard let pending = pendingAdvance else {
            loadErrorMsg = "This source is missing your selected audio. Choose another source."
            presentTerminalLoadFailure()
            return false
        }
        pendingAdvance?.terminal = true
        uncommittedIdentityBlocked = true
        invalidatePreparedEpisode(reason: "next episode audio mismatch")
        if retry, goToEpisode(pending.meta.videoId, autoAdvance: true, origin: .languageRecovery) { return false }
        loadErrorMsg = automaticRetry
            ? "No source with your selected audio language could be played. Choose another source or audio language."
            : "This source is missing your selected audio. Choose another source."
        failedEpisodeResolutionID = pending.meta.videoId
        presentTerminalLoadFailure()
        return false
    }

    /// The best playable stream not yet tried for this title / episode, honouring the user's source
    /// ordering + continuity / binge hints + any pin. Returns nil when nothing untried remains.
    ///
    /// QUALITY-DROP CAP (auto path): an automatic failover must never plunge more than one resolution
    /// tier below the best CACHED option that exists (the "picked/expected 4K, silently got 480p"
    /// report). We first try to pick from candidates within one tier of the best cached resolution; only
    /// if that leaves nothing untried do we fall back to the unfiltered ranking, so a title whose only
    /// remaining sources are low-res still plays the best it has rather than dead-ending.
    private func nextUntriedStream() -> CoreStream? {
        guard BadSourceAutoRetrySetting.isEnabled() else { return nil }
        // This synchronous recovery path never resolves a debrid hash. A cached hash's fallback
        // URL would open the local torrent engine, even if the same row just played over HTTPS.
        let mountedInstant = currentTorrentHash == nil && (currentStream?.isTorrent != true || curIsTorrent == false)
        guard let key = seriesStickyKey, let origin = mountedOrigin, seriesItemAnchored || decodedQualityGateApplies,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }
        let choice = SeriesSourceSticky.currentSnapshot(for: key)
        guard origin.installation == choice.installation, currentStream?.behaviorHints?.bingeGroup == choice.bingeGroup,
              let proof = EpisodeSourceOwner(core: core, account: account).watchedRelease(choice) else { return nil }
        let keepInstant = choice.keepsInstantSource || mountedInstant
        let target = pendingAdvance?.meta ?? curMeta
        let eligible = proof.groups(currentSourceGroups, directOnly: true, advancing: pendingAdvance != nil, matchesTarget: { s in
            guard s != curSourceStream, !languageRejectedStreams.contains(s.id),
                  WatchedRelease.matchesEpisode(s, season: target?.season, episode: target?.episode),
                  !StreamRanking.continuityLanguageMismatch(s, desired: choice.audioLanguage),
                  let url = playableURL(for: s) else { return false }
            return url != curURL && !exhaustedURLs.contains(url)
        })
        let remaining = StreamRanking.automaticEpisodeGroups(
            eligible, qualityFloor: choice.resolution, keepInstantSource: keepInstant, allowDebridResolution: false
        )
        let cachedRes = StreamRanking.bestCachedResolution(remaining)
        if cachedRes > 0 {
            let floorStep = StreamRanking.resolutionTierStep(cachedRes) - 1
            let capped = remaining.map { group in
                CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: group.streams.filter { s in
                    StreamRanking.resolutionTierStep(StreamRanking.resolutionRank(s)) >= floorStep
                })
            }
            if let hit = failoverPick(capped, choice: choice, keepInstant: keepInstant) { return hit }
        }
        return failoverPick(remaining, choice: choice, keepInstant: keepInstant)
    }

    /// Rank only the same-installation, same-release rows admitted by the current mount.
    private func failoverPick(_ groups: [CoreStreamSourceGroup], choice: SeriesSourceSticky.Snapshot,
                              keepInstant: Bool) -> CoreStream? {
        return StreamRanking.rankedCandidates(
            groups, continuity: curHint ?? recordQualityText, binge: nil, pin: sourcePin,
            sticky: choice.source, stickyAuthoritative: false, preserveChosenRelease: true,
            desiredAudioLanguage: choice.audioLanguage, qualityFloor: choice.resolution,
            keepInstantSource: keepInstant, strictEpisode: true,
            providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) }
        ).first
    }

    /// The playing source is dead (retry / stall budget ran out): mark it exhausted and hop to the
    /// next-best untried source automatically. Returns false when the hop budget is spent or nothing
    /// untried remains; the caller then shows the error overlay. Mirrors tvOS `hopToNextSource`.
    @discardableResult
    private func hopToNextSource(
        reason: String,
        resumeOverride: Double? = nil,
        allowBeyondFailureBudget: Bool = false
    ) -> Bool {
        guard downloadedPlayback == nil else { return false }
        // A trailer has no content stream of its own; nextUntriedStream() would fall back to whatever the
        // engine last loaded for this title, so a dead /yt route would silently play the ACTUAL movie.
        // Mirror tvOS (TVPlayerView.hopToNextSource): show "Trailer unavailable" and stop. Return true so
        // the caller treats the failure as handled and doesn't paint its own content-stream error.
        if isTrailer {
            DiagnosticsLog.log("player", "trailer load failed (\(reason)); not hopping to content streams")
            loadErrorMsg = "Trailer unavailable."
            srcProbe("OVERLAY SET: trailer load failed (\(reason)) -> loadFailed msg=\(loadErrorMsg)")
            presentTerminalLoadFailure()
            return true
        }
        // [src-probe] Count how many candidate rows are visible to failover at all. On CW resume this is the
        // key number: if the fresh streams haven't loaded yet this is ~0, so the hop returns false and the
        // "Tried N sources, none worked" overlay appears even though a working cached source exists in a row
        // the user CAN pick manually a moment later (once currentSourceGroups has populated).
        let srcProbeCandidateCount = currentSourceGroups.reduce(0) {
            $0 + $1.streams.filter { playableURL(for: $0) != nil }.count
        }
        // The playing source is being abandoned for FAILURE, whatever the caller's reason: this is the one
        // choke point every failure lane funnels through. Remember the PROVIDER, not just the URL:
        // `exhaustedURLs` is keyed by exact URL and is wiped on every source switch and every episode advance,
        // so a provider that true-stalled on episode N was fully re-eligible on N+1 - and, answering fastest,
        // was re-picked (diag-21). Recorded HERE rather than at the failure sites so a source that recovers in
        // place is never demoted; the penalty decays on its own and is a demotion, never an exclusion.
        // DELIBERATELY BEFORE the hop-budget guard below (tvOS twin does the same): the penalty is a verdict on
        // the SOURCE, not on whether we still have a hop left to spend. A source that just died with the budget
        // exhausted is exactly as guilty as one that died with hops to spare, so booking it on the way to the
        // error overlay is the point, not a leak.
        if let dying = currentStream, let dyingAddon = addonName(for: dying) {
            ProviderHealth.noteFailure(addonName: dyingAddon)
        }
        let srcProbeUntried = nextUntriedStream()
        guard (allowBeyondFailureBudget || sourceHops < maxSourceHops),
              let stream = srcProbeUntried,
              let newURL = playableURL(for: stream) else {
            srcProbe("hopToNextSource(\(reason)) FALSE: hops=\(sourceHops)/\(maxSourceHops) untriedFound=\(srcProbeUntried != nil ? "Y" : "N") totalPlayableCandidates=\(srcProbeCandidateCount) exhausted=\(exhaustedURLs.count) -> caller shows error overlay")
            return false
        }
        var tried = exhaustedURLs
        if let dead = curURL { tried.insert(dead) }
        // `midPlayFailureResume` carries the play head of a source that died MID-PLAY, whose handler had to
        // clear `hasStartedPlaying` for the ladder to admit; without it this hop would restart the episode.
        let resume: Double = resumeOverride ?? retryResumeTarget()
        srcProbe("hopToNextSource(\(reason)) HOP \(sourceHops)->\(sourceHops + 1) to host=\(newURL.host ?? "-") torrent=\(stream.isTorrent ? "Y" : "N") (candidates=\(srcProbeCandidateCount))")
        let audioChoice = captureSelectedAudioChoice()
        let subtitleChoice = userPickedSubtitle ? captureSubtitleChoice() : nil
        guard let key = seriesStickyKey else { return false }
        let recoveryChoice = SeriesSourceSticky.currentSnapshot(for: key)
        guard let selectedBase = WatchedRelease.engineBase(
            for: stream, groups: currentSourceGroups, profile: recoveryChoice.profile,
            selectedInstallation: recoveryChoice.installation
        ) else { return false }
        guard switchStream(
            to: stream, url: newURL, userInitiated: false,
            resumeOverride: resume, engineAddonBaseOverride: selectedBase
        ) else {
            srcProbe("hopToNextSource(\(reason)) FALSE: player command was not admitted")
            return false
        }
        incomingEpisodeChoice = recoveryChoice
        pendingAudioReapply = audioChoice
        pendingSubtitleReapply = subtitleChoice
        userPickedSubtitle = subtitleChoice != nil
        exhaustedURLs = tried
        sourceHops += 1
        midPlayRecoveryCount = 0   // a DIFFERENT source is a different mount: it earns its own mid-play budget
        return true
    }

    private func resetRuntimeForIssuedSourceSwitch(userInitiated: Bool, explicitPick: Bool) {
        watchedDwell.reset()
        engineSurfaceTransfer = nil
        #if !os(tvOS)
        skipDBPreviewing = false
        skipDBPreviewReturnPosition = nil
        skipDBPreviewOwner = nil
        #endif
        failedEpisodeResolutionID = nil
        loadFailed = false
        clearCachedAudioOutputTruth()
        #if os(iOS) || os(macOS)
        avToMPVHandoffTask?.cancel()
        avToMPVHandoff = nil
        avToMPVHandoffBlocked = false
        #endif
        deferredResumeAttempt.invalidate()
        currentPickWasExplicit = explicitPick
        seriesItemAnchored = false
        currentPlaybackIsResume = false
        nativeDebridFreshLinkRecovery.reset()
        bufferGraceUsed = 0; lastBufferedAtWatchdog = -1
        bufferedTime = 0
        stallRecoveries = 0
        stallStableProgressTicks = 0
        localNNTPStallRecovery = .init()
        if userInitiated {
            qualityFloorHopUsed = false
            sourceHops = 0; exhaustedURLs = []
            recoveryDeadline?.cancel(); recoveryDeadline = nil
            // A mount the viewer asked for (a manual pick, or the next episode) gets a fresh mid-play budget.
            // The automatic lane deliberately does NOT reset here - `hopToNextSource` clears it only once its
            // switch is actually issued, so a hop that is refused keeps counting toward the overlay.
            midPlayRecoveryCount = 0
        }
        appliedSize = false; appliedAutoTracks = false; autoAddonSubTried = false
        userPickedSubtitle = false; addonSubsResolveTried = false; appliedVolume = false
        pendingAudioReapply = nil; pendingSubtitleReapply = nil; suppressedResumeFloor = nil; pendingLibmpvResumeSeek = nil
        cancelPostFrameResumeSeekWatchdog()
        hasStartedPlaying = false; isSeekable = true; buffering = true; loadErrorMsg = ""
        midPlayFailureResume = nil   // consumed by this switch's resumeOverride; it must not leak to the next load
        autoRetryCount = 0; reconnecting = false; autoRetryTask?.cancel(); awaitedFreshSources = false
        torrentWarmupsUsed = 0; torrentStatus = nil
        subFingerprint = nil; subFingerprintKey = ""; pooledSubs = []
        invalidateSubtitlePresentationForReplacement()
        subtitlePoolRequests.invalidate(); subtitleLoadingURL = nil
        embeddedContributionTask?.cancel(); embeddedContributionTask = nil
        addedPooledIDs = []; embeddedUploadDone = false
        langContributeDone = false
        reconnectMsg = "Switching source…"
    }

    /// Target-only latches move at the same transaction boundary as the accepted player command. While an
    /// episode is merely resolving, the outgoing episode remains physical and published, so resetting these
    /// earlier would let a rejected replacement duplicate its watched/auto-add/progress side effects or undo
    /// the viewer's Watch Credits choice.
    private func resetRuntimeForIssuedEpisode() {
        watchedDwell.reset()
        #if !os(tvOS)
        skipDBPreviewing = false
        skipDBPreviewReturnPosition = nil
        skipDBPreviewOwner = nil
        #endif
        clearCachedAudioOutputTruth()
        markedWatched = false
        autoAddedThisPlayback = false
        upNextSuppressed = false
        appliedInitialResume = true
        lastReported = -1
        stallRecoveries = 0
        stallStableProgressTicks = 0
        localNNTPStallRecovery = .init()
    }

    /// Switch the playing source in place: reload the picked stream's URL and resume at the current
    /// position, so a buffering or low-quality source can be swapped without leaving the player. A
    /// deliberate pick resets the failover budget; an automatic hop restores it in `hopToNextSource`.
    /// `addon` is the NAME of the add-on a MANUAL pick came from, carried through so the choice can be
    /// remembered for the rest of the series (`SeriesSourceSticky`); the panels have it in hand already.
    @discardableResult
    private func switchStream(to stream: CoreStream, url newURL: URL, userInitiated: Bool,
                              explicitPick: Bool = false, addon: String? = nil,
                              resumeOverride: Double? = nil,
                              debridRef: DebridPlaybackRef? = nil, engineAlreadyBound: Bool = false,
                              engineAddonBaseOverride: String? = nil,
                              mediaGenerationAlreadyClaimed: Bool = false,
                              preparedRemux: VortXPreparedRemuxAttachment? = nil,
                              expectedPreparedRemuxOwner: VortXPreparedRemuxOwnerIdentity? = nil,
                              finalTransport: URL? = nil) -> Bool {
        let edition = ServerEditionPlayback.shared.switching(from: curSourceStream, to: stream, route: newURL,
            target: playbackMutationTarget, explicit: explicitPick || pendingAdvance != nil)
        guard edition != .refuse else { return false }
        if userInitiated { WatchPartyLobby.shared.sources.manualPick(videoID: curMeta?.videoId) }
        if skipDBPreviewing, pendingAdvance == nil { stopSkipDBPreview() }
        let preservingViewerPause = playbackDeadlineClock.isPaused && !(userInitiated && loadFailed)
        guard newURL != curURL else {
            if let pending = pendingAdvance, !pending.issued,
               pending.meta.videoId != curMeta?.videoId {
                invalidateEpisodeResolution()
                episodeResolveGeneration = nil
                pendingAdvance = nil
                if restoreSupersededAdvance() { return false }
                switchingEpisode = false; reconnecting = false
                loadErrorMsg = "That episode resolved to the current episode's file."
                presentTerminalLoadFailure()
                return false
            }
            srcProbe("switchStream NO-OP (same url as current) userInitiated=\(userInitiated) explicit=\(explicitPick)")
            if userInitiated { close() }
            return false
        }
        // A source replacement keeps the same media identity but cannot inherit a partially observed
        // countdown from the old decoder/position stream. Preserve cancel/completion memory while fencing
        // the pending decision; the new source will re-enter through the normal position callback.
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        currentSkip = nil
        if !mediaGenerationAlreadyClaimed {
            let hadEpisodeResolution = episodeResolutionOwner != nil
            invalidateEpisodeResolution()
            if hadEpisodeResolution {
                episodeResolveGeneration = nil
                let healthyPending = pendingAdvance != nil && pendingAdvance?.terminal != true
                switchingEpisode = healthyPending
                reconnecting = healthyPending
            }
            resumeRetryGeneration &+= 1
        }
        directAVNoFrameRecovery = nil
        srcProbe("switchStream -> host=\(newURL.host ?? "-") userInitiated=\(userInitiated) explicitPick=\(explicitPick) torrent=\(stream.isTorrent ? "Y" : "N")")
        if userInitiated { close() }
        // Cleanly destroy the torrent engine we're leaving BEFORE loading the next source, so engines never
        // pile up on the embedded server (the 0.2.48 RSS-balloon regression). Every in-place transition funnels
        // through here: a source-row pick, an auto-failover hop, and an episode advance (goToEpisode calls
        // switchStream). Guarded on a DIFFERENT hash: a season-pack torrent shares one infoHash across every
        // episode (only the file index differs), and destroy-then-recreate would cold-start warm-up at 0 peers,
        // so a same-hash episode switch keeps the live engine. currentTorrentHash reads curURL, so it must be
        // evaluated before curURL is overwritten just below. No-op for a direct/debrid source (no hash).
        let oldHash = currentTorrentHash
        // `midPlayFailureResume` carries the play head of a source that died MID-PLAY, whose handler had to
        // clear `hasStartedPlaying` before the recovery ladder would admit. Without it a switch taken from
        // that state (the viewer picking another source off the error overlay) would restart the episode.
        let resume = edition == .restart ? 0 : (resumeOverride ?? retryResumeTarget())
        let carryFloor = DeferredResumeSeekReconciliationPolicy.persistenceFloorForSourceReplacement(
            currentFloor: suppressedResumeFloor, previousMedia: resumeMediaIdentity(curMeta),
            nextMedia: resumeMediaIdentity(pendingAdvance?.meta ?? curMeta)
        )
        let priorPending = pendingAdvance
        // A source switch DURING a pending advance (the auto-hop lane when the incoming episode's first
        // source is dead) swaps WHICH FILE will first-frame, not which episode: keep the pending record
        // pointed at the live URL (and issued - this loads synchronously below) so the first-frame commit
        // and a foreground reconcile both act on the file actually in the player. Mirrors TVPlayerView.
        if pendingAdvance != nil {
            pendingAdvance?.url = newURL
            pendingAdvance?.debridRef = debridRef
            pendingAdvance?.issued = false
            pendingAdvance?.loadToken = nil
        }
        let nextHeaders = debridRef == nil ? stream.requestHeaders : nil
        let nextIsTorrent = debridRef == nil && stream.isTorrent
        let nextHint = StreamRanking.signature(stream)
        let nextLive = recordMeta.map { LiveTypes.contains($0.type) } == true && !nextIsTorrent
        let issuedToken = loadIntoPlayer(
            newURL, headers: nextHeaders, live: nextLive, contentHint: nextHint,
            resumeOrigin: resume,
            preservingViewerPause: preservingViewerPause,
            preparedRemux: preparedRemux,
            expectedPreparedRemuxOwner: expectedPreparedRemuxOwner,
            finalTransport: finalTransport,
            nativeSource: .incoming(debridRef?.nativeUsenetLease)
        )
        if pendingAdvance != nil {
            guard let issuedToken else {
                if let priorPending, priorPending.issued, !priorPending.terminal,
                   priorPending.loadToken == coordinator.player?.activeLoadToken {
                    pendingAdvance = priorPending
                    switchingEpisode = true; reconnecting = true
                    return false
                }
                invalidateEpisodeResolution()
                episodeResolveGeneration = nil
                pendingAdvance = nil
                if restoreSupersededAdvance() { return false }
                // curMeta still describes the outgoing episode until the first frame.
                if var previous = priorPending, IssuedPendingEpisodeReentryPolicy.canRetryMountedFile(
                    issued: previous.issued, hasToken: previous.loadToken != nil,
                    pendingURL: previous.url, mountedURL: curURL
                ) {
                    previous.terminal = true
                    pendingAdvance = previous
                } else if let priorPending {
                    failedEpisodeResolutionID = priorPending.meta.videoId
                }
                switchingEpisode = false
                loadErrorMsg = "The player could not issue this episode."
                presentTerminalLoadFailure()
                return false
            }
            pendingAdvance?.loadToken = issuedToken
            pendingAdvance?.issued = true
        } else if issuedToken == nil {
            return false
        }
        if userInitiated, loadFailed {
            playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        }
        srcProbeLoadStart = Date()
        if priorPending?.issued == false {
            resetRuntimeForIssuedEpisode()
        }
        resetRuntimeForIssuedSourceSwitch(
            userInitiated: userInitiated, explicitPick: explicitPick
        )
        if edition != .restart, let carryFloor {
            suppressedResumeFloor = carryFloor
            lastReported = max(lastReported, carryFloor)
        }
        curURL = newURL
        curHeaders = nextHeaders
        curSourceStream = ServerEditionPlayback.shared.launch(stream, meta: pendingAdvance?.meta ?? curMeta)
        mountedInstallation = engineAddonBaseOverride.flatMap {
            PlaybackInstallation.token(for: $0, profile: ProfileStore.shared.activeID?.uuidString ?? "")
        }
        recoveringWatchedRelease = !userInitiated
        curIsTorrent = nextIsTorrent
        let acceptedSubtitleTimingScope = subtitleTimingScope(
            for: pendingAdvance?.meta ?? curMeta,
            stream: stream
        )
        if pendingAdvance != nil {
            pendingAdvance?.subtitleTimingScope = acceptedSubtitleTimingScope
            startPendingSubtitleTimingLoad()
        } else {
            acceptSubtitleTimingReplacement(scope: acceptedSubtitleTimingScope)
        }
        // REMEMBER A MANUAL PICK (diag-21). The in-session binge group is add-on-authored text worth +2500 and
        // loses to the cached (+8000) and source-type (15000) terms on the very next rank, so the viewer
        // re-picked the same provider every single episode. Record the choice durably here, the one place a
        // picked stream and its add-on are both in hand. Gated on `explicitPick`, NOT on `userInitiated`: an
        // episode advance also passes `userInitiated: true` (it closes panels and resets the failover budget
        // the same way), and only the sources and quality panels set `explicitPick`. Recording an auto-hop or
        // an advance would teach the store the failure, not the taste.
        if explicitPick, seriesStickyKey != nil {
            manualSourceToRemember = (addon, stream.behaviorHints?.bingeGroup)
            incomingEpisodeChoice = nil
            observedAudioLanguage = nil
            pendingAutomaticAudioLanguage = nil
        } else {
            manualSourceToRemember = nil
        }
        if pendingAdvance == nil { curDebridRef = debridRef }
        curHint = nextHint
        if let oldHash, oldHash != stream.infoHash?.lowercased() { closeTorrent(hash: oldHash) }
        if resumeOverride != nil || edition == .restart {
            currentTime = 0
            duration = 0
            if edition == .restart { lastReported = -1 }
        }
        invalidateLocalTrickplayCapture()
        if pendingAdvance == nil {
            scrubThumbnails.configure(localCacheKey: trickplayLocalCacheKey)
            lastLocalTrickplayCapture = -1000
            configureCommunityTrickplayProvisional()
        }
        if !engineAlreadyBound, isEpisodePlaybackContext,
           let meta = pendingAdvance?.meta ?? curMeta {
            let base = engineAddonBaseOverride ?? engineAddonBase(for: stream)
            let succeeded = base.map {
                core.loadEnginePlayer(for: stream, videoId: meta.videoId, libraryId: meta.libraryId,
                                      base: $0, resolvedURL: debridRef?.url)
            } ?? false
            enginePlayerVideoId = EpisodePlaybackIdentity.boundVideoID(
                requestedVideoID: meta.videoId, bindingSucceeded: succeeded
            )
        }
        // A successful CURRENT-episode source switch changes the continuity, binge-group, and provider inputs
        // used to choose E+1. Retire any winner prepared under the old source and re-arm immediately when this
        // episode is already past the preload gate. During an in-flight episode advance curMeta still names the
        // outgoing episode, so that lane keeps its own pending identity and must not prepare from stale inputs.
        if pendingAdvance == nil, isEpisodePlaybackContext {
            let shouldRearm = PreparedEpisodeAttemptPolicy.shouldRearmAfterSourceSwitch(
                hasPendingAdvance: false,
                isEpisodePlayback: true,
                position: currentTime,
                duration: duration
            )
            invalidatePreparedEpisode(reason: "current source changed")
            if shouldRearm { warmNextIfNeeded() }
        }
        startLoadTimeout()
        if resume > 5 { nudgeResume(to: resume) }
        return true
    }

    // MARK: - Episode navigation (series; launch and later backfill share one ordered list)

    private var navigationEpisodeSource: [PlayerEpisodeRef] {
        guard !episodes.isEmpty else { return loadedSeriesEpisodes }
        return loadedSeriesEpisodes.count > episodes.count ? loadedSeriesEpisodes : episodes
    }

    private var episodeSnapshot: AppleEpisodeNavigationOrder<PlayerEpisodeRef>.Snapshot {
        episodeOrder.snapshot(navigationEpisodeSource, sorted: { source in
            source.sorted {
                let ls = $0.season ?? 0, rs = $1.season ?? 0
                if ls != rs { return ls < rs }
                let le = $0.episode ?? 0, re = $1.episode ?? 0
                if le != re { return le < re }
                return $0.id < $1.id
            }
        }) {
            AppleManualEpisodeNavigationCandidate(id: $0.id, season: $0.season, episode: $0.episode)
        }
    }

    private var allEpisodeRefs: [PlayerEpisodeRef] { episodeSnapshot.ordered }

    private var terminalEpisodeSource: [PlayerEpisodeRef] {
        authoritativeSeriesEpisodes?.rows ?? episodes
    }

    private func seriesInventory(from refs: [PlayerEpisodeRef],
                                 authority: AppleCWSeriesInventory.Authority) -> AppleCWSeriesInventory? {
        let identities = refs.compactMap { ref -> AppleCWSeriesEpisode? in
            guard let season = ref.season, let episode = ref.episode else { return nil }
            return AppleCWSeriesEpisode(id: ref.id, season: season, episode: episode)
        }
        guard identities.count == refs.count else { return nil }
        return AppleCWSeriesInventory(raw: identities, authority: authority)
    }

    private var terminalInventoryAuthority: AppleCWSeriesInventory.Authority {
        authoritativeSeriesEpisodes == nil ? seriesInventoryAuthority : .authoritativeFullSeries
    }

    private func terminalRefreshTarget(for m: PlaybackMeta) -> AppleCWTerminalRefreshTarget {
        AppleCWTerminalRefreshTarget(
            libraryID: m.libraryId,
            videoID: m.videoId,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            resumeGeneration: resumeRetryGeneration,
            loadOwner: coordinator.player?.activeLoadToken.map { String(describing: $0) }
        )
    }

    private func terminalRefreshTargetIsCurrent(
        _ captured: AppleCWTerminalRefreshTarget,
        loadToken: PlayerLoadToken
    ) -> Bool {
        guard !playbackExited, let current = curMeta,
              current.libraryId == captured.libraryID,
              current.videoId == captured.videoID,
              AppleCWTerminalRefreshFence.accepts(
                  captured: captured, current: terminalRefreshTarget(for: current)
              ) else { return false }
        guard coordinator.player?.activeLoadToken == loadToken else { return false }
        return true
    }

    private var terminalFinalityRefreshUsed: Bool {
        guard let captured = terminalFinalityRefreshTarget, let current = curMeta else { return false }
        return AppleCWTerminalRefreshFence.accepts(
            captured: captured, current: terminalRefreshTarget(for: current)
        )
    }

    /// Cancel only this player's bridge refresh generation. SwiftUI may tear down this view after a
    /// replacement player has started a newer request against the same title, so the captured generation
    /// must be retained through teardown and passed to CoreBridge rather than using global cancellation.
    private func cancelTerminalFinalityRefresh() {
        terminalFinalityRefreshTask?.cancel()
        terminalFinalityRefreshTask = nil
        if let generation = terminalFinalityRefreshGeneration {
            core.cancelAppleCWMetaRefresh(generation: generation)
        }
        terminalFinalityRefreshGeneration = nil
        terminalFinalityRefreshTarget = nil
    }

    /// Never treat the shared `metaDetails` slot as Continue Watching authority: it can name a covered Detail
    /// page. This request-owned refresh is fenced to the current physical load and accepts only a settled,
    /// exact title/episode response before it replaces a partial navigation seed.
    private func hydrateDirectResumeMetadataForPlayerUI() {
        guard startedFromResume, let current = curMeta else { return }
        if isEpisodePlaybackContext {
            let owner = EpisodeSourceOwner(core: core, account: account)
            hydrateEpisodeSources(current, owner: owner)
            return
        }
        // Movies retain the existing detail refresh. Series source panels and navigation inventory each
        // have their own exact-video owner, and must never evict the covered Detail page's shared slot.
        core.loadMeta(
            type: current.type, id: current.libraryId,
            streamType: current.type, streamId: current.videoId
        )
    }

    private func hydrateDirectResumeSeriesInventory(force: Bool = false) {
        guard downloadedPlayback == nil else { return }
        guard (startedFromResume || force), isEpisodePlaybackContext, let launchMeta = curMeta else { return }
        cancelDirectResumeInventoryRefresh()
        directResumeInventoryRefreshTask = Task { @MainActor in
            for _ in 0..<40 {
                guard !Task.isCancelled, !playbackExited,
                      let current = curMeta,
                      current.libraryId == launchMeta.libraryId,
                      current.videoId == launchMeta.videoId else { return }
                guard let loadToken = coordinator.player?.activeLoadToken else {
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }
                let target = terminalRefreshTarget(for: current)
                guard terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                directResumeInventoryRefreshTarget = target
                let requestGeneration = core.beginAppleCWAuthoritativeMetaRefresh(
                    type: current.type, id: current.libraryId,
                    streamType: current.type, streamId: current.videoId, navigationOnly: true
                )
                directResumeInventoryRefreshGeneration = requestGeneration
                directResumeInventoryRefreshPending = true
                defer {
                    if directResumeInventoryRefreshGeneration == requestGeneration {
                        directResumeInventoryRefreshPending = false
                    }
                }
                for attempt in 0..<16 {
                    guard !Task.isCancelled,
                          terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                    let receipt = AppleCWMetaRefreshReceipt(
                        requestGeneration: core.appleCWMetaRefreshReceipt?.requestGeneration,
                        selectedMetaID: core.appleCWMetaRefreshReceipt?.selectedMetaID,
                        loadedMetaID: core.appleCWMetaRefreshReceipt?.loadedMetaID,
                        settled: core.appleCWMetaRefreshReceipt?.settled == true,
                        requestedStreamID: core.appleCWMetaRefreshReceipt?.requestedStreamID
                    )
                    if AppleCWMetaRefreshAuthorityPolicy.accepts(
                        receipt, forRequestGeneration: requestGeneration,
                        expectedLibraryID: current.libraryId, expectedStreamID: current.videoId,
                        allowCanonicalNavigationID: true
                    ), let loaded = core.appleCWMetaRefreshDetails?.appleCWNavigationMeta(
                        for: current.libraryId, streamID: current.videoId
                    ), let candidate = authoritativeBackfillRefs(loaded.videos ?? []) {
                        guard !Task.isCancelled,
                              terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                        loadedSeriesEpisodes = candidate
                        loadedSeriesVideoMetadata = loaded.videos ?? []
                        authoritativeSeriesEpisodes = (loaded.id, loaded.type, candidate)
                        if panel == .episodes && playerBrowser == nil { panelRows = rows(for: .episodes) }
                        return
                    }
                    guard attempt < 15 else { return }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                return
            }
        }
    }

    private func cancelDirectResumeInventoryRefresh() {
        clearPendingManualEpisodeNavigation(reason: "inventory refresh cancelled")
        directResumeInventoryRefreshTask?.cancel()
        directResumeInventoryRefreshTask = nil
        if let generation = directResumeInventoryRefreshGeneration {
            core.cancelAppleCWMetaRefresh(generation: generation)
        }
        directResumeInventoryRefreshGeneration = nil
        directResumeInventoryRefreshTarget = nil
        directResumeInventoryRefreshPending = false
    }

    private var terminalRefreshResult: AppleCWSeriesRefreshResult {
        if seriesInventory(from: terminalEpisodeSource, authority: terminalInventoryAuthority) != nil,
           terminalInventoryAuthority == .authoritativeFullSeries {
            return .completedWithFullInventory
        }
        return terminalFinalityRefreshUsed ? .completedWithoutFullInventory : .notAttempted
    }

    private var canExitAtKnownEpisodeBoundary: Bool {
        AppleCWSeriesTerminalPolicy.canExitPlayer(
            currentID: curMeta?.videoId,
            inventory: seriesInventory(from: terminalEpisodeSource, authority: terminalInventoryAuthority),
            refreshAttempted: terminalRefreshResult == .completedWithFullInventory)
    }

    private func presentUnavailableEpisodeInventory() {
        episodeInventoryUnavailable = true
        buffering = false
        coordinator.player?.pause()
        openPanel(.episodes)
        DiagnosticsLog.log("binge", "episode ended without usable inventory; retained player with explicit refresh action")
    }

    private func terminalSeriesDecision(for m: PlaybackMeta) -> AppleCWSeriesTerminalDecision {
        let inventory = seriesInventory(from: terminalEpisodeSource, authority: terminalInventoryAuthority)
        return AppleCWSeriesTerminalPolicy.decide(currentID: m.videoId,
                                                  inventory: inventory,
                                                  refresh: terminalRefreshResult)
    }

    private func authoritativeBackfillRefs(_ videos: [CoreVideo]) -> [PlayerEpisodeRef]? {
        guard EpisodePlaybackIdentity.appleCWSeriesInventory(
            from: videos, authority: .authoritativeFullSeries
        ) != nil else { return nil }
        let candidate = videos.map {
            PlayerEpisodeRef(id: $0.id,
                             label: "S\($0.season ?? 1)E\($0.episode ?? 0) · \($0.episodeTitle)",
                             season: $0.season,
                             episode: $0.episode, released: $0.released,
                             thumbnail: $0.thumbnail, overview: $0.overview)
        }
        guard let launch = seriesInventory(from: episodes, authority: .launch) else {
            return episodes.isEmpty ? candidate : nil
        }
        guard let candidateInventory = seriesInventory(from: candidate, authority: .authoritativeFullSeries),
              candidateInventory.ordered.count >= launch.ordered.count else { return nil }
        if candidateInventory.ordered.count == launch.ordered.count {
            guard candidateInventory.ordered == launch.ordered else { return nil }
        } else {
            guard launch.ordered.allSatisfy({ candidateInventory.ordered.contains($0) }) else { return nil }
        }
        return candidate
    }

    private func refreshTerminalSeriesInventory(for m: PlaybackMeta) {
        guard downloadedPlayback == nil else { return }
        guard let loadToken = coordinator.player?.activeLoadToken else { return }
        let mountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
        let target = terminalRefreshTarget(for: m)
        guard terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
        cancelDirectResumeInventoryRefresh()
        cancelTerminalFinalityRefresh()
        terminalFinalityRefreshTarget = target
        let requestGeneration = core.beginAppleCWAuthoritativeMetaRefresh(
            type: m.type, id: m.libraryId, streamType: m.type, streamId: m.videoId, navigationOnly: true
        )
        terminalFinalityRefreshGeneration = requestGeneration
        terminalFinalityRefreshTask = Task { @MainActor in
            guard !Task.isCancelled,
                  terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
            var candidate: (id: String, type: String, rows: [CoreVideo])?
            for attempt in 0..<16 {
                guard !Task.isCancelled,
                      terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                let receipt = AppleCWMetaRefreshReceipt(
                    requestGeneration: core.appleCWMetaRefreshReceipt?.requestGeneration,
                    selectedMetaID: core.appleCWMetaRefreshReceipt?.selectedMetaID,
                    loadedMetaID: core.appleCWMetaRefreshReceipt?.loadedMetaID,
                    settled: core.appleCWMetaRefreshReceipt?.settled == true,
                    requestedStreamID: core.appleCWMetaRefreshReceipt?.requestedStreamID
                )
                if AppleCWMetaRefreshAuthorityPolicy.accepts(
                    receipt, forRequestGeneration: requestGeneration, expectedLibraryID: m.libraryId,
                    expectedStreamID: m.videoId, allowCanonicalNavigationID: true
                ), let loaded = core.appleCWMetaRefreshDetails?.appleCWNavigationMeta(
                    for: m.libraryId, streamID: m.videoId
                ),
                   let vids = loaded.videos, !vids.isEmpty {
                    candidate = (loaded.id, loaded.type, vids)
                    break
                }
                guard attempt < 15 else { break }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled,
                      terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
            }
            guard !Task.isCancelled,
                  terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
            if let candidate, let accepted = authoritativeBackfillRefs(candidate.rows) {
                guard !Task.isCancelled,
                      terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                loadedSeriesEpisodes = accepted
                loadedSeriesVideoMetadata = candidate.rows
                authoritativeSeriesEpisodes = (candidate.id, candidate.type, accepted)
            }
            guard !Task.isCancelled,
                  terminalRefreshTargetIsCurrent(target, loadToken: loadToken),
                  ((coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0) == mountGeneration,
                  automaticHistoryDuration(owner: loadToken) != nil,
                  let current = curMeta,
                  current.libraryId == target.libraryID,
                  current.videoId == target.videoID else { return }
            switch terminalSeriesDecision(for: current) {
            case .advance(let id):
                guard !Task.isCancelled,
                      terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                guard episodeHasAired(id) else { leavePlayback(); return }
                guard goToEpisode(id, autoAdvance: true) else {
                    // A settled successor without an admitted resolver must never strand the player in the
                    // refresh task or consume the advance as a silent no-op. Series still exits fail-closed;
                    // `leavePlayback` never issues the movie-only rewind for this path.
                    DiagnosticsLog.log(
                        "binge",
                        "successor admission rejected target=\(VXProbeRedaction.identityToken(id)); leaving playback"
                    )
                    leavePlayback()
                    return
                }
            case .refresh, .keepState:
                guard !Task.isCancelled,
                      terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                if canExitAtKnownEpisodeBoundary { leavePlayback() }
                else { presentUnavailableEpisodeInventory() }
            }
        }
    }

    private var episodeIndex: Int? {
        guard let m = curMeta else { return nil }
        return AppleManualEpisodeNavigationPolicy.currentIndex(
            currentID: m.videoId,
            currentSeason: m.season,
            currentEpisode: m.episode,
            inventory: manualEpisodeNavigationInventory
        )
    }
    private var canNextEpisode: Bool { episodeIndex.map { $0 + 1 < allEpisodeRefs.count } ?? false }

    private func automaticReleaseDate(_ id: String) -> Date? {
        if let refreshed = authoritativeSeriesEpisodes?.rows.first(where: { $0.id == id }) {
            // A larger refresh also replaces the navigation list. Only a supplied
            // date may supersede the restriction on the original launch episode.
            return ReleaseAgenda.automaticEpisodeDate(refreshed.released)
                ?? ReleaseAgenda.automaticEpisodeDate(episodes.first { $0.id == id }?.released)
        }
        return ReleaseAgenda.automaticEpisodeDate(allEpisodeRefs.first { $0.id == id }?.released)
    }

    private func episodeHasAired(_ id: String) -> Bool {
        automaticReleaseDate(id).map { $0 <= Date() } ?? true
    }

    /// Seconds left until auto-advance, when the Up Next band should be on screen: only with a next
    /// episode queued, a real runtime, the play head in the final stretch, and the user hasn't chosen to
    /// sit through the credits. nil hides the band. The EOF handler does the actual advance at 0.
    private var upNextRemaining: Int? {
        guard hasStartedPlaying, !loadFailed, !upNextSuppressed, !skipEditActive,
              currentSkip?.manualOnly != true, let upNextRemainingSeconds, canNextEpisode,
              let i = episodeIndex, episodeHasAired(allEpisodeRefs[i + 1].id) else { return nil }
        return upNextRemainingSeconds
    }

    /// Body renders the Up Next countdown from this whole-second state, never from the raw clock, so a
    /// playback tick re-renders the player only when the visible second changes (the last 20 s).
    private func refreshUpNextRemaining() {
        let stretch = skipTimingPending || skipTimeline.holdsAdvance(at: timePosClock.position)
            ? nil : PlayerTickPresentation.upNextRemainingSeconds(duration: duration, position: timePosClock.position)
        if upNextRemainingSeconds != stretch { upNextRemainingSeconds = stretch }
    }
    /// The label of the episode that plays next, for the Up Next band.
    private var nextEpisodeLabel: String? {
        guard let i = episodeIndex, i + 1 < allEpisodeRefs.count else { return nil }
        return allEpisodeRefs[i + 1].label
    }

    /// The end-of-episode Up Next card: next-episode title, a countdown to auto-advance, and Play Now /
    /// Watch Credits. Shown bottom-trailing in the final stretch; touch/click, so no focus wiring needed.
    private var upNextBand: some View {
        let interactionMediaID = autoSkipMediaIdentity
        // Read through the rendered copy: this band can show with no skip prompt, and a new epoch must
        // re-render it so its buttons capture the current one.
        let interactionEpoch = autoSkipCountdownShown.epoch
        let creditSeconds: Int?
        if let segment = currentSkip, segment.kind == .credits, let remaining = autoSkipRemaining(for: segment) {
            creditSeconds = max(1, Int(remaining.rounded(.up)))
        } else {
            creditSeconds = nil
        }
        return PlayerUpNextCard(
            nextEpisodeLabel: nextEpisodeLabel, creditSeconds: creditSeconds, upNextRemaining: upNextRemaining,
            watchCredits: {
                guard hasStartedPlaying, !loadFailed,
                      autoSkipMediaIdentity == interactionMediaID,
                      autoSkipCountdown.epoch == interactionEpoch else { return }
                watchCredits()
            },
            goToNextEpisode: {
                guard hasStartedPlaying, !loadFailed,
                      autoSkipMediaIdentity == interactionMediaID,
                      autoSkipCountdown.epoch == interactionEpoch else { return }
                goToNextEpisode()
            }
        )
        .padding(.horizontal, 24).padding(.bottom, 96)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .contain)
    }
    private var canPrevEpisode: Bool { (episodeIndex ?? -1) > 0 }

    /// "Still watching?" modal: a dimming scrim plus a centered glass card with Stop / Continue. Raised
    /// after a long unattended stretch so a stream does not play all night; Continue resumes, Stop leaves.
    private var stillWatchingOverlay: some View {
        ZStack {
            VortXModalShield().ignoresSafeArea()
            VStack(spacing: 6) {
                Text("Still watching?")
                    .font(.title2.weight(.bold)).foregroundStyle(.white)
                Text("Playback paused after a long stretch with no activity.")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button { stopStillWatching() } label: {
                        Text("Stop").font(.headline.weight(.semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .vortxGlassControl(in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop watching")
                    Button { continueStillWatching() } label: {
                        Label("Continue", systemImage: "play.fill").font(.headline.weight(.semibold))
                            .foregroundStyle(Theme.Palette.onAccent)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .vortxGlassControl(in: Capsule(), active: true)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)   // Return / primary click = keep watching (macOS + HW keyboard)
                    .accessibilityLabel("Continue watching")
                }
                .padding(.top, 14)
            }
            .padding(24)
            .frame(maxWidth: 420)
            // Shared VortX warm-glass card (matches the Up Next / panel surfaces), upgrading to Liquid Glass on OS 26.
            .vortxGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous),
                        fillAlpha: VortXGlass.cardFillAlpha, shadow: .card)
            .padding(.horizontal, 32)
        }
        .transition(.opacity)
        .zIndex(200)
        .accessibilityElement(children: .contain)
    }

    private var manualEpisodeNavigationInventory: [AppleManualEpisodeNavigationCandidate] {
        episodeSnapshot.navigation
    }

    private var showsPreviousEpisodeControl: Bool {
        isEpisodePlaybackContext && (directResumeInventoryRefreshPending || canPrevEpisode)
    }

    private var showsNextEpisodeControl: Bool {
        isEpisodePlaybackContext && (directResumeInventoryRefreshPending || canNextEpisode)
    }

    private func requestManualEpisodeNavigation(_ direction: AppleManualEpisodeNavigationIntent.Direction) {
        guard isEpisodePlaybackContext, !playbackExited, let m = curMeta else { return }
        let intent = AppleManualEpisodeNavigationIntent(
            direction: direction,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadOwner: coordinator.player?.activeLoadToken.map { String(describing: $0) }
        )
        switch AppleManualEpisodeNavigationPolicy.decision(
            intent: intent,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadOwner: coordinator.player?.activeLoadToken.map { String(describing: $0) },
            currentID: m.videoId,
            currentSeason: m.season,
            currentEpisode: m.episode,
            inventory: manualEpisodeNavigationInventory,
            inventoryRefreshPending: directResumeInventoryRefreshPending
        ) {
        case .navigate(let target):
            clearPendingManualEpisodeNavigation(reason: "manual target available")
            _ = goToEpisode(target)
            return
        case .waitForInventory:
            pendingManualEpisodeNavigation = intent
            DiagnosticsLog.log("binge", "manual episode navigation queued direction=\(direction == .next ? "next" : "previous")")
        case .unavailable:
            clearPendingManualEpisodeNavigation(reason: "accepted episode boundary")
        }
    }

    private func consumePendingManualEpisodeNavigationIfReady() {
        guard let intent = pendingManualEpisodeNavigation, let m = curMeta else { return }
        let activeLoadOwner = coordinator.player?.activeLoadToken.map { String(describing: $0) }
        guard AppleManualEpisodeNavigationPolicy.owns(
            intent,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadOwner: activeLoadOwner
        ) else {
            clearPendingManualEpisodeNavigation(reason: "newer playback load")
            return
        }
        switch AppleManualEpisodeNavigationPolicy.decision(
            intent: intent,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadOwner: activeLoadOwner,
            currentID: m.videoId,
            currentSeason: m.season,
            currentEpisode: m.episode,
            inventory: manualEpisodeNavigationInventory,
            inventoryRefreshPending: directResumeInventoryRefreshPending
        ) {
        case .navigate(let target):
            pendingManualEpisodeNavigation = nil
            DiagnosticsLog.log("binge", "manual episode navigation consumed target=\(VXProbeRedaction.identityToken(target))")
            _ = goToEpisode(target)
        case .waitForInventory:
            return
        case .unavailable:
            clearPendingManualEpisodeNavigation(reason: "accepted episode boundary")
        }
    }

    private func clearPendingManualEpisodeNavigation(reason: String) {
        guard pendingManualEpisodeNavigation != nil else { return }
        pendingManualEpisodeNavigation = nil
        DiagnosticsLog.log("binge", "manual episode navigation cleared reason=\(reason)")
    }

    private func goToNextEpisode() { requestManualEpisodeNavigation(.next) }
    private func goToPrevEpisode() { requestManualEpisodeNavigation(.previous) }

    /// The episode an in-flight advance is loading, from the moment `goToEpisode` takes the retained value
    /// until the incoming file's first frame commits it. `curMeta` still names the outgoing episode for that
    /// whole window, so next-episode preparation must not run from it.
    private var episodeAdvanceInFlightTarget: String? {
        if let pending = pendingAdvance { return pending.meta.videoId }
        // The resolution owner outlives a successful admission, so it is not itself an in-flight signal.
        if switchingEpisode || episodeResolveGeneration != nil {
            return episodeResolutionTargetVideoID ?? curMeta?.videoId ?? ""
        }
        return nil
    }

    private func updateNextVideo(position: Double, accepted: Bool) {
        guard let held = preparedEpisode, let owner = preparedEpisodeSourceOwner,
              let choice = preparedEpisodeChoice, let meta = curMeta else { return }
        let key = NextVideoPreloader.Key(episode: held.meta.videoId,
                                         generation: nextEpisodePreparationGeneration, source: held.url)
        // A transient pause or buffering sample can delay a new read. Only an
        // ownership or policy change revokes a request already sent to the add-on.
        let eligible = accepted && hasStartedPlaying && !buffering && !isPaused && !scrubbing
        nextVideo.update(key, position: position, duration: duration, eligible: eligible,
                         expectedSize: held.stream.behaviorHints?.videoSize, authorized: {
            !loadFailed && !playbackExited && !effectivelyLive && !skipEditActive && !castOwnsPlayback && episodeAdvanceInFlightTarget == nil
                && !sleepAtEpisodeEnd && !upNextSuppressed && downloadedPlayback == nil
                && (coordinator.player is MPVMetalViewController
                    || (isAetherEngineActive && held.preparedRemux == nil)
                    || (coordinator.player as? AVPlayerEngineController)?.canMountBufferedVideo == true)
                && RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                      default: PreparedTransportPolicy.bakedDefault)
        }, allow: {
            if let av = coordinator.player as? AVPlayerEngineController {
                guard held.preparedRemux == nil, av.acceptsBufferedVideo(held.url, stream: held.stream) else { return false }
            }
            guard !PreparedEpisodeAttemptPolicy.needsNewSelection(
                    preparedAt: preparedEpisodeReadyAt, now: Date(), position: position, duration: duration),
                  held.debridRef == nil, held.stream.requestHeaders?.isEmpty ?? true,
                  ["mkv", "webm", "mp4", "m4v", "mov"].contains(key.source.pathExtension.lowercased()),
                  EpisodePlaybackIdentity.canIssueEpisodeSwitch(currentVideoID: meta.videoId, targetVideoID: key.episode,
                                                                currentURL: curURL, targetURL: key.source),
                  playbackMutationTarget.stillOwnsCurrentContext(core: core), ownsWatchedRelease,
                  choice == seriesStickyKey.map({ SeriesSourceSticky.currentSnapshot(for: $0) }), canNextEpisode,
                  WatchedRelease.isSuccessor(key.episode, after: meta.videoId,
                                             in: allEpisodeRefs.map { ($0.id, $0.season, $0.episode) },
                                             releaseDate: automaticReleaseDate(key.episode)),
                  owner.watchedRelease(choice)?.admitsPrepared(held.stream, url: key.source, base: held.engineAddonBase) == true,
                  !PlaybackTitleQueue.shared.ownsActive(playbackQueueToken, meta: meta),
                  !BingePrefetchArmGate.stillWatchingDue(promptEnabled: stillWatchingPromptEnabled,
                      consecutiveAutoAdvances: consecutiveAutoAdvances, after: stillWatchingAfterEpisodes)
            else { return false }
            return true
        }, current: { owner.isCurrent })
    }

    /// Arms the libmpv prefetch of the next episode (BingePrefetchHandoff.swift) on a tick whose end would
    /// auto-advance to the prepared episode, once that episode's URL can no longer change before the advance.
    /// The controller arms once per load and refuses another request identity.
    private func armBingePrefetchIfEligible(position: Double) {
        guard let mpv = coordinator.player as? MPVMetalViewController, mpv.bingePrefetchCanArm,
              BingePrefetchConfig.isEnabled(platform: .current, feature: { RemoteConfig.snapshot.isFeatureOn($0, default: $1) }),
              PreparedEpisodeAttemptPolicy.isTransportRefreshWindow(position: position, duration: duration),
              canNextEpisode, let i = episodeIndex else { return }
        let nextID = allEpisodeRefs[i + 1].id
        let prepared = preparedEpisode?.meta.videoId == nextID ? preparedEpisode : nil
        guard let held = prepared, episodeHasAired(nextID), held.debridRef == nil, preparedEpisodeSourceOwner?.isCurrent == true,
              preparedEpisodeChoice == seriesStickyKey.map({ SeriesSourceSticky.currentSnapshot(for: $0) }),
              let selection = EpisodePreparationSelection(held.stream),
              selection.speculativeURL == held.url else { return }
        let finalEnabled = RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                             default: PreparedTransportPolicy.bakedDefault)
        let refreshes = prepared.map {
            finalEnabled && PreparedTransportPolicy.refreshesNearCredits(
                url: $0.url, requestHeaders: $0.stream.requestHeaders, rawTorrent: $0.isRawTorrent)
        } ?? false
        // The same URL and headers loadIntoPlayer will hand libmpv at the advance.
        let finalTransport = prepared.flatMap { value in
            (value.stream.requestHeaders?.isEmpty ?? true)
                ? PreparedTransportPolicy.adoptedURL(value.transport, episodeID: nextID, sourceURL: value.url,
                                                     enabled: finalEnabled, now: Date())
                : nil
        }
        let opened = prepared.map { value in
            finalTransport.map { (url: $0, headers: nil) } ?? playback(for: value.url, headers: value.stream.requestHeaders)
        }
        // The end-of-file branch's own route, one tick ahead (BingeEpisodeEndRoute).
        let endState = BingeEpisodeEndState(
            sleepAtEpisodeEnd: sleepAtEpisodeEnd, upNextSuppressed: upNextSuppressed, skipEditActive: skipEditActive,
            queueOwnsTitle: curMeta.map { PlaybackTitleQueue.shared.ownsActive(playbackQueueToken, meta: $0) } ?? false,
            downloadedEpisode: downloadedPlayback != nil && isEpisodePlaybackContext,
            nextEpisodeAvailable: canNextEpisode, playbackExited: playbackExited
        )
        let advanceIdle = episodeAdvanceInFlightTarget == nil
        let candidate = BingePrefetchArmCandidate(
            enabled: true,
            libmpvLane: true,
            live: effectivelyLive,
            inArmWindow: true,
            autoplayAdvances: BingeEpisodeEndRoute.route(endState) == .nextEpisode,
            stillWatchingDue: BingePrefetchArmGate.stillWatchingDue(
                promptEnabled: stillWatchingPromptEnabled, consecutiveAutoAdvances: consecutiveAutoAdvances,
                after: stillWatchingAfterEpisodes),
            advanceInFlight: !advanceIdle,
            transportSettled: nextEpisodeAttemptPolicy.isTransportSettled(
                targetEpisodeID: nextID, retainedRefreshesTransport: refreshes),
            url: opened?.url
        )
        guard BingePrefetchArmGate.hold(candidate) == nil, let prepared, let opened,
              mpv.armBingePrefetch(url: opened.url, headers: opened.headers) else { return }
        bingePrefetchArm = BingePrefetchArmRecord(episodeID: nextID, sourceURL: prepared.url,
                                                  finalTransport: finalTransport,
                                                  resolvedAt: finalTransport == nil ? nil : prepared.transport?.resolvedAt)
    }

    /// Prepare the next episode through a bounded retry policy. Playback ticks may call this repeatedly,
    /// but only one active attempt, two delayed retries, and one final credits attempt can be admitted. A
    /// ready value is re-warmed in place once in the late re-warm window and refreshed once it is thirty
    /// minutes old. A refresh keeps the same source: the old value stays retained until a same-source re-warm
    /// succeeds, and a definite HTTP error on that re-warm drops it so the advance resolves cold.
    private func warmNextIfNeeded() {
        guard downloadedPlayback == nil else { return }
        guard let warm = warmNextEpisode, canNextEpisode, let i = episodeIndex else { return }
        let nextID = allEpisodeRefs[i + 1].id
        guard preparingEpisodeID != nextID else { return }
        // This runs on every accepted tick past the prepare gate. The attempt policy decides on a copy
        // first: the source owner below snapshots every installed add-on manifest, so it is built only
        // when the policy would launch an attempt or change its own state.
        var evaluated = nextEpisodeAttemptPolicy
        let replaceForAdvance = warmedEpisodeID == nextID && preparedEpisode?.isRawTorrent == false
            && PreparedEpisodeAttemptPolicy.needsNewSelection(
                preparedAt: preparedEpisodeReadyAt, now: Date(), position: currentTime, duration: duration)
        if warmedEpisodeID == nextID,
           !PreparedEpisodeAttemptPolicy.preparedValueIsFresh(
            preparedAt: preparedEpisodeReadyAt, now: Date()
           ) {
            evaluated.preparedValueExpired()
        }
        let now = ProcessInfo.processInfo.systemUptime
        let attempt = evaluated.evaluate(
            targetEpisodeID: nextID,
            position: currentTime,
            duration: duration,
            now: now,
            advanceInFlightTo: episodeAdvanceInFlightTarget,
            retainedIsRawTorrent: preparedEpisode?.meta.videoId == nextID && preparedEpisode?.isRawTorrent == true,
            retainedRefreshesTransport: preparedEpisode.map {
                $0.meta.videoId == nextID
                    && RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                         default: PreparedTransportPolicy.bakedDefault)
                    && PreparedTransportPolicy.refreshesNearCredits(
                        url: $0.url, requestHeaders: $0.stream.requestHeaders, rawTorrent: $0.isRawTorrent)
            } ?? false,
            replaceForAdvance: replaceForAdvance
        )
        guard attempt != nil || evaluated != nextEpisodeAttemptPolicy else { return }
        guard !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
        let choice = seriesStickyKey.map { SeriesSourceSticky.currentSnapshot(for: $0) }
        guard ownsWatchedRelease, WatchedRelease.isSuccessor(
            nextID, after: curMeta?.videoId, in: allEpisodeRefs.map { ($0.id, $0.season, $0.episode) },
            releaseDate: automaticReleaseDate(nextID)
        ) else { return }
        let sourceOwner: EpisodeSourceOwner
        if attempt?.refreshesReadyValue == true || replaceForAdvance {
            // Never stamp a retained URL and its headers with a newly captured account or inventory.
            guard let retainedOwner = preparedEpisodeSourceOwner, retainedOwner.isCurrent,
                  preparedEpisodeChoice == choice, preparedEpisode?.meta.videoId == nextID else {
                invalidatePreparedEpisode(reason: "retained preparation owner changed")
                return
            }
            sourceOwner = retainedOwner
        } else {
            sourceOwner = EpisodeSourceOwner(core: core, account: account)
        }
        guard sourceOwner.isCurrent else { return }
        nextEpisodeAttemptPolicy = evaluated
        guard let attempt else { return }
        let originID = curMeta?.videoId
        // The Kids content guard runs inside the ranking; the Up next pick records which guard it passed.
        let kidsAtRank = ProfileStore.activeIsKids()
        let generation = nextEpisodePreparationGeneration
        let mountIsOnDevice: Bool
        if case .onDevice = VortXExternalEngine.shared.mountPlan {
            mountIsOnDevice = true
        } else {
            mountIsOnDevice = false
        }
        let request = attempt.preparationRequest(
            protectedTorrentHash: currentTorrentHash,
            preparedRemuxGeneration: UInt64(max(0, generation)),
            prepareLocalAVPlayerRemux: coordinator.player is AVPlayerEngineController
                && mountIsOnDevice,
            // A refresh that ranks the same raw torrent again must not let its own cleanup remove the
            // engine the retained value (or the advance that consumes it) streams from.
            retainedTorrentLease: preparedEpisode?.torrentPreparationLease
        )
        // A refresh re-warms the value the viewer will advance into; it never selects a source again.
        let retained = attempt.refreshesReadyValue ? preparedEpisode : nil
        let rewarm = rewarmNextEpisode
        preparingEpisodeID = nextID
        DiagnosticsLog.log("binge", "next prepare trigger target=\(VXProbeRedaction.identityToken(nextID)) generation=\(generation) attempt=\(attempt.sequence) credits=\(attempt.nearCredits ? "Y" : "N") refresh=\(attempt.refreshesReadyValue ? "Y" : "N")")
        nextEpisodePreparationTask = Task { @MainActor in
            guard sourceOwner.isCurrent, SeriesSourceSticky.admits(choice), episodeHasAired(nextID) else {
                if generation == nextEpisodePreparationGeneration, preparingEpisodeID == nextID {
                    invalidatePreparedEpisode(reason: "source owner retired before preparation")
                }
                return
            }
            var rewarmOutcome: PreparedEpisodeRewarm?
            let result: PlayerEpisodeStream?
            if attempt.refreshesReadyValue {
                // A refresh cannot select another release or authorize provider work.
                if let retained, let rewarm {
                    rewarmOutcome = await SeriesSourceSticky.$resolvingChoice.withValue(choice) {
                        () async -> PreparedEpisodeRewarm in
                        await rewarm(retained, request)
                    }
                }
                result = rewarmOutcome?.refreshed
            } else {
                result = await SeriesSourceSticky.$resolvingChoice.withValue(choice) {
                    await warm(request)
                }
            }
            guard sourceOwner.isCurrent, preparingEpisodeID == nextID,
                  PreparedEpisodeRetentionPolicy.ownsCompletion(
                    capturedGeneration: generation,
                    currentGeneration: nextEpisodePreparationGeneration,
                    capturedOriginEpisodeID: originID,
                    currentOriginEpisodeID: curMeta?.videoId,
                    canceled: Task.isCancelled
              ), SeriesSourceSticky.admits(choice) else {
                retirePreparedTorrentEngine(result?.torrentPreparationLease, reason: "stale completion")
                result?.preparedRemux?.abandon(reason: "stale iOS preparation completion")
                if generation == nextEpisodePreparationGeneration, preparingEpisodeID == nextID {
                    invalidatePreparedEpisode(reason: "continuity changed during preparation")
                }
                return
            }
            preparingEpisodeID = nil
            let accepted = result.map {
                episodeHasAired(nextID) && PreparedEpisodeRetentionPolicy.admitsPreparedValue(
                    requestedEpisodeID: nextID,
                    returnedEpisodeID: $0.meta.videoId
                ) && sourceOwner.watchedRelease(choice)?.admitsPrepared(
                    $0.stream, url: $0.url, base: $0.engineAddonBase
                ) == true
            } ?? false
            // A refresh may renew the retained value only with the same source. A refreshed value naming any
            // other source completes as kept previous, so the retained value, its readiness time and the
            // persisted Up next pick stay as they were, and the rejected branch retires the refresh lease.
            var admitted = true
            if attempt.refreshesReadyValue, accepted, let result {
                admitted = false
                if let current = preparedEpisode {
                    admitted = PreparedEpisodeRetentionPolicy.admitsRefreshReplacement(
                        retained: current.preparedSourceIdentity,
                        refreshed: result.preparedSourceIdentity
                    )
                }
                if !admitted {
                    DiagnosticsLog.log("binge", "next prepare refresh rejected reason=identity target=\(VXProbeRedaction.identityToken(nextID)) generation=\(generation) attempt=\(attempt.sequence)")
                }
            }
            let completedAt = ProcessInfo.processInfo.systemUptime
            let completion = nextEpisodeAttemptPolicy.complete(
                attempt,
                succeeded: accepted && admitted && completedAt < request.deadline,
                now: completedAt
            )
            // A late refusal cannot invalidate a retained value either.
            if completedAt >= request.deadline { rewarmOutcome = nil }
            if case .rejectedTorrent? = rewarmOutcome {
                nextEpisodeAttemptPolicy.retainedValueDied()
                invalidatePreparedEpisode(reason: "raw torrent rewarm refused", resetAttemptPolicy: false)
                return
            }
            if attempt.refreshesReadyValue, let status = rewarmOutcome?.failureStatus {
                let target = VXProbeRedaction.identityToken(nextID)
                switch nextEpisodeAttemptPolicy.rewarmRefused(attempt, statusCode: status,
                                                              now: ProcessInfo.processInfo.systemUptime) {
                case .deadLink:
                    // The server says the retained link is gone (404, 410, or a 403 its second probe
                    // repeated). Drop it so the advance resolves cold instead of loading a dead link; no new
                    // preparation runs for this target.
                    nextEpisodeAttemptPolicy.retainedValueDied()
                    invalidatePreparedEpisode(reason: "rewarm dead link status=\(status)", resetAttemptPolicy: false)
                    return
                case .retryScheduled(let at):
                    // A busy or failing server (or a first 403) says nothing about the link: keep the value
                    // and warm it once more after the backoff.
                    let retryIn = Int((at - ProcessInfo.processInfo.systemUptime).rounded())
                    DiagnosticsLog.log("binge", "next prepare rewarm transient status=\(status) target=\(target) attempt=\(attempt.sequence) retryInS=\(retryIn)")
                case .kept:
                    DiagnosticsLog.log("binge", "next prepare rewarm kept status=\(status) target=\(target) attempt=\(attempt.sequence)")
                }
            }
            guard accepted, completion == .ready, let result else {
                retirePreparedTorrentEngine(result?.torrentPreparationLease, reason: "rejected completion")
                result?.preparedRemux?.abandon(reason: "rejected iOS preparation completion")
                DiagnosticsLog.log("binge", "next prepare empty target=\(VXProbeRedaction.identityToken(nextID)) generation=\(generation) attempt=\(attempt.sequence) outcome=\(String(describing: completion))")
                return
            }
            if let previousLease = preparedEpisode?.torrentPreparationLease,
               previousLease !== result.torrentPreparationLease {
                if let refreshedLease = result.torrentPreparationLease,
                   refreshedLease.hash.caseInsensitiveCompare(previousLease.hash) == .orderedSame {
                    // A refresh of the same raw torrent re-created the same engine under its new lease.
                    // Retire only the old receipt; removing the engine would strand the refreshed value.
                    previousLease.abandon()
                } else {
                    retirePreparedTorrentEngine(previousLease, reason: "replacement prepared value")
                }
            }
            // An add-on can reuse its URL for a new file. Only a rewarm of the
            // retained selection can keep bytes from the previous receipt.
            if preparedEpisode != nil, !attempt.refreshesReadyValue { nextVideo.invalidate() }
            preparedEpisode?.preparedRemux?.abandon(reason: "replacement prepared episode")
            warmedEpisodeID = nextID
            preparedEpisode = result
            preparedEpisodeReadyAt = Date()
            persistPreparedPick(result, originVideoID: originID, choice: choice, kidsAtRank: kidsAtRank)
            preparedEpisodeSourceOwner = sourceOwner
            preparedEpisodeChoice = choice
            DiagnosticsLog.log("binge", "next prepare ready target=\(VXProbeRedaction.identityToken(nextID)) host=\(result.url.host ?? "-") generation=\(generation)")
            DiagnosticsLog.log("binge", "next prepare pick " + BingePickDiagnostics.describe(
                result.stream, resolvedURL: result.url, season: result.meta.season, episode: result.meta.episode,
                desiredAudio: choice?.audioLanguage, chosenBingeGroup: choice?.bingeGroup,
                chosenAddon: choice?.addon, supplyingAddon: result.supplyingAddon))
        }
    }

    private func takePreparedEpisode(for videoID: String) -> PlayerEpisodeStream? {
        let choiceIsCurrent = preparedEpisodeChoice == seriesStickyKey.map { SeriesSourceSticky.currentSnapshot(for: $0) }
        // A value prepared long ago (the player sat paused, or the Mac slept) carries a link and a ranking
        // that may no longer hold. Past thirty minutes it is never consumed; the cold resolver runs instead.
        let fresh = PreparedEpisodeAttemptPolicy.preparedValueIsFresh(
            preparedAt: preparedEpisodeReadyAt, now: Date()
        )
        if preparedEpisode != nil, !fresh {
            let age = preparedEpisodeReadyAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
            DiagnosticsLog.log("binge", "next prepare stale target=\(VXProbeRedaction.identityToken(videoID)) age=\(age)s; resolving cold")
        }
        let permitted = preparedEpisode.map {
            preparedEpisodeSourceOwner?.watchedRelease(preparedEpisodeChoice)?.admitsPrepared(
                $0.stream, url: $0.url, base: $0.engineAddonBase
            ) == true
        } ?? false
        let result = permitted && fresh && choiceIsCurrent && preparedEpisodeSourceOwner?.isCurrent == true && PreparedEpisodeRetentionPolicy.consumes(
            requestedEpisodeID: videoID,
            preparedEpisodeID: preparedEpisode?.meta.videoId
        ) ? preparedEpisode : nil
        if result == nil {
            retirePreparedTorrentEngine(
                preparedEpisode?.torrentPreparationLease,
                reason: "different episode requested"
            )
            preparedEpisode?.preparedRemux?.abandon(reason: "different episode requested")
        }
        nextEpisodePreparationGeneration &+= 1
        nextEpisodePreparationTask?.cancel()
        nextEpisodePreparationTask = nil
        preparingEpisodeID = nil
        preparedEpisode = nil
        preparedEpisodeReadyAt = nil
        preparedEpisodeSourceOwner = nil
        preparedEpisodeChoice = nil
        warmedEpisodeID = nil
        nextEpisodeAttemptPolicy.reset()
        if result != nil {
            // Consumed in session. If this advance never plays, Up next resolves cold rather than retrying it.
            removePersistedPreparedPick()
            DiagnosticsLog.log("binge", "next prepare consumed target=\(VXProbeRedaction.identityToken(videoID))")
        }
        return result
    }

    /// Keep the ready value for Continue Watching "Up next" after this player exits (iOS and macOS). Only a
    /// remote link with its own episode identity is kept, device-local and per profile.
    private func persistPreparedPick(
        _ prepared: PlayerEpisodeStream,
        originVideoID: String?,
        choice: SeriesSourceSticky.Snapshot?,
        kidsAtRank: Bool
    ) {
        // Never a link that closes with this player (a native usenet lease), and only under one Kids setting
        // for the whole ranking, so Up next can tell which content guard the pick passed.
        guard !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let originVideoID, let choice, choice.seriesKey == prepared.meta.libraryId,
              kidsAtRank == ProfileStore.activeIsKids(),
              PreparedEpisodePickPolicy.isPersistable(
                  url: prepared.url, processOwnedLink: prepared.debridRef?.nativeUsenetLease != nil
              ) else { return }
        let ref = prepared.debridRef
        let rawTorrent = ref == nil && prepared.stream.isTorrent
        let file = StreamRanking.episodeFile(prepared.stream)
        PreparedEpisodePickStore.record(PreparedEpisodePick(
            seriesID: prepared.meta.libraryId, originVideoID: originVideoID,
            videoID: prepared.meta.videoId, url: prepared.url.absoluteString, title: prepared.title,
            name: prepared.meta.name, type: prepared.meta.type,
            season: prepared.meta.season, episode: prepared.meta.episode, poster: prepared.meta.poster,
            qualityText: StreamRanking.signature(prepared.stream),
            bingeGroup: prepared.stream.behaviorHints?.bingeGroup,
            headers: prepared.stream.requestHeaders, torrent: rawTorrent,
            infoHash: rawTorrent ? prepared.stream.infoHash : ref?.infoHash,
            fileIdx: rawTorrent ? prepared.stream.fileIdx : ref?.fileIdx,
            debridService: ref?.service.rawValue,
            debridOrigin: InstalledDebridAccess.shared.playbackSlot(for: ref?.installedServiceID),
            debridFileId: ref?.fileId, debridTorrentId: ref?.torrentId,
            preparedAt: Date(),
            stickyAddon: choice.addon, stickyBingeGroup: choice.bingeGroup,
            stickyAudioLanguage: choice.audioLanguage, stickyResolution: choice.resolution,
            supplyingAddon: prepared.supplyingAddon, watchedClass: choice.watchedClass?.rawValue,
            installation: prepared.engineAddonBase.flatMap { PlaybackInstallation.token(for: $0, profile: choice.profile) },
            measuredResolution: choice.measuredResolution, displayedHeight: choice.displayedHeight,
            preparedForKids: kidsAtRank,
            fileEvidence: .init(height: file.height, sourceGrade: file.grade?.rawValue,
                                releaseTeamKey: file.teamKey, numberedFileKey: file.numberedFileKey,
                                declaredAudioLanguage: StreamRanking.declaredEpisodeAudio(prepared.stream, language: choice.audioLanguage))
        ), profileID: ProfileStore.shared.activeID)
    }

    private func removePersistedPreparedPick() {
        guard let key = seriesStickyKey, !playbackExited,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
        PreparedEpisodePickStore.remove(seriesID: key, profileID: ProfileStore.shared.activeID)
    }

    private func invalidatePreparedEpisode(
        reason: String,
        keepPersistedPick: Bool = false,
        resetAttemptPolicy: Bool = true
    ) {
        nextVideo.invalidate()
        // Every in-session reason (source, audio, continuity, owner change) also retires the persisted pick.
        if !keepPersistedPick { removePersistedPreparedPick() }
        nextEpisodePreparationGeneration &+= 1
        nextEpisodePreparationTask?.cancel()
        nextEpisodePreparationTask = nil
        preparingEpisodeID = nil
        retirePreparedTorrentEngine(preparedEpisode?.torrentPreparationLease, reason: reason)
        preparedEpisode?.preparedRemux?.abandon(reason: reason)
        preparedEpisode = nil
        preparedEpisodeReadyAt = nil
        preparedEpisodeSourceOwner = nil
        preparedEpisodeChoice = nil
        warmedEpisodeID = nil
        // A dead retained link keeps the policy's spent state, so the advance resolves cold.
        if resetAttemptPolicy { nextEpisodeAttemptPolicy.reset() }
        DiagnosticsLog.log("binge", "next prepare invalidated reason=\(reason)")
    }

    private func retirePreparedTorrentEngine(
        _ lease: PreparedTorrentEngineLease?,
        reason: String
    ) {
        guard let lease, lease.abandon() else { return }
        let protected = lease.protectsPlayingEngine
            || currentTorrentHash?.caseInsensitiveCompare(lease.hash) == .orderedSame
        if !protected { closeTorrent(hash: lease.hash) }
        DiagnosticsLog.log(
            "binge",
            "next prepare torrent retired target=\(VXProbeRedaction.identityToken(lease.request.episodeID)) attempt=\(lease.request.attemptSequence) remove=\(protected ? "N" : "Y") reason=\(reason)"
        )
    }

    private func preparedTorrentLeaseIsAdmissible(
        _ episode: PlayerEpisodeStream,
        requestedEpisodeID: String
    ) -> Bool {
        guard let lease = episode.torrentPreparationLease else { return true }
        guard let request = episode.preparationRequest,
              request.episodeID == requestedEpisodeID else { return false }
        return lease.canAdmit(
            episodeID: requestedEpisodeID,
            attemptSequence: request.attemptSequence
        )
    }

    private var currentEpisodeResolutionOwner: EpisodeResolutionOwner? {
        guard let videoID = episodeResolutionTargetVideoID else { return nil }
        return EpisodeResolutionOwner(
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: resumeRetryGeneration,
            videoID: videoID
        )
    }

    private func armEpisodeResolutionDeadline(owner: EpisodeResolutionOwner, budget: EpisodeResolutionBudget) {
        episodeResolutionTask?.cancel()
        episodeResolutionDeadlineTask?.cancel()
        episodeResolutionOwner = owner
        episodeResolutionTargetVideoID = owner.videoID
        episodeResolutionAdmitted = false
        episodeResolutionDeadlineTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0, budget.deadline - ProcessInfo.processInfo.systemUptime)))
            guard !Task.isCancelled else { return }
            let decision = EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: currentEpisodeResolutionOwner,
                pendingVideoID: episodeResolutionTargetVideoID,
                admitted: episodeResolutionAdmitted,
                exited: playbackExited
            )
            guard decision == .timeOut else { return }
            episodeResolutionTask?.cancel()
            episodeResolutionTask = nil
            episodeResolutionDeadlineTask = nil
            episodeResolutionOwner = nil
            episodeResolutionSourceIsCurrent = nil
            episodeResolutionTargetVideoID = nil
            episodeResolutionAdmitted = false
            episodeResolveGeneration = nil
            pendingAdvance = nil
            if restoreSupersededAdvance() { return }
            switchingEpisode = false
            reconnecting = false
            buffering = false
            failedEpisodeResolutionID = owner.videoID
            loadErrorMsg = "No playable source resolved within \(Int(Self.episodeResolutionDeadlineSeconds)) seconds."
            DiagnosticsLog.log(
                "binge",
                "episode resolve deadline reached before player admission for \(VXProbeRedaction.identityToken(owner.videoID)) origin=\(budget.origin.rawValue) elapsed=\(Int(budget.elapsed(at: ProcessInfo.processInfo.systemUptime)))s"
            )
            presentTerminalLoadFailure()
        }
    }

    private func admitEpisodeResolutionIfCurrent(loadToken: PlayerLoadToken) {
        guard let owner = episodeResolutionOwner,
              owner == currentEpisodeResolutionOwner,
              episodeResolutionTargetVideoID == owner.videoID,
              pendingAdvance?.meta.videoId == owner.videoID,
              pendingAdvance?.loadToken == loadToken,
              coordinator.player?.activeLoadToken == loadToken else { return }
        episodeResolutionAdmitted = true
        episodeResolutionDeadlineTask?.cancel()
        episodeResolutionDeadlineTask = nil
    }

    private func invalidateEpisodeResolution() {
        clearPendingManualEpisodeNavigation(reason: "episode resolution cancelled")
        episodeResolutionTask?.cancel()
        episodeResolutionDeadlineTask?.cancel()
        episodeResolutionTask = nil
        episodeResolutionDeadlineTask = nil
        episodeResolutionOwner = nil
        episodeResolutionSourceIsCurrent = nil
        episodeResolutionTargetVideoID = nil
        episodeResolutionAdmitted = false
    }

    private func invalidateEpisodeWorkForExit() {
        episodeSourceHydrationTask?.cancel()
        episodeSourceHydrationTask = nil
        episodeSourceHydrationGeneration = UUID()
        persistenceBlockedForExit = hasUncommittedIssuedMedia
        playbackExited = true
        firstFrameCover.retire()
        invalidateEpisodeResolution()
        episodeSwitchGeneration &+= 1
        episodeResolveGeneration = nil
        resumeRetryGeneration &+= 1
        deferredResumeAttempt.invalidate()
        autoRetryTask?.cancel()
        pendingAdvance = nil
        supersededAdvance = nil
        failedEpisodeResolutionID = nil
        switchingEpisode = false
        coordinator.player?.invalidateLoadToken()
        // Exit keeps the persisted pick: it is what Continue Watching "Up next" starts directly.
        nextVideo.stop()
        invalidatePreparedEpisode(reason: "player exit", keepPersistedPick: true)
    }

    private func currentEpisodeSourceSnapshot() -> EpisodeSourceSnapshot {
        let stream = currentStream
        return EpisodeSourceSnapshot(
            url: curURL, headers: curHeaders, stream: stream, debridRef: curDebridRef,
            hint: curHint, binge: curBingeState, isTorrent: curIsTorrent,
            engineVideoID: enginePlayerVideoId,
            engineAddonBase: stream.flatMap { engineAddonBase(for: $0, groups: mountedSourceEvidence) }
        )
    }

    private func restoreEpisodeSourceSnapshot(_ source: EpisodeSourceSnapshot,
                                              for pending: PendingEpisodeAdvance) {
        curURL = source.url
        curHeaders = source.headers
        curSourceStream = source.stream
        mountedInstallation = source.engineAddonBase.flatMap {
            PlaybackInstallation.token(for: $0, profile: ProfileStore.shared.activeID?.uuidString ?? "")
        }
        curDebridRef = source.debridRef
        curHint = source.hint
        curBingeState = source.binge
        curIsTorrent = source.isTorrent
        if let stream = source.stream {
            let succeeded = core.loadEnginePlayer(
                for: stream, videoId: pending.meta.videoId, libraryId: pending.meta.libraryId,
                base: source.engineAddonBase, resolvedURL: source.debridRef?.url
            )
            enginePlayerVideoId = EpisodePlaybackIdentity.boundVideoID(
                requestedVideoID: pending.meta.videoId, bindingSucceeded: succeeded
            )
        } else {
            enginePlayerVideoId = source.engineVideoID
        }
    }

    @discardableResult
    private func restoreSupersededAdvance() -> Bool {
        guard let superseded = supersededAdvance,
              !superseded.pending.terminal,
              PlayerLoadProvenanceState.accepts(
                callbackToken: superseded.pending.loadToken,
                activeToken: coordinator.player?.activeLoadToken
              ) else {
            supersededAdvance = nil
            return false
        }
        pendingAdvance = superseded.pending
        restoreEpisodeSourceSnapshot(superseded.source, for: superseded.pending)
        supersededAdvance = nil
        failedEpisodeResolutionID = nil
        switchingEpisode = true
        reconnecting = true
        buffering = true
        return true
    }

    /// Switch to another episode in place: flush the current position, resolve the episode through the
    /// caller, then hot-swap the source and record against the new episode. No cover teardown - the
    /// chrome stays put and only the video reloads, the same feel as an in-player source switch.
    @discardableResult
    private func goToEpisode(_ videoId: String, autoAdvance: Bool = false,
                             origin: EpisodeResolutionBudget.Origin? = nil) -> Bool {
        guard downloadedPlayback == nil else { return false }
        // Between taking the preload and issuing the load there is no pendingAdvance yet.
        // Play Now and EOF can both arrive in that window. Keep the original task and deadline.
        if origin != .retry, origin != .languageRecovery, !loadFailed,
           let owner = episodeResolutionOwner, owner.videoID == videoId,
           episodeResolveGeneration == owner.episodeGeneration,
           episodeResolutionTask?.isCancelled == false,
           episodeResolutionSourceIsCurrent?() == true,
           EpisodeResolutionBudget.protectsPendingResolution(
               deadlineScheduled: episodeResolutionDeadlineTask?.isCancelled == false,
               owner: owner, currentOwner: currentEpisodeResolutionOwner,
               admitted: episodeResolutionAdmitted, exited: playbackExited) {
            DiagnosticsLog.log("binge", "episode reentry joined before player admission")
            return true
        }
        // Another episode reached in place is a binge pick; a retry or audio restart of this one keeps its scope.
        let advancesEpisode = videoId != curMeta?.videoId
        episodeInventoryUnavailable = false
        playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        cancelDirectResumeInventoryRefresh()
        clearPendingManualEpisodeNavigation(reason: "episode replacement")
        let refreshedMetadata = loadedSeriesVideoMetadata.first { $0.id == videoId }
        let resolverRoute: AppleEpisodeResolverAdmission.Route<PlayerEpisodeStream>? =
            AppleEpisodeResolverAdmission.route(
                videoID: videoId,
                refreshedMetadata: refreshedMetadata,
                idResolver: loadEpisode,
                metadataResolver: loadEpisodeWithMetadata
            )
        guard !playbackExited, resolverRoute != nil else {
            if !playbackExited { DiagnosticsLog.log("binge", "episode advance declined reason=missing-route") }
            return false
        }
        loadFailed = false
        if let pending = pendingAdvance,
           PreparedEpisodeRetentionPolicy.isPendingReentry(
            requestedEpisodeID: videoId,
            pendingEpisodeID: pending.meta.videoId,
            pendingIssued: pending.issued,
            pendingTerminal: pending.terminal,
            activeLoadMatches: PlayerLoadProvenanceState.accepts(
                callbackToken: pending.loadToken,
                activeToken: coordinator.player?.activeLoadToken
            )
           ) {
            DiagnosticsLog.log(
                "binge",
                "episode reentry ignored target=\(VXProbeRedaction.identityToken(videoId)); retained preparation preserved"
            )
            return true
        }
        // Keep this through nil results, duplicate outgoing files and rejected player commands.
        // Only an accepted replacement (or a restored healthy pending owner) may clear it.
        failedEpisodeResolutionID = videoId
        if languageRejectedEpisodeID != videoId || !autoAdvance {
            languageRejectedEpisodeID = videoId
            languageRejectedStreams = []
        }
        let choice = seriesStickyKey.map { SeriesSourceSticky.currentSnapshot(for: $0) }
        let ownsRelease = ownsWatchedRelease
        guard ownsRelease, !autoAdvance || origin == .languageRecovery || WatchedRelease.isSuccessor(
            videoId, after: curMeta?.videoId, in: allEpisodeRefs.map { ($0.id, $0.season, $0.episode) },
            releaseDate: automaticReleaseDate(videoId)
        ) else {
            DiagnosticsLog.log("binge", "episode advance declined reason=" + (ownsRelease ? "successor" : "release"))
            loadErrorMsg = "Choose a source for this episode."
            presentTerminalLoadFailure()
            return false
        }
        let rejectedStreams = languageRejectedStreams
        let heldGeneration = nextEpisodePreparationGeneration
        let retainedPreparedEpisode = takePreparedEpisode(for: videoId)
        let buffered = nextVideo.take(retainedPreparedEpisode.map {
            .init(episode: $0.meta.videoId, generation: heldGeneration, source: $0.url)
        })
        if let pending = pendingAdvance,
           IssuedPendingEpisodeReentryPolicy.shouldPreserve(
            issued: pending.issued, terminal: pending.terminal
           ),
           PlayerLoadProvenanceState.accepts(
            callbackToken: pending.loadToken,
            activeToken: coordinator.player?.activeLoadToken
           ) {
            supersededAdvance = SupersededEpisodeAdvance(
                pending: pending, source: currentEpisodeSourceSnapshot()
            )
            // Move the active uncommitted load instead of copying it. Terminal callbacks during the newer
            // resolve now update the one superseded owner, so a timeout cannot revive a stale non-terminal copy.
            pendingAdvance = nil
        }
        switchingEpisode = true
        episodeSwitchGeneration &+= 1
        let episodeGeneration = episodeSwitchGeneration
        episodeResolveGeneration = episodeGeneration
        resumeRetryGeneration &+= 1
        let mediaGeneration = resumeRetryGeneration
        let resolutionOwner = EpisodeResolutionOwner(
            episodeGeneration: episodeGeneration,
            sourceGeneration: mediaGeneration,
            videoID: videoId
        )
        let resolutionBudget = EpisodeResolutionBudget(episodeID: videoId,
            origin: origin ?? (autoAdvance ? .automatic : .manual), now: ProcessInfo.processInfo.systemUptime)
        let sourceOwner = EpisodeSourceOwner(core: core, account: account)
        let sourceReceipt = EpisodeSourceReceipt(videoID: videoId, owner: sourceOwner)
        armEpisodeResolutionDeadline(owner: resolutionOwner, budget: resolutionBudget)
        episodeResolutionSourceIsCurrent = { sourceOwner.isCurrent && SeriesSourceSticky.admits(choice) }
        DiagnosticsLog.log("binge", "episode resolve begin target=\(VXProbeRedaction.identityToken(videoId)) origin=\(resolutionBudget.origin.rawValue) budget=\(Int(Self.episodeResolutionDeadlineSeconds))s prepared=\(retainedPreparedEpisode != nil)")
        autoRetryTask?.cancel()
        if duration > 0, currentTime > 0 { reportProgress(currentTime) }   // flush the outgoing episode (floor-guarded)
        withAnimation { panel = nil }
        buffering = true; reconnecting = true; reconnectMsg = "Loading episode…"
        episodeResolutionTask = Task { @MainActor in
            // takePreparedEpisode has already removed this value from retained view state. Own its cleanup
            // before any guard, await, or stale-generation return so cancellation cannot orphan a raw engine.
            let admissionLease = retainedPreparedEpisode?.torrentPreparationLease
            let admissionPreparedRemux = retainedPreparedEpisode?.preparedRemux
            var admissionCommandIssued = false
            var admissionLeaseAdopted = false
            defer {
                if episodeResolutionOwner == resolutionOwner {
                    episodeResolutionSourceIsCurrent = nil
                }
                if PreparedTorrentAdmissionPolicy.shouldRetireLease(
                    playerCommandIssued: admissionCommandIssued,
                    leaseAdopted: admissionLeaseAdopted
                ) {
                    retirePreparedTorrentEngine(
                        admissionLease,
                        reason: "episode admission task ended before issued ownership"
                    )
                }
                if !admissionCommandIssued {
                    admissionPreparedRemux?.abandon(
                        reason: "episode admission task ended before prepared-remux issue"
                    )
                }
            }
            let resolved: PlayerEpisodeStream?
            if !sourceOwner.isCurrent || !SeriesSourceSticky.admits(choice) {
                // Fall through to the same generation-scoped cleanup as a change during lookup.
                resolved = nil
            } else if let retainedPreparedEpisode,
               preparedTorrentLeaseIsAdmissible(
                    retainedPreparedEpisode,
                    requestedEpisodeID: videoId
               ) {
                guard PreparedEpisodeRetentionPolicy.sourceIdentityTarget(
                    requestedEpisodeID: videoId,
                    preparedEpisodeID: retainedPreparedEpisode.meta.videoId
                ) != nil else { return }
                DiagnosticsLog.log(
                    "binge",
                    "next prepare admitted target=\(VXProbeRedaction.identityToken(videoId)); owned source retained without reselection"
                )
                resolved = retainedPreparedEpisode
            } else {
                if let retainedPreparedEpisode {
                    retirePreparedTorrentEngine(
                        retainedPreparedEpisode.torrentPreparationLease,
                        reason: "admission identity rejected"
                    )
                    retainedPreparedEpisode.preparedRemux?.abandon(
                        reason: "admission identity rejected"
                    )
                }
                if let resolverRoute {
                    resolved = await EpisodeSourceCollection.$receipt.withValue(sourceReceipt) {
                        await EpisodeResolutionBudget.$current.withValue(resolutionBudget) {
                            await SeriesSourceSticky.resolveIfCurrent(choice) {
                                await SeriesSourceSticky.$resolvingChoice.withValue(choice) {
                                    await SeriesSourceSticky.$rejectedStreams.withValue(rejectedStreams) {
                                        await AppleEpisodeResolverAdmission.resolve(resolverRoute)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    resolved = nil
                }
            }
            let resultIsCurrent = sourceOwner.isCurrent && !playbackExited
                && episodeGeneration == episodeSwitchGeneration
                && mediaGeneration == resumeRetryGeneration
                && SeriesSourceSticky.admits(choice)
            guard resultIsCurrent else {
                // A source change can retire this result without starting a newer episode generation. Clear
                // only this generation's switch state; a newer episode request owns the state when generations
                // differ and must never be reset by this stale completion.
                if !playbackExited, episodeGeneration == episodeSwitchGeneration {
                    invalidateEpisodeResolution()
                    episodeResolveGeneration = nil
                    if restoreSupersededAdvance() { return }
                    let healthyPending = pendingAdvance != nil && pendingAdvance?.terminal != true
                    switchingEpisode = healthyPending
                    reconnecting = healthyPending
                }
                return
            }
            guard let es = resolved, resolutionBudget.canAdmit(at: ProcessInfo.processInfo.systemUptime),
                  es.debridRef != nil || sourceOwner.watchedRelease(choice)?.admitsPrepared(
                    es.stream, url: es.url, base: es.engineAddonBase
                  ) == true else {
                invalidateEpisodeResolution()
                episodeResolveGeneration = nil
                srcProbe("goToEpisode(\(videoId)) resolve returned nil (autoAdvance=\(autoAdvance ? "Y" : "N"))")
                if restoreSupersededAdvance() { return }
                if pendingAdvance?.terminal == true {
                    switchingEpisode = false
                    reconnecting = false; buffering = false
                    loadErrorMsg = "The pending episode ended before it could start."
                    presentTerminalLoadFailure()
                    return
                }
                if pendingAdvance != nil {
                    // A previously issued replacement is still the only media request in flight. Keep its
                    // exact pending identity and token until its own first frame commits, so a failed newer
                    // selection cannot strand E2 metadata beside an E3 URL.
                    switchingEpisode = true
                    reconnecting = true
                    failedEpisodeResolutionID = nil
                    return
                }
                switchingEpisode = false
                reconnecting = false; buffering = false
                failedEpisodeResolutionID = videoId
                loadErrorMsg = "Couldn't load that episode. Retry to find its sources again."
                presentTerminalLoadFailure()
                return
            }
            guard EpisodePlaybackIdentity.canIssueEpisodeSwitch(
                currentVideoID: curMeta?.videoId, targetVideoID: es.meta.videoId,
                currentURL: curURL, targetURL: es.url
            ) else {
                es.preparedRemux?.abandon(reason: "duplicate episode media rejected")
                invalidateEpisodeResolution()
                episodeResolveGeneration = nil
                if restoreSupersededAdvance() { return }
                if pendingAdvance?.terminal == true {
                    switchingEpisode = false
                    reconnecting = false; buffering = false
                    loadErrorMsg = "The pending episode ended before it could start."
                    presentTerminalLoadFailure()
                    return
                }
                if pendingAdvance != nil {
                    switchingEpisode = true
                    reconnecting = true
                    failedEpisodeResolutionID = nil
                    return
                }
                switchingEpisode = false
                reconnecting = false; buffering = false
                if es.meta.videoId != curMeta?.videoId {
                    loadErrorMsg = "That episode resolved to the current episode's file."
                    presentTerminalLoadFailure()
                } else {
                    failedEpisodeResolutionID = nil
                }
                return
            }
            episodeResolveGeneration = nil
            // PUBLISH-AT-FIRST-FRAME (binge-desync fix): do NOT advance curMetaState/curTitleState here.
            // The old publish-on-resolve put the label, the episode-list checkmark, and every attribution
            // read (incl. recordLastStream) on the NEW episode before its file rendered a frame, so an
            // advance interrupted across a background boundary stranded them on media the player never
            // played. Park the identity; the incoming file's first frame (timePos handler) publishes it.
            if let pending = pendingAdvance, pending.issued {
                supersededAdvance = SupersededEpisodeAdvance(
                    pending: pending, source: currentEpisodeSourceSnapshot()
                )
            }
            pendingAdvance = PendingEpisodeAdvance(meta: es.meta, title: es.title,
                                                   binge: es.stream.behaviorHints?.bingeGroup,
                                                   generation: episodeGeneration,
                                                   requestedResume: es.resume,
                                                   debridRef: es.debridRef,
                                                   url: es.url, issued: false)
            incomingEpisodeChoice = choice
            // External sync starts only after the target's first frame commits its identity. The commit point
            // re-mints the session token, and the normal first-frame hook opens the new episode's scrobble.
            // The player command is the transaction boundary. Source state and engine attribution move only
            // after that command returns an exact active token inside switchStream.
            guard sourceOwner.isCurrent, !playbackExited,
                  SeriesSourceSticky.admits(choice),
                  episodeGeneration == episodeSwitchGeneration,
                  mediaGeneration == resumeRetryGeneration,
                  pendingAdvance?.meta.videoId == es.meta.videoId else { return }
            let expectedPreparedRemuxOwner = es.preparationRequest.map {
                VortXPreparedRemuxOwnerIdentity(
                    mediaID: es.meta.videoId,
                    generation: $0.preparedRemuxGeneration,
                    sourceSignature: StreamRanking.signature(es.stream)
                )
            }
            let preserveQualityHop = origin == .languageRecovery && qualityFloorHopUsed
            // The final media URL the prepared warm captured, for exactly this episode and add-on link and
            // still fresh. libmpv opens it instead of replaying the add-on redirect; nil opens the add-on link.
            let adoptTransport = {
                PreparedTransportPolicy.adoptedURL(
                    es.transport, episodeID: es.meta.videoId, sourceURL: es.url,
                    enabled: RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                               default: PreparedTransportPolicy.bakedDefault),
                    now: Date()
                )
            }
            // A prefetch armed for this episode and link opens exactly the URL it froze, even if a refresh landed
            // since: any other URL would make mpv drop the open it already made. Only while mpv can still adopt
            // that open and a frozen final URL is inside the transport age limit.
            let useBuffer = (coordinator.player is MPVMetalViewController
                || (isAetherEngineActive && es.preparedRemux == nil)
                || (es.preparedRemux == nil && (coordinator.player as? AVPlayerEngineController)?
                    .acceptsBufferedVideo(es.url, stream: es.stream) == true))
                && RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                      default: PreparedTransportPolicy.bakedDefault)
            let mounted = useBuffer ? nextVideo.open(buffered, episode: es.meta.videoId, source: es.url) : nil
            let finalTransport = mounted ?? BingePrefetchArmRecord.advanceTransport(
                bingePrefetchArm, reusableURL: (coordinator.player as? MPVMetalViewController)?.bingePrefetchReusableURL,
                episodeID: es.meta.videoId, sourceURL: es.url, now: Date(), adopt: adoptTransport)
            bingePrefetchArm = nil
            if let transport = es.transport {
                DiagnosticsLog.log("binge", "next prepare transport target=\(VXProbeRedaction.identityToken(es.meta.videoId)) adopt=\(finalTransport != nil ? "final" : "addon") host=\(transport.host)")
            }
            let issued = switchStream(
                to: es.stream, url: es.url, userInitiated: true,
                resumeOverride: es.resume, debridRef: es.debridRef,
                engineAlreadyBound: false,
                engineAddonBaseOverride: es.engineAddonBase,
                mediaGenerationAlreadyClaimed: true,
                preparedRemux: es.preparedRemux,
                expectedPreparedRemuxOwner: expectedPreparedRemuxOwner,
                finalTransport: finalTransport
            )
            if !issued { nextVideo.discardOpening() }
            admissionCommandIssued = issued
            if issued, advancesEpisode { currentEpisodeIsInPlayerAdvance = true }
            if issued {
                if preserveQualityHop { qualityFloorHopUsed = true }
                let baseID = es.engineAddonBase ?? "prepared"
                let siblings = es.preparedAlternatives.filter { $0.id == baseID }.flatMap(\.streams)
                let winner = CoreStreamSourceGroup(id: baseID, addon: es.supplyingAddon ?? choice?.addon ?? "",
                                                   streams: [es.stream] + siblings)
                let fallback = [winner] + es.preparedAlternatives.filter { $0.id != baseID }
                retainEpisodeSources(sourceReceipt.groups ?? fallback, titleID: es.meta.libraryId, videoID: es.meta.videoId, owner: sourceOwner)
                // Keep the small prepared set through first-frame validation. Fetch the full panel only
                // after commit or load failure so it never competes with the incoming file's cold open.
                deferredEpisodeSourceHydration = sourceReceipt.groups == nil ? (meta: es.meta, owner: sourceOwner) : nil
            }
            if issued, resumeAfterLanguageRetry {
                resumeAfterLanguageRetry = false
                coordinator.player?.play()
            }
            if issued, let admissionLease, let request = es.preparationRequest {
                admissionLeaseAdopted = admissionLease.adopt(
                    episodeID: es.meta.videoId,
                    attemptSequence: request.attemptSequence
                )
                assert(admissionLeaseAdopted, "prepared torrent admission lost exact lease ownership")
                DiagnosticsLog.log(
                    "binge",
                    "next prepare torrent adoption target=\(VXProbeRedaction.identityToken(es.meta.videoId)) attempt=\(request.attemptSequence) transitioned=\(admissionLeaseAdopted ? "Y" : "N") issued=Y"
                )
            }
        }
        return true
    }

    /// The AVPlayer lane has no audio-output receipt, so its handoff line is written this long after the first
    /// frame. The mpv lane writes it at its audio mark, normally well before.
    private static let bingeHandoffFinishSeconds: Double = 6

    private func scheduleBingeHandoffFinish(owner: PlayerLoadToken) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.bingeHandoffFinishSeconds) {
            BingeHandoff.recorder.finish(owner: owner)
        }
    }

    /// FIRST-FRAME COMMIT of a binge advance (mirror of TVPlayerView.commitPendingAdvanceOnFirstFrame):
    /// the single point where a parked advance becomes the published current-episode identity. Publishes
    /// curMetaState/curTitleState/curBingeState together, so the label, the episode-list checkmark, the
    /// scrobble attribution, and the LastStreamStore record that follows in the same first-frame block all
    /// name the episode whose file just rendered. No-op outside an advance, so launch playback, source
    /// switches, and stall reloads are untouched.
    @discardableResult
    private func commitPendingAdvanceOnFirstFrame(loadToken: PlayerLoadToken) -> Bool {
        guard let pending = pendingAdvance,
              !pending.terminal,
              currentPickWasExplicit || SeriesSourceSticky.admits(incomingEpisodeChoice),
              currentPickWasExplicit || incomingEpisodeChoice?.audioLanguage == nil
                || incomingAudioInventory.permitsCommit(owner: loadToken),
              PlayerLoadProvenanceState.canCommit(
                callbackToken: loadToken,
                activeToken: coordinator.player?.activeLoadToken,
                pendingToken: pending.loadToken
              ) else { return false }
        let acceptedSubtitleTimingScope = pending.subtitleTimingScope
        pendingAdvance = nil
        supersededAdvance = nil
        committedAdvanceResume = pending.requestedResume
        committedLoadToken = loadToken
        uncommittedIdentityBlocked = false
        curMetaState = pending.meta
        curTitleState = pending.title
        curBingeState = pending.binge
        curDebridRef = pending.debridRef
        acceptSubtitleTimingReplacement(scope: acceptedSubtitleTimingScope, clearNewEngineDelay: false)
        // The caller replays deferredTrackList only after this scope is accepted.
        switchingEpisode = episodeResolveGeneration != nil
        playbackSessionID = UUID().uuidString
        if EpisodeTrickplayIdentityPolicy.shouldRekey(committedPendingAdvance: true) {
            scrubThumbnails.configure(localCacheKey: trickplayLocalCacheKey)
            lastLocalTrickplayCapture = -1000
            invalidateLocalTrickplayCapture()
            configureCommunityTrickplayProvisional()
        }
        // Code-level invariant (the extractable check; the app has no unit-test bundle): at commit, the
        // published episode IS the episode of the file that just first-framed - pending.url is kept in
        // step with curURL by goToEpisode and switchStream. Debug builds trap; user builds log.
        assert(pending.url == nil || pending.url == curURL,
               "binge-advance commit: published episode's media (\(pending.url?.lastPathComponent ?? "nil")) != loaded media (\(curURL?.lastPathComponent ?? "nil"))")
        if let u = pending.url, u != curURL {
            srcProbe("binge COMMIT MISMATCH: pending url \(u.lastPathComponent) != curURL \(curURL?.lastPathComponent ?? "nil")")
        }
        srcProbe("binge advance committed at first frame -> \(pending.meta.videoId) (label/selector/store now agree)")
        startDeferredEpisodeSourceHydration(for: pending.meta.videoId)
        return true
    }

    /// FOREGROUND RECONCILE of an interrupted binge advance (mirror of TVPlayerView; UIKit platforms only,
    /// macOS never suspends the process). Outside an advance the published episode and the loaded file
    /// agree BY CONSTRUCTION (publish happens only at the incoming file's first frame), so the one state a
    /// background boundary can strand is an advance whose issued load never first-framed - the suspension
    /// killed the half-open connection. Re-issue the pending URL so the advance completes (and commits at
    /// ITS first frame) instead of hanging on a dead half-load behind the "Loading episode…" spinner.
    /// Presentation NEVER moves here - the display only advances at the first-frame commit.
    private func reconcileAdvanceOnForeground() {
        guard let pending = pendingAdvance, pending.issued, !hasStartedPlaying, !loadFailed,
              let u = pending.url,
              // UIKit suspension does not invalidate either engine's active load token. Exact equality
              // therefore proves this is still the half-open pending command. Nil or mismatch means there is
              // no owned command to replace, so fail closed instead of stomping a newer load or torn-down view.
              PlayerLoadProvenanceState.accepts(
                callbackToken: pending.loadToken,
                activeToken: coordinator.player?.activeLoadToken
              ) else { return }
        let resume = retryResumeTarget()
        srcProbe("foreground reconcile: re-issuing interrupted advance load for \(pending.meta.videoId)")
        buffering = true; reconnecting = true; reconnectMsg = "Loading episode…"
        guard let loadToken = loadRetryIntoPlayer(
            u, headers: curHeaders, live: isLive, resumeTarget: resume
        ) else { return }
        pendingAdvance?.loadToken = loadToken
        startLoadTimeout()
    }

    private var bufferingOverlay: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large).tint(Theme.Palette.accent)
            if let status = torrentStatus {   // live peer/byte progress during torrent warm-up
                Text(status.displayLine)
                    .task(id: status.readWindow?.expires) {
                        guard let expiry = status.readWindow?.expires else { return }
                        try? await Task.sleep(until: expiry, clock: .continuous)
                        guard !Task.isCancelled, torrentStatus?.id == status.id,
                              torrentStatus?.readWindow?.expires == expiry else { return }
                        torrentStatus?.update(nil, issuedAt: status.seekRevision)
                    }
                    .font(.callout.weight(.medium)).foregroundStyle(.white.opacity(0.9))
                    .multilineTextAlignment(.center).padding(.horizontal, 16)
            } else if reconnecting {
                Text(reconnectMsg).font(.callout.weight(.medium)).foregroundStyle(.white.opacity(0.9))
            }
        }
        .transition(.opacity)
        .allowsHitTesting(false)
    }

    private var loadErrorOverlay: some View {
        let message = VStack(spacing: 12) {
            Text(failedEpisodeResolutionID != nil ? "This episode didn't load"
                 : sourceHops > 0 ? "Tried \(sourceHops + 1) sources, none worked" : "This source didn't load")
                .font(.title3.weight(.semibold)).foregroundStyle(.white)
            Text(loadErrorHint).font(.callout.weight(.medium)).foregroundStyle(.white)
                .frame(maxWidth: 480)
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        let actions = ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { loadErrorActions }.fixedSize(horizontal: true, vertical: false)
            VStack(spacing: 12) { loadErrorActions }
        }
        .buttonStyle(PrimaryActionStyle())
        .fixedSize(horizontal: false, vertical: true)
        let content = VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 46)).foregroundStyle(.yellow)
            message
            actions
        }
        .fixedSize(horizontal: false, vertical: true)
        return ZStack {
            VortXModalShield().background(Color.black.opacity(0.28)).ignoresSafeArea()
            ViewThatFits(in: .vertical) {
                content
                // Keep recovery in reach even with a long provider error in landscape.
                VStack(spacing: 12) {
                    ScrollView { message }.frame(minHeight: 72, idealHeight: 112)
                    actions
                }
                ScrollView { content }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 600)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .vortxPlaybackFailurePanel(radius: 24)
            .padding(8)
        }
        .transition(.opacity)
    }

    private func captureEpisodeSourceRecovery() -> FailedEpisodeSources? {
        guard chooseEpisodeSources != nil, !isTrailer, downloadedPlayback == nil, !playbackExited else { return nil }
        return FailedEpisodeSources(current: curMeta, resolution: failedEpisodeResolutionID,
            issued: pendingAdvance?.issued == true ? pendingAdvance?.meta : nil,
            preparedLaunch: startedPreparedUpNext && firstFrameRenderedAt == nil ? recordMeta : nil,
            hasAlternates: hasAlternateSources,
            rows: allEpisodeRefs.map { .init(id: $0.id, season: $0.season, episode: $0.episode) },
            account: account, viewer: playbackMutationTarget,
            episodeGeneration: episodeSwitchGeneration, sourceGeneration: sourceSwitchGeneration)
    }

    private func showFailedEpisodeSources(_ request: FailedEpisodeSources) {
        guard loadFailed, !playbackExited, failedEpisodeSources?.id == request.id,
              request.admits(episode: episodeSwitchGeneration, source: sourceSwitchGeneration),
              chooseEpisodeSources?(request) == true else { return }
        // The presenting host waits for this player to close before opening the exact episode.
        leavePlayback()
    }

    @ViewBuilder private var loadErrorActions: some View {
        if let request = failedEpisodeSources, request.canPresent {
            Button { showFailedEpisodeSources(request) } label: {
                Label("Choose episode source", systemImage: "rectangle.stack").padding(6)
            }
        } else if failedEpisodeResolutionID == nil, hasAlternateSources {
            Button { openPanel(.sources) } label: { Label("Other sources", systemImage: "rectangle.stack").padding(6) }
        }
        Button { retryPlaybackByUser() } label: { Label("Retry", systemImage: "arrow.clockwise").padding(6) }
        Button { leavePlayback() } label: { Label("Back", systemImage: "chevron.left").padding(6) }
    }

    private var loadErrorHint: String {
        let base: String
        if failedEpisodeSources?.canPresent == true {
            base = "Choose a source for this episode or retry automatic selection."
        } else if failedEpisodeResolutionID != nil {
            base = "Retry this episode or go back."
        } else {
            base = "Retry this source, choose another source, or go back."
        }
        return loadErrorMsg.isEmpty ? base : base + "\n\n(\(loadErrorMsg))"
    }

    // MARK: - Controls

    private var controls: some View {
        ZStack {
            #if os(macOS)
            VortXPlayerBackdrop(platform: .desktop)
                .ignoresSafeArea().allowsHitTesting(false)
            #else
            VortXPlayerBackdrop(platform: .touch)
                .ignoresSafeArea().allowsHitTesting(false)
            #endif

            VStack(spacing: 0) {
                PlayerLayer { topBar }
                if showPlayerClock {
                    PlayerClockReadout()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, 20)
                        .padding(.top, 4)
                }
                Spacer()
                PlayerLayer { centerTransport }
                Spacer()
                VStack(spacing: 0) {
                    PlayerLayer { bottomBar }
                    if mayBrowsePlayer {
                        Button {
                            if !openPlayerBrowser(), isEpisodePlaybackContext { openPanel(.episodes) }
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 15).padding(.vertical, 5)
                                .background(Color.black.opacity(0.68), in: Capsule())
                                .shadow(color: .black.opacity(0.6), radius: 5, y: 3)
                                .frame(width: 56, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isEpisodePlaybackContext ? "Browse episodes and similar titles" : "Browse related movies")
                    }
                }
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: PlayerBottomBarHeightKey.self,
                                                   value: geometry.size.height)
                        }
                    }
            }
        }
        .onPreferenceChange(PlayerBottomBarHeightKey.self) { bottomChromeHeight = $0 }
    }

    /// Cache selected-media labels at the metadata boundary, never in the transport/body clock.
    private func refreshMetadataFacts(loadToken: PlayerLoadToken?) {
        guard let loadToken, loadToken == coordinator.player?.activeLoadToken,
              callbackBelongsToCommittedMedia(loadToken) else { return }
        metadataPills = (coordinator.player?.playbackMetadataFacts() ?? PlaybackMetadataFacts()).pills
    }

    /// Clear produced AVPlayer audio facts at every physical-load boundary. A following track-list event
    /// republishes truth from the newly mounted engine; until then the chrome must show no prior engine's
    /// codec or channel count, especially during an AVPlayer-to-libmpv demotion.
    private func clearCachedAudioOutputTruth() {
        chapterInventoryOwner = nil
        chapterInventoryCount = 0
        audioCodec = ""
        audioChannels = 0
        metadataPills = []
    }

    private var topBar: some View {
        #if os(iOS)
        touchHeader
        #else
        legacyTopBar
        #endif
    }

    #if os(iOS) || os(macOS)
    private var startingAirPlayVideo: Bool {
        guard let attempt = airPlayAttempt else { return false }
        return !hasStartedPlaying && !playbackExited && !avEngineFailed && avToMPVHandoff == nil
            && coordinator.player is AVPlayerEngineController
            && attempt.episode == episodeSwitchGeneration && attempt.source == sourceSwitchGeneration
            && attempt.retry == resumeRetryGeneration
    }

    private var canControlAirPlay: Bool {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.connecting || googleCast.state.suspended || googleCast.state.owned { return false }
        #endif
        return !loadFailed && !playbackExited && !switchingEpisode && pendingAdvance == nil
            && supersededAdvance == nil && !hasUncommittedIssuedMedia && !persistenceBlockedForExit
            && playbackMutationTarget.stillOwnsCurrentContext(core: core)
            && !ProfileStore.shared.needsPicker && ProfileStore.shared.pickerPresentation().pinChallenge == nil
    }

    private var airPlayCanSwitch: Bool {
        #if os(iOS) && VORTX_AETHER_ENGINE
        if let pip = (coordinator.player as? AetherEngineController)?.pictureInPicture,
           pip.isPictureInPictureActive || pip.isPictureInPictureTransitioning { return false }
        #endif
        guard let owner = coordinator.player?.activeLoadToken, hasStartedPlaying,
              assetSanityAttempt.isAccepted(owner: owner), !scrubbing, !reconnecting,
              autoRetryTask == nil, !nativeDebridFreshLinkRecovery.freshLinkInFlight,
              engineSurfaceTransfer == nil, avToMPVHandoff == nil, !avToMPVHandoffBlocked,
              pendingLibmpvResumeSeek == nil, postFrameResumeSeekWatchdogTarget == nil,
              suppressedResumeFloor == nil, watchPartyPanelModel == nil, !skipEditActive else { return false }
        return true
    }

    private var airPlayVideoAction: AirPlayVideoPolicy.Action {
        let source = curURL ?? url
        let native = coordinator.player as? AVPlayerEngineController
        let eligible = !curIsTorrent && audioSidecarURL == nil && downloadedPlayback == nil
            && curDebridRef?.nativeUsenetLease == nil && native?.isRemuxMounted != true
            && AirPlayVideoPolicy.permits(source, headers: curURL == nil ? headers : curHeaders)
        let ready = native?.player.allowsExternalPlayback == true && native?.player.currentItem?.status == .readyToPlay
        var canPrepare = false
        if eligible, !ready, let owner = coordinator.player?.activeLoadToken, airPlayCanSwitch {
            if let native {
                canPrepare = native.canPrepareBufferedAirPlayVideo(source, owner: owner)
            } else {
                canPrepare = canUseAVPlayerEngine && !useAVPlayerEngine
            }
        }
        return AirPlayVideoPolicy.action(eligible: eligible, nativeReady: ready, canPrepare: canPrepare,
                                        externalVideo: native?.player.isExternalPlaybackActive == true)
    }

    /// Preparing is an explicit engine switch, never a side effect of opening
    /// the picker or choosing a speaker. AVPlayer keeps the clock on return.
    private func prepareAirPlayVideo(owner: PlayerLoadToken) {
        guard canControlAirPlay, coordinator.player?.activeLoadToken == owner,
              airPlayVideoAction == .prepare else { return }
        if let native = coordinator.player as? AVPlayerEngineController {
            guard native.prepareBufferedAirPlayVideo(curURL ?? url, owner: owner) else {
                showEngineNotice(String(localized: "This video is no longer available for AirPlay."))
                return
            }
        } else {
            switchPlayerEngine(toAVPlayer: true, forAirPlay: true)
        }
        controlsVisible = true
        scheduleHide()
    }

    @ViewBuilder private var airPlayOptions: some View {
        let action = airPlayVideoAction
        VStack(alignment: .leading, spacing: 6) {
            if canControlAirPlay {
                AirPlayOutputStatus(player: (coordinator.player as? AVPlayerEngineController)?.player)
            }
            if !canControlAirPlay {
                Text("Finish the current playback change or stop casting to use AirPlay.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if (action == .picker || action == .playing), let native = coordinator.player as? AVPlayerEngineController {
                HStack(spacing: 8) {
                    #if os(iOS)
                    AirPlayRoutePickerButton()
                    #else
                    MacAirPlayRoutePicker(player: native.player)
                        .frame(width: 44, height: 44)
                        .accessibilityLabel("AirPlay video and audio")
                    #endif
                    Text("AirPlay video and audio").font(.subheadline)
                }
                Text("Choose a TV for video and audio. Choose this device to bring the picture back. Only built-in subtitles can appear on the TV.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                if action == .prepare, let owner = coordinator.player?.activeLoadToken {
                    Button { prepareAirPlayVideo(owner: owner) } label: {
                        Label("Prepare AirPlay video", systemImage: "airplayvideo")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Text("Switch to AVPlayer at your current position, then choose a TV.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if action == .waiting {
                    Text("AirPlay video will be available when playback is ready.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("For AirPlay video, choose a public HTTPS MP4, M4V, MOV or HLS source without sign-in or custom headers.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                #if os(iOS)
                if (coordinator.player as? AVPlayerEngineController)?.player.allowsExternalPlayback != true {
                    HStack(spacing: 8) {
                        AirPlayRoutePickerButton(video: false)
                        Text("AirPlay audio").font(.subheadline)
                    }
                }
                #endif
            }
        }
    }
    #endif

    private func liveChannelButton(previous: Bool) -> PlayerTouchIconButton? {
        guard let navigation = liveNavigation, navigation.isCurrent, !castOwnsPlayback, watchPartyPanelModel == nil,
              let station = previous ? navigation.steps.previous : navigation.steps.next else { return nil }
        let label = previous
            ? String(localized: "Previous channel, \(station.name), choose source")
            : String(localized: "Next channel, \(station.name), choose source")
        return PlayerTouchIconButton(icon: previous ? "backward.end.fill" : "forward.end.fill",
                                     label: label) {
            openLiveChannel(station)
        }
    }

    private var liveProgrammeOffer: LiveProgrammePlayback? {
        guard ownsLivePresentation(), isLive, !castOwnsPlayback, watchPartyPanelModel == nil,
              !isTrailer, downloadedPlayback == nil, !ProfileStore.shared.needsPicker,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }
        return LiveProgrammePlayback(navigation: liveNavigation, player: coordinator.player as? AVPlayerEngineController,
                                     meta: curMeta, source: curSourceStream, initial: initialSourceStream,
                                     url: curURL, delayed: delayedLiveMount)
    }

    private func seekLiveProgramme(_ offer: LiveProgrammePlayback) {
        guard !liveSeekPending, panel == .playerSettings, acceptsPlayerCommand(withPanel: true) else { return }
        liveSeekPending = true
        Task { @MainActor in
            defer { liveSeekPending = false }
            let accepted = await offer.seek {
                guard panel == .playerSettings, acceptsPlayerCommand(withPanel: true) else { return nil }
                return liveProgrammeOffer
            }
            guard panel == .playerSettings, ownsLivePresentation(), liveNavigation?.isCurrent == true,
                  coordinator.player?.activeLoadToken == offer.mount.load else { return }
            if accepted {
                delayedLiveMount = offer.programme == nil ? nil : offer.mount
                close()
            } else {
                showEngineNotice(String(localized: "The live window changed or seeking is unavailable."))
            }
        }
    }

    private func openLiveChannel(_ station: LiveGuideChannel) {
        guard let navigation = liveNavigation, ownsLivePresentation(), acceptsPlayerCommand(),
              !ProfileStore.shared.needsPicker, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              isLive, !isTrailer, downloadedPlayback == nil, !castOwnsPlayback, watchPartyPanelModel == nil,
              curMeta?.type == navigation.steps.current.type, curMeta?.videoId == navigation.steps.current.id,
              curMeta?.libraryId == navigation.steps.current.id else { return }
        if !navigation.open(station, leave: { leavePlayback() }) {
            showEngineNotice(String(localized: "The channel list has changed. Open Live TV to choose a channel."))
        }
    }

    #if os(iOS)
    private var touchHeader: PlayerTouchHeader {
        PlayerTouchHeader(
            title: curTitle, metadataPills: metadataPills,
            close: PlayerTouchIconButton(icon: "chevron.down", label: PlayerTimeChrome.control("Close player")) { leavePlayback() },
            pictureInPicture: {
                AnyView(HStack(spacing: 4) {
                    #if !CINEMA_UI_SMOKE_RENDERER
                    GoogleCastActionButton(enabled: true, action: beginGoogleCast).frame(width: 44, height: 44)
                    #endif
                    if let controller = coordinator.player as? AVPlayerEngineController {
                        AVPlayerPictureInPictureButton(controller: controller) { scheduleHide() }
                    }
                    #if os(iOS) && VORTX_AETHER_ENGINE
                    if let aether = coordinator.player as? AetherEngineController {
                        AVPlayerPictureInPictureButton(controller: aether.pictureInPicture) { scheduleHide() }
                    }
                    #endif
                })
            },
            aspect: PlayerTouchAspectButton(mode: coordinator.player?.videoSizeMode ?? videoSize,
                toggle: { applyVideoSize((coordinator.player?.videoSizeMode ?? videoSize) == "original" ? "fill" : "original") },
                select: { applyVideoSize($0) }),
            fullscreen: PlayerTouchIconButton(
                icon: forcedLandscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                label: PlayerTimeChrome.control("Toggle fullscreen")) {
                    forcedLandscape.toggle()
                    coordinator.player?.setOrientation(landscape: forcedLandscape)
                    scheduleHide()
                },
            options: PlayerTouchOptionsButton(presented: $touchOptionsVisible,
                content: { touchOptionsPanel },
                onVisibilityChanged: { visible in
                    if visible { hideTask?.cancel(); hideTask = nil } else { scheduleHide() }
                })
        )
    }

    private var touchOptionsPanel: PlayerTouchOptionsPanel {
        PlayerTouchOptionsPanel(actions: touchOptionsActions,
            volume: { AnyView(volumeControl) },
            routePicker: { AnyView(airPlayOptions) },
            dismiss: { touchOptionsVisible = false })
    }


    #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
    /// Only the explicit public preview can request a sidecar. Private tracks
    /// cannot be substituted by a language guess.
    private var castCaptionSelection: GoogleCastCaptionPolicy.Selection {
        guard let player = coordinator.player else { return .off }
        if let caption = infuseCaption, caption.proof.allowsCast, caption.scope == publicCaptionScope,
           caption.presentation == subtitlePresentationEpoch, subtitleLoadingURL == nil,
           pendingSubtitleReapply == nil, caption.matchesSelection(in: player) {
            return .shared(caption.id)
        }
        guard subtitleLoadingURL == nil, pendingSubtitleReapply == nil,
              !infusePreviewTracks.selected(in: player),
              selectedAetherExternalSubtitle == nil, player.alignedExternalSubtitle == nil,
              player.secondarySubtitleID < 0 else { return .localOnly }
        let tracks = player.tracks(ofType: "sub")
        let selected = tracks.filter { $0.selected && $0.isSelectable }
        guard let track = selected.first else { return .off }
        guard selected.count == 1, !track.forced, !track.lang.isEmpty,
              addedSubURLs.isEmpty, addedPooledIDs.isEmpty,
              tracks.filter({ $0.lang.lowercased() == track.lang.lowercased() && $0.title == track.title }).count == 1,
              let revision = player.subtitleAlignmentRevision else { return .localOnly }
        return .primary(id: track.id, revision: revision, language: track.lang, title: track.title)
    }

    private var castSourceRecovery: (() -> Void)? {
        guard googleCast.state.owned, hasAlternateSources else { return nil }
        let session = playbackSessionID, load = coordinator.player?.activeLoadToken
        return {
            guard googleCast.state.owned, playbackSessionID == session, let load,
                  coordinator.player?.activeLoadToken == load, hasAlternateSources,
                  playbackMutationTarget.stillOwnsCurrentContext(core: core), !playbackExited else { return }
            googleCast.stopCasting()
            openPanel(.sources)
        }
    }

    /// Capture the exact accepted physical source, episode and account before any asynchronous preflight.
    private func beginGoogleCast() {
        touchOptionsVisible = false
        let airPlayActive: @MainActor @Sendable () -> Bool = {
            (coordinator.player as? AVPlayerEngineController)?.player.isExternalPlaybackActive == true
        }
        guard !airPlayActive() else {
            showEngineNotice("Stop AirPlay video before sending this video to Google Cast.")
            return
        }
        guard let loadToken = coordinator.player?.activeLoadToken,
              hasStartedPlaying, assetSanityAttempt.isAccepted(owner: loadToken),
              !hasUncommittedIssuedMedia, !persistenceBlockedForExit, !playbackExited,
              !scrubbing, pendingLibmpvResumeSeek == nil, postFrameResumeSeekWatchdogTarget == nil,
              suppressedResumeFloor == nil,
              playbackMutationTarget.stillOwnsCurrentContext(core: core),
              !isTrailer, audioSidecarURL == nil, !effectivelyLive,
              curHeaders?.isEmpty ?? true, curDebridRef?.nativeUsenetLease == nil else {
            showEngineNotice("Finish the current resume or seek before casting an accepted, header-free video source. Trailers and phone-only Usenet streams stay in VortX.")
            return
        }
        let facts = coordinator.player?.playbackMetadataFacts() ?? PlaybackMetadataFacts()
        if let reason = GoogleCastFormatPolicy.unsupportedAudioReason(facts.audioCodec) {
            showEngineNotice(reason); return
        }
        let sourceURL = curURL ?? url
        let selectedServer = StremioServer.isCustom ? URL(string: StremioServer.base) : nil
        let nativeBase = curIsTorrent && !StremioServer.isCustom
            ? VortxNativeServer.publishedBaseURL.flatMap(URL.init(string:)) : nil
        guard nativeBase.map({ CastTorrentRelayPolicy.sourceIsPinned(sourceURL, nativeBase: $0) })
                ?? SourcePlayerChoicePolicy.canHandOffExternally(url: sourceURL, isTorrent: curIsTorrent,
                     isUsenet: false, requestHeaders: curHeaders, selectedServerURL: selectedServer) else {
            showEngineNotice("This URL cannot be fetched by a receiver. Choose a receiver-reachable source or your LAN streaming server.")
            return
        }
        let session = playbackSessionID, sourceGeneration = sourceSwitchGeneration
        let episodeGeneration = episodeSwitchGeneration, target = playbackMutationTarget
        let route = UUID()
        let preview = selectedInfuseCaption.flatMap { $0.proof.allowsCast ? $0 : nil }
        let isCurrent: @MainActor @Sendable () -> Bool = {
            !playbackExited && externalRouteGeneration == route && coordinator.player?.activeLoadToken == loadToken
                && playbackSessionID == session && sourceSwitchGeneration == sourceGeneration
                && episodeSwitchGeneration == episodeGeneration && (curURL ?? url) == sourceURL
                && playbackMutationTarget == target && target.stillOwnsCurrentContext(core: core)
                && !ProfileStore.shared.needsPicker && ProfileStore.shared.pickerPresentation().pinChallenge == nil
                && !effectivelyLive && !isTrailer && downloadedPlayback == nil && audioSidecarURL == nil
                && (curHeaders?.isEmpty ?? true) && curDebridRef?.nativeUsenetLease == nil
                && !hasUncommittedIssuedMedia && !persistenceBlockedForExit
        }
        let episode = curMeta.flatMap {
            GoogleCastEpisode(isSeries: $0.usesSeriesLifecycle, season: $0.season, episode: $0.episode)
        }
        // The on-screen suffix can include a default season or row index. Send only catalogue numbers.
        let castTitle = GoogleCastPlaybackPolicy.catalogueTitle(curMeta?.name, libraryID: curMeta?.libraryId,
                                                               videoID: curMeta?.videoId)
        acceptedCastProgress = nil
        externalRouteGeneration = route
        googleCast.cast(.init(owner: UUID(), url: sourceURL, title: castTitle, episode: episode,
            transport: {
                guard isCurrent(), !airPlayActive(), !scrubbing, pendingLibmpvResumeSeek == nil,
                      postFrameResumeSeekWatchdogTarget == nil, suppressedResumeFloor == nil else { return nil }
                return (currentTime, duration, isPaused || playbackDeadlineClock.isPaused)
            }, torrent: curIsTorrent,
            needsHDRSupport: GoogleCastFormatPolicy.needsHDRSupport(facts.dynamicRange),
            observedVideo: (facts.width > 0 && facts.height > 0) ||
                (coordinator.player as? AVPlayerEngineController)?.playbackStartEvidence.renderedVideoFrame == true,
            selectedServer: selectedServer, nativeBase: nativeBase, isCurrent: isCurrent, airPlayActive: airPlayActive,
            caption: castCaptionSelection, currentCaption: { castCaptionSelection }, preview: preview,
            takeOver: {
                guard isCurrent() else { return }
                if trackerResume != nil { trackerAttempt.cancel() }
                // This pause belongs to the local engine. Do not route it through the remote transport.
                watchedDwell.reset(); localNNTPStallRecovery.suspend(); recoveryPauseIntent = true
                playbackDeadlineClock.setPaused(true, now: ProcessInfo.processInfo.systemUptime)
                isPaused = true
                coordinator.player?.pause()
                // isPaused is already true, so the pause handler sees no change. Make the local position
                // durable and release the progress-upload hold here, or the receiver's progress would wait
                // for this player to close.
                core.flushNativeProgress()
                VortXSyncManager.shared.releasePlaybackProgressUploads(
                    owner: playbackGateToken, settle: NativeForegroundSyncPolicy.PushQueue.playbackPauseSettle)
                hideTask?.cancel(); hideTask = nil
            }, progress: { position, remoteDuration in
                guard isCurrent(), remoteDuration > 0 else { return }
                acceptedCastProgress = (loadToken, position, remoteDuration, isCurrent)
                currentTime = position; duration = remoteDuration
                reportProgress(position, acceptedOwner: loadToken, castDurationSeconds: remoteDuration)
            }, returnLocal: { position, play in
                guard isCurrent() else { return }
                currentTime = position
                issueSeek(to: position, reason: "cast-disconnect")
                if play { viewerPlay() } else { viewerPause() }
                controlsVisible = true; scheduleHide()
            }))
    }
    #endif

    private var touchOptionsActions: [PlayerTouchOptionAction] {
        var actions: [PlayerTouchOptionAction] = []
        if !isLive {
            actions.append(PlayerTouchOptionAction(id: "restart", title: PlayerTimeChrome.control("Restart from beginning"),
                icon: "arrow.counterclockwise", action: restartFromBeginning))
        }
        actions.append(PlayerTouchOptionAction(id: "aspect", title: PlayerTimeChrome.control("Aspect ratio · Fit / Fill / Stretch"),
            icon: "aspectratio") { openPanel(.video) })
        actions.append(PlayerTouchOptionAction(id: "sleep", title: sleepArmed ? sleepLabel : PlayerTimeChrome.control("Sleep timer"),
            icon: "moon.zzz") { openPanel(.sleep) })
        actions.append(PlayerTouchOptionAction(id: "grab", title: PlayerTimeChrome.control("Grab frame"),
            icon: "camera.viewfinder") { grabFrame() })
        if let meta = curMeta, SkipEditPolicy.canEdit(isLiveContent: isLive, contentId: meta.libraryId) {
            actions.append(PlayerTouchOptionAction(id: "editor",
                title: showSkipDBEdit ? PlayerTimeChrome.control("Close skip editor") : PlayerTimeChrome.control("Edit skip segments"),
                icon: "checkmark.bubble") {
                    toggleSkipDBEditor()
                })
        }
        actions.append(PlayerTouchOptionAction(id: "lock", title: "Lock player controls",
            icon: "lock") { engageLock() })
        actions.append(PlayerTouchOptionAction(id: "settings", title: PlayerTimeChrome.control("Player settings"),
            icon: "gearshape") { openPanel(.playerSettings) })
        actions.append(PlayerTouchOptionAction(id: "external", title: PlayerTimeChrome.control("Play in another app"),
            icon: "arrow.up.forward.app") {
                hideTask?.cancel(); hideTask = nil
                showExternalChooser = true
            })
        return actions
    }

    private var touchTransport: PlayerTouchTransport {
        PlayerTouchTransport(paused: isPaused, live: isLive, seekStep: seekStep,
            previous: isLive ? liveChannelButton(previous: true) : showsPreviousEpisodeControl
                ? PlayerTouchIconButton(icon: "backward.end.fill", label: PlayerTimeChrome.control("Previous episode")) { goToPrevEpisode() } : nil,
            next: isLive ? liveChannelButton(previous: false) : (showsNextEpisodeControl || hasNext)
                ? PlayerTouchIconButton(icon: "forward.end.fill", label: PlayerTimeChrome.control("Next episode")) {
                    if duration > 0 { reportProgress(currentTime) }
                    if showsNextEpisodeControl { goToNextEpisode() } else { onNext() }
                } : nil,
            backward: { seekBy(-seekStepSeconds) },
            forward: { seekBy(seekStepSeconds) },
            toggle: { Haptics.tap(); viewerToggleFromWatchPartyInput(); scheduleHide() })
    }

    private var pictureInputOwner: PlayerLoadToken? {
        guard acceptsPlayerKeyboardTransport, !castOwnsPlayback, !reconnecting, !buffering,
              holdSpeedPress == nil, subtitleTiming.earTool == nil,
              IOSPlaybackIdleTimer.lease.owns(playbackIdleTimerOwner) else { return nil }
        return coordinator.player?.activeLoadToken
    }

    private func applyPictureAdjustment(_ owner: PlayerLoadToken, side: PlayerPictureAdjustment.Side,
                                        screen: UIScreen, level: Double) {
        guard verticalSwipes, pictureInputOwner == owner else { return }
        switch side {
        case .brightness:
            IOSPlaybackIdleTimer.adjustBrightness(playbackIdleTimerOwner, screen: screen, level: level)
        case .volume:
            guard !playerMuted else { return }
            setPlayerVolume((level * 100).rounded())
        }
        noteInteraction()
    }

    private func seekFromPointer(_ owner: PlayerLoadToken, step: Int) {
        guard pictureInputOwner == owner, isSeekable else { return }
        _ = handlePlayerKeyboardAction(step > 0 ? .seekForward : .seekBackward, false)
    }

    private var pictureZoomOwner: PlayerPictureZoomOwner? {
        guard let player = coordinator.player, let token = player.activeLoadToken else { return nil }
        let av = player as? AVPlayerEngineController
        return PlayerPictureZoomOwner(engine: ObjectIdentifier(player), token: token,
            mount: av?.currentItemGeneration ?? 0, captionRevision: av?.zoomCaptionRevision ?? 0,
            aspectRevision: zoomRevision)
    }

    private var touchPinchEnabled: Bool {
        guard !isLocked, panel == nil, !touchOptionsVisible, !showExternalChooser,
              !showShare, !loadFailed, !scrubbing, !playbackExited, pictureInputOwner != nil else { return false }
        if let av = coordinator.player as? AVPlayerEngineController {
            return av.pictureZoomAllowed && !av.isPictureInPictureActive && !av.isPictureInPictureTransitioning && !av.player.isExternalPlaybackActive
        }
        return true
    }

    private func handleVideoPinch(_ owner: PlayerPictureZoomOwner, _ scale: CGFloat, _ restoring: Bool) -> Bool {
        guard let player = coordinator.player, pictureZoomOwner == owner,
              restoring || (touchPinchEnabled && pictureInputOwner == owner.token) else { return false }
        player.setPictureZoom(scale)
        return true
    }
    #endif

    private func setPlaybackSpeed(_ value: Double) {
        speed = value
        coordinator.player?.setSpeed(value)
    }

    /// When a press and hold may start: a playing, local, non-live picture with nothing else in charge of input.
    private var holdSpeedConditions: PlayerHoldSpeed.Conditions {
        var playsHere = hasStartedPlaying && !isPaused && !loadFailed && !switchingEpisode && watchPartyPanelModel?.connected != true
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned { playsHere = false }   // the receiver plays; its speed is not ours to hold
        #endif
        return PlayerHoldSpeed.Conditions(
            playing: playsHere,
            live: effectivelyLive,
            voiceOverRunning: PlayerAssistiveTechnology.voiceOverRunning,
            locked: isLocked,
            menuOpen: panel != nil || touchOptionsVisible || stillWatchingPrompt || skipEditActive,
            scrubbing: scrubbing)
    }

    /// The hold began: play at the hold speed with a light tap of haptics (iPhone only), and show the pill. The
    /// hold is unavailable while following the shared party clock. Returns false when no hold started.
    private func beginHoldSpeed() -> Bool {
        guard holdSpeedPress == nil,
              let hold = PlayerHoldSpeed.begin(holdSpeedConditions, currentRate: speed, storedSpeed: storedHoldSpeed)
        else { return false }
        Haptics.tap()
        withAnimation(.easeOut(duration: 0.15)) { holdSpeedPress = hold }
        setPlaybackSpeed(hold.holdRate)
        noteInteraction()
        return true
    }

    /// The hold ended: put the speed from before back, unless the viewer picked another speed during the hold.
    private func endHoldSpeed() {
        guard let hold = holdSpeedPress else { return }
        withAnimation(.easeOut(duration: 0.15)) { holdSpeedPress = nil }
        if let restore = hold.release(currentRate: speed) { setPlaybackSpeed(restore) }
    }

    #if os(macOS)
    private var speedKeyOwner: PlayerLoadToken? {
        guard holdSpeedConditions.allowsHold, acceptsPlayerKeyboardTransport, subtitleTiming.earTool == nil,
              !buffering, !reconnecting else { return nil }
        return coordinator.player?.activeLoadToken
    }

    /// Scroll to seek listens only where the arrow keys would seek.
    private var wheelSeekEnabled: Bool {
        acceptsPlayerKeyboardTransport && !effectivelyLive && duration.isFinite && duration > 0
    }
    #endif

    private func applyVideoSize(_ mode: String) {
        guard ["original", "fill", "stretch"].contains(mode) else { return }
        videoSize = mode
        coordinator.player?.setVideoSize(mode)
        #if os(iOS)
        zoomRevision &+= 1
        coordinator.player?.setPictureZoom(1)
        videoSizeNotice = mode == "fill" ? "Fill" : mode == "stretch" ? "Stretch" : "Fit"
        #endif
        scheduleHide()
    }

    private func restartFromBeginning() {
        issueSeek(to: 0, reason: "restart")
        currentTime = 0
        // Direct onSeek (a restart-to-0 must bypass reportSeek's resume floor), so the
        // account write rides along explicitly, keyed on the CURRENT episode like every
        // other save (the hosts no longer write the account from the closures).
        let owner = coordinator.player?.activeLoadToken
        if assetSanityAttempt.isAccepted(owner: owner),
           let historyDuration = automaticHistoryDuration(owner: owner), historyDuration > 0 {
            if isAetherEngineActive {
                pendingAetherSeekProgressOwner = coordinator.player?.activeLoadToken
            } else {
                if engineWritesOpen, curSourceStream?.mediaServerResumeID == nil { onSeek(0, historyDuration, playbackMutationTarget) }
                lastReported = 0
                saveAccountProgress(0)
            }
        }
        viewerPlay()   // restart is an explicit resume, including its recovery budget
        scheduleHide()
    }

    private var legacyTopBar: some View {
        HStack(spacing: 12) {
            iconButton("chevron.down", label: PlayerTimeChrome.control("Close player")) { leavePlayback() }
            if !curTitle.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    Text(curTitle).font(.headline.weight(.semibold)).foregroundStyle(.white)
                        .lineLimit(1).shadow(radius: 3)
                    if !metadataPills.isEmpty {
                        PlaybackMetadataPills(pills: metadataPills).font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75)).shadow(radius: 2)
                    }
                }
            }
            Spacer()
            if showsPreviousEpisodeControl {
                iconButton("backward.end.fill", label: PlayerTimeChrome.control("Previous episode")) { goToPrevEpisode() }
            }
            if showsNextEpisodeControl {
                iconButton("forward.end.fill", label: PlayerTimeChrome.control("Next episode")) {
                    if duration > 0 { reportProgress(currentTime) }   // flush before advancing (floor-guarded)
                    goToNextEpisode()
                }
            } else if hasNext {
                iconButton("forward.end.fill", label: PlayerTimeChrome.control("Next episode")) {
                    if duration > 0 { reportProgress(currentTime) }   // flush before advancing (floor-guarded)
                    onNext()
                }
            }
            #if os(iOS) || os(macOS)
            // Observe the mounted engine. The button stays absent until AVKit exposes its actual layer.
            if let controller = coordinator.player as? AVPlayerEngineController {
                AVPlayerPictureInPictureButton(controller: controller) { scheduleHide() }
            }
            #if os(iOS) && VORTX_AETHER_ENGINE
            if let aether = coordinator.player as? AetherEngineController {
                AVPlayerPictureInPictureButton(controller: aether.pictureInPicture) { scheduleHide() }
            }
            #endif
            #endif
            #if os(iOS)
            // Manual landscape lock is an iOS-only affordance (macOS windows don't rotate).
            iconButton(forcedLandscape ? "arrow.down.right.and.arrow.up.left"
                                       : "arrow.up.left.and.arrow.down.right", label: PlayerTimeChrome.control("Toggle fullscreen")) {
                forcedLandscape.toggle()
                coordinator.player?.setOrientation(landscape: forcedLandscape)
                scheduleHide()
            }
            #endif
            #if os(macOS)
            // Real in-app fullscreen toggle (item 5): drive the window into native macOS fullscreen so the
            // video goes truly edge-to-edge. Discoverable button here + the standard Ctrl-Cmd-F shortcut
            // (the hidden handler lives in mpvBody). The glyph flips to match the current window state.
            iconButton(macIsFullScreen ? "arrow.down.right.and.arrow.up.left"
                                       : "arrow.up.left.and.arrow.down.right", label: PlayerTimeChrome.control("Toggle fullscreen")) {
                toggleMacFullScreen()
                scheduleHide()
            }
            #endif
            if !isLive {
                // Restart from 0:00 (tvOS parity #5): seek to the start and keep playing.
                iconButton("arrow.counterclockwise", label: PlayerTimeChrome.control("Restart")) {
                    issueSeek(to: 0, reason: "restart")
                    currentTime = 0
                    // Direct onSeek (a restart-to-0 must bypass reportSeek's resume floor), so the
                    // account write rides along explicitly, keyed on the CURRENT episode like every
                    // other save (the hosts no longer write the account from the closures).
                    let owner = coordinator.player?.activeLoadToken
                    if assetSanityAttempt.isAccepted(owner: owner),
                       let historyDuration = automaticHistoryDuration(owner: owner), historyDuration > 0 {
                        if isAetherEngineActive {
                            pendingAetherSeekProgressOwner = coordinator.player?.activeLoadToken
                        } else {
                            if engineWritesOpen, curSourceStream?.mediaServerResumeID == nil { onSeek(0, historyDuration, playbackMutationTarget) }
                            lastReported = 0
                            saveAccountProgress(0)
                        }
                    }
                    viewerPlay()   // restart is an explicit resume, including its recovery budget
                    scheduleHide()
                }
            }
            #if !os(tvOS)
            // Skip-segment editor: offered for any tt####### VOD via the shared SkipEditPolicy gate (CONTENT
            // liveness, never player duration/seekability, so the DV-remux / AVPlayer lane keeps it).
            // Submission is keyless via our skip.vortx.tv worker: no third-party key to open or use it.
            if let m = curMeta, SkipEditPolicy.canEdit(isLiveContent: isLive, contentId: m.libraryId) {
                iconButton(showSkipDBEdit ? "checkmark.bubble.fill" : "checkmark.bubble",
                           label: showSkipDBEdit ? PlayerTimeChrome.control("Close skip editor") : PlayerTimeChrome.control("Edit skip segments")) {
                    toggleSkipDBEditor()
                }
            }
            #endif
            #if os(iOS)
            // Player Lock (touch surfaces): hide the chrome and ignore every tap until the small unlock
            // chip is used, so nothing can accidentally seek/pause. iOS-only affordance (a pointer/remote
            // can't pocket-tap); the state machinery compiles everywhere harmlessly.
            iconButton("lock.open", label: PlayerTimeChrome.control("Lock player controls")) { engageLock() }
            #elseif os(macOS)
            iconButton("airplayvideo", label: PlayerTimeChrome.control("AirPlay")) {
                hideTask?.cancel()
                hideTask = nil
                touchOptionsVisible = true
            }
            .popover(isPresented: $touchOptionsVisible, arrowEdge: .bottom) {
                airPlayOptions.padding(16).frame(width: 290).preferredColorScheme(.dark)
            }
            #endif
            volumeControl   // D5: in-player volume slider + mute (libmpv `volume` / AVPlayer.volume), persisted
            iconButton("gearshape", label: PlayerTimeChrome.control("Player settings")) { openPanel(.playerSettings) }   // decoder toggle + playback info (tvOS parity #22)
            iconButton("arrow.up.forward.app", label: PlayerTimeChrome.control("Play in another app")) {       // hand off to Infuse / VLC / Share
                hideTask?.cancel(); hideTask = nil
                showExternalChooser = true
            }
        }
        // NO GlassEffectContainer here (the old .glassChromeCluster() wrap). Two reasons: (1) the controls
        // use individually clipped materials, so merging them would only produce a continuous blurred slab;
        // (2) on OS 26 a
        // GlassEffectContainer renders interactive descendants with its own monochrome/vibrancy treatment,
        // which visually suppressed the volume Slider's ember accent tint (volumeControl lives in this bar).
        // Dropping the container restores the slider's .tint(Theme.Palette.accent) minimum track.
        .padding(.horizontal).padding(.top, 8)
    }

    /// In-player volume + mute (D5). The speaker button taps to toggle mute; a fixed-width inline slider sets
    /// the level. Both drive the live engine (libmpv `volume` 0-100 / AVPlayer.volume) and persist
    /// `stremiox.playerVolume` + `stremiox.playerMuted`. Fixed width keeps the top bar layout stable; dragging
    /// the slider holds the controls up (cancels the auto-hide), releasing re-arms it.
    private var volumeControl: some View {
        HStack(spacing: 4) {
            Button { togglePlayerMute() } label: {
                Image(systemName: volumeGlyph)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white).shadow(radius: 3)
                    #if os(iOS)
                    .frame(width: 44, height: 44)
                    #else
                    .frame(width: 34, height: 40)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playerMuted ? PlayerTimeChrome.control("Unmute") : PlayerTimeChrome.control("Mute"))
            #if os(macOS)
            // The macOS system slider ignores the app's tint and drew this in white; ours carries the accent.
            VortXSlider(value: Binding(get: { playerMuted ? 0 : playerVolume },
                                       set: { setPlayerVolume($0) }),
                        range: 0...100, onEditingChanged: setVolumeEditing)
                .frame(width: 92)
                .accessibilityLabel(PlayerTimeChrome.control("Volume"))
            #else
            Slider(value: Binding(get: { playerMuted ? 0 : playerVolume },
                                  set: { setPlayerVolume($0) }),
                   in: 0...100, onEditingChanged: setVolumeEditing)
                .tint(Theme.Palette.accent)
                #if os(iOS)
                .frame(width: 204)   // the dedicated options popover keeps a usable continuous volume slider
                #else
                .frame(width: 92)
                #endif
                .accessibilityLabel(PlayerTimeChrome.control("Volume"))
            #endif
        }
    }

    private var centerTransport: some View {
        #if os(iOS)
        touchTransport
        #else
        legacyCenterTransport
        #endif
    }

    private var legacyCenterTransport: some View {
        HStack(spacing: 44) {
            // Skip back by the user's seek step (hidden for live - no fixed timeline to seek within).
            if isLive { liveChannelButton(previous: true) }
            else {
                seekButton("gobackward.\(seekStep)", by: -seekStepSeconds)
            }
            Button { Haptics.tap(); viewerToggleFromWatchPartyInput(); scheduleHide() } label: {
                Image(systemName: isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 50))
                    // The inner 84pt glass face is purely visual; the outer 100pt frame keeps the original
                    // tap target. The player surface clips its material to the Circle and owns a black-only
                    // depth shadow, so AppKit cannot add a rectangular button patch around it.
                    .frame(width: 84, height: 84)
                    .playerControlSurface(in: Circle(), prominent: true)
                    .frame(width: 100, height: 100)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPaused ? PlayerTimeChrome.control("Play") : PlayerTimeChrome.control("Pause"))
            if isLive { liveChannelButton(previous: false) }
            else {
                seekButton("goforward.\(seekStep)", by: seekStepSeconds)
            }
        }
    }

    /// The seek-step setting as seconds, falling back to 10 if the stored value is somehow unparsable.
    private var seekStepSeconds: Double { Double(seekStep) ?? 10 }

    private func playerStep(by delta: Double) -> PlayerSeekStep<PlayerLoadToken>? {
        guard !effectivelyLive else { return nil }
        return PlayerSeekStep(
            owner: coordinator.player?.activeLoadToken,
            generation: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0,
            position: currentTime, delta: delta, limit: duration - 1,
            now: ProcessInfo.processInfo.systemUptime, previous: pendingPlayerStep)
    }

    private func rememberDispatchedStep(_ step: PlayerSeekStep<PlayerLoadToken>?) {
        let av = coordinator.player as? AVPlayerEngineController
        pendingPlayerStep = step?.afterDispatch(
            owner: coordinator.player?.activeLoadToken, generation: av?.currentItemGeneration ?? 0,
            requestedSource: av?.pendingRequestedSourcePositionSeconds)
    }

    /// A9: single logged choke point for a seek so the exportable trail shows every jump (reason, from, to,
    /// duration). maybeResume / nudgeResume and the automatic-skip path log their own dedicated lines.
    private func issueSeek(to target: Double, reason: String) {
        pendingPlayerStep = nil
        #if VORTX_AETHER_ENGINE
        let handlerStart = DispatchTime.now().uptimeNanoseconds
        #endif
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned { googleCast.seek(to: target); return }
        #endif
        // A manual transport seek (and an automatic seek after its decision) retires any position-driven
        // countdown that was built from the old playhead. Cancelled/completed segment memory lives in the
        // policy, so this fencing does not make Back/X or a manual Skip forget the user's choice.
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        guard target.isFinite else { return }
        noteTorrentReadSeek()
        subtitleTiming.playbackSeeked()   // the line tool's anchor and the ear tool's presses end here
        let mpvOwner = (coordinator.player as? MPVMetalViewController)?.activeLoadToken
        let handled = handleDeferredResumeUserSeek(.absolute(target))
        if let owner = mpvOwner, coordinator.player?.activeLoadToken == owner {
            if reason == "scrub" || reason == "watch-party" || reason == "watch-party-sync" {
                pendingPlayerStep = PlayerSeekStep(mpvOwner: owner, destination: handled ? currentTime : target,
                                                   now: ProcessInfo.processInfo.systemUptime)
                pendingMPVPreview.begin(owner: owner)
            } else if reason == "skip" || reason.hasPrefix("skip-") || reason == "automatic-skip" || reason == "restart" {
                pendingMPVPreview.begin(owner: owner)
            }
        }
        // Scrubs and relative hops publish at their input handlers. Never echo incoming sync.
        defer {
            if reason == "chapter" || reason == "restart" || reason == "automatic-skip" || reason.hasPrefix("skip-") {
                publishWatchPartyControl("seek", position: handled ? currentTime : target)
            }
        }
        if handled { return }
        if let visible = currentSkip, !visible.contains(target) { currentSkip = nil }
        cancelPendingResumeForUserSeek()
        if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner {
            assetSanityRequestedResume = target
        }
        DiagnosticsLog.log(
            "playback",
            String(format: "seek reason=%@ from=%.3f to=%.3f duration=%.3f", reason, currentTime, target, duration)
        )
        // Skip and chapter jumps land on their boundary; a scrub keeps the fast keyframe seek.
        #if VORTX_AETHER_ENGINE
        (coordinator.player as? AetherEngineController)?.noteSeekInput(reason, since: handlerStart)
        #endif
        if PlayerSeekPrecision.landsExactly(reason: reason) {
            coordinator.player?.seekExactly(to: target)
        } else {
            coordinator.player?.seek(to: target)
        }
    }

    private func seekBy(_ delta: Double) {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned { pendingPlayerStep = nil; googleCast.seek(by: delta); return }
        #endif
        guard delta.isFinite, currentTime.isFinite else { return }
        if handleDeferredResumeUserSeek(.relative(delta)) {
            noteTorrentReadSeek()
            AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
            pendingPlayerStep = nil
            publishWatchPartyControl("seek", position: currentTime)
            scheduleHide()
            return
        }
        let step = playerStep(by: delta)
        let target = step?.target ?? min(max(currentTime + delta, 0), max(duration - 1, 0))
        issueSeek(to: target, reason: "relative")
        rememberDispatchedStep(step)
        // Wait for the mounted player's clock before changing history, including for a rewind.
        if step == nil { currentTime = target }
        publishWatchPartyControl("seek", position: target)
        scheduleHide()
    }

    private func seekButton(_ icon: String, by delta: Double) -> some View {
        Button {
            seekBy(delta)
        } label: {
            Image(systemName: icon).font(.system(size: 30, weight: .semibold))
                .frame(width: 54, height: 54)
                // Inner 54pt glass surface; outer 60pt frame retains the existing tap target.
                .playerControlSurface(in: Circle())
                .frame(width: 60, height: 60)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(PlayerTimeChrome.seek(delta))
    }

    private var skipEditorTimelineValues: (visible: Bool, start: Double, end: Double) {
        #if os(tvOS)
        return (false, 0, 0)
        #else
        return (showSkipDBEdit, skipDBEditStart, skipDBEditEnd)
        #endif
    }

    private var bottomBar: PlayerBottomBarLayout {
        PlayerBottomBarLayout(
            isLive: isLive,
            live: PlayerLiveIndicator(clock: timePosClock),
            timeline: bottomTimeline,
            editor: bottomSkipEditor,
            toolbar: bottomTransportToolbar
        )
    }

    private var bottomTimeline: PlayerBottomTimeline {
        PlayerBottomTimeline(clock: timePosClock,
                             readout: PlayerTimeReadout(duration: duration, rate: speed, segments: skipSegments.map {
                                 PlayerTimeLabelCore.Segment(kind: $0.kind.rawValue, start: $0.start)
                             }, scrubbing: $scrubbing, scrubTarget: $scrubTarget, touched: { scheduleHide() }),
                             thumbnails: scrubThumbnails) { size in
            PlayerSeekTimelineTrack(
                clock: timePosClock,
                scrubbing: $scrubbing,
                scrubTarget: $scrubTarget,
                duration: duration,
                buffer: bufferClock,
                size: size,
                chapterFractions: chapterFractions,
                accent: Theme.Palette.accentBright,
                animated: !isPaused && controlsVisible && !isLocked,
                skipSegments: skipSegments,
                showSkipEditor: skipEditorTimelineValues.visible,
                skipEditStart: skipEditorTimelineValues.start,
                skipEditEnd: skipEditorTimelineValues.end,
                hover: seekHoverPreview,
                thumbnails: scrubThumbnails,
                onScrubChanged: { showScrubPreview(at: $0) },
                onEditingChanged: { editing in
                    if editing { watchedDwell.reset() }
                    scrubbing = editing
                    if editing {
                        scrubTarget = currentTime; hideTask?.cancel(); hideTask = nil
                        hoverPreviewTime = nil; hoverPreviewRatio = nil
                    } else {
                        let target = scrubTarget
                        currentTime = target
                        issueSeek(to: target, reason: "scrub")
                        reportSeek(currentTime)
                        publishWatchPartyControl("seek", position: currentTime)
                        scrubThumbnails.clear()
                        scheduleHide()
                    }
                },
                onHoverPreviewChanged: { ratio in
                    hoverPreviewRatio = ratio.map { CGFloat($0) }
                    hoverPreviewTime = ratio.map { $0 * max(duration, 0) }
                    if let time = hoverPreviewTime {
                        showScrubPreview(at: time)
                    } else {
                        scrubThumbnails.clear()
                    }
                },
                preview: { time, width in
                    AnyView(trickplayPopup(time: time)
                        .fixedSize()
                        .offset(x: trickplayBubbleOffset(sliderWidth: width), y: -28)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom))))
                }
            )
        }
    }

    private var bottomSkipEditor: PlayerSkipEditorLayout? {
        #if os(tvOS)
        return nil
        #else
        guard showSkipDBEdit, let meta = curMeta else { return nil }
        return skipDBEditBar(meta: meta)
        #endif
    }

    private var bottomTransportToolbar: PlayerTransportToolbar {
        let sourceGroups = currentSourceGroups
        // Capture current playback and account ownership only once per toolbar update.
        let partyAvailable = currentWatchPartyContext != nil
        let chatTicket = playerChatTicket(eligible: partyAvailable)
        return PlayerTransportToolbar(
            speed: controlButton("speedometer", speed == 1.0 ? PlayerTimeChrome.control("Speed") : speedLabel(speed), active: speed != 1.0) { openPanel(.speed) },
            subtitles: controlButton("captions.bubble", PlayerTimeChrome.control("Subtitles")) { openPanel(.subtitles) },
            audio: audioTracks.isEmpty ? nil : controlButton("waveform", PlayerTimeChrome.control("Audio")) { openPanel(.audio) },
            aspect: controlButton("aspectratio", PlayerTimeChrome.control("Aspect")) { openPanel(.video) },
            quality: StreamRanking.hasMultipleResolutions(sourceGroups) ? controlButton("4k.tv", PlayerTimeChrome.control("Quality")) { openPanel(.quality) } : nil,
            sources: PlayerSourceAvailability.hasAlternates(sourceGroups, playable: { canPickSource($0) }) ? controlButton("rectangle.stack", PlayerTimeChrome.control("Sources")) { openPanel(.sources) } : nil,
            episodes: isEpisodePlaybackContext ? controlButton("list.bullet", PlayerTimeChrome.control("Episodes")) {
                if !openPlayerBrowser() { openPanel(.episodes) }
            } : nil,
            chapters: hasChapters ? controlButton("list.bullet.below.rectangle", PlayerTimeChrome.control("Chapters")) { openPanel(.chapters) } : nil,
            watchParty: !partyAvailable
                ? nil : controlButton("person.2.fill", PlayerTimeChrome.control("Watch Party")) { beginWatchParty() },
            partyChat: chatTicket.map { ticket in
                controlButton("bubble.left.and.bubble.right", partyLobby.chatExpanded ? PlayerTimeChrome.control("Hide chat") : PlayerTimeChrome.control("Show chat"),
                              active: partyLobby.chatExpanded) {
                    partyLobby.toggleChat(ticket)
                    noteInteraction()
                }
            },
            grab: controlButton("camera.viewfinder", PlayerTimeChrome.control("Grab")) { grabFrame() },
            sleep: controlButton(sleepArmed ? "moon.zzz.fill" : "moon.zzz", sleepLabel, active: sleepArmed) { openPanel(.sleep) }
        )
    }

    #if !os(tvOS)
    // MARK: - Skip segment edit bar (iOS/Mac)

    /// Seed the skip editor bar from the current playhead + emit one values-free visibility diagnostic.
    /// Shared by the top-bar icon and the overflow "Contribute" row so both open the editor identically.
    private func seedSkipDBEditor() {
        DiagnosticsLog.log("skip", SkipEditPolicy.visibilityDiagnostic(
            canEdit: true, isLiveContent: isLive,
            hasSubmittableId: (curMeta.map { SkipEditPolicy.isSubmittableContentId($0.libraryId) } ?? false),
            engine: coordinator.player?.diagnosticLane ?? "unknown"))
        let snapped = (currentTime * 2).rounded() / 2
        skipDBEditStart = max(0, snapped)
        skipDBEditEnd = min(snapped + 30, duration > 0 ? duration : snapped + 60)
        skipDBEditType = .intro
        skipDBShowEndTime = true
        skipDBSubmitResult = nil
        skipDBReceipt = nil
        skipDBSubmitting = false
        skipDBEditor = nil
        if let load = coordinator.player?.activeLoadToken, let meta = curMeta {
            skipDBEditor = .init(meta: meta, load: load, session: playbackSessionID,
                                 sourceGeneration: sourceSwitchGeneration, episodeGeneration: episodeSwitchGeneration)
        }
        skipDBPreviewing = false
    }

    /// The SYNTHESIZED runtime (source seconds) for a submission when the engine has not emitted a finite
    /// `duration` (the DV-remux INDEFINITE edge). Reuses the loaded meta's human runtime, the same value the
    /// provisional trickplay key uses, and only when it is THIS title's meta. nil when unknown.
    private var skipSubmissionFallbackRuntimeSeconds: Double? {
        guard let m = curMeta, let loaded = core.metaDetails?.meta, loaded.id == m.libraryId,
              let secs = loaded.runtimeSeconds, secs > 0 else { return nil }
        return secs
    }

    private func skipSubmission(_ meta: PlaybackMeta) -> SkipEditPolicy.Submission {
        let launch = downloadedPlayback == nil ? recordMeta : nil
        let row = SkipEditPolicy.CatalogueEpisode(
            seriesId: launch?.type.lowercased() == "series" ? launch?.libraryId : nil,
            videoId: meta.videoId, rows: episodes, refreshed: authoritativeSeriesEpisodes
        ) { ($0.id, $0.season, $0.episode) }
        return .init(mediaType: meta.type, imdbId: meta.libraryId, videoId: meta.videoId,
              saved: downloadedPlayback != nil, declaredSeason: meta.season, episode: meta.episode,
              kind: skipDBEditType.rawValue, startSeconds: skipDBEditStart,
              endSeconds: !skipDBShowEndTime && duration > 0 ? duration : skipDBEditEnd,
              durationMs: SkipEditPolicy.submissionDurationMs(playerDurationSeconds: duration,
                  fallbackRuntimeSeconds: skipSubmissionFallbackRuntimeSeconds), catalogueEpisode: row)
    }

    private func skipDBCurrent(_ editor: SkipDBClient.Editor) -> Bool {
        showSkipDBEdit && skipDBEditor?.id == editor.id && !playbackExited && !isLive && !isTrailer
            && !hasUncommittedIssuedMedia && !persistenceBlockedForExit && pendingAdvance == nil && supersededAdvance == nil
            && assetSanityAttempt.isAccepted(owner: editor.load)
            && curMeta == editor.meta && playbackMutationTarget.stillOwnsCurrentContext(core: core)
            && editor.owns(load: coordinator.player?.activeLoadToken, session: playbackSessionID,
                           sourceGeneration: sourceSwitchGeneration, episodeGeneration: episodeSwitchGeneration)
    }

    private func skipDBIssue(_ meta: PlaybackMeta) -> String? {
        guard let editor = skipDBEditor, meta == editor.meta, skipDBCurrent(editor) else { return "Reopen the editor for this source." }
        return skipSubmission(meta).issue
    }

    private func skipDBSummary(_ meta: PlaybackMeta) -> String? {
        skipDBEditor?.destinations.summary(for: skipSubmission(meta))
    }

    private func skipDBEditBar(meta: PlaybackMeta) -> PlayerSkipEditorLayout {
        PlayerSkipEditorLayout(
            typeControls: { skipDBEditTypeControls(meta: meta) },
            timeControls: { skipDBEditTimeControls() },
            actions: { skipDBEditActions(meta: meta) },
            note: skipDBReceipt ?? skipDBSummary(meta),
            error: skipDBIssue(meta)
        )
    }

    private func skipDBEditTypeControls(meta: PlaybackMeta) -> AnyView {
        return AnyView(
            HStack(spacing: 6) {
                Text("Skip")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.45))
                Menu {
                    ForEach(SkipDBSubmitView.SegmentType.available(in: meta.type)) { t in
                        Button {
                            skipDBEditType = t
                            skipDBSubmitResult = nil
                            skipDBReceipt = nil
                            if t == .outro && duration.isFinite && duration > 0 {
                                skipDBShowEndTime = false
                                skipDBEditEnd = duration > 0 ? duration : skipDBEditEnd
                            } else {
                                skipDBShowEndTime = true
                            }
                        } label: {
                            let k = "\(meta.libraryId):\(meta.season ?? 0):\(meta.episode ?? 0):\(t.rawValue)"
                            Label(t.label, systemImage: skipDBSubmittedKeys.contains(k) ? "checkmark" : "")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(skipDBEditType.label).font(.caption.weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .vortxGlassControl(in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                if hasChapters {
                    PlayerChapterStepButtons(clock: timePosClock,
                                             boundaries: chapterFractions.map { $0 * duration }) { target, reason in
                        issueSeek(to: target, reason: reason)
                    }
                }
            }
            .disabled(skipDBSubmitting)
        )
    }

    private func refreshRecordedIntroEnd(for editor: SkipDBClient.Editor, owner: SkipLookupRequestOwner<PlayerLoadToken>,
                                         applying offer: (draft: SkipEditPolicy.Submission, timestampMs: Int)? = nil) {
        guard let attempt = skipFetchAttempt else { return }
        Task { @MainActor in
            @MainActor func current() -> Bool {
                guard !skipDBSubmitting, skipDBReceipt == nil, skipDBCurrent(editor), skipFetchAttempt == attempt,
                      skipFetchOwner == owner, currentSkipLookupOwner == owner else { return false }
                guard let offer else { return true }
                return skipDBIntroEndMs == offer.timestampMs && skipSubmission(editor.meta) == offer.draft
            }
            guard current() else { return }
            let latest = await SkipTimestampService.cachedIntroEnd(for: owner)
            guard current() else { return }
            // An expired offer disappears. A replacement needs its own explicit tap.
            skipDBIntroEndMs = latest
            if let offer, latest == offer.timestampMs, let end = offer.draft.suggestedIntroEnd(timestampMs: latest) {
                skipDBEditEnd = end
            }
        }
    }

    private func skipDBEditTimeControls() -> AnyView {
        let segDuration = skipDBEditEnd - skipDBEditStart
        return AnyView(
            HStack(spacing: 6) {
                skipDBTimeControl(label: "Start", seconds: $skipDBEditStart, isEnd: false)

                if skipDBEditType == .outro && !skipDBShowEndTime && duration.isFinite && duration > 0 {
                    Button {
                        skipDBShowEndTime = true
                    } label: {
                        HStack(spacing: 4) {
                            Text("End").font(.caption2).foregroundStyle(.white.opacity(0.5))
                            Text("stream end")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.35))
                            Image(systemName: "plus.circle")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                    .buttonStyle(.plain)
                    .skipDBTooltip("Add a custom end time")
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .vortxGlassControl(in: RoundedRectangle(cornerRadius: 6))
                } else {
                    Text(String(format: "%.1fs", max(0, segDuration)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.4))
                        .frame(minWidth: 34, alignment: .center)

                    skipDBTimeControl(label: "End", seconds: $skipDBEditEnd, isEnd: true)

                    if skipDBEditType == .outro && duration.isFinite && duration > 0 {
                        Button {
                            skipDBShowEndTime = false
                            skipDBEditEnd = duration > 0 ? duration : skipDBEditEnd
                        } label: {
                            Image(systemName: "xmark.circle")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        .buttonStyle(.plain)
                        .skipDBTooltip("Use stream end instead")
                    }

                    if skipDBEditType == .intro, skipDBReceipt == nil, let recordedEnd = skipDBIntroEndMs,
                       let editor = skipDBEditor, let owner = skipFetchOwner, currentSkipLookupOwner == owner,
                       skipDBCurrent(editor) {
                        let draft = skipSubmission(editor.meta)
                        if let suggestedEnd = draft.suggestedIntroEnd(timestampMs: recordedEnd) {
                            Button {
                                refreshRecordedIntroEnd(for: editor, owner: owner, applying: (draft, recordedEnd))
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "wand.and.stars").font(.caption2)
                                    Text(skipDBFormatTime(suggestedEnd)).font(.caption2.monospacedDigit())
                                }
                                .foregroundStyle(.yellow.opacity(0.85))
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(.yellow.opacity(0.15), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .skipDBTooltip("Use the recorded intro end for this video")
                        }
                    }
                }
            }
            .disabled(skipDBSubmitting)
            .onValueChange(of: skipDBEditStart) { _ in skipDBReceipt = nil; skipDBSubmitResult = nil }
            .onValueChange(of: skipDBEditEnd) { _ in skipDBReceipt = nil; skipDBSubmitResult = nil }
        )
    }

    private func stopSkipDBPreview() {
        let returnPosition = skipDBPreviewReturnPosition
        let wasPaused = skipDBPreviewWasPaused
        let ownsMedia = skipDBPreviewOwner != nil && skipDBPreviewOwner == coordinator.player?.activeLoadToken
        skipDBPreviewing = false
        skipDBPreviewReturnPosition = nil
        skipDBPreviewOwner = nil
        guard ownsMedia else { return }
        if let returnPosition {
            issueSeek(to: returnPosition, reason: "preview-exit")
            currentTime = returnPosition
        }
        if wasPaused { viewerPause() }
    }

    private func toggleSkipDBEditor() {
        if showSkipDBEdit {
            if skipDBPreviewing { stopSkipDBPreview() }
            showSkipDBEdit = false
        } else {
            seedSkipDBEditor()
            skipDBIntroEndMs = nil
            showSkipDBEdit = true
            if let editor = skipDBEditor, let owner = skipFetchOwner {
                refreshRecordedIntroEnd(for: editor, owner: owner)
            }
        }
    }

    private func skipDBEditActions(meta: PlaybackMeta) -> AnyView {
        let submittedKey = "\(meta.libraryId):\(meta.season ?? 0):\(meta.episode ?? 0):\(skipDBEditType.rawValue)"
        let alreadySubmitted = skipDBSubmittedKeys.contains(submittedKey)
        return AnyView(
            HStack(spacing: 8) {
                Button {
                    if skipDBPreviewing {
                        stopSkipDBPreview()
                    } else {
                        skipDBPreviewReturnPosition = currentTime
                        skipDBPreviewWasPaused = isPaused
                        skipDBPreviewOwner = coordinator.player?.activeLoadToken
                        skipDBPreviewing = true
                        issueSeek(to: max(0, skipDBEditStart - 2), reason: "preview-start")
                        viewerPlay()
                    }
                } label: {
                    Image(systemName: skipDBPreviewing ? "stop.circle.fill" : "play.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(skipDBPreviewing ? Color.yellow : .white)
                        .padding(5)
                }
                .buttonStyle(.plain)
                .skipDBTooltip("Preview: plays 2s before start, jumps to end")

                if skipDBSubmitting {
                    ProgressView().controlSize(.small).tint(Theme.Palette.accent).padding(.horizontal, 4)
                } else if skipDBSubmitResult == true {
                    Label("Submitted", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                        .onTapGesture { skipDBSubmitResult = nil; skipDBReceipt = nil }
                } else if skipDBReceipt != nil {
                    Button("Edit") { skipDBReceipt = nil; skipDBSubmitResult = nil }
                        .font(.caption.weight(.semibold))
                } else {
                    Button {
                        doSkipDBSubmit(meta: meta)
                    } label: {
                        Text(alreadySubmitted ? "Resubmit" : "Submit")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.Palette.onAccent)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .vortxGlassControl(in: Capsule(), active: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(skipDBIssue(meta) != nil)
                }

                Button {
                    showSkipDBEdit = false
                    if skipDBPreviewing { stopSkipDBPreview() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(5)
                }
                .buttonStyle(.plain)
                .skipDBTooltip("Close editor")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .vortxGlassControl(in: RoundedRectangle(cornerRadius: 8))
        )
    }

    private func skipDBTimeControl(label: String, seconds: Binding<Double>, isEnd: Bool) -> AnyView {
        AnyView(
            HStack(spacing: 4) {
                Button {
                    issueSeek(to: seconds.wrappedValue, reason: isEnd ? "editor-end" : "editor-start")
                } label: {
                    Text(label)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .skipDBTooltip(isEnd ? "Jump to end" : "Jump to start")

                Button {
                    let snapped = (currentTime * 10).rounded() / 10
                    seconds.wrappedValue = max(0, snapped)
                } label: {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                .skipDBTooltip("Set to playhead")

                Text(skipDBFormatTime(seconds.wrappedValue))
                    .font(.caption.monospacedDigit()).foregroundStyle(.white)
                    .frame(minWidth: 44, alignment: .center)

                HStack(spacing: 2) {
                    skipDBNudgeButton(seconds: seconds, delta: -0.5, label: "−½")
                    skipDBNudgeButton(seconds: seconds, delta: -0.1, label: "−·")
                    skipDBNudgeButton(seconds: seconds, delta: +0.1, label: "+·")
                    skipDBNudgeButton(seconds: seconds, delta: +0.5, label: "+½")
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .vortxGlassControl(in: RoundedRectangle(cornerRadius: 7))
        )
    }

    @ViewBuilder private func skipDBNudgeButton(seconds: Binding<Double>, delta: Double, label: String) -> some View {
        Button {
            let cap = duration > 0 ? duration : Double.greatestFiniteMagnitude
            seconds.wrappedValue = min(cap, max(0, seconds.wrappedValue + delta))
        } label: {
            Text(label)
                .font(.system(size: 9, weight: .semibold).monospacedDigit())
                .frame(width: 20, height: 20)
                .vortxGlassControl(in: RoundedRectangle(cornerRadius: 4))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private func skipDBFormatTime(_ sec: Double) -> String {
        guard sec.isFinite, sec <= Double(Int32.max) else { return "–" }
        let total = max(0, sec)
        let m = Int(total) / 60
        let s = total - Double(m * 60)
        return String(format: "%d:%04.1f", m, s)
    }

    fileprivate struct SkipDBHoverTooltip: ViewModifier {
        let text: String
        @State private var hovered = false
        func body(content: Content) -> some View {
            content
                .onHover { hovered = $0 }
                .overlay(alignment: .top) {
                    if hovered {
                        Text(text)
                            .font(.system(size: 10))
                            .lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .vortxGlassControl(in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.white)
                            .fixedSize()
                            .offset(y: -20)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                            .zIndex(999)
                    }
                }
        }
    }

    /// Submit the edited segment. Freeze the draft at the tap, before scheduling any work.
    private func doSkipDBSubmit(meta: PlaybackMeta) {
        guard let editor = skipDBEditor, !skipDBSubmitting, skipDBReceipt == nil, skipDBIssue(meta) == nil else { return }
        let request = skipSubmission(meta)
        let cut = duration
        // A community edit can retire the cached span even if the primary submission fails.
        skipDBIntroEndMs = nil
        skipDBSubmitting = true
        Task { @MainActor in
            let report = await SkipDBClient.submit(request, to: editor.destinations, current: {
                skipDBCurrent(editor) && request.retainsCatalogueEpisode(skipSubmission(editor.meta))
            }, lookupDuration: cut)
            guard skipDBCurrent(editor) else { return }
            if report.stored {
                skipDBSubmittedKeys.insert("\(meta.libraryId):\(meta.season ?? 0):\(meta.episode ?? 0):\(request.kind)")
                invalidateSkipLookup()
                fetchSkipTimestamps()
            }
            skipDBSubmitResult = report.stored
            skipDBReceipt = report.message
            skipDBSubmitting = false
        }
    }
    #endif

    /// The Live position indicator shown in place of the scrubber: a pulsing red dot + "LIVE", and a
    /// running elapsed timer so the user can still see playback is advancing.
    private var liveIndicator: PlayerLiveIndicator {
        PlayerLiveIndicator(clock: timePosClock)
    }

    private func controlButton(_ icon: String, _ title: String, active: Bool = false, action: @escaping () -> Void) -> PlayerControlButton {
        PlayerControlButton(icon: icon, title: title, active: active, action: action)
    }

    private func iconButton(_ systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                // The material stays inside the Circle; this helper is shared by every legacy top-bar
                // action, including macOS, where an unstyled Button would otherwise paint a square.
                .playerControlSurface(in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    #if os(iOS) || os(macOS)
    /// PiP is a real AVPlayer capability, not a routing intent. Keep the control out of the accessibility tree
    /// until AVKit reports support or an active/transitioning controller, and keep its disabled state truthful
    /// while AVKit owns a start or stop transition.
    private struct AVPlayerPictureInPictureButton<Controller: PlayerPictureInPictureControlling>: View {
        @ObservedObject var controller: Controller
        let onInteraction: () -> Void

        var body: some View {
            if controller.isPictureInPicturePossible
                || controller.isPictureInPictureActive
                || controller.isPictureInPictureTransitioning {
                Button {
                    let accepted = controller.isPictureInPictureActive
                        ? controller.stopPictureInPicture()
                        : controller.startPictureInPicture()
                    if accepted { onInteraction() }
                } label: {
                    Group {
                        if controller.isPictureInPictureTransitioning {
                            ProgressView()
                        } else {
                            Image(systemName: controller.isPictureInPictureActive ? "pip.exit" : "pip.enter")
                        }
                    }
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .playerControlSurface(in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(controller.isPictureInPictureTransitioning)
                .accessibilityLabel(pictureInPictureAccessibilityLabel)
            }
        }

        private var pictureInPictureAccessibilityLabel: String {
            switch controller.pictureInPictureTransition {
            case .some(.starting): return PlayerTimeChrome.control("Starting Picture in Picture")
            case .some(.stopping): return PlayerTimeChrome.control("Stopping Picture in Picture")
            case nil:
                return controller.isPictureInPictureActive
                    ? PlayerTimeChrome.control("Exit Picture in Picture")
                    : PlayerTimeChrome.control("Enter Picture in Picture")
            }
        }
    }
    #endif

    // MARK: - Skip intro / outro

    private var autoSkipMediaIdentity: String {
        if let m = curMeta ?? recordMeta {
            return "media:\(m.libraryId):\(m.videoId)"
        }
        return "url:\((curURL ?? url).absoluteString)"
    }

    private func refreshAutoSkipSettings() {
        let stored = AutoSkipSettings.delaySeconds()
        let profile = PlayerAutomaticCaptionChoice.preferenceProfile(playbackMutationTarget, core: core)
        let kinds = AutoSkipKinds.read(profile: profile)
        guard stored != autoSkipDelaySeconds || kinds != autoSkipKinds else { return }
        let previousDelay = autoSkipKinds.delay(for: currentSkip, configured: autoSkipDelaySeconds)
        autoSkipKinds = kinds
        autoSkipDelaySeconds = stored
        guard kinds.delay(for: currentSkip, configured: stored) != previousDelay else { return }
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        // Re-evaluate the visible segment immediately. Off keeps the manual Skip affordance while removing
        // the countdown; a newly selected delay starts from the current position, never from stale telemetry.
        updateCurrentSkip(at: currentTime)
    }

    private func autoSkipRemaining(for segment: SkipSegment) -> Double? {
        guard !segment.manualOnly, !skipTimingPending || (segment.kind != .credits && segment.kind != .preview) else { return nil }
        guard watchPartyPanelModel?.isFollowing != true, autoSkipDelaySeconds > 0,
              autoSkipKinds.delay(for: segment, configured: autoSkipDelaySeconds) > 0,
              !autoSkipCountdownShown.isSuppressed(for: segment),
              autoSkipCountdownShown.activeSegment == AutoSkipSegmentKey(segment: segment) else { return nil }
        return max(0, autoSkipDelaySeconds - autoSkipCountdownShown.accruedPlaybackSeconds)
    }

    private func skipImmediately(_ segment: SkipSegment) {
        guard hasStartedPlaying, !loadFailed, !isLocked, currentSkip == segment,
              segment.contains(currentTime), !autoSkipCountdown.isSuppressed(for: segment) else { return }
        AutoSkipCountdownPolicy.complete(state: &autoSkipCountdown, segment: segment)
        Haptics.success()
        issueSeek(to: segment.end, reason: "skip-\(segment.kind.rawValue)")
        currentTime = segment.end
        updateCurrentSkip(at: segment.end)
    }

    private func cancelAutomaticSkip(_ segment: SkipSegment) {
        guard hasStartedPlaying, !loadFailed, !isLocked, currentSkip == segment else { return }
        AutoSkipCountdownPolicy.cancel(state: &autoSkipCountdown, segment: segment)
        DiagnosticsLog.log("playback", "automatic skip cancelled kind=\(segment.kind.rawValue) start=\(segment.start)")
    }

    /// Up Next replaces the credits pill, so its Watch Credits action must cancel the same countdown.
    /// Otherwise the old five-second automatic seek would still jump to EOF behind the dismissed band.
    private func watchCredits() {
        guard hasStartedPlaying, !loadFailed else { return }
        if let segment = currentSkip, segment.kind == .credits {
            AutoSkipCountdownPolicy.cancel(state: &autoSkipCountdown, segment: segment)
        }
        upNextSuppressed = true
    }

    private var skipSharesChrome: Bool {
        #if os(macOS)
        // A fixed layout fact: pointer movement reveals the Mac chrome, so Skip stays up beside it and
        // PlayerSkipChromePolicy lifts it above the bar. The prompt shows with the chrome hidden either way.
        return true
        #else
        return false
        #endif
    }

    private func skipPill(_ segment: SkipSegment) -> some View {
        let interactionMediaID = autoSkipMediaIdentity
        // The ledger and rendered epochs are equal; body already depends on the rendered copy here.
        let interactionEpoch = autoSkipCountdown.epoch
        let interactionSource = sourceSwitchGeneration
        let interactionEpisode = episodeSwitchGeneration
        return VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 6) {
                    Button {
                        // Timing may improve between touch-down and release. Manual Skip follows
                        // the current marker for this file independently of the automatic timer.
                        guard autoSkipMediaIdentity == interactionMediaID,
                              sourceSwitchGeneration == interactionSource,
                              episodeSwitchGeneration == interactionEpisode,
                              let latest = currentSkip, latest.kind == segment.kind else { return }
                        skipImmediately(latest)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "forward.fill")
                            if let remaining = autoSkipRemaining(for: segment) {
                                Text(segment.countdownLabel(remaining: remaining))
                                    .fontWeight(.semibold).monospacedDigit()
                            } else {
                                Text(segment.label).fontWeight(.semibold)
                            }
                        }
                        .padding(.leading, 22).padding(.vertical, 12).padding(.trailing, 12)
                        .foregroundStyle(Theme.Palette.onAccent)
                        .vortxGlassProminent(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(segment.skipNowLabel)
                    .accessibilityHint(SkipSegment.skipHint)

                    if autoSkipRemaining(for: segment) != nil {
                        Button {
                            guard AutoSkipCountdownPolicy.isCurrent(
                                state: autoSkipCountdown, mediaID: interactionMediaID,
                                segment: segment, epoch: interactionEpoch
                            ) else { return }
                            cancelAutomaticSkip(segment)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Theme.Palette.textPrimary)
                                .frame(width: 44, height: 44)
                                .vortxGlassControl(in: Circle(), idleTint: VortXGlass.playerControlTint)
                            .background { Circle().fill(.black.opacity(0.48)).allowsHitTesting(false) }
                            .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(segment.cancelLabel)
                        .accessibilityHint(SkipSegment.cancelHint)
                    }
                }
                .padding(.trailing, 28)
                .padding(.bottom, CGFloat(PlayerSkipChromePolicy.bottomPadding(
                    sharesChrome: skipSharesChrome, chromeHeight: Double(bottomChromeHeight))))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: bottomChromeHeight)
        .transition(.opacity)
    }

    private func updateCurrentSkip(at time: Double) {
        let skip = hasStartedPlaying ? skipSegments.first { $0.contains(time) } : nil
        let awaitingSceneBoundary = skipTimingPending && (skip?.kind == .credits || skip?.kind == .preview)
        let promptAvailable = !controlsVisible && !isLocked && panel == nil && !skipEditActive
            && !stillWatchingPrompt && !loadFailed
            && (skip?.kind == .credits || upNextRemaining == nil)
        let decision = AutoSkipCountdownPolicy.advance(
            state: &autoSkipCountdown,
            mediaID: autoSkipMediaIdentity,
            segment: watchPartyPanelModel?.isFollowing == true ? nil : skip,
            position: time,
            duration: duration,
            playbackActive: hasStartedPlaying && !isPaused && !buffering && promptAvailable
                && (skip?.kind != .credits || !upNextSuppressed),
            delaySeconds: awaitingSceneBoundary ? 0 : autoSkipKinds.delay(for: skip, configured: autoSkipDelaySeconds)
        )
        if case .skip(_, let target, _) = decision, let skip {
            DiagnosticsLog.log(
                "playback",
                String(
                    format: "automatic skip kind=%@ start=%.3fs end=%.3fs observed=%.3fs",
                    skip.kind.rawValue,
                    skip.start,
                    target,
                    time
                )
            )
            issueSeek(to: target, reason: "automatic-skip")
            currentTime = target
            if currentSkip != nil { withAnimation { currentSkip = nil } }
            return
        }
        if skip != currentSkip {
            withAnimation(.easeInOut(duration: 0.2)) { currentSkip = skip }
        }
    }
    private func refreshSkipSegments() {
        let chapters = coordinator.player?.editionChapters() ?? []
        chapterInventoryOwner = currentChapterInventoryOwner
        chapterInventoryCount = chapters.count
        let chapterCandidates = SkipSegments.chapterCandidates(chapters: chapters, duration: duration)
        let remote = skipFetchOwner == currentSkipLookupOwner ? apiSkipCandidates : []
        // A closing decoder may clear its duration before EOF. Retire its buttons immediately,
        // but keep the terminal scene guard until the next admitted source resets this timeline.
        skipTimeline = duration.isFinite && duration > 0
            ? SegmentResolver.timeline(chapterCandidates + remote, duration: duration)
            : SkipTimeline(segments: [], protectedUntil: skipTimeline.protectedUntil)
        refreshUpNextRemaining()
        chapterFractions = ChapterMarks.fractions(chapters: chapters, duration: duration)
        updateCurrentSkip(at: currentTime)
    }
    private var currentSkipLookupOwner: SkipLookupRequestOwner<PlayerLoadToken>? {
        guard let m = curMeta, pendingAdvance == nil,
              !isTrailer, !effectivelyLive,
              let loadToken = coordinator.player?.activeLoadToken,
              assetSanityAttempt.isAccepted(owner: loadToken) else { return nil }
        return SkipLookupRequestOwner(libraryId: m.libraryId, videoId: m.videoId, type: m.type,
                                      saved: downloadedPlayback != nil, season: m.season, episode: m.episode,
                                      durationSeconds: duration, sourceGeneration: sourceSwitchGeneration,
                                      loadToken: loadToken)
    }

    private func invalidateSkipLookup(awaitingTiming: Bool = false, retiringSource: Bool = false) {
        skipTimingPending = awaitingTiming
        skipFetchTask?.cancel()
        skipFetchTask = nil
        skipFetchOwner = nil
        skipFetchAttempt = nil
        apiSkipCandidates = []
        #if !os(tvOS)
        skipDBIntroEndMs = nil
        #endif
        if retiringSource {
            // The outgoing decoder's chapter list can still be visible during an accepted rebind.
            skipTimeline = SkipTimeline(segments: [], protectedUntil: 0)
            return
        }
        refreshSkipSegments()
    }

    /// Called by the current duration event before its positive-duration side-effect guard.
    private func retireUnusableSkipLookupDuration(loadToken: PlayerLoadToken?, durationSeconds: Double) {
        guard let loadToken, loadToken == coordinator.player?.activeLoadToken,
              pendingAdvance == nil, assetSanityAttempt.isAccepted(owner: loadToken),
              SkipLookupRequestOwner<PlayerLoadToken>.usableMilliseconds(durationSeconds) == nil else { return }
        skipTimeline = skipTimeline.retiringDuration(pending: skipTimingPending)
        invalidateSkipLookup()
    }

    private func fetchSkipTimestamps() {
        AutoSkipCountdownPolicy.bindMedia(&autoSkipCountdown, mediaID: autoSkipMediaIdentity)
        guard let owner = currentSkipLookupOwner else {
            invalidateSkipLookup()
            return
        }
        guard owner.shouldStart(replacing: skipFetchOwner,
                                previousTaskIsCancelled: skipFetchTask?.isCancelled ?? true) else { return }
        invalidateSkipLookup(awaitingTiming: true)
        let attempt = UUID()
        skipFetchOwner = owner
        skipFetchAttempt = attempt
        skipFetchTask = Task { @MainActor in
            var completed = false
            defer {
                // A rejected finished task is not a successful cached/coalesced request. Do not retire a successor.
                if !completed, skipFetchAttempt == attempt { invalidateSkipLookup() }
            }
            let found = await SkipTimestampService.candidates(
                imdbId: owner.metaId, season: owner.season, episode: owner.episode,
                durationSeconds: owner.durationSeconds
            )
            guard skipFetchAttempt == attempt, skipFetchOwner == owner,
                  owner.canPublish(current: currentSkipLookupOwner, isCancelled: Task.isCancelled) else { return }
            apiSkipCandidates = found
            skipTimingPending = false
            refreshSkipSegments()
            #if !os(tvOS)
            if showSkipDBEdit, let editor = skipDBEditor {
                refreshRecordedIntroEnd(for: editor, owner: owner)
            }
            #endif
            completed = true
        }
    }

    // MARK: - Add-on subtitles

    private func streamSubtitleChoices(excluding indexed: [AddonSubtitle]) -> [AddonSubtitle] {
        guard !playbackExited, !effectivelyLive, !castOwnsPlayback, !isTrailer, !curIsTorrent,
              downloadedPlayback == nil, pendingAdvance == nil, curDebridRef == nil, curHeaders?.isEmpty != false,
              let meta = curMeta, let owner = addonSubsOwner, let player = coordinator.player,
              ObjectIdentifier(player) == owner.player, player.activeLoadToken == owner.load,
              addonSubsLoadLifetime?.isCurrent == true, player.subtitleAlignmentRevision != nil,
              owner.query == .init(type: meta.type, libraryID: meta.libraryId, videoID: meta.videoId),
              owner.target == playbackMutationTarget, owner.target.stillOwnsCurrentContext(core: core),
              CredentialScopeRegistry.shared.isCurrent(owner.credential),
              LegacyWatchOwnership.applicationEpochIsCurrent(owner.applicationEpoch),
              ProfileStore.shared.active?.isKids == false, !ProfileStore.activeIsKids(),
              let url = curURL, let stream = currentStream, !stream.streamSubtitles.isEmpty,
              stream.url == url.absoluteString, stream.mediaServerPlaybackURL == nil else { return [] }
        let groups = mountedSourceEvidence
        guard curSourceStream != nil || groups.lazy.flatMap(\.streams).filter({ $0.url == stream.url }).prefix(2).count == 1,
              let base = engineAddonBase(for: stream, groups: groups) else { return [] }
        return StreamSubtitleChoices.offered(by: stream, base: base, installed: core.addons,
            disabled: ProfileStore.activeDisabledAddons(), session: streamSubtitleSession, excluding: indexed)
    }

    private var subtitleMenuFiles: [AddonSubtitle] {
        streamSubtitleChoices(excluding: addonSubs) + addonSubs
    }

    private func ownsStreamSubtitle(_ sub: AddonSubtitle) -> Bool {
        sub.streamSession == nil || (sub.streamSession == streamSubtitleSession &&
            streamSubtitleChoices(excluding: []).contains(sub))
    }

    private func fetchAddonSubtitles(retryFailures: Bool = false) {
        guard !playbackExited, let m = curMeta, let player = coordinator.player, let load = player.activeLoadToken,
              let applicationEpoch = LegacyWatchOwnership.captureApplicationEpoch() else { return }
        let target = playbackMutationTarget
        let credential = CredentialScopeRegistry.shared.capture()
        guard target.stillOwnsCurrentContext(core: core) else { return }
        // Some engines expose an additional native-mount lifetime; their retired same-token mount
        // must not publish. Engines without that optional capability still use their real load token.
        let loadLifetime = player.captureSubtitleContributionLoad(for: load)
        let owner = AddonSubtitleFetchOwner(player: ObjectIdentifier(player), load: load, target: target,
            credential: credential, applicationEpoch: applicationEpoch,
            query: .init(type: m.type, libraryID: m.libraryId, videoID: m.videoId))
        // A warming engine may expose the load token before it can issue a file lifetime.
        if addonSubsOwner == owner, addonSubsLoadLifetime == nil, let loadLifetime {
            addonSubsLoadLifetime = loadLifetime
        }
        if addonSubsOwner != owner || addonSubsLoadLifetime?.isCurrent == false {
            addonSubsOwner = owner; addonSubsLoadLifetime = loadLifetime
            streamSubtitleSession = UUID()
            mountedForcedFiles = .init()
            addonSubsRequests.reset(); addonSubsKey = ""
            addonSubsResolution.reset(); addonSubsResolveTried = false
            addonSubs = []; addedSubURLs = []
            refreshAddonSubtitleRows()
        }
        let sources = SubtitleAddonService.installedSources(engine: core.addons, account: account.addons)
        guard !sources.isEmpty else {
            addonSubsRequests.updateSources([]); addonSubs = []
            refreshAddonSubtitleRows()
            return
        }
        guard addonSubsResolution.pending == nil else { return }
        if m.libraryId.lowercased().hasPrefix("tmdb:"),
           CommunityTrickplay.cachedIMDbID(for: m.libraryId) == nil,
           !addonSubsResolveTried {
            addonSubsResolveTried = true
            guard let request = addonSubsResolution.begin(query: owner.query) else { return }
            Task { @MainActor in
                _ = await CommunityTrickplay.resolveIMDbID(rawId: m.libraryId, seriesHint: m.season != nil)
                guard !Task.isCancelled, !playbackExited, addonSubsOwner == owner, addonSubsResolution.pending == request,
                      player === coordinator.player, player.activeLoadToken == load,
                      loadLifetime?.isCurrent != false, target.stillOwnsCurrentContext(core: core),
                      curMeta?.type == m.type, curMeta?.videoId == m.videoId, curMeta?.libraryId == m.libraryId,
                      CredentialScopeRegistry.shared.isCurrent(credential),
                      LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch) else { return }
                guard addonSubsResolution.finish(request, currentQuery: owner.query) else { return }
                fetchAddonSubtitles(retryFailures: retryFailures)
                fetchPooledSubtitles()
            }
            return
        }
        let effectiveVideoId = SubtitleRequestMetadata.effectiveVideoID(
            libraryID: m.libraryId, videoID: m.videoId,
            cachedIMDbID: CommunityTrickplay.cachedIMDbID(for: m.libraryId))
        let metadata = currentStream?.behaviorHints?.subtitleMetadata ?? .init()
        let key = metadata.resourcePath(type: m.type, videoID: effectiveVideoId)
        if addonSubsKey != key {
            addonSubsKey = key; addonSubsRequests.reset()
            addonSubs = []; addedSubURLs = []
        }
        let request = addonSubsRequests.begin(key: key, sources: sources, retryFailures: retryFailures)
        addonSubs = addonSubsRequests.subtitles
        refreshAddonSubtitleRows()
        guard let request else { return }
        Task { @MainActor in
            let outcome = await SubtitleAddonService.fetchOutcome(sources: request.sources, type: m.type,
                videoId: effectiveVideoId, metadata: metadata)
            guard !Task.isCancelled, !playbackExited, addonSubsOwner == owner, addonSubsKey == key,
                  player === coordinator.player, player.activeLoadToken == load,
                  loadLifetime?.isCurrent != false, target.stillOwnsCurrentContext(core: core),
                  curMeta?.type == m.type, curMeta?.videoId == m.videoId, curMeta?.libraryId == m.libraryId,
                  (currentStream?.behaviorHints?.subtitleMetadata ?? .init()) == metadata,
                  CredentialScopeRegistry.shared.isCurrent(credential),
                  LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch) else { return }
            let currentSources = SubtitleAddonService.installedSources(engine: core.addons, account: account.addons)
            addonSubsRequests.updateSources(currentSources)
            guard addonSubsRequests.finish(request, outcome: outcome) else { return }
            addonSubs = addonSubsRequests.subtitles
            VXProbe.log("subs", "add-on subtitles listed count=\(addonSubs.count) sources=\(currentSources.count) failed_sources=\(addonSubsRequests.failedSourceCount)")
            refreshAddonSubtitleRows()
            autoSelectAddonSubtitleIfNeeded()
            // A roster that completed while this request ran may introduce a NEW source. Ordinary
            // reconciliation never retries failed sources and stops once all current sources are known.
            fetchAddonSubtitles()
        }
    }

    private var keyboardPresentationAvailable: Bool {
        !playbackExited && !showExternalChooser && !showShare && !showWatchParty &&
        grabbedFrame == nil && !externalLinkDead && !subtitleLoadFailed
    }

    private var acceptsPlayerKeyboardTransport: Bool { acceptsPlayerCommand() }

    /// When a keyboard or controller command may act. `withPanel` lets a controller's panel buttons act over an
    /// open panel, to move on from it or close it.
    private func acceptsPlayerCommand(withPanel: Bool = false) -> Bool {
        keyboardPresentationAvailable && hasStartedPlaying && !isLocked && !loadFailed &&
        (withPanel || panel == nil) && !touchOptionsVisible && !skipEditActive && !stillWatchingPrompt &&
        !scrubbing && !editingVolume && !switchingEpisode && pendingAdvance == nil &&
        supersededAdvance == nil && !hasUncommittedIssuedMedia &&
        coordinator.player?.activeLoadToken != nil
    }

    /// The receiver plays while Google Cast owns playback: only play, pause and skips are ours to send.
    private var castOwnsPlayback: Bool {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        googleCast.state.owned
        #else
        false
        #endif
    }

    // MARK: - Game controller

    private func startGameController() {
        gameController.onAction = { handleControllerAction($0) }
        gameController.start()
    }

    private func stopGameController() {
        gameController.stop()
        gameController.onAction = nil
    }

    /// One controller action (ControllerActionTable, player context), run as a command the player already has,
    /// with the same checks as the keyboard.
    private func handleControllerAction(_ event: ControllerInputEvent) {
        guard keyboardPresentationAvailable else { return }
        let command = PlayerControllerCommand.command(for: event, on: .apple)
        if stillWatchingPrompt {
            // Only A or Start answers, and keeps watching: a stray trigger never stops playback.
            if command.keepsWatching, !event.isRepeat { continueStillWatching() }
            return
        }
        noteInteraction()   // any controller press is presence
        switch command {
        case .keyboard(let action):
            _ = handlePlayerKeyboardAction(action, event.isRepeat)
        case .skip(let steps):
            guard acceptsPlayerCommand(), !effectivelyLive, duration.isFinite, duration > 0 else { return }
            seekBy(seekStepSeconds * Double(steps))
        case .shoulder(let direction):
            _ = controllerShoulder(direction, isRepeat: event.isRepeat)
        case .panel(let target):
            guard !event.isRepeat else { return }
            _ = controllerPanel(target)
        case .none:
            break
        }
    }

    /// LB and RB: the previous or next chapter like a disc player, else the previous or next episode.
    private func controllerShoulder(_ direction: ControllerShoulder.Direction, isRepeat: Bool) -> Bool {
        guard !isRepeat, acceptsPlayerCommand(), !castOwnsPlayback else { return false }
        let chapters = hasChapters ? (coordinator.player?.editionChapters() ?? []).map(\.start) : []
        let previous = downloadedPlayback == nil && showsPreviousEpisodeControl
        let next = downloadedPlayback == nil && (showsNextEpisodeControl || hasNext)
        switch ControllerShoulder.resolve(direction: direction, position: currentTime, chapters: chapters,
                                          hasPreviousEpisode: previous, hasNextEpisode: next, isLive: effectivelyLive) {
        case .chapter(let seconds):
            issueSeek(to: seconds, reason: "chapter")
            scheduleHide()
            return true
        case .episode:
            return handlePlayerKeyboardAction(direction == .previous ? .previousEpisode : .nextEpisode, false)
        case .none:
            return false
        }
    }

    /// X moves from Subtitles to Audio to closed, Y opens and closes Sources, Select opens and closes playback
    /// info. Never over another panel or the timing tools.
    private func controllerPanel(_ target: PlayerControllerPanel) -> Bool {
        guard acceptsPlayerCommand(withPanel: true), !castOwnsPlayback, subtitleTiming.earTool == nil else { return false }
        switch PlayerControllerPanels.step(for: target, showing: controllerShowing,
                                           hasAudioChoices: !audioTracks.isEmpty, hasOtherSources: hasAlternateSources) {
        case .openSubtitles: openPanel(.subtitles)
        case .openAudio: openPanel(.audio)
        case .openSources: openPanel(.sources)
        case .openInfo: openPanel(.info)
        case .close: close()
        case .none: return false
        }
        return true
    }

    /// The open panel as the controller's panel buttons see it. A settings page inside a panel counts as it.
    private var controllerShowing: PlayerControllerShowing {
        guard let panel else { return .nothing }
        switch panel {
        case .subtitles, .subtitleSettings, .secondarySubtitles, .subtitleLanguage: return .subtitles
        case .audio, .audioSettings: return .audio
        case .sources, .sourceAudio: return .sources
        case .info: return .info
        default: return .other
        }
    }

    private var acceptsSubtitleShortcut: Bool {
        acceptsPlayerKeyboardTransport && subtitleLoadingURL == nil && pendingSubtitleReapply == nil
    }

    private func handlePlayerKeyboardAction(_ action: PlayerKeyboardAction, _ isRepeat: Bool) -> Bool {
        guard keyboardPresentationAvailable else { return false }
        if handleEarBarKey(action, isRepeat) { return true }
        if action == .back {
            // Let the system dismiss native sheets, and leave the still-watching decision to its buttons.
            guard !stillWatchingPrompt else { return false }
            if isRepeat { return true }
            if panel != nil { close() }
            else if touchOptionsVisible { touchOptionsVisible = false }
            else if skipEditActive { toggleSkipDBEditor() }
            else { leavePlayback() }
            return true
        }
        if action == .fullScreen {
            #if os(macOS)
            guard panel == nil, !isLocked, !stillWatchingPrompt else { return false }
            if !isRepeat { toggleMacFullScreen() }
            return true
            #else
            return false
            #endif
        }
        guard acceptsPlayerKeyboardTransport else { return false }
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned, action != .playPause && action != .seekBackward && action != .seekForward {
            return false
        }
        #endif
        if isRepeat && !action.repeats { return true }
        switch action {
        case .playPause:
            viewerToggleFromWatchPartyInput()
            scheduleHide()
        case .seekBackward, .seekForward:
            guard !effectivelyLive, duration.isFinite, duration > 0 else { return false }
            seekBy(action == .seekBackward ? -seekStepSeconds : seekStepSeconds)
        case .volumeUp, .volumeDown:
            let current = playerMuted ? 0 : playerVolume
            setPlayerVolume(current + (action == .volumeUp ? 5 : -5))
            scheduleHide()
        case .mute:
            togglePlayerMute()
        case .subtitles:
            guard togglePreferredSubtitle() else { return false }
        case .audioMenu:
            guard !audioTracks.isEmpty else { return false }
            openPanel(.audio)
        case .subtitleMenu:
            openPanel(.subtitles)
        case .playbackInfo:
            openPanel(.info)
        case .cycleAspect:
            applyVideoSize(PlayerKeyboardAspect.next(after: coordinator.player?.videoSizeMode ?? videoSize))
        case .slower, .faster:
            guard !effectivelyLive, let value = PlayerKeyboardSpeed.next(from: speed, action: action, presets: speeds)
            else { return false }
            setPlaybackSpeed(value)
            scheduleHide()
        case .previousEpisode, .nextEpisode:
            guard downloadedPlayback == nil else { return false }
            if action == .previousEpisode {
                guard showsPreviousEpisodeControl else { return false }
                goToPrevEpisode()
            } else if showsNextEpisodeControl {
                goToNextEpisode()
            } else {
                guard hasNext else { return false }
                if duration > 0 { reportProgress(currentTime) }
                onNext()
            }
        case .skipSegment:
            guard let segment = currentSkip, !autoSkipCountdown.isSuppressed(for: segment),
                  PlayerSkipChromePolicy.showsPrompt(controlsVisible: controlsVisible, sharesChrome: skipSharesChrome),
                  upNextRemaining == nil else { return false }
            skipImmediately(segment)
        case .fullScreen, .back:
            return false
        }
        noteInteraction()
        return true
    }

    private func selectPrimarySubtitleTrack(_ id: Int) {
        invalidateSubtitleAlignmentPresentation()
        if let player = coordinator.player, let local = infusePreviewTracks.file(id, on: player) {
            userPickedSubtitle = true
            pendingSubtitleReapply = nil
            bindSubtitleTiming()
            subtitleTiming.didMount(subtitleKey: local.subtitleKey, kind: .file,
                                    url: local.marker.absoluteString, eligible: false, mount: nil)
            player.setSubtitleTrack(id)
            return
        }
        // Turning a saved caption back on is still a local-file pick. It must
        // neither seed the series language nor rematch as embedded on a handoff.
        if let player = coordinator.player, let file = downloadSubtitleSession?.retainedFile(track: id, on: player) {
            userPickedSubtitle = false
            pendingSubtitleReapply = nil
            bindSubtitleTiming()
            subtitleTiming.didMount(subtitleKey: file.subtitleKey, kind: .file,
                                    url: file.source.identityURL.absoluteString, eligible: false, mount: nil)
            player.setSubtitleTrack(id)
            return
        }
        userPickedSubtitle = true
        pendingSubtitleReapply = nil
        if id < 0 {
            VXProbe.log("subs", "selected track off")
        } else {
            VXProbe.log("subs", "selected embedded track \(id)")
        }
        rememberSeriesSubtitle(off: id < 0, track: subtitleTracks.first(where: { $0.id == id }), kind: .embedded)
        // The delay is reset to the new track's saved or original timing before the track is selected, so its
        // first cue never shows with the delay of the subtitle before it.
        noteEmbeddedSubtitleTiming(id)
        coordinator.player?.setSubtitleTrack(id)
    }

    private func selectPrimaryPooledSubtitle(_ sub: SubtitlePoolClient.PooledSubtitle) {
        invalidateSubtitleAlignmentPresentation()
        userPickedSubtitle = true
        pendingSubtitleReapply = nil
        seriesSubtitleHold.clear()
        SeriesSubtitleMemory.recordOn(seriesKey: seriesSubtitleMemoryKey ?? "", language: sub.lang, kind: .community, forced: false)
        selectPooledSubtitle(sub)
    }

    /// The series key for the per-profile subtitle memory, nil once this playback no longer owns the active
    /// profile: the store is read through the ACTIVE profile, so a player that outlived a profile or account
    /// switch would otherwise record its pick for, or follow the choice of, another profile.
    private var seriesSubtitleMemoryKey: String? {
        guard !playbackExited, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }
        return seriesStickyKey
    }

    /// The viewer's explicit primary subtitle pick for this show, so the next episode follows it. Series only,
    /// like the source memory; automatic selections never reach this.
    private func rememberSeriesSubtitle(off: Bool, track: MPVTrack?, kind: SeriesSubtitleChoice.Kind) {
        guard let series = seriesSubtitleMemoryKey else { return }
        seriesSubtitleHold.clear()
        if off {
            SeriesSubtitleMemory.recordOff(seriesKey: series)
        } else if let track, let player = coordinator.player,
                  let file = mountedForcedFiles.forcedFile(track: track.id, series: series, player: player) {
            SeriesSubtitleMemory.recordOn(seriesKey: series, language: file.language, kind: .addon, forced: true,
                                          forcedInstallation: file.installation)
        } else {
            SeriesSubtitleMemory.recordOn(seriesKey: series, language: track?.lang, kind: kind,
                                          forced: track.map { $0.forced || $0.title.lowercased().contains("forced") } ?? false)
        }
    }

    /// Per-series subtitle memory for this show; movies keep the global policy.
    private func subtitleLoadDecision(_ preferences: TrackPreferences) -> SubtitleLoadDecision {
        SeriesSubtitleContinuity.decide(
            audio: audioTracks, subtitles: subtitleTracks, preferences: preferences,
            memory: seriesSubtitleHold.memory(series: seriesSubtitleMemoryKey, load: coordinator.player?.activeLoadToken,
                current: seriesSubtitleMemoryKey.flatMap { SeriesSubtitleMemory.choice(for: $0) }),
            preferAddonSubtitles: TrackPreferences.prefersAddonSubtitles)
    }

    private func togglePreferredSubtitle() -> Bool {
        guard acceptsSubtitleShortcut, let player = coordinator.player,
              player.activeLoadToken != nil else { return false }
        let preferences = TrackPreferences.current
        let tracks = player.tracks(ofType: "sub")
        let activeLanguage = player.alignedExternalSubtitle?.lang ?? selectedAetherExternalSubtitle?.lang
            ?? TrackSelector.primarySubtitleLanguage(
                in: tracks, primaryID: player.supportsSecondarySubtitles ? player.primarySubtitleID : nil)

        // Promoting the current secondary would clear it on both dual-track engines.
        let secondaryID = player.secondarySubtitleID
        let primaryCandidates = tracks.filter { $0.id != secondaryID }
        let heldHiddenID = player.hiddenPrimarySubtitleID
        let availableAddon = addonSubs.filter { !addedSubURLs.contains($0.url) || isAetherEngineActive }
        let availablePooled = MoatConsent.contributeAndConsume && VortXSyncManager.shared.isSignedIn
            ? pooledSubs.filter { $0.contentKey == communityContentKey &&
                (!addedPooledIDs.contains($0.id) || isAetherEngineActive) }
            : []
        for language in preferences.subtitleLanguages {
            // Earlier preference tiers get the first chance to replace a lower-ranked active language.
            if let activeLanguage, TrackSelector.matches(activeLanguage, language) {
                selectPrimarySubtitleTrack(-1)
                return true
            }
            // The held hidden track turns on with a visibility switch; any other track would write `sid`.
            let loaded = SeriesSubtitleContinuity.toggleOnTrack(
                primaryCandidates, language: language, rejectTerms: preferences.rejectTerms,
                heldHiddenID: heldHiddenID)
            let addon = TrackSelector.preferredSubtitle(in: availableAddon, languages: [language], language: \.lang)
            if let addon, TrackPreferences.prefersAddonSubtitles || loaded == nil {
                selectAddonSubtitle(addon)
                return true
            }
            if let loaded {
                selectPrimarySubtitleTrack(loaded.id)
                return true
            }
            if let sibling = NetworkShareCaptionSelection.preferred(availableShareCaptions,
                    preferences: preferences, language: language) {
                selectShareCaption(sibling)
                return true
            }
            if let pooled = TrackSelector.preferredSubtitle(in: availablePooled, languages: [language], language: \.lang) {
                selectPrimaryPooledSubtitle(pooled)
                return true
            }
        }
        return false
    }

    /// Auto-load an ADD-ON subtitle in the user's preferred language when the container itself has none.
    /// Mirror of TVPlayerView.autoSelectAddonSubtitleIfNeeded (this same UI runs on iOS and macOS): the
    /// embedded auto-select honors the preference chain for EMBEDDED tracks only, so a file with no track in
    /// the chain left subs off even when an installed subtitle add-on had the language. Fires at most once per
    /// load (latched), never overrides an already-selected track or a manual pick, respects the off /
    /// forced-only policies via TrackSelector.wantsExternalSubtitle, and fails SOFT: an auto-load failure just
    /// leaves subtitles off (no subtitleLoadFailed alert; the user did not ask for this download).
    private func autoSelectAddonSubtitleIfNeeded() {
        guard appliedAutoTracks, !autoAddonSubTried, !userPickedSubtitle, !awaitingDownloadSubtitle, !hasDownloadSubtitle,
              !(addonSubs.isEmpty && pooledSubs.isEmpty), subtitleLoadingURL == nil else { return }
        // Whether to pull an add-on sub is decided ENTIRELY by wantsExternalSubtitle (does any EMBEDDED track
        // match the preferred language chain). A stale or off-chain embedded selection must NOT short-circuit
        // this: a default English track being auto-selected while the viewer wants Turkish was latching the
        // add-on fetch off, missing the exact case the feature exists for. wantsExternalSubtitle already keeps
        // a real chain match (returns false) and respects the off / forced-only policies.
        let prefs = TrackPreferences.current
        // The series memory overrides the policy here too: a remembered Off never fetches, and a remembered
        // language this file lacks is fetched in exactly that language even where the policy would veto it.
        let decision = subtitleLoadDecision(prefs)
        let external = SeriesSubtitleContinuity.externalLanguages(
            decision.external,
            policyWants: {
                TrackSelector.wantsExternalSubtitle(audio: audioTracks, subtitles: subtitleTracks, preferences: prefs,
                                                    preferAddonSubtitles: TrackPreferences.prefersAddonSubtitles)
            },
            policyLanguages: prefs.subtitleLanguages)
        let installedOnly = external == nil
        let episodeAudio = incomingEpisodeChoice?.audioLanguage
        let languages: [String]
        let pick: PlayerAutomaticCaptionChoice.Request?
        let series = seriesSubtitleMemoryKey
        if let installation = decision.forcedInstallation {
            guard PlayerAutomaticCaptionChoice.enabled, !addonSubs.isEmpty, let series else { return }
            languages = []
            pick = .forced(installation: installation, series: series)
        } else {
            guard let requested = external ?? SeriesSubtitleContinuity.installedDialogueLanguages(
                decision.external, audio: audioTracks, subtitles: subtitleTracks, preferences: prefs,
                episodeAudioLanguage: episodeAudio) else {
                autoAddonSubTried = true
                return
            }
            languages = requested
            pick = TrackSelector.preferredSubtitle(in: addonSubs, languages: languages, language: \.lang)
                .map { .dialogue($0) }
        }
        if let pick {
            if PlayerAutomaticCaptionChoice.enabled, !isTrailer, !effectivelyLive, downloadedPlayback == nil,
               let owner = addonSubsOwner,
               let player = coordinator.player, let revision = player.subtitleAlignmentRevision {
                let request = UUID(), epoch = subtitlePresentationEpoch, inventory = addonSubs
                let audio = audioTracks, subtitles = subtitleTracks
                automaticCaptionRequest = request
                let apply: @MainActor (AddonSubtitle) -> Void = { chosen in
                    guard automaticCaptionRequest == request, !isTrailer, !effectivelyLive, downloadedPlayback == nil,
                          !installedOnly || (PlayerAutomaticCaptionChoice.enabled && pendingSubtitleReapply == nil &&
                              incomingEpisodeChoice?.audioLanguage == episodeAudio &&
                              PlayerAutomaticCaptionChoice.currentViewer(owner.target, core: core)),
                          !playbackExited, viewerSubtitleFileRead == nil, appliedAutoTracks,
                          owner.target == playbackMutationTarget, addonSubsOwner == owner,
                          addonSubsLoadLifetime?.isCurrent != false, !userPickedSubtitle, !autoAddonSubTried,
                          ObjectIdentifier(player) == owner.player, player === coordinator.player,
                          player.activeLoadToken == owner.load, player.subtitleAlignmentRevision == revision,
                          subtitlePresentationEpoch == epoch, series == seriesSubtitleMemoryKey, addonSubs == inventory,
                          audioTracks == audio, subtitleTracks == subtitles, subtitleLoadDecision(prefs) == decision,
                          CredentialScopeRegistry.shared.isCurrent(owner.credential),
                          LegacyWatchOwnership.applicationEpochIsCurrent(owner.applicationEpoch) else { return }
                    selectAddonSubtitle(chosen, automatic: true)
                }
                if PlayerAutomaticCaptionChoice.begin(offers: inventory, request: pick,
                    languages: languages, preferences: prefs, target: owner.target, core: core, completion: apply) { return }
                if installedOnly, let sub = pick.fallback { apply(sub) }
            }
            guard !installedOnly, let sub = pick.fallback else { return }
            selectAddonSubtitle(sub, automatic: true)
            return
        }
        guard !installedOnly else { return }
        // Tier 2 - community-pooled subtitles, when no add-on had the chain language. Same tolerant match.
        let pooledPick = TrackSelector.preferredSubtitle(in: pooledSubs, languages: languages, language: \.lang)
        if let sub = pooledPick {
            autoAddonSubTried = true
            VXProbe.log("subs", "subs selected \(langName(sub.lang)) (community auto)")
            selectPooledSubtitle(sub, auto: true)   // shared path: moat-gated bytes -> owned automatic selection -> addedPooledIDs; no alert on auto failure
            return
        }
        // No chain match. Latch only once BOTH async lists have arrived (each completion re-calls this), so a
        // pooled list landing after an empty add-on list still gets its turn.
        if !addonSubs.isEmpty && !pooledSubs.isEmpty { autoAddonSubTried = true }
    }

    // MARK: - Community subtitles (pool + sync + embedded upload)

    /// Build the community content key for a supplied metadata identity. The caller can use a staged episode
    /// identity before it is published, while the live property below keeps the existing runtime live gate.
    private func communityContentKey(for targetMeta: PlaybackMeta?) -> String? {
        guard let m = targetMeta, !LiveTypes.contains(m.type) else { return nil }
        // A tmdb-backed play carries a `tmdb:` library id; feeding it straight into contentKey mints a bogus
        // `tt<tmdb-number>` via the bare-digit fallback. Route those through the persistent tmdb->tt resolver
        // cache instead: nil until it resolves (the whole community path no-ops rather than running under a wrong
        // identity), then the correct tt key. fetchAddonSubtitles' post-resolve fetchPooledSubtitles() re-keys it.
        if m.libraryId.lowercased().hasPrefix("tmdb:") {
            guard let tt = CommunityTrickplay.cachedIMDbID(for: m.libraryId) else { return nil }
            return SubtitleReleaseFingerprint.contentKey(imdbId: tt, season: m.season, episode: m.episode)
        }
        return SubtitleReleaseFingerprint.contentKey(imdbId: m.libraryId, season: m.season, episode: m.episode)
    }

    /// The pool content key for the published current media. Live streams and runtime non-seekable playback
    /// keep the community path disabled even when their metadata resembles a normal title.
    private var communityContentKey: String? {
        guard !effectivelyLive else { return nil }
        return communityContentKey(for: curMeta)
    }

    /// Stable local timing scope. It requires the actual stream's release description and never falls back to
    /// a URL, title, duration, or display label when that authority is absent.
    private func subtitleTimingScope(for targetMeta: PlaybackMeta?, stream: CoreStream?) -> SubtitleTimingScope? {
        guard let contentKey = communityContentKey(for: targetMeta),
              let stream else { return nil }
        let releaseDescription = StreamRanking.signature(stream)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !releaseDescription.isEmpty,
              releaseDescription.caseInsensitiveCompare("unknown") != .orderedSame else {
            return nil
        }
        let releaseFingerprint = SubtitleReleaseFingerprint.releaseFingerprint(releaseName: releaseDescription)
        return SubtitleTimingScope(contentKey: contentKey, releaseFingerprint: releaseFingerprint)
    }

    /// Establish a local scope when metadata or the actual source becomes authoritative. A late identity fill
    /// may establish a previously nil scope, but it never clears timing or advances the timing generation.
    private func establishSubtitleTimingScopeIfAvailable() {
        guard pendingAdvance == nil else { return }
        guard subtitleTimingScope == nil else { return }
        subtitleTimingScope = subtitleTimingScope(
            for: curMeta,
            stream: curSourceStream ?? currentStream
        )
        subtitleTiming.updateScope(subtitleTimingScope, profile: subtitleTimingProfile)
    }

    /// The active profile the saved subtitle timings belong to.
    private var subtitleTimingProfile: String? { ProfileStore.shared.activeID?.uuidString }

    /// Admit a true source or episode replacement at the accepted-load boundary: a new timing load (rule 6).
    /// Preservation paths do not call this helper, so their timing load and generation remain intact; their
    /// subtitle reaches the coordinator again when it is mounted on the new player.
    private func acceptSubtitleTimingReplacement(
        scope: SubtitleTimingScope?,
        clearNewEngineDelay: Bool = true
    ) {
        offsetCaptureTask?.cancel()
        offsetCaptureTask = nil
        subtitleTimingGeneration &+= 1
        subtitleTimingScope = scope
        bindSubtitleTiming()
        subtitleTiming.didLoad(scope: scope, profile: subtitleTimingProfile, resetsDelay: clearNewEngineDelay)
    }

    /// A replacement staged behind a pending episode advance: the playing subtitle's timing ends and the delay
    /// returns to zero now; the staged scope arrives with the commit.
    private func startPendingSubtitleTimingLoad() {
        bindSubtitleTiming()
        subtitleTiming.didLoad(scope: nil, profile: subtitleTimingProfile, resetsDelay: true)
    }

    /// Points the timing coordinator at the current player: its mounted and verdict events, and the effect
    /// handler below. Cheap when the player is unchanged, so every timing entry point calls it first.
    private func bindSubtitleTiming() {
        guard let player = coordinator.player else { return }
        let timing = subtitleTiming
        let sink: PlayerSubtitleTimingSink = { event in timing.didReceive(event) }
        player.subtitleTimingSink = sink
        subtitleTiming.bind(subtitleTimingPort(for: player), player: player)
    }

    /// The timing coordinator's effect handler, and the only place this surface writes the subtitle delay.
    /// libmpv confirms its zero write and runs the automatic attempt; an external file always has a delay, an
    /// embedded track has one where the player says so (AVPlayer has none); a player without a confirmed reset
    /// reports its plain zero write as done.
    private func subtitleTimingPort(for player: any PlayerEngine) -> SubtitleTimingPlayerPort {
        let canCheck = player is MPVMetalViewController
        let delayAvailable: @MainActor (SubtitleMountKind) -> Bool = { kind in
            kind.isExternal || player.subtitleDelayAvailable
        }
        let cancelAttempt: @MainActor () -> Void = {
            guard let request = subtitleTimingAttemptRequest else { return }
            subtitleTimingAttemptRequest = nil
            player.cancelAutomaticSubtitleAlignment(ifRequestGeneration: request)
        }
        let resetDelay: @MainActor (@escaping SubtitleTimingDone) -> Void = { done in
            if canCheck {
                player.resetSubtitleDelay(completion: done)
            } else {
                player.setSubDelay(0)
                done(true)
            }
        }
        let applyDelay: @MainActor (Double) -> Void = { seconds in
            player.setSubDelay(seconds)
        }
        let reselect: @MainActor (SubtitleMountID) -> Bool = { id in
            if player.reselectMountedSubtitle(id) { return true }
            guard id.base == .original else { return false }
            // The original file stays the selected track under a drawn correction; a zero write retires it.
            player.setSubDelay(0)
            return true
        }
        let adoptOriginal: @MainActor (String, SubtitleMountID) -> Void = { url, id in
            player.adoptMountedSubtitle(url: url, as: id)
        }
        let postCommunity: @MainActor (Double) -> Void = { seconds in
            captureSubOffset(seconds)
        }
        let retainedReference: @MainActor () -> PlayerSubtitleReferenceSnapshot? = {
            player.retainedSubtitleReference
        }
        return SubtitleTimingPlayerPort(canCheck: canCheck, postsCommunity: true, delayAvailable: delayAvailable,
                                        cancelAttempt: cancelAttempt, resetDelay: resetDelay, applyDelay: applyDelay,
                                        reselect: reselect, adoptOriginal: adoptOriginal, postCommunity: postCommunity,
                                        retainedReference: retainedReference)
    }

    /// Mounts the current pick's prepared timing files (its engine corrected file, a frame rate fix) for the
    /// timing coordinator. libmpv only: elsewhere nil, so the frame rate fix is not offered and a saved one is
    /// not restored. Every mount keeps the pick's own fences: the same player, load and presentation.
    private func subtitleTimingPreparedMount(player: any PlayerEngine, title: String, lang: String,
                                             permits: @escaping @MainActor () -> Bool) -> SubtitleTimingPreparedMountAction? {
        guard player is MPVMetalViewController else { return nil }
        let prepare: SubtitleTimingPreparedMountAction = { file, id, done in
            guard player === coordinator.player, permits() else {
                done(nil)
                return
            }
            _ = player.mountPreparedLocalSubtitle(file, mount: id, title: title, lang: lang, sourcePermit: nil, completion: done)
        }
        return prepare
    }

    /// Puts a prepared external subtitle on screen for the timing coordinator. With an attempt number the
    /// player mounts the original file, reports it mounted, then runs the automatic attempt. Without one,
    /// libmpv mounts the original file and never aligns; the other players have one local mount and take it.
    /// Without an attempt nothing may retime the file: AVPlayer aligns on its own whenever it holds an owner
    /// and reports no verdict, so it is handed none. Aether never aligns and keeps its owner for its renderer.
    private func mountTimedLocalSubtitle(
        _ source: PlayerLocalSubtitleSource,
        subtitleKey: String,
        title: String,
        lang: String,
        owner: PlayerSubtitleAlignmentOwner?,
        load: PlayerLoadToken,
        player: any PlayerEngine,
        attempt: Int?,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        let alignmentOwner: PlayerSubtitleAlignmentOwner? = attempt == nil && player is AVPlayerEngineController
            ? nil : owner
        if attempt != nil || !(player is MPVMetalViewController) {
            // The coordinator's own delay reset (and Back to automatic's reselect) run between the pick and this
            // mount and move the alignment revision. The pick's fences are its player, load and presentation,
            // which the caller checked, so each run is admitted at the revision the player has now.
            guard let revision = player.subtitleAlignmentRevision else {
                completion(.superseded)
                return nil
            }
            let request = player.selectLocalExternalSubtitleAutomatically(source,
                title: title, lang: lang, owner: alignmentOwner,
                expectedLoad: load, expectedRevision: revision, completion: completion)
            subtitleTimingAttemptRequest = attempt == nil ? nil : request
            return request
        }
        guard source.permitsUse(), let prepared = source.preparedNativeSubtitle(),
              let file = subtitleTiming.makeLocalFile(prepared.data, format: prepared.format) else {
            completion(.failed)
            return nil
        }
        let finish = SubtitleTimingCompletion(completion)
        let mounted: @MainActor @Sendable (Int?) -> Void = { track in
            finish.run(track == nil ? .failed : .selectedWithoutAlignment)
        }
        return player.mountPreparedLocalSubtitle(file, mount: SubtitleMountID(subtitleKey: subtitleKey, base: .original),
            title: title, lang: lang, sourcePermit: source.permitsUse, completion: mounted)
    }

    /// The loading row ends once the file is on screen, before its automatic attempt has finished.
    private func releaseSubtitleLoading(_ marker: String) {
        guard subtitleLoadingURL == marker else { return }
        subtitleLoadingURL = nil
        refreshAddonSubtitleRows()
    }

    /// An embedded pick, an automatic embedded choice or Off reaches the timing coordinator (rules 1 and 6).
    private func noteEmbeddedSubtitleTiming(_ id: Int) {
        bindSubtitleTiming()
        guard id >= 0, let track = subtitleTracks.first(where: { $0.id == id }) else {
            subtitleTiming.subtitleEnded()
            return
        }
        let subtitleKey = SubtitleTimingCoordinator.embeddedKey(language: track.lang, title: track.title)
        subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .embedded, url: nil, mount: nil)
    }

    private func seriesSubtitleRows() -> [Row] {
        let target = playbackMutationTarget
        guard let series = seriesSubtitleMemoryKey, let load = coordinator.player?.activeLoadToken,
              let offer = core.seriesSubtitleOffer(series: series, target: target) else { return [] }
        var result = [Row(label: "This series across devices", isHeader: true)]
        for action in offer.choice.actions {
            let item = offer.choice.row(action)
            result.append(Row(label: item.label, detail: item.detail) {
                Task { @MainActor in
                    let note = await core.performSeriesSubtitleAction(action, offer: offer, holdForCurrentLoad: { original in
                        seriesSubtitleHold.freeze(original, series: series, load: load)
                    }) {
                        playbackMutationTarget == target && coordinator.player?.activeLoadToken == load
                            && seriesSubtitleMemoryKey == series
                    }
                    guard let note, playbackMutationTarget == target, coordinator.player?.activeLoadToken == load,
                          seriesSubtitleMemoryKey == series else { return }
                    showEngineNotice(note)
                    if panel == .subtitleSettings { panelRows = rows(for: .subtitleSettings) }
                }
            })
        }
        return result
    }

    /// The subtitle Timing page: the machine's status lines, drawn as status rows, and its rows (design 5.10).
    private func subtitleTimingRows() -> [Row] {
        bindSubtitleTiming()
        var rs: [Row] = [Row(label: SubtitleTimingContract.H_TIMING.text, isHeader: true)]
        let page = subtitleTiming.page()
        for line in page.lines { rs.append(Row(label: line.text, isStatus: true)) }
        for row in page.rows {
            rs.append(Row(label: row.copy.text, detail: subtitleTiming.detail(for: row)) {
                switch row {
                case .line:
                    subtitleTiming.openLineTool(paused: isPaused, positionMs: subtitleTimingPositionMs)
                case .tap:
                    close()   // the ear bar sits over the picture, never inside the sheet (design S3)
                    subtitleTiming.openEarTool(form: .touch)
                default:
                    if let step = row.stepSeconds { adjustSubDelay(step) } else { subtitleTiming.perform(row) }
                }
            })
            // The frame rate list opens under its row: Off, then the six ratios (design 5.10, R_RATIO).
            guard row == .ratio else { continue }
            for choice in subtitleTiming.ratioChoices() {
                rs.append(Row(label: choice.label, selected: choice.selected) { subtitleTiming.chooseRatio(choice.ratio) })
            }
        }
        return rs
    }

    /// The live position for the hand tools: the engine's own, else the last reported time.
    private var subtitleTimingPositionMs: Int64 {
        let live = coordinator.player?.editionPositionSeconds ?? 0
        return SubtitleTimingCoordinator.positionMs(seconds: live > 0 ? live : currentTime)
    }

    /// The line picker's Pause control. A pause made here is the tool's own, so a pick after it resumes
    /// playback; it never pauses by itself.
    private func toggleForLineTool() {
        let paused = engineSurfaceTransfer != nil ? playbackDeadlineClock.isPaused : isPaused
        if !paused { subtitleTiming.playbackPaused(atMs: subtitleTimingPositionMs, byTool: true) }
        viewerToggleFromWatchPartyInput()
    }

    private func finishTimingComparison(_ id: UUID, _ apply: Bool) {
        let allowed = apply && acceptsPlayerCommand(withPanel: true) && !castOwnsPlayback &&
            playbackMutationTarget.stillOwnsCurrentContext(core: core) &&
            (engineSurfaceTransfer != nil ? playbackDeadlineClock.isPaused : isPaused)
        if subtitleTiming.finishComparison(id, apply: allowed) { viewerToggleFromWatchPartyInput() }
    }

    /// A keyboard with the ear bar open: Escape closes only the bar, Left and Right choose the answer once
    /// both marks are made. Enter is the bar's own default action.
    private func handleEarBarKey(_ action: PlayerKeyboardAction, _ isRepeat: Bool) -> Bool {
        guard let ear = subtitleTiming.earTool else { return false }
        switch action {
        case .back:
            if !isRepeat { subtitleTiming.closeTool(.ear) }
            return true
        case .seekBackward, .seekForward:
            guard ear.awaitsAnswer else { return false }
            if !isRepeat { subtitleTiming.moveEarAnswer(action == .seekBackward ? -1 : 1) }
            return true
        default:
            return false
        }
    }

    /// Clear only the request whose presentation UUID still owns the shared loading row.
    private func clearAddonSubtitlePreparation(presentationID: UUID, url: String) -> Bool {
        guard subtitleAlignmentPresentation?.id == presentationID else { return false }
        // Do not cancel the source permit after a successful mount; the engine owns its revision lifetime.
        addonSubtitlePreparationTask = nil
        subtitleAlignmentPresentation = nil
        if subtitleLoadingURL == url { subtitleLoadingURL = nil }
        return true
    }

    private func refreshAddonSubtitleRows() {
        if panelShowsSubtitleList { panelRows = rows(for: panel ?? .subtitles) }
    }

    private var availableShareCaptions: [NetworkShareSubtitle] {
        guard curMeta == nil, let shareCaptions,
              shareCaptions.permits(curURL ?? url, target: playbackMutationTarget) else { return [] }
        return shareCaptions.choices
    }

    private func selectShareCaption(_ choice: NetworkShareSubtitle) {
        guard let shareCaptions, availableShareCaptions.contains(choice), let player = coordinator.player else { return }
        bindSubtitleTiming()
        invalidateSubtitleAlignmentPresentation()
        guard let pick = NetworkShareCaptionSelection(captions: shareCaptions, player: player,
                                                       target: playbackMutationTarget) else {
            subtitleTiming.viewerFileNotice(SubtitleTimingContract.N_FILE_UNREADABLE)
            return
        }
        userPickedSubtitle = true
        subtitlePoolRequests.invalidate()
        let request = pick.presentation
        subtitlePresentationEpoch = request.id
        subtitleAlignmentPresentation = request
        subtitleLoadingURL = request.url
        addonSubtitlePreparationTask = pick.start(choice, timing: subtitleTiming, presented: {
            player === coordinator.player && subtitlePresentationEpoch == request.id &&
                curMeta == nil && shareCaptions.permits(curURL ?? url, target: playbackMutationTarget)
        }, mount: { source, key, title, done in
            mountTimedLocalSubtitle(source, subtitleKey: key, title: title, lang: choice.language ?? "", owner: pick.owner,
                                    load: pick.load, player: player, attempt: nil, completion: done)
        }, registered: { generation in
            if subtitleAlignmentPresentation?.id == request.id { subtitleAlignmentPresentation?.requestGeneration = generation }
        }, finished: {
            if clearAddonSubtitlePreparation(presentationID: request.id, url: request.url) { refreshAddonSubtitleRows() }
        })
    }

    private func startAddonSubtitlePreparation(
        _ subtitle: AddonSubtitle,
        presentation: SubtitleAlignmentPresentationRequest,
        player: any PlayerEngine,
        load: PlayerLoadToken,
        loadLifetime: SubtitlePoolClient.ContributionLoad,
        revision: UInt64,
        target: PlaybackMutationTarget,
        owner: PlayerSubtitleAlignmentOwner?,
        videoID: String?,
        credential: CredentialScopeRegistry.Capture,
        applicationEpoch: UUID,
        failure: (@MainActor () -> Void)?,
        onPrepared: @escaping @MainActor (PlayerLocalSubtitleSource,
            SubtitleEmbeddedExtractor.TimingWindowCancellation) -> Void
    ) {
        let cancellation = presentation.preparationCancellation
        let permit = AddonSubtitleFileClient.FreshnessPermit(for: subtitle) {
            !cancellation.isCancelled && loadLifetime.isCurrent
                && CredentialScopeRegistry.shared.isCurrent(credential)
                && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
        }
        let task = Task { @MainActor in
            do {
                guard ownsStreamSubtitle(subtitle) else { throw CancellationError() }
                let file = try await AddonSubtitleFileClient.fetch(subtitle, permit: permit)
                let current = !cancellation.isCancelled && ownsStreamSubtitle(subtitle)
                    && subtitleAlignmentPresentation?.id == presentation.id
                    && subtitlePresentationEpoch == presentation.id
                    && subtitleLoadingURL == subtitle.url
                    && player === coordinator.player
                    && player.activeLoadToken == load
                    && loadLifetime.isCurrent
                    && player.subtitleAlignmentRevision == revision
                    && target.stillOwnsCurrentContext(core: core)
                    && curMeta?.videoId == videoID
                    && CredentialScopeRegistry.shared.isCurrent(credential)
                    && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
                    && (owner.map { $0.applicationEpoch == applicationEpoch && $0.account == credential } ?? true)
                guard current else {
                    presentation.preparationCancellation.cancel()
                    if clearAddonSubtitlePreparation(presentationID: presentation.id, url: subtitle.url) {
                        refreshAddonSubtitleRows()
                    }
                    return
                }
                guard let source = PlayerLocalSubtitleSource.installedAddon(file) else {
                    presentation.preparationCancellation.cancel()
                    guard clearAddonSubtitlePreparation(presentationID: presentation.id, url: subtitle.url) else { return }
                    failure?()
                    refreshAddonSubtitleRows()
                    return
                }
                addonSubtitlePreparationTask = nil
                onPrepared(source, cancellation)
            } catch {
                guard subtitleAlignmentPresentation?.id == presentation.id else { return }
                let current = !cancellation.isCancelled && ownsStreamSubtitle(subtitle)
                    && subtitlePresentationEpoch == presentation.id
                    && subtitleLoadingURL == subtitle.url
                    && player === coordinator.player
                    && player.activeLoadToken == load
                    && loadLifetime.isCurrent
                    && player.subtitleAlignmentRevision == revision
                    && target.stillOwnsCurrentContext(core: core)
                    && curMeta?.videoId == videoID
                    && CredentialScopeRegistry.shared.isCurrent(credential)
                    && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
                    && (owner.map { $0.applicationEpoch == applicationEpoch && $0.account == credential } ?? true)
                if !current { presentation.preparationCancellation.cancel() }
                guard clearAddonSubtitlePreparation(presentationID: presentation.id, url: subtitle.url) else { return }
                if current { failure?() }
                refreshAddonSubtitleRows()
            }
        }
        addonSubtitlePreparationTask = task
    }

    /// Retire only the pending presentation and original engine request. Same-URL successor work is never cleared.
    private func invalidateSubtitleAlignmentPresentation() {
        addonSubtitlePreparationTask?.cancel()
        addonSubtitlePreparationTask = nil
        guard let original = subtitleAlignmentPresentation else { return }
        original.preparationCancellation.cancel()
        subtitleAlignmentPresentation = nil
        subtitlePresentationEpoch = UUID()
        if subtitleLoadingURL == original.url { subtitleLoadingURL = nil }
        if let request = original.requestGeneration {
            original.player?.cancelAutomaticSubtitleAlignment(ifRequestGeneration: request)
        }
    }

    private func invalidateSubtitlePresentationForReplacement() {
        embeddedContributionLoad?.retire(); embeddedContributionLoad = nil
        embeddedContributionTask?.cancel(); embeddedContributionTask = nil
        invalidateSubtitleAlignmentPresentation()
        subtitlePresentationEpoch = UUID()
        subtitlePoolRequests.invalidate()
        subtitleLoadingURL = nil
    }

    /// Normal manual and preferred-language picks share the same original selection transaction.
    /// Capture owner/load/presentation before alignment or ordinary mounting can change the primary.
    private func selectAddonSubtitle(_ sub: AddonSubtitle, automatic: Bool = false) {
        if sub.streamSession != nil {
            guard !automatic, ownsStreamSubtitle(sub), subtitleMenuFiles.contains(sub) else { return }
        }
        if automatic {
            guard !autoAddonSubTried, !userPickedSubtitle, !awaitingDownloadSubtitle, !hasDownloadSubtitle, subtitleLoadingURL == nil else { return }
        } else {
            invalidateSubtitleAlignmentPresentation()
        }
        guard subtitleLoadingURL == nil, let player = coordinator.player,
              let load = player.activeLoadToken else { return }
        bindSubtitleTiming()
        let subtitleKey = SubtitleTimingCoordinator.addonKey(url: sub.url)
        let restoringForced = automatic && AutomaticCaptionChoice.isForced(sub.releaseName, explicit: sub.forced)
        let target = playbackMutationTarget
        guard target.stillOwnsCurrentContext(core: core) else {
            if !automatic {
                subtitleAlignmentNotice = PlayerExternalSubtitleSelectionResult.failed.failureMessage
                subtitleLoadFailed = true
            }
            return
        }
        guard let loadLifetime = player.captureSubtitleContributionLoad(for: load),
              let revision = player.subtitleAlignmentRevision,
              let applicationEpoch = LegacyWatchOwnership.captureApplicationEpoch() else {
            if !automatic {
                subtitleAlignmentNotice = PlayerExternalSubtitleSelectionResult.failed.failureMessage
                subtitleLoadFailed = true
            }
            return
        }
        let credential = CredentialScopeRegistry.shared.capture()
        let owner = PlayerSubtitleAlignmentOwner.capture(core: core, target: target)
        guard !(player is MPVMetalViewController) || owner != nil,
              owner.map({ $0.applicationEpoch == applicationEpoch && $0.account == credential }) ?? true else {
            if !automatic {
                subtitleAlignmentNotice = PlayerExternalSubtitleSelectionResult.failed.failureMessage
                subtitleLoadFailed = true
            }
            return
        }
        if automatic {
            autoAddonSubTried = true
        } else {
            userPickedSubtitle = true
            pendingSubtitleReapply = nil
            seriesSubtitleHold.clear()
            if sub.streamSession == nil {
                let series = seriesSubtitleMemoryKey
                SeriesSubtitleMemory.recordOn(seriesKey: series ?? "", language: sub.lang, kind: .addon,
                    forced: AutomaticCaptionChoice.isForced(sub.releaseName, explicit: sub.forced),
                    forcedInstallation: PlayerAutomaticCaptionChoice.forcedInstallation(sub, series: series))
            }
        }
        let video = curMeta?.videoId
        let presentation = SubtitleAlignmentPresentationRequest(player: player, url: sub.url,
            selectsRequestedFile: true)
        subtitlePresentationEpoch = presentation.id
        subtitleAlignmentPresentation = presentation
        if restoringForced || sub.streamSession != nil { subtitlePoolRequests.invalidateSelection() }
        else { subtitlePoolRequests.invalidate() }
        subtitleLoadingURL = sub.url
        refreshAddonSubtitleRows()
        // Assigned, not a ternary: Xcode 26 infers `automatic ? nil : { ... }` as a non-isolated closure and
        // rejects its conversion to the main-actor parameter.
        var failure: (@MainActor () -> Void)?
        if !automatic {
            failure = {
                self.subtitleAlignmentNotice = PlayerExternalSubtitleSelectionResult.failed.failureMessage
                self.subtitleLoadFailed = true
            }
        }
        startAddonSubtitlePreparation(sub, presentation: presentation, player: player, load: load,
            loadLifetime: loadLifetime, revision: revision, target: target, owner: owner,
            videoID: video, credential: credential, applicationEpoch: applicationEpoch,
            failure: failure) { source, cancellation in
                let marker = sub.url
                // The first run belongs to this pick's preparation; a later run (back to automatic) needs only
                // this pick to still own the player, the load and the subtitle presentation.
                let mount: SubtitleTimingMountAction = { attempt, done in
                    guard player === self.coordinator.player, self.ownsStreamSubtitle(sub),
                          self.permitsSubtitlePublication(loadToken: load, videoID: video,
                            presentationID: presentation.id) else {
                        done(false)
                        return
                    }
                    let request = self.mountTimedLocalSubtitle(source, subtitleKey: subtitleKey,
                        title: sub.displayTitle, lang: sub.lang, owner: owner, load: load,
                        player: player, attempt: attempt) { result in
                        let firstRun = self.subtitleAlignmentPresentation?.id == presentation.id
                        let mayPublish = !cancellation.isCancelled && self.ownsStreamSubtitle(sub)
                            && player === self.coordinator.player
                            && self.permitsSubtitlePublication(loadToken: load, videoID: video,
                                presentationID: presentation.id)
                            && loadLifetime.isCurrent
                            && target.stillOwnsCurrentContext(core: self.core)
                            && CredentialScopeRegistry.shared.isCurrent(credential)
                            && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
                            && (owner.map { LegacyWatchOwnership.applicationEpochIsCurrent($0.applicationEpoch) && $0.account == credential } ?? true)
                        if firstRun {
                            _ = self.clearAddonSubtitlePreparation(presentationID: presentation.id, url: sub.url)
                        }
                        guard mayPublish else { done(false); self.refreshAddonSubtitleRows(); return }
                        done(result.succeeded)
                        if case .selectedWithoutAlignment = result {
                            self.addedSubURLs.insert(sub.url)
                            if !restoringForced && sub.streamSession == nil {
                                self.subtitlePoolRequests.invalidate()
                                self.fetchPooledSubtitles()
                            }
                        }
                        // Successful UI completion does not revoke the source permit held by the engine.
                        if firstRun, !automatic, let message = result.failureMessage {
                            self.subtitleAlignmentNotice = message
                            self.subtitleLoadFailed = true
                        }
                        self.refreshAddonSubtitleRows()
                    }
                    if self.subtitleAlignmentPresentation?.id == presentation.id {
                        self.subtitleAlignmentPresentation?.requestGeneration = request
                        self.addonSubtitlePreparationTask = nil
                    }
                }
                let mounted: @MainActor () -> Void = {
                    if sub.streamSession == nil, player === self.coordinator.player, loadLifetime.isCurrent {
                        self.mountedForcedFiles.record(sub, identity: source.identityURL, key: subtitleKey,
                            series: self.seriesSubtitleMemoryKey, player: player, lifetime: loadLifetime)
                    }
                    self.releaseSubtitleLoading(marker)
                }
                let permits: @MainActor () -> Bool = {
                    self.ownsStreamSubtitle(sub) && self.permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id)
                }
                let prepare = self.subtitleTimingPreparedMount(player: player, title: sub.displayTitle, lang: sub.lang,
                                                               permits: permits)
                let candidates: SubtitleCandidateProvider = {
                    guard !restoringForced, sub.streamSession == nil else { return [] }
                    return SubtitleTimingGates.candidates(failedKey: subtitleKey, language: sub.lang, addon: self.addonSubs,
                        pooled: self.pooledSubs, communityContentKey: self.communityContentKey, player: player, load: load)
                }
                self.subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .addon,
                    url: source.identityURL.absoluteString, mount: mount, onMounted: mounted,
                    prepare: prepare, cues: source.subtitleTimingCues, language: sub.lang, candidates: candidates)
            }
    }

    private var infuseCaptionScope: InfuseSelectedCaption.Scope? {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        guard !googleCast.state.connecting, !googleCast.state.owned, !googleCast.state.suspended else { return nil }
        #endif
        return publicCaptionScope
    }

    private var publicCaptionScope: InfuseSelectedCaption.Scope? {
        guard !playbackExited, !switchingEpisode, !isTrailer, !curIsTorrent,
              !hasUncommittedIssuedMedia, pendingAdvance == nil, supersededAdvance == nil,
              hasStartedPlaying, !effectivelyLive, audioSidecarURL == nil, downloadedPlayback == nil,
              curDebridRef == nil, curSourceStream?.mediaServerPlaybackURL == nil, curHeaders?.isEmpty ?? true,
              let load = coordinator.player?.activeLoadToken, assetSanityAttempt.isAccepted(owner: load),
              playbackMutationTarget.stillOwnsCurrentContext(core: core),
              !ProfileStore.shared.needsPicker, ProfileStore.shared.pickerPresentation().pinChallenge == nil,
              let profile = ProfileStore.shared.active, !profile.isKids, !ProfileStore.activeIsKids(),
              case .native(let binding?) = playbackMutationTarget, binding.profileID == profile.id,
              let stream = curURL, stream.scheme == "https", stream.query == nil,
              ReceiverURLPolicy.permits(stream) else { return nil }
        return .init(viewer: playbackMutationTarget, session: playbackSessionID, source: sourceSwitchGeneration,
                     episode: episodeSwitchGeneration, video: curMeta?.videoId, stream: stream, load: load)
    }

    private var selectedInfuseCaption: InfuseSelectedCaption? {
        guard let caption = infuseCaption, caption.scope == infuseCaptionScope,
              caption.presentation == subtitlePresentationEpoch, subtitleLoadingURL == nil,
              pendingSubtitleReapply == nil, let player = coordinator.player,
              caption.selected(in: player) else { return nil }
        return caption
    }

    private func previewInfuseCaption() {
        guard let scope = infuseCaptionScope, let player = coordinator.player,
              let owner = PlayerSubtitleAlignmentOwner.capture(core: core, target: scope.viewer) else { return }
        let previous = subtitlePresentationEpoch, route = UUID()
        externalRouteGeneration = route
        infuseCaptionRequest = InfuseCaptionPicker.request(scope: scope, player: player, timing: subtitleTiming,
            owner: owner, current: { pending in
                externalRouteGeneration == route && scope == infuseCaptionScope
                    && player === coordinator.player && player.secondarySubtitleID < 0
                    && pendingSubtitleReapply == nil && subtitlePresentationEpoch == (pending ?? previous)
                    && (pending != nil || subtitleLoadingURL == nil)
            }, begin: { presentation in
                bindSubtitleTiming()
                invalidateSubtitleAlignmentPresentation()
                subtitlePoolRequests.invalidate()
                infuseCaption = nil
                userPickedSubtitle = true
                subtitleAlignmentPresentation = presentation
                subtitlePresentationEpoch = presentation.id
                subtitleLoadingURL = presentation.url
            }, register: { id, generation in
                if subtitleAlignmentPresentation?.id == id {
                    subtitleAlignmentPresentation?.requestGeneration = generation
                }
            }, finish: { id, selected in
                guard subtitlePresentationEpoch == id, subtitleAlignmentPresentation?.id == id else { return }
                subtitleAlignmentPresentation = nil
                subtitleLoadingURL = nil
                guard scope == infuseCaptionScope, player === coordinator.player else { return }
                infuseCaption = selected
                if let selected { infusePreviewTracks.remember(selected, on: player) }
                let message = selectedInfuseCaption != nil
                    ? "Public subtitles selected. Choose where to send them within 10 minutes."
                    : (selected == nil ? "Could not select those subtitles. Playback stays in VortX."
                                      : "Subtitles selected for local playback.")
                showEngineNotice(message)
                refreshTracks()
            })
    }

    private func permitsSubtitlePublication(loadToken: PlayerLoadToken?, videoID: String?,
                                            presentationID: UUID) -> Bool {
        guard subtitlePresentationEpoch == presentationID,
              let loadToken, coordinator.player?.activeLoadToken == loadToken else { return false }
        return curMeta?.videoId == videoID
    }

    /// The release name for the fingerprint: the playing stream's display name / release text.
    private var communityReleaseName: String? {
        if let s = currentStream { return sourceLabel(s) }
        return curTitle.isEmpty ? nil : curTitle
    }

    /// Build (or rebuild) the one release fingerprint for this playback session, keyed on the active URL so a
    /// source switch recomputes it. `force` rebuilds even when the key is unchanged (e.g. once the real
    /// duration/fps land and sharpen it). Kept consistent so fetch/upload/offset all agree.
    private func refreshSubFingerprint(force: Bool = false) {
        let key = (curURL ?? url).absoluteString
        if !force, key == subFingerprintKey, subFingerprint != nil { return }
        subFingerprintKey = key
        let fps = coordinator.player?.containerFrameRate() ?? 0
        let dur = coordinator.player?.editionDurationSeconds() ?? duration
        subFingerprint = SubtitleReleaseFingerprint.releaseFingerprint(
            frameRate: fps > 0 ? fps : nil,
            durationSecs: dur > 0 ? dur : nil,
            releaseName: communityReleaseName)
    }

    /// P2/P3: fetch pooled community subtitles + the learned sync offset for this title, then (P3) seed the
    /// offset onto the player once. Gated + fail-soft inside the client. De-duped per content key.
    private func fetchPooledSubtitles() {
        guard assetSanityAttempt.isAccepted(
            owner: coordinator.player?.activeLoadToken
        ) else { return }
        guard let contentKey = communityContentKey else { return }
        establishSubtitleTimingScopeIfAvailable()
        refreshSubFingerprint()
        let fp = subFingerprint
        let poolTimingScope = SubtitleTimingScope(contentKey: contentKey, releaseFingerprint: fp)
        let capturedTimingGeneration = subtitleTimingGeneration
        // Re-fetch when the content key changes OR when we now have a real fingerprint we didn't have before.
        let key = "\(contentKey)#\(fp ?? "")"
        guard let requestID = subtitlePoolRequests.beginFetch(dedupeKey: key) else { return }
        Task { @MainActor in
            // SERVE moat gate: the pooled-subtitle READ is login-only on the worker (no VortX sign-in -> empty
            // list, the pool "shows nothing" bug). Thread the real account flag like SourceIndexClient does, so a
            // signed-in device stamps X-VX-Moat and the worker serves the pool.
            let signedIn = VortXSyncManager.shared.isSignedIn
            let publicationFence = SubtitlePoolClient.PublicationFence(contentKey: contentKey)
            let result = await SubtitlePoolClient.fetchPooled(contentKey: contentKey, lang: nil, fingerprint: fp,
                                                              isSignedIn: signedIn)
            let mayPublish = publicationFence.permits(
                currentContentKey: communityContentKey,
                isSignedIn: VortXSyncManager.shared.isSignedIn
            )
            guard mayPublish else {
                subtitlePoolRequests.finishFetch(requestID, published: false)
                return
            }
            guard subtitlePoolRequests.finishFetch(requestID, published: true) else { return }
            pooledSubs = result.subs
            VXProbe.log("subs", "community subtitles listed count=\(result.subs.count)")
            if pendingSubtitleReapply != nil {
                autoSelectTracks(applyAutomaticSelections: false)
            }
            // The pooled list can land AFTER autoSelectTracks already ran (and after an empty add-on list): give
            // the language-chain auto-select its turn on these candidates too (guards above keep it safe).
            autoSelectAddonSubtitleIfNeeded()
            // P3 seed: offer the community-learned offset to the timing coordinator, which shows it only where no
            // automatic correction applies (held while checking, ignored after a correction; rule 3).
            let timingGenerationMatches = capturedTimingGeneration == subtitleTimingGeneration
            if let poolTimingScope,
               poolTimingScope == SubtitleTimingScope(
                   contentKey: communityContentKey,
                   releaseFingerprint: subFingerprint
               ),
               timingGenerationMatches,
               let offsetMs = result.offsetMs,
               offsetMs != 0 {
                bindSubtitleTiming()
                subtitleTiming.communityShiftArrived(ms: offsetMs)
                VXProbe.log("subs", "community timing offered offset=\(offsetMs)ms")
            }
            if panelShowsSubtitleList, let p = panel { panelRows = rows(for: p) }
        }
    }

    /// P2: load a pooled subtitle into the player. Every community pick takes the automatic path, so the timing
    /// coordinator checks and corrects a manual pick too (design section 7). `auto`: a background
    /// language-chain pick (autoSelectAddonSubtitleIfNeeded tier 2), which stays quiet on failure.
    private func selectPooledSubtitle(_ sub: SubtitlePoolClient.PooledSubtitle, auto: Bool = false) {
        if !auto {
            invalidateSubtitleAlignmentPresentation()
            VXProbe.log("subs", "community subtitle selected lang=\(sub.lang)")
        }
        selectAutomaticPooledSubtitle(sub, reportFailure: !auto)
    }

    /// Preferred-language pool selection preserves the exact pre-download decision. The pool
    /// supplies immutable authorized bytes; the engine captures its real reference before raw mounting.
    private func selectAutomaticPooledSubtitle(_ sub: SubtitlePoolClient.PooledSubtitle, reportFailure: Bool = false) {
        guard subtitleLoadingURL == nil, communityContentKey == sub.contentKey,
              MoatConsent.contributeAndConsume, VortXSyncManager.shared.isSignedIn,
              let player = coordinator.player, let load = player.activeLoadToken else { return }
        bindSubtitleTiming()
        let subtitleKey = SubtitleTimingCoordinator.poolKey(id: String(sub.id))
        guard let revision = player.subtitleAlignmentRevision else { return }
        let owner = PlayerSubtitleAlignmentOwner.capture(core: core, target: playbackMutationTarget)
        guard !(player is MPVMetalViewController) || owner != nil else { return }
        let marker = sub.url.absoluteString
        let video = curMeta?.videoId
        let presentation = SubtitleAlignmentPresentationRequest(player: player, url: marker,
            selectsRequestedFile: true)
        let admission = PooledSubtitleSelectionPolicy.Admission(engine: ObjectIdentifier(player), load: load,
            revision: revision, presentation: presentation.id)
        let fence = SubtitlePoolClient.PublicationFence(contentKey: sub.contentKey)
        subtitlePresentationEpoch = presentation.id
        subtitleAlignmentPresentation = presentation
        subtitlePoolRequests.invalidate()
        let download = subtitlePoolRequests.beginDownload()
        subtitleLoadingURL = marker
        if panelShowsSubtitleList, let p = panel { panelRows = rows(for: p) }
        Task { @MainActor in
            let data = await SubtitlePoolClient.downloadData(sub,
                isSignedIn: VortXSyncManager.shared.isSignedIn)
            guard subtitleAlignmentPresentation?.id == presentation.id,
                  subtitlePoolRequests.ownsDownload(download) else {
                _ = subtitlePoolRequests.finishDownload(download)
                return
            }
            let current = admission.permits(engine: ObjectIdentifier(coordinator.player ?? player),
                load: coordinator.player?.activeLoadToken, revision: player.subtitleAlignmentRevision,
                presentation: subtitlePresentationEpoch)
                && player === coordinator.player
                && curMeta?.videoId == video
                && playbackMutationTarget.stillOwnsCurrentContext(core: core)
                && (owner.map { LegacyWatchOwnership.applicationEpochIsCurrent($0.applicationEpoch) } ?? true)
                && fence.permits(currentContentKey: communityContentKey,
                    isSignedIn: VortXSyncManager.shared.isSignedIn)
            guard current, let data,
                  let source = PlayerLocalSubtitleSource(data: data, format: sub.format,
                    identityURL: sub.url, permitsUse: {
                        // Load/content and native owner are checked separately by the engine. This
                        // thread-safe fence preserves the original session/consent generations there.
                        fence.permits(currentContentKey: sub.contentKey, isSignedIn: true)
                    }) else {
                if subtitlePoolRequests.finishDownload(download) {
                    subtitleAlignmentPresentation = nil
                    subtitleLoadingURL = nil
                    if reportFailure, current {
                        subtitleAlignmentNotice = PlayerExternalSubtitleSelectionResult.failed.failureMessage
                        subtitleLoadFailed = true
                    }
                    if panelShowsSubtitleList, let p = panel { panelRows = rows(for: p) }
                }
                return // Manual current failures report once; automatic fallback and superseded requests stay quiet.
            }
            guard let external = subtitlePoolRequests.beginExternal(after: download) else { return }
            // As for add-on picks: the first run finishes this pick's download request; a later run (back to
            // automatic) needs only this pick to still own the player, the load and the subtitle presentation.
            let mount: SubtitleTimingMountAction = { attempt, done in
                guard player === coordinator.player,
                      permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id) else {
                    done(false)
                    return
                }
                let request = mountTimedLocalSubtitle(source, subtitleKey: subtitleKey, title: pooledLabel(sub),
                    lang: sub.lang, owner: owner, load: load, player: player,
                    attempt: attempt) { result in
                    let firstRun = subtitleAlignmentPresentation?.id == presentation.id
                    if firstRun {
                        guard subtitlePoolRequests.finishExternal(external) else { done(false); return }
                        subtitleAlignmentPresentation = nil
                        if subtitleLoadingURL == marker { subtitleLoadingURL = nil }
                    }
                    guard player === coordinator.player,
                          permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id),
                          playbackMutationTarget.stillOwnsCurrentContext(core: core),
                          owner.map({ LegacyWatchOwnership.applicationEpochIsCurrent($0.applicationEpoch) }) ?? true,
                          fence.permits(currentContentKey: communityContentKey,
                            isSignedIn: VortXSyncManager.shared.isSignedIn) else {
                        done(false)
                        if panelShowsSubtitleList, let p = panel { panelRows = rows(for: p) }
                        return
                    }
                    done(result.succeeded)
                    if result.succeeded {
                        addedPooledIDs.insert(sub.id)
                    } else if firstRun, reportFailure, case .failed = result {
                        subtitleAlignmentNotice = result.failureMessage
                        subtitleLoadFailed = true
                    }
                    if panelShowsSubtitleList, let p = panel { panelRows = rows(for: p) }
                }
                if subtitleAlignmentPresentation?.id == presentation.id {
                    subtitleAlignmentPresentation?.requestGeneration = request
                }
            }
            let mounted: @MainActor () -> Void = { releaseSubtitleLoading(marker) }
            let permits: @MainActor () -> Bool = {
                permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id)
            }
            let prepare = subtitleTimingPreparedMount(player: player, title: pooledLabel(sub), lang: sub.lang,
                                                      permits: permits)
            let candidates: SubtitleCandidateProvider = {
                SubtitleTimingGates.candidates(failedKey: subtitleKey, language: sub.lang, addon: addonSubs,
                    pooled: pooledSubs, communityContentKey: communityContentKey, player: player, load: load)
            }
            subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .pool, url: source.identityURL.absoluteString,
                                    mount: mount, onMounted: mounted, prepare: prepare, cues: source.subtitleTimingCues,
                                    language: sub.lang, candidates: candidates)
        }
    }

    /// The label for a pooled subtitle row: the language name plus a subtle community marker. NO add-on
    /// wording (per the framing rule) - pooled subs are just "subtitles" with a community provenance hint.
    private func pooledLabel(_ sub: SubtitlePoolClient.PooledSubtitle) -> String { langName(sub.lang) }

    /// Restore only the companion selected for this exact offline copy. A pick,
    /// including Off, made while its cues are being parsed always wins.
    private func attachDownloadSubtitle(load: PlayerLoadToken) {
        guard let downloadedPlayback else { return }
        awaitingDownloadSubtitle = false
        guard downloadMountAdmitted, !playbackExited, !castOwnsPlayback,
              pendingAdvance == nil, !userPickedSubtitle, viewerSubtitleFileRead == nil,
              subtitleLoadingURL == nil, curMeta == downloadedPlayback.record.playbackMeta,
              (curURL ?? url) == downloadedPlayback.url, let player = coordinator.player,
              player.activeLoadToken == load, let loadLifetime = player.captureSubtitleContributionLoad(for: load),
              let owner = DownloadSubtitleOwner.capture(downloadedPlayback.record),
              owner.capability.owns(playbackMutationTarget), let original = owner.slot.revision else { return }
        let session = DownloadSubtitleSession(owner: owner, revision: original, player: player, load: load)
        downloadSubtitleSession?.retire()
        downloadSubtitleSession = session
        let lifetime = session.lifetime
        let epoch = subtitlePresentationEpoch, slot = owner.slot, capability = owner.capability
        Task { @MainActor in
            let saved = await Task.detached(priority: .userInitiated) {
                try? slot.load(permitsUse: { lifetime.isCurrent && loadLifetime.isCurrent && capability.isCurrent() })
            }.value
            guard downloadSubtitleSession === session else { return }
            guard let saved, !Task.isCancelled, !playbackExited, !castOwnsPlayback, pendingAdvance == nil,
                  loadLifetime.isCurrent, player === coordinator.player, player.activeLoadToken == load,
                  lifetime.isCurrent, owner.isCurrent(), slot.revision == original, capability.owns(playbackMutationTarget),
                  downloadedPlayback.revalidated()?.url == downloadedPlayback.url,
                  (curURL ?? url) == downloadedPlayback.url, curMeta == downloadedPlayback.record.playbackMeta,
                  subtitlePresentationEpoch == epoch, !userPickedSubtitle, viewerSubtitleFileRead == nil,
                  subtitleLoadingURL == nil else {
                downloadSubtitleSession = nil
                if saved == nil, !Task.isCancelled, !playbackExited, !castOwnsPlayback, pendingAdvance == nil,
                   lifetime.isCurrent, loadLifetime.isCurrent, player === coordinator.player,
                   player.activeLoadToken == load, owner.isCurrent(), viewerSubtitleFileRead == nil,
                   subtitlePresentationEpoch == epoch {
                    autoSelectAddonSubtitleIfNeeded()
                }
                return
            }
            session.file = saved.file
            bindSubtitleTiming()
            mountViewerSubtitleFile(saved.file, player: player, load: load, loadLifetime: loadLifetime,
                                    offlineLanguage: saved.language)
        }
    }

    /// The own-file picker and Mac drop target, with its typed action.
    private var viewerSubtitleFileTargets: ViewerSubtitleFileTargets {
        let open: @MainActor (URL?) -> Void = { url in openViewerSubtitleFile(url) }
        return ViewerSubtitleFileTargets(isPicking: $viewerSubtitleImporterShown, onFile: open)
    }

    /// A viewer's own subtitle file (design S6): read once off the main thread and converted to plain SRT, then
    /// mounted like any external file. A refusal says why; a result for an older title or pick is dropped.
    private func openViewerSubtitleFile(_ url: URL?) {
        bindSubtitleTiming()
        guard let url else {
            subtitleTiming.viewerFileNotice(SubtitleTimingContract.N_FILE_UNREADABLE)
            return
        }
        guard let player = coordinator.player, let load = player.activeLoadToken,
              let loadLifetime = player.captureSubtitleContributionLoad(for: load) else {
            // No title to put it on yet: the app's own copy of a dropped file leaves the temporary folder now
            // rather than waiting there for the next drop. A picked file is never touched.
            ViewerSubtitleDropCopy.discard(url)
            return
        }
        let video = curMeta?.videoId
        let epoch = subtitlePresentationEpoch
        let read = UUID()
        viewerSubtitleFileRead = read
        // The bytes live only as long as this title's load: once it ends the source refuses every use.
        let permits: @Sendable () -> Bool = { loadLifetime.isCurrent }
        Task { @MainActor in
            let result = await ViewerSubtitleFile.open(url, permitsUse: permits)
            guard viewerSubtitleFileRead == read, player === coordinator.player, player.activeLoadToken == load,
                  loadLifetime.isCurrent, curMeta?.videoId == video, subtitlePresentationEpoch == epoch else { return }
            viewerSubtitleFileRead = nil
            switch result {
            case .success(let file):
                mountViewerSubtitleFile(file, player: player, load: load, loadLifetime: loadLifetime)
            case .failure(let failure):
                subtitleTiming.viewerFileNotice(failure.notice)
            }
        }
    }

    /// Mounts an own file as the primary subtitle, kind `.file`. No consent, pool or community gate applies
    /// because nothing of it leaves the device, and the timing machine never posts its hand value.
    private func mountViewerSubtitleFile(_ file: ViewerSubtitleFile.Loaded, player: any PlayerEngine,
                                         load: PlayerLoadToken, loadLifetime: SubtitlePoolClient.ContributionLoad,
                                         offlineLanguage: String? = nil) {
        invalidateSubtitleAlignmentPresentation()
        let target = playbackMutationTarget
        let owner = PlayerSubtitleAlignmentOwner.capture(core: core, target: target)
        guard subtitleLoadingURL == nil, player.subtitleAlignmentRevision != nil,
              target.stillOwnsCurrentContext(core: core),
              !(player is MPVMetalViewController) || owner != nil else { return }
        if offlineLanguage == nil { userPickedSubtitle = true }
        let marker = file.source.identityURL.absoluteString
        let video = curMeta?.videoId
        let presentation = SubtitleAlignmentPresentationRequest(player: player, url: marker,
            selectsRequestedFile: true)
        subtitlePresentationEpoch = presentation.id
        subtitleAlignmentPresentation = presentation
        subtitlePoolRequests.invalidate()
        subtitleLoadingURL = marker
        viewerSubtitleFileAnnounce = presentation.id
        // The first run belongs to this pick; a later run (back to automatic) needs only this pick to still own
        // the player, the load and the subtitle presentation.
        let mount: SubtitleTimingMountAction = { attempt, done in
            guard player === coordinator.player,
                  permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id) else {
                done(false)
                return
            }
            let request = mountTimedLocalSubtitle(file.source, subtitleKey: file.subtitleKey, title: file.title,
                lang: offlineLanguage ?? "", owner: owner, load: load, player: player,
                attempt: attempt) { result in
                let firstRun = subtitleAlignmentPresentation?.id == presentation.id
                if firstRun {
                    subtitleAlignmentPresentation = nil
                    if subtitleLoadingURL == marker { subtitleLoadingURL = nil }
                }
                guard player === coordinator.player, loadLifetime.isCurrent,
                      permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id),
                      target.stillOwnsCurrentContext(core: core) else {
                    done(false)
                    refreshAddonSubtitleRows()
                    return
                }
                done(result.succeeded)
                if firstRun, case .failed = result {
                    subtitleTiming.viewerFileNotice(SubtitleTimingContract.N_FILE_UNREADABLE)
                }
                refreshAddonSubtitleRows()
            }
            if subtitleAlignmentPresentation?.id == presentation.id {
                subtitleAlignmentPresentation?.requestGeneration = request
            }
        }
        let mounted: @MainActor () -> Void = {
            releaseSubtitleLoading(marker)
            guard viewerSubtitleFileAnnounce == presentation.id else { return }
            viewerSubtitleFileAnnounce = nil
            if offlineLanguage == nil { subtitleTiming.viewerFileNotice(SubtitleTimingContract.N_FILE_ADDED) }
        }
        let permits: @MainActor () -> Bool = {
            file.source.permitsUse() && permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id)
        }
        let prepare = subtitleTimingPreparedMount(player: player, title: file.title, lang: offlineLanguage ?? "", permits: permits)
        subtitleTiming.didMount(subtitleKey: file.subtitleKey, kind: .file, url: marker,
                                eligible: offlineLanguage == nil, mount: mount,
                                onMounted: mounted, prepare: offlineLanguage == nil ? prepare : nil,
                                cues: file.source.subtitleTimingCues)
    }

    /// P3 capture: debounce a hand timing the timing machine allows to be shared (a plain value on the original
    /// file, H2), then submit it to the pool. Gated + fail-soft inside the client.
    private func captureSubOffset(_ seconds: Double) {
        guard !infusePreviewTracks.selected(in: coordinator.player) else { return }
        guard downloadSubtitleSession == nil else { return }
        guard let capturedContentKey = communityContentKey,
              let capturedFingerprint = subFingerprint else { return }
        offsetCaptureTask?.cancel()
        guard let capturedTimingScope = SubtitleTimingScope(
            contentKey: capturedContentKey,
            releaseFingerprint: capturedFingerprint
        ) else { return }
        guard seconds.isFinite, abs(seconds) <= SubtitleTimingContract.HAND_MAX_ABS_S else { return }
        let capturedTimingGeneration = subtitleTimingGeneration
        offsetCaptureTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled,
                  capturedTimingGeneration == subtitleTimingGeneration,
                  capturedTimingScope == SubtitleTimingScope(
                    contentKey: communityContentKey,
                    releaseFingerprint: subFingerprint
                  ) else { return }
            let offsetMs = Int((seconds * 1000).rounded())
            await SubtitlePoolClient.postOffset(contentKey: capturedContentKey, lang: "",
                                                fingerprint: capturedFingerprint, offsetMs: offsetMs)
        }
    }

    /// P4: extract the file's own embedded TEXT subtitle tracks off-main and upload each to the pool so users
    /// on a different rip benefit. Best-effort, once per session, never blocks playback; ignores failures.
    /// Donation has separate 64 MiB file / 128 MiB cumulative read / 8-second cooperative budgets.
    /// It contributes only after complete EOF; larger or interrupted work is silently omitted.
    /// LOCAL FILES (finished downloads) ONLY: extraction demuxes the whole container, so on a streamed play it
    /// re-downloaded the entire file next to the player - the Apple TV "remux builds up frame drops and
    /// distorted audio" regression (same code path here on iPhone/iPad/Mac), stacking a further never-cancelled
    /// full-file read on every restart and episode switch. The extractor hard-refuses remote inputs too;
    /// checking here skips spawning the task.
    private func uploadEmbeddedSubtitlesIfNeeded() {
        guard !embeddedUploadDone, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let player = coordinator.player, let token = player.activeLoadToken,
              let originalLoad = player.captureSubtitleContributionLoad(for: token),
              let contentKey = communityContentKey,
              let permit = SubtitlePoolClient.contributionPermit(contentKey: contentKey,
                load: originalLoad) else { return }
        let inputStr = (curURL ?? url).absoluteString
        guard SubtitleEmbeddedExtractor.isLocalFileInput(inputStr) else { return }
        embeddedUploadDone = true
        refreshSubFingerprint()
        let fp = subFingerprint
        let cancellation = SubtitleEmbeddedExtractor.TimingWindowCancellation()
        embeddedContributionTask?.cancel()
        embeddedContributionLoad = originalLoad
        embeddedContributionTask = Task.detached(priority: .utility) {
            await withTaskCancellationHandler {
                guard !Task.isCancelled, permit.isCurrent else { return }
                let tracks = SubtitleEmbeddedExtractor.extractContributionText(input: inputStr,
                    maximumTextBytes: permit.maximumTextBytes, cancellation: cancellation,
                    permitsUse: { permit.isCurrent })
                for track in tracks where track.cueCount > 0 {
                    guard !Task.isCancelled, permit.isCurrent else { return }
                    await SubtitlePoolClient.upload(contentKey: contentKey, lang: track.lang, fingerprint: fp,
                        origin: "embedded", format: track.format, text: track.srt, permit: permit)
                }
            } onCancel: {
                cancellation.cancel()
            }
        }
    }

    // MARK: - Selection sheet (panels)

    private var selectedMissingParts: Int? {
        guard panel == .info, watchPartyScenePhase == .active, !playbackExited, !loadFailed, !castOwnsPlayback,
              pendingAdvance?.issued != true, callbackBelongsToCommittedMedia(committedLoadToken),
              let media = curURL, curDebridRef?.url == media, let lease = curDebridRef?.nativeUsenetLease,
              coordinator.nativePlaybackLease === lease else { return nil }
        return lease.selectedMissingParts(for: media)
    }

    private func selectionSheet(_ p: Panel) -> some View {
        ZStack(alignment: .bottom) {
            VortXModalShield().ignoresSafeArea().onTapGesture { close() }
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(p.title).font(.headline).foregroundStyle(.white)
                    Spacer()
                    Button { close() } label: {
                        Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                            .frame(width: 44, height: 44)
                            .playerControlSurface(in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close panel")
                }
                .padding(.horizontal).padding(.vertical, 14)
                Divider().overlay(.white.opacity(0.15))
                if p == .subtitleSettings, let picker = subtitleTiming.linePicker {
                    // "Match a line I heard" in place of the Timing page's rows (design S3).
                    let pause: @MainActor () -> Void = { toggleForLineTool() }
                    let pick: @MainActor (Int) -> Void = { subtitleTiming.compareLine($0, from: picker.presentation) }
                    let reveal: @MainActor (Bool) -> Void = { subtitleTiming.revealLines(earlier: $0) }
                    SubtitleLinePickerView(picker: picker, onPause: pause, onPick: pick, onReveal: reveal,
                                           onResolve: finishTimingComparison)
                        .padding()
                        .frame(maxHeight: 360)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            if p == .info, curDebridRef?.nativeUsenetLease != nil {
                                UsenetMediaGapRow { selectedMissingParts }
                                    .padding(.horizontal)
                                    .foregroundStyle(.white)
                            }
                            ForEach(panelRows) { row in
                                panelRow(row)
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                }
            }
            // Selection panel on the shared high-alpha VortX glass panel so it stays legible over bright,
            // moving video, upgrading to Liquid Glass on OS 26. Content is clipped to the same rounded shape
            // first so the inner selected-row fills round with it; the glass shape / stroke / shadow match.
            // Background only; panel rows and their apply() logic are unchanged.
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .vortxGlassPanel(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .frame(maxWidth: 560)
            .padding()
            .tint(Theme.Palette.accent)
        }
        .transition(.opacity)
    }

    @ViewBuilder private func panelRow(_ row: Row) -> some View {
        if row.isStatus {
            Text(row.label)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal).padding(.vertical, 8)
        } else if row.isHeader {
            Text(row.label.uppercased())
                .font(.caption2.weight(.semibold)).tracking(1)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal).padding(.top, 16).padding(.bottom, 4)
        } else {
            Button {
                row.apply()
                refreshSoon()
                // A source or quality may still need a movie file. Only switchStream
                // can close that picker on success. An early close cancels the lookup.
                if !row.detail.hasSuffix("›"), let open = panel, open.dismissesAfterPick {
                    close()
                } else if let open = panel {
                    panelRows = rows(for: open)
                }
            } label: {
                if row.wraps {
                    // Label over a full-width, fully-wrapping detail (a long filename / release name).
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.label).foregroundStyle(.white)
                        if !row.detail.isEmpty {
                            Text(row.detail).font(.subheadline).foregroundStyle(.white.opacity(0.55))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal).padding(.vertical, 13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                } else {
                    HStack {
                        if let badges = row.sourceBadges, badges.showsDetails {
                            badges.line.foregroundStyle(row.selected ? Theme.Palette.onAccent : .white)
                                .environment(\.sourceBadgeHighlighted, row.selected)
                        } else {
                            Text(row.label).foregroundStyle(row.selected ? Theme.Palette.onAccent : .white).lineLimit(1)
                        }
                        Spacer()
                        if row.selected {
                            Image(systemName: "checkmark").foregroundStyle(row.selected ? Theme.Palette.onAccent : Theme.Palette.accent)
                        } else if !row.detail.isEmpty, row.sourceBadges?.showsDetails != true {
                            Text(row.detail).font(.subheadline).foregroundStyle(row.selected ? Theme.Palette.onAccent : .white.opacity(0.86)).lineLimit(1)
                        }
                    }
                    .padding(.horizontal).padding(.vertical, 13)
                    .vortxGlassActive(row.selected, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    .contentShape(Rectangle())
                }
            }
            .disabled(!row.isEnabled)
            .opacity(row.isEnabled ? 1 : 0.6)
            .buttonStyle(.plain)
            .accessibilityLabel(row.sourceBadges?.spoken ?? row.label)
            .accessibilityValue(row.sourceBadges?.spoken == nil ? row.detail : "")
            .accessibilityHint(row.accessibilityHint)
        }
    }

    /// Rows for a panel, computed once per open / refresh (NOT per clock tick), mirroring tvOS's cached
    /// `panelRows`. Sources / tracks are grouped + sorted, never a flat list.
    private var sleepArmed: Bool { sleepMinutes != nil || sleepAtEpisodeEnd }

    /// Bottom-bar label for the sleep control: "Sleep", a live "Sleep · 12m" countdown, or "Sleep · End".
    private var sleepLabel: String {
        if sleepAtEpisodeEnd { return PlayerTimeChrome.control("Sleep · End") }
        if let d = sleepDeadline {
            let mins = max(0, Int(ceil(d.timeIntervalSinceNow / 60)))
            return PlayerTimeLabelCore.Words.device.sleep(minutes: mins)
        }
        return PlayerTimeChrome.control("Sleep")
    }

    /// (Re)arm the sleep timer. `minutes` runs a timed auto-pause; `atEpisodeEnd` lets the current episode
    /// finish then stops (no auto-advance). Both nil/false = off. Cancels any prior timer.
    private func armSleep(minutes: Int?, atEpisodeEnd: Bool) {
        sleepTask?.cancel(); sleepTask = nil
        sleepAtEpisodeEnd = atEpisodeEnd
        sleepMinutes = minutes
        sleepDeadline = nil
        guard let minutes else { return }
        let seconds = Double(minutes) * 60
        sleepDeadline = Date().addingTimeInterval(seconds)
        sleepTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            // Detach the player before pausing. A host heartbeat must never undo this timer.
            watchPartySleepHold = true
            if watchPartyPanelModel != nil { invalidateWatchPartyOwner() }
            if !isPaused { viewerPause() }
            sleepMinutes = nil; sleepDeadline = nil
        }
    }

    #if os(macOS)
    private var macVolumeRows: [Row] {
        guard let controller = coordinator.player as? MPVMetalViewController,
              let owner = controller.activeLoadToken else { return [] }
        let levels = controller.macVolumeChoices(playerVolume: playerVolume, muted: playerMuted)
        guard !levels.isEmpty else { return [] }
        let title = Row(label: String(localized: "Volume boost · this video only"), isHeader: true)
        return [title] + levels.map { level in
            Row(label: level == 100 ? String(localized: "Off") : "\(level)%",
                detail: level == 100 ? "" : String(localized: "Louder audio may distort"),
                selected: (controller.macVolumeBoost ?? 100) == level) { [weak controller] in
                guard let controller, (coordinator.player as? MPVMetalViewController) === controller,
                      !playbackExited, !switchingEpisode, pendingAdvance == nil,
                      controller.macVolumeChoices(playerVolume: playerVolume, muted: playerMuted).contains(level)
                else { return }
                controller.setMacVolumeLevel(level, owner: owner)
            }
        }
    }
    #endif

    /// Both Apple player surfaces use the same session policy/recipes; no track/volume/sync writes.
    private var audioPresetRows: [Row] {
        let engine = coordinator.player as? MPVMetalViewController
        let load = engine?.activeLoadToken, session = playbackSessionID, viewer = playbackMutationTarget
        var rows = [Row(label: String(localized: "Audio preset · this session"), isHeader: true)]
        for preset in PlayerSessionAudioPreset.allCases {
            let unavailable = engine?.sessionAudioPresetUnavailableReason(for: preset)
                ?? (engine == nil ? PlayerSessionAudioPresetState.unavailableNote(on: isAetherEngineActive ? .aetherEngine : (isAVPlayerActive ? .avPlayer : .vortxPlayer)) : nil)
            rows.append(Row(
                label: Self.l10n(preset.label),
                detail: Self.l10n(unavailable ?? engine?.sessionAudioPresetDetail(for: preset) ?? preset.detail),
                selected: engine?.sessionAudioPreset.selected == preset,
                isEnabled: unavailable == nil,
                accessibilityHint: String(localized: "Applies only to this player session")
            ) { [weak engine] in
                #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
                guard !googleCast.state.connecting, !googleCast.state.owned, !googleCast.state.suspended else { return }
                #endif
                guard !playbackExited, !switchingEpisode, playbackSessionID == session, playbackMutationTarget == viewer,
                      viewer.stillOwnsCurrentContext(core: core),
                      let current = coordinator.player as? MPVMetalViewController, current === engine,
                      current.activeLoadToken == load else { return }
                current.setSessionAudioPreset(preset)
            })
        }
        if let message = engine?.sessionAudioPreset.message {
            rows.append(Row(label: Self.l10n(message), wraps: true, isEnabled: false))
        }
        rows.append(contentsOf: savedAudioPresetRows)
        return rows
    }

    private var savedAudioPresetRows: [Row] {
        let viewer = playbackMutationTarget, session = playbackSessionID
        let choices = SavedPlayerAudioPreset.choices(viewer: viewer, core: core) {
            #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
            guard !googleCast.state.connecting, !googleCast.state.owned, !googleCast.state.suspended else { return nil }
            #endif
            guard !playbackExited, !switchingEpisode, !isTrailer, hasStartedPlaying,
                  playbackSessionID == session, playbackMutationTarget == viewer,
                  pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia,
                  let current = coordinator.player as? MPVMetalViewController,
                  let load = current.activeLoadToken, assetSanityAttempt.isAccepted(owner: load) else { return nil }
            return current
        }.map { choice in
            Row(label: choice.label, detail: choice.detail, wraps: true, isEnabled: choice.enabled) { choice.perform() }
        }
        guard !choices.isEmpty else { return [] }
        return [Row(label: String(localized: "Saved preset · this device"), isHeader: true)] + choices
    }

    private func rows(for p: Panel) -> [Row] {
        switch p {
        case .queue:
            return playbackQueueRows
        case .queueItem(let id):
            guard let entry = PlaybackTitleQueue.shared.upcoming.first(where: { $0.id == id }) else {
                return [Row(label: "This queued item is no longer available", isHeader: true)]
            }
            return [
                Row(label: entry.candidate.title, detail: entry.candidate.episodeLabel ?? "", isHeader: true),
                Row(label: "Move up") { PlaybackTitleQueue.shared.move(id, by: -1) },
                Row(label: "Move down") { PlaybackTitleQueue.shared.move(id, by: 1) },
                Row(label: "Remove") { PlaybackTitleQueue.shared.remove(id); openPanel(.queue) }
            ]
        case .video:
            return sizeModes.map { m in Row(label: m.label, detail: m.detail, selected: (coordinator.player?.videoSizeMode ?? videoSize) == m.raw) {
                applyVideoSize(m.raw)
            } }
        case .speed:
            var choices = speeds.map { s in Row(label: speedLabel(s), selected: abs(speed - s) < 0.01) {
                setPlaybackSpeed(s)
            } }
            #if os(macOS)
            if !effectivelyLive {
                choices.append(Row(label: String(localized: "Hold H to speed up temporarily"), isHeader: true))
            }
            #endif
            return choices
        case .episodes:
            // The season's episodes, current one highlighted; tapping switches in place (goToEpisode).
            var rows = [Row(label: "Refresh episode list") {
                if episodeInventoryUnavailable, let current = curMeta {
                    refreshTerminalSeriesInventory(for: current)
                } else {
                    hydrateDirectResumeSeriesInventory(force: true)
                }
            }]
            rows += allEpisodeRefs.map { ep in
                Row(label: ep.label, selected: ep.id == curMeta?.videoId) { goToEpisode(ep.id) }
            }
            return rows
        case .sleep:
            var rs: [Row] = [Row(label: "Off", selected: sleepMinutes == nil && !sleepAtEpisodeEnd) {
                armSleep(minutes: nil, atEpisodeEnd: false)
            }]
            for m in [15, 30, 45, 60, 90] {
                rs.append(Row(label: "\(m) minutes", selected: sleepMinutes == m && !sleepAtEpisodeEnd) {
                    armSleep(minutes: m, atEpisodeEnd: false)
                })
            }
            // Only meaningful for series with a next episode; it stops the auto-advance at the end of this one.
            if canNextEpisode || hasNext {
                rs.append(Row(label: "End of episode", selected: sleepAtEpisodeEnd) {
                    armSleep(minutes: nil, atEpisodeEnd: true)
                })
            }
            return rs
        case .subtitles:
            let aligned = coordinator.player?.alignedExternalSubtitle
            // Settings FIRST (the primary in-session action), then Off, then one row per language. Each
            // language row drills into `.subtitleLanguage`, which lists every sub in that language across
            // embedded + add-on + community sources, so a title with dozens of subs no longer forces one
            // long flat scroll.
            let subtitleEngine = coordinator.player
            let secondaryID = subtitleEngine?.secondarySubtitleID ?? -1
            let dualActive = secondaryID >= 0
            let primaryID = subtitleEngine?.primarySubtitleID ?? -1
            let primaryOff = aligned == nil && (dualActive
                ? (primaryID < 0)
                : subtitleTracks.allSatisfy { !$0.selected || !$0.isSelectable })
            var rs: [Row] = [Row(label: String(localized: "Subtitle Settings"), detail: "›") { openPanel(.subtitleSettings) }]
            rs.append(Row(label: String(localized: "Off"), selected: primaryOff) {
                selectPrimarySubtitleTrack(-1)
            })
            let siblings = availableShareCaptions
            if !siblings.isEmpty {
                let recommended = NetworkShareCaptionSelection.preferred(siblings, preferences: .current)
                rs.append(Row(label: String(localized: "From this folder"), isHeader: true))
                for choice in siblings {
                    rs.append(Row(label: choice.label,
                        detail: choice == recommended ? String(localized: "Recommended") : "") { selectShareCaption(choice) })
                }
            }
            // External subtitles from the installed subtitle add-ons. These work on BOTH engines now: libmpv
            // sub-adds the downloaded file; AVPlayer parses it and renders the cues over the video itself. When
            // the opt-in "only preferred languages" toggle is on, non-preferred languages are hidden
            // (unknown-language subs always kept so the list never empties).
            let availableAddon = TrackSelector.keepingPreferredSubtitleLanguages(
                subtitleMenuFiles.filter { (!addedSubURLs.contains($0.url) || isAetherEngineActive) }, language: { $0.lang })
            // Community-pooled subtitles (P2): other users' extracted subs for this title. Same opt-in
            // preferred-language filter as the add-on rows above.
            let availablePooled = TrackSelector.keepingPreferredSubtitleLanguages(
                pooledSubs.filter { (!addedPooledIDs.contains($0.id) || isAetherEngineActive) }, language: { $0.lang })
            // Union of every language offered by ANY source, each with its total count.
            var languageCounts: [String: Int] = [:]
            for t in subtitleTracks { languageCounts[subtitleLanguageKey(t.lang), default: 0] += 1 }
            for s in availableAddon { languageCounts[subtitleLanguageKey(s.lang), default: 0] += 1 }
            for s in availablePooled { languageCounts[subtitleLanguageKey(s.lang), default: 0] += 1 }
            for code in languageCounts.keys.sorted(by: { langName($0) < langName($1) }) {
                let count = languageCounts[code] ?? 0
                let hasSelection = aligned.map { subtitleLanguageKey($0.lang) == code }
                    ?? subtitleTracks.contains {
                        let tSel = dualActive ? $0.id == primaryID : $0.selected
                        return $0.isSelectable && tSel && subtitleLanguageKey($0.lang) == code
                    }
                rs.append(Row(label: langName(code), detail: "\(count) ›", selected: hasSelection) {
                    openPanel(.subtitleLanguage(code: code, label: langName(code)))
                })
            }
            if languageCounts.isEmpty && siblings.isEmpty {
                rs.append(Row(label: String(localized: "No subtitles available"), isHeader: true))
            }
            // Both libmpv and Aether expose two genuine subtitle channels. Unsupported engines
            // retain a single primary subtitle; no second-channel control is advertised for them.
            if subtitleEngine?.supportsSecondarySubtitles == true, subtitleTracks.filter(\.isSelectable).count >= 2 {
                let secondLabel: String = {
                    if let t = subtitleTracks.first(where: { $0.id == secondaryID }) {
                        return String(localized: "Second subtitle") + " · " + langName(t.lang.isEmpty ? "und" : t.lang)
                    }
                    return String(localized: "Second subtitle")
                }()
                rs.append(Row(label: secondLabel, detail: "›") { openPanel(.secondarySubtitles) })
            }
            // A viewer's own file, always last (design S6). Once mounted it is the player's own track, which
            // the preferred-language filter above never hides.
            rs.append(Row(label: SubtitleTimingContract.R_ADD_FILE.text) { viewerSubtitleImporterShown = true })
            return rs
        case .subtitleLanguage(let code, _):
            // One language's complete sub list: embedded tracks first, then add-on, then community.
            let aligned = coordinator.player?.alignedExternalSubtitle
            let subtitleEngine = coordinator.player
            let secondaryID = subtitleEngine?.secondarySubtitleID ?? -1
            let dualActive = secondaryID >= 0
            let primaryID = subtitleEngine?.primarySubtitleID ?? -1
            let primarySel: ((MPVTrack) -> Bool)? = dualActive ? { $0.id == primaryID } : nil
            var rs: [Row] = []
            let embedded = subtitleTracks.filter { subtitleLanguageKey($0.lang) == code }
            if !embedded.isEmpty {
                rs.append(Row(label: String(localized: "Embedded"), isHeader: true))
                for (i, t) in embedded.enumerated() {
                    rs.append(Row(
                        label: t.title.isEmpty ? "Track \(i + 1)" : t.title,
                        detail: t.unavailableReason ?? "",
                        selected: aligned == nil && t.isSelectable && (primarySel?(t) ?? t.selected),
                        isEnabled: t.isSelectable
                    ) {
                        guard t.isSelectable else { return }
                        selectPrimarySubtitleTrack(t.id)
                    })
                }
            }
            let languageAddon = TrackSelector.keepingPreferredSubtitleLanguages(
                subtitleMenuFiles.filter { (!addedSubURLs.contains($0.url) || isAetherEngineActive) && subtitleLanguageKey($0.lang) == code },
                language: { $0.lang })
            if !languageAddon.isEmpty {
                rs.append(Row(label: String(localized: "From add-ons"), isHeader: true))
                for sub in languageAddon.prefix(60) {
                    let loading = subtitleLoadingURL == sub.url
                    let source = subtitleTiming.fitBadge(SubtitleTimingCoordinator.addonKey(url: sub.url))
                        ?? String(localized: "Add-on")
                    rs.append(Row(label: sub.displayTitle, detail: loading ? String(localized: "Loading…") : source,
                        selected: selectedAetherExternalSubtitle?.url == sub.url) {
                        selectAddonSubtitle(sub)
                    })
                }
            }
            let languagePooled = TrackSelector.keepingPreferredSubtitleLanguages(
                pooledSubs.filter { (!addedPooledIDs.contains($0.id) || isAetherEngineActive) && subtitleLanguageKey($0.lang) == code },
                language: { $0.lang })
            if !languagePooled.isEmpty {
                rs.append(Row(label: String(localized: "Community"), isHeader: true))
                for sub in languagePooled.prefix(60) {
                    let loading = subtitleLoadingURL == sub.url.absoluteString
                    let source = subtitleTiming.fitBadge(SubtitleTimingCoordinator.poolKey(id: String(sub.id)))
                        ?? String(localized: "Community")
                    rs.append(Row(label: pooledLabel(sub), detail: loading ? String(localized: "Loading…") : source,
                        selected: selectedAetherExternalSubtitle?.url == sub.url.absoluteString) {
                        selectPrimaryPooledSubtitle(sub)
                    })
                }
            }
            return rs
        case .secondarySubtitles:
            // The supported engine renders its second channel independently. Exclude the current
            // primary and keep the original engine's selected secondary id for the checkmark.
            let subtitleEngine = coordinator.player
            let secondaryID = subtitleEngine?.secondarySubtitleID ?? -1
            let primaryID = subtitleEngine?.primarySubtitleID ?? -1
            var rs: [Row] = [Row(label: String(localized: "Off"), selected: secondaryID < 0) {
                VXProbe.log("subs", "secondary subtitle off")
                invalidateSubtitleAlignmentPresentation()
                subtitleEngine?.setSecondarySubtitleTrack(-1)
            }]
            let secondaryOptions = subtitleTracks.filter { primaryID < 0 || $0.id != primaryID }
            rs += groupedTrackRows(secondaryOptions, isSelected: { $0.id == secondaryID }) { id in
                VXProbe.log("subs", "selected secondary subtitle track \(id)")
                invalidateSubtitleAlignmentPresentation()
                subtitleEngine?.setSecondarySubtitleTrack(id)
            }
            return rs
        case .subtitleSettings:
            var rs: [Row] = subtitleTimingRows()
            rs += seriesSubtitleRows()
            rs.append(Row(label: String(localized: "Font"), isHeader: true))
            for f in SubtitleStyle.fonts { rs.append(Row(label: Self.l10n(f.label), selected: subFont == f.id) { setSubtitleFont(f.id) }) }
            rs.append(Row(label: String(localized: "Size"), isHeader: true))
            for s in SubtitleStyle.sizes { rs.append(Row(label: Self.l10n(s.label), selected: subSize == s.id) { setSubtitleSize(s.id) }) }
            let scalePct = "\(Int((SubtitleStyle.safeScale(subSizeScale) * 100).rounded()))%"
            rs.append(Row(label: String(localized: "Smaller  −"), detail: scalePct) { adjustSubScale(-1) })
            rs.append(Row(label: String(localized: "Bigger  +"), detail: scalePct) { adjustSubScale(1) })
            rs.append(Row(label: String(localized: "Colour"), isHeader: true))
            for c in SubtitleStyle.colors { rs.append(Row(label: Self.l10n(c.label), selected: subColor == c.id) { setSubtitleColor(c.id) }) }
            rs.append(Row(label: String(localized: "Brightness"), isHeader: true))
            for b in SubtitleStyle.brightnessLevels { rs.append(Row(label: b.label, selected: subBrightness == b.id) { setSubtitleBrightness(b.id) }) }
            rs.append(Row(label: String(localized: "Background"), isHeader: true))
            for b in SubtitleStyle.backgrounds { rs.append(Row(label: Self.l10n(b.label), selected: subBackground == b.id) { setSubtitleBackground(b.id) }) }
            let _ = subtitleLookRevision
            if let menu = SubtitleAppearanceActions() {
                for group in menu.groups {
                    rs.append(Row(label: group.title, isHeader: true))
                    for item in group.choices {
                        rs.append(Row(label: item.title, selected: item.selected) {
                            applySubtitleAppearance(menu, item.action)
                        })
                    }
                }
                rs.append(Row(label: String(localized: "Saved styles"), isHeader: true))
                for item in menu.saved {
                    rs.append(Row(label: item.title, selected: item.selected) {
                        applySubtitleAppearance(menu, item.action)
                    })
                }
                rs.append(Row(label: SubtitleAppearanceActions.limits, isStatus: true))
            }
            return rs
        case .audio:
            let viewer = playbackMutationTarget
            let offered = audioTracks, owner = coordinator.player?.activeLoadToken
            var rs = groupedTrackRows(audioTracks) { id in
                guard !playbackExited, viewer == playbackMutationTarget, viewer.stillOwnsCurrentContext(core: core),
                      let owner, coordinator.player?.activeLoadToken == owner,
                      let row = offered.first(where: { $0.id == id && $0.isSelectable }),
                      let track = coordinator.player?.audioAndSubtitleTracks().audio.first(where: {
                          $0.isSelectable && $0.id == id && $0.lang == row.lang && $0.title == row.title
                      }) else { return }
                issuedAudio = .init(owner: owner, track: track)
                pendingAudioReapply = nil
                pendingAutomaticAudioLanguage = nil
                coordinator.player?.setAudioTrack(id)
                rememberSeriesAudio(track.lang, explicit: true)
            }
            rs.append(Row(label: String(localized: "Audio Settings"), detail: "›") { openPanel(.audioSettings) })
            return rs
        case .audioSettings:
            // AVPlayer retains system-managed delay/output. Show the explicit DSP limitation, not
            // inert controls or an AVPlayer volume change pretending to be a processing preset.
            if isAVPlayerActive {
                return [Row(label: String(localized: "Audio sync isn't available on AVPlayer"), isHeader: true)] + audioPresetRows
            }
            var rs: [Row] = []
            if let edit = PlayerAudioDelayControl(player: coordinator.player, viewer: playbackMutationTarget,
                                                  revision: audioDelayRevision) {
                let now = String(format: "%+.1fs", edit.seconds)
                rs.append(Row(label: edit.title, isHeader: true))
                rs.append(Row(label: String(localized: "Earlier  −0.1s"), detail: now) { adjustAudioDelay(edit, .earlier) })
                rs.append(Row(label: String(localized: "Later  +0.1s"), detail: now) { adjustAudioDelay(edit, .later) })
                if edit.canReset {
                    rs.append(Row(label: String(localized: "Reset sync")) { adjustAudioDelay(edit, .reset) })
                }
            }
            // Output mode, mirrored from Settings so it's reachable mid-playback (the "no passthrough
            // in the player" report). Applies live; mpv re-opens the audio output on the change.
            if coordinator.player is MPVMetalViewController {
                let mode = AudioOutputMode.current
                rs.append(Row(label: String(localized: "Output"), isHeader: true))
                for m in AudioOutputMode.allCases {
                    rs.append(Row(label: m.label, selected: m == mode) {
                        coordinator.player?.setAudioOutputMode(m)
                    })
                }
            } else {
                rs.append(Row(label: String(localized: "Audio output is managed by the system"), isHeader: true))
            }
            #if os(macOS)
            rs.append(contentsOf: macVolumeRows)
            #endif
            rs.append(contentsOf: audioPresetRows)
            return rs
        case .quality:
            // Best stream per resolution (4K / 1080p / 720p / …); picking one hot-swaps the source at the
            // current position via switchStream - the in-player quality picker. The full per-add-on list
            // stays under Sources.
            let opts = StreamRanking.resolutionOptions(currentSourceGroups)
            if opts.isEmpty { return [Row(label: "No alternate qualities", isHeader: true)] }
            return opts.map { opt in
                Row(label: opt.label, detail: StreamRanking.sizeText(opt.stream) ?? "",
                    selected: playableURL(for: opt.stream) == curURL,
                    accessibilityHint: "Switches at the current playback position") {
                    pickSource(opt.stream, origin: nil)
                }
            }
        case .sources:
            return sourceRows()
        case .sourceAudio:
            return audioLanguageFilterRows()
        case .info:
            var rows: [Row] = []
            // Title block: what is playing, named at the top of the sheet (movie name, or show · SxE).
            rows.append(Row(label: "Now Playing", isHeader: true))
            rows.append(Row(label: curTitle, wraps: true))
            if let s = currentStream {
                rows.append(Row(label: "Source", isHeader: true))
                let release = String(sourceLabel(s).prefix(80))
                if !release.isEmpty { rows.append(Row(label: "Release", detail: release, wraps: true)) }
                if let file = s.behaviorHints?.filename, !file.isEmpty {
                    rows.append(Row(label: "File", detail: file, wraps: true))   // long filenames wrap, never truncate
                }
                if let size = StreamRanking.sizeText(s) { rows.append(Row(label: "Size", detail: size)) }
                if let addon = currentSourceGroups.first(where: {
                    $0.streams.contains { playableURL(for: $0) == curURL }
                })?.addon {
                    rows.append(Row(label: "Add-on", detail: addon))
                }
            }
            let stats = infoRows
            if !stats.isEmpty {
                rows.append(Row(label: "Playback", isHeader: true))
                rows.append(contentsOf: stats.map { Row(label: $0.0, detail: $0.1) })
            }
            if StreamRanking.isDolbyVision(curHint ?? "") {
                rows.append(Row(label: "Source tag", detail: "Dolby Vision", wraps: true))
            }
            return rows   // the title block is always present, so the sheet is never empty
        case .chapters:
            let chs = coordinator.player?.editionChapters() ?? []
            if chs.isEmpty { return [Row(label: "No chapters", isHeader: true)] }
            // Current chapter = the last one starting at or before the play head; tapping seeks to its start.
            let currentIdx = chs.lastIndex { $0.start <= currentTime + 0.5 }
            return chs.enumerated().map { i, ch in
                Row(label: ch.title.isEmpty ? "Chapter \(i + 1)" : ch.title,
                    detail: timeString(ch.start), selected: i == currentIdx) {
                    issueSeek(to: ch.start, reason: "chapter")
                }
            }
        case .playerSettings:
            var rows: [Row] = []
            if isEpisodePlaybackContext {
                rows.append(Row(label: "Episode list & refresh  ›") { openPanel(.episodes) })
            }
            if isLive, !isTrailer, watchPartyPanelModel == nil {
                if let offer = liveProgrammeOffer {
                    rows.append(Row(label: offer.label, detail: offer.programme?.title ?? "") { seekLiveProgramme(offer) })
                } else {
                    rows.append(Row(label: String(localized: "Programme restart unavailable for this source"), isEnabled: false))
                }
            }
            if !isTrailer {
                rows.append(Row(label: "Playback queue", detail: "\(PlaybackTitleQueue.shared.count)  ›") { openPanel(.queue) })
            }
            // Decoder toggle is libmpv-only: AVPlayer always decodes in hardware and setHardwareDecoding is a
            // no-op there, so hide the Hardware/Software rows when the AVFoundation engine is active (#76).
            if coordinator.player is MPVMetalViewController {
                let hw = coordinator.player?.hardwareDecoding ?? true
                let hardwareDetail = (coordinator.player as? MPVMetalViewController)?
                    .hardwareDecoderSettingDetail ?? "recommended"
                rows.append(Row(label: "Decoder", isHeader: true))
                rows.append(Row(label: "Hardware", detail: hardwareDetail, selected: hw) {
                    coordinator.player?.setHardwareDecoding(true)
                })
                rows.append(Row(label: "Software", detail: "rescues green / garbled frames", selected: !hw) {
                    coordinator.player?.setHardwareDecoding(false)
                })
            }
            rows.append(Row(label: "Playback Info", detail: "›") { openPanel(.info) })
            if #available(iOS 17.0, *) {
                rows.append(Row(label: String(localized: "Keyboard shortcuts"), isHeader: true))
                rows.append(Row(label: String(localized: "Space or K: play/pause · J/L or ←/→: seek · S: skip"), wraps: true, isEnabled: false))
                rows.append(Row(label: String(localized: "↑/↓: volume · M: mute · C: preferred subtitles"), wraps: true, isEnabled: false))
                rows.append(Row(label: String(localized: "P/N: previous/next episode · Esc: back"), wraps: true, isEnabled: false))
                rows.append(Row(label: String(localized: "A: audio menu · T: subtitle menu · I: playback info"), wraps: true, isEnabled: false))
                rows.append(Row(label: String(localized: "V: cycle aspect ratio · [ / ]: playback speed"), wraps: true, isEnabled: false))
                #if os(macOS)
                rows.append(Row(label: String(localized: "F or Control–Command–F: fullscreen"), wraps: true, isEnabled: false))
                #endif
            }
            #if os(iOS) || os(macOS)
            // Player engine picker (P3, #76): only when AVPlayer is a real option for this stream (DV / HLS /
            // debrid; never torrents or a yt-direct sidecar pair). Flips libmpv <-> AVPlayer mid-title.
            if canUseAVPlayerEngine || canUseAetherEngine || isAetherEngineActive {
                let engineName = isAetherEngineActive ? "AetherEngine" : (isAVPlayerActive ? "AVPlayer" : "VortX Player")
                rows.append(Row(label: "Player engine", detail: "\(engineName)  ›") { openPanel(.engine) })
            }
            #endif
            // Skip-segment submit (G): a discoverable overflow entry to the in-player editor, pre-filled with
            // the current position, so a user who wants to contribute an intro/outro timestamp finds it without
            // hunting the top-bar icon. Any tt####### title qualifies (keyless submit via skip.vortx.tv).
            if let m = curMeta, SkipEditPolicy.canEdit(isLiveContent: isLive, contentId: m.libraryId) {
                rows.append(Row(label: "Contribute", isHeader: true))
                rows.append(Row(label: showSkipDBEdit ? "Close skip editor" : "Submit skip segment",
                                detail: showSkipDBEdit ? "" : "at \(timeString(currentTime))") {
                    toggleSkipDBEditor()
                    panel = nil   // close the settings sheet so the editor bar is visible over the video
                })
            }
            return rows
        case .engine:
            #if os(iOS) || os(macOS)
            // Player Engine picker (P3, #76): flip libmpv <-> AVPlayer mid-title. The AVPlayer row appears only
            // when it is a valid engine for this stream (canUseAVPlayerEngine).
            let onAV = isAVPlayerActive
            let onAether = isAetherEngineActive
            var rs: [Row] = [Row(label: "VortX Player", detail: "all formats, styled subtitles", selected: !onAV && !onAether) {
                switchPlayerEngine(toAVPlayer: false)
            }]
            if onAether || canUseAetherEngine {
                rs.append(Row(label: "AetherEngine", detail: onAether || aetherEngineSwitchReady ? "" :
                    ((pendingAdvance != nil || supersededAdvance != nil || hasUncommittedIssuedMedia)
                        ? "waiting for playback transition" : "waiting for source recovery"),
                              selected: onAether, isEnabled: onAether || aetherEngineSwitchReady) {
                    switchPlayerEngine(toAVPlayer: false, toAether: true)
                })
            }
            if canUseAVPlayerEngine {
                rs.append(Row(label: "AVPlayer", detail: "Dolby Vision, HLS", selected: onAV) {
                    switchPlayerEngine(toAVPlayer: true)
                })
            }
            return rs
            #else
            return []
            #endif
        }
    }

    /// Group tracks by language so multiple same-language tracks read clearly (an "English" header with
    /// two variants), instead of a flat list of identical rows. Mirrors tvOS `groupedTrackRows`.
    /// `isSelected`, when given, decides the checkmark from an EXPLICIT id instead of the track's own
    /// `selected` flag: the dual-subtitle pickers need this because once a secondary subtitle is on, libmpv
    /// marks BOTH the primary and secondary tracks `selected`, so the flag alone can no longer tell them
    /// apart. Passing nil keeps the original behaviour (audio + the single-track subtitle case), so
    /// single-subtitle rendering is unchanged.
    private func groupedTrackRows(_ tracks: [MPVTrack],
                                  isSelected: ((MPVTrack) -> Bool)? = nil,
                                  select: @escaping (Int) -> Void) -> [Row] {
        let sel: (MPVTrack) -> Bool = { isSelected?($0) ?? $0.selected }
        let groups = Dictionary(grouping: tracks) { $0.lang.isEmpty ? "und" : $0.lang.lowercased() }
        var rs: [Row] = []
        for code in groups.keys.sorted(by: { langName($0) < langName($1) }) {
            guard let ts = groups[code] else { continue }   // defensive; key comes from groups.keys so always present
            if ts.count == 1 {
                let t = ts[0]
                let detail = [
                    t.title.isEmpty ? nil : t.title,
                    t.unavailableReason
                ].compactMap { $0 }.joined(separator: " · ")
                rs.append(Row(
                    label: langName(code),
                    detail: detail,
                    selected: t.isSelectable && sel(t),
                    isEnabled: t.isSelectable
                ) {
                    guard t.isSelectable else { return }
                    select(t.id)
                })
            } else {
                rs.append(Row(label: langName(code), isHeader: true))
                for (i, t) in ts.enumerated() {
                    rs.append(Row(
                        label: t.title.isEmpty ? "Track \(i + 1)" : t.title,
                        detail: t.unavailableReason ?? "",
                        selected: t.isSelectable && sel(t),
                        isEnabled: t.isSelectable
                    ) {
                        guard t.isSelectable else { return }
                        select(t.id)
                    })
                }
            }
        }
        return rs
    }

    private func langName(_ code: String) -> String {
        let c = code.lowercased()
        if c.isEmpty || c == "und" { return "Unknown" }
        return Locale.current.localizedString(forLanguageCode: c)?.capitalized ?? code.uppercased()
    }

    /// Canonical key for the per-language subtitle groups: lowercase, with 3-letter ISO 639-2 codes folded
    /// to their 2-letter base (eng -> en) so embedded, add-on and community subs share one language row.
    /// Empty / und / unknown all fold to "und" (one "Unknown" bucket), mirroring `groupedTrackRows`.
    private func subtitleLanguageKey(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty, trimmed != "und", trimmed != "unknown" else { return "und" }
        if Locale.current.localizedString(forLanguageCode: trimmed) != nil { return trimmed }
        if let base = Locale(identifier: trimmed).language.languageCode?.identifier, base != trimmed {
            return base
        }
        return trimmed
    }

    /// True while a subtitle panel is open (the language menu or one language's sub list), so async
    /// subtitle arrivals (add-on fetch, pooled downloads) refresh the open panel instead of only the
    /// flat list that used to be the single subtitles surface.
    private var panelShowsSubtitleList: Bool {
        switch panel {
        case .subtitles, .subtitleLanguage: return true
        default: return false
        }
    }

    // MARK: - Source switching

    private func retainEpisodeSources(_ groups: [CoreStreamSourceGroup], titleID: String, videoID: String,
                                      resume: WatchedRelease.Panel? = nil, owner: EpisodeSourceOwner, refreshing: Bool = false) {
        guard owner.isCurrent else { return }
        let stillCurrent = isolatedEpisodeSourceOwner?.isCurrent == true
        let media = pendingAdvance?.meta ?? curMeta
        let sameMount = refreshing && media?.libraryId == titleID && media?.videoId == videoID
        let prior: WatchedRelease.Panel?
        if !sameMount {
            prior = nil
        } else if let existing = isolatedEpisodeSources[videoID] {
            prior = stillCurrent ? existing : nil
        } else {
            prior = playbackMutationTarget.stillOwnsCurrentContext(core: core) ? resume : nil
        }
        let ref = pendingAdvance == nil ? curDebridRef : pendingAdvance?.debridRef
        let panel = WatchedRelease.episodePanel(
            titleID: titleID, videoID: videoID, groups: groups, previous: prior,
            stream: curSourceStream, url: curURL, resolvedHash: ref?.infoHash ?? currentTorrentHash,
            profile: ProfileStore.shared.activeID?.uuidString, installation: mountedInstallation)
        isolatedEpisodeSources = stillCurrent ? isolatedEpisodeSources.filter { $0.key == curMeta?.videoId } : [:]
        isolatedEpisodeSources[videoID] = panel
        isolatedEpisodeSourceOwner = owner
    }

    /// Run the hydration an advance parked at issue, only for the episode it was parked for.
    private func startDeferredEpisodeSourceHydration(for videoID: String?) {
        guard let deferred = deferredEpisodeSourceHydration else { return }
        deferredEpisodeSourceHydration = nil
        guard let videoID, deferred.meta.videoId == videoID else { return }
        hydrateEpisodeSources(deferred.meta, owner: deferred.owner)
    }

    /// This task is deliberately separate from episode admission: prepared media issues first. A late
    /// completion can only enrich the same mounted/pending video and media generation, never another panel.
    private func hydrateEpisodeSources(_ target: PlaybackMeta, owner: EpisodeSourceOwner) {
        episodeSourceHydrationTask?.cancel()
        let generation = UUID()
        episodeSourceHydrationGeneration = generation
        let episodeGeneration = episodeSwitchGeneration, mediaGeneration = resumeRetryGeneration
        let choice = SeriesSourceSticky.snapshot(for: target.libraryId)
        let deadline = ProcessInfo.processInfo.systemUptime + SourceSettlementPolicy.maximumWait
        let resume: WatchedRelease.Panel?
        if startedFromResume, downloadedPlayback == nil, pendingAdvance == nil,
           curMeta?.libraryId == target.libraryId, curMeta?.videoId == target.videoId,
           curSourceStream == initialSourceStream, isolatedEpisodeSources[target.videoId] == nil,
           owner.isCurrent, playbackMutationTarget.stillOwnsCurrentContext(core: core) {
            resume = WatchedRelease.resumeEvidence(
                titleID: target.libraryId, videoID: target.videoId, scopedGroups: core.streamGroups(forStreamId: target.videoId),
                stream: curSourceStream, url: curURL, resolvedHash: curDebridRef?.infoHash ?? currentTorrentHash,
                profile: ProfileStore.shared.activeID?.uuidString, installation: mountedInstallation, installed: owner.installed)
        } else {
            resume = nil
        }
        episodeSourceHydrationTask = Task { @MainActor in
            @MainActor func admitted() -> Bool {
                owner.isCurrent && !playbackExited && episodeSourceHydrationGeneration == generation
                    && episodeSwitchGeneration == episodeGeneration && resumeRetryGeneration == mediaGeneration
                    && (pendingAdvance?.meta ?? curMeta)?.videoId == target.videoId && SeriesSourceSticky.admits(choice)
            }
            guard let groups = await EpisodeSourceCollection.collect(seriesID: target.libraryId, videoID: target.videoId,
                season: target.season, episode: target.episode, title: target.name,
                providers: owner.providers(seriesID: target.libraryId, videoID: target.videoId, preferring: choice), wantedAddon: choice.addon, deadline: deadline,
                isSignedIn: VortXSyncManager.shared.isSignedIn, isCurrent: admitted), admitted() else { return }
            // Preserve a prepared winner if alternatives are unavailable; never clear a usable selected row.
            if !groups.isEmpty {
                retainEpisodeSources(groups, titleID: target.libraryId, videoID: target.videoId,
                                     resume: resume, owner: owner, refreshing: true)
            }
        }
    }

    /// Stream groups for the CURRENTLY playing episode / movie. Prefer the per-streamId set so a CW resume
    /// or an episode switch shows THIS episode's sources (not a stale or empty resident set), falling back
    /// to the bare resident groups for movies / before the per-id set has populated. This is what makes the
    /// in-player Sources button reliably appear on a Continue-Watching resume.
    private var currentSourceGroups: [CoreStreamSourceGroup] {
        guard downloadedPlayback == nil else { return [] }
        let target = pendingAdvance?.meta ?? curMeta
        if let meta = target, isEpisodePlaybackContext {
            if let panel = isolatedEpisodeSources[meta.videoId] {
                return panel.titleID == meta.libraryId && isolatedEpisodeSourceOwner?.isCurrent == true ? panel.groups : []
            }
            return core.streamGroups(forStreamId: meta.videoId)
        }
        if let id = target?.videoId {
            let scoped = core.streamGroups(forStreamId: id)
            if !scoped.isEmpty { return scoped }
        }
        return core.streamGroups()
    }

    private func canPickSource(_ stream: CoreStream) -> Bool {
        playableURL(for: stream) != nil ||
            (stream.needsMovieFile && !isEpisodePlaybackContext && curMeta?.type == "movie")
    }

    private func pickSource(_ stream: CoreStream, origin: SourceOrigin?) {
        if let url = playableURL(for: stream) {
            movieFiles.cancel()
            switchStream(to: stream, url: url, userInitiated: true, explicitPick: true,
                         addon: origin?.addon ?? addonName(for: stream), engineAddonBaseOverride: origin?.engineBase)
            return
        }
        guard let meta = curMeta, meta.type == "movie", !isEpisodePlaybackContext, pendingAdvance == nil else { return }
        guard let actual = SourceOrigin.current(for: stream, clicked: origin, groups: currentSourceGroups) else {
            if origin == nil { movieFiles.message = String(localized: "Choose the movie from Sources to confirm its provider.") }
            return
        }
        guard let attempt = movieFiles.begin(stream, movie: true, providerBase: actual.engineBase) else { return }
        let mount = sourceSwitchGeneration
        let current = curURL
        let revision = DebridKeys.shared.revision
        @MainActor func admitted() -> Bool {
            !playbackExited && !isEpisodePlaybackContext && pendingAdvance == nil &&
                sourceSwitchGeneration == mount && curURL == current && curMeta?.videoId == meta.videoId &&
                curMeta?.libraryId == meta.libraryId && revision == DebridKeys.shared.revision &&
                playbackMutationTarget.stillOwnsCurrentContext(core: core) &&
                SourceOrigin.current(for: stream, clicked: actual, groups: currentSourceGroups) != nil
        }
        Task { @MainActor in
            guard let selected = await movieFiles.resolve(attempt, current: admitted),
                  admitted(), movieFiles.admits(attempt), let url = playableURL(for: selected) else { return }
            switchStream(to: selected, url: url, userInitiated: true, explicitPick: true,
                         addon: actual.addon, engineAddonBaseOverride: actual.engineBase)
        }
    }

    private func playableURL(for stream: CoreStream) -> URL? {
        EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: nil,
            fallbackURL: stream.playableURL(isEpisode: isEpisodePlaybackContext)
        )
    }

    private func engineAddonBase(for stream: CoreStream,
                                 groups: [CoreStreamSourceGroup]? = nil) -> String? {
        WatchedRelease.engineBase(for: stream, groups: groups ?? currentSourceGroups,
                                  profile: ProfileStore.shared.activeID?.uuidString ?? "",
                                  selectedInstallation: mountedInstallation)
    }

    /// The add-on NAME that supplied `stream` - the app-owned identity `StreamRanking` matches a pin, the
    /// sticky record and the provider-health penalty on (`manifest.name`), as opposed to `engineAddonBase`'s
    /// base URL, which the engine uses for attribution. nil when the stream is not in the loaded groups
    /// (a pasted link, or a Continue-Watching resume whose sources have not arrived yet). Mirrors tvOS.
    private func addonName(for stream: CoreStream) -> String? {
        currentSourceGroups.first { $0.streams.contains(stream) }?.addon
    }

    /// True when more than one playable source is loaded for the current title / episode.
    private var hasAlternateSources: Bool {
        PlayerSourceAvailability.hasAlternates(currentSourceGroups, playable: { canPickSource($0) })
    }

    /// The stream currently on screen: the loaded source whose playable URL matches what mpv is playing.
    /// Drives the Playback Info panel's source-file rows (release / filename / size). Nil for a pasted
    /// direct link with no matching loaded source.
    private var currentStream: CoreStream? {
        curSourceStream ?? currentSourceGroups.flatMap(\.streams).first { playableURL(for: $0) == curURL }
    }

    /// A magnet link for the current torrent, rebuilt from its info hash plus the trackers the add-on
    /// supplied, so it can be copied and opened elsewhere. Nil for non-torrent streams (their loopback
    /// server URL is useless to paste). The plain "Copy stream link" still covers direct and debrid URLs.
    private var magnetLink: URL? {
        guard recordIsTorrent, let hash = currentStream?.infoHash, !hash.isEmpty else { return nil }
        var s = "magnet:?xt=urn:btih:\(hash)"
        if let name = curTitle.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed), !name.isEmpty {
            s += "&dn=\(name)"
        }
        for tr in (currentStream?.sources ?? []) where tr.hasPrefix("tracker:") || tr.contains("://") {
            let raw = tr.hasPrefix("tracker:") ? String(tr.dropFirst("tracker:".count)) : tr
            if let e = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) { s += "&tr=\(e)" }
        }
        return URL(string: s)
    }

    /// Every distinct playable link across all loaded sources for the current title / episode, in the
    /// engine's ranked order. Backs the "Copy all source links" menu action so the whole ranked list can
    /// be grabbed at once, de-duplicated so the same URL surfaced by two add-ons appears once.
    private var allSourceLinks: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for group in currentSourceGroups {
            for stream in group.streams {
                guard let link = playableURL(for: stream)?.absoluteString else { continue }
                if seen.insert(link).inserted { out.append(link) }
            }
        }
        return out
    }

    /// Whether "Copy all source links" is worth offering: stops at the second distinct link instead of
    /// building the whole de-duplicated list, which the dialog only needs once the action is tapped.
    private var hasMultipleSourceLinks: Bool {
        var first: String?
        for group in currentSourceGroups {
            for stream in group.streams {
                guard let link = playableURL(for: stream)?.absoluteString else { continue }
                if let first, first != link { return true }
                if first == nil { first = link }
            }
        }
        return false
    }

    /// More than one distinct resolution is available for the current title, so the Quality picker is worth
    /// showing (one tap to drop 4K -> 1080p -> 720p, or climb back up, at the current position).
    private var hasMultipleQualities: Bool {
        StreamRanking.hasMultipleResolutions(currentSourceGroups)
    }

    /// The file carries embedded chapter markers (more than the implicit single whole-file chapter), so the
    /// Chapters navigator is worth offering. The inventory is captured by the existing track/duration
    /// refresh, never synchronously re-read from libmpv for each chrome/body evaluation.
    private var hasChapters: Bool {
        guard let owner = currentChapterInventoryOwner else { return false }
        return chapterInventoryOwner == owner && chapterInventoryCount > 1
    }

    private var currentChapterInventoryOwner: PlayerChapterInventoryOwner? {
        guard let player = coordinator.player, let loadToken = player.activeLoadToken else { return nil }
        return PlayerChapterInventoryOwner(engine: ObjectIdentifier(player), loadToken: loadToken,
            itemGeneration: (player as? AVPlayerEngineController)?.currentItemGeneration,
            sourceGeneration: sourceSwitchGeneration)
    }

    /// Up to a capped number of loaded sources, grouped by add-on in their existing priority order, so
    /// switching is quick. The full (sometimes thousands-long) list stays on the detail page; capping
    /// keeps the panel light. Mirrors tvOS `sourceRows`.
    /// Session audio-language filter rows for the `.sources` panel, matching the tvOS/iOS source-picker
    /// chip (#204): an "Audio" header with "Auto" + the curated language list. Selecting a language sets
    /// `sessionAudioLanguages`, which re-ranks the list below so releases carrying that audio float up.
    private func audioLanguageFilterRows() -> [Row] {
        var rs: [Row] = [Row(label: String(localized: "Audio"), isHeader: true)]
        rs.append(Row(label: String(localized: "Auto"), selected: sessionAudioLanguages == nil) {
            sessionAudioLanguages = nil
        })
        for lang in TrackPreferences.commonLanguages {
            rs.append(Row(label: lang.label, selected: sessionAudioLanguages == [lang.id]) {
                sessionAudioLanguages = [lang.id]
            })
        }
        return rs
    }

    private func sourceRows() -> [Row] {
        let perAddon = 5
        let maxInPlayerSources = 60
        let groups = currentSourceGroups
        if groups.isEmpty { return [Row(label: "Loading sources…", isHeader: true)] }
        var rs: [Row] = []
        if StreamRanking.hasResolutionOption(groups) {
            rs.append(Row(label: "Quality", detail: "›",
                          accessibilityHint: "Choose a quality and keep the current playback position") {
                openPanel(.quality)
            })
        }
        rs.append(Row(label: "Audio", detail: "›",
                      accessibilityHint: "Filter sources by audio language") {
            openPanel(.sourceAudio)
        })
        rs.append(Row(label: "Sources", isHeader: true))
        let badgeStyle = PlayerSourceBadges.Style()
        var mounted = curSourceStream
        mounted?.mediaServerResumeID = nil // The resume token belongs only to the player copy.
        let profile = ProfileStore.shared.activeID?.uuidString ?? ""
        let selected = SourcePresentationPolicy.playerSelection(
            groups: groups.map { ($0.id, $0.streams) }, stream: mounted, url: curURL,
            eligible: { id in
                guard let mountedInstallation else { return true }
                return PlaybackInstallation.token(for: id, profile: profile) == mountedInstallation
            }, direct: { $0.url.flatMap(URL.init(string:)) }
        )
        var count = 0, groupCount = 0
        // Install the session audio-language filter as a task-local for the ranking reads only: #204 does
        // the same in SourceListModel's detached rank. `StreamRanking.score` -> `languageScore` reads
        // `TrackPreferences.current.audioLanguages` live at score time (StreamRanking.swift:561), so this
        // is what actually floats the chosen-audio release above a same-resolution foreign-audio one. Nil
        // (Auto) installs nothing and falls back to the persisted profile preference, exactly as tvOS/iOS.
        TrackPreferences.$audioLanguagesOverride.withValue(sessionAudioLanguages) {
            for group in groups {
                let best = group.streams.filter { canPickSource($0) }
                    .map { (stream: $0, rank: StreamRanking.score($0)) }
                    .sorted { $0.rank > $1.rank }
                    .prefix(perAddon)
                    .map(\.stream)
                guard !best.isEmpty, count < maxInPlayerSources else { continue }
                groupCount += 1
                let heading = SourceBadgeSample.title(group.addon, fallback: "Group \(groupCount)")
                rs.append(Row(label: heading, isHeader: true))
                for stream in best {
                    guard count < maxInPlayerSources else { continue }
                    count += 1
                    let info = StreamRanking.sourceRowDetail(stream)
                    let name = SourceBadgeSample.title(stream.name, fallback: "Source \(count)")
                    let facts = StreamRanking.displayedRowFacts(stream, debridCached: nil)
                    let badges = PlayerSourceBadges(style: badgeStyle, name: name, facts: facts, stream: stream,
                                                    summary: info.size.map { "\(info.tags) · \($0)" } ?? info.tags)
                    rs.append(Row(label: "\(info.tags)   \(name)", detail: info.size ?? "",
                                  selected: selected?.id == group.id && selected?.row == stream,
                                  accessibilityHint: "Switches at the current playback position", sourceBadges: badges) {
                        pickSource(stream, origin: SourceOrigin(id: group.id, addon: group.addon))
                    })
                }
            }
        }
        return rs
    }

    private func sourceLabel(_ s: CoreStream) -> String {
        SourcePresentationPolicy.label(name: s.name, description: s.description)
    }

    // MARK: - Track / panel actions

    private func adjustSubDelay(_ delta: Double) {
        bindSubtitleTiming()
        subtitleTiming.nudge(delta)
        VXProbe.log("subs", "subtitle timing step=\(String(format: "%+.1f", delta))s")
    }
    private func adjustAudioDelay(_ edit: PlayerAudioDelayControl, _ step: PlayerAudioDelayControl.Step) {
        guard !playbackExited, !castOwnsPlayback, acceptsPlayerCommand(withPanel: true),
              edit.issue(step, player: coordinator.player, viewer: playbackMutationTarget,
                         core: core, revision: audioDelayRevision) else { return }
        audioDelayRevision &+= 1
    }
    // In-player style tweaks also stick to the active profile (Settings does the same). The profile
    // capture is DEBOUNCED: pressing Bigger five times fast must not encode + persist the whole roster
    // five times on the main thread (the subtitle-settings lag), only once, 0.7s after the last press.
    @State private var stylePrefsSaveTask: Task<Void, Never>?
    private func schedulePlaybackPrefsSave() {
        stylePrefsSaveTask?.cancel()
        stylePrefsSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            ProfileStore.shared.capturePlayback()
        }
    }
    private func applySubtitleAppearance(_ menu: SubtitleAppearanceActions, _ action: SubtitleAppearanceActions.Action) {
        guard menu.perform(action) else { return }
        subtitleLookRevision &+= 1
        coordinator.player?.applySubtitleStyle()
    }
    private func setSubtitleFont(_ id: String) {
        subFont = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func setSubtitleSize(_ id: String) {
        subSize = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func adjustSubScale(_ direction: Int) {
        let next = SubtitleStyle.safeScale(subSizeScale) + Double(direction) * SubtitleStyle.sizeScaleStep
        let clamped = min(max(next, SubtitleStyle.sizeScaleRange.lowerBound), SubtitleStyle.sizeScaleRange.upperBound)
        subSizeScale = (clamped * 100).rounded() / 100
        coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func setSubtitleColor(_ id: String) {
        subColor = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func setSubtitleBrightness(_ id: String) {
        subBrightness = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func setSubtitleBackground(_ id: String) {
        subBackground = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }

    private var browserExpired: Bool {
        guard let menu = playerBrowser else { return false }
        return loadFailed || panel != .episodes || !mayBrowsePlayer ||
            !menu.matches(curMeta, episode: episodeSwitchGeneration, source: sourceSwitchGeneration)
    }

    private var mayBrowsePlayer: Bool {
        guard let meta = curMeta, !isTrailer, downloadedPlayback == nil, !watchPartySleepHold,
              !playbackExited && !effectivelyLive && !castOwnsPlayback && watchPartyPanelModel?.connected != true,
              PlayerBrowseMenu.viewerReady else { return false }
        return meta.usesSeriesLifecycle || (meta.type == "movie" && choosePlayerTitle != nil &&
            playbackQueueToken == nil && PlayerBrowseMenu.catalogID(for: meta) != nil)
    }

    @discardableResult
    private func openPlayerBrowser(refreshing: Bool = false) -> Bool {
        if refreshing && (playerBrowser == nil || browserExpired) { return false }
        guard mayBrowsePlayer, acceptsPlayerCommand(withPanel: refreshing), let meta = curMeta else { return false }
        let inventory = allEpisodeRefs
        let current = episodeIndex.flatMap { inventory.indices.contains($0) ? inventory[$0].id : nil } ?? meta.videoId
        func episode(_ ref: PlayerEpisodeRef) -> PlayerBrowsePolicy.Episode? {
            guard let number = ref.episode else { return nil }
            return .init(id: ref.id, season: ref.season ?? 1, number: number, thumbnail: ref.thumbnail,
                         overview: ref.overview, released: ReleaseAgenda.automaticEpisodeDate(ref.released))
        }
        let ordered = inventory.compactMap(episode)
        let rows = authoritativeSeriesEpisodes.map {
            PlayerBrowsePolicy.enriched(ordered, refreshed: $0.rows.compactMap(episode), launch: episodes.compactMap(episode))
        } ?? ordered
        guard !meta.usesSeriesLifecycle || !rows.isEmpty else { return false }
        guard let menu = PlayerBrowseMenu(meta: meta, rows: rows, current: current,
            viewer: playbackMutationTarget, account: account, episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration, remote: false,
            canOpenTitles: choosePlayerTitle != nil && playbackQueueToken == nil) else { return false }
        playerBrowser = menu
        hideTask?.cancel(); hideTask = nil
        panelRows = []
        panel = .episodes
        return true
    }

    private func closePlayerBrowser() {
        guard playerBrowser != nil else { return }
        playerBrowser = nil
        panel = nil
        scheduleHide()
    }

    private func activatePlayerCard(_ request: UUID, _ cell: PlayerBrowsePolicy.Cell) {
        guard panel == .episodes, playerBrowser?.id == request else { return }
        guard mayBrowsePlayer, acceptsPlayerCommand(withPanel: true),
              playerBrowser?.matches(curMeta, episode: episodeSwitchGeneration, source: sourceSwitchGeneration) == true
        else { closePlayerBrowser(); return }
        guard let pick = playerBrowser?.pick(cell) else { return }
        switch pick {
        case .current:
            closePlayerBrowser()
        case .episode(let target):
            guard episodeHasAired(target) else { return }
            guard allEpisodeRefs.contains(where: { $0.id == target }) else { return }
            closePlayerBrowser()
            goToEpisode(target)
        case .title(let destination):
            guard playbackQueueToken == nil, choosePlayerTitle?(destination) == true else { return }
            playerBrowser = nil
            leavePlayback()
        }
    }

    private func openPanel(_ p: Panel) {
        if panel?.isSourcePicker == true, panel != p { movieFiles.cancel() }
        playerBrowser = nil
        hideTask?.cancel(); hideTask = nil
        refreshTracks()
        if p == .info { infoRows = coordinator.player?.playbackStats() ?? [] }
        // Explicit opening retries only failed installed sources; successful (including empty) and
        // in-flight source/key receipts remain latched. Newly installed sources join independently.
        if p == .subtitles { fetchAddonSubtitles(retryFailures: true) }
        panelRows = rows(for: p)
        withAnimation(.easeInOut(duration: 0.15)) { panel = p }
    }
    private func close() {
        movieFiles.cancel()
        playerBrowser = nil
        refreshTask?.cancel()   // a debounced refresh keyed to the now-closing panel must not fire (#20)
        withAnimation(.easeInOut(duration: 0.15)) { panel = nil }
        scheduleHide()
    }

    /// The single, always-safe way to LEAVE the player. Cancels every in-flight recovery/hide task on
    /// the main actor, flushes a final progress tick, then hands control back to the presenter to tear
    /// the cover down - so a stuck load can never trap the user with a Task still spinning. Routed from
    /// the always-present pre-start close button, the error-overlay Back, and the top-bar chevron.
    @MainActor private func leavePlayback() {
        if downloadedPlayback != nil, playbackExited {
            guard ownsDownloadedPresentation?() == true else { return }
            exitPlayerFullScreenIfNeeded()
            onClose()
            return
        }
        invalidateWatchPartyOwner()
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        let exitingCastOwner = googleCast.state.owned
        let castExitReceipt: (position: Double, duration: Double)? = exitingCastOwner
            ? acceptedCastProgress.flatMap { receipt in
                guard receipt.owner == coordinator.player?.activeLoadToken, receipt.isCurrent(),
                      receipt.position.isFinite, receipt.position >= 0,
                      receipt.duration.isFinite, receipt.duration > 0 else { return nil }
                return (receipt.position, receipt.duration)
            } : nil
        if let receipt = castExitReceipt { currentTime = receipt.position; duration = receipt.duration }
        acceptedCastProgress = nil
        googleCast.retire()
        #else
        let exitingCastOwner = false
        let castExitReceipt: (position: Double, duration: Double)? = nil
        #endif
        invalidateSubtitlePresentationForReplacement()
        pendingAdvance?.debridRef?.nativeUsenetLease?.close()
        curDebridRef?.nativeUsenetLease?.close()
        // Preview time is temporary editor state, not the viewer's watch progress.
        // Restore it under the original owner before terminal/history/scrobble decisions.
        let exitingAetherPreview = !exitingCastOwner && isAetherEngineActive && skipDBPreviewing
            && skipDBPreviewOwner != nil && skipDBPreviewOwner == coordinator.player?.activeLoadToken
        if skipDBPreviewing { stopSkipDBPreview() }
        let exitLoadToken = coordinator.player?.activeLoadToken
        engineSurfaceTransfer = nil
        let assetSanityAccepted = assetSanityAttempt.isAccepted(owner: exitLoadToken)
        let historyDuration = automaticHistoryDuration(
            owner: exitLoadToken, castDurationSeconds: castExitReceipt?.duration)
        // The just-issued preview return has not landed yet; its last decoder witness still
        // describes temporary editor playback. Retain the previous durable resume on this exit.
        let exitPosition = exitingAetherPreview ? nil : (exitingCastOwner ? castExitReceipt?.position
            : admittedProgressPosition(currentTime, owner: exitLoadToken))
        let exitStopPosition = exitingAetherPreview ? nil : (exitingCastOwner ? castExitReceipt?.position
            : admittedStopPosition(currentTime, owner: exitLoadToken))
        cancelTerminalFinalityRefresh()
        cancelDirectResumeInventoryRefresh()
        subtitleTiming.endPlayback()   // writes a debounced hand timing at once and removes the load's subtitle files
        invalidateEpisodeWorkForExit()
        // Dismissing/rewinding Continue Watching requires proven completion, not
        // a provisional duration or a scrub target that happens to exceed 90%.
        if !persistenceBlockedForExit, assetSanityAccepted, !effectivelyLive,
           markedWatched, let historyDuration, historyDuration.isFinite, historyDuration > 0,
           let exitPosition, exitPosition.isFinite, exitPosition / historyDuration >= 0.9, let m = curMeta {
            if !m.usesSeriesLifecycle, terminalRewindGate.issueTerminalRewind() {
                core.finishedWatching(libraryId: m.libraryId, target: playbackMutationTarget)
            }
        }
        invalidateLocalTrickplayCapture()
        cancelAssetSanityObservationDeadline()
        hideTask?.cancel(); hideTask = nil; loadTimeout?.cancel(); autoRetryTask?.cancel(); idleWatchTask?.cancel()
        stallWatchdog?.cancel(); recoveryDeadline?.cancel(); skipFetchTask?.cancel()
        cancelPostFrameResumeSeekWatchdog()
        #if os(iOS) || os(macOS)
        avStartWatchdog?.cancel()
        avReplacementFirstFrameDeadlineTask?.cancel()
        avReplacementFirstFrameDeadlineTask = nil
        avReplacementFirstFrameOwner = nil
        avToMPVHandoffTask?.cancel()
        #endif
        if assetSanityAccepted, historyDuration != nil {
            scrubThumbnails.finishAndUploadIfNeeded(srcHeight: videoHeight)
        }
        if terminalRewindGate.permitsExitProgressFlush,
           assetSanityAccepted, !effectivelyLive, let historyDuration, historyDuration > 0, let exitPosition {
            reportProgress(exitPosition, acceptedOwner: exitLoadToken, castDurationSeconds: castExitReceipt?.duration)
        }
        // External sync (Trakt/SIMKL): scrobble STOP on a genuine user exit. Additive + fail-soft + gated +
        // once-latched inside the coordinator; a no-op with empty creds. Near the end this records the watch
        // (deduped against the 90%/EOF record); mid-title it saves a resume/pause point (live scrobble only).
        if !persistenceBlockedForExit, assetSanityAccepted, let historyDuration,
           !effectivelyLive, let m = curMeta, let exitStopPosition,
           skipTimeline.permitsHistory(at: exitStopPosition, duration: historyDuration, pending: skipTimingPending) {
            ScrobbleCoordinator.shared.playbackStopped(
                m, position: exitStopPosition, duration: historyDuration, sessionToken: playbackSessionID
            )
        }
        // Free the live torrent engine on a GENUINE user exit (this chokepoint, plus the terminal EOF
        // finishers), never in onDisappear: a SwiftUI teardown can fire onDisappear without the user leaving,
        // and tearing the engine down there would kill a live swarm mid-play. No-op for direct/debrid.
        if let hash = currentTorrentHash { closeTorrent(hash: hash) }
        // Wipe the configurable on-disk streaming cache for the title that just finished/closed, so a
        // completed movie or episode never leaves its buffer on disk (the owner's clear-on-finish
        // guardrail). No-op when the disk cache is off or empty. Genuine-exit path only; additive,
        // does not touch player teardown.
        DiskCacheSetting.clearCache()
        // If the player put the window into fullscreen, drop back to windowed browse on the way out (item 6).
        if let successor = downloadedSuccessor, let onDownloadedAdvance {
            downloadedSuccessor = nil
            coordinator.player?.stop()
            onDownloadedAdvance(successor) { exitPlayerFullScreenIfNeeded() }
        } else {
            exitPlayerFullScreenIfNeeded()
            onClose()
        }
    }

    #if os(macOS)
    /// The window hosting the player. The Mac player is rendered at the app window's root via
    /// MacRootPlayerOverlay, so the key window (falling back to the main window) is that window.
    private var macPlayerWindow: NSWindow? { NSApp.keyWindow ?? NSApp.mainWindow }

    /// Toggle native macOS fullscreen for the player window (item 5). Truly edge-to-edge: the window's
    /// content is already black + `.ignoresSafeArea()`, and MacRootPlayerOverlay paints a full-bleed black
    /// backdrop behind the player so no window background bleeds through at any edge in fullscreen.
    private func toggleMacFullScreen() {
        macPlayerWindow?.toggleFullScreen(nil)
    }

    /// Player-teardown vs fullscreen interplay (item 6). If the PLAYER put the window into native fullscreen
    /// (the app was NOT already fullscreen when the player opened), drop back out of fullscreen as the player
    /// closes, so the viewer lands in the normal windowed browse UI instead of a stranded fullscreen window
    /// whose only fullscreen affordance (the in-player toggle) just vanished with the player chrome. Because
    /// Esc / ⌘. is the `.cancelAction` close, this also makes Esc do the intuitive thing in a SINGLE press:
    /// it closes the player AND returns from fullscreen, so the close action and the native "Esc exits
    /// fullscreen" expectation stop fighting (chosen over a two-press Esc as the simplest correct behavior).
    /// If the app was ALREADY fullscreen when the player opened, that was the user's own browse choice, so we
    /// leave the window fullscreen. Called from the genuine-exit chokes (leavePlayback + the terminal EOF /
    /// auto-advance-out closes), never from onDisappear (a spurious SwiftUI teardown must not yank fullscreen
    /// mid-play, the same reason the torrent engine is not freed there). No-op on non-macOS.
    private func exitPlayerFullScreenIfNeeded() {
        guard !macWasFullScreenAtOpen,
              macPlayerWindow?.styleMask.contains(.fullScreen) == true else { return }
        macPlayerWindow?.toggleFullScreen(nil)
    }

    /// Keep `macIsFullScreen` in sync with the window so the toolbar glyph reflects the real state, whether
    /// fullscreen was toggled from our button, the shortcut, or the system green button / menu item.
    private func observeMacFullScreen() {
        // SwiftUI can fire onAppear twice with no intervening
        // onDisappear, and without this the second call would overwrite `macFullScreenObservers`, orphaning
        // the first observer pair for the process lifetime (they keep writing a defunct view's @State and
        // unobserveMacFullScreen can no longer remove them).
        guard macFullScreenObservers.isEmpty else { return }
        let window = macPlayerWindow
        let alreadyFullScreen = window?.styleMask.contains(.fullScreen) ?? false
        macIsFullScreen = alreadyFullScreen
        macWasFullScreenAtOpen = downloadedPlayback?.macWasFullScreenAtOpen ?? alreadyFullScreen
        let observationID = UUID()
        macFullScreenObservationID = observationID
        let windowID = window.map(ObjectIdentifier.init)
        let receive: @MainActor @Sendable (Bool) -> Void = { fullScreen in
            guard macFullScreenObservationID == observationID, !playbackExited else { return }
            macIsFullScreen = fullScreen
            // AppKit fullscreen re-hosts the backing on entry AND exit. Re-assert the current player's
            // EDR tags only while this original window observation is still installed; no second hop
            // can outlive the accepted observation and act on a replacement presentation.
            (coordinator.player as? MPVMetalViewController)?.resyncDynamicRangeForWindowChange()
        }
        let nc = NotificationCenter.default
        // Keep the original window filter. Only scalar identity and the owned receiver cross the
        // nonisolated NotificationCenter callback; no NSWindow/Notification is transferred to the turn.
        let enter = nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { note in
            let eventWindowID = (note.object as? NSWindow).map(ObjectIdentifier.init)
            guard windowID == nil || eventWindowID == windowID else { return }
            DispatchQueue.main.async { receive(true) }
        }
        let exit = nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { note in
            let eventWindowID = (note.object as? NSWindow).map(ObjectIdentifier.init)
            guard windowID == nil || eventWindowID == windowID else { return }
            DispatchQueue.main.async { receive(false) }
        }
        macFullScreenObservers = [enter, exit]
    }

    private func unobserveMacFullScreen() {
        macFullScreenObservationID = nil
        for token in macFullScreenObservers { NotificationCenter.default.removeObserver(token) }
        macFullScreenObservers = []
    }
    #else
    /// No native window fullscreen off macOS; the genuine-exit chokes call this unconditionally.
    private func exitPlayerFullScreenIfNeeded() {}
    #endif

    private func refreshTracks() {
        let tracks = coordinator.player?.audioAndSubtitleTracks()
        let audio = tracks?.audio ?? []
        let subtitles = tracks?.subtitles ?? []
        if audioTracks != audio {
            audioTracks = audio
            metadataRetry.audioTracksChanged()
        }
        if subtitleTracks != subtitles { subtitleTracks = subtitles }
        VXProbe.log("subs", "tracks loaded embedded=\(subtitleTracks.count) audio=\(audioTracks.count)")
    }
    private func refreshSoon() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            refreshTracks()
            if let p = panel { panelRows = rows(for: p) }
            if panel == .info { infoRows = coordinator.player?.playbackStats() ?? [] }
        }
    }

    /// Auto-pick the audio + subtitle track from the user's language preferences, once tracks are known.
    private func autoSelectTracks(applyAutomaticSelections: Bool = true) {
        let preferences = TrackPreferences.$audioLanguagesOverride.withValue(
            incomingEpisodeChoice?.audioLanguage.map { [$0] } ?? TrackPreferences.audioLanguagesOverride
        ) {
            TrackPreferences.current
        }
        let pick = TrackSelector.select(audio: audioTracks, subtitles: subtitleTracks, preferences: preferences)
        let remuxOwnsInitialAudio =
            (coordinator.player as? AVPlayerEngineController)?.isRemuxMounted == true
        let automaticAudio = TrackSelector.automaticAudioSelection(
            pick.audio,
            remuxOwnsInitialSelection: remuxOwnsInitialAudio)
        if let pendingAudioReapply {
            switch AppleTrackRecoveryPolicy.audioAction(
                choice: pendingAudioReapply, tracks: audioTracks, automaticID: automaticAudio
            ) {
            case .retain:
                break
            case let .reapply(id):
                issuedAudio = .init(owner: coordinator.player?.activeLoadToken,
                                    track: audioTracks.first { $0.id == id })
                self.pendingAudioReapply = nil
                coordinator.player?.setAudioTrack(id)
            case let .automatic(id):
                self.pendingAudioReapply = nil
                coordinator.player?.setAudioTrack(id)
            }
        } else if applyAutomaticSelections, let automaticAudio,
                  issuedAudio?.currentID(owner: coordinator.player?.activeLoadToken, tracks: audioTracks) == nil {
            pendingAutomaticAudioLanguage = audioTracks.first(where: { $0.id == automaticAudio })?.lang
            coordinator.player?.setAudioTrack(automaticAudio)
        }
        // Mandated check 8: an explicit in-session subtitle pick captured before an engine switch must SURVIVE
        // the switch. Re-apply it here instead of the preference-derived auto pick, which would otherwise
        // override an explicit Off / language choice on the fresh mount. Only fall back to TrackSelector when
        // there was no explicit pick.
        if userPickedSubtitle {
            if let choice = pendingSubtitleReapply {
                let pooledChoiceAvailable: Bool
                if case let .pooled(id) = choice,
                   let pooled = pooledSubs.first(where: { $0.id == id }) {
                    pooledChoiceAvailable = subtitleLoadingURL == nil
                        && communityContentKey == pooled.contentKey
                        && MoatConsent.contributeAndConsume
                        && VortXSyncManager.shared.isSignedIn
                } else {
                    pooledChoiceAvailable = false
                }
                switch AppleTrackRecoveryPolicy.subtitleAction(
                    choice: choice, tracks: subtitleTracks, pooledChoiceAvailable: pooledChoiceAvailable
                ) {
                case .retain:
                    break
                case let .selectEmbedded(id):
                    // The timing is reset to the track's own before it is selected, as for a viewer's pick.
                    noteEmbeddedSubtitleTiming(id)
                    coordinator.player?.setSubtitleTrack(id)
                    pendingSubtitleReapply = nil
                case .applyImmediately:
                    reapplySubtitleChoice(choice)
                    pendingSubtitleReapply = nil
                }
            }
            // else: an explicit pick with no snapshot to restore; leave the engine's current selection, never
            // auto-override it.
        } else if applyAutomaticSelections, !hasDownloadSubtitle {
            // Decided once, as the track list arrives and before the forward cache fills. The series memory (the
            // viewer's last explicit On/Off for this show) wins over the global policy; libmpv holds the chosen
            // track selected and only switches visibility, so a later On never reselects a demuxer stream.
            // A shown track's timing is reset before it is selected, so its first cue never carries an older delay.
            let decision = subtitleLoadDecision(preferences)
            if decision.visible { noteEmbeddedSubtitleTiming(decision.track) }
            coordinator.player?.applySubtitleDecision(track: decision.track, visible: decision.visible)
            DiagnosticsLog.log("subs", "load decision source=\(decision.source.rawValue) track=\(decision.track) visible=\(decision.visible) external=\(decision.external)")
        }
        let audioSelectionLog = remuxOwnsInitialAudio
            ? "preselected" : (automaticAudio.map(String.init) ?? "none")
        VXProbe.log("subs", "auto-select sub=\(pick.subtitle.map(String.init) ?? "none") audio=\(audioSelectionLog)")
        contributeContainerLanguagesIfNeeded()   // pool the file's REAL track langs (provenance "container")
        refreshSoon()
        // The container had no track in the preferred language chain (subs stayed off): try the add-on list.
        // Either completion point can land first (tracks vs the add-on fetch), so both call this; the guards
        // + the one-shot latch inside make the double call safe. No-op when userPickedSubtitle is set (an
        // explicit pick, incl. one just re-applied above, hard-stops the async add-on auto path).
        autoSelectAddonSubtitleIfNeeded()
    }

    /// Push a resume/progress position to the presenter, refusing to REGRESS the stored resume below a
    /// suppressed-resume floor. A DV-remux switch that starts at 0 (forward-only, the resume seek is dropped)
    /// keeps the real resume point only in `suppressedResumeFloor`; without this the periodic saves and the
    /// exit flush would overwrite the account resume with the restarted-low position. The floor clears once
    /// the playhead passes it (the viewer caught up) or on the next source/episode load.
    private func holdsSeekProgress(_ owner: PlayerLoadToken?) -> Bool {
        pendingMPVPreview.holds(owner) || pendingPlayerStep?.holdsProgress(for: owner) == true
    }

    private func admittedStopPosition(_ requested: Double, owner: PlayerLoadToken?) -> Double? {
        if holdsSeekProgress(owner) { return nil }
        guard isAetherEngineActive || (owner != nil && owner == aetherProgressOwner) else {
            return max(requested, suppressedResumeFloor ?? 0)
        }
        guard let position = admittedProgressPosition(requested, owner: owner),
              suppressedResumeFloor.map({ position >= $0 }) ?? true else { return nil }
        // A protected resume floor is not rendered progress and cannot imply a watched scrobble.
        return position
    }

    private func admittedProgressPosition(_ requested: Double, owner: PlayerLoadToken?) -> Double? {
        if holdsSeekProgress(owner) { return nil }
        guard isAetherEngineActive || (owner != nil && owner == aetherProgressOwner) else { return requested }
        guard isAetherEngineActive else { return nil }
        return coordinator.player?.admittedProgressPosition(requested, owner: owner)
    }

    private func reportProgress(
        _ position: Double,
        acceptedOwner: PlayerLoadToken? = nil,
        castDurationSeconds: Double? = nil
    ) {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned && castDurationSeconds == nil { return }
        #endif
        let integrityOwner = acceptedOwner ?? coordinator.player?.activeLoadToken
        guard assetSanityAttempt.isAccepted(owner: integrityOwner),
              let historyDuration = automaticHistoryDuration(
                owner: integrityOwner, castDurationSeconds: castDurationSeconds) else { return }
        guard let position = (castDurationSeconds != nil ? Optional(position) : admittedProgressPosition(position, owner: integrityOwner)),
              skipTimeline.permitsHistory(at: position, duration: historyDuration, pending: skipTimingPending) else { return }
        guard !hasUncommittedIssuedMedia, !persistenceBlockedForExit else { return }
        if let floor = suppressedResumeFloor {
            if position < floor { return }
            suppressedResumeFloor = nil
        }
        // The explicit file report below carries the edition witness. Sending TimeChanged first
        // would coalesce that report into a title-only progress tick.
        if engineWritesOpen, curSourceStream?.mediaServerResumeID == nil { onProgress(position, historyDuration, playbackMutationTarget) }
        saveAccountProgress(position, acceptedOwner: integrityOwner, castDurationSeconds: castDurationSeconds)
    }

    /// Persist a user-initiated seek (skip buttons, macOS arrow keys, slider commit) to the presenter, which
    /// writes it to BOTH the engine library and the account. Mirrors `reportProgress`' resume-floor guard for
    /// the onSeek lane (and the tvOS scrub-commit gate): a forward seek off the remux restart-at-0 must not
    /// overwrite the real account resume until the playhead has actually passed the floor. The floor clears
    /// once passed. Backward / non-suppressed seeks pass straight through.
    private func reportSeek(_ target: Double) {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        if googleCast.state.owned { return } // persist only the receiver's confirmed seek receipt
        #endif
        let owner = coordinator.player?.activeLoadToken
        if holdsSeekProgress(owner) { return }
        guard assetSanityAttempt.isAccepted(owner: owner),
              let historyDuration = automaticHistoryDuration(owner: owner) else { return }
        guard !hasUncommittedIssuedMedia, !persistenceBlockedForExit else { return }
        guard historyDuration > 0,
              skipTimeline.permitsHistory(at: target, duration: historyDuration, pending: skipTimingPending) else { return }
        if isAetherEngineActive {
            pendingAetherSeekProgressOwner = coordinator.player?.activeLoadToken
            return // the settled callback forces a save even for a backward seek
        }
        if let floor = suppressedResumeFloor {
            if target < floor { return }
            suppressedResumeFloor = nil
        }
        if engineWritesOpen, curSourceStream?.mediaServerResumeID == nil { onSeek(target, historyDuration, playbackMutationTarget) }
        lastReported = target
        saveAccountProgress(target)
    }

    /// Movies keep their historical engine-write behavior. Series writes require a confirmed explicit load
    /// whose video id matches the episode currently published by the first-frame identity commit.
    private var engineWritesOpen: Bool {
        guard isEpisodePlaybackContext else { return true }
        return EpisodePlaybackIdentity.engineWritesAllowed(
            boundVideoID: enginePlayerVideoId,
            displayedVideoID: curMeta?.videoId
        )
    }

    /// ACCOUNT-ATTRIBUTION FIX (binge advance): the account's Continue-Watching write happens HERE,
    /// keyed on `curMeta` (the episode actually playing at this event), not in the presenter closures.
    /// Every host used to close over the LAUNCH episode's `launch.meta` in onProgress/onSeek, so after
    /// an in-player `goToEpisode` advance the account save kept landing on the launch episode and the
    /// account CW position named the WRONG episode. `curMeta` is published at the new file's first
    /// frame (the binge-desync fix), so keying on it here attributes every save to the episode on
    /// screen. Mirrors tvOS `TVPlayerView.saveProgress` (already curMeta-keyed). Called only from the
    /// floor-guarded `reportProgress`/`reportSeek` chokepoints (+ the Restart lane, which reported
    /// directly), so WHEN a save fires is unchanged; only WHICH episode it names moved. No meta
    /// (trailer / paste-a-link / web shell) is a no-op, exactly like the old host-side meta guards.
    private func saveAccountProgress(
        _ position: Double,
        acceptedOwner: PlayerLoadToken? = nil,
        castDurationSeconds: Double? = nil
    ) {
        let integrityOwner = acceptedOwner ?? coordinator.player?.activeLoadToken
        guard assetSanityAttempt.isAccepted(owner: integrityOwner),
              let historyDuration = automaticHistoryDuration(
                owner: integrityOwner, castDurationSeconds: castDurationSeconds) else { return }
        guard let position = (castDurationSeconds != nil ? Optional(position) : admittedProgressPosition(position, owner: integrityOwner)),
              skipTimeline.permitsHistory(at: position, duration: historyDuration, pending: skipTimingPending) else { return }
        guard !hasUncommittedIssuedMedia, !persistenceBlockedForExit else { return }
        guard let m = curMeta else { return }
        let edition = ServerEditionPlayback.shared.progress(curSourceStream, route: curURL ?? url, meta: m,
            target: playbackMutationTarget, position: position, duration: historyDuration)
        Task { await account.saveProgress(for: m, positionSeconds: position, durationSeconds: historyDuration,
                                          target: playbackMutationTarget, edition: edition) }
    }

    /// Snapshot the viewer's CURRENT explicit subtitle selection so a following engine switch can re-apply it
    /// (mandated check 8). Off when no track is selected; otherwise an add-on / pooled external sub (matched
    /// back by language against the added set) or an embedded track (by lang/title).
    private var selectedAetherExternalSubtitle: (url: String, title: String, lang: String)? {
        #if VORTX_AETHER_ENGINE
        (coordinator.player as? AetherEngineController)?.currentExternalSubtitle
        #else
        nil
        #endif
    }
    private func captureSubtitleChoice() -> SubtitleChoice {
        if infusePreviewTracks.selected(in: coordinator.player) { return .off }
        let primaryID = coordinator.player.flatMap { $0.supportsSecondarySubtitles ? $0.primarySubtitleID : nil }
        let primary = subtitleTracks.first { track in
            track.isSelectable && (primaryID.map { $0 >= 0 && track.id == $0 } ?? track.selected)
        }
        // The raw file may already be visible before alignment adds its URL to the completed list.
        let series = seriesSubtitleMemoryKey
        if let primary, let series, let player = coordinator.player,
           let file = mountedForcedFiles.forcedFile(track: primary.id, series: series, player: player) {
            return .external(url: file.identity.absoluteString, title: primary.title, lang: file.language)
        }
        if let selected = selectedAetherExternalSubtitle {
            if let pooled = pooledSubs.first(where: { $0.url.absoluteString == selected.url }) { return .pooled(id: pooled.id) }
            return .external(url: selected.url, title: selected.title, lang: selected.lang)
        }
        if let aligned = coordinator.player?.alignedExternalSubtitle {
            return .external(url: aligned.url, title: aligned.title, lang: aligned.lang)
        }
        guard let sel = primary else { return .off }
        let selLang = sel.lang.lowercased()
        // A completed forced file in this series is eligible only through the exact mount above.
        if let ext = addonSubs.first(where: {
            addedSubURLs.contains($0.url) && $0.lang.lowercased() == selLang &&
                (series == nil || !AutomaticCaptionChoice.isForced($0.releaseName, explicit: $0.forced))
        }) {
            return .external(url: ext.url, title: ext.displayTitle, lang: ext.lang)
        }
        if let p = pooledSubs.first(where: { addedPooledIDs.contains($0.id) && $0.lang.lowercased() == selLang }) {
            return .pooled(id: p.id)
        }
        return .embedded(lang: sel.lang, title: sel.title)
    }

    private func captureSelectedAudioChoice() -> PlayerRecoveryAudioChoice? {
        if let pendingAudioReapply { return pendingAudioReapply }
        guard let selected = audioTracks.first(where: { $0.selected && $0.isSelectable }) else { return nil }
        return PlayerRecoveryAudioChoice(language: selected.lang, title: selected.title)
    }

    /// Re-apply a captured subtitle choice on the NEW engine after a switch. Track id spaces differ per engine,
    /// so an embedded pick matches by lang/title (Off if it can't be found, never a different auto pick), and
    /// an external / pooled pick is re-added by URL / pool id (both engines auto-select the added track). Off and
    /// an embedded pick reach the timing coordinator before the player selects, as a viewer's pick does.
    private func reapplySubtitleChoice(_ choice: SubtitleChoice) {
        switch choice {
        case .off:
            noteEmbeddedSubtitleTiming(-1)
            coordinator.player?.setSubtitleTrack(-1)
        case let .embedded(lang, title):
            let l = lang.lowercased(), t = title.lowercased()
            let match = subtitleTracks.first {
                $0.isSelectable
                    && $0.lang.lowercased() == l
                    && $0.title.lowercased() == t
            } ?? subtitleTracks.first {
                $0.isSelectable && $0.lang.lowercased() == l
            }
            let id = match?.id ?? -1
            noteEmbeddedSubtitleTiming(id)
            coordinator.player?.setSubtitleTrack(id)
        case let .external(urlStr, _, _):
            if let file = subtitleLoadDecision(TrackPreferences.current).forcedFile {
                // A new mount can reuse a download URL for another role or installation. Let the
                // current inventory restore this series choice, even if its listing arrives later.
                coordinator.player?.applySubtitleDecision(track: -1, visible: false)
                if file.installation != nil {
                    userPickedSubtitle = false
                    autoAddonSubTried = false
                }
                return
            }
            // Re-enter the installed-source guarded-byte route, so the timing coordinator mounts it again.
            if let source = addonSubs.first(where: { $0.url == urlStr }) {
                selectAddonSubtitle(source)
            } else {
                bindSubtitleTiming()
                subtitleTiming.subtitleEnded()
            }
        case let .pooled(id):
            if let sub = pooledSubs.first(where: { $0.id == id }) { selectPooledSubtitle(sub, auto: true) }
        }
        VXProbe.log("subs", "re-applied explicit pick across engine switch")
    }

    /// Contribute the file's REAL audio + subtitle track languages to the community language index with
    /// provenance "container" -- the strongest signal, since these come from libmpv's own track list rather
    /// than a parsed release name. Fires once per session on every play (incl. Continue-Watching / card
    /// resumes that never open the detail view). Resolves a `tmdb:` library id to its `tt` id first so
    /// tmdb-only titles are not dropped (the same gap the trickplay identity fix closed). Fail-soft: an
    /// unresolvable tmdb id contributes nothing. Gated + consent-open inside `LanguageIndexClient.contribute`.
    private func contributeContainerLanguagesIfNeeded() {
        guard downloadSubtitleSession == nil, !langContributeDone, LanguageIndexClient.isEnabled else { return }
        let audio = audioTracks.map { $0.lang }.filter { !$0.isEmpty }
        let subs = subtitleTracks.map { $0.lang }.filter { !$0.isEmpty }
        guard !audio.isEmpty || !subs.isEmpty else { return }   // nothing container-derived to say
        langContributeDone = true

        // A tmdb-backed play carries a `tmdb:` library id. communityContentKey is now tmdb-safe, but it only
        // reads the resolver CACHE and returns nil on a miss. The language index wants the strongest signal even
        // for a title seen for the first time, so resolve tmdb -> tt HERE (cache, then network) and only fall
        // through to the direct communityContentKey for real tt / other ids.
        if let m = curMeta, !effectivelyLive, m.libraryId.lowercased().hasPrefix("tmdb:") {
            let rawId = m.libraryId
            let season = m.season, episode = m.episode
            Task.detached(priority: .utility) {
                let tt: String?
                if let cached = CommunityTrickplay.cachedIMDbID(for: rawId) {
                    tt = cached
                } else {
                    tt = await CommunityTrickplay.resolveIMDbID(rawId: rawId, seriesHint: season != nil)
                }
                guard let tt, let contentKey = SubtitleReleaseFingerprint.contentKey(imdbId: tt, season: season, episode: episode) else { return }
                await LanguageIndexClient.contribute(contentKey: contentKey, audioLangs: audio,
                                                     subLangs: subs, provenance: "container")
            }
            return
        }
        if let contentKey = communityContentKey {
            Task.detached(priority: .utility) {
                await LanguageIndexClient.contribute(contentKey: contentKey, audioLangs: audio,
                                                     subLangs: subs, provenance: "container")
            }
            return
        }
        langContributeDone = false   // no resolvable id yet; allow a later retry once tracks/meta firm up
    }

    // MARK: - Control visibility

    /// A tap toggles the controls. While the controls are visible (or a panel is open) the auto-hide
    /// timer keeps them up; showing them re-arms the timer. Mirrors tvOS's "show on input, hide on a
    /// fresh deadline" approach, fixing the unreliable show/hide.
    private func toggleControls() {
        noteInteraction()            // a tap is presence: re-arm the "Still watching?" idle guard
        if panel != nil { return }   // a tap behind an open panel shouldn't flip the bar; the scrim handles dismissal
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible { scheduleHide() } else { hideTask?.cancel(); hideTask = nil }
    }

    // MARK: - Player Lock (touch-lock)

    /// Engage the lock from the top bar: chrome drops immediately, the auto-hide timer stands down, and
    /// a brief unlock-chip flash teaches where the exit is.
    private func engageLock() {
        hideTask?.cancel(); hideTask = nil
        withAnimation(.easeInOut(duration: 0.2)) {
            isLocked = true
            controlsVisible = false
        }
        revealUnlockChip()
    }

    /// A tap on the locked video: flash the unlock chip for a few seconds instead of toggling controls.
    private func revealUnlockChip() {
        withAnimation(.easeInOut(duration: 0.2)) { unlockChipVisible = true }
        unlockChipHideTask?.cancel()
        unlockChipHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.3)) { unlockChipVisible = false }
        }
    }

    /// Unlock: restore the chrome exactly as a normal tap-to-show would (visible now, auto-hide re-armed).
    private func unlock() {
        unlockChipHideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            isLocked = false
            unlockChipVisible = false
            controlsVisible = true
        }
        scheduleHide()
    }
    /// Engine lifecycle changes do not count as viewer presence. They only resume a visible bar's
    /// deadline once its first frame arrives or the last interaction/paused/dialog hold ends.
    private var controlsAutoHideEligible: Bool {
        hasStartedPlaying && !isPaused && !scrubbing && !editingVolume && panel == nil &&
        !touchOptionsVisible && !skipEditActive && !isLocked && !loadFailed && !playbackExited &&
        !showExternalChooser && !showShare && grabbedFrame == nil &&
        !externalLinkDead && !subtitleLoadFailed && !stillWatchingPrompt
    }

    private func refreshControlsAutoHide() {
        hideTask?.cancel(); hideTask = nil
        guard controlsVisible, controlsAutoHideEligible else { return }
        controlsHideClock.deadline = ProcessInfo.processInfo.systemUptime + Self.controlsAutoHideSeconds
        startControlsHideIfNeeded()
    }

    private func setVolumeEditing(_ editing: Bool) {
        editingVolume = editing
        if editing {
            hideTask?.cancel(); hideTask = nil
        } else {
            scheduleHide()
        }
    }

    private func scheduleHide() {
        noteInteraction()            // actual input re-arms the idle guard; engine changes do not
        guard !isLocked, !playbackExited else { return }
        controlsVisible = true
        controlsHideClock.deadline = ProcessInfo.processInfo.systemUptime + Self.controlsAutoHideSeconds
        startControlsHideIfNeeded()
    }

    private func macPointerMoved() {
        guard !isLocked, !playbackExited else { return }
        let now = ProcessInfo.processInfo.systemUptime
        controlsHideClock.deadline = now + Self.controlsAutoHideSeconds
        if !controlsVisible { controlsVisible = true }
        // Presence affects the parent's idle guard; sample it at most once a second, while every
        // pointer event extends the non-observed hide deadline without causing a body refresh.
        if now - controlsHideClock.lastPointerPresence >= 1 {
            controlsHideClock.lastPointerPresence = now
            noteInteraction()
        }
        startControlsHideIfNeeded()
    }

    /// Mouse movement only extends a deadline: one sleeper owns a visible bar instead of creating
    /// a task for every pointer event. Cancellation is checked before an old sleeper can touch state.
    private func startControlsHideIfNeeded() {
        guard hideTask == nil, controlsVisible, controlsAutoHideEligible else { return }
        hideTask = Task { @MainActor in
            while !Task.isCancelled {
                let remaining = max(0, controlsHideClock.deadline - ProcessInfo.processInfo.systemUptime)
                if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
                guard !Task.isCancelled else { return }
                guard controlsAutoHideEligible else { hideTask = nil; return }
                if ProcessInfo.processInfo.systemUptime < controlsHideClock.deadline { continue }
                withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
                #if os(macOS)
                MacPlayerPointer.hideWithChrome()
                #endif
                hideTask = nil
                return
            }
        }
    }

    // MARK: - "Still watching?" idle guard

    /// Record any user interaction: push the idle deadline out and clear the auto-advance streak, so an
    /// actively-attended session never trips the prompt. Cheap (a Date write); safe from every control path.
    private func noteInteraction() {
        idleDeadline = Date().addingTimeInterval(Self.idleWatchTimeout)
        consecutiveAutoAdvances = 0
        PlaybackTitleQueue.shared.noteInteraction(playbackQueueToken)
    }

    /// Start the single idle-watch poll. One long-lived loop (not a per-interaction Task) re-checks the
    /// deadline every 15s; interactions just move the deadline. Cancelled in onDisappear / leavePlayback.
    private func startIdleWatch() {
        idleWatchTask?.cancel()
        idleDeadline = Date().addingTimeInterval(Self.idleWatchTimeout)
        idleWatchTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                maybePromptStillWatching()
            }
        }
    }

    /// Fire the timed prompt iff the session looks unattended AND is actually playing. Never interrupts a
    /// paused / buffering / panel / failed / scrubbing session (those are not "running all night", and a
    /// modal there is just noise); each is re-checked on the next poll tick.
    private func maybePromptStillWatching() {
        guard stillWatchingPromptEnabled else { return }   // disabled: never interrupt an idle session
        guard hasStartedPlaying, !stillWatchingPrompt else { return }
        guard !isPaused, panel == nil, !scrubbing, !buffering, !loadFailed, !skipEditActive else { return }
        guard Date() >= idleDeadline else { return }
        presentStillWatching()
    }

    /// Pause playback (unless we are at an episode boundary, where the file has already ended) and raise the
    /// modal. `pendingNext` is the episode to roll to if the viewer taps Continue at a binge boundary.
    private func presentStillWatching(pendingNext: String? = nil) {
        guard !stillWatchingPrompt else { return }
        // This device must stay paused even if the host keeps playing.
        if watchPartyPanelModel != nil { invalidateWatchPartyOwner() }
        pendingStillWatchingEpisodeId = pendingNext
        // Always pause whatever is on screen so the prompt never plays over a running video (a boundary whose
        // file already ended pauses a no-op; a next episode that already began is stopped). Continue resumes.
        if !isPaused { viewerPause() }
        hideTask?.cancel(); hideTask = nil
        withAnimation(.easeInOut(duration: 0.2)) { stillWatchingPrompt = true }
    }

    /// "Continue": re-arm the guard, then resume -- either roll to the pending next episode (binge boundary)
    /// or un-pause the current title.
    private func finishDownloadedEpisode(confirmed: AppleDownloadedPlayback? = nil, eligibleEOF: Bool = false) {
        guard confirmed != nil || !downloadedBoundaryConsumed else { return }
        guard confirmed != nil || eligibleEOF else {
            leavePlayback()
            return
        }
        downloadedBoundaryConsumed = true
        guard let downloadedPlayback, !playbackExited,
              let meta = curMeta, meta == downloadedPlayback.record.playbackMeta,
              downloadProfileID == ProfileStore.shared.activeID,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else {
            leavePlayback()
            return
        }
        let next: AppleDownloadedPlayback?
        if let confirmed, confirmed.isSeasonRollover {
            next = confirmed.revalidated()
        } else {
            next = DownloadStore.shared.nextPlayableDownload(after: downloadedPlayback.record)
        }
        guard var successor = next, onDownloadedAdvance != nil else {
            leavePlayback()
            return
        }
        if confirmed == nil {
            consecutiveAutoAdvances += 1
            if stillWatchingPromptEnabled, consecutiveAutoAdvances >= max(1, stillWatchingAfterEpisodes) {
                pendingDownloadedAdvance = successor
                presentStillWatching()
                return
            }
        }
        successor.consecutiveAutoAdvances = consecutiveAutoAdvances
        #if os(macOS)
        successor.macWasFullScreenAtOpen = macWasFullScreenAtOpen
        #endif
        downloadedSuccessor = successor
        leavePlayback()
    }

    private func continueStillWatching() {
        withAnimation(.easeInOut(duration: 0.2)) { stillWatchingPrompt = false }
        let next = pendingStillWatchingEpisodeId
        pendingStillWatchingEpisodeId = nil
        noteInteraction()
        if let pending = pendingDownloadedAdvance {
            pendingDownloadedAdvance = nil
            finishDownloadedEpisode(confirmed: pending)
            return
        }
        if pendingStillWatchingQueue {
            pendingStillWatchingQueue = false
            if let meta = curMeta, PlaybackTitleQueue.shared.completed(playbackQueueToken, meta: meta) {
                leavePlayback()
            }
            return
        }
        if let next {
            goToEpisode(next, autoAdvance: true)
        } else {
            viewerPlay()
            scheduleHide()
        }
    }

    /// "Stop": leave the player entirely (mirrors the transport Close).
    private func stopStillWatching() {
        stillWatchingPrompt = false
        pendingStillWatchingEpisodeId = nil
        pendingStillWatchingQueue = false
        pendingDownloadedAdvance = nil
        leavePlayback()
    }

    private func speedLabel(_ s: Double) -> String { s == s.rounded() ? "\(Int(s))×" : String(format: "%g×", s) }

    private var playbackQueueRows: [Row] {
        let queue = PlaybackTitleQueue.shared
        var rows: [Row] = []
        if let meta = curMeta, let candidate = PlaybackTitleQueuePolicy.Candidate(
            contentID: meta.libraryId, type: meta.type, title: meta.name,
            videoIDHint: meta.type == "series" ? meta.videoId : nil,
            episodeLabel: meta.season.flatMap { season in meta.episode.map { "S\(season)E\($0)" } }
        ) {
            rows.append(Row(label: "Play this item next") { _ = queue.enqueue(candidate, placement: .next) })
            rows.append(Row(label: "Add this item to end") { _ = queue.enqueue(candidate, placement: .last) })
        }
        if let meta = curMeta, queue.ownsActive(playbackQueueToken, meta: meta), !queue.upcoming.isEmpty {
            rows.append(Row(label: "Play next queued title now") {
                if queue.nextManually(playbackQueueToken) { leavePlayback() }
            })
        } else if queue.canStart {
            rows.append(Row(label: "Start queued titles now") {
                if queue.requestNext() { leavePlayback() }
            })
        }
        rows.append(Row(label: "Up next · \(queue.upcoming.count)", isHeader: true))
        rows += queue.upcoming.map { entry in
            Row(label: entry.candidate.title, detail: entry.candidate.episodeLabel ?? "›") {
                openPanel(.queueItem(entry.id))
            }
        }
        if !queue.upcoming.isEmpty { rows.append(Row(label: "Clear upcoming titles") { queue.clearUpcoming() }) }
        return rows
    }

    private func timeString(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let total = Int(t), h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

#if !os(tvOS)
private extension View {
    func skipDBTooltip(_ text: String) -> some View {
        modifier(PlayerScreen.SkipDBHoverTooltip(text: text))
    }
}
#endif

#if os(iOS) || os(macOS)
private extension AirPlayVideoPolicy.Output {
    var label: LocalizedStringKey {
        switch self {
        case .local: "Video on this device"
        case .audioOnly: "AirPlay audio only"
        case .mirrored: "Screen mirroring"
        case .captured: "Screen recording or mirroring"
        case .externalVideo: "Video on external display"
        case .restricted: "This display can’t show protected video. Choose another display or play on this device."
        }
    }

    @MainActor static func current(_ player: AVPlayer?, mirrored: Bool = false,
                                   audio: Bool = false, captured: Bool = false) -> Self {
        AirPlayVideoPolicy.output(
            videoReady: player?.allowsExternalPlayback == true && player?.currentItem?.status == .readyToPlay,
            externalPlayback: player?.isExternalPlaybackActive == true,
            protectionBlocked: player?.currentItem != nil && player?.isOutputObscuredDueToInsufficientExternalProtection == true,
            mirrored: mirrored, airPlayAudio: audio, captured: captured)
    }
}

/// Read display and sound routing only while the options panel is visible, on all engines.
/// A route change must never start a new player, move the clock or send a media address.
private struct AirPlayOutputStatus: View {
    let player: AVPlayer?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let display = displayState
            let output = AirPlayVideoPolicy.Output.current(player, mirrored: display.mirrored,
                                                           audio: airPlayAudio, captured: display.captured)
            Text(output.label).font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Playback output")
                .accessibilityValue(Text(output.label))
        }
    }

    #if os(iOS)
    private var airPlayAudio: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    private var displayState: (mirrored: Bool, captured: Bool) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive && $0.keyWindow != nil }
        guard scenes.count == 1, let local = scenes.first else { return (false, false) }
        // With no second scene, capture can mean either recording or a passive mirror.
        let mirror = UIApplication.shared.openSessions.contains {
            ($0.scene as? UIWindowScene)?.screen.mirrored === local.screen
        }
        if #available(iOS 17, *) {
            return (mirror, local.traitCollection.sceneCaptureState == .active)
        }
        return (mirror, local.screen.isCaptured)
    }
    #else
    private var displayState: (mirrored: Bool, captured: Bool) {
        guard let screen = NSApp.mainWindow?.screen ?? NSApp.keyWindow?.screen,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return (false, false) }
        return (CGDisplayIsInMirrorSet(id.uint32Value) != 0, false)
    }

    private var airPlayAudio: Bool {
        func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                  uid: UnsafeRawPointer? = nil) -> UInt32? {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let count = uid == nil ? 0 : UInt32(MemoryLayout<CFString>.size)
            guard AudioObjectGetPropertyData(object, &address, count, uid, &size, &value) == noErr else { return nil }
            return value
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        let device: AudioDeviceID?
        if let selected = player?.audioOutputDeviceUniqueID {
            var uid = selected as CFString
            device = withUnsafePointer(to: &uid) { read(system, kAudioHardwarePropertyTranslateUIDToDevice, uid: $0) }
        } else {
            device = read(system, kAudioHardwarePropertyDefaultOutputDevice)
        }
        guard let device, device != kAudioObjectUnknown else { return false }
        return read(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeAirPlay
    }
    #endif
}

/// Never obscure a local or mirrored picture with the full-screen external-video message.
private struct AirPlayVideoOverlay: View {
    let player: AVPlayer
    let item: AVPlayerItem
    @State private var output: AirPlayVideoPolicy.Output = .local

    var body: some View {
        let visible = output == .externalVideo || output == .restricted
        VStack(spacing: 8) {
            Image(systemName: output == .restricted ? "exclamationmark.triangle" : "airplayvideo")
                .font(.largeTitle).accessibilityHidden(true)
            Text(output.label).font(.headline).multilineTextAlignment(.center)
        }
        .padding()
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(!visible)
        .onReceive(player.publisher(for: \.isExternalPlaybackActive)
            .combineLatest(player.publisher(for: \.allowsExternalPlayback),
                           player.publisher(for: \.isOutputObscuredDueToInsufficientExternalProtection),
                           item.publisher(for: \.status))
            .receive(on: DispatchQueue.main)) { _ in
                output = player.currentItem === item ? .current(player) : .local
            }
    }
}
#endif

#if os(macOS)
private struct MacAirPlayRoutePicker: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.isRoutePickerButtonBordered = false
        picker.player = player
        return picker
    }

    func updateNSView(_ picker: AVRoutePickerView, context: Context) {
        if picker.player !== player { picker.player = player }
    }

    static func dismantleNSView(_ picker: AVRoutePickerView, coordinator: ()) {
        picker.player = nil
    }
}
#endif

#if os(iOS)
struct AirPlayRoutePickerButton: View {
    var video = true

    var body: some View {
        AirPlayPickerRepresentable(video: video)
            .frame(width: 44, height: 44)
            // Keep AVRoutePickerView as the native interaction surface, but give its clear wrapper the
            // same player-owned glass face as sibling controls. The material is clipped to the Circle;
            // the route picker behavior and VoiceOver label remain native.
            .playerControlSurface(in: Circle())
            .accessibilityLabel(video ? "AirPlay video and audio" : "AirPlay audio")
    }
}

private struct AirPlayPickerRepresentable: UIViewRepresentable {
    let video: Bool

    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.prioritizesVideoDevices = video
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.prioritizesVideoDevices = video
    }
}
#endif

private extension View {
    /// Mac: the window buttons show and hide with the player's controls (MacPlayerHost.chromeVisible).
    @ViewBuilder func macPlayerChromeVisible(_ visible: Bool) -> some View {
        #if os(macOS)
        self.onAppear { MacPlayerHost.shared.chromeVisible = visible }
            .onChange(of: visible) { _, now in MacPlayerHost.shared.chromeVisible = now }
        #else
        self
        #endif
    }
}
