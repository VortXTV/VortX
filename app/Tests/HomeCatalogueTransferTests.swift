import Foundation

/// A synthetic URL protocol exercises the real redirect policy without a DNS or network request.
private final class LocalRedirectFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { fatalError("Expected fixture URL") }
        precondition(url.lastPathComponent == "first", "Delivered a private search to the redirect target")
        let redirect = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
            headerFields: ["Location": "https://127.0.0.1/second"])!
        client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

enum HomeCatalogueTransferTests {
    static let base = "https://bingecat.com/stremio/config-one/manifest.json"
    static let other = "https://bingecat.com/stremio/config-two"
    static let definitions = #"""
      [
        {"type":"movie","id":"recent","extra":[{"name":"search"},{"name":"skip","options":["5"]}]},
        {"type":"movie","id":"query","extraRequired":["search"]},
        {"type":"movie","id":"limited","extra":[{"name":"search","options":["allowed"]}]},
        {"type":"movie","id":"legacy","extraSupported":["search"]},
        {"type":"movie","id":"mixed","extraRequired":["search","genre"]},
        {"type":"movie","id":"malformed","extra":[{"name":"search","options":4}]},
        {"type":"movie","id":"none","extra":[{"name":"search","options":[]}]},
        {"type":"movie","id":"watch"},
        {"type":"movie","id":"recent.config-two"},
        {"type":"series","id":"shows","extraRequired":["search"]}
      ]
      """#

    static func addon(_ transport: String, manifestID: String = "example.catalogues",
                      catalogues: String = definitions) throws -> CoreDescriptor {
        let input = """
        {"transportUrl":"\(transport)","manifest":{"id":"\(manifestID)","name":"BingeCat",
        "resources":[{"name":"catalog","types":["movie"]}],"catalogs":\(catalogues)}}
        """
        return try JSONDecoder().decode(CoreDescriptor.self, from: Data(input.utf8))
    }

    static func row(_ id: String, _ transport: String = base) -> String {
        HomeCatalogueLayout.catalogue(CatalogLayoutKey.make(base: transport, type: "movie", id: id))
    }

    static func run() async throws {
        let first = try addon(base)
        let mixedType = Data(#"{"id":"fixture","name":"Fixture","resources":[{"name":"catalog","types":["Movie"]}],"catalogs":[{"id":"top","type":"Movie","extraSupported":["search"]}]}"#.utf8)
        let mixedManifest = try JSONDecoder().decode(CoreManifest.self, from: mixedType)
        for resources in ["[]", #"[{"name":"catalog","types":[]}]"#] {
            let data = Data(#"{"name":"Fixture","types":[],"resources":\#(resources),"catalogs":[{"id":"top","type":"series","extraSupported":["search"]},{"id":"popular","type":"movie"}]}"#.utf8)
            let normalized = try JSONDecoder().decode(CoreManifest.self, from: data)
            precondition(normalized.searchControlTypes == ["series"] && !normalized.offers(normalized.catalogs[0]),
                         "the declared Search extra survives installation without widening Home or export")
        }
        precondition(mixedManifest.searchControlTypes == ["movie"] && first.manifest.searchControlTypes == ["movie"],
                     "search controls fold case after validating original resource types")
        let second = try addon(other)
        let fake = try addon("https://elsewhere.invalid/stremio/another")
        let sources = BingeCatCatalogue.choices(installed: [first, fake, second], disabled: [], hidden: [], layout: .init())
        let searchable = sources.filter(\.searchable).map(\.id)
        precondition(searchable == [row("recent"), row("query"), row("limited"), row("legacy"),
                                    row("recent", other), row("query", other), row("limited", other), row("legacy", other)])
        precondition(sources.filter(\.browseable).map(\.id).contains(row("recent")))
        let search = sources.first { $0.id == row("query", other) }!
        precondition(!search.browseable)
        let mixed = sources.first { $0.id == row("recent") }!
        let limited = sources.first { $0.id == row("limited") }!
        func url(_ source: BingeCatCatalogue, _ text: String? = nil, skip: Int? = nil,
                 installed: [CoreDescriptor] = [first, fake, second], hidden: Set<String> = [],
                 disabled: Set<String> = [], layout: HomeCatalogueLayout = .init()) -> String? {
            source.url(installed: installed, disabled: disabled, hidden: hidden, layout: layout,
                       query: text, skip: skip)?.absoluteString
        }
        precondition(url(search, " a&/= + Ω ") == other + "/catalog/movie/query/search=a%26%2F%3D%20%2B%20%CE%A9.json")
        precondition(url(search) == nil && url(search, " ") == nil && url(search, "a\nb") == nil)
        precondition(url(search, String(repeating: "A", count: 300)) == nil)
        precondition(url(search, "x", installed: [first, fake]) == nil && url(search, "x", disabled: [other]) == nil)
        precondition(url(search, "x", skip: 1) == nil)
        let filtered = BingeCatCatalogue.choices(installed: [first, fake, second], disabled: [], hidden: [], layout: .init(),
            searchAllowed: { $0 != base || $1 != "movie" })
        precondition(filtered.filter(\.searchable).map(\.id) == Array(searchable.suffix(4)))
        precondition(filtered.contains { $0.id == mixed.id && $0.browseable && !$0.searchable })
        precondition(mixed.url(installed: [first, fake, second], disabled: [], hidden: [], layout: .init(),
                               query: "hello", skip: 5, searchAllowed: { _, _ in false }) == nil)
        precondition(mixed.url(installed: [first, fake, second], disabled: [], hidden: [], layout: .init(),
                               query: nil, skip: nil, searchAllowed: { _, _ in false }) != nil)
        let prefix = "https://bingecat.com/stremio/config-one/catalog/movie/recent"
        precondition(url(mixed) == prefix + ".json")
        precondition(url(mixed, "hello", skip: 5) == prefix + "/search=hello&skip=5.json")
        precondition(url(mixed, "hello", skip: 7) == nil)
        precondition(url(limited, "wrong") == nil && url(limited, "allowed") != nil)
        precondition(url(mixed, "hello", hidden: [base + "|movie|recent"]) == nil)
        precondition(url(mixed, "hello", installed: [first, first]) == nil)
        var layout = HomeCatalogueLayout()
        let folder = layout.createFolder("Friday night")!
        layout.place(row("recent"), in: folder)
        layout.visibility[folder] = false
        precondition(url(mixed, "hello", layout: layout) == nil)
        let only = try addon(base, catalogues: #"[{"id":"query","type":"movie","extraRequired":["search"]}]"#)
        let isolated = BingeCatCatalogue.choices(installed: [only], disabled: [], hidden: [], layout: .init())
        precondition(isolated.count == 1 && isolated[0].searchable && !isolated[0].browseable)
        for declaration in [#"[{"name":"catalog","types":["series"]}]"#, #"[{"name":"catalog","types":"movie"}]"#,
                            #"["stream"]"#, #"[]"#] {
            let raw = """
            {"transportUrl":"\(base)","manifest":{"id":"example.only","name":"BingeCat",
            "resources":\(declaration),"catalogs":\(definitions)}}
            """
            let unsupported = try JSONDecoder().decode(CoreDescriptor.self, from: Data(raw.utf8))
            if declaration.contains("series") {
                let permitted = BingeCatCatalogue.choices(installed: [unsupported], disabled: [], hidden: [], layout: .init())
                precondition(permitted.count == 1 && permitted.first?.id == HomeCatalogueLayout.catalogue(base + "|series|shows"))
            } else {
                precondition(BingeCatCatalogue.choices(installed: [unsupported], disabled: [], hidden: [], layout: .init()).isEmpty)
            }
        }
        let inherited = """
        {"transportUrl":"\(base)","manifest":{"id":"example.only","name":"BingeCat",
        "types":["series"],"resources":["catalog"],"catalogs":\(definitions)}}
        """
        let constrained = try JSONDecoder().decode(CoreDescriptor.self, from: Data(inherited.utf8))
        let matching = BingeCatCatalogue.choices(installed: [constrained], disabled: [], hidden: [], layout: .init())
        precondition(matching.count == 1 && matching.first?.id == HomeCatalogueLayout.catalogue(base + "|series|shows"))
        let badSegments = try addon(base, catalogues: #"[{"id":".","type":"movie"},{"id":"..","type":"movie"}]"#)
        precondition(BingeCatCatalogue.choices(installed: [badSegments], disabled: [], hidden: [], layout: .init()).isEmpty)
        let fixture = URL(string: "https://127.0.0.1/first")!
        do {
            _ = try await AddonURLGuard.fetch(fixture, context: .xperienceCatalog, access: .addon(origin: fixture),
                followRedirects: false, testURLProtocolClasses: .init([LocalRedirectFixture.self]))
            fatalError("Redirect was not rejected")
        } catch is AddonURLGuard.Rejection {}
        do {
            _ = try await AddonURLGuard.fetch(fixture, context: .xperienceCatalog, access: .addon(origin: fixture),
                followRedirects: false, permitted: { false }, testURLProtocolClasses: .init([LocalRedirectFixture.self]))
            fatalError("Revoked request reached the transport")
        } catch is CancellationError {}
        do {
            _ = try await AddonURLGuard.fetch(fixture, context: .xperienceCatalog, access: .addon(origin: fixture),
                followRedirects: false, beforeSend: { false }, permitted: { true },
                testURLProtocolClasses: .init([LocalRedirectFixture.self]))
            fatalError("Closed Home folder reached the transport")
        } catch is CancellationError {}
        print("PASS post-validation Home visibility veto precedes provider dispatch despite a live account")
        print("PASS selected BingeCat source, optional and required search, skip/options, stale installs, disabled + hidden rows and redirect refusal")
        try portable()
    }

    static func portable() throws {
        let publicBase = "https://example.invalid/config-one/manifest.json"
        let first = try addon(publicBase)
        let second = try addon(other)
        func publicRow(_ id: String) -> String { row(id, publicBase) }
        let leaked = try addon("https://catalog.invalid/manifest.json?value=%2541ccountWord",
            manifestID: "example.other", catalogues: #"[{"type":"movie","id":"public.accountword"}]"#)
        let reflected = row("public.accountword", leaked.transportUrl)
        let active = [publicRow("recent"), publicRow("watch"), publicRow("legacy"), publicRow("query"), publicRow("recent.config-two"), reflected]
        var layout = HomeCatalogueLayout()
        let group = layout.createFolder("Friday night")!
        layout.pins[group] = true
        for id in active where id != publicRow("legacy") { layout.place(id, in: group) }
        layout.visibility[publicRow("watch")] = false
        let noMatches = try addon(other, manifestID: "example.second", catalogues: "[]")
        func report(_ addons: [CoreDescriptor]) -> HomeCatalogueTransfer {
            HomeCatalogueTransfer(layout: layout, eligible: active, installed: addons)
        }
        let clean = [first, noMatches, leaked]
        let exported = report(clean)
        precondition(exported.included == 1 && exported.omitted == active.count - 1)
        let partial = HomeCatalogueTransfer(layout: layout, eligible: [publicRow("recent")], installed: clean)
        precondition(partial.included == 1 && partial.omitted == layout.members.count - 1)
        let bytes = exported.data!
        let raw = String(decoding: bytes, as: UTF8.self)
        for fragment in ["https", "manifest.json", "config-one", "config-two", "accountword", "watch", "legacy", "query", group, active[0]] {
            precondition(!raw.lowercased().contains(fragment.lowercased()))
        }
        let parsed = try XperienceCollections.parse(bytes)
        let collection = parsed.collections[0]
        precondition(collection.title == "Friday night" && collection.pinToTop && collection.viewMode == "ROWS")
        precondition(collection.id == collection.folders.first?.id && collection.id.hasPrefix("folder-") && collection.id.count == 71)
        let source = collection.folders[0].sources[0]
        precondition(source.isAddon && source.addonID == "example.catalogues" && source.type == "movie" && source.catalogID == "recent")
        precondition(report([first, second, leaked]).data == nil)
        precondition(report([noMatches]).data == nil)
        layout.visibility[group] = false
        precondition(report(clean).data == nil)
        layout.visibility[group] = true
        for unsafe in ["Message Config-One", "Auth=123", "www.example.invalid", "Bad AccountWord", "a%20b",
                       String(repeating: "🎬", count: 31), "api_key: clue", "user@example.invalid"] {
            precondition(layout.rename(group, to: unsafe))
            precondition(report(clean).data == nil)
        }
        precondition(layout.rename(group, to: "Films"))
        for unsafe in ["auth:sample72XY34", "cookie:sample72XY34", "token", "source?key=1", "secret.value", "key/password", UUID().uuidString, "https://example.invalid"] {
            let bad = try addon(publicBase, manifestID: unsafe)
            precondition(report([bad, leaked, noMatches]).data == nil)
        }
        var failures = 0
        for transport in [base, "https://BINGECAT.com:443/alias/manifest.json",
                          "https://bingecat.com./alternate/manifest.json"] {
            let personal = try addon(transport, catalogues: #"[{"type":"movie","id":"recent","extraSupported":["genre"]}]"#)
            let id = row("recent", transport)
            var privateLayout = HomeCatalogueLayout()
            let folder = privateLayout.createFolder("Films")!
            privateLayout.place(id, in: folder)
            for genre in [nil, "None"] as [String?] {
                privateLayout.setGenre(genre.map { .init(value: $0, source: HomeCatalogueLayout.catalogue("example.catalogues")) }, for: id)
                let value = HomeCatalogueTransfer(layout: privateLayout, eligible: [id], installed: [personal])
                if value.included != 0 || value.omitted != 1 || value.data != nil { failures += 1 }
            }
        }
        guard failures == 0 else {
            print("FAIL private BingeCat host exported safe-looking coordinates in \(failures) filtered or unfiltered cases")
            exit(1)
        }
        print("PASS BingeCat exports withheld with and without a genre; private duplicates still make public coordinates ambiguous")
        print("PASS portable export round-trip through Xperience, hidden/unbound/ambiguous sources and reflected credentials excluded")
    }
}
