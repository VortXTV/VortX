// Source contract for the macOS in-window navigation and category Settings workspace.
//
// Run from the repository root:
//
//   swift app/Tests/MacSettingsShellContractTests.swift
//
// This intentionally checks source wiring, not a physical Mac interaction receipt. The native build
// remains the compiler/UI verification for SwiftUI and AppKit.

import Foundation

private var failures = 0

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if condition() {
        print("PASS  \(message)")
    } else {
        failures += 1
        print("FAIL  \(message)")
    }
}

private func source(_ relativePath: String, root: URL) -> String? {
    try? String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
}

private func occurrences(of needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}

let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath)
guard let app = source("app/SourcesiOS/VortXiOSApp.swift", root: root),
      let rootView = source("app/SourcesiOS/iOSRootView.swift", root: root),
      let navigation = source("app/SourcesiOS/CinemaNavigationArtwork.swift", root: root),
      let settings = source("app/SourcesiOS/iOSSettingsView.swift", root: root) else {
    fputs("FAIL  read Mac shell sources\n", stderr)
    exit(1)
}

require(!app.contains("\n        Settings {"), "Mac app declares no separate Settings scene")
require(!app.contains("MacSettingsSurface"), "Mac app has no duplicate settings TabView host")
require(app.contains("CommandGroup(replacing: .appSettings)"), "standard app Settings command is replaced")
require(app.contains("Button(\"Settings…\") { MacCommands.go(.settings) }"), "app Settings command routes in-window")
require(app.contains("CommandMenu(\"Go\")"), "Mac restores the Go menu")
require(app.contains("Button(\"Live TV\")  { MacCommands.go(.live) }.keyboardShortcut(\"3\", modifiers: .command)"),
        "Go menu exposes Live TV with Cmd-3")
require(app.contains("Button(\"Add-ons\")  { MacCommands.go(.addons) }.keyboardShortcut(\"5\", modifiers: .command)"),
        "Go menu exposes Add-ons with Cmd-5")
require(app.contains("Button(\"Search\")   { MacCommands.go(.search) }.keyboardShortcut(\"f\", modifiers: .command)"),
        "Go menu exposes Search with Cmd-F")

require(!rootView.contains("@Environment(\\.openSettings)"), "root does not use openSettings")
require(!rootView.contains("SettingsLink"), "root has no SettingsLink")
require(rootView.contains("private var macDesktopShell: some View"), "root has a dedicated desktop shell")
require(!rootView.contains("macSidebar"), "desktop main navigation has no rejected sidebar")
require(rootView.contains("CinemaNavigationShell {\n            cinematicTopBar\n        } content: {\n            measuredTabContent")
        && navigation.contains(".safeAreaBar(edge: .top, spacing: 0) { navigation }")
        && navigation.contains("content.safeAreaInset(edge: .top, spacing: 0) {"),
        "desktop shell hosts horizontal TV-inspired top navigation without obscuring forms")
require(rootView.contains("ForEach(visibleTabs, id: \\.rawValue) { item in\n                horizontalTabButton(item)"),
        "horizontal navigation uses the same visibility-filtered destinations")
require(rootView.contains("ViewThatFits(in: .horizontal)") && rootView.contains("horizontalTabItems.fixedSize(horizontal: true, vertical: true)"),
        "wide horizontal navigation hugs its destinations with a scrolling overflow fallback")
require(rootView.contains("if topNavigation {\n                    CinemaNavigationShell {")
        && rootView.contains("CinemaCompactNavigationShell {\n                        measuredTabContent\n                    } navigation: {\n                        bottomTabBarRow")
        && rootView.contains(".safeAreaInset(edge: compactTop ? .top : .bottom, spacing: 0) { navigation }")
        && rootView.contains("@Entry var cinemaCompactTopNavigation = false")
        && rootView.contains(".environment(\\.cinemaCompactTopNavigation, simpleViewOptions.compactTop)"),
        "mobile shell reserves real top/bottom chrome space outside the detail viewport")
require(rootView.contains("ScrollView(.horizontal, showsIndicators: false)") && rootView.contains("proxy.scrollTo(item.rawValue, anchor: .center)"),
        "narrow desktop navigation scrolls selected routes into view")
require(rootView.contains("geometry.size.width >= 760") && rootView.contains("UIDevice.current.userInterfaceIdiom == .pad"),
        "wide iPad uses top navigation while phones and narrow windows retain a bottom bar")
require(rootView.contains("TabBarPrefs.compactLayout(visible: visibleTabs") && rootView.contains("ForEach(compactTabLayout.overflow"),
        "compact More menu cannot resurrect hidden destinations")
require(rootView.contains("private var selectedTabContent: some View"), "one route owner feeds phone and Mac")
require(rootView.contains("case .addons:\n            AddonsView()"), "Add-ons route renders AddonsView")
require(rootView.contains("case .settings:\n            iOSSettingsView()"), "Settings route renders the in-window form")
require(occurrences(of: "iOSSettingsView()", in: rootView) == 1,
        "root owns exactly one Settings form route")
require(rootView.contains("@FocusState private var tabFocus: MacBrowseFocus?"), "horizontal navigation retains keyboard focus state")
require(rootView.contains("@State private var macQuery = \"\""), "desktop chrome retains media search state")
require(rootView.contains(".focused($macSearchFocused)") && rootView.contains("private func submitMacSearch()") && rootView.contains(".popover(isPresented: $macSearchPresented)"),
        "Cmd-F search remains focusable and routes to the existing search host")
require(rootView.contains(".frame(minWidth: 28, minHeight: 28)") && rootView.contains(".accessibilityLabel(\"Clear search\")"),
        "desktop clear-search control has an accessible hit target")
require(rootView.contains(".onExitCommand") && rootView.contains("tabFocus = .tab(tab.rawValue)"),
        "Escape returns desktop chrome focus to the active route")
require(rootView.contains("if item == .library, activeDownloadCount > 0"), "download badge survives in Library navigation")
require(rootView.contains("reduceMotion ? nil : .easeOut"), "shell respects Reduce Motion")
let searchView = rootView.components(separatedBy: "struct iOSSearchView: View {").last?
    .components(separatedBy: "struct iOSDiscoverView: View {").first ?? ""
require(searchView.contains(".safeAreaInset(edge: .top, spacing: 0) { touchSearchField }") &&
        searchView.contains("TextField(\"Movies or series\", text: $query)"),
        "touch Search owns a visible top field outside the bottom navigation")
require(!searchView.contains(".searchable(text:") && !searchView.contains(".searchCompletion("),
        "touch Search no longer delegates its field or suggestions to an overlapping OS accessory")
require(searchView.contains("if isTyping && !suggestionTitles.isEmpty { touchSearchSuggestions }") &&
        searchView.contains("query = title\n                        submitTouchSearch(title)"),
        "inline search suggestions retain the engine query and submit path")
require(searchView.contains("let alreadySubmitted = submittedSuggestion == value") &&
        searchView.contains("if alreadySubmitted { return }") &&
        searchView.contains("scheduleSearch(value)") && searchView.contains("core.search(value)") &&
        searchView.contains("searchFocused = false"),
        "touch search retains debounce, immediate submit and keyboard dismissal")
require(searchView.contains(".onValueChange(of: isActive) { active in if !active { searchFocused = false } }") &&
        searchView.contains(".onValueChange(of: path.count) { count in if count > 0 { searchFocused = false } }"),
        "hidden Search and pushed details do not strand keyboard focus")
require(searchView.contains(".onReceive(MacSearchBridge.shared.$pending)"),
        "desktop search keeps its existing bridge without adding window toolbar items")
require(searchView.contains(".safeAreaInset(edge: .top, spacing: 0) { macInlineSearchField }") &&
        searchView.contains("private var macInlineSearchField: some View") &&
        searchView.contains(".focused($macInlineSearchFocused)"),
        "Mac Search has a visible in-content field independent of the global popover")
require(searchView.contains(".onValueChange(of: isActive) { active in if !active { macInlineSearchFocused = false } }") &&
        searchView.contains(".onValueChange(of: path.count) { count in if count > 0 { macInlineSearchFocused = false } }"),
        "Mac Search releases field focus when hidden or navigating into a result")

require(settings.contains("private var macSettingsShell: some View"), "Settings has a desktop workspace")
require(settings.contains("private var macSettingsCategoryRail: some View"), "Settings exposes navigable categories")
require(settings.contains("@State private var macSettingsCategory: MacSettingsCategory = .profile"),
        "Settings keeps explicit category selection")
require(settings.contains("ForEach(macVisibleCategories)") &&
        settings.contains("sectionLayout.sections(showingAll: showAllSettings)") &&
        settings.contains("sectionLayout.selection(macSettingsCategory") &&
        settings.contains("SettingsSectionControls(layout: $sectionLayout, showAll: $showAllSettings, searching: isSearching)"),
        "desktop categories follow the local layout with Show all and a visible selection")
require(settings.contains("macSettingsCategory == category ? Theme.Palette.onAccent : Theme.Palette.textSecondary") &&
        settings.contains("macSettingsCategory == category ? VortXGlass.selectedFace(Theme.Palette.accent) : .clear"),
        "selected Settings labels and icons use contrasting ink on the selected profile colour")
let interests = source("app/SourcesShared/ForYouInterestsView.swift", root: root) ?? ""
require(interests.contains(".vortxDialogSurface()") &&
        interests.contains(".safeAreaInset(edge: .bottom, spacing: 0)") &&
        interests.contains("Divider()\n                if let errorMessage") &&
        interests.contains("ViewThatFits(in: .horizontal)") &&
        interests.contains("VStack(spacing: Theme.Space.xs) { actionButtons }") &&
        !interests.contains("#if !os(macOS)\n                actionButtons"),
        "the shared interests footer stays visible and can stack long actions")
require(settings.contains("private func settingsSection(_ section: SettingsSearchSection) -> AnyView") &&
        settings.components(separatedBy: "settingsSection(section)").count == 3 &&
        settings.contains("ForEach(touchVisibleSettingsSections, id: \\.self)") &&
        settings.components(separatedBy: "return AnyView(styledSettingsSection(").count == 19,
        "mobile and desktop build the same 18 individual sections without a stack-heavy aggregate Form")
require(occurrences(of: "SettingsSearchSection.allCases.filter(sectionMatches)", in: settings) == 2,
        "settings search spans every category")
require(settings.contains(".safeAreaInset(edge: .top, spacing: 0) { macSettingsSearchField }") &&
        settings.contains(".focused($macSettingsSearchFocused)") &&
        settings.contains(".simultaneousGesture(TapGesture().onEnded { macSettingsSearchFocused = true })"),
        "Mac Settings keeps a full clickable search field outside the dynamic form rows")
require(settings.contains(".onDisappear { macSettingsSearchFocused = false }") &&
        settings.contains("macSettingsSearchFocused = false\n                        macSettingsCategory = category"),
        "leaving Settings or choosing a category releases the editor")
for required in ["accountSection", "playbackSection", "streamsSection", "serverSection", "audioSubtitleSection", "subtitleSection", "advancedSection", "backupSection"] {
    require(settings.contains(required), "desktop settings retains \(required)")
}
require(settings.contains(".sheet(isPresented: $showDiagExport") && settings.contains(".fileExporter(isPresented: $showBackupExporter"),
        "desktop workspace retains existing settings presentations")

if failures > 0 {
    fputs("\n\(failures) Mac settings shell contract failure(s)\n", stderr)
    exit(1)
}

print("\nALL PASS")
