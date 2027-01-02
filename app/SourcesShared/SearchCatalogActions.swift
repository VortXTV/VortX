import SwiftUI

/// A broken source can be retried independently of the other search results.
@MainActor
struct SearchCatalogActions: View {
    @VisibleCore private var core
    let query: String

    var body: some View {
        let pages = core.searchPages(for: query)
        if core.needsTitleSearchRetry(for: query) {
            Button {
                if core.needsTitleSearchRetry(for: query) { core.search(query) }
            } label: {
                Label("Retry title search", systemImage: "arrow.clockwise")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
        } else if !pages.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(pages) { page in
                        Button {
                            core.loadSearchPage(page, query: query)
                        } label: {
                            if page.retry {
                                Label("Retry \(page.title)", systemImage: "arrow.clockwise")
                            } else {
                                Label("More from \(page.title)", systemImage: "plus")
                            }
                        }
                        .buttonStyle(ChipButtonStyle(selected: false))
                    }
                }
                .padding(Theme.Space.sm)
            }
        }
    }
}
