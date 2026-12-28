import SwiftUI

/// Both controls belong to the viewer who opened Settings, even if another account reuses the profile ID.
struct AutoSkipKindToggles: View {
    private let core: CoreBridge
    private let target: PlaybackMutationTarget
    private let profile: UUID
    @AppStorage private var intro: Bool
    @AppStorage private var recap: Bool

    init?(core: CoreBridge) {
        let target = core.captureNativePlaybackTarget()
        guard let profile = PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) else { return nil }
        self.core = core
        self.target = target
        self.profile = profile
        _intro = AppStorage(wrappedValue: true, AutoSkipKinds.introKey(profile))
        _recap = AppStorage(wrappedValue: true, AutoSkipKinds.recapKey(profile))
    }

    private func owned(_ setting: Binding<Bool>) -> Binding<Bool> {
        Binding(get: {
            guard PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile else { return true }
            return setting.wrappedValue
        }, set: { value in
            guard PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile else { return }
            setting.wrappedValue = value
        })
    }

    var body: some View {
        Toggle("Auto-skip intros", isOn: owned($intro))
        Toggle("Auto-skip recaps", isOn: owned($recap))
    }
}

/// This preference is available even when the viewer has turned all countdowns off.
struct IntroPromptControl: View {
    private let core: CoreBridge
    private let target: PlaybackMutationTarget
    private let profile: UUID
    @AppStorage private var storedOffset: Int
    @State private var confirmForget = false

    init?(core: CoreBridge) {
        let target = core.captureNativePlaybackTarget()
        guard let profile = PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) else { return nil }
        self.core = core
        self.target = target
        self.profile = profile
        _storedOffset = AppStorage(wrappedValue: 0, IntroPromptTiming.key(profile))
    }

    private var offset: Binding<Int> {
        Binding(get: {
            guard PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile else { return 0 }
            return IntroPromptTiming.bounded(storedOffset)
        }, set: { seconds in
            guard PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile else { return }
            storedOffset = IntroPromptTiming.bounded(seconds)
        })
    }

    var body: some View {
        let seconds = offset.wrappedValue
        let value = IntroPromptTiming.label(seconds)
        VStack(alignment: .leading, spacing: 8) {
            #if os(tvOS)
            Text("Skip Intro button timing")
                .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            HStack(spacing: Theme.Space.md) {
                Button("Earlier") { offset.wrappedValue -= 1 }
                    .disabled(seconds == IntroPromptTiming.range.lowerBound)
                    .accessibilityLabel("Show Skip Intro one second earlier")
                    .accessibilityValue(value)
                Text(value).monospacedDigit().foregroundStyle(Theme.Palette.textPrimary)
                Button("Later") { offset.wrappedValue += 1 }
                    .disabled(seconds == IntroPromptTiming.range.upperBound)
                    .accessibilityLabel("Show Skip Intro one second later")
                    .accessibilityValue(value)
                reset
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .focusSection()
            #else
            Stepper(value: offset, in: IntroPromptTiming.range) {
                VStack(alignment: .leading) {
                    Text("Skip Intro button timing")
                    Text(value).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel("Skip Intro button timing")
            .accessibilityValue(value)
            reset.buttonStyle(.borderless)
            #endif
            VStack(alignment: .leading, spacing: 4) {
                Text(IntroPromptTiming.example(seconds))
                Text("Automatic skips and their countdowns keep the same timing.")
                Text("Choose Skip preferences in Player Settings to override these defaults for a series or film.")
            }
            #if os(tvOS)
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #else
            .font(.caption).foregroundStyle(.secondary)
            #endif
            Button("Forget title skip preferences") {
                guard PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile else { return }
                confirmForget = true
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle(selected: false))
            #else
            .buttonStyle(.borderless)
            #endif
            .confirmationDialog("Forget skip preferences for all titles?", isPresented: $confirmForget,
                                titleVisibility: .visible) {
                Button("Forget", role: .destructive) {
                    guard PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile,
                          let owner = UserDefaults.standard.string(forKey: DevicePlaybackMemory.ownerKey) else { return }
                    TitleSkipRules.forget(profile: profile, owner: owner)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This clears only this profile’s title choices on this device. Your defaults stay the same.")
            }
        }
    }

    private var reset: some View {
        Button("Reset intro timing") { offset.wrappedValue = 0 }
            .disabled(offset.wrappedValue == 0)
    }
}
