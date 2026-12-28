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
                #if os(macOS)
                require(note?.contains("Mac") == true && note?.contains("all saved servers") == true &&
                        note?.contains("server limits") == true,
                        "explain the Mac saved-set restriction before editing or saving")
                #endif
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
        require(screen.contains("Saved connection limit") && screen.contains("1–100") &&
                screen.contains("other devices"), "saved server caps and practical per-device adjustment advice")
        require(screen.contains("Text(UsenetProviderCopy.intro)"), "the provider screen shows the build's description")
        let list = screen.components(separatedBy: "private var serverList: some View").last?
            .components(separatedBy: "private func serverCard(").first ?? ""
        let editor = screen.components(separatedBy: "Picker(\"Server use\"").last ?? ""
        require(list.contains("UsenetProviderCopy.restrictionNote(")
                && list.contains("$0.enabled && $0.usage != .unmetered"),
                "the list warns about every enabled restriction even with a working primary")
        require(editor.contains("usage != .unmetered") && editor.contains("UsenetProviderCopy.restrictionNote("),
                "the editor warns before saving a restricted role")
        let gate = read("app/SourcesShared/VortxNativeServer.swift")
            .components(separatedBy: "static func permitsLimits(").last?
            .components(separatedBy: "static let protectedSession:").first ?? ""
        require(screen.contains("VortxNativeServer.permitsLimits(VortxNativeServer.limitsViewer(ownerCapture), servers: servers)") &&
                gate.contains("guard let viewer, RemoteConfig.protectedUsenetGate != nil else { return false }") &&
                gate.contains("guard let launch else { return false }") &&
                gate.contains("launch.required == requiredFeatures(servers) && launch.fingerprint == fingerprint(viewer, servers: servers)"),
                "a remote flag alone never suppresses the saved-server warning")
        require(settings.contains("if let note = UsenetProviderCopy.settingsNote"),
                "Apple TV Settings shows the build's note under the usenet provider link")

        let repair = read("app/SourcesiOS/UsenetRepairView.swift")
        let form = repair.components(separatedBy: "Text(\"Repair a local download\")").last ?? ""
        let beforeFiles = form.components(separatedBy: "Button(original == nil").first ?? ""
        require(beforeFiles.contains("grant.descriptors ? UsenetDownloadRepair.fileRequirements : UsenetDownloadRepair.requirements") &&
                repair.contains("Text(UsenetRepairAccess.protectedNote)"),
                "the file limits precede the picker and the current protected launch is explained")
        require(list.contains("UsenetRepairToggle(capture: ownerCapture,") && repair.contains("access.mayExplain(capture)"),
                "incompatible launches have a reason even when the saved list has a backup")
        require(list.contains("UsenetRepairToggle(capture: ownerCapture, ready: repairReady)") &&
                screen.contains("repairReady = UsenetRepairAccess.eligibleServers(stored) != nil") &&
                repair.contains("let servers = UsenetRepairAccess.eligibleServers(saved)") &&
                repair.contains("public hostname") && repair.contains("public IPv4"),
                "both screens share the complete eligibility check and explain unsupported local addresses")
        require(repair.contains("choose(parity: false)") && repair.contains("choose(parity: true)") &&
                repair.contains("guard active, work == nil,") && repair.contains("guard active, let saved ="),
                "both local file pickers must revalidate the permission and the complete saved set")

        require(repair.contains("allowsMultipleSelection: choosingParity && verifiedFile == nil && grant.volumes") &&
                repair.contains("approved.volumes = support.volumes") && repair.contains("volumes: grant.volumes") &&
                beforeFiles.contains("UsenetDownloadRepair.volumeRequirements"),
                "only a probed PAR2 picker admits complete sets and discloses their shared limit")
        if failures > 0 {
            print("\(failures) failure(s)")
            exit(1)
        }
        print("All usenet provider copy checks passed")
    }
}
