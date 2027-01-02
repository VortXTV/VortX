import Foundation

@main enum GoogleCastPlaybackPolicyTests {
    private final class ReconnectEndpoint {}
    static func main() {
        var failures = 0
        func check(_ name: String, _ condition: @autoclosure () -> Bool) {
            if !condition() { failures += 1; print("FAIL: \(name)") }
        }
        func title(_ value: String?) -> String {
            GoogleCastPlaybackPolicy.catalogueTitle(value, libraryID: "series-id", videoID: "episode-id")
        }
        check("show the catalogue name", title(" Show ") == "Show")
        for hidden: String? in [nil, "", "series-id", "episode-id", "https://host/link", "Magnet:link",
                                "Header\nValue", "A\u{202E}B", String(repeating: "x", count: 121)] {
            check("omit identifiers and links from receiver titles", title(hidden) == "VortX")
        }
        let show = GoogleCastEpisode(isSeries: true, season: 0, episode: 6)
        check("Cast preserves specials", show?.season == 0 && show?.episode == 6)
        check("a series without numbers still casts as television",
              GoogleCastEpisode(isSeries: true, season: nil, episode: nil) != nil)
        check("a movie cannot inherit episode numbers",
              GoogleCastEpisode(isSeries: false, season: 2, episode: 3) == nil)
        let malformed = GoogleCastEpisode(isSeries: true, season: -1, episode: 0)
        check("omit invalid numbers", malformed != nil && malformed?.season == nil && malformed?.episode == nil)
        let oversized = GoogleCastEpisode(isSeries: true, season: Int.max, episode: Int.max)
        check("omit numbers outside the receiver integer range", oversized?.season == nil && oversized?.episode == nil)
        let absolute = GoogleCastEpisode(isSeries: true, season: nil, episode: 173)
        check("keep an explicit absolute number", absolute?.season == nil && absolute?.episode == 173)
        let server = URL(string: "http://192.168.1.20:11470")!
        let hash = String(repeating: "a", count: 40)
        let torrent = server.appendingPathComponent("\(hash)/3")
        check("public HTTPS", ReceiverURLPolicy.permits(URL(string: "https://cdn.example/video.mp4")!))
        check("LAN requires choice", !ReceiverURLPolicy.permits(torrent))
        check("chosen LAN torrent", SourcePlayerChoicePolicy.canHandOffExternally(url: torrent, isTorrent: true,
              isUsenet: false, requestHeaders: nil, selectedServerURL: server))
        for address in ["192.168.1.42", "10.1.2.3", "172.20.1.2", "100.89.1.2", "nas.local", "nas.tailnet.ts.net"] {
            let ordinary = URL(string: "http://\(address):8096/Movies/Private/video.mp4")!
            check("ordinary external source keeps LAN/NAS/Tailscale compatibility without chosen server: \(address)",
                  SourcePlayerChoicePolicy.canHandOffExternally(url: ordinary, isTorrent: false,
                    isUsenet: false, requestHeaders: nil))
            check("ordinary header-dependent source still rejected: \(address)",
                  !SourcePlayerChoicePolicy.canHandOffExternally(url: ordinary, isTorrent: false,
                    isUsenet: false, requestHeaders: ["Authorization": "synthetic-test-value"]))
        }
        let tailServer = URL(string: "http://100.89.1.2:11470")!
        let tailTorrent = tailServer.appendingPathComponent("\(hash)/3")
        check("CGNAT is LAN scope", ReceiverURLPolicy.scope("100.89.1.2") == .lan)
        check("explicit selected Tailscale torrent admitted", SourcePlayerChoicePolicy.canHandOffExternally(
              url: tailTorrent, isTorrent: true, isUsenet: false, requestHeaders: nil, selectedServerURL: tailServer))
        check("unselected Tailscale torrent denied", !SourcePlayerChoicePolicy.canHandOffExternally(
              url: tailTorrent, isTorrent: true, isUsenet: false, requestHeaders: nil))
        check("wrong selected Tailscale origin denied", !SourcePlayerChoicePolicy.canHandOffExternally(
              url: tailTorrent, isTorrent: true, isUsenet: false, requestHeaders: nil,
              selectedServerURL: URL(string: "http://100.89.1.3:11470")))
        let publicServer = URL(string: "https://stream.example")!
        let publicTorrent = publicServer.appendingPathComponent("\(hash)/0")
        check("public torrent still requires selected server proof", !SourcePlayerChoicePolicy.canHandOffExternally(
              url: publicTorrent, isTorrent: true, isUsenet: false, requestHeaders: nil))
        check("explicit selected public torrent admitted", SourcePlayerChoicePolicy.canHandOffExternally(
              url: publicTorrent, isTorrent: true, isUsenet: false, requestHeaders: nil, selectedServerURL: publicServer))
        check("external compatibility does not authorize private Cast", !ReceiverURLPolicy.permits(
              URL(string: "http://100.89.1.2:8096/Movies/Private/video.mp4")!))
        check("selected Tailscale origin passes Cast endpoint gate", ReceiverURLPolicy.permits(tailTorrent, selectedServer: tailServer))
        check("ordinary external URL userinfo retains its original channel", SourcePlayerChoicePolicy.canHandOffExternally(
              url: URL(string: "http://viewer:synthetic@192.168.1.42/movie.mp4#part1"), isTorrent: false,
              isUsenet: false, requestHeaders: nil))
        check("choice pins exact origin", !ReceiverURLPolicy.permitsTorrent(torrent,
              selectedServer: URL(string: "http://192.168.1.21:11470")))
        check("server control is not a torrent media path", !ReceiverURLPolicy.permitsTorrent(
              server.appendingPathComponent("settings"), selectedServer: server))
        check("header restriction survives", !SourcePlayerChoicePolicy.canHandOffExternally(url: torrent,
              isTorrent: true, isUsenet: false, requestHeaders: ["Referer":"https://private.example"], selectedServerURL: server))
        check("Usenet restriction survives", !SourcePlayerChoicePolicy.canHandOffExternally(url: torrent,
              isTorrent: false, isUsenet: true, requestHeaders: nil, selectedServerURL: server))
        for host in ["127.0.0.1", "127.2.3.4", "127.1", "127.0x1", "127.0.0.0x1", "169.254.0xa9.0xfe", "2130706433", "0x7f000001", "0177.0.0.1", "0.0.0.0",
                     "localhost", "foo.localhost", "169.254.169.254", "[::1]", "[::]", "[fe80::1]", "[::ffff:127.0.0.1]",
                     "metadata.google.internal", "[fd00:ec2::254]", "168.63.129.16", "100.100.100.200"] {
            let url = URL(string: "http://\(host)/\(hash)/0")!
            check("forbidden even when selected: \(host)", !ReceiverURLPolicy.permits(url, selectedServer: url))
            check("forbidden ordinary external endpoint: \(host)", !SourcePlayerChoicePolicy.canHandOffExternally(
                  url: url, isTorrent: false, isUsenet: false, requestHeaders: nil))
        }
        check("credentials cannot leave as URL userinfo", !ReceiverURLPolicy.permits(URL(string:"https://user:secret@cdn.example/a.mp4")!))
        for (audio, video, allowed) in [(true, false, false), (true, true, true), (false, true, true), (false, false, true)] {
            check("receiver offering audio \(audio) and video \(video)",
                  GoogleCastFormatPolicy.canSendVideo(audioOut: audio, videoOut: video) == allowed)
        }
        let direct = URL(string: "https://media.example/video")!
        for mime in ["video/x-m4v", "Video/M4V; codecs=avc1"] {
            check("normalise an MP4 video alias", GoogleCastFormatPolicy.contentType(responseType: mime, url: direct) == "video/mp4")
        }
        check("normalise an HLS alias", GoogleCastFormatPolicy.contentType(responseType: "application/mpegurl", url: direct) == "application/x-mpegurl")
        for legacy in ["audio/x-mpegurl", "Audio/MPEGURL; charset=utf-8"] {
            for uri in [direct, URL(string: "https://media.example/master.M3U8")!] {
                check("legacy HLS requires local video evidence",
                      GoogleCastFormatPolicy.contentType(responseType: legacy, url: uri) == nil)
                check("an observed video can use a legacy playlist type",
                      GoogleCastFormatPolicy.contentType(responseType: legacy, url: uri,
                                                         observedVideo: true) == "application/x-mpegurl")
            }
        }
        check("audio cannot borrow a video extension", GoogleCastFormatPolicy.contentType(responseType: "audio/mp4",
              url: URL(string: "https://media.example/movie.mp4")!) == nil)
        for range in [PlaybackMetadataFacts.DynamicRange.pq, .dolbyVision, .hlg] {
            check("HDR requires a visible compatibility choice", GoogleCastFormatPolicy.needsHDRSupport(range))
        }
        check("SDR does not need an HDR warning", !GoogleCastFormatPolicy.needsHDRSupport(.sdr))
        check("unknown range is not a claim about HDR", !GoogleCastFormatPolicy.needsHDRSupport(.unknown))
        check("unsupported audio still blocks the load", GoogleCastFormatPolicy.unsupportedAudioReason("DTS-HD") != nil)
        check("AAC can accompany the video", GoogleCastFormatPolicy.unsupportedAudioReason("aac") == nil)
        func output(_ type: String?, _ width: Int, _ height: Int, capable: Bool = true) -> GoogleCastVideoOutput {
            GoogleCastVideoOutput.read(canSendVideo: capable, contentType: type, width: width, height: height)
        }
        check("audio MIME overrides old dimensions", output(" Audio/MP4; codecs=aac", 1920, 1080) == .audioOnly)
        check("speaker overrides video metadata", output("video/mp4", 1920, 1080, capable: false) == .audioOnly)
        check("video size absent is inconclusive", output("video/mp4", 0, 0) == .unreported)
        check("one dimension is not evidence", output(nil, 1920, 0) == .unreported)
        check("HLS with dimensions is video", output("application/x-mpegURL", 1920, 1080) == .video)
        check("HLS playlist MIME is not evidence of audio-only playback", output("audio/x-mpegurl", 0, 0) == .unreported)
        check("Matroska MIME beats misleading extension", GoogleCastFormatPolicy.contentType(responseType:"video/x-matroska", url:URL(string:"https://cdn.example/movie.mp4")!) == nil)
        check("HLS MIME accepted", GoogleCastFormatPolicy.contentType(responseType:"application/vnd.apple.mpegurl", url:URL(string:"https://cdn.example/stream")!) != nil)
        var state = GoogleCastPlaybackPolicy()
        let owner = UUID(), other = UUID()
        state.begin(owner: owner, position: 50, duration: 600)
        check("current bound receiver load permits commands", state.permitsReceiverCommand(
              echoedOwner: owner.uuidString, onCurrentSession: true, onBoundClient: true))
        check("another sender's current load denies commands despite old owned UI", !state.permitsReceiverCommand(
              echoedOwner: other.uuidString, onCurrentSession: true, onBoundClient: true))
        check("missing receiver receipt denies commands", !state.permitsReceiverCommand(
              echoedOwner: nil, onCurrentSession: true, onBoundClient: true))
        check("old session cannot command even with the same load receipt", !state.permitsReceiverCommand(
              echoedOwner: owner.uuidString, onCurrentSession: false, onBoundClient: true))
        check("replaced client cannot command even with the same load receipt", !state.permitsReceiverCommand(
              echoedOwner: owner.uuidString, onCurrentSession: true, onBoundClient: false))
        check("unrelated session cannot publish", !state.sample(owner: other, position: 100, duration: 600))
        check("owned position observed", state.sample(owner: owner, position: 52, duration: 600))
        var routedPlayback = state
        check("AirPlay before takeover retires the Cast request without touching local playback",
              GoogleCastPlaybackPolicy.routeAction(current: true, airPlay: true, owned: false) == .retire)
        check("AirPlay after takeover returns the same playing video at the last accepted position",
              GoogleCastPlaybackPolicy.routeAction(current: true, airPlay: true, owned: true) == .handBack &&
              routedPlayback.localReturn(paused: false).position == 52 && routedPlayback.localReturn(paused: false).play)
        check("handback preserves a paused receiver", !routedPlayback.localReturn(paused: true).play)
        _ = routedPlayback.requestPaused(true)
        check("handback carries an outstanding pause and seek",
              routedPlayback.seek(130) && routedPlayback.localReturn(paused: false).position == 130 && !routedPlayback.localReturn(paused: false).play)
        _ = routedPlayback.requestPaused(false)
        check("an outstanding play supersedes the receiver's old pause", routedPlayback.localReturn(paused: true).play)
        for owned in [true, false] {
            check("a valid route continues while AirPlay is inactive",
                  GoogleCastPlaybackPolicy.routeAction(current: true, airPlay: false, owned: owned) == .proceed)
            for airPlay in [true, false] {
                check("a retired account, episode or load never receives a Cast handback",
                      GoogleCastPlaybackPolicy.routeAction(current: false, airPlay: airPlay, owned: owned) == .retire)
            }
        }
        var taps = state
        check("first press starts from the receiver", taps.relativeTarget(by: 10) == 62)
        check("first pending jump", taps.seek(62))
        check("next press starts at the requested time", taps.relativeTarget(by: 10) == 72)
        check("second pending jump", taps.seek(72))
        check("earlier response cannot acknowledge the later jump",
              !taps.sample(owner: owner, position: 62, duration: 600) && taps.confirmedPosition == 52)
        check("reverse while waiting", taps.relativeTarget(by: -10) == 62)
        check("position limits", taps.relativeTarget(by: -500) == 0 && taps.relativeTarget(by: 600) == 600)
        check("reject non-finite steps", taps.relativeTarget(by: .nan) == nil && taps.relativeTarget(by: .infinity) == nil)
        check("next step moves from the actual landing", taps.sample(owner: owner, position: 73, duration: 600)
              && taps.relativeTarget(by: 10) == 83)
        taps.retire()
        check("no target for retired load", taps.relativeTarget(by: 10) == nil)
        check("explicit seek accepted", state.seek(200))
        check("stale pre-seek sample ignored", !state.sample(owner: owner, position: 53, duration: 600))
        check("disconnect preserves requested seek", state.resumePosition == 200 && state.confirmedPosition == 52)
        check("seek acknowledgment settles", state.sample(owner: owner, position: 201, duration: 600) && state.pendingSeek == nil)
        let pauseRequest = state.requestPaused(true)
        let playRequest = state.requestPaused(false)
        state.observePaused(false)
        check("cached playing sample cannot clear rapid Pause then Play", state.pendingPaused == false)
        check("old Pause acknowledgment cannot settle latest Play", !state.acknowledgePause(generation: pauseRequest))
        state.observePaused(true, freshAfterAcknowledgement: true)
        check("disconnect preserves latest Play before its acknowledgment", state.pendingPaused == false)
        check("latest Play acknowledgment admitted", state.acknowledgePause(generation: playRequest))
        state.observePaused(false)
        check("cached sample after acknowledgment is insufficient", state.pendingPaused == false)
        state.observePaused(false, freshAfterAcknowledgement: true)
        check("fresh matching acknowledged Play settles intent", state.pendingPaused == nil)
        state.suspend()
        check("suspended receiver load denies commands", !state.permitsReceiverCommand(
              echoedOwner: owner.uuidString, onCurrentSession: true, onBoundClient: true))
        check("suspended sample cannot fabricate progress", !state.sample(owner: owner, position: 0, duration: 0))
        state.resume()
        check("matching resumed receiver permits commands", state.permitsReceiverCommand(
              echoedOwner: owner.uuidString, onCurrentSession: true, onBoundClient: true))
        check("huge values rejected", !state.sample(owner: owner, position: 1e300, duration: 1e300))
        state.retire()
        check("retired load denies commands", !state.permitsReceiverCommand(
              echoedOwner: owner.uuidString, onCurrentSession: true, onBoundClient: true))
        check("retired callback ignored", !state.sample(owner: owner, position: 250, duration: 600))
        // Actual reconnect policy with synthetic SDK identities and a deterministic monotonic clock.
        // These cases do not import GoogleCast or establish adapter/receiver callback delivery.
        var reconnect = GoogleCastPlaybackPolicy()
        let firstSession = ReconnectEndpoint(), firstClient = ReconnectEndpoint()
        let nextSession = ReconnectEndpoint(), nextClient = ReconnectEndpoint()
        reconnect.begin(owner: owner, position: 52, duration: 600)
        _ = reconnect.seek(200)
        _ = reconnect.requestPaused(true)
        reconnect.suspend(at: 100)
        check("real suspension starts finite reconnect without willResume", reconnect.reconnectDeadline == 115)
        check("suspension-only reconnect expires", reconnect.reconnectExpired(at: 115))
        reconnect.suspend(at: 104)
        check("repeated suspension or willResume cannot extend original attempt", reconnect.reconnectDeadline == 115)
        check("matching receipt before didResume cannot grant reconnect", !reconnect.permitsReconnect(
              session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 105))
        reconnect.didResume(session: firstSession, client: nil, at: 106)
        check("didResume without a client grants no ready pair", !reconnect.permitsReconnect(
              session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 106))
        reconnect.didResume(session: firstSession, client: firstClient, at: 107)
        check("same bound object with missing receipt cannot clear reconnect", !reconnect.permitsReconnect(
              session: firstSession, client: firstClient, echoedOwner: nil,
              onCurrentSession: true, onCurrentClient: true, at: 108) && reconnect.reconnectDeadline == 115)
        check("same bound object with foreign receipt cannot clear reconnect", !reconnect.permitsReconnect(
              session: firstSession, client: firstClient, echoedOwner: other.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 108) && reconnect.reconnectDeadline == 115)
        check("didResume exact current pair with matching receipt is ready", reconnect.permitsReconnect(
              session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 108))
        check("ready session still must be current", !reconnect.permitsReconnect(
              session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
              onCurrentSession: false, onCurrentClient: true, at: 108))
        check("ready client still must be current", !reconnect.permitsReconnect(
              session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: false, at: 108))
        check("replacement session requires its own didResume", !reconnect.permitsReconnect(
              session: nextSession, client: firstClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 108))
        check("replacement client requires its own didResume", !reconnect.permitsReconnect(
              session: firstSession, client: nextClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 108))
        reconnect.didResume(session: nextSession, client: nextClient, at: 110)
        check("replacement readiness keeps earliest deadline", reconnect.reconnectDeadline == 115)
        check("replacement pair can confirm before original expiry", reconnect.permitsReconnect(
              session: nextSession, client: nextClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 114))
        check("old ready pair cannot authorize replacement generation", !reconnect.permitsReconnect(
              session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 114))
        check("expiry wins over matching same-tick receipt", !reconnect.permitsReconnect(
              session: nextSession, client: nextClient, echoedOwner: owner.uuidString,
              onCurrentSession: true, onCurrentClient: true, at: 115))
        reconnect.didResume(session: firstSession, client: firstClient, at: 116)
        check("late didResume cannot reset expired original bound", reconnect.reconnectDeadline == 115 &&
              !reconnect.permitsReconnect(session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
                onCurrentSession: true, onCurrentClient: true, at: 116))
        reconnect.resume()
        check("successful bind clears attempt but preserves seek pause and confirmed point",
              reconnect.reconnectDeadline == nil && !reconnect.suspended &&
              reconnect.pendingSeek == 200 && reconnect.pendingPaused == true && reconnect.confirmedPosition == 52)
        reconnect.didResume(session: firstSession, client: firstClient, at: 200)
        check("first resume without suspension starts its own finite bound", reconnect.reconnectDeadline == 215)
        reconnect.suspend(at: 205)
        check("a later willResume retires prior readiness without extending bound",
              reconnect.reconnectDeadline == 215 &&
              !reconnect.permitsReconnect(session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
                onCurrentSession: true, onCurrentClient: true, at: 206))
        weak var vanishedCandidate: ReconnectEndpoint?
        do {
            let candidate = ReconnectEndpoint()
            vanishedCandidate = candidate
            reconnect.suspend(at: 207)
        }
        check("weak candidate disappearance does not erase timeout", vanishedCandidate == nil &&
              reconnect.reconnectDeadline == 215 && reconnect.reconnectExpired(at: 215))
        reconnect.retire()
        check("retire clears attempt and denies stale ready proof", reconnect.reconnectDeadline == nil &&
              !reconnect.permitsReconnect(session: firstSession, client: firstClient, echoedOwner: owner.uuidString,
                onCurrentSession: true, onCurrentClient: true, at: 208))
        reconnect.begin(owner: other, position: 5, duration: 60)
        check("fresh explicit load has no previous reconnect attempt", reconnect.reconnectDeadline == nil && !reconnect.suspended)
        // The receiver may resume while the phone still displays a confirmed pause.
        var rebound = GoogleCastPlaybackPolicy()
        let binding = UUID(), staleBinding = UUID()
        rebound.begin(owner: owner, position: 42, duration: 600, at: 0)
        check("confirmed pauses need no polling", rebound.statusInterval(owned: true, paused: true, at: 1) == nil)
        rebound.suspend(at: 2)
        rebound.didResume(session: nextSession, client: nextClient, at: 4)
        rebound.resume(binding: binding, after: 20)
        check("a cached pause cannot suppress a fresh status request on rebind",
              rebound.statusInterval(owned: true, paused: true, at: 4) == 2)
        func report(_ sequence: UInt64, _ position: Double, on id: UUID, at uptime: TimeInterval = 5) -> Bool {
            rebound.sample(owner: owner, position: position, duration: 600, binding: id,
                           statusSequence: sequence, at: uptime)
        }
        check("no cached or stale-binding sample can settle rebind",
              !report(20, 42, on: binding) && !report(21, 50, on: staleBinding) &&
              !report(22, .nan, on: binding) && rebound.confirmedPosition == 42 &&
              rebound.statusInterval(owned: true, paused: true, at: 5) == 2)
        check("a fresh playing report resumes normal polling and returns the remote clock",
              report(23, 51, on: binding) && rebound.statusInterval(owned: true, paused: false, at: 6) == 5 &&
              rebound.localReturn(paused: false).play && rebound.localReturn(paused: false).position == 51)
        let unacknowledged = rebound.requestPaused(true)
        _ = rebound.seek(170)
        rebound.suspend(at: 7)
        rebound.didResume(session: nextSession, client: nextClient, at: 8)
        rebound.resume(binding: binding, after: 23)
        check("an in-flight pause and seek survive until this binding receives evidence",
              rebound.pendingPaused == true && rebound.pendingSeek == 170 && !report(23, 51, on: binding, at: 8))
        check("a current playing report supersedes a lost pre-disconnect pause and seek acknowledgement",
              report(24, 54, on: binding, at: 9) && rebound.pendingPaused == nil && rebound.pendingSeek == nil &&
              rebound.localReturn(paused: false).play && rebound.localReturn(paused: false).position == 54 &&
              !rebound.acknowledgePause(generation: unacknowledged))
        rebound.suspend(at: 10)
        rebound.didResume(session: nextSession, client: nextClient, at: 11)
        rebound.resume(binding: binding, after: 24)
        check("the first confirmed pause stops refresh traffic",
              report(25, 58, on: binding, at: 12) && rebound.statusInterval(owned: true, paused: true, at: 13) == nil)
        rebound.suspend(at: 14)
        rebound.didResume(session: nextSession, client: nextClient, at: 15)
        rebound.resume(binding: binding, after: 25)
        let newPause = rebound.requestPaused(true)
        _ = rebound.seek(90)
        check("commands sent after binding still require their own receipts",
              !report(26, 60, on: binding, at: 16) && report(27, 90, on: binding, at: 17) &&
              rebound.pendingPaused == true && rebound.acknowledgePause(generation: newPause))
        rebound.observePaused(true, freshAfterAcknowledgement: true)
        check("a new pause settles normally", rebound.statusInterval(owned: true, paused: true, at: 18) == nil)
        rebound.suspend(at: 20)
        rebound.didResume(session: nextSession, client: nextClient, at: 30)
        rebound.resume(binding: binding, after: 27)
        check("the original deadline bounds rebind requests even with a matching late report",
              rebound.reconnectExpired(at: 35) && !report(28, 97, on: binding, at: 35) &&
              rebound.statusInterval(owned: true, paused: true, at: 35) == nil)
        rebound.retire()
        check("retired bindings cannot request status", rebound.statusInterval(owned: true, paused: false, at: 36) == nil)

        let start = GoogleCastStartPolicy.self
        check("buffering alone cannot take playback away from the local engine",
              !start.canTransfer(playing: false, paused: false, currentReceipt: true))
        check("a playable state from a foreign load cannot take over",
              !start.canTransfer(playing: true, paused: false, currentReceipt: false))
        check("the owned receiver can take over playing or paused",
              start.canTransfer(playing: true, paused: false, currentReceipt: true)
                && start.canTransfer(playing: false, paused: true, currentReceipt: true))
        check("a dismissed device picker is not a playback failure",
              start.timeout(attemptedConnection: false, loadIssued: false) == nil)
        check("receiver connection and media failure have distinct guidance",
              start.timeout(attemptedConnection: true, loadIssued: false)?.contains("Wi-Fi") == true &&
              start.timeout(attemptedConnection: false, loadIssued: true)?.contains("source") == true)

        typealias Captions = GoogleCastCaptionPolicy
        let chosen = Captions.Selection.primary(id: 2, revision: 4, language: "en", title: "English")
        let route = UUID(), preview = UUID()
        let permission = GoogleCastLoadApproval(owner: owner, binding: route, preview: preview)
        func allows(owner current: UUID, binding: UUID, selected: UUID?, sameSession: Bool = true,
                    sameClient: Bool = true, sharing: Bool = true) -> Bool {
            permission.permits(owner: current, binding: binding, currentSession: sameSession, currentClient: sameClient,
                               selected: selected, sharing: sharing)
        }
        check("only this selected receiver and viewer preview can receive both addresses",
              allows(owner: owner, binding: route, selected: preview) &&
              !allows(owner: other, binding: route, selected: preview) &&
              !allows(owner: owner, binding: UUID(), selected: preview) &&
              !allows(owner: owner, binding: route, selected: preview, sameSession: false) &&
              !allows(owner: owner, binding: route, selected: preview, sameClient: false) &&
              !allows(owner: owner, binding: route, selected: UUID()) &&
              !allows(owner: owner, binding: route, selected: nil) &&
              allows(owner: owner, binding: route, selected: nil, sharing: false))
        check("a video-only approval cannot be upgraded later",
              !GoogleCastLoadApproval(owner: owner, binding: route, preview: nil).permits(owner: owner, binding: route,
                  currentSession: true, currentClient: true, selected: nil, sharing: true))
        let english = Captions.Track(id: 11, kind: .caption, language: "EN", title: "English")
        let audio = Captions.Track(id: 13, kind: .other)
        let otherText = Captions.Track(id: 15, kind: .text)
        func offer(_ selection: Captions.Selection? = nil, tracks: [Captions.Track]? = nil,
                   active: [Int]? = [13], current: Captions.Selection? = nil) -> Captions.Action {
            let captured = selection ?? chosen
            return Captions.action(for: captured, current: current ?? captured, owner: owner,
                                   tracks: tracks ?? [english, audio], active: active)
        }
        let french = Captions.Selection.primary(id: 8, revision: 5, language: "fr", title: "French")
        let publicTrack = Captions.Track(id: 16, kind: .shared)
        let approved = Captions.Selection.shared(preview)
        check("only a current, active, echoed public caption is confirmed",
              offer(approved, tracks: [audio, publicTrack], active: [13, 16]) == .active &&
              offer(approved, tracks: [audio, publicTrack], active: [13]) == .unavailable &&
              offer(approved, tracks: [audio, otherText], active: [13, 15]) == .unavailable &&
              offer(approved, tracks: [audio, publicTrack], active: [13, 16], current: .shared(UUID())) == .unavailable &&
              offer(approved, tracks: [audio, publicTrack], active: [13, 16], current: .off) == .off)
        var handoff = GoogleCastPlaybackPolicy()
        let waiting = offer(approved, tracks: [audio, publicTrack], active: [13])
        let confirmed = offer(approved, tracks: [audio, publicTrack], active: [13, 16])
        func step(_ action: Captions.Action, at uptime: Double, local: Double = 1, remote: Double = 1,
                  paused: Bool = true, receiverPaused: Bool = true,
                  canSeek: Bool = true) -> GoogleCastPlaybackPolicy.InitialTransferStep {
            handoff.initialTransferStep(action, localPosition: local, localPaused: paused,
                receiverPosition: remote, receiverPaused: receiverPaused, canSeek: canSeek, at: uptime)
        }
        handoff.begin(owner: owner, position: 1, duration: 50, sharingCaption: true, at: 100)
        check("a staged video without the requested track keeps playback local",
              step(waiting, at: 104) == .wait && handoff.initialTransferDeadline == 114)
        check("a receiver that starts unapproved audio is stopped",
              step(waiting, at: 104, paused: false, receiverPaused: false) == .reject)
        handoff.suspend(at: 105)
        check("a suspended receiver cannot release Play", step(confirmed, at: 106, paused: false) == .reject)
        handoff.resume()
        check("reconnect and repeated incomplete statuses cannot extend the first confirmation window",
              step(.off, at: 111) == .wait && step(offer(), at: 113) == .wait &&
              handoff.initialTransferDeadline == 114 && step(confirmed, at: 114) == .reject)
        handoff.begin(owner: owner, position: 1, duration: 50, sharingCaption: true, at: 100)
        check("a late first status cannot extend the load timeout",
              step(waiting, at: 159) == .wait && handoff.initialTransferDeadline == 160 &&
              step(confirmed, at: 160) == .reject)
        handoff.begin(owner: owner, position: 1, duration: 50, sharingCaption: true, at: 100)
        check("an exact track echo completes handoff once and allows later receiver changes",
              step(waiting, at: 101) == .wait && step(confirmed, at: 110.99) == .transfer &&
              handoff.initialTransferDeadline == nil && step(.off, at: 180) == .transfer)
        handoff.begin(owner: owner, position: 1, duration: 50, sharingCaption: true, at: 100)
        check("play once from the viewer's current point, then require aligned playing evidence",
              step(confirmed, at: 106, local: 7, paused: false) == .align(position: 7, paused: false) &&
              step(confirmed, at: 107, local: 8, paused: false) == .wait &&
              step(confirmed, at: 108, local: 9, remote: 9, paused: false, receiverPaused: false) == .transfer)
        handoff.begin(owner: owner, position: 1, duration: 50, sharingCaption: true, at: 100)
        check("a moved paused playhead is aligned without starting audio",
              step(confirmed, at: 103, local: 4) == .align(position: 4, paused: true) &&
              step(confirmed, at: 104, local: 4) == .wait && step(confirmed, at: 105, local: 4, remote: 4) == .transfer)
        handoff.begin(owner: owner, position: 1, duration: 50, sharingCaption: true, at: 100)
        check("a late Play cannot override pause, wrong progress or lost captions",
              step(confirmed, at: 103, paused: false) == .align(position: 1, paused: false) &&
              step(confirmed, at: 104) == .reject &&
              step(confirmed, at: 104, remote: 9, paused: false, receiverPaused: false) == .reject &&
              step(waiting, at: 104, paused: false, receiverPaused: false) == .reject)
        handoff.begin(owner: owner, position: 1, duration: 50, sharingCaption: true, at: 180)
        handoff.retire()
        check("retirement discards the pending caption", handoff.initialTransferDeadline == nil &&
              step(confirmed, at: 181, paused: false) == .reject)
        handoff.begin(owner: other, position: 1, duration: 50, at: 190)
        check("video-only approval and manual receiver offers do not require track confirmation",
              step(waiting, at: 200) == .transfer && step(offer(), at: 200) == .transfer)
        handoff.begin(owner: owner, position: 1, duration: 50, at: 200)
        check("video-only transfer aligns a later local seek while paused and keeps fractional seconds",
              step(.off, at: 201, local: 8.75) == .align(position: 8.75, paused: true) &&
              step(.off, at: 202, local: 8.75, remote: 8) == .wait &&
              step(.off, at: 203, local: 8.75, remote: 8.75) == .transfer)
        handoff.begin(owner: owner, position: 1, duration: 50, at: 200)
        check("video-only receiver cannot start on an old position or override a later pause",
              step(.off, at: 202, local: 3, paused: false) == .align(position: 3, paused: false) &&
              step(.off, at: 203, local: 4, remote: 4, receiverPaused: false) == .reject)
        handoff.begin(owner: owner, position: 1, duration: 50, at: 200)
        check("video-only transfer needs the matching playing report after alignment",
              step(.off, at: 202, local: 3, paused: false) == .align(position: 3, paused: false) &&
              step(.off, at: 203, local: 4, paused: false) == .wait &&
              step(.off, at: 204, local: 5, remote: 5, paused: false, receiverPaused: false) == .transfer)
        handoff.begin(owner: owner, position: 1, duration: 50, at: 200)
        check("an unseekable receiver stays local when it cannot match the current position",
              step(.off, at: 202, local: 12, canSeek: false) == .restricted)
        handoff.begin(owner: owner, position: 1, duration: 50, at: 200)
        check("an aligned receiver can play without an unsupported seek",
              step(.off, at: 202, paused: false, canSeek: false) == .play &&
              step(.off, at: 203, local: 2, remote: 2, paused: false, receiverPaused: false, canSeek: false) == .transfer)
        handoff.begin(owner: owner, position: 1, duration: 50, at: 200)
        check("invalid positions, unexpected play and timed-out loads cannot take over",
              step(.off, at: 201, local: .nan) == .reject &&
              step(.off, at: 201, remote: .infinity) == .reject &&
              step(.off, at: 201, receiverPaused: false) == .reject &&
              step(.off, at: 260) == .reject)
        typealias Problem = GoogleCastStartPolicy.Failure
        check("only cancellation is quiet and permission, timeout, connection and media failures differ",
              Problem.cancelled.message == nil &&
              Set([Problem.permission, .timeout, .connection, .playback, .control].compactMap(\.message)).count == 5)
        for active in [[13], [13, 11]] {
            check("a selection changed during connection cannot publish an old offer or active claim",
                  offer(active: active, current: .off) == .off &&
                  offer(active: active, current: french) == .unavailable &&
                  offer(active: active, current: .localOnly) == .unavailable &&
                  offer(active: active, current: .primary(id: 2, revision: 8, language: "en", title: "English")) == .unavailable)
        }
        check("only the receiver's own matching caption ID joins the active audio",
              offer() == .offer(owner: owner, ids: [13, 11]))
        check("an already active caption stays untouched", offer(active: [11, 13]) == .active)
        check("a receiver reporting several active text tracks cannot confirm a single choice",
              offer(tracks: [english, otherText, audio], active: [11, 13, 15]) == .unavailable)
        check("a different active text track is never replaced silently",
              offer(tracks: [english, otherText, audio], active: [13, 15]) == .unavailable)
        check("explicit Off and local-only subtitles never offer a remote change",
              offer(.off) == .off && offer(.localOnly) == .unavailable)
        check("no guesses about other active tracks or duplicate identifiers",
              offer(active: nil) == .unavailable && offer(active: [99]) == .unavailable &&
              offer(active: [13, 13]) == .unavailable && offer(tracks: [english, audio, audio]) == .unavailable &&
              offer(tracks: (0...128).map { .init(id: $0, kind: .other) } + [english]) == .unavailable)
        check("a receiver subtitle URL, ambiguous language and different title cannot match",
              offer(tracks: [audio, .init(id: 11, kind: .text, language: "en", title: "English")]) == .unavailable &&
              offer(tracks: [audio, english, .init(id: 12, kind: .caption, language: "en", title: "English")]) == .unavailable &&
              offer(.primary(id: 2, revision: 4, language: "en", title: "Commentary")) == .unavailable &&
              offer(.primary(id: 2, revision: 4, language: "", title: "English")) == .unavailable)
        check("stale receiver, local Off, replacement and ABA selection reject the old button",
              !Captions.permits(offer(), now: .offer(owner: other, ids: [13, 11]), selected: chosen, current: chosen) &&
              !Captions.permits(offer(), now: offer(), selected: chosen, current: .off) &&
              !Captions.permits(offer(), now: offer(), selected: chosen,
                  current: .primary(id: 3, revision: 4, language: "en", title: "English")) &&
              !Captions.permits(offer(), now: offer(), selected: chosen,
                  current: .primary(id: 2, revision: 5, language: "en", title: "English")) &&
              Captions.permits(offer(), now: offer(), selected: chosen, current: chosen))

        let native = URL(string:"http://127.0.0.1:53144")!
        let source = native.appendingPathComponent("\(hash)/0")
        check("relay pins actual native port", CastTorrentRelayPolicy.sourceIsPinned(source, nativeBase:native))
        check("relay rejects another listener", !CastTorrentRelayPolicy.sourceIsPinned(source, nativeBase:URL(string:"http://127.0.0.1:53145")!))
        check("relay never exposes settings", !CastTorrentRelayPolicy.sourceIsPinned(native.appendingPathComponent("settings"), nativeBase:native))
        let token = String(repeating:"b",count:64)
        let request = "GET /cast/\(token)/media.mp4 HTTP/1.1\r\nHost: 192.168.1.2:4321\r\nRange: bytes=10-19\r\n\r\n"
        check("token and range admitted", CastTorrentRelayPolicy.request(request,token:token) == .init(method:"GET",range:"bytes=10-19"))
        check("wrong token denied", CastTorrentRelayPolicy.request(request,token:String(repeating:"c",count:64)) == nil)
        check("query cannot select another upstream", CastTorrentRelayPolicy.request(request.replacingOccurrences(of:"media.mp4",with:"media.mp4?url=http://169.254.169.254"),token:token) == nil)
        check("encoded token path denied", CastTorrentRelayPolicy.request(request.replacingOccurrences(of:"/cast/",with:"/%63ast/"),token:token) == nil)
        check("request bodies denied", CastTorrentRelayPolicy.request(request.replacingOccurrences(of:"Range: bytes=10-19",with:"Content-Length: 1"),token:token) == nil)
        check("duplicate ranges denied", CastTorrentRelayPolicy.request(request.replacingOccurrences(of:"Range: bytes=10-19",with:"Range: bytes=10-19\r\nRange: bytes=20-29"),token:token) == nil)
        check("multi-range denied", CastTorrentRelayPolicy.request(request.replacingOccurrences(of:"bytes=10-19",with:"bytes=10-19,30-39"),token:token) == nil)
        if failures > 0 { print("\(failures) failures"); exit(1) }
        print("Google Cast owner, endpoint and relay policy checks passed")
    }
}
