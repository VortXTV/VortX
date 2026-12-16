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
                .confirmationDialog("Same file from different add-ons", isPresented: $open, titleVisibility: .visible) {
                    if open {
                        let choices = SourceQuickFilterPolicy.comparisons(in: groups)
                        if choices.isEmpty {
                            Button("No matching files", role: .cancel) {}
                        } else {
                            let rows = Dictionary(groups.flatMap(\.rows).map { ($0.id, $0.stream) },
                                                  uniquingKeysWith: { first, _ in first })
                            ForEach(Array(choices.enumerated()), id: \.element.first) { offset, file in
                                let quality = rows[file.first].map(StreamRanking.qualityLabel) ?? "Other"
                                Button("File \(offset + 1) · \(quality) · \(file.ids.count) sources") {
                                    var next = selection
                                    next.comparison = file
                                    compare(next)
                                }
                            }
                        }
                    }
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
    var body: some View {
        Text("List only; Play and Quality are unchanged. Cache reflects the last successful account check, not guaranteed availability. Range and codec are provider-reported, not verified. Unknown is not SDR or uncached.")
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
    }
}
