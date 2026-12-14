// Standalone copy and source-boundary checks for the usenet provider screen.
// From the repository root, compile together with app/SourcesShared/UsenetProviderCopy.swift, once as is (the
// full apps) and once with -D VORTX_NO_EMBEDDED_SERVER (VortX Lite). The optional first executable argument is
// the repository root for the source-boundary checks.
import Foundation

@main
private enum UsenetProviderCopyTests {
    static func main() {
        var failures = 0
        func require(_ condition: @autoclosure () -> Bool, _ message: String) {
            if condition() {
                print("PASS  \(message)")
            } else {
                failures += 1
                print("FAIL  \(message)")
            }
        }

        #if VORTX_NO_EMBEDDED_SERVER
        require(!UsenetProviderCopy.playsOnDevice, "Lite does not stream usenet from the device")
        require(UsenetProviderCopy.intro.contains("TorBox only"), "the Lite screen says usenet plays through TorBox only")
        require(!UsenetProviderCopy.intro.contains("play NZB sources on this device"),
                "the Lite screen never promises on-device usenet playback")
        require(UsenetProviderCopy.settingsNote?.contains("TorBox only") == true,
                "the Lite Settings link carries the TorBox-only note")
        #else
        require(UsenetProviderCopy.playsOnDevice, "the full apps stream usenet from the device")
        require(UsenetProviderCopy.intro.contains("play NZB sources on this device"),
                "the full screen keeps its on-device description")
        require(!UsenetProviderCopy.intro.contains("TorBox only"), "the full screen has no Lite note")
        require(UsenetProviderCopy.settingsNote == nil, "the full Settings link has no Lite note")
        #endif
        require(UsenetProviderCopy.intro(playsOnDevice: false).contains("never included in backups or synced"),
                "the Lite screen still says where logins are kept")
        require(UsenetProviderCopy.intro(playsOnDevice: true).contains("never included in backups or synced"),
                "the full screen still says where logins are kept")
        for active in [false, true] {
            let negotiable = UsenetProviderCopy.restrictionNote(canRequestLimits: true, active: active)
            if UsenetProviderCopy.playsOnDevice {
                require(negotiable?.contains("If your player cannot") == true,
                        "a request to use limits still needs the player to support each role")
            } else {
                require(negotiable == nil, "Lite cannot negotiate saved roles")
            }
            let note = UsenetProviderCopy.restrictionNote(canRequestLimits: false, active: active)
            if UsenetProviderCopy.playsOnDevice {
                require(note?.contains(active ? "playback is paused" : "enabling") == true,
                        "the warning distinguishes an active restriction from a saved, disabled one")
                require(note?.contains("primaries") == true, "the warning names the effect on primaries")
            } else {
                require(note == nil, "Lite never suggests switching off a backup to enable saved playback")
            }
        }

        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath)
        func read(_ path: String) -> String {
            guard let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) else {
                FileHandle.standardError.write(Data("FAIL  read \(path)\n".utf8))
                exit(1)
            }
            return text
        }
        let screen = read("app/SourcesShared/UsenetProvider.swift")
        let settings = read("app/SourcesTV/SettingsView.swift")
        require(screen.contains("Text(UsenetProviderCopy.intro)"), "the provider screen shows the build's description")
        let list = screen.components(separatedBy: "private var serverList: some View").last?
            .components(separatedBy: "private func serverCard(").first ?? ""
        let editor = screen.components(separatedBy: "Picker(\"Server use\"").last ?? ""
        require(list.contains("UsenetProviderCopy.restrictionNote(")
                && list.contains("$0.enabled && $0.usage != .unmetered"),
                "the list warns about every enabled restriction even with a working primary")
        require(editor.contains("usage != .unmetered") && editor.contains("UsenetProviderCopy.restrictionNote("),
                "the editor warns before saving a restricted role")
        require(screen.contains("UsenetLocalResolver.usesProtectedControl && RemoteConfig.protectedUsenetGate != nil"),
                "a remote flag alone never suppresses the saved-server warning")
        require(settings.contains("if let note = UsenetProviderCopy.settingsNote"),
                "Apple TV Settings shows the build's note under the usenet provider link")

        if failures > 0 {
            print("\(failures) failure(s)")
            exit(1)
        }
        print("All usenet provider copy checks passed")
    }
}
