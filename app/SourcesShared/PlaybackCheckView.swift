import AVFoundation
import SwiftUI
import VideoToolbox

extension Binding where Value: Equatable {
    /// A manual choice is authoritative, even when a later tap happens to return to our suggestion.
    @MainActor func manualPlaybackEdit(_ option: PlaybackCheck.Option) -> Binding<Value> {
        Binding(get: { wrappedValue }, set: { value in
            guard value != wrappedValue else { return }
            PlaybackCheck.manualEdit(option)
            wrappedValue = value
        })
    }
}

/// Device settings affect every viewer. Only a settled, unlocked adult owner may
/// review them here. Recheck the original native session and profile selection on every tap.
private struct PlaybackCheckViewer: Hashable {
    let target: PlaybackMutationTarget
    let selection: UInt64
    let account: UUID
    let profile: UUID

    @MainActor static var current: Self? {
        let profiles = ProfileStore.shared
        let sync = VortXSyncManager.shared
        let core = CoreBridge.shared
        let target = core.captureNativePlaybackTarget()
        guard case .native(let binding?) = target, case .account(let account) = binding.credential.scope,
              sync.accountRestoreState == .ready, !sync.accountSignInAgainRequired,
              profiles.active?.isOwner == true, profiles.nativeProfileError == nil,
              core.isUnrestrictedActiveAdult(target),
              let profile = PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) else { return nil }
        return Self(target: target, selection: ContinueWatchingPreferences.selectionEpoch, account: account, profile: profile)
    }
}

struct PlaybackCheckView: View {
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Device playback check")
                    .font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                if let viewer = PlaybackCheckViewer.current {
                    PlaybackCheckPanel(viewer: viewer).id(viewer)
                } else {
                    Text("Open the signed-in owner profile after it finishes loading to check playback or undo changes.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
            }
            .frame(maxWidth: 1000, alignment: .leading)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            #if os(macOS)
            .padding(.top, Theme.Space.xl)
            #endif
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }
}

private struct PlaybackCheckPanel: View {
    @MainActor private final class Visibility { var active = false }
    @Environment(\.scenePhase) private var phase
    @Environment(\.engineObservationActive) private var visible
    @State private var visibility: Visibility
    @AccessibilityFocusState private var resultFocused: Bool
    @FocusState private var runFocused: Bool
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var check: PlaybackCheck
    @State private var report: PlaybackCheckReport?
    @State private var preview: PlaybackCheck.Preview?
    @State private var selected = Set<PlaybackCheck.Option>()
    @State private var result: String?

    init(viewer: PlaybackCheckViewer) {
        let admission = Visibility()
        _visibility = State(initialValue: admission)
        _check = State(initialValue: PlaybackCheck(account: viewer.account, profile: viewer.profile) {
            admission.active && PlaybackCheckViewer.current == viewer && !FullscreenPlaybackGate.shared.playerActive
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("Check the current output, system capabilities and any available playback summary on this device. This plays nothing and sends nothing.")
                .foregroundStyle(Theme.Palette.textSecondary)
            Button { run(preferLight: false) } label: {
                Label(report == nil ? "Run playback check" : "Check again", systemImage: "waveform.path.ecg")
                    .checkAction()
            }
            .vortxCardButton()
            .focused($runFocused)
            if let result {
                Text(result).font(.headline)
                    .accessibilityFocused($resultFocused)
                    .id(result)
                    .onAppear { resultFocused = true }
            }
            if let preview, !preview.undo.isEmpty {
                undoSection(preview)
            }
            if let report, let preview {
                report.details
                if !profiles.profiles.isEmpty && !profiles.profiles.contains(where: { $0.pin != nil }) {
                    PlaybackCheckRecent(check: check).id(report.id)
                }
                recommendations(report, preview)
            }
            PlaybackCheckLocalFiles(check: check)
        }
        .onAppear { updateVisibility(visible && phase == .active) }
        .onValueChange(of: visible && phase == .active) { updateVisibility($0) }
        .onDisappear { updateVisibility(false) }
    }

    private func updateVisibility(_ active: Bool) {
        visibility.active = active
        result = nil
        refreshUndo()
    }

    private func run(preferLight: Bool) {
        guard check.isCurrent() else { return }
        let next = PlaybackCheckReport(preferLight: preferLight)
        guard let plan = check.preview(next.conditions) else {
            refreshUndo()
            result = String(localized: "Playback settings are unavailable for this profile or device.")
            return
        }
        report = next
        preview = plan
        selected.removeAll()
        result = nil
    }

    private func refreshUndo() {
        selected.removeAll()
        report = nil
        // The undo receipt is available without collecting another device report.
        preview = check.preview()
    }

    @ViewBuilder private func undoSection(_ plan: PlaybackCheck.Preview) -> some View {
        Text("Undo playback changes").font(.headline).accessibilityAddTraits(.isHeader)
        Text("Only settings that still match the changes below will be restored. Later edits are kept.")
            .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
        ForEach(plan.undo) { edit in
            changeLine(edit, reversing: true)
        }
        Button {
            let restored = check.restore(plan)
            refreshUndo()
            runFocused = true
            result = restored ? String(localized: "Previous playback settings restored.")
                : String(localized: "The saved changes are no longer current. Review the remaining settings.")
        } label: {
            Label("Restore previous settings", systemImage: "arrow.uturn.backward").checkAction()
        }
        .vortxCardButton()
    }

    @ViewBuilder private func recommendations(_ facts: PlaybackCheckReport, _ plan: PlaybackCheck.Preview) -> some View {
        Text("Recommendations").font(.headline).accessibilityAddTraits(.isHeader)
        Text(facts.reason).foregroundStyle(Theme.Palette.textSecondary)
        if !facts.conditions.suggestLighter {
            Button { run(preferLight: true) } label: {
                Label("Show lighter playback options", systemImage: "leaf").checkAction()
            }
            .vortxCardButton()
        } else if plan.choices.isEmpty {
            Text("No further changes are available for these settings.")
        } else {
            Text("Select changes for the next playback. They affect all profiles on this device. Return here to undo them, even after restarting the app.")
                .font(.subheadline)
            ForEach(plan.choices) { edit in
                let chosen = selected.contains(edit.option)
                Button {
                    guard check.isCurrent(), preview == plan else { return }
                    if chosen { selected.remove(edit.option) } else { selected.insert(edit.option) }
                } label: {
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: chosen ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            changeLine(edit, reversing: false)
                            Text(edit.option == .scaling
                                 ? "The VortX Player uses less GPU processing. Enlarged video may look softer."
                                 : "Skip on-device text recognition. Image subtitles may become unavailable during Dolby Vision playback. Keep it on if you need them.")
                                .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .checkAction()
                }
                .vortxCardButton()
                .accessibilityElement(children: .combine)
                .accessibilityValue(chosen ? "Selected" : "Not selected")
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
            if !selected.isEmpty {
                let selection = selected
                Button {
                    guard preview == plan, selected == selection else { return }
                    let current = PlaybackCheckReport.conditions(preferLight: facts.conditions.preferLight)
                    let applied = check.apply(selection, from: plan, current: current)
                    refreshUndo()
                    runFocused = true
                    result = applied ? String(localized: "Selected changes saved for the next playback.")
                        : String(localized: "Couldn’t apply every change. Review any saved changes and run the check again.")
                } label: {
                    Label("Apply selected changes", systemImage: "checkmark").checkAction()
                }
                .vortxCardButton()
            }
        }
    }

    private func changeLine(_ edit: PlaybackCheck.Edit, reversing: Bool) -> some View {
        let scaling = edit.option == .scaling
        let previous: String
        switch edit.before {
        case .automatic: previous = scaling ? String(localized: "Standard (default)") : String(localized: "On (default)")
        case .enabled: previous = String(localized: "On")
        case .standard: previous = String(localized: "Standard")
        case .highQuality: previous = String(localized: "High Quality")
        case .anime4k: previous = "Anime4K"
        }
        let applied = scaling ? String(localized: "Performance") : String(localized: "Off")
        let from = reversing ? applied : previous
        let to = reversing ? previous : applied
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(scaling ? "Video upscaling" : "Recognize image subtitles").font(.body.weight(.semibold))
            Text("From \(from) to \(to)").font(.subheadline)
        }
        .accessibilityElement(children: .combine)
    }
}

extension View {
    fileprivate func checkAction() -> some View {
        self.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .multilineTextAlignment(.leading)
            .padding(Theme.Space.sm)
            .vortxSettingsCard()
    }
}

@MainActor private struct PlaybackCheckReport {
    let id = UUID()
    let conditions: PlaybackCheck.Conditions
    let output: [PlaybackInfo.Row]
    let engine: String
    let audio: AudioOutputMode
    let hdr: Bool
    let decoders: String

    init(preferLight: Bool) {
        conditions = Self.conditions(preferLight: preferLight)
        output = PlaybackInfo.sections(ApplePlaybackOutput.rows()).flatMap(\.rows)
        engine = String(localized: String.LocalizationValue(PlayerEngineRouter.currentOverride.label))
        audio = AudioOutputMode.current
        hdr = AVPlayer.eligibleForHDRPlayback
        let codecs: [(CMVideoCodecType, String)] = [
            (kCMVideoCodecType_H264, "H.264"), (kCMVideoCodecType_HEVC, "HEVC"),
            (kCMVideoCodecType_VP9, "VP9"), (kCMVideoCodecType_AV1, "AV1")
        ]
        decoders = codecs.compactMap { VTIsHardwareDecodeSupported($0.0) ? $0.1 : nil }.joined(separator: " · ")
    }

    static func conditions(preferLight: Bool) -> PlaybackCheck.Conditions {
        let process = ProcessInfo.processInfo
        let player = PlayerEngineRouter.currentOverride
        return .init(constrained: PerformanceMode.isConstrainedDevice,
                     lowPower: process.isLowPowerModeEnabled,
                     hot: process.thermalState == .serious || process.thermalState == .critical,
                     preferLight: preferLight, mayUseRecognition: player == .auto || player == .avfoundation)
    }

    private var outputAdvice: String {
        guard !output.isEmpty else {
            return String(localized: "Select an audio output in system settings, then check again.")
        }
        switch audio {
        case .passthrough:
            return String(localized: "Passthrough is a preference. The receiver may get decoded audio instead. Check Delivery in Playback info before assuming a surround format reached it.")
        case .surround:
            return String(localized: "A surround preference can’t confirm the speaker layout. If you hear silence or missing dialogue, check the output in Playback info and try Auto in Audio output.")
        case .stereo:
            return String(localized: "Stereo requests a two-channel mix. If you expected surround, compare the current route with Playback info before changing Audio output.")
        case .auto:
            return String(localized: "System output can differ from the route used by a player. If sound is missing, check the selected output and compare it with Playback info during a video.")
        }
    }

    var reason: String {
        if conditions.hot { return String(localized: "The system reported high thermal pressure. Reducing video or subtitle processing may help while the device cools.") }
        if conditions.lowPower { return String(localized: "Low Power Mode is on. Reducing processing may save energy.") }
        if conditions.constrained { return String(localized: "This device meets the app’s low-memory threshold. Lighter processing may help playback stay responsive.") }
        if conditions.preferLight { return String(localized: "These options trade some picture detail or subtitle availability for less processing.") }
        return String(localized: "No low-power, high-temperature or low-memory signal suggests a change. Keep your settings unless you want less processing.")
    }

    @ViewBuilder var details: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("At the time of this check").font(.headline).accessibilityAddTraits(.isHeader)
            LabeledContent("Player preference", value: engine)
            LabeledContent("Audio preference", value: String(localized: String.LocalizationValue(audio.label)))
            if output.isEmpty { Text("The system didn’t report a current audio route.") }
            ForEach(output) { row in
                LabeledContent { Text(row.value) } label: { Text(row.label) }
            }
            Text(outputAdvice)
                .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
        }
        .padding(Theme.Space.sm)
        .vortxSettingsCard()
        #if os(tvOS)
        .focusable()
        #endif
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("System capabilities").font(.headline).accessibilityAddTraits(.isHeader)
            Text(hdr ? "AVPlayer reports an eligible HDR display path." : "AVPlayer doesn’t currently report an eligible HDR display path. Check the selected display and its HDR settings.")
            Text("Hardware decoding reported").font(.subheadline.weight(.semibold))
            Text(decoders.isEmpty ? String(localized: "None of the checked codecs") : decoders)
            Text("Checked H.264, HEVC, VP9 and AV1. A decoder listing doesn’t confirm a particular file, HDR mode, resolution or sound format. Software playback may still work.")
                .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
        }
        .padding(Theme.Space.sm)
        .vortxSettingsCard()
        #if os(tvOS)
        .focusable()
        #endif
    }
}

/// Retain only a transient result. Never show the device-wide summary while a
/// protected profile is present, or keep it visible beyond its existing lifetime.
private struct PlaybackCheckRecent: View {
    let check: PlaybackCheck
    @State private var message: String?

    private var permitted: Bool {
        let profiles = ProfileStore.shared.profiles
        return check.isCurrent() && !profiles.isEmpty && !profiles.contains { $0.pin != nil }
    }

    var body: some View {
        VStack(alignment: .leading) {
            if let message {
                Text(message).font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
            }
        }
        .task {
            guard !Task.isCancelled, permitted else { return }
            let snapshot = await RecentPlayback.shared.read()
            guard !Task.isCancelled, permitted else { return }
            guard let snapshot, snapshot.expires > Date() else {
                message = String(localized: "No playback summary from the last 24 hours.")
                return
            }
            if snapshot.value.failures > 0 {
                message = String(localized: "The most recent session on this device reported a player error. Try a known local file to help separate file problems from connection problems.")
            } else if snapshot.value.first != nil {
                message = String(localized: "The last session on this device reached playback. That result applies only to that session.")
            } else {
                message = String(localized: "The last session on this device didn’t confirm a playback start.")
            }
            do { try await Task.sleep(for: .seconds(max(0, snapshot.expires.timeIntervalSinceNow))) }
            catch { return }
            message = nil
        }
    }
}
