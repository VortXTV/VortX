import SwiftUI

/// PushLink supplies the Mac back button and its keyboard shortcuts.
struct WatchStatsLink: View {
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared

    var body: some View {
        if let visit = WatchStatsModel.Visit.current {
            PushLink {
                WatchHistoryScreen(visit: visit)
                    #if os(iOS)
                    .navigationTitle("Watch Stats")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar(.visible, for: .navigationBar)
                    #endif
            } label: {
                Label("Watch Stats", systemImage: "chart.bar.xaxis")
            }
        }
    }
}
