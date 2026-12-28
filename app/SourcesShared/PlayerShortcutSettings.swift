import SwiftUI

extension PlayerShortcutVisit {
    @MainActor static var current: Self? {
        guard PlayerActionSettings.canEdit, let selection = LegacyWatchOwnership.captureApplicationEpoch(),
              let viewer = ProfileStore.shared.sourceBadgeViewer,
              LegacyWatchOwnership.applicationEpochIsCurrent(selection) else { return nil }
        return Self(key: viewer.key, owner: viewer.epoch, selection: selection)
    }
}

extension PlayerShortcutKey {
    var title: String {
        switch self {
        case .remotePlayPause: String(localized: "Remote Play/Pause")
        case .remoteLeft: String(localized: "Remote Left")
        case .remoteRight: String(localized: "Remote Right")
        case .space: String(localized: "Space")
        case .left: String(localized: "Left arrow")
        case .right: String(localized: "Right arrow")
        case .up: String(localized: "Up arrow")
        case .down: String(localized: "Down arrow")
        case .slower: String(localized: "Left bracket [")
        case .faster: String(localized: "Right bracket ]")
        default: rawValue.uppercased()
        }
    }
}

extension PlayerKeyboardAction {
    var shortcutTitle: String {
        switch self {
        case .playPause: String(localized: "Play or pause")
        case .seekBackward: String(localized: "Seek backward")
        case .seekForward: String(localized: "Seek forward")
        case .volumeUp: String(localized: "Volume up")
        case .volumeDown: String(localized: "Volume down")
        case .mute: String(localized: "Mute or unmute")
        case .subtitles: String(localized: "Toggle preferred subtitles")
        case .fullScreen: String(localized: "Toggle full screen")
        case .previousEpisode: String(localized: "Previous episode")
        case .nextEpisode: String(localized: "Next episode")
        case .skipSegment: String(localized: "Skip segment")
        case .audioMenu: String(localized: "Audio menu")
        case .subtitleMenu: String(localized: "Subtitle menu")
        case .playbackInfo: String(localized: "Playback info")
        case .cycleAspect: String(localized: "Cycle aspect ratio")
        case .slower: String(localized: "Decrease playback speed")
        case .faster: String(localized: "Increase playback speed")
        case .back: String(localized: "Back")
        }
    }
}

enum PlayerShortcutHelp {
    static var title: String {
        #if os(tvOS)
        String(localized: "Remote and keyboard shortcuts")
        #else
        String(localized: "Keyboard shortcuts")
        #endif
    }

    /// The stock help remains compact. Once customized, derive every line from the same pairs as the editor.
    static func lines(_ layout: PlayerShortcutLayout) -> [String] {
        let none = String(localized: "None")
        let hold = String(localized: "Long press")
        var lines: [String] = []
        let keys = layout.device.keys
        let changed = keys.filter { layout.overrides[$0] != nil }
        for key in changed + keys.filter({ layout.overrides[$0] == nil }) {
            let pair = layout.pair(key)
            if layout.device == .legacyPhone && pair.short == nil && pair.long == nil { continue }
            let short = pair.short?.shortcutTitle ?? none
            let suffix = pair.long.map { " · " + hold + " · " + $0.shortcutTitle } ?? ""
            lines.append(key.title + " · " + short + suffix)
        }
        if layout.device != .legacyPhone { lines.append(String(localized: "Esc · Back")) }
        if layout.device == .mac { lines.append(String(localized: "Control–Command–F · Toggle full screen")) }
        return lines
    }
}

struct PlayerShortcutSettings: View {
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared

    var body: some View {
        Group {
            if let visit = PlayerShortcutVisit.current {
                PlayerShortcutEditor(visit: visit).id(visit)
            } else {
                Text("Open an unlocked adult profile to customize shortcuts.")
                    .multilineTextAlignment(.center).padding()
            }
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }
}

private struct PlayerShortcutEditor: View {
    let visit: PlayerShortcutVisit
    @State private var saved: PlayerShortcutLayout
    @State private var draft: PlayerShortcutLayout
    @State private var feedback: String?
    @State private var failed = false

    init(visit: PlayerShortcutVisit) {
        self.visit = visit
        let initial = visit.load()
        _saved = State(initialValue: initial)
        _draft = State(initialValue: initial)
    }

    var body: some View {
        VStack(spacing: Theme.Space.sm) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text(PlayerShortcutHelp.title).font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                    Text("Changes apply to this profile on this device. Choose Save to keep them. Leaving this screen discards unsaved edits.")
                    Text("Hold for half a second to run the long action once. If a long action is set, a short press runs on release. Only actions available for the current video can run.")
                    Text("Private playback, VoiceOver and Switch Control keep the default controls.")
                    if draft.device == .tv {
                        Text("Remote shortcuts work with the controls hidden. Swipes, Select, Back and the volume buttons keep their usual functions.")
                        group(String(localized: "Siri Remote"), remote: true)
                    } else if draft.device == .legacyPhone {
                        Text("On iOS 16 only assigned keys work. Unassigned keys keep their system behavior.")
                    } else if draft.device == .mac {
                        Text("Esc and Command–Period go back. Control–Command–F toggles full screen. Hold H for temporary playback speed.")
                    }
                    group(String(localized: "Physical keyboard"), remote: false)
                }
                .font(.subheadline)
                .padding(.horizontal, Theme.Space.screenInset)
                .padding(.vertical, Theme.Space.lg)
                .frame(maxWidth: 1100, alignment: .leading)
            }
            footer
                .padding(.horizontal, Theme.Space.screenInset)
                .padding(.bottom, Theme.Space.sm)
        }
    }

    private func group(_ title: String, remote: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(draft.device.keys.filter { $0.remote == remote }, id: \.self) { key in
                row(key)
            }
        }
    }

    private func row(_ key: PlayerShortcutKey) -> some View {
        let pair = draft.pair(key)
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack {
                Text(key.title).font(.body.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    guard visit == PlayerShortcutVisit.current else { return }
                    draft.reset(key)
                    feedback = nil
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise").frame(minHeight: 44)
                }
                .vortxCardButton()
                .accessibilityLabel(key.title + ", " + String(localized: "Reset"))
                .disabled(draft.overrides[key] == nil)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Space.md) {
                    choice(key, long: false)
                    choice(key, long: true)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    choice(key, long: false)
                    choice(key, long: true)
                }
            }
            if pair.conflict {
                Label("Choose different actions for a short press and a long press.", systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Theme.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
        .accessibilityElement(children: .contain)
    }

    private func choice(_ key: PlayerShortcutKey, long: Bool) -> some View {
        let title = long ? String(localized: "Long press") : String(localized: "Short press")
        let selection = Binding<PlayerKeyboardAction?>(
            get: { long ? draft.pair(key).long : draft.pair(key).short },
            set: { action in
                guard visit == PlayerShortcutVisit.current else { return }
                draft.set(key, long: long, action: action)
                feedback = nil
            })
        return VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(Theme.Palette.textSecondary)
                .accessibilityHidden(true)
            Picker(title, selection: selection) {
                Text("None").tag(PlayerKeyboardAction?.none)
                ForEach(draft.device.actions, id: \.self) { action in
                    Text(action.shortcutTitle).tag(Optional(action))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(minHeight: 44)
            .accessibilityLabel(key.title + ", " + title)
        }
    }

    private var footer: some View {
        VStack(spacing: Theme.Space.xs) {
            if let first = draft.conflicts.first {
                Text(first.title + " · " + String(localized: "Choose different actions before saving."))
                    .font(.subheadline.weight(.semibold))
            } else if let feedback {
                Text(feedback).font(.subheadline)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Space.md) { controls }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: Theme.Space.xs) { controls }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        Button {
            guard visit == PlayerShortcutVisit.current else { return }
            if visit.save(draft, replacing: saved, current: PlayerShortcutVisit.current) {
                saved = draft
                failed = false
                feedback = String(localized: "Shortcuts saved")
            } else {
                failed = true
                feedback = String(localized: "Couldn’t save. Revert changes to reload your saved shortcuts.")
            }
        } label: { Text("Save").fontWeight(.semibold).padding(.horizontal, Theme.Space.sm).frame(minHeight: 44) }
        .vortxCardButton()
        .disabled(draft == saved || !draft.conflicts.isEmpty)
        Button {
            guard visit == PlayerShortcutVisit.current else { return }
            saved = visit.load()
            draft = saved
            failed = false
            feedback = String(localized: "Saved shortcuts restored")
        } label: { Text("Revert changes").padding(.horizontal, Theme.Space.xs).frame(minHeight: 44) }
        .vortxCardButton()
        .disabled(draft == saved && !failed)
        Button {
            guard visit == PlayerShortcutVisit.current else { return }
            draft = PlayerShortcutLayout()
            feedback = String(localized: "Default shortcuts selected. Save to keep them.")
        } label: { Text("Reset all shortcuts").padding(.horizontal, Theme.Space.xs).frame(minHeight: 44) }
        .vortxCardButton()
        .disabled(draft.overrides.isEmpty)
    }
}
