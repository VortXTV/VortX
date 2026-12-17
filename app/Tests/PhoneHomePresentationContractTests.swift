import Foundation

let root = CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath

func source(_ path: String) throws -> String {
    try String(contentsOfFile: root + "/" + path, encoding: .utf8)
}

var checks = 0
func expect(_ condition: Bool, _ label: String) {
    precondition(condition, label)
    checks += 1
}

let sourceText = try source("app/SourcesiOS/iOSRootView.swift")
let home = sourceText.components(separatedBy: "struct iOSHomeView: View {")[1]
    .components(separatedBy: "/// Reorder + hide the Home rows")[0]
let library = sourceText.components(separatedBy: "struct iOSLibraryView: View {")[1]
    .components(separatedBy: "/// The offline-downloads section")[0]
let libraryHero = library.components(separatedBy: "private var heroCandidates: [FeaturedHeroItem] {")[1]
    .components(separatedBy: "private var usesOverlayLibrary")[0]
let discover = sourceText.components(separatedBy: "struct iOSDiscoverView: View {")[1]
let compactDiscover = home.components(separatedBy: "if compactPhoneHome, let onBrowse, path.isEmpty {").last ?? ""
let discoverToolbar = compactDiscover
    .components(separatedBy: "// Always-present")[0]

func hasAccessibleCompactDiscover(_ block: String) -> Bool {
    block.contains("Button(action: onBrowse)")
        && block.contains("Label(\"Discover\", systemImage: \"safari\")")
        && block.contains(".labelStyle(.iconOnly)")
        && block.contains(".frame(width: 44, height: 44)")
        && block.contains(".vortxNavigationDisc()")
        && block.contains(".accessibilityLabel(\"Discover\")")
        && block.contains(".accessibilityHint(\"Browse genres and catalogs\")")
}
expect(hasAccessibleCompactDiscover(discoverToolbar),
       "compact Discover uses an accessible fixed-size icon instead of wrapping its name vertically")
for removed in [".vortxNavigationDisc()", ".labelStyle(.iconOnly)", ".frame(width: 44, height: 44)",
                ".accessibilityLabel(\"Discover\")", "Button(action: onBrowse)"] {
    expect(!hasAccessibleCompactDiscover(discoverToolbar.replacingOccurrences(of: removed, with: "")),
           "compact Discover contract rejects removal of " + removed)
}

let lobby = try source("app/SourcesShared/WatchPartyLobby.swift")
let primary = home.components(separatedBy: "ToolbarItemGroup(placement: .primaryAction) {").last?
    .components(separatedBy: "if !(account.isSignedIn").first ?? ""
func hasPartyBeforeCustomize(_ block: String) -> Bool {
    guard let party = block.range(of: "WatchPartyBrowseButton(iconOnly: true)"),
          let customize = block.range(of: "Button { showCustomizeHome = true }"),
          block.contains("if UIDevice.current.userInterfaceIdiom == .phone, path.isEmpty"),
          block.contains("slider.horizontal.3") else { return false }
    return party.lowerBound < customize.lowerBound
}
expect(hasPartyBeforeCustomize(primary), "iPhone places Watch Party before the Customize sliders")
for removed in ["WatchPartyBrowseButton(iconOnly: true)", "slider.horizontal.3", "path.isEmpty"] {
    expect(!hasPartyBeforeCustomize(primary.replacingOccurrences(of: removed, with: "")),
           "iPhone toolbar regression must detect removal of " + removed)
}
expect(sourceText.contains("if !usesPhoneToolbar {") && !sourceText.contains("if !usesPhoneToolbar ||")
       && sourceText.contains("isActive, showsPhoneParty, UIDevice.current.userInterfaceIdiom == .phone"),
       "all iPhone tabs use the toolbar instead of a separate action row")
let action = lobby.components(separatedBy: "struct WatchPartyBrowseButton: View {").last?
    .components(separatedBy: "struct WatchPartyBrowseStatus: View {").first ?? ""
expect(action.contains(".vortxNavigationDisc()") && action.contains("if lobby.eligible, let activation") && action.contains("person.2.fill")
    && action.contains(".frame(width: 44, height: 44)") && action.contains(".accessibilityLabel(\"Watch Party\")"),
    "the people icon has a 44 point target and spoken label")
expect(sourceText.contains("WatchPartyEntry(activation: partyActivation)")
    && !sourceText.components(separatedBy: "private var mobileCinematicShell: some View {").last!
        .components(separatedBy: "private var measuredTabContent").first!.contains("WatchPartyEntry("),
    "resizing the tab layout must not replace the pending invite presenter")

expect(sourceText.contains("homeModeButton(\"Discover\", discover: true)"),
       "Home keeps the root Browse route while presenting its user-facing label as Discover")
expect(sourceText.contains("private func homeModeButton(_ title: LocalizedStringKey, discover: Bool)"),
       "Home mode selection uses the Discover route flag")
expect(sourceText.contains("UIDevice.current.userInterfaceIdiom == .phone")
       && sourceText.contains("UIDevice.current.userInterfaceIdiom == .pad && geometry.size.width >= 760"),
       "phone actions stay in the toolbar across rotation and remain distinct from iPad navigation")

expect(home.contains("@StateObject private var heroOwner = HomeHeroOwner()")
       && home.contains("private var hero: FeaturedHeroModel { heroOwner.model }")
       && !home.contains("@StateObject private var hero = FeaturedHeroModel()")
       && home.contains("HomeHeroBackdrop(model: hero, tint: heroOwner.tint,")
       && home.contains("@ObservedObject var model: FeaturedHeroModel")
       && home.contains("@ObservedObject var tint: HomeHeroOwner.Tint"),
       "only the banner and backdrop observe hero output, while Home retains the model")
expect(home.contains("private var homeAmbientCanvas: some View")
       && home.contains("let key = HomeHeroOwner.key(for: model)")
       && home.contains("canvas: theme.canvas, fallbackAccent: theme.accent,")
       && home.contains("HomeCinemaAtmosphere(canvas: canvas, tint: tint.snapshot?.value(for: key) ?? fallbackAccent")
       && home.contains("reduceTransparency: reduceTransparency, highContrast: accessibilityContrast == .increased"),
       "Home reuses its current hero tint with a profile-accent and accessibility fallback")
expect(home.contains("FeaturedHeroView(model: hero, onOpen: { path.append($0) }")
       && home.contains("onTintChange: heroOwner.acceptHomeHeroTint, extraHeight: Self.homeHeroExtension)"),
       "Home uses the shared hero's contained card geometry and owned tint callback")
let sharedHero = home.components(separatedBy: "private var homeFeaturedHero: some View {")[1]
    .components(separatedBy: "private var homeNavigation: some View {")[0]
expect(!sharedHero.contains("if compactPhoneHome") && !sharedHero.contains("RoundedRectangle"),
       "phone, iPad and Mac retain one shared hero instead of adding a duplicate card wrapper")
expect(home.contains("reduceMotion") && home.contains("onOpen: { path.append($0) }"),
       "the local wrapper preserves hero rotation accessibility and navigation actions")
expect(!home.contains("averageColor") && !home.contains("CGImage") && !home.contains("dominantColor"),
       "Home tint does not introduce repeated full-size artwork analysis")

let hero = try source("app/SourcesiOS/FeaturedHeroView.swift")
let details = hero.components(separatedBy: "private func actionRow(_ hero: FeaturedHeroItem)").last?
    .components(separatedBy: "trailerButton(hero)").first ?? ""
expect(details.contains("ViewThatFits(in: .horizontal)")
       && details.contains("Label(\"View Details\", systemImage: \"info.circle.fill\").fixedSize()")
       && details.contains("Text(\"Details\").fixedSize()")
       && details.contains(".accessibilityLabel(\"View Details\")"),
       "narrow cards shorten the detail action without splitting words or losing its spoken label")

expect(library.contains("private var heroCandidateSignature: [String]")
       && library.contains(".onValueChange(of: heroCandidateSignature)"),
       "Library reseeding observes its bounded candidate identity signature")
expect(libraryHero.contains("return overlayHeroCandidates")
       && libraryHero.contains("(core.library?.catalog ?? []).prefix(5)")
       && !libraryHero.contains("profiles.libraryItems"),
       "Library hero candidates keep engine data prefix-bounded and avoid overlay dictionary sorting")
expect(library.contains(".onReceive(profiles.$watch)")
       && library.contains("refreshOverlayHeroCandidates()"),
       "overlay hero candidates refresh from the published watch mutation signal")
expect(!library.contains(".onChange(of: core.revision)") && !library.contains(".onValueChange(of: core.revision)"),
       "Library no longer reseeds its full candidate pool for every core revision")
expect(discover.contains("private var heroCandidateSignature: [String]")
       && discover.contains(".onValueChange(of: heroCandidateSignature)"),
       "Discover reseeding observes its bounded candidate identity signature")
expect(!discover.contains(".onChange(of: core.revision)") && !discover.contains(".onValueChange(of: core.revision)"),
       "Discover no longer reseeds its full candidate pool for every core revision")

print("PhoneHomePresentationContractTests: \(checks) checks passed")
