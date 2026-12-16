import Foundation

// Standalone policy fixture. Use the production CoreStream decoder, AddonSubtitle, profile identity
// and StreamSubtitleChoices with this minimal descriptor boundary.
struct CoreDescriptor {
    struct Manifest { let name: String }
    let transportUrl: String
    let providesStreams: Bool
    let providesMeta: Bool
    let manifest = Manifest(name: "Example")
    var baseUrl: String { transportUrl.replacingOccurrences(of: "/manifest.json", with: "") }
}

@main enum StreamSubtitleChoicesTests {
    static func main() throws {
        let host = "https://media.example.org"
        let base = "https://installed.example.org/manifest.json"
        let addon = CoreDescriptor(transportUrl: base, providesStreams: true, providesMeta: false)
        let session = UUID()
        let first = ["id": "normal", "lang": "fr", "url": host + "/dialogue.srt"]
        let second: [String: Any] = ["id": "signs", "lang": "fr", "label": "Signs",
                                     "forced": true, "url": host + "/signs.vtt"]
        func decode(_ subtitles: Any, fields: [String: Any] = [:]) throws -> CoreStream {
            var stream: [String: Any] = ["url": host + "/feature.mp4", "subtitles": subtitles,
                "behaviorHints": ["videoHash": "1234", "videoSize": 4200, "filename": "feature.mp4", "bingeGroup": "first"],
                "sources": ["a"], "opaque": ["kept": 42]]
            stream.merge(fields) { _, value in value }
            return try JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: stream))
        }
        let stream = try decode([first, false, ["id": "broken", "lang": "fr", "url": "file:///invalid.srt"], second,
            ["id": "normal", "lang": "fr", "url": host + "/duplicate.srt"],
            ["id": "other", "lang": "zh-Hant", "url": host + "/dialogue.srt"],
            ["lang": "es", "url": host + "/extra.srt", "headers": ["Example": "sample"]]] as [Any])
        precondition(stream.behaviorHints?.videoSize == 4200 && stream.behaviorHints?.videoHash == "1234")
        precondition(stream.behaviorHints?.bingeGroup == "first" && stream.sources == ["a"])
        func offered(_ indexed: [AddonSubtitle] = [], _ sources: [CoreDescriptor] = [addon],
                     disabled: Set<String> = [], current: UUID = session) -> [AddonSubtitle] {
            StreamSubtitleChoices.offered(by: stream, base: base, installed: sources,
                                          disabled: disabled, session: current, excluding: indexed)
        }
        let files = offered()
        precondition(files.map(\.id) == ["normal", "signs"] && files.map(\.lang) == ["fr", "fr"])
        precondition(!files[0].forced && files[1].forced && files[1].displayTitle == "Example · Signs")
        precondition(files.allSatisfy { $0.streamSession == session })
        var unlabelled = second
        unlabelled.removeValue(forKey: "label")
        let peers = StreamSubtitleChoices.offered(by: try decode([first, unlabelled] as [Any]),
            base: base, installed: [addon], disabled: [], session: session, excluding: [])
        precondition(peers[0].displayTitle != peers[1].displayTitle && peers[1].forced)
        let sibling = unlabelled.merging(["id": "second-signs", "url": host + "/second.srt"]) { _, value in value }
        let forced = StreamSubtitleChoices.offered(by: try decode([unlabelled, sibling]),
            base: base, installed: [addon], disabled: [], session: session, excluding: [])
        precondition(forced.count == 2 && forced[0].displayTitle != forced[1].displayTitle)
        let remaining = StreamSubtitleChoices.offered(by: try decode([unlabelled, sibling]),
            base: base, installed: [addon], disabled: [], session: session, excluding: [forced[0]])
        precondition(remaining == [forced[1]])
        for key in ["headers", "requestHeaders", "proxyHeaders", "drm", "drmInfo", "license", "licenseUrl"] {
            let restricted = try decode([first], fields: ["behaviorHints": [key: ["example": "demo"]]])
            precondition(restricted.streamSubtitles.isEmpty)
        }
        precondition(!offered(current: UUID()).contains(files[0]))
        precondition(offered([], []).isEmpty && offered([], [addon, addon]).isEmpty)
        precondition(offered(disabled: [base]).isEmpty)
        let same = AddonSubtitle(id: "normal", url: host + "/other.srt", lang: "fr",
            addonName: "Example", installedBaseURL: URL(string: addon.baseUrl)!)
        let different = AddonSubtitle(id: "normal", url: host + "/other.srt", lang: "fr",
            addonName: "Example", installedBaseURL: URL(string: "https://other.example.org")!)
        precondition(offered([same]) == [files[1]] && offered([different]) == files)
        precondition(offered([files[1]]) == [files[0]])
        for row in [["url": host + "/signed.vtt?temporary=1"], ["url": "https://other.example.org/captions.srt"],
                    ["url": host + "/feature.mp4"], ["lang": "fr\ncontrol"], ["url": "http://media.example.org/a.srt"]] {
            let invalid = try decode([first.merging(row) { _, new in new }])
            precondition(invalid.streamSubtitles.isEmpty)
        }
        for fields: [String: Any] in [["url": host + "/live.m3u8"], ["url": host + "/feature.mp4?foo=bar"],
              ["drm": true], ["ytId": "sample"], ["behaviorHints": ["proxyHeaders": ["request": ["Example": "value"]]]]] {
            let invalid = try decode([first], fields: fields)
            precondition(invalid.streamSubtitles.isEmpty)
        }
        let malformed = try decode("not a list")
        precondition(malformed.streamSubtitles.isEmpty && malformed.url == stream.url)
        print("PASS stream decoding, two French roles, provenance, generation, disabled, duplicates and unsupported sources")
    }
}
