import Foundation
import CoreGraphics
#if os(macOS)
import Combine
#endif

@main enum MiniPlayerTests {
    @MainActor static func main() {
        #if os(macOS)
        let output = MiniPlayerOutputMonitor()
        @MainActor final class Listener {
            var event: MiniPlayerOutputMonitor.Event?
            var retired = 0
            func install(_ event: @escaping MiniPlayerOutputMonitor.Event) -> AnyCancellable? {
                self.event = event
                return AnyCancellable { self.retired += 1 }
            }
        }
        let listener = Listener()
        var losses = 0
        output.start(observe: { _ in nil }) { losses += 1 }
        precondition(!output.subscribed)
        output.start(observe: listener.install) { losses += 1 }
        let stale = listener.event
        precondition(output.subscribed && losses == 0)
        listener.event?()
        precondition(losses == 1)
        output.stop()
        stale?()
        precondition(losses == 1 && listener.retired == 1 && !output.subscribed)
        output.start(observe: listener.install) { losses += 1 }
        stale?()
        precondition(losses == 1)
        listener.event?()
        output.stop()
        precondition(losses == 2 && listener.retired == 2)
        #endif
        let screen = UUID()
        let profile = UUID()
        final class Surface {
            var paused = true
            let position = 402.5
            let subtitle = 3
            let audio = 4
        }
        let surface = Surface()
        let other = Surface()
        var access = MiniPlayerAccess(signedIn: true, unrestricted: true, ownsPlayer: true,
                                      ordinaryVideo: true, local: true, settled: true, party: false)
        precondition(access.allowed)
        for key in [\MiniPlayerAccess.signedIn, \.unrestricted, \.ownsPlayer, \.ordinaryVideo, \.local, \.settled, \.party] {
            access[keyPath: key].toggle()
            precondition(!access.allowed)
            access[keyPath: key].toggle()
        }
        struct Media: Equatable {
            var engine: ObjectIdentifier
            var load: Int
            var item: Int
        }
        let media = Media(engine: ObjectIdentifier(surface), load: 1, item: 2)
        let visit = MiniPlayerVisit(screen: screen, viewer: profile, media: media, source: 3, episode: 4)
        var current = visit
        precondition(visit.accepts(current, access: access))
        precondition(!visit.accepts(nil, access: access))
        for key in [\MiniPlayerVisit<Media>.screen, \.viewer] {
            current = visit
            current[keyPath: key] = UUID()
            precondition(!visit.accepts(current, access: access))
        }
        current = visit
        current.media.engine = ObjectIdentifier(other)
        precondition(!visit.accepts(current, access: access))
        for key in [\MiniPlayerVisit<Media>.source, \.episode, \.media.load] {
            current = visit
            current[keyPath: key] += 1
            precondition(!visit.accepts(current, access: access))
        }
        current = visit
        current.media.item += 1
        precondition(!visit.accepts(current, access: access))
        access.local = false
        precondition(!visit.accepts(visit, access: access))
        access.local = true

        var restores = 0, toggles = 0, closes = 0
        func perform(_ action: MiniPlayerAction, _ current: MiniPlayerVisit<Media>?) -> Bool {
            visit.perform(action, current: current, access: access, restore: { restores += 1 }, toggle: {
                surface.paused.toggle()
                toggles += 1
            }, close: { closes += 1 })
        }
        for action in MiniPlayerAction.allCases {
            precondition(!perform(action, current))
            precondition(!perform(action, nil))
            access.unrestricted = false
            precondition(!perform(action, visit))
            access.unrestricted = true
            access.local = false
            precondition(!perform(action, visit))
            access.local = true
        }
        precondition(restores == 0 && toggles == 0 && closes == 0)
        precondition(perform(.restore, visit) && restores == 1 && surface.paused)
        precondition(perform(.playPause, visit) && !surface.paused && toggles == 1)
        precondition(perform(.restore, visit) && restores == 2 && !surface.paused)
        precondition(perform(.playPause, visit) && surface.paused && toggles == 2)
        precondition(perform(.close, visit) && closes == 1 && restores == 2 && toggles == 2)
        precondition(surface.position == 402.5 && surface.subtitle == 3 && surface.audio == 4)

        var pin = MiniPlayerPin()
        let host = ObjectIdentifier(surface)
        let lease = UUID()
        precondition(pin.restore(host: host, lease: lease, level: 9) == nil)
        precondition(!pin.claim(host: host, lease: lease, level: 3, floating: 9, allowed: false))
        precondition(!pin.claim(host: host, lease: lease, level: 10, floating: 9, allowed: true))
        precondition(pin.claim(host: host, lease: lease, level: 3, floating: 9, allowed: true))
        precondition(!pin.claim(host: host, lease: lease, level: 9, floating: 9, allowed: true))
        precondition(pin.restore(host: ObjectIdentifier(other), lease: lease, level: 9) == nil)
        precondition(pin.restore(host: host, lease: UUID(), level: 9) == nil)
        precondition(pin.restore(host: host, lease: lease, level: 9) == 3)
        precondition(pin.restore(host: host, lease: lease, level: 9) == nil)
        precondition(pin.claim(host: host, lease: lease, level: -2, floating: 9, allowed: true))
        precondition(pin.restore(host: host, lease: lease, level: 17) == nil && !pin.active)

        for (width, height, remote) in [(320, 568, false), (393, 852, false), (844, 390, false),
                                         (568, 320, false), (1024, 768, false), (900, 540, false),
                                         (1920, 1080, true), (1280, 720, true)] {
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let layout = MiniPlayerLayout(size: bounds.size, remote: remote)
            precondition(bounds.contains(layout.video) && bounds.contains(layout.controls) && bounds.contains(layout.browser))
            precondition(!layout.video.intersects(layout.controls) && !layout.video.intersects(layout.browser))
            precondition(!layout.controls.intersects(layout.browser))
            precondition(layout.controls.width >= (remote ? 300 : 132) && layout.controls.height >= (remote ? 72 : 44))
            precondition(layout.browser.width >= 265 && layout.browser.height >= 235)
            precondition(abs(layout.video.width / layout.video.height - 16.0 / 9) < 0.001)
        }
        print("PASS mini player viewer, engine, item, source, route, pin ownership and responsive layout")
    }
}
