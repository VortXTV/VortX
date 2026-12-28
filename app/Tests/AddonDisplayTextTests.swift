import Foundation

/// Run with AddonDisplayText.swift, AddonSourceDisplay.swift, SourcePresentationPolicy.swift and the repository root as argument.
@main
private enum AddonDisplayTextTests {
    static func main() throws {
        var checks = 0, failures = 0
        func expect(_ value: Bool, _ label: String) {
            checks += 1
            if !value { print("FAIL", label); failures += 1 }
        }
        func plain(_ value: String) -> String {
            String(value.unicodeScalars.filter { !$0.properties.isBidiControl })
        }
        let name = "M&amp;amp;M &mdash; L&#x2019;été &#38; &#128640;"
        expect(name.addonDisplayText == "M&M — L’été & 🚀", "two passes of named and numeric references")
        expect(name.hasPrefix("M&amp;amp;"), "original value retained")
        expect("&#x26;quot;Go&amp;quot;".addonDisplayText == "\"Go\"", "mixed escaping")
        expect("&amp;amp;amp;".addonDisplayText == "&amp;", "no unbounded expansion")
        expect("Zo&euml; &copy; &hellip; &euro; &nbsp;ok".addonDisplayText == "Zoë © … €  ok", "named entities")
        let literal = "R&D &amplify; &amp &#xD800; &#x110000; &#-1; &#x; &#12345678901234567890;"
        expect(literal.addonDisplayText == literal, "invalid scalars and incomplete or unknown references remain literal")
        expect("&lt;em&gt;A&lt;/em&gt; **[B]**".addonDisplayText == "<em>A</em> **[B]**", "literal markup")
        expect("A\r\nB&#10;C\tD\u{2028}E\u{2029}F".addonDisplayParagraph == "A\nB\nC D\nE\nF", "paragraph breaks")
        expect("A\nB\rC&#13;&#10;D".addonDisplayText == "A B C D", "single-line breaks")
        expect("A\u{0}\u{85}\u{9f}\u{fffe}&#x1B;&#x202E;&#x2069;\u{200B}\u{FEFF}B".addonDisplayText == "A B",
               "raw and decoded controls removed")
        let unicode = "ఆకాశం 👩🏽‍💻 e\u{301} 東京 ❤️"
        expect(unicode.addonDisplayText == unicode, "raw scripts, emoji joins and combining marks preserved")
        let mixed = "العربية S02E03 · 1080p\nעברית 5.1"
        let shown = mixed.addonDisplayParagraph
        expect(plain(shown) == mixed && shown.contains("\u{2066}S02E03\u{2069}") && shown.contains("\u{2066}5.1\u{2069}"),
               "isolate numeric chunks within mixed scripts")
        expect(shown.split(separator: "\n").allSatisfy { $0.hasPrefix("\u{2068}") && $0.hasSuffix("\u{2069}") },
               "independent balanced paragraphs")
        expect(plain("می\u{200C}بینم ١٢".addonDisplayText) == "می\u{200C}بینم ١٢", "non-joining text and Arabic digits")
        expect("🇬🇧".addonDisplayText == "🇬🇧", "supported Apple flag remains intact")
        expect(AddonDisplayText.render("🇬🇧🇫🇷", supportsFlag: { _ in false },
                                        regionName: { $0 == "GB" ? "Britain" : nil }) == "[Britain][FR]",
               "unsupported flags become readable names or region codes")
        expect(AddonDisplayText.render("🇬🇧🇬🇧", supportsFlag: { _ in true }) == "🇬🇧🇬🇧", "adjacent supported flags")
        let part = AddonDisplayText.isolate("ع 5.1\nB\n\nالعربية")
        expect(part == "ع 5.1".addonDisplayText + "\nB\n\n" + "العربية".addonDisplayText,
               "split full-reader focus stops keep isolates within each paragraph")
        let machine = "https://example.invalid/a?x=1&amp;y=2"
        expect(machine.addonDisplayText == machine, "URL text not rewritten")
        expect("Part &amp; One \(machine)".addonDisplayText == "Part & One \(machine)", "preserve embedded URL")
        expect("https&#58;//example.invalid/".addonDisplayText == "https&#58;//example.invalid/", "no manufactured URL")
        let filename = "Film.&amp;.mkv"
        expect(filename.addonDisplayText == filename, "embedded filename not rewritten")
        expect("file&#58;local.txt data&#58;text".addonDisplayText == "file&#58;local.txt data&#58;text", "don't manufacture schemes")
        expect("A<br>B&lt;BR /&gt;C&amp;lt;br/&amp;gt;D".addonDisplayParagraph == "A\nB\nC\nD", "safe line breaks")
        expect("A<BR/>B<br> C".addonDisplayText == "A B  C", "single-line safe breaks")
        expect("A<br lang='x'>B".addonDisplayParagraph == "A<br lang='x'>B", "other markup inert")
        expect("עברית café".addonDisplayText.contains("\u{2066}café\u{2069}"), "mixed Latin accents stay together")
        expect("العربية seeders: 12".addonDisplayText.withoutDisplayIsolates == "العربية seeders: 12",
               "speech filtering sees seeder tokens intact")
        let player = AddonSourceDisplay.lines
        expect(player("A&amp;B", "BBC&lt;br&gt;العربية 1080p", nil).map(\.withoutDisplayIsolates)
               == ["A&B", "BBC", "العربية 1080p"], "player lines decoded after admission")
        expect(player("auth\nunsafe", "user&commat;example.invalid", filename).isEmpty, "raw and encoded private lines suppressed")
        expect(player("pass&#119;ord&colon;\nprivate", "Clip", nil) == ["Clip"], "encoded private headings still hide following values")
        for heading in ["token&#58;", "token&amp;#58;", "token&colon;", "key&#61;", "ApiKey&#58;", "tok&#101;n&#58;"] {
            expect(player(heading, "ExampleValue\nFriendly", nil) == ["Friendly"], "private heading across fields: \(heading)")
        }
        expect(player("to&#107;en&#58;&lt;br&gt;ExampleValue&lt;br&gt;Friendly", nil, nil) == ["Friendly"],
               "decoded private heading on embedded line")
        expect(player("password:", "&#x200B;\nExampleValue\nFriendly", nil) == ["Friendly"],
               "invisible separators cannot consume a private heading")
        expect(player(nil, nil, filename) == [filename], "player preserves raw filenames")
        let lines = SourcePresentationPolicy.text(name: nil, description: " ", filename: filename)
        expect(lines == [filename], "filename fallback retains exact bytes")
        expect(SourcePresentationPolicy.text(name: name.addonDisplayParagraph, description: nil, filename: filename)
               == ["M&M — L’été & 🚀"], "display authored text only")
        expect(String(repeating: "🎥", count: 8193).addonDisplayText == String(repeating: "🎥", count: 8192) + "…",
               "input bounded by Unicode scalars")
        expect(String(repeating: "&", count: 100_000).addonDisplayText.count == 8193, "hostile ampersands bounded")
        expect(String(repeating: "X", count: 8192).addonDisplayText.count == 8192, "exact boundary")
        var probes = 0
        _ = AddonDisplayText.render(String(repeating: "🇦🇦", count: 2048), supportsFlag: { _ in probes += 1; return false })
        expect(probes == 1, "one font probe per unique pair per field")
        let full = String(repeating: "A", count: 248) + "&amp;" + String(repeating: "B", count: 7936) + "&amp;amp;tail"
        expect(AddonDisplayText.fullSynopsis(full) == String(repeating: "A", count: 248) + "&" + String(repeating: "B", count: 7936) + "&tail",
               "full synopsis decodes across display page boundaries without truncation")
        let raw = ["Café &amp; Film", "Café & Film"]
        expect(Set(raw).count == 2 && Set(raw.map(\.addonDisplayText)).count == 1, "display-equivalent actions stay separate")

        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("app")
        func read(_ file: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(file + ".swift"), encoding: .utf8)
        }
        let store = try read("SourcesShared/AddonStoreView")
        expect(store.contains("addon.name.addonDisplayText") && store.contains("addon.summary.addonDisplayParagraph")
               && store.contains("installAddon(urlString: addon.transportUrl") && store.contains("$0.name.lowercased().contains(q)"),
               "store uses plain display names and retains raw selection and matching")
        expect(store.components(separatedBy: "FlowLayout(spacing: 6, constrainOversizedItems: true)").count == 3,
               "long add-on badges respect compact and regular widths")
        let pairing = try read("SourcesShared/AddonPairingView")
        expect(!pairing.contains("Text(pageUrl)") && !pairing.contains("row.name ?? row.url")
               && pairing.contains("openURL(") && pairing.contains("isCurrent(") && pairing.contains("pageForOpening("),
               "pairing omits raw links and opens on explicit current action")
        expect(pairing.contains("AddonSourceDisplay.lines(name: row.name") && pairing.contains(".privacySensitive()"),
               "pairing labels hide private values and redact the QR")
        let installed = try read("SourcesShared/AddonsView")
        expect(installed.contains("addon.manifest.name.addonDisplayText") && installed.contains(".accessibilityLabel(\"Add-on manifest URL\")"),
               "installed add-ons and URL field have accessible labels")
        for file in ["SourcesTV/DetailView", "SourcesiOS/iOSDetailView"] {
            let detail = try read(file)
            expect(detail.contains(".addonDisplayParagraph") && detail.contains(".addonDisplayText")
                   && detail.contains("StreamRanking.spokenSourceText") && detail.contains(".withoutDisplayIsolates"), "\(file) visual and spoken details")
        }
        for file in ["SourcesShared/CatalogPreferences", "SourcesShared/GlassEpisodeCard", "SourcesTV/SharedUI",
                     "SourcesiOS/CinemaPresentation", "SourcesiOS/FeaturedHeroView", "SourcesiOS/iOSRootView",
                     "SourcesTV/TVSourceRowBadgeLine", "SourcesiOS/iOSSourceRowBadges", "SourcesShared/SourceRowBadges"] {
            let source = try read(file)
            expect(source.contains(".addonDisplayText"), "\(file) display sinks")
        }
        expect(installed.contains(".accessibilityLabel(\"Update manifest URL for ") && !installed.contains("Text(addon.host)"),
               "manifest updates labelled and no raw host fallback")
        for file in ["Sources/PlayerScreen", "SourcesTV/TVPlayerView", "Sources/Player/PlaybackInfoReadout",
                     "SourcesShared/SourceBadgeSettings", "SourcesiOS/DownloadQualityPickerView",
                     "SourcesShared/PlayerBrowserView", "SourcesShared/PlayerBrowseMenu"] {
            let source = try read(file)
            expect(source.contains("AddonSourceDisplay.") || source.contains(".addonDisplayText"), "\(file) player or download labels")
        }
        let mac = try read("SourcesiOS/iOSRootView")
        expect(mac.contains("layoutDirection == .rightToLeft") && mac.contains("chevron.forward"), "Mac arrows follow layout")
        let tv = try read("SourcesTV/DetailView")
        expect(tv.contains("layoutDirection: layoutDirection"), "TV uses the actual grid direction")
        let theme = try read("SourcesShared/Theme")
        expect(theme.contains(".accessibilityAddTraits(.isHeader)"), "headings expose the header trait")
        print("AddonDisplayTextTests \(checks - failures)/\(checks) passed")
        if failures > 0 { exit(1) }
    }
}
