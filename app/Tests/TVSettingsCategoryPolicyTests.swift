// Standalone policy and source-boundary checks; this does not prove tvOS remote interaction.
// From the repository root, compile together with app/SourcesTV/TVSettingsCategoryPolicy.swift.
// The optional first executable argument is the repository root for the source-boundary checks.
import Foundation

@main
private enum TVSettingsCategoryPolicyTests {
    static func main() {
        var failures = 0
        func require(_ condition: @autoclosure () -> Bool, _ message: String) {
            if condition() {
                print("PASS  \(message)")
            } else {
                failures += 1
                print("FAIL  \(message)")
            }
        }

        let categories = TVSettingsCategory.allCases
        let routedSections = categories.flatMap(\.sections)
        require(Set(categories.map(\.id)).count == categories.count, "category IDs are unique")
        require(categories.allSatisfy { !$0.sections.isEmpty }, "every category has content")
        require(routedSections.count == SettingsSearchSection.allCases.count &&
                Set(routedSections) == Set(SettingsSearchSection.allCases),
                "categories route every section exactly once")
        require(categories.allSatisfy { !$0.title.isEmpty && !$0.summary.isEmpty && !$0.systemImage.isEmpty },
                "every category supplies a label, hint and symbol")
        require(TVSettingsCategory.advanced.sections == [.advanced],
                "mpv and diagnostic controls have a direct category")
        let engineNames = ["libmpv", "mpv", "ExoPlayer", "AVPlayer", "KSPlayer", "AetherEngine"]
        require(categories.allSatisfy { category in
                    !engineNames.contains { category.summary.localizedCaseInsensitiveContains($0) }
                },
                "category descriptions name no player engine")

        require(SettingsSearchSection.matchingSections(for: "") == SettingsSearchSection.allCases,
                "empty search preserves the complete inventory")
        require(SettingsSearchSection.matchingSections(for: " \n\t ") == SettingsSearchSection.allCases,
                "whitespace is an empty search")
        require(SettingsSearchSection.matchingSections(for: "  MPV\n") == [.advanced, .about],
                "search normalizes case and whitespace across categories")
        require(SettingsSearchSection.matchingSections(for: "add profile") == [.profiles],
                "profile actions stay searchable")
        require(SettingsSearchSection.matchingSections(for: "Show source explanations") == [.streams],
                "the opt-in source explanations switch is searchable")
        for term in ["save data", "network usage", "metered"] {
            require(SettingsSearchSection.matchingSections(for: term) == [.playback],
                    "network choices are discoverable with \(term)")
        }
        for term in ["quiet hours", "daily limit", "reminder"] {
            require(SettingsSearchSection.matchingSections(for: term) == [.notifications],
                    "episode alerts are discoverable with \(term)")
        }
        for term in ["Skip Intro button timing", "intro prompt", "intro offset", "intro delay"] {
            require(SettingsSearchSection.matchingSections(for: term) == [.playback],
                    "intro prompt settings are discoverable with \(term)")
        }
        for term in ["Service Health", "add-on status", "tracker", "quota"] {
            require(SettingsSearchSection.matchingSections(for: term).contains(.account),
                    "service health is discoverable with \(term)")
        }
        require(SettingsSearchSection.matchingSections(for: "export log") == [.advanced],
                "diagnostic export stays searchable")
        require(SettingsSearchSection.matchingSections(for: "subtitle") == [.audioSubtitle, .subtitle],
                "related sections stay visible together")
        require(SettingsSearchSection.matchingSections(for: "restore") == [.backup],
                "backup restore stays searchable")
        for term in ["Update notices", "Stable only", "Include betas", "Review update", "Release notes"] {
            require(SettingsSearchSection.matchingSections(for: term) == [.about],
                    "About remains discoverable with \(term)")
        }
        for term in ["top shelf", "  TopShelf  ", "TOP-SHELF", "TV Home Screen",
                     "  App Group  ", "APP GROUPS", "sideLoad", "Signing", "Top Shelf extension"] {
            require(SettingsSearchSection.matchingSections(for: term) == [.appearance],
                    "Top Shelf settings are discoverable with \(term)")
        }
        require(SettingsSearchSection.matchingSections(for: "no-such-setting-84619").isEmpty,
                "unknown terms produce an empty result")

        let profileID = UUID()
        func search(_ id: UUID? = profileID, generation: UInt64 = 3, vortx: UInt64 = 8, unlocked: Bool = true,
                    kids: Bool = false, server: Bool = true, shelf: Bool = true) -> TVSettingsSearch? {
            TVSettingsSearch(profileID: id, accountGeneration: generation, vortxGeneration: vortx, unlocked: unlocked,
                             isKids: kids, canAddServer: server, shipsTopShelf: shelf)
        }
        guard let searchAll = search() else { fatalError("Active adult should have search destinations") }
        var serverChecks = 0
        func serverAllowed() -> Bool { serverChecks += 1; return true }
        let scoped = TVSettingsSearch(profileID: profileID, accountGeneration: 3, vortxGeneration: 8, unlocked: true,
                                      isKids: false, canAddServer: serverAllowed(), shipsTopShelf: true)
        _ = scoped?.matches("subtitle delay")
        require(serverChecks == 0, "unrelated Settings input does not initialise the media server store")
        _ = scoped?.matches("Jellyfin")
        require(serverChecks == 1, "a server shortcut checks current access")
        let query = "  TOP-sheFl  "
        let shelfHits = searchAll.matches(query)
        require(shelfHits.map(\.action) == [.topShelf] && searchAll.matches("tv home screen") == shelfHits &&
                searchAll.matches("App Groups") == shelfHits,
                "one transposition, Home and installation aliases all resolve Top Shelf")
        require(searchAll.matches("waTch pary").map(\.action) == [.watchParty] &&
                searchAll.matches("súbtitl delay").map(\.action) == [.subtitleTiming] &&
                searchAll.matches("add srver").map(\.action) == [.addServer],
                "voice input, diacritics and single edits find individual controls")
        require(searchAll.matches("subtitle").map(\.action) == [.subtitleStyle, .subtitleTiming] &&
                searchAll.matches("subtitle style").map(\.action) == [.subtitleStyle],
                "a title prefix ranks above an alias, with no duplicate actions")
        require(["", "  ", "!!!", "pss", "top fls", "missing", String(repeating: "a", count: 5_000)]
            .allSatisfy { searchAll.matches($0).isEmpty }, "unrelated, short fuzzy and oversized input never opens an action")
        require(search(nil) == nil && search(unlocked: false) == nil && search(kids: true) == nil,
                "the picker, a pending PIN, a child and a missing profile get no privileged shortcuts")
        guard let top = shelfHits.first, let add = searchAll.matches("Plex").first else { fatalError("Missing destination") }
        require(search(shelf: false)?.matches("Top Shelf") == [] && search(shelf: false)?.admits(top) == false &&
                search(server: false)?.matches("add server") == [] && search(server: false)?.admits(add) == false,
                "Lite or a removed extension and revoked server access hide and invalidate results")
        require(search(vortx: 9)?.admits(add) == false && search(vortx: 9)?.matches("Plex").first != add,
                "with an unchanged profile and Stremio account a new VortX owner must get a new server result")
        require(search(UUID())?.admits(add) == false && search(generation: 4)?.admits(top) == false &&
                searchAll.admits(add) && searchAll.matches(query) == shelfHits,
                "Back preserves the query and a profile or account change rejects a stale destination")

        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath)
        guard let settings = try? String(contentsOf: root.appendingPathComponent("app/SourcesTV/SettingsView.swift"), encoding: .utf8) else {
            FileHandle.standardError.write(Data("FAIL  read tvOS Settings source\n".utf8))
            exit(1)
        }
        require(settings.contains("NavigationLink(value: category)") &&
                settings.contains(".navigationDestination(for: TVSettingsCategory.self)"),
                "category links use the existing native navigation stack")
        require(settings.contains("ForEach(matchingSettingsSections, id: \\.self)") &&
                settings.contains("SettingsSearchSection.matchingSections(for: settingsQuery)"),
                "global search renders results from the complete policy")
        require(settings.contains("ForEach(category.sections, id: \\.self)"),
                "category content reuses the typed section route")
        let shelf = settings.components(separatedBy: "private var topShelfSettings: some View {").dropFirst().first?
            .components(separatedBy: "\n    }").first ?? ""
        let missingShelf = settings.components(separatedBy: "private var missingShelfExtension: some View {").dropFirst().first?
            .components(separatedBy: "\n    }").first ?? ""
        require(shelf.components(separatedBy: "choiceRow(").first?.contains("TopShelfStatusHeader()") == true
                    && settings.contains("Top Shelf · Apple TV Home") && settings.contains("Refresh TV Home screen"),
                "Top Shelf has a status and Refresh above the visibility controls")
        require(shelf.contains("if Self.shipsTopShelf {") && shelf.contains("if Self.isLite {")
                    && shelf.contains("VortX Lite does not include it.")
                    && shelf.contains("} else {\n                missingShelfExtension")
                    && missingShelf.contains("missing the Top Shelf extension")
                    && missingShelf.contains("installer that preserves the extension and shared storage"),
                "Lite and a missing extension have distinct, actionable explanations")
        let categoryRows = settings.components(separatedBy: "private var settingsCategories: some View").last?
            .components(separatedBy: "private func settingsCategoryPage").first ?? ""
        require(categoryRows.contains("Image(systemName: category.systemImage)") &&
                !categoryRows.contains(".foregroundStyle(Theme.Palette.accent)") &&
                categoryRows.contains(".buttonStyle(RowFocusStyle())"),
                "TV category text and icons stay distinct from the profile-coloured focus ring")
        require(settings.contains(".fullScreenCover(item: $editingProfile)") &&
                settings.contains("ProfileEditorView(original: profile).vortxDialogSurface()"),
                "TV Settings presents the PIN-gated editor with the same opaque canvas as the picker")
        require(settings.contains(".fullScreenCover(isPresented: $showDiagExport, onDismiss:") &&
                settings.contains("VXDiagExport.shared.stop()"),
                "diagnostic export retains its presentation and shutdown owner")

        require(settings.contains(".navigationDestination(for: TVSettingsSearch.Destination.self)") &&
                settings.contains("NavigationLink(value: destination)") &&
                settings.contains("settingsSearch?.admits(destination) == true") &&
                settings.contains("MediaServersSettingsView(addFirst: true)") &&
                settings.contains("canAddServer: MediaServerOwner.current != nil") &&
                settings.contains("shipsTopShelf: Self.shipsTopShelf"),
                "search opens real controls through a second live permission check")
        require(settings.range(of: "ForEach(destinations, id: \\.self)")?.lowerBound ?? settings.endIndex <
                settings.range(of: "ForEach(matchingSettingsSections, id: \\.self)")?.lowerBound ?? settings.startIndex,
                "individual links precede passive sections in the existing query owner")
        require(settings.contains("!profiles.needsPicker") &&
                settings.contains("profiles.pickerPresentation().pinChallenge == nil") &&
                settings.contains("account.credentialBoundaryGeneration"),
                "search respects the live profile picker and account boundary")
        require(settings.contains("CredentialScopeRegistry.shared.capture().generation") &&
                settings.contains(".onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)") &&
                settings.contains("Subtitles → Subtitle Settings → Timing"),
                "VortX account replacement retires search and manual delay has directions to its in-player controls")
        if failures > 0 {
            FileHandle.standardError.write(Data("\n\(failures) tvOS Settings category failure(s)\n".utf8))
            exit(1)
        }
        print("\nALL PASS")
    }
}
