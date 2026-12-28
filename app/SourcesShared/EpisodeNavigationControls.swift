import SwiftUI

/// Detail and the player share the same compact search field. On Apple TV the player's
/// single remote catcher supplies its own virtual controls and system keyboard.
struct EpisodeNavigationControls: View {
    let navigation: EpisodeNavigator
    let sections: [EpisodeNavigator.Section]
    var showSort = false
    var canRank = false
    var focusRequest = 0
    var begin: () -> Void = {}
    let change: (EpisodeNavigator) -> Void
    @FocusState private var editing: Bool
    #if os(tvOS)
    @State private var choosingRange = false
    #endif

    var body: some View {
        HStack(spacing: 8) {
            field
            if !sections.isEmpty { ranges }
            #if !os(tvOS)
            if showSort { sort }
            #endif
        }
        .onValueChange(of: editing) { if $0 { begin() } }
        #if os(tvOS)
        .onValueChange(of: focusRequest) { _ in editing = true }
        #endif
    }

    private var field: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField("Find an episode", text: Binding(get: { navigation.text }, set: { search($0) }))
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($editing)
                .submitLabel(.search)
                .onSubmit { editing = false }
                .accessibilityLabel("Search episodes")
                .accessibilityHint("Search by number, title or description, or enter S2E14.")
            if navigation.filtered || !navigation.text.isEmpty {
                Button { search("") } label: {
                    Image(systemName: "xmark.circle.fill").frame(minWidth: 36, minHeight: 44)
                }
                #if os(tvOS)
                .vortxChipButton()
                #else
                .buttonStyle(.plain)
                #endif
                .accessibilityLabel("Show all episodes")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        #if os(tvOS)
        .font(Theme.Typography.label)
        .frame(width: 510, height: 64)
        #else
        .font(.subheadline)
        .frame(minHeight: 44)
        #endif
        .background(.primary.opacity(0.1), in: Capsule())
        .overlay(Capsule().strokeBorder(editing ? Theme.Palette.accent : .clear, lineWidth: 2))
    }

    private func search(_ words: String) {
        var next = navigation
        next.search(words)
        change(next)
    }

    @ViewBuilder private var ranges: some View {
        #if os(tvOS)
        Button { choosingRange = true } label: {
            Label(navigation.section?.label ?? String(localized: "Episode range"), systemImage: "number")
        }
        .buttonStyle(ChipButtonStyle(selected: navigation.section != nil))
        .confirmationDialog("Episode range", isPresented: $choosingRange, titleVisibility: .visible) {
            rangeButtons
        }
        #else
        Menu { rangeButtons } label: {
            if let section = navigation.section {
                Text(verbatim: section.label).font(.caption.bold()).monospacedDigit().lineLimit(1)
            } else {
                Image(systemName: "number").frame(width: 40, height: 44)
            }
        }
        .fixedSize()
        .accessibilityLabel("Episode range")
        .accessibilityValue(Text(verbatim: navigation.section?.label ?? ""))
        #endif
    }

    @ViewBuilder private var rangeButtons: some View {
        Button("Show all episodes") { search("") }
        ForEach(sections, id: \.self) { section in
            Button(section.label) {
                editing = false
                var next = navigation
                next.jump(to: section)
                change(next)
            }
        }
    }

    #if !os(tvOS)
    private var sort: some View {
        Menu {
            Picker("Episode order", selection: Binding(get: { navigation.order }, set: { order in
                var next = navigation
                next.order = order
                change(next)
            })) {
                Text("Oldest first").tag(EpisodeNavigator.Order.ascending)
                Text("Newest first").tag(EpisodeNavigator.Order.descending)
                if canRank { Text("Highest rated").tag(EpisodeNavigator.Order.rating) }
            }
        } label: {
            Image(systemName: navigation.order == .rating ? "star.fill"
                : navigation.order == .descending ? "arrow.down" : "arrow.up")
                .frame(width: 40, height: 44)
        }
        .fixedSize()
        .accessibilityLabel("Episode order")
        .accessibilityValue(navigation.order == .rating ? Text("Highest rated")
            : navigation.order == .descending ? Text("Newest first") : Text("Oldest first"))
    }
    #endif
}
