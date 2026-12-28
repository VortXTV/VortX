import Foundation

@MainActor enum CatalogPrefsStore {
    static var hiddenRows = Set<String>()
    static func hidden() -> Set<String> { hiddenRows }
}

@MainActor enum HomeCatalogueStore {
    static var shared: Self.Type { self }
    static var revision = UUID()
    static var layout = HomeCatalogueLayout() { didSet { revision = UUID() } }
}

enum VortxNativeCoreFacade {
    struct ChangeReceipt {
        var sourceID = UUID(), accountGeneration = UUID(), profileGeneration = UUID(), registryGeneration = UUID()
        var profileID = "owner"
        var values: [String: VortxJSON]
    }
}

@MainActor enum ProfileStore {
    static var activeID: UUID? = UUID()
    static var shared: Self.Type { self }
    static var disabled = Set<String>()
    static func activeDisabledAddons() -> Set<String> { disabled }
}

@MainActor enum HomeRailPreferences {
    enum Rail { case addonCatalogs }
    static var shared: Self.Type { self }
    static var hidden = false
    static func isHidden(_ rail: Rail) -> Bool { hidden }
}

final class CoreBridge {
    let hasUnappliedTopShelfProfile = false
    @MainActor static let shared = CoreBridge()
    var current: VortxNativeCoreFacade.ChangeReceipt?
    private var shelfCatalogBoard: NativeShelfCatalogBoard?
    struct NavigationTarget {
        struct Navigation {
            struct Owner { let facade: VortxNativeCoreFacade.ChangeReceipt }
            let owner: Owner
        }
        struct Receipt {
            struct Registry { let generation: UUID }
            let owner: VortxNativeCoreFacade.ChangeReceipt
            let registry: Registry
        }
        let navigation: Navigation
        let receipt: Receipt
    }
    func captureNativeAcceptedNavigationTarget() -> NavigationTarget? {
        guard let current else { return nil }
        return .init(navigation: .init(owner: .init(facade: current)),
                     receipt: .init(owner: current, registry: .init(generation: current.registryGeneration)))
    }
    func publish(_ receipt: VortxNativeCoreFacade.ChangeReceipt, _ pages: [[CoreCatalogPage]]) {
        shelfCatalogBoard = .init(receipt: receipt, board: .init(selected: nil, catalogs: pages))
        current = receipt
    }
    var boardRows: [CoreBoardRow] = []
}

// The signer scope must never consult personal feedback.
@MainActor enum RecommendationFeedback {
    struct Mask { func allows(type: String, id: String) -> Bool { false } }
    static var shared: Self.Type { self }
    static var mask: Mask? { fatalError("Unexpected feedback access on a common shelf") }
}

@MainActor enum ShelfWriter {
    static var currentSpotlightDay: Int?
    struct Intent { func isCurrent() -> Bool { true } }
    static let selectedIntent: Intent? = Intent()
    static func delayedWrite() -> () -> Bool {
        let parts = ShelfParts(continueWatching: [], recommended: titles(), slots: [],
            labels: .init(continueWatching: "Watching", recommended: "Titles"),
            continueWatchingIsLocal: true, profileID: ProfileStore.activeID, gate: currentGate(), catalogAccess: CatalogAccess())
        return { ownsComposition(parts) }
    }
    static func currentGate() -> TopShelfPlan.Gate {
        TopShelfPlan.gate(.init(showContinueWatching: true,
            showRecommended: TopShelfPlan.effectiveShowRecommended(stored: nil, showContinueWatchingStored: nil),
            profileHasPIN: false, pinOptInOn: false, isKids: false, group: .signer))
    }
    static func titles(retained: TopShelfPlan.RetainedRecommendations? = nil) -> [TopShelfSnapshot.Item] {
        let gate = currentGate()
        let lists = TopShelfPlan.resolve(forYou: .pending, catalogs: builtInCatalogs(), retained: retained,
            profileID: "owner", now: Date(timeIntervalSince1970: 1_000))
        let selected = TopShelfPlan.select(forYou: [], catalogs: lists.catalogs, scope: gate.recommendations,
            forYouAllowed: true, catalogsAllowed: !HomeRailPreferences.shared.isHidden(.addonCatalogs), excluding: [], watchedIDs: [],
            currentYear: 2026, spotlightDay: currentSpotlightDay)
        return commonItems(selected.items)
    }
}

@main @MainActor enum TVShelfCatalogTests {
    static var failures = 0
    static func expect(_ passed: Bool, _ message: String) {
        guard passed else { print("FAIL  \(message)"); failures += 1; return }
        print("PASS  \(message)")
    }
    static func main() throws {
        let core = CoreBridge.shared
        let base = "https://v3-cinemeta.strem.io/manifest.json"
        let manifest: VortxJSON = .object(["name": .string("Public"), "id": .string("com.linvo.cinemeta"),
            "catalogs": .array([.object(["type": .string("movie"), "id": .string("top")]),
                                .object(["type": .string("series"), "id": .string("top")]),
                                .object(["type": .string("movie"), "id": .string("year")]),
                                .object(["type": .string("series"), "id": .string("year")]),
                                .object(["type": .string("movie"), "id": .string("new")])])])
        let installed: VortxJSON = .object(["transportUrl": .string(base), "manifest": manifest,
            "flags": .object(["protected": .bool(true), "official": .bool(true)])])
        let enabled = enabledContext([.init(id: "public", transportUrl: base, manifest: manifest)])
        let addons = try enabled.decode(CoreCtx.self).profile.addons
        let managed = try installed.decode(CoreDescriptor.self)
        let hostedLink = "https://iptv.vortx.tv/c/Hosted_Feed-42/manifest.json"
        let hosted = try VortxJSON.object(["transportUrl": .string(hostedLink), "manifest": manifest]).decode(CoreDescriptor.self)
        expect(hosted.id == hostedLink && hosted.transportUrl == hostedLink,
               "hosted add-ons retain their exact management identity")
        expect(!String(reflecting: hosted).contains("Hosted_Feed-42") && !String(describing: hosted).contains("Hosted_Feed-42"),
               "hosted add-on diagnostics omit the playlist capability")
        expect(addons.first?.isProtected == false && managed.isProtected,
               "only the accepted management descriptor carries protection")
        let movie = try JSONDecoder().decode(CoreMeta.self, from: Data(#"{"id":"tt11","type":"movie","name":"Film"}"#.utf8))
        let series = try JSONDecoder().decode(CoreMeta.self, from: Data(#"{"id":"tt22","type":"series","name":"Series"}"#.utf8))
        core.boardRows = [movie, series].enumerated().map { index, meta in
            .init(pageGeneration: "\(meta.type).top", id: "\(base)|\(meta.type)|top", title: "Public",
                  type: meta.type, items: [meta], engineIndex: index)
        }
        func page(_ source: String, _ type: String, _ id: String = "top") -> CoreCatalogPage {
            .init(pageGeneration: "\(type).\(id)", request: .init(base: source, path: .init(resource: "catalog", type: type, id: id)), content: nil)
        }
        let pages = [[page(base, "movie")], [page(base, "series")]]
        func management(_ records: [VortxJSON]) -> VortxJSON { .object(["profile": .object(["addons": .array(records)])]) }
        let receipt = VortxNativeCoreFacade.ChangeReceipt(values: ["ctx": enabled, "addon_management": management([installed]),
            "board": .object(["selected": .object(["extra": .array([])])])])
        core.publish(receipt, pages)
        let items = ShelfWriter.titles()
        expect(items.map(\.id) == ["tt11", "tt22"], "the default signer shelf receives both eligible rows without history")
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let written = TopShelfSnapshot.writeResult(.init(items: [], recommended: items, layout: .rows, labels: nil), inContainer: folder)
        expect(written == .written, "the recommendations-only snapshot is written")
        let snapshot = TopShelfSnapshot.readResult(inContainer: folder)
        guard case .rows(let watching, let titles, _) = TopShelfSnapshot.presentation(for: snapshot) else {
            expect(false, "the provider can render recommendations alone"); exit(1)
        }
        expect(watching.isEmpty && titles == items && titles.allSatisfy { $0.poster == TopShelfPlan.commonPoster(forID: $0.id) },
               "the provider receives the exact two titles and only their public artwork")
        let acceptedRows = core.boardRows
        core.boardRows[0].pageGeneration = "another page"
        expect(ShelfWriter.titles().map(\.id) == ["tt22"], "a delayed rebuild cannot borrow a later matching key")
        core.boardRows = acceptedRows
        let beforeLocalHide = ShelfWriter.delayedWrite()
        var layout = HomeCatalogueLayout()
        let festival = layout.createFolder("Festival")!
        layout.place(HomeCatalogueLayout.catalogue(core.boardRows[0].id), in: festival)
        layout.visibility[festival] = false
        HomeCatalogueStore.layout = layout
        expect(!beforeLocalHide(), "a delayed shelf write cannot publish a newly hidden local folder")
        expect(ShelfWriter.titles().map(\.id) == ["tt22"], "a locally hidden folder excludes its built-in catalogues")
        HomeCatalogueStore.layout = .init()
        expect(ShelfWriter.titles() == items, "resetting local layout restores the admitted catalogue rows")
        let late = ShelfWriter.delayedWrite()
        expect(late(), "an uninterrupted pass may republish its own recommendations")
        CatalogPrefsStore.hiddenRows = [core.boardRows[0].id]
        expect(!late(), "delayed art cannot republish a hidden catalog")
        expect(ShelfWriter.titles().map(\.id) == ["tt22"], "a hidden row stays out after publication")
        CatalogPrefsStore.hiddenRows = []
        HomeRailPreferences.hidden = true
        expect(!late(), "delayed art cannot republish the hidden rail")
        HomeRailPreferences.hidden = false
        ProfileStore.disabled = [base]
        expect(!late(), "delayed art cannot republish a disabled source")
        expect(ShelfWriter.titles().isEmpty, "disabling the service revokes the active publication")
        ProfileStore.disabled = []
        for field in [\VortxNativeCoreFacade.ChangeReceipt.sourceID, \.accountGeneration, \.profileGeneration, \.registryGeneration] {
            core.current = receipt
            core.current?[keyPath: field] = UUID()
            expect(!late(), "a delayed pass is bound to its originating board")
            expect(ShelfWriter.titles().isEmpty, "a replaced registry, profile, account or source cannot reuse an old board")
        }
        core.publish(receipt, pages + [[page(base, "movie", "new")]])
        core.boardRows.insert(.init(pageGeneration: "movie.new", id: "\(base)|movie|new", title: "Retry", type: "movie", items: [], engineIndex: 2), at: 0)
        expect(ShelfWriter.titles() == items, "an empty retry row cannot displace the first title")
        core.boardRows.removeFirst()
        core.current = receipt
        core.current?.profileID = "other"
        expect(ShelfWriter.titles().isEmpty, "same generation alone is not a viewer")
        core.current = nil
        expect(ShelfWriter.titles().isEmpty, "no viewer means no catalog")
        var missing = receipt
        missing.values["board"] = .object(["selected": .object(["extra": .array([.array([.string("search"), .string("query")])])])])
        core.publish(missing, pages)
        expect(ShelfWriter.titles().isEmpty, "a filtered search is not the common Home list")
        missing = receipt
        missing.values["ctx"] = enabledContext([])
        core.publish(missing, pages)
        expect(ShelfWriter.titles().isEmpty, "installed but disabled is not enabled")
        missing = receipt
        missing.values["addon_management"] = management([installed, installed])
        core.publish(missing, pages)
        expect(ShelfWriter.titles().isEmpty, "ambiguous inventory fails closed")
        missing.values["addon_management"] = management([installed])
        let changed: VortxJSON = .object(["id": .string("com.linvo.cinemeta"), "catalogs": manifest["catalogs"]!])
        missing.values["ctx"] = enabledContext([.init(id: "changed", transportUrl: base, manifest: changed)])
        core.publish(missing, pages)
        expect(ShelfWriter.titles().isEmpty, "different manifests for the same base do not agree")
        missing = receipt
        missing.values["addon_management"] = enabled
        core.publish(missing, pages)
        expect(ShelfWriter.titles().isEmpty, "an unprotected provider cannot publish")
        let different = base + "?private"
        let disguised: VortxJSON = .object(["transportUrl": .string(different), "manifest": manifest,
            "flags": .object(["protected": .bool(true)])])
        missing.values["ctx"] = enabledContext([.init(id: "foreign", transportUrl: different, manifest: manifest)])
        missing.values["addon_management"] = management([disguised])
        core.publish(missing, [[page(different, "movie")]])
        expect(ShelfWriter.titles().isEmpty, "configured lookalike cannot claim a public catalog")
        core.publish(receipt, [[page(base, "movie"), page(different, "movie")], [page(base, "series", "foreign")]])
        expect(ShelfWriter.titles().isEmpty, "a mixed-page result or undeclared catalog never enters a public shelf")
        core.publish(receipt, pages)
        let beforeClear = ShelfWriter.delayedWrite()
        core.boardRows = []
        expect(!beforeClear(), "a cleared board cannot be republished by an earlier pass")
        let old = TopShelfPlan.RetainedRecommendations(profileID: "owner", savedAt: Date(timeIntervalSince1970: 990),
            forYou: [], catalogs: [.init(id: "tt33", type: "movie", title: "Removed", poster: nil,
                                        background: nil, summary: nil, genre: nil, releaseInfo: nil)])
        expect(ShelfWriter.titles(retained: old).isEmpty, "no native board means no unverified retained catalog")
        let rails = [("movie", "top"), ("series", "top"), ("movie", "year"), ("series", "year")]
        core.publish(receipt, rails.map { [page(base, $0.0, $0.1)] })
        core.boardRows = try rails.enumerated().map { index, rail in
            let (type, category) = rail
            let titles = try (0..<35).map { position -> CoreMeta in
                let meta = ["type": type, "id": "tt\(1000000 + index * 100 + position)", "name": "\(type).\(category).\(position)"]
                return try JSONDecoder().decode(CoreMeta.self, from: JSONEncoder().encode(meta))
            }
            return CoreBoardRow(pageGeneration: "\(type).\(category)", id: "\(base)|\(type)|\(category)", title: "Public",
                                type: type, items: titles, engineIndex: index)
        }
        ShelfWriter.currentSpotlightDay = 0
        let firstMix = ShelfWriter.titles()
        expect(firstMix.count == 16 && firstMix.prefix(4).map(\.title) ==
            ["movie.year.0", "series.year.0", "movie.top.0", "series.top.0"], "new and popular rails reach the spotlight")
        ShelfWriter.currentSpotlightDay = 1
        let nextMix = ShelfWriter.titles()
        expect(nextMix.count == 16 && Set(firstMix.map(\.id)) != Set(nextMix.map(\.id))
            && nextMix.filter { $0.type == "movie" }.count == 8, "a new day rotates the mixed reserve")
        CatalogPrefsStore.hiddenRows = Set(core.boardRows.filter { $0.id.hasSuffix("|year") }.map(\.id))
        expect(ShelfWriter.titles().count == 16 && ShelfWriter.titles().allSatisfy { $0.title.contains(".top.") },
               "hidden new release rails contribute no titles")
        CatalogPrefsStore.hiddenRows = []
        ShelfWriter.currentSpotlightDay = nil
        expect(ShelfWriter.titles().count == 8 && ShelfWriter.titles().allSatisfy { $0.title.contains(".top.") },
               "classic preserves the first visible rows and the old cap")
        if failures > 0 { exit(1) }
    }
}
