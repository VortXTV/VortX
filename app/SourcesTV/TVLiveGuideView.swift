import SwiftUI

/// Live > TV guide on Apple TV: the shared guide grid; choosing a programme opens its channel's live page. A
/// reminder that falls due shows as a banner above the guide.
struct TVLiveGuideView: View {
    let channels: [LiveGuideChannel]
    @State private var opened: LiveStationChoice?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("TV guide").screenTitleStyle()
            LiveReminderBanner(canWatch: { key in channels.contains { $0.matches(key) } }, onWatch: watch)
            if channels.isEmpty {
                Text("No live channels yet. Add an IPTV playlist or a live TV add-on and its channels appear here.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
            } else {
                let access = LiveStationAccess()
                LiveGuideGrid(channels: channels) { channel in
                    guard access.accepts(channel) else { return }
                    opened = LiveStationChoice(channel: channel, access: access)
                }
            }
        }
        .padding(.horizontal, Theme.Space.screenEdge)
        .padding(.vertical, Theme.Space.lg)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .navigationDestination(item: $opened) { choice in LiveChannelPage(choice: choice) }
        .liveTVProfileBinding()
    }

    private func watch(_ reminder: LiveReminder) {
        let live = LiveTVPreferences.shared
        let access = LiveStationAccess()
        guard let channel = live.watchReminder(reminder, resolve: { key in
            channels.first { $0.matches(key) && access.accepts($0) }
        }) else { return }
        live.recordOpened(channel)
        opened = LiveStationChoice(channel: channel, access: access)
    }
}
