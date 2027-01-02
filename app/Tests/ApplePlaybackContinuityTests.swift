import Foundation

// Standalone synthetic playback. No UIKit, session, listener or media is opened.
@main @MainActor
private enum ApplePlaybackContinuityTests {
    typealias Policy = ApplePlaybackContinuity<Int>
    static let host = URL(string: "http://127.0.0.1:45123/video")!
    static let publication = UUID()
    static let screen = UUID()

    @MainActor final class Fixture {
        var input = Policy.Input(owner: 1)
        var events: [String] = []
        var expiration: (@MainActor () -> Void)?
        var grants = true
        lazy var policy = Policy(
            begin: { [unowned self] _, expire in
                events.append("acquire")
                self.expiration = expire
                return self.grants
            },
            end: { [unowned self] in events.append("release") },
            stop: { [unowned self] in events.append("stop") })
        func mount(_ id: UUID = screen) {
            input.host = .init(url: host, publication: publication)
            input.restoreAfterPark = true
            input.pause = { [unowned self] in self.events.append("pause"); self.input.playing = false }
            input.play = { [unowned self] in self.events.append("play"); self.input.playing = true }
            input.activate = { [unowned self] in self.events.append("audio") }
            policy.mount(id) { [unowned self] in self.input }
        }
        func check(_ name: String, _ expected: [String]) {
            guard events == expected else { print("FAIL \(name): got \(events), expected \(expected)"); exit(1) }
            print("PASS \(name)")
        }
    }

    static func main() {
        do {
            let video = Fixture()
            video.mount()
            video.input.host = nil
            video.input.backgroundAudio = false
            video.input.restoreAfterPark = false
            var grant: (@MainActor (Bool) -> Bool)?
            video.input.restoreVideo = { [weak video] current in
                grant = current
                video?.events.append("restore")
            }
            video.policy.foreground()
            video.check("activation without background never restores", [])
            video.policy.background(now: 0)
            video.policy.foreground()
            video.policy.foreground()
            _ = video.policy.resumeWhenReady(publication: nil)
            video.check("one restore before the admitted Play", ["pause", "stop", "restore", "play"])
            precondition(grant?(true) == true)
            video.input.viewerPaused = true
            video.input.playing = false
            precondition(grant?(true) == false)
            video.events = []
            video.policy.background(now: 1)
            video.policy.foreground()
            _ = video.policy.resumeWhenReady(publication: nil)
            video.check("viewer-paused picture restored without Play", ["stop", "restore"])
            precondition(grant?(false) == true)
            video.input.authorized = false
            precondition(grant?(false) == false)
            video.input.authorized = true
            video.mount(UUID())
            precondition(grant?(false) == false)
        }
        for reason in ["owner", "authorization", "pip", "starting", "listener", "unmounted"] {
            let video = Fixture()
            video.mount()
            video.input.playing = false
            if reason != "listener" { video.input.host = nil }
            video.input.restoreVideo = { [weak video] _ in video?.events.append("restore") }
            video.policy.background(now: 0)
            switch reason {
            case "owner": video.input.owner = 2
            case "authorization": video.input.authorized = false
            case "pip": video.input.pictureInPicture = true
            case "starting": video.input.startingPictureInPicture = true
            case "unmounted": video.policy.unmount(screen)
            default: break
            }
            video.policy.foreground()
            video.check("no stale picture restore after \(reason)", ["stop"])
        }
        let brief = Fixture()
        brief.mount()
        brief.policy.background(now: 0)
        brief.policy.background(now: 9)
        brief.policy.check(now: 14.99)
        brief.check("brief local hop keeps the one already playing listener", ["acquire"])
        brief.policy.foreground()
        precondition(brief.policy.hostRecovery(screen, publication: publication) == .none)
        brief.expiration?()
        brief.policy.check(now: 18)
        brief.check("return retires grant and stale expiry cannot stop the active listener", ["acquire", "release"])
        brief.policy.background(now: 20)
        brief.policy.check(now: 35)
        brief.policy.check(now: 36)
        brief.check("a second hop has its own bounded fifteen seconds", ["acquire", "release", "acquire", "pause", "stop", "release"])
        brief.policy.foreground()
        precondition(brief.policy.resumeWhenReady(publication: nil))
        precondition(brief.policy.resumeWhenReady(publication: publication))
        brief.check("no resume while the previous listener is retiring", ["acquire", "release", "acquire", "pause", "stop", "release"])
        precondition(!brief.policy.resumeWhenReady(publication: UUID()))
        brief.policy.foreground()
        brief.policy.confirmPlaying(screen)
        brief.check("an app-parked load resumes with audio once on a fresh listener", ["acquire", "release", "acquire", "pause", "stop", "release", "play", "audio"])

        for cause in ["revoked", "paused", "replaced", "timeout", "second hop"] {
            let f = Fixture()
            f.mount()
            f.policy.background(now: 0)
            f.policy.check(now: 15)
            f.policy.foreground()
            precondition(f.policy.resumeWhenReady(publication: nil))
            switch cause {
            case "revoked": f.input.authorized = false
            case "paused": f.input.viewerPaused = true
            case "replaced": f.input.owner = 9
            case "timeout": f.policy.cancelResume()
            default: f.policy.background(now: 25)
            }
            precondition(!f.policy.resumeWhenReady(publication: UUID()))
            f.check("delayed host resume drops a \(cause) request", cause == "second hop"
                ? ["acquire", "pause", "stop", "release", "stop"] : ["acquire", "pause", "stop", "release"])
        }

        let later = Fixture()
        later.mount()
        later.input.host = nil
        later.input.backgroundAudio = false
        later.input.play = { [unowned later] in later.events.append("play") }
        later.policy.background(now: 0)
        later.policy.foreground()
        precondition(!later.policy.resumeWhenReady(publication: nil))
        later.check("delayed transport response does not claim audio early", ["pause", "stop", "play"])
        later.input.playing = true
        later.policy.confirmPlaying(screen)
        later.policy.confirmPlaying(screen)
        later.check("first owned unpause reclaims the audio session only once", ["pause", "stop", "play", "audio"])

        let inFlight = Fixture()
        inFlight.mount()
        inFlight.policy.background(now: 0)
        inFlight.input.authorized = false
        inFlight.policy.foreground()
        precondition(!inFlight.policy.resumeWhenReady(publication: UUID()))
        inFlight.check("revocation on return before the monitor fires", ["acquire", "pause", "stop", "release"])

        let pip = Fixture()
        pip.mount()
        pip.input.backgroundAudio = false
        pip.input.pictureInPicture = true
        pip.policy.background(now: 1)
        pip.policy.check(now: 200)
        pip.check("active PiP can outlive the short grant with background audio off", [])
        pip.input.pictureInPicture = false
        pip.policy.check(now: 201)
        pip.policy.foreground()
        precondition(!pip.policy.resumeWhenReady(publication: UUID()))
        pip.check("closing PiP is not an instruction to resume", ["pause", "stop"])

        let latePiP = Fixture()
        latePiP.mount()
        latePiP.policy.background(now: 0)
        latePiP.input.pictureInPicture = true
        latePiP.policy.check(now: 1)
        latePiP.input.pictureInPicture = false
        latePiP.policy.check(now: 16)
        latePiP.policy.foreground()
        precondition(!latePiP.policy.resumeWhenReady(publication: UUID()))
        latePiP.check("late PiP closes without replaying", ["acquire", "release", "pause", "stop"])

        let noGrant = Fixture()
        noGrant.mount()
        noGrant.grants = false
        noGrant.policy.background(now: 0)
        noGrant.check("a denied grant cannot defer shutdown", ["acquire", "pause", "stop", "release"])
        noGrant.input.viewerPaused = true
        noGrant.policy.foreground()
        precondition(!noGrant.policy.resumeWhenReady(publication: UUID()))
        noGrant.check("a later viewer pause wins", ["acquire", "pause", "stop", "release"])

        let expired = Fixture()
        expired.mount()
        expired.policy.background(now: 0)
        let old = expired.expiration
        old?()
        expired.input.owner = 2
        expired.policy.foreground()
        precondition(!expired.policy.resumeWhenReady(publication: UUID()))
        expired.check("expiration ends the correct host without resuming a replacement", ["acquire", "pause", "stop", "release"])
        expired.input.playing = true
        expired.policy.background(now: 20)
        old?()
        expired.policy.unmount(UUID())
        expired.check("a retired grant and unrelated screen cannot cancel a new one", ["acquire", "pause", "stop", "release", "acquire"])
        expired.policy.unmount(screen)
        expired.check("dismissal immediately releases the active grant", ["acquire", "pause", "stop", "release", "acquire", "stop", "release"])

        let direct = Fixture()
        direct.mount()
        direct.input.host = nil
        direct.policy.background(now: 0)
        direct.policy.check(now: 120)
        direct.policy.foreground()
        direct.check("a continuing direct stream never acquires local work or restarts", ["stop"])

        for cause in ["private", "paused", "muted", "stopped", "not playing"] {
            let denied = Fixture()
            denied.mount()
            switch cause {
            case "private": denied.input.authorized = false
            case "paused": denied.input.viewerPaused = true
            case "muted": denied.input.audible = false
            case "stopped": denied.policy.unmount(screen)
            default: denied.input.playing = false
            }
            denied.policy.background(now: 0)
            denied.policy.foreground()
            precondition(!denied.policy.resumeWhenReady(publication: UUID()))
            denied.check("no grant, audio claim or resume for \(cause)", cause == "stopped" || cause == "not playing" ? ["stop"] : ["pause", "stop"])
        }

        for cause in ["revoked", "viewer pause", "new load", "changed host", "lease closed"] {
            let f = Fixture()
            f.mount()
            f.policy.background(now: 0)
            switch cause {
            case "revoked": f.input.authorized = false
            case "viewer pause": f.input.viewerPaused = true
            case "new load": f.input.owner = 4
            case "changed host": f.input.host = .init(url: host, publication: UUID())
            default: f.input.host = nil
            }
            f.policy.check(now: 2)
            f.policy.foreground()
            precondition(!f.policy.resumeWhenReady(publication: UUID()))
            f.check("active grant invalidated by \(cause)", cause == "new load" ? ["acquire", "stop", "release"] : ["acquire", "pause", "stop", "release"])
        }

        let local = Fixture()
        local.mount()
        local.policy.background(now: 0)
        local.policy.check(now: 15)
        local.policy.foreground()
        let rebound = local.policy.hostRecovery(screen, publication: UUID())
        let moved = URL(string: "http://127.0.0.1:45124/video")!
        precondition(rebound == .local)
        precondition(rebound.replacement(current: host, derived: host, published: host) == host)
        precondition(rebound.replacement(current: host, derived: host, published: moved) == nil)
        precondition(rebound.replacement(current: host, derived: moved, published: moved) == moved)
        precondition(Policy.HostRecovery.none.replacement(current: host, derived: host, published: host) == nil)
        precondition(Policy.HostRecovery.waiting.replacement(current: host, derived: moved, published: moved) == nil)
        print("PASS a fresh listener permits same-port recovery and rejects a stale route")

        let proxy = Fixture()
        proxy.mount()
        proxy.input.host?.proxy = true
        proxy.policy.background(now: 0)
        proxy.policy.check(now: 15)
        proxy.policy.foreground()
        precondition(proxy.policy.hostRecovery(screen, publication: nil) == .waiting)
        precondition(proxy.policy.hostRecovery(screen, publication: publication) == .waiting)
        let fresh = UUID()
        precondition(proxy.policy.hostRecovery(screen, publication: fresh) == .proxy)
        let remote = URL(string: "https://media.example.invalid/view")!
        precondition(Policy.HostRecovery.proxy.replacement(current: remote, derived: host, published: host) == remote)
        precondition(proxy.policy.hostRecovery(UUID(), publication: fresh) == .none)
        proxy.input.owner = 3
        precondition(proxy.policy.hostRecovery(screen, publication: fresh) == .none)
        print("PASS a stopped proxy recovers its raw source only with new publication and original owner")

        let stuck = Fixture()
        stuck.mount()
        stuck.input.backgroundAudio = false
        stuck.input.startingPictureInPicture = true
        stuck.policy.background(now: 0)
        stuck.policy.check(now: 1.9)
        stuck.check("PiP start permits a bounded transition", [])
        stuck.policy.check(now: 2)
        stuck.policy.foreground()
        precondition(!stuck.policy.resumeWhenReady(publication: UUID()))
        stuck.check("a stuck PiP transition ends its hold", ["pause", "stop"])

        let episode = Fixture()
        episode.mount()
        episode.policy.episode(screen, owner: 1)
        episode.policy.episode(screen, owner: 1)
        episode.policy.episode(UUID(), owner: 1)
        episode.policy.episode(screen, owner: 2)
        episode.check("one audio claim per committed replacement, stale callbacks ignored", ["audio"])
        episode.policy.interruptionBegan()
        episode.policy.interruptionEnded(shouldResume: true, active: true)
        episode.policy.interruptionEnded(shouldResume: true, active: true)
        episode.check("an active interruption end restores the existing output exactly once", ["audio", "audio"])

        for cause in ["denied", "inactive", "muted", "paused", "changed", "revoked", "not playing", "dismissed"] {
            let f = Fixture()
            f.mount()
            f.policy.interruptionBegan()
            switch cause {
            case "muted": f.input.audible = false
            case "paused": f.input.viewerPaused = true
            case "changed": f.input.owner = 2
            case "revoked": f.input.authorized = false
            case "not playing": f.input.playing = false
            case "dismissed": f.policy.unmount(screen)
            default: break
            }
            f.policy.interruptionEnded(shouldResume: cause != "denied", active: cause != "inactive")
            f.policy.interruptionEnded(shouldResume: true, active: true)
            f.check("no audio claim after \(cause) interruption", [])
        }
        print("ALL PASS")
    }
}
