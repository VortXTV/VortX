// Source boundaries only, not file-provider, native CAS or device acceptance evidence.
// Run after integration from the repository root with: swift app/Tests/XperienceCollectionsUISourceContractTests.swift
import Foundation

var failures = 0
@MainActor func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if condition() { print("PASS  \(message)") }
    else { failures += 1; print("FAIL  \(message)") }
}
let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath)
@MainActor func source(_ path: String) -> String { (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? "" }
let view = source("app/SourcesShared/XperienceCollectionsBrowserView.swift")
let model = source("app/SourcesShared/XperienceCollectionsViewModel.swift")
let tv = source("app/SourcesTV/HomeView.swift")
let touch = source("app/SourcesiOS/iOSRootView.swift")
let collections = source("app/SourcesShared/CurationCollectionsIntegration.swift")
let scope = source("app/SourcesShared/CurationReadScope.swift")
let integrations = source("app/SourcesShared/IntegrationsSettingsView.swift")
require(!view.isEmpty && !model.isEmpty, "UI source exists")
require(view.contains("#if os(iOS) || os(macOS)\n/// One immutable presenter identity") && view.contains("allowedContentTypes: [.json]"),
        "file import is conditionally available on iOS and Mac")
require(view.contains("if let ticket = model.beginFileImport() { chooserTicket = ticket }") &&
        model.contains("func previewFile(_ url: URL, ticket originalTicket: XperienceFileImportTicket)"),
        "file admission captures a ticket before the chooser and requires that original ticket")
require(view.contains("SecureField(\"Paste JSON export content\"") && view.contains("pastedJSON = \"\""),
        "paste JSON input is hidden and cleared")
require(model.contains("XperienceImportPrivacy.validate(edit)") && model.contains("self.installPreview(document, existingMappings: [:])"),
        "whole raw export passes privacy admission before preview")
let commit = model.components(separatedBy: "func commitStaged(_ original: XperienceSaveConfirmation) {").last?.components(separatedBy: "func collection(namespace").first ?? ""
require(!commit.isEmpty && !commit.contains("store.capture()") && commit.contains("lease: commit.lease"),
        "save retains the original lease and never recaptures a successor")
require(view.contains("confirmationDialog(\"Replace this saved import?\"") && model.contains("let replacement: XperienceSavedNamespace?"),
        "namespace replacement requires confirmation of staged inputs")
require(model.contains("namespace.bindings[XperienceAddonBinding.key(for: source)]") &&
        model.contains("installed.resolve(source, mapping: mapping)"), "browsing requires a saved exact installed-instance mapping")
require(view.contains("XperienceCatalogClient.load(source: request.source, candidate: request.candidate") &&
        view.contains("model.accepts(request.generation)"), "guarded catalog results are fenced before publication")
for forbidden in ["URLSession", "installAddon(", "canonicalTransport", "transportDigest", "safeHost", "AsyncImage", "PosterImageLoader", "seedBackdrop:", "seedLogo:", "autoPlayOnAppear:"] {
    require(!view.contains(forbidden), "view does not expose or use \(forbidden)")
}
require(view.contains("collections.filter(\\.pinToTop) + collections.filter { !$0.pinToTop }") &&
        view.contains("if collection.showAllTab"), "pinned ordering and optional All visibility use export semantics")
require(view.contains("DetailView(type: type, id: id)") && view.contains("iOSDetailView(id: id, type: type, title: title)"),
        "title selection opens existing native detail routes")
require(!tv.contains("XperienceHomeEntry()") && tv.contains("navigationDestination(for: XperienceHomeRoute.self)") &&
        tv.contains("CurationCollectionsHome(resolved:") && tv.contains("railPrefs.arrange(HomeRail.tvDefaultOrder)"),
        "tvOS retains its registered import route while collections stay inside arranged Home sections")
require(!touch.contains("XperienceHomeEntry()") && touch.contains("navigationDestination(for: XperienceHomeRoute.self)") &&
        touch.contains("CurationCollectionsHome(onOpen:") && touch.contains("railPrefs.arrange(HomeRail.iOSDefaultOrder)"),
        "iOS and Mac retain native detail callbacks without an unconditional import entry above Home sections")
require(!collections.isEmpty && collections.contains("ForEach(editableCollections)") &&
        collections.contains("ticket.isCurrent ? store.collections : []") &&
        collections.contains("store.captureLegacyEdit(original, isNew: existing == nil)"),
        "legacy labels and editor gestures use the original current common read owner")
require(scope.contains("@ObservedObject private var lifetime: CurationReadLifetime") &&
        scope.contains("ticket.isCurrent && ticket.artworkLifetime.isActive && store.ready"),
        "nested collection destinations independently observe and gate their original lifetime")
require(integrations.contains("XperienceCollectionsConnectCard()") && integrations.contains("NuvioConnectCard()"),
        "JSON import and existing manifest-link import remain distinct")
require(view.contains("Save first checks your VortX account backup and may merge account updates on this device. The import is confirmed after its local save; cloud upload is separate.") &&
        !view.contains("Save checks and synchronizes your VortX account first"),
        "Save copy distinguishes account preparation and local acknowledgement from cloud upload")
// Resource ownership boundaries. These assertions inspect wiring; they do not execute cancellation.
require(model.contains("private var readWorker: Task<XperienceCollections.Document, Error>?") &&
        model.contains("withTaskCancellationHandler") && model.contains("worker.cancel()"),
        "the detached import worker has an owner and parent cancellation propagation")
let fileRead = model.components(separatedBy: "nonisolated private static func readSelectedFile").last ?? ""
require(fileRead.contains("while data.count <= XperienceCollections.maximumBytes {\n            try Task.checkCancellation()") &&
        fileRead.components(separatedBy: "try Task.checkCancellation()").count >= 5,
        "bounded file chunks cooperatively observe cancellation before and after reads")
require(model.contains("let document = try XperienceCollections.parse(data)\n            try Task.checkCancellation()") &&
        model.contains("try XperienceImportPrivacy.validate(edit)\n            try Task.checkCancellation()"),
        "parse and privacy stages cannot publish after worker cancellation")
require(view.contains(".onDisappear {") && view.contains("model.stop()") &&
        model.contains("chooserAdmission.invalidate()"),
        "leaving the browser invalidates chooser authority and stops input and save work")
require(model.contains("self.readRequestID == requestID") && model.contains("self.saveRequestID == requestID"),
        "retired import and save callbacks cannot publish into successor work")
require(view.contains("@State private var loadTask: Task<Void, Never>?") &&
        view.contains(".onDisappear { cancelLoad() }") && view.contains("loadTask?.cancel(); loadTask = nil"),
        "catalog pages retain and cancel their request owner")
require(view.contains("Button(\"Load more\") { startLoad(next: true) }") &&
        view.contains("Button(\"Retry\") { startLoad(next: false) }") &&
        !view.contains("Task { await load(next: true) }") && !view.contains("Task { await load(next: false) }"),
        "initial, retry and pagination requests share the catalog owner")
require(view.contains("loadRequestID == requestID") && view.contains("cancelLoad(clear: true)"),
        "catalog publication and cleanup are fenced by request and profile generations")
require(view.contains(".accessibilityAddTraits(model.destination == \"append\" ? .isSelected : [])") &&
        view.contains(".accessibilityAddTraits(row.selection == choice.id ? .isSelected : [])") &&
        view.contains(".accessibilityAddTraits(row.selection == nil ? .isSelected : [])"),
        "destination and installed-instance choices expose their selected state")
require(view.contains("Use this installed instance for \\(row.title)") &&
        model.contains("Installed instance \\(installed.displayOrdinal(at: index))"),
        "binding hints identify the safe source label while preserving ordinal instance labels")
require(model.contains("installed.candidates.enumerated()") &&
        model.contains("installed.resolve(entry.source, mapping: candidate.mapping)") &&
        model.contains("installed.mappingMatches(mappings[entry.key], candidate: candidate)") &&
        model.contains("installed.hasRejectedDescriptor(for: entry.source)"),
        "every offered installed instance uses rejected-descriptor-aware admission and exact identity selection")
require(model.contains("Choose a listed valid instance or repair your add-ons.") &&
        view.contains("loadTask?.cancel(); loadTask = nil") &&
        view.contains("loadRequestID == requestID"),
        "unavailable projection has an actionable bounded message and retains original request cancellation fences")
let routes = view.components(separatedBy: "@ViewBuilder private func destination").last?.components(separatedBy: "private func card").first ?? ""
require(routes.components(separatedBy: ".macBackAffordance()").count == 5 &&
        view.contains("Return and reload.\")\n                    #if os(macOS)\n                    .macBackAffordance()"),
        "all pushed browser pages and the stale route fallback retain Mac Back and keyboard escape")
let filePreview = model.components(separatedBy: "func previewFile(_ url: URL, ticket").last?.components(separatedBy: "private func canPublishFile").first ?? ""
require(filePreview.contains("chooserAdmission.admit(originalTicket.admission, currentGeneration: generation)") &&
        filePreview.contains("originalLease: originalTicket.lease") &&
        filePreview.contains("requestGeneration: originalTicket.generation, originalTicket: originalTicket"),
        "the exact original chooser ticket supplies read admission, lease and generation")
require(!filePreview.contains("guard isLive") && !filePreview.contains("let captured = lease") &&
        !filePreview.contains("store.capture()") && !view.contains("inputVisible"),
        "negative control rejects latest-lease and boolean-visibility chooser admission")
let presenter = view.components(separatedBy: "private struct XperienceFileImportPresenter").last?.components(separatedBy: "private struct XperienceCollectionPage").first ?? ""
require(presenter.contains("let ticket: XperienceFileImportTicket") &&
        presenter.contains("{ [ticket, onResult] result in") && presenter.contains("onResult(ticket, result)") &&
        view.contains(".id(chooserTicket.id)"),
        "each provider completion captures its own immutable presentation ticket")
require(model.contains("chooserAdmission.cancel(originalTicket.admission, currentGeneration: generation)") &&
        view.contains("model.cancelFileImport(originalTicket)") &&
        view.contains("model.previewFile(url, ticket: originalTicket)"),
        "success, failure and cancellation carry the same original ticket")
require(model.contains("chooserAdmission.permitsPublication(originalTicket.admission, currentGeneration: generation)") &&
        model.contains("self.store.isCurrent(captured), self.canPublishFile(originalTicket)"),
        "the original chooser ticket remains active through file publication")
require(!view.contains("model.previewFile(url)") && !view.contains("model.cancelInput()"),
        "negative control rejects ticketless result and cancellation calls")
// Original gesture wiring; runtime schedules are covered separately by lifecycle proposals.
require(model.contains("@Published private(set) var label") && model.contains("@Published private(set) var destination") &&
        !view.contains("$model.label") && view.contains("model.setLabel($0, original: original)") &&
        view.contains("model.setDestination(namespace.field, original: original)"),
        "preview text and destination callbacks retain the original presentation")
require(view.contains("previewCard(document, original: identity)") && view.contains("model.stageSave(original)") &&
        view.contains("model.chooseInstance(row: row.id, choice: choice.id, original: original)") &&
        model.contains("previewIdentity == original && accepts(original.generation)"),
        "Save and same-ID binding actions cannot adopt a successor preview")
let review = model.components(separatedBy: "func reviewSaved(_ field: String, original:").last?.components(separatedBy: "private func installPreview").first ?? ""
require(review.contains("savedIdentity == original, accepts(original.generation)") && !review.contains("beginImport()") &&
        !review.contains("store.capture()") && view.contains("model.reviewSaved(namespace.field, original: original)"),
        "saved-row review checks its rendered list and preserves the original lease")
require(commit.contains("commit.confirmation == original") &&
        model.contains("guard pending?.confirmation == original else { return }") &&
        view.contains("model.commitStaged(original)") && view.contains("model.cancelStaged(original)") &&
        view.contains("confirmReplacement == original") && view.contains("} message: { _ in") &&
        view.contains("guard model.previewIdentity == original else { return }"),
        "confirmation actions and dismissal cannot target or clear successor presentation")
let defaultsModel = source("app/SourcesShared/CurationDefaultsModel.swift")
let defaultsShelf = source("app/SourcesShared/CurationDefaultsHomeShelf.swift")
let appearance = source("app/SourcesShared/CurationAppearanceEditor.swift")
let curated = source("app/SourcesShared/CuratedCollections.swift")
require(collections.contains("return defaults.currentCollections() + store.richCollections") &&
        collections.contains(".task { await defaults.loadIfNeeded() }") &&
        defaultsModel.contains("fallback: @escaping Fallback = { CurationStarterCollections.collections }"),
        "remote public definitions retain the local fallback and join one shared metadata model")
for (platform, home) in [("TV", tv), ("iOS/Mac", touch)] {
    let hub = home.components(separatedBy: "case .collectionsHub:").dropFirst().first?
        .components(separatedBy: "case .topPicks:").first ?? ""
    require(home.components(separatedBy: "CurationDefaultsHomeShelf(").count == 2 &&
            hub.contains("CurationDefaultsHomeShelf(") && hub.contains("showCollectionsHub, CollectionsHubModel.isAvailable"),
            "\(platform) inserts one defaults shelf only in the existing arranged Home hub")
}
require(defaultsShelf.contains("defaults.currentCollections().filter { $0.id != \"vortx.discover\" }") &&
        defaultsShelf.contains("guard ticket.isCurrent else { return [] }") &&
        defaultsShelf.contains("CurationCollectionDestination(collection: collection, ticket: ticket, onOpen: onOpen)"),
        "Home avoids duplicate Discover and retains original read ownership and detail routing")
let selectedEditorial = curated.components(separatedBy: "static func collectionTitles(for id: String)").last?
    .components(separatedBy: "/// Build the editorial rails once").first ?? ""
require(selectedEditorial.contains("definitions.first(where: { $0.id == id })") &&
        selectedEditorial.contains("return await fetch(definition: definition)") && !selectedEditorial.contains("fetchAll") &&
        appearance.contains("ForEach(defaults.currentCollections())"),
        "editorial folders resolve only a known selected definition without loading every rail")
let layout = source("app/SourcesShared/HomeCatalogueEditor.swift")
let projected = source("app/SourcesShared/HomeCatalogueRows.swift")
for (platform, home) in [("TV", tv), ("iOS/Mac", touch)] {
    require(home.contains("HomeCatalogueEditorLink()") && home.contains("HomeCatalogueRows("),
            "\(platform) presents the live editor from Home and projects folders into the real board")
    require(home.contains("visibleHomeRows") && home.contains("loadBoardRowNextPage(row"),
            "\(platform) uses visible rows for Home suggestions and retains original row pagination")
}
require(layout.contains("Group catalogues") && layout.contains("Reset layout") &&
        layout.contains("AddonsView()") && layout.contains("XperienceCollectionsBrowserView()") &&
        layout.contains("Move to folder") && layout.contains("Rename folder") &&
        layout.contains("Remove folder") && layout.contains("Move up") && layout.contains("Move down"),
        "shared editor exposes grouping, native installation, import and remote-friendly controls")
require(projected.contains("ForEach") && projected.contains(".focused(") &&
        projected.contains("refreshHomeCatalogueDemand") && !projected.contains("URLSession"),
        "Home folder expansion keeps stable focus and requests the visible board window without per-title requests")
require(collections.contains("HomeCatalogueLayout.collection(") &&
        collections.contains("imports.namespaces.flatMap(CurationImportProjection.collections)") &&
        collections.contains("ticket.isCurrent") && collections.contains("lifetime.bindImports(ticket.importFingerprints)"),
        "Home projects selected saved Xperience groups through the existing guarded folder destinations")
require(projected.contains("homeProfilePublished") && layout.contains("@ObservedObject private var store = HomeCatalogueStore.shared") &&
        layout.contains("onDismiss:") && collections.contains(".onReceive(homeLayout.editorClosed)") &&
        collections.contains("original == homeLayout.owner"),
        "late owner publication refreshes Home and a completed editor reloads stale imports only for its viewer")
let profiles = source("app/SourcesShared/Profiles.swift")
let removal = profiles.components(separatedBy: "try await CoreBridge.shared.deleteNativeProfile(profile.id, target: captured)").last?
    .components(separatedBy: "catch {").first ?? ""
require(removal.contains("HomeCatalogueStore.shared.purge(account: binding.credential.namespace, profileID: profile.id)") &&
        projected.contains("if cached?.key == key"), "acknowledged removal purges only the deleted profile's local layout and cache")
let dedicated = source("app/SourcesShared/HomeBingeCatView.swift")
let transfer = source("app/SourcesShared/HomeCatalogueExportView.swift")
let filtered = source("app/SourcesShared/HomeGenreView.swift")
let tvCard = source("app/SourcesTV/SharedUI.swift")
require(layout.contains("Hide repeated titles") && layout.contains("Reset this row") &&
        layout.contains("Row preview") && layout.contains("RowStyle.Shape.allCases") &&
        layout.contains("RowStyle.Ranking.allCases") && layout.contains("constrainOversizedItems: true"),
        "catalogue row controls wrap, preview their choices and reset independently")
require(projected.contains("HomeCatalogueCardCache()") && projected.contains("PosterImageLoader.cached(") &&
        !projected.contains("PosterImageLoader.load(") && !projected.contains("AsyncImage") &&
        projected.contains("cards.pageControls.contains(id)") && projected.contains("cards.rows[id]"),
        "the shared Home uses the projected cards, explicit paging and memory-only folder art")
require(touch.contains("homeCatalogueShape") && touch.contains("HomeCatalogueKeyboard.self") &&
        tv.contains("homeCatalogueShape") && tvCard.contains("homeCatalogueShape") &&
        filtered.contains("homeCatalogueShape") && filtered.contains("store.layout.hideRepeats"),
        "phone, tablet, Mac keyboard, TV wall, TV rail and genre rows consume the shared choices")
let results = source("app/SourcesShared/HomeGenreResults.swift")
require(touch.contains("cataloguePresentation.keyboardRails(") &&
        touch.contains(".onPreferenceChange(HomeGenreKeyboard.self)") &&
        touch.contains(".environment(\\.homeGenreFocus, $macFocus)") &&
        filtered.contains(".focused(focus, equals: target)") &&
        filtered.contains(".preference(key: HomeGenreKeyboard.self") &&
        filtered.contains("scrollTo("),
        "Mac arrows follow the displayed filtered rails with a distinct focus namespace, scrolling and a shared focus binding")
require(layout.contains("HomeGenreCatalogues.missing(") &&
        layout.contains("let missing = inventory.missing") && !layout.contains("unavailable.subtracting("),
        "missing-filter cleanup does not treat hidden or disabled installations as removed")
require(layout.contains("HomeGenrePicker(") && layout.contains("setGenre(") &&
        projected.contains("HomeGenreView(") && projected.contains("presentation.genres[") &&
        filtered.contains("Clear genre") && filtered.contains("accessibilityLabel") &&
        filtered.contains(".macBackAffordance()") && filtered.contains("DetailView(type:") &&
        filtered.contains("iOSDetailView(id:") && filtered.contains("Load more"),
        "Home renders the filtered selection on both platforms with accessible detail, paging and clear controls")
require(filtered.contains("nativeAddonOrderGeneration") && filtered.contains("captureNativePlaybackReadCapability") &&
        filtered.contains("store.window.expanded") && filtered.contains(".onDisappear") &&
        results.contains("followRedirects: false") && results.contains("XperienceCatalogClient.decode(") &&
        !filtered.contains("URLSession") && !filtered.contains("AsyncImage"),
        "genre pages use bounded metadata only and retire with the original viewer and catalogue")
require(view.contains("HomeCatalogueImportPreview(") && model.contains("func homeBindings(") &&
        transfer.contains("Apply folders to Home") && transfer.contains("model.homeBindings(") &&
        transfer.contains("if let genre = source.genre"),
        "an admitted file or paste preview can explicitly apply verified folders separately from saving the raw import")
require(view.contains("genreLabel(row.genre") && view.contains("genreLabel(source.genre") &&
        view.contains("screen?.allowsTitle(value)") && model.contains("genre: entry.source.genre"),
        "the complete saved browser and its binding preview distinguish safe genre labels for repeated catalogues")
require(layout.contains("Browse BingeCat") && layout.contains("Search BingeCat") &&
        dedicated.contains("followRedirects: false") && dedicated.contains("XperienceCatalogClient.decode(") &&
        dedicated.contains("captureNativePlaybackReadCapability(owner.target)") &&
        dedicated.contains("requestID == original") && dedicated.contains("task?.cancel()") &&
        dedicated.contains("DetailView(type:") && dedicated.contains("iOSDetailView(id:") &&
        !dedicated.contains("core.search") && !dedicated.contains("URLSession") && !dedicated.contains("AsyncImage"),
        "selected-only BingeCat browsing and search recheck ownership, reject redirects and retain real detail navigation")
require(layout.contains("Export folders") && transfer.contains(".fileExporter(") && transfer.contains("QRCodeImage.make(") &&
        transfer.contains("document?.revoke()") && transfer.contains("capability.isCurrent()") &&
        transfer.contains("current() == transfer"), "folder export rechecks its original viewer and data before local file or TV QR transfer")
require(dedicated.contains("Showing the first") &&
        transfer.contains("if let code, owner == store.owner") && !transfer.contains(".fullScreenCover("),
        "BingeCat explains the result limit and presenting TV QR never retires its own source view")
let boardBridge = source("app/SourcesShared/CoreBridge.swift")
require(!projected.contains("throughEnd:") && projected.contains("Load more catalogues") &&
        projected.contains("demand.autoAdvance") && projected.contains("demand.hasMoreChildren") &&
        boardBridge.contains("!index.loading") && boardBridge.contains("boardRowPageInFlight.isEmpty") &&
        boardBridge.contains("dispatchHomeCatalogueRange") && boardBridge.contains("homeCatalogueIndex = nil"),
        "Home demand uses bounded visible windows, no full-range sentinel, and waits for active absolute and item ranges")
for (name, home) in [("TV", tv), ("iOS/Mac", touch)] {
    require(home.contains("core.homeCatalogueDemand") && home.contains("catalogueVisibility") &&
            home.contains("homeLayout.window.expanded") && home.contains("cataloguePresentation.customised"),
            "\(name) uses the bounded projection and resets the hero on exclusions and collapse")
}
require(touch.contains("let metaByID = Dictionary(visibleHomeRows.flatMap") &&
        !touch.contains("let metaByID = Dictionary(core.boardRows.flatMap"),
        "hidden rows cannot supply hero metadata for an otherwise visible history item")
require(projected.contains(".onExitCommand(perform: exitAction(") &&
        projected.contains("-> (() -> Void)?") && projected.contains("let id = window.expanded") &&
        projected.contains("else { return nil }") && !projected.contains("onExitCommand(perform: expanded =="),
        "tvOS delegates Back to its parent when no live folder is open and uses a typed optional action")
require(touch.contains("!core.homeCatalogueAdmitted") && boardBridge.contains("HomeCatalogueStore.shared.planningOwner") &&
        projected.contains("ProfileStore.shared.needsPicker ? nil : planningOwner") &&
        boardBridge.contains("boardPageInFlight || homeCatalogueIndex != nil"),
        "an admitted loading window survives reappearance while a pending picker withholds editor and board access")
if failures > 0 { print("\n\(failures) Xperience UI source failure(s)"); exit(1) }
print("\nALL PASS")
