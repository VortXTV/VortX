import SwiftUI

/// A separate, device-only metric. The on-demand calendar needs neither
/// consent nor a channel catalogue, and a new viewer can opt in before a mark.
struct LiveWatchStatsPanel: View {
    private typealias Period = LiveWatchLedger.Period
    private enum Action {
        case disable(UUID?)
        case erase(UUID)
    }

    let visit: WatchStatsModel.Visit
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var catalog = CatalogPreferences.shared
    @ObservedObject private var party = WatchPartyLobby.shared
    @ObservedObject private var storage = LiveWatchDeviceStorage.shared
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false
    @State private var directory = LiveWatchDirectory()
    @State private var period: Period = .today
    @State private var pending: Action?
    @State private var failed = false
    @FocusState private var consentFocused: Bool
    #if os(tvOS)
    @FocusState private var focusedStation: String?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if phase == .active, let store = LiveWatchTimeStore(visit) {
                let book = store.read()
                Text("Live viewing time").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                caption("Only this profile on this device. Counts active playback from Live TV. Private viewing, watch parties, multiview, recordings and external playback are excluded.")
                if party.connected {
                    caption("Live viewing time is unavailable during a watch party.")
                } else if let book, !hidden {
                    totals(book)
                } else if hidden {
                    caption("Live TV is hidden. Measuring is suspended and channel totals are hidden.")
                } else if store.hasData {
                    caption("Saved live viewing time is unreadable. Turn it off to erase the damaged data.")
                } else {
                    Label("Live viewing time is off", systemImage: "clock")
                }
                caption("Shows up to 512 daily channel totals from the last 366 UTC days. Channel names and addresses are never saved with these totals.")
                if store.hasData {
                    Button("Turn off and erase", role: .destructive) { pending = .disable(book?.consent) }
                        .buttonStyle(ChipButtonStyle()).focused($consentFocused)
                    if let book {
                        Button("Erase live viewing time", role: .destructive) { pending = .erase(book.consent) }
                            .buttonStyle(ChipButtonStyle())
                    }
                } else if !hidden && !party.connected {
                    Button("Turn on live viewing time") {
                        guard phase == .active, !hidden, !party.connected, let current = LiveWatchTimeStore(visit) else { return }
                        failed = !current.enable()
                        consentFocused = true
                    }
                    .buttonStyle(ChipButtonStyle(selected: true)).focused($consentFocused)
                }
            }
        }
        .confirmationDialog("Erase live viewing time on this device?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { action in
            switch action {
            case .disable(let consent):
                Button("Turn off and erase", role: .destructive) {
                    guard phase == .active, let current = LiveWatchTimeStore(visit) else { return }
                    failed = current.read()?.consent != consent || !current.disable()
                    consentFocused = true
                }
            case .erase(let consent):
                Button("Erase and keep measuring", role: .destructive) {
                    guard phase == .active, let current = LiveWatchTimeStore(visit) else { return }
                    failed = !current.erase(consent: consent)
                    consentFocused = true
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Couldn’t update live viewing time. Try again.", isPresented: $failed) {
            Button("Done", role: .cancel) {}
        }
    }

    @ViewBuilder private func totals(_ book: LiveWatchLedger) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.xs) { periods }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack(spacing: Theme.Space.xs) { recent }
                HStack(spacing: Theme.Space.xs) { longer }
            }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: Theme.Space.xs) { periods }
        }
        caption("Ranges include today in UTC. Only currently available channels count toward the total and ranking.")
        if let channels = directory.channels(), !channels.isEmpty {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                let day = Int(context.date.timeIntervalSince1970 / 86_400)
                let stats = book.summary(period, today: day, visible: Set(channels.keys))
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    if stats.top.isEmpty {
                        Text("No measured live viewing in this range.")
                    } else {
                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            Text("Total live time").font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                            duration(stats.milliseconds).font(Theme.Typography.screenTitle.monospacedDigit())
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.Space.md).vortxSettingsCard()
                        .accessibilityElement(children: .combine)
                        Text("Top channels").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                        ForEach(stats.top) { row in
                            if let channel = channels[row.station] { channelRow(row, channel) }
                        }
                    }
                }
            }
        } else {
            Text("No eligible channels are loaded. Open Live TV to refresh the channel list.")
        }
    }

    private func channelRow(_ row: LiveWatchLedger.Rank, _ channel: LiveGuideChannel) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Text(row.rank.formatted()).font(Theme.Typography.cardTitle.monospacedDigit())
                .accessibilityLabel(Text("Rank \(row.rank)"))
            ViewThatFits(in: .horizontal) {
                HStack {
                    name(channel, rank: row.rank).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: Theme.Space.sm)
                    duration(row.milliseconds).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 3) {
                    name(channel, rank: row.rank)
                    duration(row.milliseconds).foregroundStyle(Theme.Palette.textSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Theme.Space.xs)
        .accessibilityElement(children: .combine)
        #if os(tvOS)
        .padding(.horizontal, Theme.Space.sm)
        .background(focusedStation == row.station ? Theme.Palette.surface2 : .clear,
                    in: RoundedRectangle(cornerRadius: 12))
        .focusable()
        .focused($focusedStation, equals: row.station)
        #endif
    }

    @ViewBuilder private func name(_ channel: LiveGuideChannel, rank: Int) -> some View {
        let value = channel.tileName
        if value.utf8.count <= 256, !value.contains(where: { "/\\@?=&%".contains($0) }),
           value.rangeOfCharacter(from: .controlCharacters) == nil {
            Text(verbatim: value)
        } else { Text("Channel \(rank)") }
    }

    private func duration(_ milliseconds: Int) -> Text {
        guard milliseconds >= 1000 else { return Text("Less than a second") }
        let value = Duration.seconds(milliseconds / 1000)
        return Text(value.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(locale)))
    }

    private func caption(_ label: LocalizedStringKey) -> some View {
        Text(label).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var periods: some View { recent; longer }
    @ViewBuilder private var recent: some View {
        range(.today, "Today")
        range(.week, "Last 7 days")
    }
    @ViewBuilder private var longer: some View {
        range(.month, "Last 30 days")
        range(.all, "All retained")
    }

    private func range(_ option: Period, _ title: LocalizedStringKey) -> some View {
        Button(title) { period = option }
            .buttonStyle(ChipButtonStyle(selected: period == option))
            .accessibilityAddTraits(period == option ? .isSelected : [])
    }
}
