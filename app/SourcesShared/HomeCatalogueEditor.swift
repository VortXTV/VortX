import SwiftUI

struct HomeCatalogueEditorLink: View {
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var presented: HomeCatalogueStore.Owner?

    var body: some View {
        if profiles.active?.isKids == false, let owner = store.owner {
            Button { presented = owner } label: {
                Label("Home layout", systemImage: "folder.badge.gearshape")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .accessibilityHint("Organise catalogues and choose Xperience collections for this profile")
            #if os(tvOS)
            .fullScreenCover(item: $presented, onDismiss: { store.editorClosed.send(owner) }) {
                HomeCatalogueEditor(owner: $0)
            }
            #else
            .sheet(item: $presented, onDismiss: { store.editorClosed.send(owner) }) {
                HomeCatalogueEditor(owner: $0)
            }
            #endif
        }
    }
}

/// Keep only opaque source IDs and display labels. The editor starts from exactly the enabled,
/// non-removed catalogues allowed by the profile's existing catalogue preferences.
@MainActor struct HomeCatalogueInventory {
    struct Item {
        let title: String
        let addon: String
        let instance: Int
        let supportsReleases: Bool
    }
    var ids: [String] = []
    var items: [String: Item] = [:]
    var groups: [HomeCatalogueLayout.Group] = []
    var siblings: [String: [String]] = [:]
    var bingeCat: [String] = []
    var installed = false
    var canSearch = false
    var canBrowse = false
    var searchOnly = 0
    var hidden = 0
    var filterable = Set<String>()
    var unavailable = Set<String>()
    var missing = Set<String>()

    init() {}

    init(core: CoreBridge) {
        let legacyHidden = CatalogPrefsStore.hidden()
        let rank = CatalogOrderSnapshot(CatalogPrefsStore.order())
        let allowed = Dictionary(uniqueKeysWithValues: core.allCatalogs.map { ($0.key, $0) })
        installed = core.addonsForManagement.contains { HomeCatalogueLayout.isBingeCat($0.transportUrl) }
        let available = BingeCatCatalogue.choices(installed: core.addons,
            disabled: ProfileStore.activeDisabledAddons(), hidden: legacyHidden, layout: .init(),
            searchAllowed: { core.installedSearchChoice(for: $0)?.allows($1) == true })
        let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
        let layout = HomeCatalogueStore.shared.layout
        for source in available where layout.visible(source.id) && (layout.members[source.id].map { layout.visible($0) } ?? true) {
            if source.searchable { canSearch = true }
            if source.browseable { canBrowse = true }
            if !source.browseable && source.searchable { searchOnly += 1 }
        }
        var order: [(id: String, rank: Int)] = []
        for (index, addon) in core.addons.enumerated() {
            let recognised = HomeCatalogueLayout.isBingeCat(addon.transportUrl)
            for catalog in addon.manifest.catalogs {
                guard catalog.permitsHome else { continue }
                let key = CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                guard let info = allowed[key] else { continue }
                guard !legacyHidden.contains(key) else { hidden += 1; continue }
                let id = HomeCatalogueLayout.catalogue(key)
                guard items[id] == nil else { continue }
                if recognised && byID[id]?.browseable != true { continue }
                items[id] = .init(title: byID[id]?.title ?? info.title, addon: recognised ? "BingeCat" : info.addonName, instance: index + 1,
                                  supportsReleases: catalog.type == "movie" || catalog.type == "series")
                order.append((id, rank.rank(key)))
                if recognised { bingeCat.append(id) }
            }
        }
        ids = order.sorted { $0.rank < $1.rank }.map(\.id)
        groups = layout.groups(ids, editing: true)
        // All rows in a pin section share the same immutable move list.
        for peers in [groups.map(\.id)] + groups.map(\.children) where !peers.isEmpty {
            for section in Dictionary(grouping: peers, by: { layout.pins[$0] == true }).values {
                for id in section { siblings[id] = section }
            }
        }
        let genres = HomeGenreCatalogues(installed: core.addonsForManagement,
            disabled: ProfileStore.activeDisabledAddons(), only: Set(ids))
        filterable = Set(genres.entries.keys)
        if let profile = ProfileStore.shared.active, core.nativeAddonOrderGeneration(for: profile) != nil {
            missing = HomeGenreCatalogues.missing(layout.genres, installed: core.addonsForManagement)
        }
        unavailable = Set(layout.genres.compactMap { id, filter in
            genres.entries[id]?.url(for: filter) == nil ? id : nil
        })
    }
}

private struct HomeCatalogueEditor: View {
    let owner: HomeCatalogueStore.Owner
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var rails = HomeRailPreferences.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @StateObject private var imports = XperienceCollectionsViewModel()
    @ObservedObject private var collections = ForYouStore.shared
    @State private var inventory = HomeCatalogueInventory()
    @State private var editingName = false
    @State private var renaming: String?
    @State private var name = ""
    @State private var choosingFolder: String?
    @State private var removal: String?
    @State private var resetting = false
    @State private var message: String?
    @State private var showAddons = false

    private var layout: HomeCatalogueLayout { store.layout }

    var body: some View {
        NavigationStack {
            Group {
                if profiles.active?.isKids == false, store.owner == owner {
                    editor
                } else {
                    Text("This profile changed. Reopen Home layout to continue.")
                        .onAppear { dismiss() }
                }
            }
            .background(Theme.Palette.canvas.ignoresSafeArea())
            .onReceive(CoreBridge.shared.$addons.receive(on: DispatchQueue.main)) { _ in refreshInventory() }
            .onReceive(CoreBridge.shared.homeProfilePublished) { _ in refreshInventory() }
            .onReceive(CoreBridge.shared.$installedSearchRevision.dropFirst()) { _ in refreshInventory() }
            .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
                .receive(on: DispatchQueue.main)) { _ in refreshInventory() }
            .onValueChange(of: store.revision) { _ in refreshInventory() }
            .onValueChange(of: prefs.order) { _ in refreshInventory() }
            .onValueChange(of: prefs.hidden) { _ in refreshInventory() }
            .onReceive(imports.store.revisionEvents) { _ in imports.retireIfStale() }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 680, minHeight: 540, idealHeight: 760)
        #endif
        #if os(tvOS)
        .fullScreenCover(isPresented: $showAddons) { addons }
        #else
        .sheet(isPresented: $showAddons) { addons }
        #endif
    }

    private var addons: some View {
        VStack {
            HStack {
                Spacer()
                Button("Done") { showAddons = false }.buttonStyle(ChipButtonStyle())
            }
            .padding(Theme.Space.md)
            AddonsView()
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 620)
        #endif
    }

    private var editor: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                HStack {
                    Text("Home layout").screenTitleStyle()
                    Spacer()
                    Button("Done") { dismiss() }.buttonStyle(ChipButtonStyle(selected: true))
                }
                Text("Changes appear immediately on Home for this profile on this device.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                if let message {
                    Text(message).font(Theme.Typography.label).foregroundStyle(Theme.Palette.warn)
                }
                watchOptions
                DiscoverHomeEditor(owner: owner)
                xperience
                bingeCat
                catalogueSection
                Button("Reset layout", role: .destructive) { resetting = true }
                    .buttonStyle(ChipButtonStyle()).disabled(layout == layout.resetKeepingReleaseSources)
            }
            .frame(maxWidth: 1100, alignment: .leading)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.lg)
        }
        .onAppear {
            refreshInventory()
            if store.owner == owner { imports.reload() }
        }
        .onDisappear { imports.stop() }
        .confirmationDialog("Reset layout?", isPresented: $resetting, titleVisibility: .visible) {
            Button("Reset layout", role: .destructive) {
                update { $0 = $0.resetKeepingReleaseSources }
                choosingFolder = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Remove local folders, genre filters, pins, order, visibility and row appearance choices. Repeated titles will be hidden. Release sources, installed add-ons, imported collections and account preferences stay unchanged.")
        }
        .confirmationDialog("Remove folder?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { id in
            Button("Remove folder", role: .destructive) { update { $0.removeFolder(id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The catalogues return to the main list. Hidden catalogues stay hidden.")
        }
        .alert(renaming == nil ? "New folder" : "Rename folder", isPresented: $editingName) {
            TextField("Folder name", text: $name)
            Button("Save") { saveName() }
            Button("Cancel", role: .cancel) { name = "" }
        } message: { Text("Choose a unique name up to 80 characters.") }
    }

    private var watchOptions: some View {
        let options = layout.watching
        return VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("Watched on Home").sectionTitleStyle()
            Text("Show keeps the usual badges. Dim fades finished titles further. Hide removes them from suggestions and catalogues. In-progress titles stay visible.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                ForEach(HomeWatchOptions.Visibility.allCases, id: \.self) { choice in
                    let selected = options.visibility == choice
                    Button {
                        if !selected { update { $0.watching.visibility = choice } }
                    } label: {
                        switch choice {
                        case .show: Label("Show", systemImage: "eye")
                        case .dim: Label("Dim", systemImage: "circle.lefthalf.filled")
                        case .hide: Label("Hide", systemImage: "eye.slash")
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: selected))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            watchToggle("Split Continue Watching", enabled: options.split) {
                update { $0.watching.split.toggle() }
            }
            Text("Show movies first, then series. Other playable items keep their own row.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            watchToggle("Recently Watched", enabled: options.recent) {
                update { $0.watching.recent.toggle() }
            }
            Text("Show the last 20 movies and series with finished plays from this profile’s local history.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            MovieWatchCountSettings(target: owner.target, hidden: options.visibility == .hide)
        }
        .padding(Theme.Space.md).vortxSettingsCard()
    }

    private func watchToggle(_ label: LocalizedStringKey, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: enabled ? "checkmark.circle.fill" : "circle")
        }
        .buttonStyle(ChipButtonStyle(selected: enabled))
        .accessibilityValue(enabled ? Text("On") : Text("Off"))
    }

    private var xperience: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("Xperience").sectionTitleStyle()
            Text("Choose which saved collections appear under Smart Collections on Home. Xperience imports keep their folders and layouts.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            NavigationLink {
                XperienceCollectionsBrowserView()
                    #if os(macOS)
                    .macBackAffordance()
                    #endif
            } label: {
                Label("Import or update", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(ChipButtonStyle())
            NavigationLink {
                HomeCatalogueExportView(owner: owner)
                    #if os(macOS)
                    .macBackAffordance()
                    #endif
            } label: {
                Label("Export folders", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(ChipButtonStyle())
            if rails.isHidden(.smartCollections) {
                Text("Smart Collections is hidden in Customize Home.").foregroundStyle(Theme.Palette.warn)
            }
            if collections.ready, collections.profileID == profiles.activeID {
                let saved = imports.isLive ? imports.namespaces.flatMap(CurationImportProjection.collections) : []
                collectionRows(collections.richCollections + saved)
            }
            if !imports.isLive, let error = imports.message {
                Text(error).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Button("Reload collections") { if owner == store.owner { imports.reload() } }
                    .buttonStyle(ChipButtonStyle())
            }
        }
    }

    private func collectionRows(_ definitions: [CurationCollection]) -> some View {
        let choices = layout.collectionChoices(definitions, editing: true)
        let defaults = Set(choices.filter(\.collection.pinned).map(\.id))
        let ids = choices.map(\.id)
        return ForEach(choices) { choice in
            let collection = choice.collection
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text(collection.name).font(Theme.Typography.cardTitle)
                Text("\(collection.folders.count) folders").font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                controls(id: choice.id, siblings: ids, title: collection.name,
                         defaults: defaults, visibleByDefault: collection.home)
            }
            .padding(Theme.Space.md).vortxSettingsCard()
        }
    }

    private var bingeCat: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("BingeCat").sectionTitleStyle()
            if inventory.canBrowse || inventory.canSearch {
                FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                    if inventory.canBrowse {
                        NavigationLink {
                            HomeBingeCatView(owner: owner, search: false)
                                #if os(macOS)
                                .macBackAffordance()
                                #endif
                        } label: { Label("Browse BingeCat", systemImage: "rectangle.grid.2x2") }
                    }
                    if inventory.canSearch {
                        NavigationLink {
                            HomeBingeCatView(owner: owner, search: true)
                                #if os(macOS)
                                .macBackAffordance()
                                #endif
                        } label: { Label("Search BingeCat", systemImage: "magnifyingglass") }
                    }
                }
                .buttonStyle(ChipButtonStyle())
            }
            if !inventory.bingeCat.isEmpty {
                Text("\(inventory.bingeCat.count) browse catalogues · \(inventory.searchOnly) search only")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                if let first = inventory.bingeCat.first, let folder = layout.members[first],
                   inventory.bingeCat.allSatisfy({ layout.members[$0] == folder }),
                   let title = layout.folders.first(where: { $0.id == folder })?.title {
                    Label("Grouped in \(title)", systemImage: "folder.fill")
                        .font(Theme.Typography.label)
                }
                Button {
                    var next = layout
                    guard next.groupBingeCat(inventory.bingeCat) != nil else {
                        message = String(localized: "Remove a folder before creating another.")
                        return
                    }
                    save(next)
                } label: {
                    Label("Group catalogues", systemImage: "folder.badge.plus")
                }
                .buttonStyle(ChipButtonStyle())
            } else {
                if inventory.installed {
                    if inventory.canSearch {
                        Text("This installation offers search only. Choose Search BingeCat to look up a title.")
                    } else {
                        Text("No BingeCat catalogues are available. Check the installation and your visibility settings.")
                    }
                } else {
                    #if os(tvOS)
                    Text("Open bingecat.com/stremio/configure on your phone, then use Add-ons to install your configured manifest.")
                    #else
                    Link("Configure BingeCat", destination: URL(string: "https://bingecat.com/stremio/configure")!)
                    Text("Copy your configured manifest into Add-ons, then return here to group your catalogues.")
                    #endif
                }
                Button { showAddons = true } label: { Label("Open Add-ons", systemImage: "plus.app") }
                    .buttonStyle(ChipButtonStyle())
            }
        }
        .font(Theme.Typography.body)
        .padding(Theme.Space.md).vortxSettingsCard()
    }

    @ViewBuilder private var catalogueSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Latest releases").sectionTitleStyle()
            watchToggle("Use all visible catalogues", enabled: layout.useAllReleaseSources) {
                update { $0.useAllReleaseSources.toggle() }
            }
            Text("Home shows releases from today and yesterday in visible, loaded movie and series catalogues. Turn this off to choose individual catalogues below.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if !layout.useAllReleaseSources && !layout.releaseSources.isEmpty {
                Button("Clear release sources") { update { $0.releaseSources = [] } }
                    .buttonStyle(ChipButtonStyle())
            }
        }
        .padding(Theme.Space.md).vortxSettingsCard()
        Text("Catalogue folders").sectionTitleStyle()
        watchToggle("Hide repeated titles", enabled: layout.hideRepeats) {
            update { $0.hideRepeats.toggle() }
        }
        Text("Keep each movie or series in the first visible catalogue that has loaded it. Closed folders and Continue Watching don’t count.")
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        if rails.isHidden(.addonCatalogs) {
            Text("Add-on Catalogs is hidden in Customize Home.").foregroundStyle(Theme.Palette.warn)
        }
        if inventory.hidden > 0 {
            Text("Catalogues hidden in Customize catalogs stay hidden here.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
        if inventory.ids.isEmpty {
            Text("No browse catalogues are available. Check Add-ons or Customize catalogs.")
                .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
        }
        let missing = inventory.missing
        if !missing.isEmpty {
            Text("Some genre filters belong to catalogues that are no longer installed.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Button("Clear filters for missing catalogues") {
                let fresh = HomeCatalogueInventory(core: .shared)
                guard missing == fresh.missing else {
                    refreshInventory()
                    return
                }
                update { layout in for id in missing { layout.setGenre(nil, for: id) } }
            }
            .buttonStyle(ChipButtonStyle())
        }
        Button {
            renaming = nil
            name = ""
            editingName = true
        } label: { Label("New folder", systemImage: "folder.badge.plus") }
        .buttonStyle(ChipButtonStyle())
        ForEach(inventory.groups) { group in
            if let folder = layout.folders.first(where: { $0.id == group.id }) {
                folderCard(folder, siblings: inventory.siblings[group.id] ?? [], children: group.children)
                ForEach(group.children, id: \.self) { id in
                    catalogue(id, siblings: inventory.siblings[id] ?? [])
                        .padding(.leading, Theme.Space.lg)
                }
            } else {
                catalogue(group.id, siblings: inventory.siblings[group.id] ?? [])
            }
        }
    }

    private func folderCard(_ folder: HomeCatalogueLayout.Folder, siblings: [String], children: [String]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Label(folder.title, systemImage: "folder.fill").font(Theme.Typography.cardTitle)
            if children.isEmpty {
                Text("Choose Move to folder on a catalogue. Empty folders stay off Home.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            controls(id: folder.id, siblings: siblings, title: folder.title)
            FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                Button("Rename folder") {
                    name = folder.title
                    renaming = folder.id
                    editingName = true
                }
                Button("Remove folder", role: .destructive) { removal = folder.id }
            }
            .buttonStyle(ChipButtonStyle())
        }
        .padding(Theme.Space.md).vortxSettingsCard()
    }

    @ViewBuilder private func catalogue(_ id: String, siblings: [String]) -> some View {
        if let item = inventory.items[id] {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text(verbatim: item.title.addonDisplayText).font(Theme.Typography.cardTitle)
                Text("\(item.addon.addonDisplayText) · Installed instance \(item.instance)")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                controls(id: id, siblings: siblings, title: item.title.addonDisplayText)
                if item.supportsReleases {
                    HomeRowAppearance(title: item.title, style: layout[style: id]) { style in
                        update { $0[style: id] = style }
                    }
                }
                if inventory.filterable.contains(id) || layout.genres[id] != nil {
                    let selected = layout.genres[id]?.value
                    let unavailable = inventory.unavailable.contains(id)
                    NavigationLink {
                        HomeGenrePicker(row: id, title: item.title, owner: owner, revision: store.revision)
                            #if os(macOS)
                            .macBackAffordance()
                            #endif
                    } label: {
                        if unavailable {
                            Label("Genre unavailable", systemImage: "exclamationmark.triangle")
                        } else if let selected {
                            Label("Genre · \(selected.addonDisplayText)", systemImage: "line.3.horizontal.decrease.circle.fill")
                        } else {
                            Label("Choose genre", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: selected != nil))
                    .accessibilityHint("Filter \(item.title.addonDisplayText) on Home")
                }
                if item.supportsReleases && !layout.useAllReleaseSources {
                    let selected = layout.releaseSources.contains(id)
                    Button {
                        guard owner == store.owner, !layout.useAllReleaseSources, layout.releaseSources.contains(id) == selected,
                              selected || HomeCatalogueInventory(core: .shared).items[id]?.supportsReleases == true else { return }
                        update { next in
                            if selected { next.releaseSources.remove(id) }
                            else { next.releaseSources.insert(id) }
                        }
                    } label: {
                        Label("Latest releases", systemImage: selected ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(ChipButtonStyle(selected: selected))
                    .accessibilityLabel("Latest releases from \(item.title.addonDisplayText)")
                    .accessibilityValue(selected ? Text("On") : Text("Off"))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                if !layout.folders.isEmpty {
                    Button { choosingFolder = choosingFolder == id ? nil : id } label: {
                        Label("Move to folder", systemImage: "folder")
                    }
                    .buttonStyle(ChipButtonStyle(selected: choosingFolder == id))
                    if choosingFolder == id {
                        FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                            if layout.members[id] != nil {
                                Button("Move out of folder") { move(id, into: nil) }
                            }
                            ForEach(layout.folders) { folder in
                                Button(folder.title) { move(id, into: folder.id) }
                                    .disabled(layout.members[id] == folder.id)
                            }
                            Button("Cancel") { choosingFolder = nil }
                        }
                        .buttonStyle(ChipButtonStyle())
                    }
                }
            }
            .padding(Theme.Space.md).vortxSettingsCard()
        }
    }

    private func controls(id: String, siblings: [String], title: String,
                          defaults: Set<String> = [], visibleByDefault: Bool = true) -> some View {
        let shown = layout.visible(id, byDefault: visibleByDefault)
        let pinned = layout.pins[id] ?? defaults.contains(id)
        let sameSection = id.hasPrefix("c.")
            ? siblings.filter { (layout.pins[$0] ?? defaults.contains($0)) == pinned } : siblings
        return FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
            Button { update { $0.visibility[id] = !shown } } label: {
                Label(shown ? "Shown" : "Hidden", systemImage: shown ? "eye" : "eye.slash")
            }
            .buttonStyle(ChipButtonStyle(selected: shown))
            .accessibilityLabel(shown ? Text("Hide \(title)") : Text("Show \(title)"))
            Button { update { $0.pins[id] = !pinned } } label: {
                Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.fill" : "pin")
            }
            .buttonStyle(ChipButtonStyle(selected: pinned))
            .accessibilityLabel(pinned ? Text("Unpin \(title)") : Text("Pin \(title)"))
            Button { update { $0.move(id, by: -1, among: sameSection) } } label: {
                Label("Move up", systemImage: "chevron.up").labelStyle(.iconOnly)
            }
            .buttonStyle(ChipButtonStyle()).disabled(sameSection.first == id)
            .accessibilityLabel("Move \(title) up")
            Button { update { $0.move(id, by: 1, among: sameSection) } } label: {
                Label("Move down", systemImage: "chevron.down").labelStyle(.iconOnly)
            }
            .buttonStyle(ChipButtonStyle()).disabled(sameSection.last == id)
            .accessibilityLabel("Move \(title) down")
        }
    }

    private func refreshInventory() {
        guard owner == store.owner else { dismiss(); return }
        inventory = HomeCatalogueInventory(core: .shared)
    }

    private func saveName() {
        var next = layout
        let valid = renaming.map { next.rename($0, to: name) } ?? (next.createFolder(name) != nil)
        name = ""
        guard valid else {
            message = String(localized: "Use a unique folder name up to 80 characters, without links.")
            return
        }
        save(next)
    }

    private func move(_ id: String, into folder: String?) {
        update { $0.place(id, in: folder) }
        choosingFolder = nil
    }

    private func update(_ change: (inout HomeCatalogueLayout) -> Void) {
        guard owner == store.owner else { dismiss(); return }
        var next = layout
        change(&next)
        save(next)
    }

    private func save(_ next: HomeCatalogueLayout) {
        message = store.save(next, for: owner) ? nil : String(localized: "Could not save this layout. Reopen Home layout and try again.")
    }
}

private struct HomeRowAppearance: View {
    typealias RowStyle = HomeCatalogueLayout.RowStyle
    let title: String
    let style: RowStyle
    let apply: (RowStyle) -> Void
    @State private var expanded = false
    @FocusState private var header: Bool
    @ObservedObject private var appearance = CatalogPreferences.shared
    #if os(tvOS)
    @ObservedObject private var apiKeys = ApiKeys.shared
    #endif

    private var landscape: Bool {
        #if os(tvOS)
        style.shape.landscape(default: appearance.landscapeCards && apiKeys.hasTMDB)
        #else
        style.shape.landscape(default: appearance.landscapeCards)
        #endif
    }

    private func label(_ ranking: RowStyle.Ranking) -> String {
        switch ranking {
        case .provider: String(localized: "Provider order")
        case .latest: String(localized: "Latest first")
        case .earliest: String(localized: "Earliest first")
        }
    }

    private func label(_ shape: RowStyle.Shape) -> String {
        switch shape {
        case .profile: String(localized: "Profile default")
        case .portrait: String(localized: "Portrait")
        case .landscape: String(localized: "Landscape")
        }
    }

    private var summary: String { "\(label(style.ranking)) · \(label(style.shape))" }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Button { expanded.toggle() } label: {
                Label("Row appearance", systemImage: expanded ? "chevron.up" : "chevron.down")
            }
            .buttonStyle(ChipButtonStyle(selected: expanded))
            .focused($header)
            .accessibilityLabel("Row appearance for \(title.addonDisplayText)")
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            Text(summary).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if expanded {
                preview
                Text("Release order").font(Theme.Typography.cardTitle)
                FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                    ForEach(RowStyle.Ranking.allCases, id: \.self) { ranking in
                        choice(label(ranking), selected: ranking == style.ranking) {
                            apply(.init(ranking: ranking, shape: style.shape))
                        }
                    }
                }
                #if os(tvOS)
                .focusSection()
                #endif
                Text("Undated titles stay at the end when sorting by release.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Text("Card shape").font(Theme.Typography.cardTitle)
                FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                    ForEach(RowStyle.Shape.allCases, id: \.self) { shape in
                        choice(label(shape), selected: shape == style.shape) {
                            apply(.init(ranking: style.ranking, shape: shape))
                        }
                    }
                }
                #if os(tvOS)
                .focusSection()
                #endif
                Button("Reset this row") { apply(.init()); header = true }
                    .buttonStyle(ChipButtonStyle()).disabled(style == .init())
            }
        }
        #if os(tvOS)
        .onExitCommand(perform: collapseAction)
        #endif
    }

    #if os(tvOS)
    private var collapseAction: (() -> Void)? {
        guard expanded else { return nil }
        return {
            expanded = false
            header = true
        }
    }
    #endif

    private func choice(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button { if !selected { action() } } label: {
            Label(text, systemImage: selected ? "checkmark.circle.fill" : "circle")
        }
        .buttonStyle(ChipButtonStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var preview: some View {
        let years: [String] = switch style.ranking {
        case .provider: ["2016", "2024", "1998"]
        case .latest: ["2024", "2016", "1998"]
        case .earliest: ["1998", "2016", "2024"]
        }
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Row preview").font(Theme.Typography.label)
            HStack(spacing: Theme.Space.xs) {
                ForEach(years, id: \.self) { year in
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                        .fill(LinearGradient(colors: [Theme.Palette.accentSoft, Theme.Palette.surface2],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .aspectRatio(landscape ? 16 / 9 : 2 / 3, contentMode: .fit)
                        .overlay {
                            Text(year).font(Theme.Typography.label.monospacedDigit())
                                .foregroundStyle(Theme.Palette.textPrimary).minimumScaleFactor(0.75)
                        }
                }
            }
            .frame(maxWidth: landscape ? 380 : 230)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Row preview")
        .accessibilityValue(Text("\(label(style.ranking)) · \(label(landscape ? RowStyle.Shape.landscape : .portrait))"))
    }
}

private struct HomeGenrePicker: View {
    let row: String
    let title: String
    let owner: HomeCatalogueStore.Owner
    let revision: UUID
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var source: HomeGenreCatalogues.Entry?
    @State private var text = ""
    @State private var generation: UUID?
    @State private var error: String?

    var body: some View {
        ScrollView {
            if store.owner == owner, revision == store.revision {
                let selected = store.layout.genres[row]
                LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text(verbatim: title.addonDisplayText).screenTitleStyle()
                    Text("Choose a genre for this catalogue on Home.").font(Theme.Typography.body)
                    if let selected, source?.url(for: selected) == nil {
                        Text("This genre filter is unavailable. Check the add-on or clear the filter.")
                            .foregroundStyle(Theme.Palette.warn)
                    }
                    if let error { Text(error).foregroundStyle(Theme.Palette.warn) }
                    Button("Clear genre") { apply(nil) }
                        .buttonStyle(ChipButtonStyle()).disabled(selected == nil)
                    if let source {
                        if let options = source.options {
                            ForEach(options.indices, id: \.self) { index in
                                let value = options[index]
                                let chosen = selected?.value.utf8.elementsEqual(value.utf8) == true
                                Button { apply(value) } label: {
                                    Label(value.addonDisplayText, systemImage: chosen ? "checkmark.circle.fill" : "circle")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(RowFocusStyle())
                                .accessibilityLabel(Text(verbatim: value.addonDisplayText))
                                .accessibilityAddTraits(chosen ? .isSelected : [])
                            }
                        } else {
                            TextField("Genre", text: $text).autocorrectionDisabled(true)
                                .privacySensitive().onSubmit { apply(text) }
                            Button("Apply genre") { apply(text) }
                                .buttonStyle(ChipButtonStyle(selected: true)).disabled(text.isEmpty)
                        }
                    } else if selected == nil {
                        Text("Genre unavailable")
                    }
                    Button("Cancel") { dismiss() }.buttonStyle(ChipButtonStyle())
                }
                .padding(Theme.Space.screenInset)
                .frame(maxWidth: 900, alignment: .leading)
            }
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear {
            guard store.owner == owner, store.revision == revision, let profile = profiles.active else { dismiss(); return }
            generation = CoreBridge.shared.nativeAddonOrderGeneration(for: profile)
            source = currentSource()
            if let filter = store.layout.genres[row], source?.url(for: filter) != nil { text = filter.value }
        }
        .onReceive(CoreBridge.shared.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if currentSource() == nil { source = nil; text = "" }
        }
    }

    private func currentSource() -> HomeGenreCatalogues.Entry? {
        guard store.owner == owner, store.revision == revision, let profile = profiles.active,
              let generation, CoreBridge.shared.nativeAddonOrderGeneration(for: profile) == generation,
              !CatalogPrefsStore.hidden().contains(where: { HomeCatalogueLayout.catalogue($0) == row }) else { return nil }
        return HomeGenreCatalogues(installed: CoreBridge.shared.addonsForManagement,
            disabled: ProfileStore.activeDisabledAddons(), only: [row]).entries[row]
    }

    private func apply(_ value: String?) {
        guard store.owner == owner, store.revision == revision else { dismiss(); return }
        var layout = store.layout
        if let value {
            guard let selection = currentSource()?.selection(value) else {
                error = String(localized: "Choose a supported genre without links or private details.")
                return
            }
            layout.setGenre(selection, for: row)
        } else {
            layout.setGenre(nil, for: row)
        }
        if store.save(layout, for: owner, retainingWindow: true) { dismiss() }
        else { error = String(localized: "Could not save this layout. Reopen Home layout and try again.") }
    }
}
