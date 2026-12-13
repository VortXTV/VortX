import Foundation

// Executable contract for links that open VortX: the Apple twin of webapp/src/lib/vortxLink.ts and the Android
// VortXDeepLink.kt. Every case comes from the shared vectors file named by the first argument, so the three apps
// read and write the same links. Pure Foundation: no view, saved data or network. Run by scripts/test-vortx-link.sh.

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL  \(name)")
    }
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (\(failures - before) failed checks)")
}

// MARK: - Fixture shapes

private struct LinkFixture: Decodable, Equatable {
    let type: String
    let id: String
    let season: Int?
    let episode: Int?
    let t: Int?
    let play: Bool

    /// The twin's own value, or nil when the fixture names half an episode, which this twin's type cannot hold.
    var link: VortXLink? {
        let pair: VortXLink.Episode?
        switch (season, episode) {
        case let (season?, episode?): pair = VortXLink.Episode(season: season, episode: episode)
        case (nil, nil): pair = nil
        default: return nil
        }
        return VortXLink(type: type, id: id, episode: pair, startSeconds: t, intent: play ? .play : .open)
    }

    static func from(_ link: VortXLink) -> LinkFixture {
        LinkFixture(type: link.type, id: link.id, season: link.episode?.season, episode: link.episode?.episode,
                    t: link.startSeconds, play: link.intent == .play)
    }
}

private struct ParseVector: Decodable { let id: String; let url: String; let link: LinkFixture? }
private struct BuildVector: Decodable { let id: String; let link: LinkFixture; let app: String?; let web: String? }
private struct VideoFixture: Decodable { let id: String; let season: Int; let episode: Int }
private struct Want: Decodable { let season: Int; let episode: Int }
private struct EpisodeVector: Decodable { let id: String; let want: Want; let videos: [VideoFixture]; let videoId: String? }
private struct Limits: Decodable {
    let maxIdScalars: Int; let maxDigits: Int; let maxSeason: Int; let maxEpisode: Int; let maxSeconds: Int
}
private struct Vectors: Decodable {
    let schema: String
    let version: Int
    let limits: Limits
    let parse: [ParseVector]
    let build: [BuildVector]
    let episode: [EpisodeVector]
}

@main
struct VortXLinkTests {
    @MainActor static func main() {
        let path = CommandLine.arguments.dropFirst().first ?? "scripts/tests/fixtures/vortx-link-vectors.json"
        guard let data = FileManager.default.contents(atPath: path),
              let vectors = try? JSONDecoder().decode(Vectors.self, from: data) else {
            print("FAIL  cannot read the vectors file at \(path)")
            exit(1)
        }

        group("the vectors file is the one this twin reads") {
            check("schema", vectors.schema == "vortx.link.vectors")
            check("version", vectors.version == 1)
            check("id limit", vectors.limits.maxIdScalars == VortXLink.maxIDScalars)
            check("digit limit", vectors.limits.maxDigits == VortXLink.maxDigits)
            check("season limit", vectors.limits.maxSeason == VortXLink.maxSeason)
            check("episode limit", vectors.limits.maxEpisode == VortXLink.maxEpisode)
            check("time limit", vectors.limits.maxSeconds == VortXLink.maxSeconds)
        }

        group("parse: every shared vector") {
            check("parse has vectors", !vectors.parse.isEmpty)
            for v in vectors.parse {
                let parsed = VortXLink.parse(v.url)
                check("\(v.id)", parsed.map(LinkFixture.from) == v.link)
            }
        }

        group("parse: a URL value reads the same as its text") {
            for v in vectors.parse {
                guard let url = URL(string: v.url), url.absoluteString == v.url else { continue }
                check("\(v.id) as URL", VortXLink.parse(url).map(LinkFixture.from) == v.link)
            }
        }

        group("parse: VortX Lite reads its own scheme and not the other app's") {
            check("lite open", VortXLink.parse("vortx-lite://open?type=movie&id=tt1", scheme: "vortx-lite")
                == VortXLink(type: "movie", id: "tt1"))
            check("lite refuses vortx", VortXLink.parse("vortx://open?type=movie&id=tt1", scheme: "vortx-lite") == nil)
            check("lite still reads the web form",
                  VortXLink.parse("https://vortx.tv/watch/movie/tt1", scheme: "vortx-lite") == VortXLink(type: "movie", id: "tt1"))
            check("lite builds its own scheme",
                  VortXLink(type: "movie", id: "tt1").appURLString(scheme: "vortx-lite") == "vortx-lite://open?type=movie&id=tt1")
        }

        group("build: every shared vector, and the result reads back") {
            check("build has vectors", !vectors.build.isEmpty)
            for v in vectors.build {
                guard let link = v.link.link else {
                    // Half an episode: this twin's type cannot hold it, so it can never be built.
                    check("\(v.id) is refused everywhere", v.app == nil && v.web == nil)
                    continue
                }
                check("\(v.id) app", link.appURLString() == v.app)
                check("\(v.id) web", link.webURLString == v.web)
                guard let app = v.app, let web = v.web else { continue }
                let canonical = VortXLink(type: link.type, id: link.id, episode: link.episode,
                                          startSeconds: link.startSeconds == 0 ? nil : link.startSeconds, intent: link.intent)
                check("\(v.id) app reads back", VortXLink.parse(app) == canonical)
                check("\(v.id) web reads back", VortXLink.parse(web) == canonical)
            }
        }

        group("build: every accepted parse vector round trips through both forms") {
            for v in vectors.parse {
                guard let link = v.link?.link else { continue }
                check("\(v.id) app", link.appURLString().flatMap { VortXLink.parse($0) } == link)
                check("\(v.id) web", link.webURLString.flatMap { VortXLink.parse($0) } == link)
            }
        }

        group("episode: found by its numbers in the title's own videos") {
            check("episode has vectors", !vectors.episode.isEmpty)
            for v in vectors.episode {
                let rows = v.videos.map { VortXLink.EpisodeRow(id: $0.id, season: $0.season, episode: $0.episode) }
                let found = VortXLink.videoID(for: VortXLink.Episode(season: v.want.season, episode: v.want.episode), in: rows)
                check("\(v.id)", found == v.videoId)
            }
            // A video with no numbers yet is never the linked episode.
            let partial = [VortXLink.EpisodeRow(id: "a", season: nil, episode: 2), VortXLink.EpisodeRow(id: "b", season: 1, episode: nil),
                           VortXLink.EpisodeRow(id: "c", season: 1, episode: 2)]
            check("rows without numbers are skipped", VortXLink.videoID(for: .init(season: 1, episode: 2), in: partial) == "c")
        }

        group("a link never asks for playback to start by itself") {
            let play = VortXLink.parse("vortx://open?type=movie&id=tt1&play=1")
            check("play intent read", play?.intent == .play)
            check("open is the default", VortXLink.parse("vortx://open?type=movie&id=tt1")?.intent == .open)
            check("only the title page opens", VortXLink.Intent.allCases.allSatisfy { !$0.startsPlaybackWithoutATap })
        }

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
