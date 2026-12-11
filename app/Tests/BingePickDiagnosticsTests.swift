// BingePickDiagnosticsTests: the next-episode pick line and the chosen add-on row counts that tell why a binge
// left the add-on the viewer is watching. Compiles the real BingePickDiagnostics, StreamRanking and
// VXProbeRedaction with the peripheral stubs extracted from BingeSourceMemoryRaceContractTests. Run:
//
//   bash scripts/test-binge-language-continuity.sh

import Foundation

private var failures = 0
private func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
}

private func stream(_ json: String) -> CoreStream {
    try! JSONDecoder().decode(CoreStream.self, from: Data(json.utf8))
}

private func group(_ addon: String, _ streams: [CoreStream]) -> CoreStreamSourceGroup {
    CoreStreamSourceGroup(id: "https://\(addon.lowercased()).invalid", addon: addon, streams: streams)
}

@main
enum BingePickDiagnosticsTests {
    static func main() {
        SourcePreferences.stub = StubPrefs()
        pickLine()
        supplier()
        chosenAddonRows()
        print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }

    /// The incident pick: a raw torrent from another release of the chosen add-on, played through 127.0.0.1.
    private static func pickLine() {
        let hash = String(repeating: "ab", count: 20)
        let torrent = stream(#"{"infoHash":"\#(hash)","fileIdx":3,"name":"AIOStreams 1080p","behaviorHints":{"bingeGroup":"rel-B"}}"#)
        let local = URL(string: "http://127.0.0.1:11470/\(hash)/3")!
        let line = BingePickDiagnostics.describe(torrent, resolvedURL: local, season: 2, episode: 16,
            desiredAudio: "en", chosenBingeGroup: "rel-A", chosenAddon: "AIOStreams", supplyingAddon: "AIOStreams")
        expect(line.contains("addon=\(VXProbeRedaction.identityToken("AIOStreams"))"),
               "the pick line names the supplying add-on by its redaction token")
        expect(line.contains("priority=2"), "another release of the chosen add-on is continuity priority 2")
        expect(line.contains("class=torrent"), "a raw infoHash-only row is the torrent source class")
        expect(!line.lowercased().contains("aiostreams"), "the pick line never carries the raw add-on name")
        expect(line.contains("res=1080") && line.contains("sameRelease=false"), "the existing pick facts are kept")

        let sameRelease = stream(#"{"url":"https://cdn.invalid/rel-a.mkv","name":"Show 1080p WEB","behaviorHints":{"bingeGroup":"rel-A"}}"#)
        let same = BingePickDiagnostics.describe(sameRelease, resolvedURL: URL(string: "https://cdn.invalid/rel-a.mkv")!,
            season: 2, episode: 16, desiredAudio: "en", chosenBingeGroup: "rel-A", chosenAddon: "AIOStreams",
            supplyingAddon: "aiostreams")
        expect(same.contains("priority=3") && same.contains("class=debrid"),
               "the chosen release from the chosen add-on is priority 3; the ranking counts a plain HTTP link as instant")
        let pending = stream(#"{"url":"https://cdn.invalid/pending.mkv","name":"Show 1080p ⏳"}"#)
        let direct = BingePickDiagnostics.describe(pending, resolvedURL: URL(string: "https://cdn.invalid/pending.mkv")!,
            season: 2, episode: 16, desiredAudio: nil, chosenBingeGroup: nil, chosenAddon: "AIOStreams", supplyingAddon: "AIOStreams")
        expect(direct.contains("priority=2") && direct.contains("class=direct"),
               "a link the add-on marks as not cached is the direct class")

        let debrid = stream(#"{"url":"https://debrid.invalid/x.mkv","infoHash":"\#(hash)","name":"[RD+] 1080p","behaviorHints":{"bingeGroup":"rel-A"}}"#)
        let other = BingePickDiagnostics.describe(debrid, resolvedURL: URL(string: "https://debrid.invalid/x.mkv")!,
            season: 2, episode: 16, desiredAudio: "en", chosenBingeGroup: "rel-A", chosenAddon: "AIOStreams",
            supplyingAddon: "Debridio")
        expect(other.contains("priority=0") && other.contains("class=debrid"),
               "another add-on is priority 0 even with the same opaque group; a resolved torrent link is debrid")
        expect(other.contains("addon=\(VXProbeRedaction.identityToken("Debridio"))") && !other.lowercased().contains("debridio"),
               "the other add-on is also named only by its token")

        let usenet = stream(#"{"url":"https://nzb.invalid/get/1","name":"Usenet 1080p WEB"}"#)
        let unknown = BingePickDiagnostics.describe(usenet, resolvedURL: URL(string: "https://nzb.invalid/get/1")!,
            season: 2, episode: 16, desiredAudio: nil, chosenBingeGroup: nil)
        expect(unknown.contains("addon=- ") && unknown.contains("priority=-") && unknown.contains("class=usenet"),
               "an unknown supplier logs placeholders and the usenet class is still reported")
    }

    /// Identical rows from two add-ons: the binge ranking places the chosen add-on's copy first.
    private static func supplier() {
        let shared = stream(#"{"url":"https://cdn.invalid/shared.mkv","name":"Show 1080p"}"#)
        let only = stream(#"{"url":"https://cdn.invalid/only.mkv","name":"Show 720p"}"#)
        let groups = [group("Other", [shared, only]), group("Chosen", [shared])]
        expect(BingePickDiagnostics.supplyingAddon(of: shared, in: groups, chosenAddon: "chosen") == "Chosen",
               "a row the chosen add-on also carries is supplied by the chosen add-on")
        expect(BingePickDiagnostics.supplyingAddon(of: only, in: groups, chosenAddon: "Chosen") == "Other",
               "a row only another add-on carries is supplied by that add-on")
        expect(BingePickDiagnostics.supplyingAddon(of: shared, in: groups, chosenAddon: nil) == "Other",
               "without a chosen add-on the first carrying add-on in account order supplies the row")
        let missing = stream(#"{"url":"https://cdn.invalid/missing.mkv","name":"Show"}"#)
        expect(BingePickDiagnostics.supplyingAddon(of: missing, in: groups, chosenAddon: "Chosen") == nil,
               "a row no group carries has no supplier")
    }

    /// How many of the chosen add-on's rows enter the binge ranking and survive its user and language filters.
    private static func chosenAddonRows() {
        let english = stream(#"{"url":"https://cdn.invalid/en.mkv","name":"Show 1080p English"}"#)
        let french = stream(#"{"url":"https://cdn.invalid/fr.mkv","name":"Show 1080p French"}"#)
        let trailer = stream(#"{"ytId":"abc123XYZ","name":"Trailer"}"#)
        let raw = stream(#"{"infoHash":"\#(String(repeating: "cd", count: 20))","fileIdx":1,"name":"Show 1080p"}"#)
        let groups = [group("Other", [english]), group("AIOStreams", [english, french, trailer, raw])]
        let token = VXProbeRedaction.identityToken("aiostreams")
        let all = BingePickDiagnostics.chosenAddonRows(groups, chosenAddon: "aiostreams", desiredAudio: "en",
                                                       debridCachedHashes: [])
        expect(all == "addon=\(token) rows=4 afterUserFilters=3 afterLanguage=2",
               "rows, the playable rows kept by the user filters, then the language-compatible ones: \(all ?? "nil")")
        SourcePreferences.stub.noFiltersActive = false
        SourcePreferences.stub.instantOnly = true
        let instant = BingePickDiagnostics.chosenAddonRows(groups, chosenAddon: "aiostreams", desiredAudio: "en",
                                                           debridCachedHashes: [])
        expect(instant == "addon=\(token) rows=4 afterUserFilters=2 afterLanguage=1",
               "a user filter that drops the chosen add-on's uncached torrent is visible: \(instant ?? "nil")")
        SourcePreferences.stub = StubPrefs()
        expect(BingePickDiagnostics.chosenAddonRows(groups, chosenAddon: nil, desiredAudio: "en", debridCachedHashes: []) == nil
               && BingePickDiagnostics.chosenAddonRows(groups, chosenAddon: "", desiredAudio: "en", debridCachedHashes: []) == nil,
               "no chosen add-on means no row-count line")
        let absent = BingePickDiagnostics.chosenAddonRows([group("Other", [english])], chosenAddon: "aiostreams",
                                                          desiredAudio: nil, debridCachedHashes: [])
        expect(absent == "addon=\(token) rows=0 afterUserFilters=0 afterLanguage=0",
               "a chosen add-on with no rows for the episode reports zero rows")
        expect(!(all ?? "").lowercased().contains("aiostreams"), "the row-count line never carries the raw add-on name")
    }
}
