import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The same device-local choice controls Settings, launch notices and the Mac menu check.
struct UpdateNoticeSettings: View {
    @ObservedObject var updates: UpdateChecker
    @EnvironmentObject private var profiles: ProfileStore

    private var canChoose: Bool {
        profiles.active?.isKids == false && !ProfileStore.activeIsKids() &&
            !profiles.needsPicker && profiles.pickerPresentation().pinChallenge == nil
    }

    private func choose(_ channel: UpdateChecker.NoticeChannel) {
        guard canChoose else { return }
        updates.setNoticeChannel(channel)
    }

    var body: some View {
        if canChoose {
            if let release = updates.available {
                Button {
                    guard canChoose, updates.available == release else { return }
                    updates.presentAvailableIfNeeded(force: true)
                } label: {
                    Label("Review update", systemImage: "doc.text")
                }
                #if os(tvOS)
                .buttonStyle(ChipButtonStyle(selected: false))
                #endif
            }
            #if os(tvOS)
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Update notices")
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                HStack(spacing: Theme.Space.sm) {
                    ForEach(UpdateChecker.NoticeChannel.allCases, id: \.self) { channel in
                        let selected = updates.noticeChannel == channel
                        Button { choose(channel) } label: {
                            Label(channel.title, systemImage: selected ? "checkmark.circle.fill" : "circle")
                        }
                        .buttonStyle(ChipButtonStyle(selected: selected))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                explanation.font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            .focusSection()
            #else
            Picker("Update notices", selection: Binding(get: { updates.noticeChannel }, set: choose)) {
                ForEach(UpdateChecker.NoticeChannel.allCases, id: \.self) { channel in
                    Text(channel.title).tag(channel)
                }
            }
            explanation.font(.footnote).foregroundStyle(.secondary)
            #endif
        }
    }

    private var explanation: Text {
        Text("This choice applies to checks on this device. Public betas may be less reliable. Updates are installed manually.")
    }
}

private extension UpdateChecker.NoticeChannel {
    var title: LocalizedStringKey {
        switch self {
        case .stableOnly: return "Stable only"
        case .includeBetas: return "Include betas"
        }
    }
}

/// The modal "an update is available" popup, shared by every Apple platform. Bound via `.sheet(item:)` to
/// `UpdateChecker.shared.prompt`, so it appears automatically once per launch (and again when the hourly
/// re-check finds a still-newer build) instead of hiding in Settings. "Get the update" opens the install
/// channel (AltStore source -> direct IPA -> releases page); "Later" dismisses for this build this launch.
///
/// Uses the system bordered button styles on purpose: on tvOS they carry the focus engine's scale/highlight
/// for free, so the dialog is navigable with the Siri Remote without any custom focus wiring.
struct UpdatePromptView: View {
    let release: UpdateChecker.Release
    /// Clears this release from the root-owned sheet after "Later" or a successful open.
    let onDismiss: () -> Void

    @Environment(\.openURL) private var openURL
    @State private var openFailed = false
    @State private var openRequest: UUID?
    @State private var expandedNotesKey: String?

    private var versionLine: String {
        let v = release.version.isEmpty ? "" : "Version \(release.version)"
        let b = "build \(release.build)"
        return v.isEmpty ? b.capitalizedFirst : "\(v) (\(b))"
    }

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(Theme.Palette.accent)
                .padding(.top, Theme.Space.lg)
                .accessibilityHidden(true)

            VStack(spacing: Theme.Space.xs) {
                Text("Update available")
                    .font(titleFont).fontWeight(.bold)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(release.name.isEmpty ? versionLine : "\(release.name) · \(versionLine)")
                    .font(.subheadline)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
            }

            if !release.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                releaseNotes
            }

            #if os(tvOS)
            Text("Apple TV updates are installed from another device. Open the release page there, then sideload the IPA.")
                .font(.footnote)
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
            #endif

            VStack(spacing: Theme.Space.sm) {
                Button {
                    openInstallDestination()
                } label: {
                    Label(installActionTitle, systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                // PrimaryActionStyle uses Theme.Palette.onAccent for the label; the old `.borderedProminent`
                // + `.tint(accent)` auto-picked white text that vanished on the gold accent (invisible-text).
                .buttonStyle(PrimaryActionStyle())
                .disabled(openRequest != nil)
                .accessibilityValue(openFailed ? openFailureMessage : "")

                if openFailed {
                    Text(openFailureMessage)
                        .font(.footnote)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .multilineTextAlignment(.center)
                        .accessibilityLabel(openFailureMessage)
                }

                // A `.bordered` button paints its label in the tint color; `textSecondary` (mid-grey) on
                // the dark canvas was too low-contrast to read on tvOS, especially unfocused (same class as
                // the invisible-text note above). Tint with `textPrimary` so the secondary action stays
                // legible; the accent-filled "Get the update" above keeps it clearly the primary choice.
                Button("Later") { finish() }
                    .buttonStyle(ChipButtonStyle(profileTinted: true))
                    .tint(Theme.Palette.textPrimary)
                    .foregroundStyle(Theme.Palette.textPrimary)
            }
            .padding(.bottom, Theme.Space.lg)
        }
        .padding(.horizontal, Theme.Space.lg)
        // macOS sheets size to their content, so a concrete width keeps the panel laid out (forcing an
        // infinite frame here makes AppKit's constraint solver crash). iOS/tvOS sheets fill, so cap the
        // width and let the content background bleed to the sheet edges.
        #if os(macOS)
        .frame(width: 460)
        .vortxDialogSurface()
        #else
        .frame(maxWidth: maxCardWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .vortxDialogSurface()
        #endif
        .tint(Theme.Palette.accent)
        .onDisappear { openRequest = nil }
    }

    private var releaseNotes: some View {
        let preview = release.notesPreview
        let expanded = expandedNotesKey == release.key
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if expanded || !preview.isEmpty {
                ScrollView {
                    Text(verbatim: expanded ? release.notes : preview)
                        .font(.callout)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                #if os(tvOS)
                .focusable()
                #endif
                .id(expanded)
            }
            if preview != release.notes {
                Button(expanded ? "Show less" : "Full release notes") {
                    expandedNotesKey = expanded ? nil : release.key
                }
                .buttonStyle(ChipButtonStyle(profileTinted: true))
            }
        }
        .padding(Theme.Space.md)
        .frame(maxHeight: notesMaxHeight)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .vortxSettingsCard()
    }

    private func finish() {
        openRequest = nil
        onDismiss()
    }

    private var installActionTitle: String {
        #if os(tvOS)
        return "Open release page"
        #else
        return "Get the update"
        #endif
    }

    private var installDestination: URL? {
        #if os(tvOS)
        return release.releasePageURL
        #else
        return release.installURL
        #endif
    }

    private var openFailureMessage: String {
        #if os(tvOS)
        return "Apple TV cannot install an IPA from inside VortX. Open the release page on another device, then sideload the update."
        #else
        return "Unable to open the update destination. Try again."
        #endif
    }

    private func openInstallDestination() {
        guard openRequest == nil else { return }
        guard let url = installDestination else { showOpenFailure(); return }
        let request = UUID()
        openRequest = request
        openFailed = false
        // Launch Services can complete on a background queue. SwiftUI state and dismissal belong on the main actor.
        openURL(url) { @Sendable [self] accepted in
            Task { @MainActor in
                guard openRequest == request else { return }
                if accepted {
                    // On tvOS this only confirms that the release page opened.
                    finish()
                } else {
                    openRequest = nil
                    showOpenFailure()
                }
            }
        }
    }

    private func showOpenFailure() {
        openFailed = true
        #if os(tvOS)
        UIAccessibility.post(notification: .announcement, argument: openFailureMessage)
        #endif
    }

    // Platform sizing: a roomy 10-foot dialog on tvOS, a compact centered card on phone/iPad/Mac.
    #if os(tvOS)
    private let iconSize: CGFloat = 64
    private var titleFont: Font { .title }
    private let notesMaxHeight: CGFloat = 360
    private let maxCardWidth: CGFloat = 820
    #else
    private let iconSize: CGFloat = 44
    private var titleFont: Font { .title2 }
    private let notesMaxHeight: CGFloat = 240
    private let maxCardWidth: CGFloat = 460
    #endif
}

private extension String {
    var capitalizedFirst: String { isEmpty ? self : prefix(1).uppercased() + dropFirst() }
}
