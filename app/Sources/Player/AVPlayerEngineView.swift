#if os(iOS) || os(tvOS) || os(macOS)
import SwiftUI
import AVKit
import AVFoundation

struct CaptionTransportHeight: EnvironmentKey, PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension EnvironmentValues {
    var captionTransportHeight: CGFloat {
        get { self[CaptionTransportHeight.self] }
        set { self[CaptionTransportHeight.self] = newValue }
    }
}

/// SwiftUI surface that renders an `AVPlayerEngineController` into an `AVPlayerLayer` and wires it to the
/// SHARED `MPVMetalPlayerView.Coordinator`, so the full PlayerScreen chrome drives AVPlayer exactly as it
/// drives the libmpv controller. The mirror of `MPVMetalPlayerView` for the AVFoundation engine: same fluent
/// builders (`play`/`live`/`onPropertyChange`/`onTap`) and the same Coordinator, so PlayerScreen can mount
/// either interchangeably under one overlay.
///
/// iOS + macOS + tvOS (#46, #76): all three reuse the platform chrome over this AVPlayer surface for true
/// Dolby Vision and the "Prefer AVPlayer" override. tvOS mounts this from `TVPlayerView.playerSurface` (the
/// same place it mounts libmpv), so the existing control bar / scrubber / panels drive AVPlayer unchanged;
/// remote input stays on `TVPlayerView`'s UIKit `RemoteCatcher`, never a focusable SwiftUI overlay.
struct AVPlayerEngineView: PlatformViewRepresentable {
    @ObservedObject var coordinator: MPVMetalPlayerView.Coordinator
    private var resumeOriginSeconds = 0.0
    private var startsPaused = false
    private var localOnly = false
    private var initialAudioLanguages: (@MainActor () -> [String])?

    func initialAudio(_ read: @escaping @MainActor () -> [String]) -> Self {
        var copy = self
        copy.initialAudioLanguages = read
        return copy
    }

    func localPlaybackOnly(_ enabled: Bool) -> Self {
        var copy = self
        copy.localOnly = enabled
        return copy
    }

    init(coordinator: MPVMetalPlayerView.Coordinator) {
        self.coordinator = coordinator
    }

    /// `isDolbyVision` mirrors MPVMetalPlayerView.play: the launching stream's DV flag, copied onto the
    /// engine before the initial loadFile so the Apple TV display-mode switch fires for the FIRST mount too
    /// (source switches go through loadIntoPlayer, which sets `contentIsDolbyVision` on the live engine).
    func play(_ url: URL, headers: [String: String]? = nil, isDolbyVision: Bool = false) -> Self {
        coordinator.playUrl = url
        coordinator.playHeaders = headers
        coordinator.contentIsDolbyVision = isDolbyVision
        return self
    }
    func live(_ live: Bool) -> Self { coordinator.playLive = live; return self }
    /// Opt-in transport carry for a replacement surface; ordinary mounts still autoplay.
    func initiallyPaused(_ paused: Bool) -> Self {
        var copy = self
        copy.startsPaused = paused
        return copy
    }
    /// Configure the source-timeline origin before the initial synchronous `loadFile` in `makeHostView`.
    /// A later SwiftUI `onAppear` is too late: by then a remux mount has already consumed its one-shot origin.
    func resumeOrigin(_ seconds: Double?) -> Self {
        var copy = self
        copy.resumeOriginSeconds = seconds ?? 0
        return copy
    }
    func onPropertyChange(_ handler: @escaping (any PlayerEngine, String, Any?, PlayerLoadToken) -> Void) -> Self {
        coordinator.onPropertyChange = handler
        return self
    }
    func onPropertyChange(_ handler: @escaping (any PlayerEngine, String, Any?) -> Void) -> Self {
        coordinator.onPropertyChange = { engine, name, data, _ in handler(engine, name, data) }
        return self
    }
    func onTap(_ handler: @escaping () -> Void) -> Self { coordinator.onTap = handler; return self }

    // Bind the representable's Coordinator associatedtype to the shared Coordinator (returns the passed-in
    // one, mirroring MPVMetalPlayerView), so dismantle's `coordinator:` parameter type lines up.
    func makeCoordinator() -> MPVMetalPlayerView.Coordinator { coordinator }

    /// Shared host-view construction for both platforms (the host views below both expose `playerLayer` +
    /// `engine`): build the engine, bind it to the shared Coordinator, and hand it the layer.
    private func makeHostView() -> AVPlayerLayerHostView {
        let view = AVPlayerLayerHostView()
        let engine = AVPlayerEngineController()
        engine.localPlaybackOnly = localOnly
        engine.playDelegate = coordinator
        coordinator.player = engine            // weak; the host view below retains the engine
        view.engine = engine
        view.playerLayer.player = engine.player
        engine.attachLayer(view.playerLayer)   // binds video gravity + PiP to this exact layer
        engine.attachSubtitleOverlay(view.subtitleOverlay)   // draw external srt/vtt subs above the video
        engine.contentIsDolbyVision = coordinator.contentIsDolbyVision   // BEFORE loadFile (pre-attach DV switch)
        if let url = coordinator.playUrl {
            coordinator.prepareNativeLoad(url, lease: coordinator.nativePlaybackLease, on: engine)
            engine.configureResumeOrigin(seconds: resumeOriginSeconds)
            engine.nextAudioLanguages = initialAudioLanguages?()
            engine.loadFile(url, headers: coordinator.playHeaders, live: coordinator.playLive)
            if startsPaused { engine.pause() }
        }
        return view
    }

    #if os(macOS)
    func makeNSView(context: Context) -> AVPlayerLayerHostView { makeHostView() }
    func updateNSView(_ view: AVPlayerLayerHostView, context: Context) {
        view.subtitleOverlay.setControlsHeight(context.environment.captionTransportHeight)
    }
    static func dismantleNSView(_ view: AVPlayerLayerHostView, coordinator: MPVMetalPlayerView.Coordinator) {
        view.engine?.stop(); view.engine = nil
    }

    /// An NSView whose layer hosts an AVPlayerLayer (AppKit has no `layerClass` override, so the layer is
    /// created + resized manually), holding a STRONG reference to the engine because `Coordinator.player` is weak.
    final class AVPlayerLayerHostView: NSView {
        let playerLayer = AVPlayerLayer()
        let subtitleOverlay = SubtitleOverlayView()   // external srt/vtt subs, drawn above the video
        var engine: AVPlayerEngineController?
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            let base = CALayer()
            base.backgroundColor = NSColor.black.cgColor
            layer = base
            playerLayer.frame = bounds
            playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            base.addSublayer(playerLayer)
            // The overlay is a subview ABOVE the AVPlayerLayer sublayer, pinned to fill the host.
            subtitleOverlay.frame = bounds
            subtitleOverlay.autoresizingMask = [.width, .height]
            addSubview(subtitleOverlay)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func layout() {
            super.layout()
            engine?.updateSubtitleViewport(bounds.size)
            playerLayer.frame = bounds
            syncSubtitleInset()
        }
        /// Push the bottom letterbox bar height (host-bottom to picture-bottom, for the current videoGravity)
        /// into the subtitle overlay so external cues ride over the picture rather than the black bar.
        private func syncSubtitleInset() {
            let video = playerLayer.videoRect              // picture rect in the layer's coordinate space
            guard video.height > 0, playerLayer.bounds.height > 0 else { return }
            let bottomBar = max(0, playerLayer.bounds.maxY - video.maxY)
            subtitleOverlay.setVideoBottomInset(bottomBar)
        }
    }
    #else
    func makeUIView(context: Context) -> AVPlayerLayerHostView {
        let view = makeHostView()
        view.backgroundColor = .black
        return view
    }
    func updateUIView(_ view: AVPlayerLayerHostView, context: Context) {
        view.subtitleOverlay.setControlsHeight(context.environment.captionTransportHeight)
    }
    static func dismantleUIView(_ view: AVPlayerLayerHostView, coordinator: MPVMetalPlayerView.Coordinator) {
        view.engine?.stop(); view.engine = nil
    }

    /// The video and captions are siblings so magnification never crops external cues.
    final class AVPlayerLayerHostView: UIView {
        #if os(iOS)
        let playerLayer = AVPlayerLayer()
        #else
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        #endif
        let subtitleOverlay = SubtitleOverlayView()   // external srt/vtt subs, drawn above the video
        var engine: AVPlayerEngineController?
        override init(frame: CGRect) {
            super.init(frame: frame)
            #if os(iOS)
            clipsToBounds = true
            layer.addSublayer(playerLayer)
            #endif
            subtitleOverlay.frame = bounds
            subtitleOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(subtitleOverlay)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func layoutSubviews() {
            super.layoutSubviews()
            engine?.updateSubtitleViewport(bounds.size)
            #if os(iOS)
            // A transformed CALayer has no stable frame. Keep its unscaled bounds and centre.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.bounds = CGRect(origin: .zero, size: bounds.size)
            playerLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            CATransaction.commit()
            #endif
            // Push the bottom letterbox bar height (host-bottom to picture-bottom, for the current videoGravity)
            // into the subtitle overlay so external cues ride over the picture rather than the black bar.
            let video = playerLayer.videoRect            // picture rect in the layer's coordinate space
            guard video.height > 0, playerLayer.bounds.height > 0 else { return }
            let crop = video.height * (playerLayer.affineTransform().d - 1) / 2
            let bottomBar = max(0, playerLayer.bounds.maxY - video.maxY - crop)
            subtitleOverlay.setVideoBottomInset(bottomBar)
        }
    }
    #endif
}

/// The SwiftUI representable protocol for the current platform, so `AVPlayerEngineView` is written once.
#if os(macOS)
typealias PlatformViewRepresentable = NSViewRepresentable
#else
typealias PlatformViewRepresentable = UIViewRepresentable
#endif
#endif
