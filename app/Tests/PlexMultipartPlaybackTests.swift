#if PLEX_MULTIPART_FIXTURES
import Foundation

@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    var playbackPositionSeconds: Double { get }
    func mediaDurationSeconds() -> Double
    func chapters() -> [MPVChapter]
    func ownsLoadResumeOrigin(seconds: Double) -> Bool
}

@MainActor
enum PlexMultipartPlaybackTests {
    final class Decoder: PlayerEngine, PlexMultipartDecoder {
        let opensAtOrigin: Bool
        var activeLoadToken: PlayerLoadToken?
        var playDelegate: MPVPlayerDelegate?
        var multipartPlayback: PlexMultipartPlayback?
        var playbackPositionSeconds = 0.0
        var measured = 0.0
        var origins: [Double] = []
        var seeks: [Double] = []
        var paused = false
        var accepts = true
        var rate = 1.0
        init(_ direct: Bool) { opensAtOrigin = direct }
        func mediaDurationSeconds() -> Double { measured }
        func chapters() -> [MPVChapter] { [.init(title: "Inside", start: 0.5)] }
        func loadPlexPart(_ url: URL, origin: Double) -> PlayerLoadToken {
            precondition(url.host == "127.0.0.1" && url.query == nil && url.path.hasPrefix("/buffered/"))
            let token = PlayerLoadToken()
            guard accepts else { return token }
            activeLoadToken = token
            multipartPlayback?.didLoad(url, token: token, on: self)
            origins.append(origin)
            playbackPositionSeconds = opensAtOrigin ? origin : 0
            return token
        }
        func seek(to seconds: Double) {
            if multipartPlayback?.seek(seconds, on: self) == true { return }
            seeks.append(seconds)
        }
        func seekForResume(to seconds: Double) {
            if multipartPlayback?.seek(seconds, on: self, resume: true) == true { return }
            seeks.append(seconds)
        }
        func ownsLoadResumeOrigin(seconds: Double) -> Bool { opensAtOrigin && origins.last == seconds }
        func pause() { paused = true }
        func play() { paused = false }
        func setSpeed(_ value: Double) { rate = value }
    }

    static func run(_ route: URL) {
        for opensAtOrigin in [false, true] {
            let decoder = Decoder(opensAtOrigin)
            var times: [Double] = [], durations: [Double] = []
            var ends = 0, failures = 0
            func record(_ name: String, _ value: Any?) {
                if let event = value as? PlayerTimePositionEvent { times.append(event.seconds) }
                if name == MPVProperty.duration, let d = value as? Double { durations.append(d) }
                if name == MPVProperty.endFileEof { ends += 1 }
                if name == MPVProperty.endFileError { failures += 1 }
            }
            #if PLEX_COORDINATOR_FIXTURES
            let coordinator = TestCoordinator()
            coordinator.player = decoder
            coordinator.onPropertyChange = { _, name, value, _ in record(name, value) }
            #endif
            func emit(_ name: String, _ data: Any? = nil, stale: PlayerLoadToken? = nil) {
                let token = stale ?? decoder.activeLoadToken!
                #if PLEX_COORDINATOR_FIXTURES
                coordinator.propertyChange(propertyName: name, data: data, loadToken: token)
                #else
                if let event = decoder.multipartPlayback?.event(name, data: data, token: token, on: decoder) {
                    record(event.0, event.1)
                }
                #endif
            }
            func clock(_ seconds: Double, settled: Bool = true) {
                decoder.playbackPositionSeconds = seconds
                emit(MPVProperty.timePos, PlayerTimePositionEvent(seconds: seconds, loadToken: decoder.activeLoadToken!,
                                                                 positionSettled: settled))
            }
            func load(_ start: Double) -> PlayerLoadToken {
                let token = PlexMultipartPlayback.load(route, on: decoder, origin: start, live: false, headers: nil, sidecar: nil)
                precondition(decoder.activeLoadToken == token)
                return token
            }
            let initial = load(0)
            emit(MPVProperty.duration, 3.0)
            clock(2.9)
            emit(MPVProperty.pause, true)   // AVPlayer can publish its end-of-item stop before EOF
            emit(MPVProperty.endFileEof)
            precondition(durations == [12] && ends == 0 && decoder.origins == [0,0] && !decoder.paused,
                         "a natural file boundary left the next part paused")
            emit(MPVProperty.endFileEof, stale: initial)
            emit(MPVProperty.duration, 3.0, stale: initial)
            emit(MPVProperty.duration, 5.0)
            clock(2.125)
            precondition(times.last == 5.125 && decoder.editionPositionSeconds == 5.125 && decoder.editionDurationSeconds() == 12)
            precondition(decoder.editionChapters().first?.start == 3.5)
            clock(4.98)
            emit(MPVProperty.endFileEof)
            emit(MPVProperty.duration, 4.0)
            clock(3.98)
            emit(MPVProperty.endFileEof)
            emit(MPVProperty.endFileEof)
            precondition(ends == 1 && failures == 0 && durations == [12,12,12] && times.last == 11.98)
            let endedOwner = decoder.activeLoadToken
            decoder.seek(to: 0)
            let canReplay = decoder.activeLoadToken != endedOwner && decoder.origins.last == 0
            _ = load(6.125)
            emit(MPVProperty.duration, 5.0)
            let beforeLanding = times
            clock(0.01)
            precondition(beforeLanding == times, "a pending resume published the wrong file position")
            precondition(decoder.ownsEditionResumeOrigin(seconds: 6.125) && !decoder.ownsEditionResumeOrigin(seconds: 3.125))
            precondition(decoder.origins.last == 3.125 && decoder.seeks == (opensAtOrigin ? [] : [3.125]))
            clock(3.125)
            precondition(times.last == 6.125)
            decoder.seek(to: 5)
            precondition(decoder.seeks.last == 2)
            emit(MPVProperty.pause, true)
            emit(MPVProperty.speed, 1.25)
            decoder.seek(to: 8)
            precondition(decoder.origins.last == 0 && decoder.paused && decoder.rate == 1.25)
            emit(MPVProperty.duration, 4.0)
            clock(1)
            precondition(times.last == 9)
            _ = decoder.multipartPlayback?.seek(-7.5, on: decoder, relative: true)
            precondition(decoder.origins.last == 1.5)
            emit(MPVProperty.duration, 3.0)
            clock(1.5)
            precondition(times.last == 1.5)
            emit(MPVProperty.endFileEof)
            precondition(failures == 1 && ends == 1)
            _ = load(3)
            emit(MPVProperty.duration, 7.0)
            precondition(failures == 2)
            _ = load(0)
            emit(MPVProperty.duration, 3.0)
            clock(2.95, settled: false)
            emit(MPVProperty.endFileEof)
            precondition(failures == 3 && ends == 1)
            _ = load(0)
            emit(MPVProperty.duration, 3.0)
            clock(2.95)
            decoder.accepts = false
            emit(MPVProperty.endFileEof)
            precondition(failures == 4 && ends == 1)
            decoder.accepts = true
            _ = load(9)
            emit(MPVProperty.duration, 4.0)
            clock(3.25)
            precondition(times.last == 11.25, "a settled first position delivered late must still advance the clock")
            precondition(canReplay, "a retained completed surface must accept explicit restart")
            decoder.seek(to: 8.5)
            let previousCount = times.count
            clock(3.25)
            precondition(previousCount == times.count, "a queued stale pre-seek position must not become progress")
            clock(0.7)
            precondition(times.last == 8.7)
            let untouched = load(3)
            for (live, headers, sidecar) in [(true, nil, nil), (false, ["X": "test"], nil), (false, nil, route)] as [(Bool, [String:String]?, URL?)] {
                let declined = PlexMultipartPlayback.load(route, on: decoder, origin: 0, live: live,
                                                           headers: headers, sidecar: sidecar)
                precondition(declined != untouched && decoder.activeLoadToken == untouched)
            }
            let plain = PlayerLoadToken()
            decoder.activeLoadToken = plain
            decoder.multipartPlayback?.didLoad(URL(string: "https://example.invalid/file.mp4")!, token: plain, on: decoder)
            precondition(decoder.multipartPlayback == nil)
        }
        print("PASS both origin modes, one clock, split seeks, stale callbacks, final EOF and rejected mounts")
    }
}
#endif
