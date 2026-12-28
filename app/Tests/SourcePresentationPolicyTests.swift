import Foundation

@main
enum SourcePresentationPolicyTests {
    static func main() {
        let name = "⚡ AIOStreams\n4K · 🇬🇧"
        let description = "🎞️ Episode 01\r\n💾 12.3 GB\n  [RD+] **original**\n"
        precondition(SourcePresentationPolicy.text(name: name, description: description, filename: "discard.mkv") == [name, description])
        precondition(SourcePresentationPolicy.text(name: nil, description: description, filename: "discard.mkv") == [description])
        precondition(SourcePresentationPolicy.text(name: " \n", description: nil, filename: "Episode.01.mkv") == ["Episode.01.mkv"])
        precondition(SourcePresentationPolicy.text(name: nil, description: nil, filename: nil).isEmpty)
        precondition(SourcePresentationPolicy.text(name: "same", description: "same", filename: nil) == ["same", "same"])
        precondition(SourcePresentationPolicy.label(name: "  AIOStreams \n4K", description: "ignored") == "AIOStreams")
        precondition(SourcePresentationPolicy.label(name: "\n", description: "  Episode 9 \nother") == "Episode 9")
        precondition(SourcePresentationPolicy.label(name: nil, description: nil) == "Source")
        precondition(SourcePresentationPolicy.label(name: " ", description: " \n") == "Source")
        precondition(SourcePresentationPolicy.mobileHeroHeight(width: 390, viewport: 800) == 624)
        precondition(SourcePresentationPolicy.mobileHeroHeight(width: 820, viewport: 1100) == 660)
        precondition(SourcePresentationPolicy.mobileHeroHeight(width: 800, viewport: 390) == 360)
        precondition(SourcePresentationPolicy.mobileHeroHeight(width: 0, viewport: 0) == 420)
        precondition(SourcePresentationPolicy.mobileHeroHeight(width: 390, viewport: .nan) == 420)
        precondition(SourcePresentationPolicy.mobileHeroActionOverlap(width: 390, viewport: 800) == 26)
        precondition(SourcePresentationPolicy.mobileHeroActionOverlap(width: 820, viewport: 1100) == 0)
        precondition(SourcePresentationPolicy.mobileHeroActionOverlap(width: 800, viewport: 390) == 0)
        precondition(SourcePresentationPolicy.mobileHeroActionOverlap(width: 0, viewport: 0) == 0)
        precondition(SourcePresentationPolicy.mobileHeroActionOverlap(width: .nan, viewport: 800) == 0)
        let rows = SourcePresentationPolicy.playerText
        let release = "🎬 Example.Series.S01E02.2160p.WEB-DL.HEVC.Multi.Group.mkv"
        precondition(rows("Demo 4K", "\(release)\n⚡ Dolby 5.1\n2.1 GB\n⚡ Dolby 5.1", nil) ==
            ["Demo 4K", release, "⚡ Dolby 5.1", "2.1 GB"])
        precondition(rows("https://example.test/private", "Authorization: Bearer sample\n\(release)\nkey=value", nil) == [release])
        precondition(rows(nil, nil, "Movie.File.mkv") == ["Movie.File.mkv"])
        precondition(rows(nil, "someone@example.test\nmagnet:?xt=abc\n/Users/Example/file\n\(String(repeating: "a", count: 40))", nil).isEmpty)
        precondition(rows("Demo", "name\u{202e}hidden\n2.1 GB", nil) == ["Demo", "2.1 GB"])
        for unsafe in ["PIN: 1234", "PIN1234", "Code9978", "Username: Alice", "Account 123456", "AuthToken: abc123",
                       "Basic Zm9vOmJhcg", "example.test/private/path", "Cookie: example",
                       "12345678-1234-1234-1234-123456789012", "API Key: example"] {
            precondition(rows(unsafe, "\(unsafe)\n\(release)", nil) == [release])
            precondition(rows(nil, nil, unsafe).isEmpty)
        }
        func selected(_ rows: [(String, [String])], stream: String?, provider: String? = nil) -> String? {
            let url = URL(string: "https://example.test/movie")
            return SourcePresentationPolicy.playerSelection(
                groups: rows, stream: stream, url: url,
                eligible: { provider == nil || $0 == provider }, direct: { _ in url }
            )?.id
        }
        let groups = [("first", ["same"]), ("second", ["same"])]
        precondition(selected(groups, stream: "same") == nil)
        precondition(selected(groups, stream: nil) == nil)
        precondition(selected(groups, stream: "same", provider: "second") == "second")
        precondition(selected(groups, stream: "revoked", provider: "second") == nil)
        precondition(selected([("one", ["a", "a"])], stream: "a") == nil)
        precondition(selected([("one", ["a"])], stream: nil) == "one")
        precondition(rows("PIN:", "\n123456\nPassword:\nsample-value\n1080p / HEVC / English", nil)
                     == ["1080p / HEVC / English"])
        for header in ["SessionToken:", "ClientSecret:"] {
            precondition(rows(header, "sample-value\n1080p / HEVC / English", nil) == ["1080p / HEVC / English"])
        }
        print("Source presentation: 55 checks passed")
    }
}
