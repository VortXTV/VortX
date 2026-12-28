import SwiftUI

struct PickTogetherButton: View {
    @Binding var presented: Bool
    @ObservedObject var draws: DiscoverDrawSession
    let isActive: Bool
    var onBegin: () -> Void = {}
    let open: (CoreMeta) -> Void

    @ObservedObject private var feedback = RecommendationFeedback.shared
    @Environment(\.scenePhase) private var scene
    @State private var visit: PickTogetherAccess?
    @State private var pending: (PickTogetherAccess, PickTogether.Title)?
    @State private var unavailable = false

    var body: some View {
        Button {
            guard isActive, !presented, let access = PickTogetherAccess(draws: draws) else { unavailable = true; return }
            onBegin()
            pending = nil
            presented = true
            visit = access
        } label: {
            Label("Pick together", systemImage: "person.2")
        }
        .buttonStyle(ChipButtonStyle())
        .disabled(!isActive || presented || feedback.viewer == nil)
        .alert("Check your profile and try again.", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        }
        .sheet(item: $visit, onDismiss: finish) { access in
            PickTogetherSheet(access: access) { choice in
                guard visit === access else { return }
                if let choice, access.isCurrent { pending = (access, choice) }
                visit = nil
            }
        }
        .onValueChange(of: isActive && scene != .background) { active in
            if !active { pending = nil; visit = nil }
        }
    }

    private func finish() {
        presented = false
        defer { pending = nil }
        guard isActive, scene == .active, let (access, choice) = pending, let meta = access.open(choice) else { return }
        open(meta)
    }
}

private struct PickTogetherSheet: View {
    @ObservedObject var access: PickTogetherAccess
    @ObservedObject private var account = VortXSyncManager.shared
    let close: (PickTogether.Title?) -> Void
    @State private var group = PickTogether()
    @State private var seat = 0
    @State private var results: PickTogether.Deck?
    private enum Field: Hashable { case guest(Int), details, edit }
    @FocusState private var focus: Field?
    @AccessibilityFocusState private var announceResult: Bool

    private var person: PickTogether.Person { group.people[seat] }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Text("Pick together").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close") { close(nil) }
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Color.clear.frame(height: 0).id("top")
                        if !access.isCurrent {
                            Text("The profile or catalog changed. Close this picker and start again.")
                        } else if access.titles.isEmpty {
                            Text("No eligible titles here. Try another movie or series catalog in Discover.")
                        } else if let results {
                            resultView(results)
                        } else {
                            editor
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.xs)
                    .padding(.bottom, Theme.Space.md)
                }
                .onValueChange(of: seat) { _ in proxy.scrollTo("top", anchor: .top) }
                .onValueChange(of: results?.position) { _ in
                    proxy.scrollTo("top", anchor: .top)
                    announceResult = results != nil
                }
            }
        }
        .font(Theme.Typography.body)
        .foregroundStyle(Theme.Palette.textPrimary)
        .padding(.horizontal, Theme.Space.screenInset)
        .padding(.vertical, Theme.Space.md)
        .vortxDialogSurface()
        .onValueChange(of: account.accountReconnectRequired) { if $0 { close(nil) } }
        #if os(tvOS)
        .onExitCommand { close(nil) }
        #elseif os(macOS)
        .frame(minWidth: 460, idealWidth: 600, minHeight: 420, idealHeight: 640)
        #else
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #endif
    }

    @ViewBuilder private var editor: some View {
        hint("Take turns choosing from this Discover catalog. Your choices disappear when you close the picker.")
        heading("How many people?")
        FlowLayout(spacing: Theme.Space.xs) {
            ForEach(2...6, id: \.self) { count in
                chip(String(count), selected: group.people.count == count) {
                    seat = 0
                    group.resize(count)
                }
                .accessibilityLabel(Text("\(count) people"))
            }
        }
        FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
            ForEach(group.people.indices, id: \.self) { index in
                let confirmed = group.confirmed.contains(index)
                Button { seat = index } label: {
                    Label("Person \(index + 1)", systemImage: confirmed ? "checkmark.circle.fill" : "person")
                }
                .buttonStyle(ChipButtonStyle(selected: seat == index))
                .accessibilityAddTraits(seat == index ? .isSelected : [])
                .accessibilityValue(confirmed ? Text("Confirmed") : Text("Waiting for choices"))
                .focused($focus, equals: .guest(index))
            }
        }
        if !access.genres.isEmpty {
            heading("Genres")
            hint("Choose once to like, again to avoid, and a third time to clear. An avoid rules a title out for everyone.")
            FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
                ForEach(access.genres, id: \.self) { genre in
                    let liked = person.likes.contains(genre), avoided = person.avoids.contains(genre)
                    Button { group.edit(seat) { $0.cycle(genre) } } label: {
                        HStack {
                            if liked || avoided {
                                Image(systemName: liked ? "heart.fill" : "minus.circle.fill")
                            }
                            Text(AddonTerms.localize(genre))
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: liked || avoided))
                    .accessibilityValue(avoided ? Text("Avoid") : liked ? Text("Like") : Text("No preference"))
                }
            }
        }
        heading("Mood")
        FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
            ForEach(PickTogether.Mood.allCases, id: \.self) { mood in
                chip(mood.label, selected: person.mood == mood) {
                    group.edit(seat) { $0.mood = mood }
                }
            }
        }
        if person.mood != .any {
            let tags = person.mood.genres.map(AddonTerms.localize).formatted(.list(type: .or))
            hint("Break ties in favour of \(tags).")
        }
        heading("Maximum runtime")
        hint("Time limits require a known movie runtime. A series preview may cover many episodes.")
        FlowLayout(spacing: Theme.Space.xs) {
            ForEach([0, 30, 60, 90, 120, 150, 180], id: \.self) { time in
                chip(time == 0 ? String(localized: "No time limit") : String(localized: "\(time) min"),
                     selected: (person.minutes ?? 0) == time) {
                    group.edit(seat) { $0.minutes = time == 0 ? nil : time }
                }
            }
        }
        heading("Highest rating")
        hint("When you set a rating limit, titles without a confirmed rating stay out.")
        FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
            ForEach(PickTogether.Ceiling.allCases, id: \.self) { ceiling in
                chip(ceiling.label, selected: person.ceiling == ceiling) {
                    group.edit(seat) { $0.ceiling = ceiling }
                }
            }
        }
        heading("Preferred length")
        FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
            ForEach(PickTogether.Length.allCases, id: \.self) { length in
                chip(length.label, selected: person.length == length) {
                    group.edit(seat) { $0.length = length }
                }
            }
        }
        Button { confirm() } label: {
            Label("Confirm person \(seat + 1)", systemImage: "checkmark")
        }
        .buttonStyle(ChipButtonStyle(selected: true))
        #if os(macOS)
        .keyboardShortcut(.defaultAction)
        #endif
    }

    private func confirm() {
        guard access.isCurrent else { return }
        group.confirm(seat)
        if let next = group.people.indices.first(where: { !group.confirmed.contains($0) }) {
            seat = next
            focus = .guest(next)
        } else {
            results = PickTogether.Deck(group.ranked(access.titles))
            focus = results?.current == nil ? .edit : .details
        }
    }

    @ViewBuilder private func resultView(_ deck: PickTogether.Deck) -> some View {
        if let match = deck.current {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Option \(deck.position + 1) of \(deck.count)").font(Theme.Typography.label)
                Text(match.title.meta.name).font(Theme.Typography.screenTitle).accessibilityAddTraits(.isHeader)
                Text(facts(match.title)).foregroundStyle(Theme.Palette.textSecondary)
                if match.supporters > 0 {
                    Text("Matches preferences from \(match.supporters) of \(group.people.count) people.")
                } else if match.moods.isEmpty {
                    Text("Fits the group’s limits. Catalog order breaks ties.")
                }
                if !match.moods.isEmpty {
                    let reasons = PickTogether.Mood.allCases.filter(match.moods.contains).map { mood in
                        let tags = mood.genres.filter(match.title.genres.contains).map(AddonTerms.localize)
                        return mood.label + " · " + tags.formatted(.list(type: .and))
                    }
                    Text("Mood matches · \(reasons.joined(separator: " / "))")
                }
                if !match.genres.isEmpty {
                    let names = match.genres.map(AddonTerms.localize).formatted(.list(type: .and))
                    Text("Liked genres · \(names)")
                }
                if match.lengthVotes > 0 { Text("Length votes matched · \(match.lengthVotes)") }
                if group.people.contains(where: { !$0.avoids.isEmpty }) { Text("Avoided genres excluded") }
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
            .accessibilityElement(children: .combine)
            .accessibilityFocused($announceResult)
            FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
                Button {
                    guard results?.current?.title.agrees(with: match.title) == true else { return }
                    close(match.title)
                } label: { Label("Open details", systemImage: "info.circle") }
                .buttonStyle(ChipButtonStyle(selected: true))
                .focused($focus, equals: .details)
                if deck.count > 1 {
                    Button {
                        announceResult = false
                        results?.next()
                    } label: { Label("Another option", systemImage: "arrow.right") }
                    .buttonStyle(ChipButtonStyle())
                }
            }
        } else {
            heading("No title fits everyone yet")
            hint("Try a different catalog or edit each person’s limits. Missing or conflicting ratings and runtimes cannot meet a limit.")
            if !group.ranked(access.titles, broaden: true).isEmpty {
                hint("You can include genres nobody liked. All avoids, time limits and rating limits still apply.")
                Button("Allow other genres") {
                    results = PickTogether.Deck(group.ranked(access.titles, broaden: true))
                    focus = .details
                }
                .buttonStyle(ChipButtonStyle(selected: true))
            }
        }
        Button("Edit choices") {
            results = nil
            focus = .guest(seat)
        }
        .buttonStyle(ChipButtonStyle())
        .focused($focus, equals: .edit)
    }

    private func facts(_ title: PickTogether.Title) -> String {
        let kind = title.meta.type == "movie" ? String(localized: "Movie") : String(localized: "Series")
        let time = title.minutes.map { String(localized: "\($0) min") } ?? String(localized: "Runtime unknown")
        return [kind, title.rating ?? String(localized: "Rating unknown"), time].joined(separator: " · ")
    }

    private func chip(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label) }
            .buttonStyle(ChipButtonStyle(selected: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func heading(_ key: LocalizedStringKey) -> some View {
        Text(key).font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
    }

    private func hint(_ key: LocalizedStringKey) -> some View {
        Text(key).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private extension PickTogether.Ceiling {
    var label: String {
        switch self {
        case .general: String(localized: "G / TV-G")
        case .pg: String(localized: "PG / TV-PG")
        case .teen: String(localized: "PG-13 / TV-14")
        case .unrestricted: String(localized: "No rating limit")
        }
    }
}

private extension PickTogether.Mood {
    var label: String {
        switch self {
        case .any: String(localized: "No preference")
        case .upbeat: String(localized: "Upbeat")
        case .adventurous: String(localized: "Adventurous")
        case .suspenseful: String(localized: "Suspenseful")
        case .heartfelt: String(localized: "Heartfelt")
        }
    }
}

private extension PickTogether.Length {
    var label: String {
        switch self {
        case .either: String(localized: "No preference")
        case .short: String(localized: "90 min or less")
        case .long: String(localized: "Over 90 min")
        }
    }
}
