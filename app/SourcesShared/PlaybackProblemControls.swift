import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

typealias PlaybackProblemSession = PlaybackProblemRecorder<PlaybackInfoOwner>

@MainActor enum PlaybackProblemViewer {
    static func inPlayer(_ player: (any PlayerEngine)?) -> Bool {
        if let native = player as? AVPlayerEngineController {
            return !native.isPictureInPictureActive && !native.isPictureInPictureTransitioning
        }
        #if VORTX_AETHER_ENGINE && (os(iOS) || os(tvOS))
        if let alternate = player as? AetherEngineController {
            return !alternate.pictureInPicture.isPictureInPictureActive
                && !alternate.pictureInPicture.isPictureInPictureTransitioning
        }
        #endif
        return true
    }

    static func allows(_ viewer: PlaybackMutationTarget) -> Bool {
        let profiles = ProfileStore.shared
        return !profiles.needsPicker && profiles.pickerPresentation().pinChallenge == nil
            && profiles.active?.isKids == false && !ProfileStore.activeIsKids()
            && viewer.stillOwnsCurrentContext(core: .shared)
    }
}

extension PlaybackProblemRoute {
    @MainActor init(_ player: (any PlayerEngine)?) {
        switch player {
        case is AVPlayerEngineController: self = .system
        case is MPVMetalViewController: self = .integrated
        #if VORTX_AETHER_ENGINE
        case is AetherEngineController: self = .integrated
        #endif
        default: self = .unknown
        }
    }
}

extension PlaybackProblemRow {
    static func time(_ ms: Int, precise: Bool = true) -> String {
        let clock = String(format: "%02d:%02d", ms / 60_000, ms / 1000 % 60)
        return precise ? clock + String(format: ".%03d", ms % 1000) : clock
    }

    /// One formatter for the review and the explicit local copy. All words come from fixed choices.
    var reviewLine: String {
        var fields = ["+" + Self.time(offsetMS)]
        switch event {
        case .sample: break
        case .mark: fields.append(String(localized: "Marked"))
        case .started: fields.append(String(localized: "Playback started"))
        case .resumed: fields.append(String(localized: "Playback recovered"))
        case .replacement: fields.append(String(localized: "Player changed"))
        case .stop: fields.append(String(localized: "Recording stopped"))
        }
        switch state {
        case .starting: fields.append(String(localized: "Starting"))
        case .playing: fields.append(String(localized: "Playing"))
        case .paused: fields.append(String(localized: "Paused"))
        case .seeking: fields.append(String(localized: "Seeking"))
        case .buffering: fields.append(String(localized: "Buffering"))
        case .stalled: fields.append(String(localized: "Position stalled"))
        case .recovering: fields.append(String(localized: "Recovering"))
        case .failed: fields.append(String(localized: "Playback failed"))
        }
        if let positionMS { fields.append(String(localized: "Position") + " " + Self.time(positionMS)) }
        switch route {
        case .system: fields.append(String(localized: "System player"))
        case .integrated: fields.append(String(localized: "Built-in player"))
        case .unknown: break
        }
        return fields.joined(separator: " · ")
    }
}

extension PlaybackProblemRecorder {
    func reviewText(allowed: Bool) -> String? {
        guard phase == .review, allowed else { return nil }
        return rows.map(\.reviewLine).joined(separator: "\n")
    }

    var statusValue: String? {
        guard phase != .idle else { return nil }
        return PlaybackProblemRow.time(elapsedMS, precise: false)
            + ", " + String(localized: "Marks") + " " + String(markCount)
    }

    func offersTVShortcut(state: PlaybackProblemState, controlsHidden: Bool) -> Bool {
        state == .failed || (controlsHidden && phase != .idle)
    }

    var problemTitle: String {
        switch phase {
        case .idle: String(localized: "Record a problem")
        case .recording: String(localized: "Manage recording")
        case .review: String(localized: "Review playback report")
        }
    }
}

/// Observe the clock in this leaf only. The timer is cancelled with the player, and exists only
/// between the viewer's explicit start and the stop, discard or automatic limit.
@MainActor struct PlaybackProblemHost: View {
    @ObservedObject var recorder: PlaybackProblemSession
    @Binding var presented: Bool
    let state: PlaybackProblemState
    let allowed: () -> Bool
    let read: () -> PlaybackProblemInput<PlaybackInfoOwner>?
    let showControls: Bool
    let showEntry: Bool
    let topInset: CGFloat
    var downOpensBackups = false
    var onBack: (() -> Void)?
    @Environment(\.scenePhase) private var scenePhase

    private func retire() {
        recorder.discard()
        presented = false
    }

    private func validate() {
        if !allowed() { retire() }
    }

    private func back() {
        guard presented else { return }
        if let onBack { onBack() } else { presented = false }
    }

    private var alignment: Alignment {
        #if os(tvOS)
        .topTrailing
        #else
        .topLeading
        #endif
    }

    var body: some View {
        ZStack(alignment: alignment) {
            Color.clear.allowsHitTesting(false)
            if presented {
                #if os(tvOS)
                PlaybackProblemPanel(recorder: recorder, presented: $presented, allowed: allowed, read: read, onBack: onBack)
                    .onExitCommand { back() }
                #endif
            } else if showControls && (showEntry || recorder.phase != .idle) && allowed() {
                badge.padding(.top, topInset)
                    #if os(tvOS)
                    .padding(.trailing, 60)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                    #else
                    .padding(.horizontal, 16)
                    #endif
            }
        }
        #if !os(tvOS)
        .sheet(isPresented: Binding(get: { presented }, set: { if !$0 { back() } })) {
            PlaybackProblemPanel(recorder: recorder, presented: $presented, allowed: allowed, read: read, onBack: onBack)
        }
        #endif
        .task(id: recorder.phase == .recording) {
            while !Task.isCancelled && recorder.phase == .recording {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled else { return }
                recorder.accept(.tick, read: read)
            }
        }
        .onValueChange(of: state) { _ in recorder.accept(.edge, read: read) }
        .onValueChange(of: scenePhase) { phase in if phase != .active { retire() } }
        .onReceive(ProfileStore.shared.$activeID.dropFirst()) { next in
            if next != ProfileStore.shared.activeID { retire() }
        }
        .onReceive(ProfileStore.shared.$profiles.dropFirst()) { profiles in
            let selected = profiles.first { $0.id == ProfileStore.shared.activeID }
            if selected?.isKids != false { retire() }
        }
        .onReceive(ProfileStore.shared.$pickedThisLaunch.dropFirst()) { picked in if !picked { retire() } }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .merge(with: NotificationCenter.default.publisher(for: CoreBridge.xperienceContextChangedNote))
            .receive(on: DispatchQueue.main)) { _ in validate() }
        .onDisappear { retire() }
    }

    private var badge: some View {
        HStack(spacing: 12) {
            #if os(tvOS)
            if downOpensBackups {
                if recorder.phase == .recording { status }
                Label(recorder.problemTitle, systemImage: "arrow.up")
            } else if recorder.phase == .recording {
                status
                if showEntry {
                    Label(recorder.markCount < PlaybackProblemSession.markLimit
                          ? String(localized: "Mark problem") : recorder.problemTitle, systemImage: "arrow.down")
                    if state == .failed { Label("Review", systemImage: "arrow.up") }
                } else {
                    Text("Hide controls, then press Down to mark.")
                }
            } else if showEntry {
                Label(recorder.problemTitle, systemImage: "arrow.down")
            } else {
                Text("Report ready in Player settings")
            }
            #else
            Button {
                guard allowed() else { retire(); return }
                presented = true
            } label: {
                if recorder.phase == .recording { status }
                else { Label(recorder.problemTitle, systemImage: "waveform.path.ecg") }
            }
            .accessibilityLabel(recorder.problemTitle)
            .accessibilityValue(recorder.statusValue ?? "")
            .frame(minHeight: 44)
            if recorder.phase == .recording {
                Button { recorder.accept(.mark, read: read) } label: {
                    Label("Mark problem", systemImage: "flag.fill").frame(minHeight: 44)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(recorder.markCount >= PlaybackProblemSession.markLimit)
            }
            #endif
        }
        #if !os(tvOS)
        .buttonStyle(.plain)
        #endif
        .font(.callout.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        #if os(tvOS)
        .padding(.vertical, 12)
        #endif
        .background(Color.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 16))
    }

    private var status: some View {
        HStack(spacing: 6) {
            Image(systemName: "record.circle.fill").foregroundStyle(.red)
            Text(PlaybackProblemRow.time(recorder.elapsedMS, precise: false)).monospacedDigit()
            Label(String(recorder.markCount), systemImage: "flag")
        }
        .accessibilityElement(children: .combine)
    }
}

@MainActor private struct PlaybackProblemPanel: View {
    @ObservedObject var recorder: PlaybackProblemSession
    @Binding var presented: Bool
    let allowed: () -> Bool
    let read: () -> PlaybackProblemInput<PlaybackInfoOwner>?
    var onBack: (() -> Void)?
    @State private var page = 0
    @State private var copyResult: String?
    private let pageSize = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(recorder.problemTitle).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if let onBack {
                    Button("Back", action: onBack)
                        #if !os(tvOS)
                        .keyboardShortcut(.cancelAction)
                        #endif
                }
                Button("Done") { presented = false }
                    #if !os(tvOS)
                    .keyboardShortcut(onBack == nil ? .cancelAction : nil)
                    #endif
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if allowed() {
                        if recorder.phase == .idle {
                            Text("Record up to 30 minutes of playback states, position, player type and marks on this device. No sound, video, titles or links are captured. Nothing is sent.")
                            Text("Closing the player, switching titles or profiles, or leaving the app discards the report.")
                            #if os(tvOS)
                            Text("With controls hidden, press Down to mark. Open Player settings to stop and review. On an error screen, press Up to manage recording.")
                            #else
                            Text("Tap the flag or press Shift-Command-M to mark a problem. Choose the timer to stop and review.")
                            #endif
                            Button("Start local recording") {
                                recorder.accept(.start, read: read)
                                presented = false
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            summary
                            if recorder.phase == .recording {
                                Button("Mark problem") { recorder.accept(.mark, read: read) }
                                    .disabled(recorder.markCount >= PlaybackProblemSession.markLimit)
                                if recorder.markCount >= PlaybackProblemSession.markLimit {
                                    Text("Mark limit reached. Recording continues.")
                                }
                                Button("Stop and review") { recorder.accept(.stop, read: read) }
                                    .buttonStyle(.borderedProminent)
                            } else {
                                report
                            }
                            Button("Discard recording", role: .destructive) {
                                recorder.discard()
                                presented = false
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
        }
        .padding()
        #if os(tvOS)
        .padding(.horizontal, 90).padding(.vertical, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .accessibilityAddTraits(.isModal)
        #elseif os(macOS)
        .frame(minWidth: 520, idealWidth: 650, minHeight: 400, idealHeight: 540)
        #endif
        .buttonStyle(.bordered)
        .accessibilityAction(.escape) {
            if let onBack { onBack() } else { presented = false }
        }
        .privacySensitive()
    }

    @ViewBuilder private var summary: some View {
        Label(recorder.statusValue ?? "", systemImage: "timer").monospacedDigit()
        if let last = recorder.lastMarkMS {
            Text(String(localized: "Last mark") + " +" + PlaybackProblemRow.time(last)).monospacedDigit()
        }
        if recorder.phase == .review {
            if recorder.elapsedMS >= PlaybackProblemSession.durationMS {
                Text("Recording stopped after 30 minutes.")
            } else if recorder.rows.count >= PlaybackProblemSession.rowLimit {
                Text("Recording stopped at the sample limit.")
            }
        }
    }

    @ViewBuilder private var report: some View {
        let rows = recorder.rows
        let first = min(page * pageSize, max(0, rows.count - 1))
        let last = min(rows.count, first + pageSize)
        Text("Times start at zero when you begin recording. Position is the playback clock. A stalled position means it did not advance for four seconds.")
            .font(.callout)
        ViewThatFits(in: .horizontal) {
            HStack { pageButtons }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading) { pageButtons }
        }
        Text(verbatim: "\(first + 1) - \(last) / \(rows.count)").font(.caption.monospacedDigit())
        ForEach(first..<last, id: \.self) { index in
            let row = rows[index]
            Text(row.reviewLine)
                .font(.callout.monospacedDigit())
                .fontWeight(row.event == .mark ? .bold : .regular)
                .fixedSize(horizontal: false, vertical: true)
                #if os(tvOS)
                .focusable()
                #endif
        }
        #if !os(tvOS)
        Button("Copy all report rows") {
            guard let text = recorder.reviewText(allowed: allowed()) else { return }
            #if os(macOS)
            let pasteboard = NSPasteboard.general
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            copyResult = pasteboard.setString(text, forType: .string)
                ? String(localized: "Copied on this device") : String(localized: "Could not copy the report")
            #elseif os(iOS)
            UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
            copyResult = String(localized: "Copied on this device")
            #endif
        }
        if let copyResult { Text(copyResult).font(.callout) }
        #endif
    }

    @ViewBuilder private var pageButtons: some View {
        Button("Previous") { page -= 1 }.disabled(page == 0)
        Button("Next") { page += 1 }.disabled((page + 1) * pageSize >= recorder.rows.count)
        if recorder.rows.count > pageSize * 2 {
            Button("Latest") { page = (recorder.rows.count - 1) / pageSize }
                .disabled((page + 1) * pageSize >= recorder.rows.count)
        }
        if recorder.markCount > 0 {
            Button("Next mark") {
                let indices = recorder.rows.indices.filter { recorder.rows[$0].event == .mark }
                if let index = indices.first(where: { $0 >= (page + 1) * pageSize }) ?? indices.first {
                    page = index / pageSize
                }
            }
        }
    }
}
