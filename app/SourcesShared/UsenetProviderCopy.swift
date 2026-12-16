import Foundation

/// What the usenet provider screen and its Settings link say about this build. VortX Lite compiles no
/// streaming server (`VORTX_NO_EMBEDDED_SERVER`), so it cannot stream from the viewer's own usenet servers and
/// plays usenet through TorBox only (`UsenetLocalResolver` is compiled out there). The full apps stream NZB
/// sources straight from the servers saved on the device.
enum UsenetProviderCopy {
    static var playsOnDevice: Bool {
        #if VORTX_NO_EMBEDDED_SERVER
        return false
        #else
        return true
        #endif
    }

    /// The note for VortX Lite, where saved servers are never used for playback.
    static let liteNote = "VortX Lite plays usenet through TorBox only. It cannot stream from your own usenet servers, so servers saved here are not used for playback on this device. Add a TorBox key under Debrid services to play NZB sources."

    private static let deviceDescription = "Add your own usenet provider servers to play NZB sources on this device, streamed straight from your providers."
    private static let loginStorage = "Your logins stay on this device in the keychain and are never included in backups or synced."
    private static let debridSeparation = "This is separate from debrid; you can use either or both."

    /// The provider screen's description for this build.
    static var intro: String { intro(playsOnDevice: playsOnDevice) }

    static func intro(playsOnDevice: Bool) -> String {
        playsOnDevice
            ? "\(deviceDescription) \(loginStorage) \(debridSeparation)"
            : "\(liteNote) \(loginStorage)"
    }

    /// The line under the Settings link, or nil where the device streams usenet itself.
    static var settingsNote: String? { playsOnDevice ? nil : liteNote }

    static func restrictionNote(canRequestLimits: Bool, active: Bool) -> String? {
        guard playsOnDevice else { return nil }
        if canRequestLimits {
            return "If your player cannot enforce every enabled server role, it pauses playback from all saved servers. Turn off restricted servers to use just your unmetered primaries."
        }
        #if os(macOS)
        return active
            ? "Mac cannot apply saved server limits, so playback is paused for all saved servers, including unmetered primaries. To resume, disable every backup, metered and blocked server. Your logins stay saved."
            : "Mac cannot apply saved server limits, so enabling a backup, metered or blocked server pauses playback from all saved servers, including unmetered primaries."
        #else
        return active
            ? "Saved Usenet playback is paused. Turn off all backup, metered and blocked servers to use your unmetered primaries. Your logins stay saved."
            : "On this device, enabling a backup, metered or blocked server pauses playback from all saved servers, including your primaries."
        #endif
    }
}
