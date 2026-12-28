import SwiftUI

/// Choose one connected destination per gesture. Unsupported operations are explanations, never fallbacks.
struct TrackerActionsSheet: View {
    let title: String
    let item: TrackerRatingTarget
    let destinations: [TrackerDestination]
    let current: @MainActor () -> Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text(item.isEpisode ? String(localized: "Rate episode") : String(localized: "Ratings and tracking"))
                    .font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            .padding(.horizontal, Theme.Space.screenInset)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text(verbatim: title).font(Theme.Typography.cardTitle).lineLimit(2)
                    if let season = item.season, let episode = item.episode {
                        Text("Season \(season) · Episode \(episode)")
                    }
                    Text("Choose one service for each change. Your other accounts stay unchanged.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                    ForEach(destinations.indices, id: \.self) { index in
                        TrackerActionRow(item: item, destination: destinations[index], current: current)
                    }
                    if item.isEpisode {
                        Text("SIMKL supports whole titles only. To remove an episode rating, use Trakt.")
                            .foregroundStyle(Theme.Palette.textSecondary)
                    } else if item.isSeries && destinations.contains(where: { $0.service == .trakt }) {
                        Text("Trakt does not offer a Dropped status here.")
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                .font(Theme.Typography.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Space.screenInset)
                .padding(.bottom, Theme.Space.lg)
            }
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .padding(.top, Theme.Space.md)
        .privacySensitive()
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 660, minHeight: 400, idealHeight: 600)
        #elseif os(tvOS)
        .onExitCommand { dismiss() }
        #endif
    }
}

private struct TrackerActionRow: View {
    let item: TrackerRatingTarget
    let destination: TrackerDestination
    let current: @MainActor () -> Bool
    @Environment(\.scenePhase) private var phase
    private struct Review { let entry: SIMKLRatingsCore.RatingEntry? }
    @State private var picking: Review?
    @State private var confirming: Review?
    @State private var request: Task<Void, Never>?
    @State private var feedback: String?
    @State private var revision = 0
    @AccessibilityFocusState private var announce: Bool

    var body: some View {
        let _ = revision
        let entry = destination.entry(item)
        let name = destination.name
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(destination.drop ? String(localized: "SIMKL · Series status") : String(localized: "\(name) · Rating"))
                .font(Theme.Typography.cardTitle)
                .accessibilityAddTraits(.isHeader)
            if request != nil {
                ProgressView("Checking \(name)…")
            } else if let entry, !entry.pushed {
                pending(entry)
            } else if destination.drop {
                if entry?.pushed == true {
                    Label("Last confirmed on SIMKL · Dropped", systemImage: "checkmark.circle")
                }
                Text("Move the series to Dropped and keep every watched episode.")
                Button("Drop series on SIMKL") { confirming = Review(entry: entry) }.buttonStyle(ChipButtonStyle())
            } else {
                if destination.service == .simkl {
                    Text("Rating an unlisted title can also add it to your SIMKL lists and change its viewing status.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                if let score = entry?.rating { Text("Your rating · \(score) / 10") }
                Button(String(localized: "Rate on \(name)")) { picking = Review(entry: entry) }
                    .buttonStyle(ChipButtonStyle(selected: entry?.rating != nil))
                    .confirmationDialog(String(localized: "Rate on \(name)"), isPresented: Binding(
                        get: { picking != nil }, set: { if !$0 { picking = nil } }
                    ), titleVisibility: .visible, presenting: picking) { review in
                        ForEach((1...10).reversed(), id: \.self) { value in
                            Button(value == review.entry?.rating ? String(localized: "\(value) · your rating") : String(value)) {
                                submit(.rate(value), replacing: review.entry)
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    }
                if entry?.rating != nil, !item.isEpisode {
                    Button(String(localized: "Remove rating from \(name)")) { confirming = Review(entry: entry) }
                        .buttonStyle(ChipButtonStyle())
                }
            }
            if let feedback {
                Text(feedback).font(Theme.Typography.body).accessibilityFocused($announce)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.md)
        .vortxSettingsCard()
        .confirmationDialog(confirmationTitle, isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }
        ), titleVisibility: .visible, presenting: confirming) { review in
            Button(destination.drop ? String(localized: "Drop series on SIMKL") : String(localized: "Remove rating from \(name)"),
                   role: .destructive) {
                if let entry = review.entry, !entry.pushed { retry(entry) }
                else { submit(destination.drop ? .drop : .remove, replacing: review.entry) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            if destination.drop {
                Text("Only the series status on SIMKL changes. Watch history is preserved.")
            } else {
                Text("Only the rating on \(name) will be removed.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: destination.service == .trakt
                   ? TraktRatingsStore.changedNote : SIMKLRatingsStore.changedNote)) { _ in revision &+= 1 }
        .onDisappear { retire() }
        .onValueChange(of: phase) { if $0 == .background { retire() } }
    }

    private var confirmationTitle: String {
        destination.drop ? String(localized: "Drop series on SIMKL?") :
            String(localized: "Remove rating from \(destination.name)?")
    }

    @ViewBuilder private func pending(_ entry: SIMKLRatingsCore.RatingEntry) -> some View {
        if let score = entry.rating { Text("Saved on this device · \(score) / 10") }
        if entry.unsent == true, entry.editID != nil {
            Text("This change was not sent. It will wait for you to retry.")
            Button(String(localized: "Retry on \(destination.name)")) {
                if entry.rating == nil { confirming = Review(entry: entry) } else { retry(entry) }
            }
            .buttonStyle(ChipButtonStyle())
        } else {
            Text("Delivery is uncertain. Check the service before making another change.")
            if !item.isEpisode, entry.rating != nil || destination.drop, let edit = entry.editID {
                Button(String(localized: "Check \(destination.name) without resending")) {
                    run { await destination.reconcile(item, edit: edit) }
                }
                .buttonStyle(ChipButtonStyle())
            }
        }
    }

    private func retry(_ entry: SIMKLRatingsCore.RatingEntry) {
        let action = entry.rating.map(TrackerChange.Action.rate) ?? (destination.drop ? .drop : .remove)
        run { await destination.submit(item, action, retry: true, expectedEdit: entry.editID) }
    }

    private func submit(_ action: TrackerChange.Action, replacing: SIMKLRatingsCore.RatingEntry?) {
        run { await destination.submit(item, action, replacing: replacing) }
    }

    private func run(_ body: @escaping @MainActor () async -> TrackerDestination.Outcome) {
        guard request == nil, phase == .active, current() else { return }
        feedback = nil
        request = Task { @MainActor in
            defer { if !Task.isCancelled { request = nil } }
            guard current(), phase == .active, !Task.isCancelled else { return }
            let result = await body()
            guard !Task.isCancelled, current(), destination.current else { return }
            revision &+= 1
            switch result {
            case .confirmed: feedback = String(localized: "Confirmed by \(destination.name).")
            case .unavailable: feedback = String(localized: "Couldn’t save the change. Check your connection and profile.")
            case .pending: feedback = String(localized: "Pending on this device.")
            case .uncertain: feedback = String(localized: "No confirmation from \(destination.name).")
            }
            announce = true
        }
    }

    private func retire() {
        request?.cancel()
        request = nil
        picking = nil
        confirming = nil
        feedback = nil
    }
}
