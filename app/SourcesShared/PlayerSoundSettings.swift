import SwiftUI

private enum PlayerPreviewSoundKey: EnvironmentKey {
    static let defaultValue: PlayerSoundProfile? = nil
}

extension EnvironmentValues {
    var playerPreviewSound: PlayerSoundProfile? {
        get { self[PlayerPreviewSoundKey.self] }
        set { self[PlayerPreviewSoundKey.self] = newValue }
    }
}

/// Capture the owner on presentation. A sheet from a retired profile cannot
/// follow a new viewer or overwrite an edit made from another window.
struct PlayerSoundSettingsLink: View {
    let core: CoreBridge
    @State private var editor: PlayerSoundProfile?

    var body: some View {
        let target = PlaybackMutationTarget.capture(core: core)
        if let profile = PlayerSoundProfile(viewer: target, core: core), profile.canEdit {
            Button {
                guard profile.current, !core.playerActive else { return }
                editor = profile
            } label: {
                Label("Night sound and volume limit", systemImage: "moon.stars")
            }
            .disabled(core.playerActive)
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle())
            #endif
            .sheet(isPresented: Binding(get: { editor != nil }, set: { if !$0 { editor = nil } })) {
                if let editor { PlayerSoundEditor(profile: editor, core: core) }
            }
        }
    }
}

private struct PlayerSoundEditor: View {
    let profile: PlayerSoundProfile
    let core: CoreBridge
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var draft: PlayerSoundPreferences
    @State private var failed = false

    init(profile: PlayerSoundProfile, core: CoreBridge) {
        self.profile = profile
        self.core = core
        _draft = State(initialValue: profile.preferences)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Night sound and volume limit").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                if profile.current, profiles.active?.isKids == false, !core.playerActive {
                    Text("For this profile on this device. Night reduces loud peaks in VortX Player on decoded audio. A manual preset takes priority for this title.")
                    Toggle("Schedule Night", isOn: $draft.enabled).toggleStyle(.switch)
                    if draft.enabled {
                        time(String(localized: "Starts"), value: $draft.start)
                        time(String(localized: "Ends"), value: $draft.end)
                        if draft.start == draft.end {
                            Text("Choose different times to start Night.").font(.headline)
                        } else if draft.start > draft.end {
                            Text("Local time, ending the next day.")
                        } else {
                            Text("Local time, ending the same day.")
                        }
                    }
                    Divider()
                    Picker("Player volume limit", selection: $draft.ceiling) {
                        ForEach(PlayerSoundPreferences.ceilings, id: \.self) { value in
                            Text(verbatim: "\(value)%").tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                    Text("Caps player volume at all times. Device volume and receiver-controlled bitstreams are separate.")
                    #if os(macOS)
                    if draft.ceiling > 100 {
                        Text("Above 100% only allows a manual boost for one video. Louder audio may distort.")
                    }
                    #endif
                    if failed { Text("Couldn’t save sound settings. Reopen this page and try again.") }
                    HStack(spacing: Theme.Space.md) {
                        Button("Cancel") { dismiss() }
                            .buttonStyle(ChipButtonStyle())
                        Button("Save") {
                            guard !core.playerActive, profile.save(draft) else { failed = true; return }
                            dismiss()
                        }
                        .buttonStyle(ChipButtonStyle(selected: true))
                        .disabled(draft.enabled && draft.start == draft.end)
                    }
                } else {
                    Text("Close this page and reopen it after playback with the current profile.")
                    Button("Done") { dismiss() }.buttonStyle(ChipButtonStyle())
                }
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .tint(Theme.Palette.accent)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .accessibilityAction(.escape) { dismiss() }
        #if os(tvOS)
        .onExitCommand { dismiss() }
        #elseif os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    /// Pick clock components directly, independent of today's daylight-saving gaps.
    private func time(_ label: String, value: Binding<Int>) -> some View {
        HStack {
            Text(label)
            Spacer()
            Picker("Hour", selection: Binding(get: { value.wrappedValue / 60 },
                    set: { value.wrappedValue = $0 * 60 + value.wrappedValue % 60 })) {
                ForEach(0..<24, id: \.self) { hour in
                    Text(verbatim: String(format: "%02d", hour)).tag(hour)
                }
            }
            .labelsHidden()
            .accessibilityLabel(label + " · " + String(localized: "Hour"))
            Text(verbatim: ":").accessibilityHidden(true)
            Picker("Minute", selection: Binding(get: { value.wrappedValue % 60 },
                    set: { value.wrappedValue = value.wrappedValue / 60 * 60 + $0 })) {
                ForEach(0..<60, id: \.self) { minute in
                    Text(verbatim: String(format: "%02d", minute)).tag(minute)
                }
            }
            .labelsHidden()
            .accessibilityLabel(label + " · " + String(localized: "Minute"))
        }
        .pickerStyle(.menu)
        #if os(tvOS)
        .focusSection()
        #endif
    }
}

/// Sleep to the next local minute. The view owns cancellation and a scene change
/// immediately recomputes the window, even when suspended across both boundaries.
enum PlayerSoundClock {
    static let routeChanged = Notification.Name("VortX.playerSound.routeChanged")
}

extension View {
    func playerSoundClock(phase: ScenePhase, refresh: @escaping @MainActor () -> Void) -> some View {
        self.task(id: phase) { @MainActor in
            while !Task.isCancelled {
                refresh()
                let now = Date().timeIntervalSince1970
                let delay = 60 - now.truncatingRemainder(dividingBy: 60)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PlayerSoundClock.routeChanged)
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)) { _ in refresh() }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
        #else
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
    }
}
