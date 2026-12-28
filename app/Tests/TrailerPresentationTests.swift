import SwiftUI

@main enum TrailerPresentationTests {
    @MainActor static func main() async {
        #if os(macOS)
        checkWindow()
        #endif
        final class Fixture {
            var position = 49.125
            var muted = true
            var load = 1
            var source = "one"
            var mounted = true
            var active = true
            var moves = 0
            var returns = 0
        }
        let player = Fixture()
        let presentation = TrailerPresentation()
        let focus = TrailerFocus()
        let lease = focus.enter(.init(id: "fixture", type: "movie"))
        presentation.show = { player.moves += 1; return player.mounted }
        presentation.hide = { player.returns += 1 }
        func open() {
            presentation.expand(focus: focus, audible: !player.muted) {
                player.active && player.source == "one" && player.load == 1
            }
        }
        player.load = 2
        open()
        player.load = 1
        player.source = "other"
        open()
        player.source = "one"
        player.active = false
        open()
        precondition(player.moves == 0 && !presentation.expanded)
        player.active = true
        player.mounted = false
        open()
        precondition(!presentation.expanded)
        player.mounted = true
        open()
        open()
        precondition(presentation.expanded && !presentation.soundAllowed(inline: true))
        focus.leave(lease)
        precondition(focus.current != nil)
        precondition(player.position == 49.125 && player.muted && player.moves == 2)
        presentation.close()
        precondition(!presentation.expanded && player.returns == 1 && focus.current == nil)
        precondition(presentation.soundAllowed(inline: true) && !presentation.soundAllowed(inline: false))
        player.muted = false
        open()
        precondition(presentation.soundAllowed(inline: false) && !player.muted)
        presentation.retire()
        presentation.close()
        open()
        precondition(!presentation.expanded && player.returns == 2 && player.moves == 3)
        print("Explicit expansion, source/load validation, mute, focus and single retirement passed")
    }
}

#if os(macOS)
/// A hidden non-activating panel exercises the real SwiftUI/AppKit host and controller lifecycle.
/// The video surface is inert and has no media, decoders or transport.
private final class PreviewPanel: NSPanel {
    override var isKeyWindow: Bool { true }
}

@MainActor private final class PreviewRecorder {
    var created = 0
    var destroyed = 0
    weak var video: NSView?
    var time = 12.75
    var muted = true
}

private struct PreviewVideo: NSViewControllerRepresentable {
    let recorder: PreviewRecorder

    func makeCoordinator() -> PreviewRecorder { recorder }

    func makeNSViewController(context: Context) -> NSViewController {
        recorder.created += 1
        let controller = NSViewController()
        controller.view = NSView()
        recorder.video = controller.view
        return controller
    }

    func updateNSViewController(_ controller: NSViewController, context: Context) {}

    static func dismantleNSViewController(_ controller: NSViewController, coordinator: PreviewRecorder) {
        coordinator.destroyed += 1
    }
}

@MainActor private func checkWindow() {
    _ = NSApplication.shared
    NSApplication.shared.setActivationPolicy(.prohibited)
    let window = PreviewPanel(contentRect: CGRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let root = NSView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
    window.contentView = root
    let recorder = PreviewRecorder(), presentation = TrailerPresentation()
    presentation.videoSize = CGSize(width: 1920, height: 1080)
    let host = NSHostingView(rootView: PreviewVideo(recorder: recorder)
        .trailerViewport(presentation).frame(width: 320, height: 120))
    host.frame = CGRect(x: 0, y: 0, width: 320, height: 120)
    root.addSubview(host)
    func settle() {
        root.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        root.layoutSubtreeIfNeeded()
    }
    func check(_ condition: Bool, _ message: String) {
        if !condition { print("FAIL " + message); exit(1) }
    }
    settle()
    guard let video = recorder.video else { print("FAIL no video controller"); exit(1) }
    let inline = video.bounds.size
    check(video.isDescendant(of: host), "controller must begin inline")
    presentation.expand(focus: nil, audible: false, current: { true })
    settle()
    let full = video.convert(video.bounds, to: root)
    check(presentation.expanded && video.isDescendant(of: root) && !video.isDescendant(of: host),
          "the existing controller must fill the host window")
    check(abs(full.width - 640) < 1 && abs(full.height - 360) < 1 && abs(full.midY - 240) < 1,
          "a full preview must fit and center the whole movie, got \(full)")
    presentation.close()
    settle()
    check(video.isDescendant(of: host) && recorder.created == 1 && recorder.destroyed == 0,
          "return must retain the original mounted video controller")
    check(video.bounds.size == inline && recorder.time == 12.75 && recorder.muted,
          "return must keep playback state and restore the inline size")
    check(inline == CGSize(width: 320, height: 120), "default centered Fill must retain native drawable size, got \(inline)")
    print("Hidden window retained one native controller, 320x120 inline and fitted 640x360 in 640x480")
}
#endif
