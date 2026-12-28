import SwiftUI

struct NetworkUseSettings: View {
    @ObservedObject private var network = ConnectivityMonitor.shared
    @ObservedObject private var profiles = ProfileStore.shared

    private var editable: Bool {
        !profiles.needsPicker && profiles.active?.isKids == false && !ProfileStore.activeIsKids()
    }

    private func label(_ mode: NetworkUse.Mode) -> String {
        switch mode {
        case .usual: String(localized: "Off")
        case .metered: String(localized: "Metered")
        case .always: String(localized: "Always")
        }
    }

    private var connection: String {
        switch network.networkUse.cost {
        case .unknown: String(localized: "Network cost unknown")
        case .offline: String(localized: "Offline")
        case .limited: String(localized: "Low Data Mode is on")
        case .metered: String(localized: "Metered or mobile connection")
        case .unmetered: String(localized: "No data limit reported")
        }
    }

    private func choose(_ mode: NetworkUse.Mode) {
        guard editable else { return }
        network.setNetworkMode(mode)
    }

    var body: some View {
        if editable {
            #if os(tvOS)
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Save data").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                HStack(spacing: Theme.Space.sm) {
                    ForEach(NetworkUse.Mode.allCases, id: \.self) { mode in
                        Button(label(mode)) { choose(mode) }
                            .buttonStyle(ChipButtonStyle(selected: network.networkUse.mode == mode))
                            .accessibilityAddTraits(network.networkUse.mode == mode ? .isSelected : [])
                    }
                }
            }
            .focusSection()
            #else
            Picker("Save data", selection: Binding(get: { network.networkUse.mode }, set: choose)) {
                ForEach(NetworkUse.Mode.allCases, id: \.self) { mode in
                    Text(label(mode)).tag(mode)
                }
            }
            #endif
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(connection).bold()
                if network.networkUse.saving {
                    Text("Automatic previews and next episode preloading are paused.")
                } else {
                    Text("Usual preview and preload settings apply.")
                }
                Text("Metered includes mobile, Low Data Mode, offline and unknown connections. This choice stays on this device. Playback quality, downloads and manual choices stay the same.")
            }
            #if os(tvOS)
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #else
            .font(.caption).foregroundStyle(.secondary)
            #endif
            .accessibilityElement(children: .combine)
        }
    }
}
