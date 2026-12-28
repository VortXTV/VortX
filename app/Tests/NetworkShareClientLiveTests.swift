// Network share client against the local fixture server (test/fixtures/network-share-server.py).
// Run: scripts/test-network-shares.sh  (starts and stops the server itself)

import Foundation

private var failures = 0
private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
}

@main
enum NetworkShareClientLiveTests {
    static func main() async {
        guard let port = CommandLine.arguments.dropFirst().first else { print("usage: <port>"); exit(2) }
        let good = NetworkShareClient.Login(username: "me", password: "pw")
        let bad = NetworkShareClient.Login(username: "me", password: "nope")
        let dav = NetworkSharePolicy.rootURL("127.0.0.1:\(port)/dav")!
        let web = NetworkSharePolicy.rootURL("127.0.0.1:\(port)/web")!

        let folder = URL(string: "https://library.invalid/tracks/")!
        let share = NetworkShare(id: UUID(), name: "Test", kind: .http, url: folder.absoluteString,
                                 username: "", addedAt: Date())
        let entry = NetworkShareEntry(name: "Test.m4a", url: folder.appendingPathComponent("Test.m4a"),
                                      isFolder: false, size: 16)
        let listing = NetworkShareDirectory([entry], location: folder)
        if let item = listing.musicFiles(in: folder, share: share, maxBytes: 16).first {
            do {
                _ = try await NetworkShareClient.readMusic(item, login: good, maxBytes: 16, permitted: { false })
                check("a revoked music selection never starts a request", false)
            } catch { check("a revoked music selection never starts a request", error is CancellationError) }
            do {
                _ = try await NetworkShareClient.readMusic(item, login: good, maxBytes: 0, permitted: { false })
                check("a bad music byte limit cannot open a file", false)
            } catch { check("a bad music byte limit cannot open a file", error as? NetworkShareError == .invalidAddress) }
        } else { check("fixture contains a selectable track", false) }

        let davKind = try? await NetworkShareClient.detect(root: dav, login: good)
        check("a WebDAV share is detected", davKind == .webdav)
        let webKind = try? await NetworkShareClient.detect(root: web, login: good)
        check("a web folder is detected", webKind == .http)
        do { _ = try await NetworkShareClient.detect(root: dav, login: bad); check("a wrong password is refused", false) }
        catch { check("a wrong password is refused", error as? NetworkShareError == .unauthorized) }
        do { _ = try await NetworkShareClient.detect(root: NetworkSharePolicy.rootURL("127.0.0.1:1/x")!, login: good); check("a dead address is unreachable", false) }
        catch { check("a dead address is unreachable", error as? NetworkShareError == .unreachable) }

        let davRoot = try? await NetworkShareClient.list(dav, kind: .webdav, root: dav, login: good)
        check("WebDAV root lists its folder and video, not the image",
              davRoot?.map(\.name) == ["Films", "Arrival (2016).mkv"] && davRoot?.first?.isFolder == true)
        if let films = davRoot?.first {
            let inside = try? await NetworkShareClient.list(films.url, kind: .webdav, root: dav, login: good)
            check("a WebDAV subfolder opens", inside?.map(\.name) == ["Dune Part Two.mkv"])
        }
        let webRoot = try? await NetworkShareClient.list(web, kind: .http, root: web, login: good)
        check("web folder root lists folder and video", webRoot?.map(\.name) == ["Shows", "The Matrix (1999).mp4"])
        let hop = try? await NetworkShareClient.list(URL(string: "\(web.absoluteString)hop/")!, kind: .http, root: web, login: good)
        check("a redirect inside the share is followed with the login", hop?.map(\.name) == ["S01E01.mkv"])
        check("a redirected directory cannot donate captions to a different folder", hop?.first?.subtitles.isEmpty == true)
        let directShows = try? await NetworkShareClient.list(web.appendingPathComponent("Shows", isDirectory: true),
                                                            kind: .http, root: web, login: good)
        check("the actual directory supplies the sibling", directShows?.first?.subtitles.count == 1)
        for path in ["roundtrip", "partial", "encoded"] {
            let folder = web.appendingPathComponent(path, isDirectory: true)
            let listing = try? await NetworkShareClient.directory(folder, kind: .http, root: web, login: good)
            check("uncertain \(path) still permits direct browse but never grants matching",
                  listing?.allowsMatching == false && listing?.visible.map(\.name) == ["Bird.S01E01.mp4"]
                    && listing?.visible.first?.subtitles.isEmpty == true)
        }
        let switched = web.appendingPathComponent("roundtrip.mkv")
        let bounced = try? await NetworkShareClient.playbackRoute(switched, root: web, login: good)
        check("returning to the initial video cannot restore subtitle authority",
              bounced?.url == switched && bounced?.direct == false)
        let clean = try? await NetworkShareClient.directory(web, kind: .http, root: web, login: good)
        check("redirect history belongs to one request", clean?.allowsMatching == true)
        for (base, kind) in [(dav, NetworkShareKind.webdav), (web, .http)] {
            let privatePath = base.appendingPathComponent("Private", isDirectory: true)
            let directory = try? await NetworkShareClient.directory(privatePath, kind: kind, root: base, login: good)
            check("marked \(kind.label) folders still browse without matching",
                  directory?.allowsMatching == false && directory?.visible.map(\.name) == ["Family.S01E02.mkv"]
                    && directory?.visible.first?.subtitles.isEmpty == true)
        }
        do {
            _ = try await NetworkShareClient.list(URL(string: "\(dav.absoluteString)away/")!, kind: .webdav, root: dav, login: good)
            check("a redirect off the share is refused", false)
        } catch { check("a redirect off the share is refused", error as? NetworkShareError == .notAShare) }

        let matrix = URL(string: "\(web.absoluteString)The%20Matrix%20(1999).mp4")!
        let direct = try? await NetworkShareClient.resolveForPlayback(matrix, root: web, login: good)
        check("a file inside the share resolves to itself", direct == matrix)
        let moved = try? await NetworkShareClient.resolveForPlayback(URL(string: "\(web.absoluteString)moved.mkv")!, root: web, login: good)
        check("a redirect within the share resolves to its target", moved == matrix)
        do {
            _ = try await NetworkShareClient.resolveForPlayback(URL(string: "\(web.absoluteString)go-away.mkv")!, root: web, login: good)
            check("a file redirected off the share is refused", false)
        } catch { check("a file redirected off the share is refused", error as? NetworkShareError == .redirectedAway) }
        let arrival = URL(string: "\(dav.absoluteString)Arrival%20(2016).mkv")!
        let ranged = try? await NetworkShareClient.resolveForPlayback(arrival, root: dav, login: good)
        check("a server refusing HEAD is probed with a one-byte GET", ranged == arrival)
        do {
            _ = try await NetworkShareClient.resolveForPlayback(matrix, root: web, login: bad)
            check("playback with a wrong password is refused", false)
        } catch { check("playback with a wrong password is refused", error as? NetworkShareError == .unauthorized) }

        check("WebDAV caption is attached to the video only", davRoot?.last?.subtitles.count == 1)
        check("web folder captions remain beside their exact video", webRoot?.last?.subtitles.count == 1)
        func read(_ ending: String, login: NetworkShareClient.Login, current: Bool = true) async -> Data? {
            let url = web.appendingPathComponent("The Matrix (1999)." + ending)
            return try? await NetworkShareClient.readSubtitle(url, beside: matrix, root: web, login: login,
                                                             permitted: { current })
        }
        let plain = await read("en.srt", login: good)
        check("authenticated direct caption", plain == Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8))
        let refused = await read("en.srt", login: bad)
        let revoked = await read("en.srt", login: good, current: false)
        check("failed auth and retired grant are refused", refused == nil && revoked == nil)
        for suffix in ["fr.srt", "it.srt", "es.srt", "de.srt", "pt.srt"] {
            let result = await read(suffix, login: good)
            check("no redirects, partial or oversized subtitle bodies", result == nil)
        }

        if failures > 0 { print("\n\(failures) check(s) failed"); exit(1) }
        print("\nAll live network share checks passed")
    }
}
