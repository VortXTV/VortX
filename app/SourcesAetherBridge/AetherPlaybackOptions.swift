#if VORTX_AETHER_ENGINE
import SwiftUI

/// Only the app targets compile this view. The kit is queried on demand, never while
/// constructing Settings. Selecting an engine for one title uses the same preferences.
struct AetherPlaybackOptions: View {
    @State private var expanded = false
    @State private var features: VortXAetherFeatures?

    var body: some View {
        if PlayerEngineRouter.aetherEngineAvailable {
            Button {
                if !expanded { features = AetherEngineLoader.playbackFeatures() }
                expanded.toggle()
            } label: {
                Label("AetherEngine options", systemImage: expanded ? "chevron.up" : "chevron.down")
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle(selected: expanded))
            #endif
            if expanded {
                if let features {
                    AetherPlaybackControls(features: features)
                } else {
                    Text("AetherEngine couldn't load on this device.")
                }
            }
        }
    }
}

private struct AetherPlaybackControls: View {
    let features: VortXAetherFeatures
    @AppStorage private var picture: String
    @AppStorage(VortXAetherFeatures.scrubKey) private var previews = VortXAetherFeatures.defaultScrubStills
    @AppStorage private var layout: String

    init(features: VortXAetherFeatures) {
        self.features = features
        _picture = AppStorage(wrappedValue: features.defaultPicture, VortXAetherFeatures.pictureKey)
        _layout = AppStorage(wrappedValue: VortXAetherFeatures.automaticLayout, features.audioKey)
    }

    private var pictureModes: [(String, String)] {
        var modes = [("off", String(localized: "Off"))]
        if features.hasCurves { modes.append((VortXAetherFeatures.curves, String(localized: "FEL curves"))) }
        if features.hasDualLayer { modes.append((VortXAetherFeatures.dual, String(localized: "Dual layer (experimental)"))) }
        return modes
    }

    var body: some View {
        if features.hasStills || features.hasCurves || features.hasDualLayer || features.audioTitle != nil {
            note("Applies the next time you start a movie or episode with AetherEngine on this device.")
        } else {
            note("This build has no optional AetherEngine features available on this device.")
        }
        if features.hasCurves || features.hasDualLayer {
            choice("Dolby Vision Profile 7", options: pictureModes,
                   selection: Binding(get: { features.resolvedPicture(picture) }, set: { picture = $0 }))
            if features.hasCurves {
                note("FEL curves approximate the enhancement layer in the native player. Starting or seeking may take longer.")
            }
            if features.hasDualLayer {
                note("Dual layer combines both video layers on supported titles. It can affect performance, AirPlay and Picture in Picture.")
            }
        }
        if features.hasStills {
            #if os(tvOS)
            choice("On-demand scrub previews", options: [("off", String(localized: "Off")), ("on", String(localized: "On"))],
                   selection: Binding(get: { previews ? "on" : "off" }, set: { previews = $0 == "on" }))
            #else
            Toggle("On-demand scrub previews", isOn: $previews)
            #endif
            note("Fill missing previews from the local playback cache while you scrub, including Dolby Vision Profile 5 and 10.0. These images stay on this device.")
        }
        if let title = features.audioTitle {
            choice(title, options: [(VortXAetherFeatures.automaticLayout, String(localized: "Auto")),
                                    ("off", String(localized: "Off"))] + VortXAetherFeatures.layouts.map { ($0, $0) },
                   selection: $layout)
            note("Auto checks speaker positions at playback start. If your output doesn’t report a supported layout, standard audio plays. Choose a layout to override Auto.")
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            #if os(tvOS)
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #else
            .font(.caption).foregroundStyle(.secondary)
            #endif
    }

    @ViewBuilder private func choice(_ label: String, options: [(String, String)],
                                     selection: Binding<String>) -> some View {
        let safe = Binding<String>(
            get: { options.contains { $0.0 == selection.wrappedValue } ? selection.wrappedValue : "off" },
            set: { selection.wrappedValue = $0 })
        #if os(tvOS)
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(label).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(options, id: \.0) { item in
                        Button(item.1) { safe.wrappedValue = item.0 }
                            .buttonStyle(ChipButtonStyle(selected: safe.wrappedValue == item.0))
                    }
                }
                .padding(.vertical, Theme.Space.sm)
            }
        }
        #else
        Picker(label, selection: safe) {
            ForEach(options, id: \.0) { item in Text(item.1).tag(item.0) }
        }
        #endif
    }
}
#endif
