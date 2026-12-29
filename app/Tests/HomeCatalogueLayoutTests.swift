import Foundation

@main enum HomeCatalogueLayoutTests {
    private typealias Layout = HomeCatalogueLayout

    static func main() async throws {
        try manifestAdmission()
        try HomeCatalogueDemandTests.run()
        try await HomeCatalogueTransferTests.run()
        try await HomeCatalogueGenreTests.run()
        try layoutProjection()
        presentation()
        collections()
        try await ownership()
        print("PASS Home layout • admission, profile isolation, folder projection, dynamic rows, import order and persistence")
    }

    static func manifestAdmission() throws {
        let input = #"""
        [
          {"id":"films","type":"movie","extra":[{"name":"search"}]},
          {"id":"search","type":"movie","extra":[{"name":"search","isRequired":true}]},
          {"id":"series","type":"series","extraRequired":["search"]},
          {"id":"genre","type":"series","extraRequired":["genre"]},
          {"id":"all","type":"movie"},
          {"id":"broken","type":"movie","extra":[{"name":"search","isRequired":"yes"}]},
          {"id":"bad","type":"movie","extraRequired":{}},
          {"id":"combined","type":"movie","extraRequired":["search","genre"]}
        ]
        """#
        let catalogs = try JSONDecoder().decode([CoreManifestCatalog].self, from: Data(input.utf8))
        precondition(catalogs.filter(\.permitsHome).map(\.id) == ["films", "all"])
        precondition(catalogs.filter(\.searchOnly).map(\.id) == ["search", "series"])
        for value in ["https://bingecat.com/stremio/config-one/manifest.json",
                      "https://BINGECAT.com:443/stremio/config-two", "https://bingecat.com/stremio/config-three/"] {
            precondition(Layout.isBingeCat(value))
        }
        for value in ["http://bingecat.com/stremio/test", "https://bingecat.com.evil/stremio/test",
                      "https://other@bingecat.com/stremio/test", "https://bingecat.com@other.test/stremio/test",
                      "https://bingecat.com:8080/stremio/test", "https://bingecat.com/not-stremio/test",
                      "https://bingecat.com/stremio/configure", "https://bingecat.com/stremio/../manifest.json",
                      "https://bingecat.com/stremio/%2e%2e/manifest.json", "https://bingecat.com/stremio//manifest.json",
                      "https://bingecat.com/stremio/x/other", "https://bingecat.com/stremio/Configure",
                      "https://bingecat.com/stremio/%252F", "https://%62ingecat.com/stremio/test",
                      "https://bingecat.com/stremio/aa!bb", "https://bingecat.com/stremio/test?foo=1", "https://bingecat.com/stremio/manifest.json"] {
            precondition(!Layout.isBingeCat(value))
        }
    }

    static func layoutProjection() throws {
        var layout = Layout()
        let a = Layout.catalogue("https://bingecat.com/stremio/test-a/manifest.json|movie|popular")
        let b = Layout.catalogue("https://bingecat.com/stremio/test-b/manifest.json|movie|popular")
        let c = Layout.catalogue("https://example.invalid/manifest.json|movie|popular")
        let d = Layout.catalogue("https://example.invalid/manifest.json|series|popular")
        precondition(a != b && c != d)
        precondition(layout.groups([a, a, b, c]).map(\.id) == [a, b, c])
        precondition(layout.groups([]).isEmpty)
        precondition(layout.createFolder("  ") == nil && layout.createFolder("https://private.invalid") == nil)
        precondition(layout.createFolder(String(repeating: "b", count: 81)) == nil)
        let folder = layout.createFolder("  Weekends ")!
        precondition(layout.folders.first?.title == "Weekends")
        precondition(layout.createFolder("weekends") == nil)
        precondition(layout.rename(folder, to: "Film club") && layout.folders.first?.title == "Film club")
        precondition(!layout.rename(folder, to: ""))
        precondition(layout.groups([a]).map(\.id) == [a])
        precondition(layout.groups([a], editing: true).contains { $0.id == folder })
        layout.place(c, in: folder)
        layout.place(b, in: folder)
        layout.move(b, by: 1, among: [b, c])
        precondition(layout.groups([a,b,c]).first { $0.id == folder }?.children == [c,b])
        layout.pins[folder] = true
        precondition(layout.groups([a,b,c]).first?.id == folder)
        layout.visibility[c] = false
        precondition(layout.groups([a,b,c]).first?.children == [b])
        precondition(layout.groups([a,d]).map(\.id) == [a,d])
        precondition(layout.groups([a,d,b]).first?.children == [b])
        precondition(layout.admitsCatalogue("https://bingecat.com/stremio/test-b/manifest.json|movie|popular"))
        layout.visibility[folder] = false
        precondition(!layout.admitsCatalogue("https://bingecat.com/stremio/test-b/manifest.json|movie|popular"))
        precondition(!layout.admitsCatalogue("https://example.invalid/manifest.json|movie|popular"))
        precondition(layout.groups([a,b,c,d]).map(\.id) == [a,d])
        precondition(layout.groups([a,b,c,d], editing: true).first?.children == [c,b])
        layout.removeFolder(folder)
        precondition(Set(layout.groups([a,b,c,d]).map(\.id)) == [a,b,d])
        precondition(layout.members.isEmpty && layout.pins[folder] == nil)
        layout.visibility[c] = true
        let group = layout.groupBingeCat([a,b])!
        precondition(layout.groupBingeCat([a,b]) == group && layout.folders.count == 1)
        precondition(layout.groups([a,b,c,d]).first { $0.id == group }?.children.count == 2)
        layout.place(b, in: nil)
        precondition(layout.groups([a,b,c,d]).first { $0.id == group }?.children == [a])
        let imported = Layout.collection("xperience.test.saved")
        let changed = Layout.collection("xperience.replacement.saved")
        precondition(!layout.visible(imported, byDefault: false))
        layout.visibility[imported] = true
        precondition(layout.visible(imported, byDefault: false) && !layout.visible(changed, byDefault: false))
        precondition(layout.ordered([a,imported], defaults: [imported]) == [imported,a])
        layout.pins[imported] = false
        precondition(layout.ordered([a,imported], defaults: [imported]) == [a,imported])
        let bytes = try layout.encoded()
        let text = String(decoding: bytes, as: UTF8.self)
        precondition(!text.contains("test-a") && !text.contains("https") && !text.contains("xperience.test"))
        precondition(Layout.read(bytes) == layout)
        precondition(Layout.read(Data("{}".utf8)) == nil)
        precondition(Layout.read(Data(count: Layout.byteLimit + 1)) == nil)
        layout.visibility["https://example.invalid/token"] = true
        precondition((try? layout.encoded()) == nil)
    }

    static func collections() {
        let source = CurationSource(id: "source-one", kind: .xperience(importID: "saved",
            collectionID: "weekend", folderID: "friday", sourceID: "source-one"))
        let friday = CurationFolder(id: "friday", name: "Friday", sources: [source])
        let saturday = CurationFolder(id: "saturday", name: "Saturday", sources: [source])
        let imported = CurationCollection(id: "xperience.saved.weekend", name: "Weekend", home: false,
            pinned: true, folders: [friday, saturday], presentation: .init(layout: .tabs, showAll: false), artwork: .init())
        let existing = CurationCollection(id: "local", name: "My films", home: true,
            pinned: false, folders: [saturday], presentation: .init(layout: .rows), artwork: .init())
        let empty = CurationCollection(id: "empty", name: "Empty", home: true,
            pinned: false, folders: [], presentation: .init(), artwork: .init())
        let input = [existing, imported, empty]
        var layout = Layout()
        precondition(layout.collectionChoices(input).map(\.collection.name) == ["My films"])
        precondition(layout.collectionChoices(input, editing: true).map(\.collection.name) == ["Weekend", "My films"])
        let picked = Layout.collection(imported.id), local = Layout.collection(existing.id)
        layout.visibility[picked] = true
        let featured = layout.collectionChoices(input)
        precondition(featured.map(\.id) == [picked, local] && featured[0].collection.folders == [friday, saturday])
        precondition(featured[0].collection.presentation == imported.presentation)
        layout.pins[picked] = false
        layout.move(picked, by: -1, among: [local, picked])
        precondition(layout.collectionChoices(input).map(\.id) == [picked, local])
        layout.visibility[local] = false
        precondition(layout.collectionChoices(input).map(\.id) == [picked] && !layout.customisesCatalogues)
        precondition(existing.home && !imported.home && imported.pinned)
    }

    static func presentation() {
        func row(_ instance: String, _ index: Int) -> CoreBoardRow {
            .init(pageGeneration: "generation-\(index)", id: "https://example.invalid/secret-\(instance)/manifest.json|movie|popular",
                  title: "Popular", type: "movie", items: [], engineIndex: index)
        }
        let first = row("a", 27), second = row("b", 32), third = row("c", 42)
        let all = [first, second, third]
        var layout = Layout()
        let ordinary = HomeCataloguePresentation(board: all, layout: layout, hidden: [])
        precondition(!layout.customisesCatalogues)
        layout.visibility[Layout.collection("xperience.selected")] = true
        precondition(!layout.customisesCatalogues)
        precondition(!ordinary.groups.contains { $0.id.contains("secret") })
        let folder = layout.createFolder("Festival")!
        let a = Layout.catalogue(first.id), b = Layout.catalogue(second.id)
        layout.place(a, in: folder)
        layout.place(b, in: folder)
        layout.pins[b] = true
        precondition(layout.customisesCatalogues)
        let opened = HomeCataloguePresentation(board: all, layout: layout, hidden: [])
        var expanded: String? = folder
        precondition(opened.visibleRows(expanded: expanded).map(\.engineIndex) == [32,27,42])
        precondition(opened.visibleRows(expanded: expanded).map(\.pageGeneration) == ["generation-32","generation-27","generation-42"])
        precondition(opened.collapse(&expanded) == folder && expanded == nil)
        precondition(opened.visibleRows(expanded: expanded).map(\.engineIndex) == [42])
        var filtered = layout
        filtered.setGenre(.init(value: "None", source: Layout.catalogue("manifest")), for: b)
        let selection = HomeCataloguePresentation(board: all, layout: filtered, hidden: [])
        let positions = [b: ["open", "first", "second"]]
        let keys = selection.keyboardRails(expanded: folder, genreIDs: positions) { ["row-\($0.engineIndex)"] }
        precondition(keys.map(\.ids) == [["open", "first", "second"], ["row-27"], ["row-42"]])
        precondition(keys.first?.title != "Popular" && keys.first?.title.contains("secret") == false)
        precondition(selection.keyboardRails(expanded: nil, genreIDs: positions) { ["row-\($0.engineIndex)"] }
            .map(\.ids) == [["row-42"]])
        precondition(selection.keyboardRails(expanded: folder, genreIDs: positions) { _ in [] }
            .map(\.ids) == [["open", "first", "second"]])
        let removed = HomeCataloguePresentation(board: [first, third], layout: layout, hidden: [first.id])
        expanded = folder
        precondition(removed.collapse(&expanded) == nil && expanded == nil)
        precondition(removed.groups.count == 1 && removed.visibleRows(expanded: folder).map(\.engineIndex) == [42])
        layout.visibility[folder] = false
        let closed = HomeCataloguePresentation(board: all, layout: layout, hidden: [])
        precondition(closed.visibleRows(expanded: folder).map(\.engineIndex) == [42])
    }

    @MainActor static func ownership() async throws {
        let profile = UUID()
        let a = Layout.storageKey(account: "account-a", profile: profile)
        let b = Layout.storageKey(account: "account-b", profile: profile)
        let c = Layout.storageKey(account: "account-a", profile: UUID())
        precondition(a != b && a != c && !a.contains("account-a") && !a.contains(profile.uuidString))
        let suite = "test.home.layout." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var layout = Layout()
        _ = layout.createFolder("Personal")
        precondition(!layout.persist(in: defaults, key: a, current: { false }))
        precondition(defaults.data(forKey: a) == nil)
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return layout.persist(in: defaults, key: a, current: { true })
        }.value
        precondition(!cancelled && defaults.data(forKey: a) == nil)
        precondition(layout.persist(in: defaults, key: a, current: { true }))
        precondition(defaults.data(forKey: b) == nil && defaults.data(forKey: c) == nil)
        precondition(Layout.read(defaults.data(forKey: a)!) == layout)
        precondition(Layout.fresh.persist(in: defaults, key: a, current: { true }))
        precondition(defaults.data(forKey: a) == nil)
    }
}
