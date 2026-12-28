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
