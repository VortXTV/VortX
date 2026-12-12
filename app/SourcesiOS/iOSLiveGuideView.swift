import SwiftUI

/// Live > TV guide on iPhone, iPad and Mac: the shared guide grid; tapping a programme opens its channel. A
/// reminder that falls due shows as a banner above the guide. On a Mac, typing a channel number jumps to it.
struct iOSLiveGuideView: View {
    let channels: [LiveGuideChannel]
    let onOpen: (LiveGuideChannel) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            LiveReminderBanner(onWatch: watch)
            if channels.isEmpty {
                Text("No live channels yet. Add an IPTV playlist or a live TV add-on and its channels appear here.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                LiveGuideGrid(channels: channels, onOpen: onOpen)
            }
        }
        .padding(Theme.Space.md)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .navigationTitle(Text("TV guide"))
        .liveTVProfileBinding()
    }

    private func watch(_ reminder: LiveReminder) {
        guard let channel = channels.first(where: { $0.key == reminder.channelKey }) else { return }
        LiveTVPreferences.shared.recordOpened(channel.key)
        onOpen(channel)
    }
}
