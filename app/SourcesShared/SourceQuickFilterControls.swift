import SwiftUI

/// List-only controls; Quality playback choices and Audio ranking remain where they already live.
struct SourceQuickFilterControls: View {
    let selection: SourceQuickFilterPolicy.Selection
    let change: @MainActor (SourceQuickFilterPolicy.Selection) -> Void
    @State private var showRange = false
    @State private var showCodec = false

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            Button {
                var next = selection; next.confirmedCacheOnly.toggle(); change(next)
            } label: {
                Label(selection.confirmedCacheOnly ? "Cache: Confirmed" : "Cache: All", systemImage: "bolt")
            }
            .buttonStyle(ChipButtonStyle(selected: selection.confirmedCacheOnly))
            .accessibilityHint("Shows only sources confirmed cached by your account. No new cache check is requested.")
            Button {
                var next = selection
                next.device = selection.device == nil ? .local : nil
                change(next)
            } label: {
                if selection.device == nil {
                    Label("Compatible links", systemImage: "cpu")
                } else {
                    Label("Show all codecs and routes", systemImage: "checkmark")
                }
            }
            .buttonStyle(ChipButtonStyle(selected: selection.device != nil))
            .accessibilityHint("Direct links with one reported codec that has hardware support. Playback and tracks are unverified.")
            Button { showRange = true } label: {
                Text("Reported range: \(selection.range?.rawValue ?? "All")")
            }
            .buttonStyle(ChipButtonStyle(selected: selection.range != nil))
            .confirmationDialog("Provider-reported video range", isPresented: $showRange, titleVisibility: .visible) {
                Button("All ranges") { var next = selection; next.range = nil; change(next) }
                ForEach(SourceQuickFilterPolicy.Range.allCases, id: \.self) { value in
                    Button(value.rawValue) { var next = selection; next.range = value; change(next) }
                }
            }
            Button { showCodec = true } label: {
                Text("Reported codec: \(selection.codec?.rawValue ?? "All")")
            }
            .buttonStyle(ChipButtonStyle(selected: selection.codec != nil))
            .confirmationDialog("Provider-reported video codec", isPresented: $showCodec, titleVisibility: .visible) {
                Button("All codecs") { var next = selection; next.codec = nil; change(next) }
                ForEach(SourceQuickFilterPolicy.Codec.allCases, id: \.self) { value in
                    Button(value.rawValue) { var next = selection; next.codec = value; change(next) }
                }
            }
            if selection.isActive {
                Button("Reset quick filters") { change(.init()) }
                    .buttonStyle(ChipButtonStyle())
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Source list filters")
    }
}

/// Compute candidate sets only on request. Selecting a file narrows the existing list,
/// leaving each installation's play, download, pin and quality controls in their usual place.
struct SourceFileComparisonControls: View {
    let groups: [SourceQuickFilterPolicy.Group]
    let selection: SourceQuickFilterPolicy.Selection
    let compare: @MainActor (SourceQuickFilterPolicy.Selection) -> Void
    @State private var open = false

    var body: some View {
        if selection.comparison != nil {
            Button("Show all files") { var next = selection; next.comparison = nil; compare(next) }
                .buttonStyle(ChipButtonStyle(selected: true))
        } else if groups.count > 1 {
            Button("Compare routes") { open = true }
                .buttonStyle(ChipButtonStyle())
                .sheet(isPresented: $open) {
                    FileChoices(groups: groups) { file in
                        open = false
                        guard let file else { return }
                        var next = selection
                        next.comparison = file
                        compare(next)
                    }
                }
                .onValueChange(of: groups) { _, _ in open = false }
        }
    }

    private struct FileChoices: View {
        let groups: [SourceQuickFilterPolicy.Group]
        let finish: @MainActor (SourceQuickFilterPolicy.Comparison?) -> Void
        @State private var pages: SourceQuickFilterPolicy.ComparisonPages?
        @State private var position = 0

        var body: some View {
            VStack(spacing: Theme.Space.sm) {
                Text("Same file from different add-ons").font(.headline)
                if let pages {
                    let files = pages.page(position)
                    if files.isEmpty {
                        Text("No matching files across these add-ons")
                    } else {
                        ScrollView {
                            VStack(spacing: Theme.Space.sm) {
                                ForEach(files.indices, id: \.self) { index in
                                    let file = files[index]
                                    let quality = pages.samples[file.first].map(StreamRanking.qualityLabel) ?? "Other"
                                    Button("File \(index + 1) · \(quality) · \(file.ids.count) sources") { finish(file) }
                                        .buttonStyle(ChipButtonStyle())
                                }
                            }
                            .padding()
                        }
                        .id(position)
                        if pages.lastPage > 0 {
                            HStack {
                                Button("Previous") { position -= 1 }.disabled(position == 0)
                                Text("\(position + 1) of \(pages.lastPage + 1)")
                                Button("Next") { position += 1 }.disabled(position >= pages.lastPage)
                            }
                            .buttonStyle(ChipButtonStyle())
                        }
                    }
                } else {
                    ProgressView("Comparing files")
                }
                Button("Close") { finish(nil) }.buttonStyle(ChipButtonStyle())
            }
            .padding()
            .task {
                let current = groups
                let result = await Task.detached(priority: .userInitiated) {
                    SourceQuickFilterPolicy.ComparisonPages(groups: current)
                }.value
                if !Task.isCancelled { pages = result }
            }
        }
    }
}

/// These bounds only apply to fresh reports for torrents the connected account is waiting for.
struct SourceWaitingFilterControls: View {
    let groups: [SourceQuickFilterPolicy.Group]
    let selection: SourceQuickFilterPolicy.Selection
    let apply: @MainActor (SourceQuickFilterPolicy.Selection) -> Void
    private typealias Bounds = SourceQuickFilterPolicy.Swarm

    var body: some View {
        let now = Date()
        let limits = selection.swarm
        let available = groups.contains { ($0.latestWaitingExpiry ?? .distantPast) > now }
        if available || limits.active {
            Menu {
                if limits.active {
                    Button("Clear waiting limits") { var next = selection; next.swarm = .init(); apply(next) }
                }
                if available {
                    let seeds = [0, 1, 5, 10, 25, 50, 100, 500]
                    let days = [1, 7, 30, 90, 180, 365, 730, 1825]
                    bound("Minimum seeders", \.minSeeds, options: seeds.filter { $0 <= (limits.maxSeeds ?? .max) })
                    bound("Maximum seeders", \.maxSeeds, options: seeds.filter { $0 >= (limits.minSeeds ?? 0) })
                    bound("Minimum age in days", \.minDays, options: days.filter { $0 <= (limits.maxDays ?? .max) })
                    bound("Maximum age in days", \.maxDays, options: days.filter { $0 >= (limits.minDays ?? 0) })
                }
                Text("Only checked TorBox misses in the last two minutes. Unknowns stay visible.")
            } label: {
                Label("Waiting torrents", systemImage: "hourglass")
            }
            .buttonStyle(ChipButtonStyle(selected: limits.active))
        }
    }

    private func bound(_ title: String, _ key: WritableKeyPath<Bounds, Int?>, options: [Int]) -> some View {
        let selected = selection.swarm[keyPath: key]
        return Menu(title + (selected.map { " · \($0)" } ?? "")) {
            Button("No limit") { var next = selection; next.swarm[keyPath: key] = nil; apply(next) }
            ForEach(options, id: \.self) { value in
                Button(value == selected ? "✓ \(value)" : "\(value)") {
                    var next = selection
                    next.swarm[keyPath: key] = value
                    apply(next)
                }
            }
        }
    }
}

struct SourceQuickFilterHelp: View {
    @AppStorage("vortx.streams.showSourceExplanations") private var showSourceExplanations = false
    let pinContext: SourcePinContext?
    let groups: [SourceQuickFilterPolicy.Group]
    let hasSourceMenu: @MainActor (CoreStream) -> Bool
    @ObservedObject private var pinStore = SourcePinStore.shared

    init(pinContext: SourcePinContext?, groups: [SourceQuickFilterPolicy.Group],
         hasSourceMenu: @escaping @MainActor (CoreStream) -> Bool) {
        self.pinContext = pinContext
        self.groups = groups
        self.hasSourceMenu = hasSourceMenu
    }

    private var repinAction: String? {
        guard let pinContext else { return nil }
        return pinStore.repinAction(pinContext) { base in
            groups.contains { item in
                item.group.id == base && item.rows.contains { $0.stream.archive == nil && hasSourceMenu($0.stream) }
            }
        }
    }

    var body: some View {
        if let action = repinAction {
            #if os(tvOS)
            Text("Several add-ons match your saved pin. Hold Select on the source you want, then choose “\(action)”.")
                .font(Theme.Typography.label).vortxSourceCaption()
                .fixedSize(horizontal: false, vertical: true)
            #elseif os(macOS)
            Text("Several add-ons match your saved pin. Control-click the source you want, then choose “\(action)”.")
                .font(Theme.Typography.label)
            #else
            Text("Several add-ons match your saved pin. Touch and hold the source you want, then choose “\(action)”.")
                .font(Theme.Typography.label)
            #endif
        }
        if showSourceExplanations {
            Text("This filter checks reported video codecs against this device’s hardware decoders. Playback, display and tracks may vary.")
                .font(Theme.Typography.label)
                #if os(tvOS)
                .vortxSourceCaption()
                #else
                .foregroundStyle(Theme.Palette.textSecondary)
                #endif
            Text("List only; Play and Quality are unchanged. Cache reflects the last successful account check, not guaranteed availability. Range and codec are provider-reported, not verified. Unknown is not SDR or uncached.")
                .font(Theme.Typography.label)
                #if os(tvOS)
                .vortxSourceCaption()
                #else
                .foregroundStyle(Theme.Palette.textTertiary)
                #endif
        }
    }
}
