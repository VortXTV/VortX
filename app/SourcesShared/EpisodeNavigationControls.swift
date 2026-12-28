import SwiftUI

extension EpisodeNavigator.Order {
    var label: String {
        switch self {
        case .ascending: String(localized: "Lowest number first")
        case .descending: String(localized: "Highest number first")
        case .unwatchedFirst: String(localized: "Unwatched first")
        case .oldestAirDate: String(localized: "Oldest air date")
        case .newestAirDate: String(localized: "Newest air date")
        case .rating: String(localized: "Highest rated")
        }
    }

    var symbol: String {
        switch self {
        case .ascending: "arrow.up"
        case .descending: "arrow.down"
        case .unwatchedFirst: "circle.dotted"
        case .oldestAirDate: "calendar.badge.minus"
        case .newestAirDate: "calendar.badge.plus"
        case .rating: "star.fill"
        }
    }

}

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

    var orders: [EpisodeNavigator.Order] { EpisodeNavigator.Order.available(canRank: canRank) }

    var orderSelection: Binding<EpisodeNavigator.Order> {
        Binding(get: { navigation.order }, set: { order in
            guard orders.contains(order) else { return }
            var next = navigation
            next.order = order
            change(next)
        })
    }

    #if !os(tvOS)
    private var sort: some View {
        Menu {
            Picker("Episode order", selection: orderSelection) {
                ForEach(orders, id: \.self) { order in
                    Label(order.label, systemImage: order.symbol).tag(order)
                }
            }
        } label: {
            Image(systemName: navigation.order.symbol).frame(width: 44, height: 44)
        }
        .fixedSize()
        .accessibilityLabel("Episode order")
        .accessibilityValue(Text(verbatim: navigation.order.label))
        .accessibilityIdentifier("episode.order")
    }
    #endif
}

#if os(tvOS)
struct EpisodeOrderButton: View {
    let order: EpisodeNavigator.Order
    let canRank: Bool
    let change: (EpisodeNavigator.Order) -> Void
    @State private var choosingOrder = false

    var body: some View {
        Button { choosingOrder = true } label: {
            Label(order.label, systemImage: order.symbol)
        }
        .buttonStyle(ChipButtonStyle(selected: order != .ascending && order != .descending))
        .accessibilityLabel("Episode order")
        .accessibilityValue(Text(verbatim: order.label))
        .accessibilityIdentifier("episode.order")
        .confirmationDialog("Episode order", isPresented: $choosingOrder, titleVisibility: .visible) {
            ForEach(EpisodeNavigator.Order.available(canRank: canRank), id: \.self) { value in
                Button(value.label) { change(value) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
#endif
