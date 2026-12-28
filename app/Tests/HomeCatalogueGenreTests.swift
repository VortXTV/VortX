import Foundation

enum HomeCatalogueGenreTests {
    private static let base = "https://movies.invalid/fixture-code/manifest.json?cfg=privateword"
    private static let manifest = "com.example.movierows"
    private static let definitions = #"""
        [
            {"type":"movie","id":"row0","name":"Films","extra":[{"name":"genre","options":["Drama","None","Action & Adventure","privateword","Drama"]},{"name":"skip","options":["2"]}]},
            {"type":"movie","id":"row1","extraSupported":["genre"]},
            {"type":"movie","id":"row2","extra":[{"name":"genre","isRequired":true,"options":["Drama"]}]},
            {"type":"movie","id":"row3","extra":[{"name":"genre","options":[]}]},
            {"type":"movie","id":"row4","extraRequired":["search"],"extraSupported":["genre"]},
            {"type":"movie","id":"row5","extra":[{"name":"genre","options":["Drama"]},{"name":"genre"}]},
            {"type":"movie","id":"row6"}
        ]
        """#
    private static func descriptor(_ url: String = base, manifestID: String = manifest,
                                   resources: String = #"["catalog"]"#, definitions: String = definitions,
                                   type: String = "movie") throws -> CoreDescriptor {
        let input = """
        {"transportUrl":"\(url)","manifest":{"id":"\(manifestID)","name":"Example","types":["\(type)"],
        "resources":\(resources),"catalogs":\(definitions)}}
        """
        return try JSONDecoder().decode(CoreDescriptor.self, from: Data(input.utf8))
    }

    @MainActor static func run() async throws {
        let installed = try descriptor()
        func key(_ index: Int) -> String { base + "|movie|row\(index)" }
        func id(_ index: Int) -> String { HomeCatalogueLayout.catalogue(key(index)) }
        let index = HomeGenreCatalogues(installed: [installed])
        precondition(Set(index.entries.keys) == [id(0), id(1)])
        let source = index.entries[id(0)]!
        precondition(source.options == ["Drama", "None", "Action & Adventure"])
        let literal = source.selection("None")!
        let adventure = source.selection("Action & Adventure")!
        precondition(source.selection("none") == nil && source.selection("privateword") == nil)
        let manual = index.entries[id(1)]!
        precondition(manual.options == nil && manual.selection("Détective") != nil)
        let reflected = try descriptor("https://other.invalid/manifest.json?kind=Drama", manifestID: "other.catalogue")
        let screened = HomeGenreCatalogues(installed: [installed, reflected],
            disabled: [ProfileAddonPreferencesPolicy.identity(reflected.transportUrl)])
        precondition(screened.entries[id(0)]?.selection("Drama") == nil)
        let accent = try descriptor(definitions: #"[{"id":"row0","type":"movie","extra":[{"name":"genre","options":["Détective"]}]}]"#)
        let exact = HomeGenreCatalogues(installed: [accent]).entries[id(0)]!
        precondition(exact.selection("Détective") != nil && exact.selection("De\u{301}tective") == nil)
        for value in ["", " ", "..", "Drama ", "token=hello", "secret:hello", "privateword", "fixture-code", "https://private.invalid",
                      "a@b.test", String(repeating: "A", count: 64), "Drama\nComedy"] {
            precondition(manual.selection(value) == nil)
        }
        precondition(source.url(for: adventure)?.absoluteString ==
                     "https://movies.invalid/fixture-code/catalog/movie/row0/genre=Action%20%26%20Adventure.json?cfg=privateword")
        precondition(source.url(for: literal, skip: 2)?.absoluteString.contains("genre=None&skip=2.json") == true)
        precondition(source.url(for: literal, skip: 3) == nil && manual.url(for: manual.selection("Thriller")!, skip: 1) == nil)
        for resources in [#"["meta"]"#, "[]", #"[{"name":"catalog","types":["series"]}]"#] {
            let noCatalog = try descriptor(resources: resources)
            precondition(HomeGenreCatalogues(installed: [noCatalog]).entries.isEmpty)
        }
        let accented = #"[{"type":"móvie","id":"row0","extraSupported":["genre"]}]"#
        for declaration in [try descriptor(definitions: accented, type: "mo\u{301}vie"),
                            try descriptor(resources: #"[{"name":"catalog","types":["mo\u0301vie"]}]"#,
                                           definitions: accented, type: "móvie")] {
            guard HomeGenreCatalogues(installed: [declaration]).entries.isEmpty else {
                print("FAIL the advertised type must match the bound catalogue type byte for byte")
                exit(1)
            }
        }
        let replaced = try descriptor(manifestID: "com.example.replacement")
        precondition(HomeGenreCatalogues(installed: [replaced]).entries[id(0)]?.url(for: literal) == nil)
        precondition(HomeGenreCatalogues(installed: [installed, installed]).entries.isEmpty)
        precondition(HomeGenreCatalogues(installed: [installed], disabled: [ProfileAddonPreferencesPolicy.identity(base)]).entries.isEmpty)

        var layout = HomeCatalogueLayout()
        let previous = try layout.encoded()
        precondition(HomeCatalogueLayout.read(previous) == layout)
        layout.setGenre(literal, for: id(0))
        precondition(layout.customisesCatalogues && layout.genres[id(0)] == literal)
        let bytes = try layout.encoded()
        let body = String(decoding: bytes, as: UTF8.self)
        precondition(!body.contains("movies.invalid") && !body.contains("privateword") && !body.contains(manifest))
        precondition(HomeCatalogueLayout.read(bytes) == layout)
        let group = layout.createFolder("Film club")!
        layout.pins[group] = true
        layout.place(id(0), in: group)
        layout.place(id(6), in: group)
        let eligible = [id(0), id(6)]
        func report(_ addons: [CoreDescriptor]) -> HomeCatalogueTransfer {
            HomeCatalogueTransfer(layout: layout, eligible: eligible, installed: addons)
        }
        let exported = report([installed])
        let mismatch = try descriptor(type: "series")
        precondition(HomeGenreCatalogues(installed: [mismatch]).entries.isEmpty && report([mismatch]).data == nil)
        let omitted = HomeCatalogueTransfer(layout: layout, eligible: [id(6)], installed: [installed])
        precondition(omitted.omitted == 1 && omitted.included == 1 && omitted.collections[0].folders[0].sources[0].genre == nil)
        layout.visibility[id(0)] = false
        precondition(report([installed]) == omitted)
        layout.visibility[id(0)] = true
        layout.watching = .init(visibility: .hide, split: true, recent: true)
        precondition(report([installed]) == exported)
        let data = exported.data!
        let parsed = try XperienceCollections.parse(data)
        precondition(parsed.collections[0].folders[0].sources.map(\.genre) == ["None", nil])
        let wire = String(decoding: data, as: UTF8.self)
        precondition(!wire.contains("privateword") && !wire.contains("movies.invalid") && !wire.contains("fixture-code"))
        let alternate = try descriptor("https://other.invalid/manifest.json")
        precondition(report([installed, alternate]).data == nil)
        precondition(report([replaced]).included == 1 && report([replaced]).omitted == 1)
        let withdrawn = try descriptor(definitions: definitions.replacingOccurrences(of: "\"None\",", with: ""))
        precondition(report([withdrawn]).included == 1 && report([withdrawn]).omitted == 1)
        for retained in [installed, withdrawn, mismatch] {
            precondition(HomeGenreCatalogues.missing(layout.genres, installed: [retained]).isEmpty)
        }
        precondition(HomeGenreCatalogues.missing(layout.genres, installed: [alternate, replaced]) == [id(0)])
        precondition(HomeGenreCatalogues.missing(layout.genres, installed: []) == [id(0)])
        var suggested: [String: XperienceAddonBinding.Mapping] = [:]
        for source in parsed.collections[0].folders[0].sources {
            suggested[XperienceAddonBinding.key(for: source)] = try XperienceAddonBinding.Candidate(
                manifestID: manifest, transport: base, catalogs: []).mapping
        }
        var original = HomeCatalogueLayout()
        original.watching = .init(visibility: .dim, split: true, recent: true)
        func preview(_ document: XperienceCollections.Document, _ addons: [CoreDescriptor],
                     bindings: [String: XperienceAddonBinding.Mapping]? = nil) -> HomeCatalogueImport {
            HomeCatalogueImport(document: document, bindings: bindings ?? suggested, layout: original,
                                eligible: eligible, installed: addons)
        }
        let proposal = preview(parsed, [installed])
        precondition(proposal.included == 2 && proposal.omitted == 0)
        let applied = proposal.applying(to: original)!
        precondition(applied.watching == original.watching)
        precondition(applied.genres[id(0)] == literal && applied.genres[id(6)] == nil)
        precondition(applied.groups(eligible).first?.children == eligible && applied.pins[applied.folders[0].id] == true)
        precondition(preview(parsed, [installed], bindings: [:]).included == 0)
        precondition(preview(parsed, [alternate]).included == 0 && preview(parsed, [installed, alternate]).included == 0)
        precondition(preview(parsed, [withdrawn]).included == 1)
        original.visibility[id(0)] = false
        precondition(preview(parsed, [installed]).included == 1)
        original = applied
        original.visibility[applied.folders[0].id] = false
        precondition(preview(parsed, [installed]).included == 0)
        original = .init()
        let same = #"""
        [{"id":"club","title":"Film club","folders":[{"id":"club","title":"Film club","sources":[
        {"addonId":"com.example.movierows","type":"movie","catalogId":"row0","genre":"None"},
        {"addonId":"com.example.movierows","type":"movie","catalogId":"row0","genre":"Drama"},
        {"addonId":"com.example.movierows","type":"movie","catalogId":"row6","genre":"Drama"}]}]}]
        """#
        let duplicate = try XperienceCollections.parse(Data(same.utf8))
        for source in duplicate.collections[0].folders[0].sources {
            suggested[XperienceAddonBinding.key(for: source)] = try XperienceAddonBinding.Candidate(
                manifestID: manifest, transport: base, catalogs: []).mapping
        }
        let one = preview(duplicate, [installed])
        precondition(one.included == 1 && one.omitted == 2)
        precondition(one.applying(to: original)?.genres[id(0)] == literal)
        let unsafeLabel = try XperienceCollections.parse(Data(same.replacingOccurrences(
            of: #""title":"Film club","folders""#, with: #""title":"privateword","folders""#).utf8))
        guard preview(unsafeLabel, [installed]).included == 0 else {
            print("FAIL unsafe collection titles must not be discarded to admit a different label")
            exit(1)
        }
        var cleared = HomeCatalogueLayout()
        cleared.setGenre(literal, for: id(0))
        cleared.setGenre(nil, for: id(0))
        precondition(cleared == .init())
        try await paging(source, filter: literal)
        print("PASS Home folder exchange neither exports nor changes watched display preferences")
        print("PASS exact genre declaration and route, literal None, skip, capability loss, private labels, duplicate installs, preview, explicit Home apply and export round-trip")
    }

    @MainActor private static func paging(_ source: HomeGenreCatalogues.Entry, filter: HomeCatalogueLayout.Genre) async throws {
        let first = try XperienceCatalogClient.decode(Data(#"{"metas":[{"type":"movie","id":"a","name":"Film A","genres":["None","Action"]},{"type":"movie","id":"b","name":"Film B"}]}"#.utf8))
        let second = try XperienceCatalogClient.decode(Data(#"{"metas":[{"type":"movie","id":"b","name":"Film B"},{"type":"movie","id":"c","name":"Film C"}]}"#.utf8))
        let model = HomeGenreResults()
        let mismatch = try XperienceCatalogClient.decode(Data(#"{"metas":[{"type":"series","id":"def","name":"Wrong type"}]}"#.utf8))
        let wrongType = model.load(source, filter: filter, current: { true }, permitted: { true }) { _, _ in mismatch }
        await wrongType?.value
        guard model.failed, model.items.isEmpty, model.offset == nil else {
            print("FAIL genre page published a type outside the bound catalogue")
            exit(1)
        }
        model.retire()
        let initial = model.load(source, filter: filter, current: { true }, permitted: { true }) { url, _ in
            precondition(url.absoluteString.contains("genre=None.json"))
            return first
        }
        precondition(model.load(source, filter: filter, current: { true }, permitted: { true }) { _, _ in
            fatalError("duplicate request")
        } == nil)
        await initial?.value
        precondition(model.items.map(\.id) == ["a","b"] && model.items[0].genres == ["None", "Action"] && model.offset == 2)
        let failed = model.load(source, filter: filter, current: { true }, permitted: { true }) { _, _ in
            throw XperienceCatalogClient.Failure.invalidResponse
        }
        await failed?.value
        precondition(model.failed && model.offset == 2 && model.items.count == 2)
        let next = model.load(source, filter: filter, current: { true }, permitted: { true }) { url, _ in
            precondition(url.absoluteString.contains("genre=None&skip=2.json"))
            return second
        }
        await next?.value
        precondition(model.items.map(\.id) == ["a","b","c"] && model.offset == nil && !model.failed)
        model.retire()
        let gate = Gate()
        let pending = model.load(source, filter: filter, current: { true }, permitted: { true }) { _, _ in
            await gate.pause()
            return first
        }
        while !(await gate.started) { await Task.yield() }
        model.retire()
        let newer = model.load(source, filter: filter, current: { true }, permitted: { true }) { _, _ in second }
        await newer?.value
        await gate.resume()
        await pending?.value
        precondition(model.items.map(\.id) == ["b","c"] && !model.busy)
        model.retire()
        let gate2 = Gate()
        let owner = Viewer()
        let old = model.load(source, filter: filter, current: { owner.active }, permitted: { true }) { _, _ in
            await gate2.pause()
            return first
        }
        while !(await gate2.started) { await Task.yield() }
        owner.active = false
        await gate2.resume()
        await old?.value
        precondition(model.items.isEmpty && !model.busy)
        precondition(model.load(source, filter: filter, current: { false }, permitted: { true }) { _, _ in
            fatalError("hidden row contacted transport")
        } == nil)
        precondition(model.load(source, filter: filter, current: { true }, permitted: { false }) { _, _ in
            fatalError("stale profile contacted transport")
        } == nil)
        print("PASS typed genre metadata, raw skip, deduplication, retry, cancellation, stale owner and overlapping requests")
    }

    @MainActor private final class Viewer { var active = true }
    private actor Gate {
        private var pending: CheckedContinuation<Void, Never>?
        var started: Bool { pending != nil }
        func pause() async { await withCheckedContinuation { pending = $0 } }
        func resume() { pending?.resume(); pending = nil }
    }
}
