import SwiftUI

/// The Apple TV source list's search field and sort chip. They sit first in the filter bar row, so the
/// row keeps its single Up return to the action buttons. Pressing the field opens the system keyboard,
/// which also takes dictation. The search is a list filter like the chips beside it: Reset clears it and a
/// new title opens with it empty. Sort only orders the rows; Watch still plays the ranked best source.
struct TVSourceSearchControls: View {
    let selection: SourceQuickFilterPolicy.Selection
    let change: @MainActor (SourceQuickFilterPolicy.Selection) -> Void
    @Binding var sort: SourceSortPolicy.Mode
    @State private var showSort = false
    @FocusState private var fieldFocused: Bool
    @ReducedMotion private var reduceMotion

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            searchField
            if !selection.search.text.isEmpty {
                Button {
                    var next = selection
                    next.search = .empty
                    change(next)
                } label: {
                    Label("Clear search", systemImage: "xmark.circle.fill")
                }
                .buttonStyle(ChipButtonStyle())
                .accessibilityHint("Shows every source again. The other list filters stay as they are.")
            }
            Button { showSort = true } label: {
                Label("Sort: \(sort.label)", systemImage: "arrow.up.arrow.down")
            }
            .buttonStyle(ChipButtonStyle(selected: sort != .addon))
            .accessibilityLabel("Sort sources, \(sort.label)")
            .accessibilityHint("Orders this list only. Watch still plays the best source.")
            .confirmationDialog("Sort sources", isPresented: $showSort, titleVisibility: .visible) {
                ForEach(SourceSortPolicy.Mode.allCases, id: \.self) { mode in
                    Button(sortChoiceLabel(mode)) { sort = mode }
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: Theme.Space.xs) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(fieldFocused ? Theme.Palette.textPrimary : Theme.Palette.textTertiary)
                .accessibilityHidden(true)
            TextField("Search sources", text: searchText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled(true)
                .focused($fieldFocused)
                .accessibilityLabel("Search sources")
                .accessibilityHint("Type or dictate words such as 4K, DV, Atmos, an add-on or a release group. Every word must match.")
        }
        .font(Theme.Typography.label)
        .foregroundStyle(fieldFocused ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.xs + 2)
        .frame(width: 520, alignment: .leading)
        .vortxSourceGlass(in: Capsule())
        .overlay {
            Capsule().strokeBorder(Theme.Palette.accent, lineWidth: fieldFocused ? 3 : (selection.search.isActive ? 2 : 0))
                .allowsHitTesting(false)
        }
        .scaleEffect(fieldFocused && !reduceMotion ? 1.04 : 1)
        .padding(5)
        .animation(reduceMotion ? nil : Theme.Motion.focus, value: fieldFocused)
    }

    private var searchText: Binding<String> {
        Binding(get: { selection.search.text },
                set: { (text: String) in
                    var next = selection
                    next.search = SourceSearch.Query(text)
                    change(next)
                })
    }

    private func sortChoiceLabel(_ mode: SourceSortPolicy.Mode) -> String {
        switch mode {
        case .addon: return "Add-on (original order)"
        case .best: return "Best (ranked order)"
        case .size: return "Size (largest first)"
        case .seeders: return "Seeders (most first)"
        }
    }
}
