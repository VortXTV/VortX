// Compile with SourcesShared/{ReceiverURLPolicy,AirPlayVideoPolicy}.swift. No media, device or network.
import Foundation

@main private enum AirPlayVideoPolicyTests {
    static func main() {
        typealias Policy = AirPlayVideoPolicy
        for ext in ["mp4", "m4v", "MOV", "m3u8"] {
            let video = URL(string: "https://media.example/movie.\(ext)")!
            precondition(Policy.permits(video, headers: nil))
            precondition(Policy.permits(video, headers: [:]))
            precondition(!Policy.permits(video, headers: ["X-Private": "fixture"]))
        }
        precondition(Policy.permits(URL(string: "https://media.example/videos/streaming/demo/master.m3u8")!,
                                    headers: nil))
        for source in [
            "file:///movie.mp4", "http://media.example/movie.mp4", "vortx-plex://media.example/movie.mp4",
            "https://localhost/movie.mp4", "https://foo.localhost./movie.mp4",
            "https://127.1/movie.mp4", "https://127.0.0.1:1234/master.m3u8",
            "https://192.168.1.2/movie.mp4", "https://nas.local/movie.mp4",
            "https://[::1]/master.m3u8", "https://[::ffff:127.0.0.1]/movie.mp4",
            "https://media.example/movie.mp4?token=fixture", "https://user@media.example/movie.mp4",
            "https://media.example/movie.mp4#private", "https://media.example/movie.mp4?movie.m3u8",
            "https://media.example/movie.mkv", "https://media.example/movie.webm",
            "https://media.example/movie.mp3", "https://media.example/stream",
            "https://nas.lan/movie.mp4", "https://media.home.arpa/movie.mp4",
            "https://media.example/live/fixture/viewer/23.m3u8",
            "https://media.example/prefix/series/fixture/viewer/23.mp4",
            "https://media.example/%6dovie/fixture/viewer/23.mp4",
            "https://media.example/token/fixture/master.m3u8",
            "https://media.example/watch%3Fsession%3Dfixture/master.m3u8"
        ] {
            precondition(!Policy.permits(URL(string: source)!, headers: nil), "unexpected AirPlay eligibility")
        }
        // A picker or an audio route alone never establishes external video.
        precondition(Policy.action(eligible: true, nativeReady: false, canPrepare: true,
                                   externalVideo: false) == .prepare)
        precondition(Policy.action(eligible: true, nativeReady: false, canPrepare: false,
                                   externalVideo: false) == .waiting)
        precondition(Policy.action(eligible: false, nativeReady: true, canPrepare: true,
                                   externalVideo: false) == .audioOnly)
        precondition(Policy.action(eligible: true, nativeReady: true, canPrepare: false,
                                   externalVideo: false) == .picker)
        precondition(Policy.action(eligible: true, nativeReady: true, canPrepare: false,
                                   externalVideo: true) == .playing)
        // Disconnect keeps the native player and clock, even if a second engine could start.
        precondition(Policy.action(eligible: true, nativeReady: true, canPrepare: true,
                                   externalVideo: false) == .picker)
        // Native video, an AirPlay sound route and a mirrored display are independent signals.
        func output(videoReady: Bool = false, external: Bool = false, blocked: Bool = false,
                    mirrored: Bool = false, audio: Bool = false) -> Policy.Output {
            Policy.output(videoReady: videoReady, externalPlayback: external,
                          protectionBlocked: blocked, mirrored: mirrored, airPlayAudio: audio)
        }
        precondition(output() == .local)
        precondition(output(videoReady: true) == .local)
        precondition(output(audio: true) == .audioOnly)
        precondition(output(videoReady: true, audio: true) == .audioOnly)
        precondition(output(mirrored: true) == .mirrored)
        precondition(output(mirrored: true, audio: true) == .mirrored)
        precondition(Policy.output(videoReady: false, externalPlayback: false, protectionBlocked: false,
                                   mirrored: false, airPlayAudio: true, captured: true) == .captured)
        precondition(Policy.output(videoReady: true, externalPlayback: true, protectionBlocked: false,
                                   mirrored: false, airPlayAudio: true, captured: true) == .externalVideo)
        precondition(output(videoReady: true, external: true, mirrored: true, audio: true) == .externalVideo)
        precondition(output(videoReady: true, external: true) == .externalVideo)
        precondition(output(videoReady: true, external: true, blocked: true, mirrored: true) == .restricted)
        precondition(output(blocked: true, audio: true) == .restricted)
        // A demotion or a new, ineligible item cannot inherit the previous player's video status.
        precondition(output(external: true) == .local)
        precondition(output(external: true, audio: true) == .audioOnly)
        precondition(output(videoReady: true, external: true, audio: true) == .externalVideo)
        precondition(output(videoReady: true, audio: true) == .audioOnly)
        precondition(output(videoReady: true) == .local)
        print("AirPlay video source and route checks passed")
    }
}
