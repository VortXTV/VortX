import SwiftUI

struct DiscoverTasteFields: View {
    @Binding var fields: DiscoverTermInput
    let owner: RecommendationFeedback.Viewer
    @ObservedObject private var interests = ForYouStore.shared

    private var currentInterests: ForYouInterests? {
        guard owner == RecommendationFeedback.shared.viewer, case .native(let binding?) = owner.target,
              interests.ready, interests.profileID == binding.profileID, let value = interests.interests,
              !value.genreChoices.isEmpty || !value.eraChoices.isEmpty || value.extraChoices.contains(.anime)
        else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Quick picks").font(Theme.Typography.cardTitle)
            hint("These shortcuts edit the chips below. They work offline on loaded titles.")
            strip {
                shortcut("Something light", .funny)
                shortcut("Keep me in suspense", .suspense)
                shortcut("A series I can finish", .finish)
                shortcut("An acclaimed movie", .acclaimedFilm)
                shortcut("Show me anime", .anime)
            }
            Text("Title type and tags").font(Theme.Typography.cardTitle)
            strip {
                choice("Movies", selected: fields.taste.kind == .movie) {
                    fields.taste.kind = fields.taste.kind == .movie ? nil : .movie
                    fields.status = nil
                }
                choice("Series", selected: fields.taste.kind == .series) {
                    fields.taste.kind = fields.taste.kind == .series ? nil : .series
                    fields.stage = nil
                }
                choice("Acclaimed", selected: fields.taste.acclaimed) { fields.taste.acclaimed.toggle() }
                tag("Anime", rule: $fields.taste.anime)
                tag("Anthology", rule: $fields.taste.anthology)
            }
            hint("Acclaimed needs a rating of 7.5 or higher and at least 1,000 votes. Tap a tag to include it, exclude it or clear it.")
            Text("Mood").font(Theme.Typography.cardTitle)
            strip {
                mood("Upbeat", .upbeat)
                mood("Tense", .tense)
                mood("Imaginative", .imaginative)
                mood("Heartfelt", .heartfelt)
            }
            if let mood = fields.taste.mood {
                Text(verbatim: ForYouGenre.allCases.filter(mood.genres.contains).map(\.label).joined(separator: " · "))
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            Text("Likes and dislikes").font(Theme.Typography.cardTitle)
            hint("Tap once to like, twice to avoid and again to clear. Titles must match at least one like and none of your dislikes.")
            if currentInterests != nil {
                Button {
                    guard let current = currentInterests, case .native(let binding?) = owner.target else { return }
                    // A profile identifier alone cannot distinguish an account replacement.
                    let latest: ForYouInterests?
                    switch binding.credential.scope {
                    case .account: latest = (try? CoreBridge.shared.nativeForYou())?.interests
                    case .signedOutDevice: latest = ForYouLocalStore.read(profileID: binding.profileID).interests
                    }
                    guard current == latest, owner == RecommendationFeedback.shared.viewer else { return }
                    fields.taste.useInterests(genres: current.genreChoices, eras: current.eraChoices,
                                              anime: current.extraChoices.contains(.anime))
                } label: { Label("Use my genres and eras", systemImage: "heart") }
                .buttonStyle(ChipButtonStyle())
                .accessibilityHint("Copies your For You choices into these filters")
            }
            strip {
                ForEach(ForYouGenre.allCases) { genre in
                    let like = fields.taste.likes.contains(genre)
                    let avoid = fields.taste.dislikes.contains(genre)
                    ruleChip(Text(verbatim: genre.label), rule: like ? .include : (avoid ? .exclude : nil)) {
                        fields.taste.cycle(genre)
                    }
                }
            }
            strip {
                ForEach(ForYouEra.allCases) { era in
                    let selected = fields.taste.eras.contains(era)
                    Button {
                        if selected { fields.taste.eras.remove(era) } else { fields.taste.eras.insert(era) }
                    } label: { Text(verbatim: era.label) }
                    .buttonStyle(ChipButtonStyle(selected: selected))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private func hint(_ label: LocalizedStringKey) -> some View {
        Text(label).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func strip<Content: View>(@ViewBuilder chips: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) { chips() }
                .padding(.vertical, Theme.Space.sm)
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func shortcut(_ label: LocalizedStringKey, _ shortcut: DiscoverTermInput.Shortcut) -> some View {
        Button(label) { fields.apply(shortcut) }.buttonStyle(ChipButtonStyle())
    }

    private func choice(_ label: LocalizedStringKey, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(label, action: action).buttonStyle(ChipButtonStyle(selected: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func mood(_ label: LocalizedStringKey, _ mood: DiscoverTaste.Mood) -> some View {
        choice(label, selected: fields.taste.mood == mood) {
            fields.taste.mood = fields.taste.mood == mood ? nil : mood
        }
    }

    private func tag(_ label: LocalizedStringKey, rule: Binding<DiscoverTaste.Rule?>) -> some View {
        ruleChip(Text(label), rule: rule.wrappedValue) {
            switch rule.wrappedValue {
            case nil: rule.wrappedValue = .include
            case .include: rule.wrappedValue = .exclude
            case .exclude: rule.wrappedValue = nil
            }
        }
    }

    private func ruleChip(_ label: Text, rule: DiscoverTaste.Rule?, action: @escaping () -> Void) -> some View {
        let tint = rule == .exclude ? Theme.Palette.danger : Theme.Palette.accent
        return Button(action: action) {
            HStack(spacing: Theme.Space.xs) {
                label
                if let rule { Image(systemName: rule == .include ? "plus" : "minus").accessibilityHidden(true) }
            }
        }
        .buttonStyle(ChipButtonStyle(selected: rule != nil, accent: tint, accentText: tint))
        .accessibilityValue(rule == .include ? Text("Included") : rule == .exclude ? Text("Excluded") : Text("Off"))
        .accessibilityAddTraits(rule == nil ? [] : .isSelected)
    }
}
