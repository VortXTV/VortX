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

    private static let deviceDescription = "Add your own usenet provider servers to play NZB sources on this device, streamed straight from your providers. Enabled servers are tried in list order, and each one can supply the articles the others lack."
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
}
