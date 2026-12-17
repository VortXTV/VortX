import SwiftUI
import UniformTypeIdentifiers

// What the player surfaces show of subtitle timing (design 5.10, task A5): the timing notice, and the remote
// switch the community timing rides on. The status lines and rows come from SubtitleTimingCoordinator.page().

/// The timing notice: one short line over the video, never inside an alert and never focusable. The
/// coordinator clears it after `NOTICE_SECONDS`; a newer notice replaces an older one.
struct SubtitleTimingNoticeView: View {
    let notice: SubtitleTimingNotice?

    var body: some View {
        if let notice {
            Text(notice.text)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .vortxGlassInk().vortxGlassToast(in: Capsule())
                .allowsHitTesting(false)
                .accessibilityAddTraits(.isStaticText)
                .transition(.opacity)
                .id(notice.id + notice.text)
        }
    }
}

enum SubtitleTimingGates {
    /// "Automatic subtitle timing" (design S1 and 5.9). Off stops the reference attempt, the community shift and
    /// the candidate check; a saved hand timing is still restored. Read at every subtitle event.
    static func settingOn() -> Bool {
        TrackPreferences.autoSubtitleTiming
    }

    /// The remote switch for community timing (rule 3). The machine shows a community shift only when the
    /// setting is on as well; the gate never stops anything else. The community post keeps its own consent
    /// and remote gates inside the pool client as well.
    static func communityOpen() -> Bool {
        RemoteConfig.snapshot.isFeatureOn("subtitleSync", default: RemoteConfigDefaults.featureSubtitleSync)
    }
}

extension PlayerLocalSubtitleSource {
    /// This pick's cues for the frame rate fix (design 5.7), read off the main actor from the bytes the pick
    /// already holds and only while it still owns them. Nothing is fetched again and the text stays on the
    /// device. ASS styling is flattened to text, as the renderer reads it.
    var subtitleTimingCues: SubtitleTimingCueSource {
        let source = self
        let cues: SubtitleTimingCueSource = {
            guard source.permitsUse() else { return nil }
            let parsed = SubtitleCueRenderer.parse(data: source.data)
            guard !parsed.isEmpty else { return nil }
            var timed: [SubtitleTimedCue] = []
            timed.reserveCapacity(parsed.count)
            for cue in parsed {
                guard let next = SubtitleTimedCue(startSeconds: cue.start, endSeconds: cue.end, text: cue.text) else {
                    return nil
                }
                timed.append(next)
            }
            return source.permitsUse() ? timed : nil
        }
        return cues
    }
}

// MARK: - The quiet candidate check (design S4, task A8)

extension SubtitleTimingGates {
    /// Writes one S4 diagnostic line to the local diagnostic log (only while diagnostic logging is on), with the
    /// subtitle key redacted as every other subtitle line is.
    static let diagnose: SubtitleTimingDiagnosticSink = { diagnostic in
        VXProbe.log("subs", diagnostic.line(redact: { VXProbeRedaction.identityToken($0) }))
    }

    /// The other subtitles a quiet check may read for pick `failedKey` in `language`: this title's add-on files,
    /// then its community files when the viewer is signed in and has given consent. A file is read only while
    /// `player` still plays `load` for this account and profile, and is handed over as plain SRT from the bytes
    /// alone; it is never mounted, kept or sent anywhere.
    @MainActor
    static func candidates(failedKey: String, language: String, addon: [AddonSubtitle],
                           pooled: [SubtitlePoolClient.PooledSubtitle], communityContentKey: String?,
                           player: any PlayerEngine, load: PlayerLoadToken) -> [SubtitleCandidateFallback.Candidate] {
        guard let lifetime = player.captureSubtitleContributionLoad(for: load),
              let epoch = LegacyWatchOwnership.captureApplicationEpoch() else { return [] }
        let credential = CredentialScopeRegistry.shared.capture()
        let isCurrent: @Sendable () -> Bool = {
            lifetime.isCurrent && CredentialScopeRegistry.shared.isCurrent(credential)
                && LegacyWatchOwnership.applicationEpochIsCurrent(epoch)
        }
        let signedIn = VortXSyncManager.shared.isSignedIn
        var shared: [SubtitlePoolClient.PooledSubtitle] = []
        var fence: SubtitlePoolClient.PublicationFence?
        if signedIn, MoatConsent.contributeAndConsume, let contentKey = communityContentKey {
            shared = pooled.filter { $0.contentKey == contentKey }
            fence = SubtitlePoolClient.PublicationFence(contentKey: contentKey)
        }
        let loadAddon: @Sendable (AddonSubtitle) async -> Data? = { sub in
            let permit = AddonSubtitleFileClient.FreshnessPermit(for: sub, isCurrent: isCurrent)
            guard let file = try? await AddonSubtitleFileClient.fetch(sub, permit: permit),
                  let source = PlayerLocalSubtitleSource.installedAddon(file) else { return nil }
            return plainSRT(source)
        }
        let communityFence = fence
        let loadPooled: @Sendable (SubtitlePoolClient.PooledSubtitle) async -> Data? = { sub in
            guard let fence = communityFence else { return nil }
            let permits: @Sendable () -> Bool = {
                isCurrent() && fence.permits(currentContentKey: sub.contentKey, isSignedIn: signedIn)
            }
            guard permits(), let data = await SubtitlePoolClient.downloadData(sub, isSignedIn: signedIn),
                  let source = PlayerLocalSubtitleSource(data: data, format: sub.format, identityURL: sub.url,
                                                         permitsUse: permits) else { return nil }
            return plainSRT(source)
        }
        return SubtitleCandidateFallback.order(failedKey: failedKey, language: language, addon: addon, pooled: shared,
                                               loadAddon: loadAddon, loadPooled: loadPooled)
    }

    /// A candidate's cues as plain SRT, read by the same parser the renderer uses.
    private static func plainSRT(_ source: PlayerLocalSubtitleSource) -> Data? {
        source.subtitleTimingCues().flatMap { SubtitleTimingMath.srt($0) }
    }
}

// MARK: - Hand tools (design S3, task A7)

extension SubtitleLineIndex {
    /// The line list of one pick, read off the main actor from the bytes the pick already holds: in time
    /// order and capped. Empty when the pick no longer owns its bytes or they do not parse.
    static func build(from source: PlayerLocalSubtitleSource) async -> [SubtitleTimedCue] {
        let read = source.subtitleTimingCues
        let task = Task.detached(priority: .userInitiated) { build(read) ?? [] }
        return await task.value
    }
}

/// "Match a line I heard" (design S3), shown in place of the Timing page's rows. Opened during playback it
/// shows only the prompt and its Pause control, and no list; once the viewer pauses it lists the subtitle's
/// lines around the pause with the nearest one in view, the rest coming in as the viewer scrolls. A search box
/// over the lines lists only those holding the words typed, whatever their case, accents and punctuation, and
/// keeps the viewer's line in focus while it matches. A remote moves `picker.focus` and types its search
/// through the player's press handler; touch and pointer search here and pick a line directly.
struct SubtitleLinePickerView: View {
    let picker: SubtitleLinePicker
    let onPause: @MainActor () -> Void
    let onPick: @MainActor (Int) -> Void
    let onReveal: @MainActor (_ earlier: Bool) -> Void
    let onResolve: @MainActor (UUID, Bool) -> Void

    #if !os(tvOS)
    /// The touch and pointer search. It lives here, so the player hands the picker nothing new, and it stays
    /// while the picker is open.
    @State private var query = ""
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(picker.comparison == nil ? SubtitleTimingContract.T_LINE_TITLE.text : SubtitleLineComparison.title)
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            if let preview = picker.comparison {
                comparison(preview)
            } else if picker.waitsForPause {
                Text(SubtitleTimingContract.T_LINE_PROMPT.text)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                pauseControl
            } else if let list = picker.list {
                searchControl
                lines(list)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func comparison(_ preview: SubtitleLineComparison) -> some View {
        Text(verbatim: preview.text)
            .lineLimit(3)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textPrimary)
        Group {
            Text(preview.currentText)
            Text(preview.adjustedText)
        }
        .font(Theme.Typography.body.monospacedDigit())
        .foregroundStyle(Theme.Palette.textPrimary)
        HStack(spacing: Theme.Space.md) {
            choice(preview, apply: false)
            choice(preview, apply: true)
        }
    }

    @ViewBuilder private func choice(_ preview: SubtitleLineComparison, apply: Bool) -> some View {
        let title = apply ? SubtitleLineComparison.applyTitle : SubtitleLineComparison.cancelTitle
        #if os(tvOS)
        SubtitleToolChip(title: title, lit: preview.applyFocused == apply)
        #else
        Button {
            onResolve(preview.id, apply)
        } label: {
            SubtitleToolChip(title: title, lit: apply)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #endif
    }

    @ViewBuilder private var pauseControl: some View {
        #if os(tvOS)
        // The remote's select and play and pause keys reach the player's press handler, never this label.
        SubtitleToolChip(title: SubtitleTimingContract.T_LINE_PAUSE.text, lit: true)
        #else
        Button(action: onPause) {
            SubtitleToolChip(title: SubtitleTimingContract.T_LINE_PAUSE.text, lit: true)
        }
        .buttonStyle(.plain)
        #endif
    }

    /// The words searched for: the remote's on Apple TV, this view's own elsewhere.
    private var search: String {
        #if os(tvOS)
        picker.query
        #else
        query
        #endif
    }

    /// The lines listed for the search, and the one to light: on Apple TV the remote's focus, which the
    /// player's select picks.
    private var listing: SubtitleLineListing {
        let listing = picker.listing(query: search)
        #if os(tvOS)
        return SubtitleLineListing(lines: listing.lines, focus: picker.focus)
        #else
        return listing
        #endif
    }

    @ViewBuilder private var searchControl: some View {
        #if os(tvOS)
        // A remote types its search through the player; here it is only shown, and nothing takes focus.
        if SubtitleLineSearch.searches(picker.query) {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .accessibilityHidden(true)
                Text(picker.query)
                    .lineLimit(1)
            }
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textSecondary)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(SubtitleTimingContract.T_LINE_SEARCH.text)
            .accessibilityValue(picker.query)
        }
        #else
        HStack(spacing: Theme.Space.xs) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.Palette.textSecondary)
                .accessibilityHidden(true)
            TextField(SubtitleTimingContract.T_LINE_SEARCH.text, text: $query)
                .textFieldStyle(.plain)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                #endif
                .accessibilityLabel(SubtitleTimingContract.T_LINE_SEARCH.text)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(SubtitleTimingContract.T_LINE_SEARCH_CLEAR.text)
            }
        }
        .padding(.leading, Theme.Space.md)
        .padding(.trailing, Theme.Space.xs)
        .frame(minHeight: 40)
        .vortxGlassControl(in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        #endif
    }

    private func lines(_ list: SubtitleLineList) -> some View {
        let listing = listing
        let searching = SubtitleLineSearch.searches(search)
        let findsNothing = searching && listing.lines.isEmpty
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if findsNothing {
                        Text(SubtitleTimingContract.T_LINE_NO_MATCH.text)
                            .font(Theme.Typography.body)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .padding(.horizontal, Theme.Space.md)
                            .padding(.vertical, Theme.Space.xs)
                    }
                    ForEach(listing.lines, id: \.self) { index in
                        line(list.cues[index].text, index: index, focused: index == listing.focus)
                            .id(index)
                            // Under a search the list stays as it is: no lines come in past its edges.
                            .onAppear { if !searching { revealPast(index, count: list.cues.count) } }
                    }
                }
            }
            .onAppear { scroll(proxy, to: listing.focus) }
            .onValueChange(of: listing.focus) { focus in scroll(proxy, to: focus) }
            // Lines added above keep the ones in view where they were; a focus that moved above them leads.
            .onValueChange(of: picker.shown.lowerBound) { old, new in
                guard new < old else { return }
                if let focus = listing.focus, focus < old {
                    proxy.scrollTo(focus, anchor: .center)
                } else {
                    proxy.scrollTo(old, anchor: .top)
                }
            }
            .onValueChange(of: findsNothing) { none in
                if none { announce(SubtitleTimingContract.T_LINE_NO_MATCH.text) }
            }
        }
    }

    @ViewBuilder private func line(_ text: String, index: Int, focused: Bool) -> some View {
        #if os(tvOS)
        lineLabel(text, focused: focused)
        #else
        Button {
            onPick(index)
        } label: {
            lineLabel(text, focused: focused)
        }
        .buttonStyle(.plain)
        #endif
    }

    private func lineLabel(_ text: String, focused: Bool) -> some View {
        Text(text)
            .font(Theme.Typography.body)
            .foregroundStyle(focused ? Theme.Palette.onAccent : Theme.Palette.textPrimary)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.xs)
            .vortxGlassActive(focused, in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
            .contentShape(Rectangle())
            .accessibilityAddTraits(focused ? .isSelected : [])
    }

    /// The first or last line shown came into view: show more past it.
    private func revealPast(_ index: Int, count: Int) {
        if index == picker.shown.lowerBound, index > 0 {
            onReveal(true)
        } else if index == picker.shown.upperBound - 1, index < count - 1 {
            onReveal(false)
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to focus: Int?) {
        guard let focus else { return }
        proxy.scrollTo(focus, anchor: .center)
    }

    /// Says `text` to VoiceOver as it appears: a line of text alone is read only once it is reached.
    private func announce(_ text: String) {
        #if os(macOS)
        AccessibilityNotification.Announcement(text).post()
        #else
        UIAccessibility.post(notification: .announcement, argument: text)
        #endif
    }
}

/// "Time it by ear" (design S3): a compact bar at the top of the picture, outside every panel and sheet, so
/// the picture and the subtitle stay in full view. Touch and pointer press "I hear it" and "I see it" once
/// each; Enter on a keyboard marks instead. A remote presses one Mark control twice, then answers "Which came
/// first?". On Apple TV nothing here takes focus: the player's press handler drives the bar.
struct SubtitleEarTimingBar: View {
    let tool: SubtitleEarTool
    let onPress: @MainActor (SubtitleEarTool.Control) -> Void
    let onAnswer: @MainActor (SubtitleEarTool.Answer) -> Void
    let onClose: @MainActor () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            controls
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .vortxGlassControl(in: Capsule())
        .environment(\.colorScheme, .dark)
        .transition(.opacity)
    }

    #if os(tvOS)
    /// One control takes the remote's select: Mark, then the answer in focus.
    @ViewBuilder private var controls: some View {
        if tool.awaitsAnswer {
            prompt(SubtitleTimingContract.T_EAR_QUESTION.text)
            SubtitleToolChip(title: SubtitleTimingContract.T_EAR_SOUND.text, lit: tool.focusedAnswer == .sound)
            SubtitleToolChip(title: SubtitleTimingContract.T_EAR_SUBTITLE.text, lit: tool.focusedAnswer == .subtitle)
        } else {
            prompt(SubtitleTimingContract.T_EAR_PROMPT_REMOTE.text)
            SubtitleToolChip(title: SubtitleTimingContract.T_EAR_MARK.text, lit: true, held: tool.isHalfway)
        }
    }
    #else
    @ViewBuilder private var controls: some View {
        if tool.awaitsAnswer {
            prompt(SubtitleTimingContract.T_EAR_QUESTION.text)
            answerButton(.sound, SubtitleTimingContract.T_EAR_SOUND.text)
            answerButton(.subtitle, SubtitleTimingContract.T_EAR_SUBTITLE.text)
        } else if tool.form == .remote {
            prompt(SubtitleTimingContract.T_EAR_PROMPT_REMOTE.text)
            pressButton(.mark, SubtitleTimingContract.T_EAR_MARK.text, lit: true, held: tool.isHalfway)
        } else {
            prompt(SubtitleTimingContract.T_EAR_PROMPT_TOUCH.text)
            pressButton(.hear, SubtitleTimingContract.T_EAR_HEAR.text, lit: tool.heardAtMs != nil)
            pressButton(.see, SubtitleTimingContract.T_EAR_SEE.text, lit: tool.seenAtMs != nil)
        }
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Theme.Palette.textPrimary)
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        .background {
            // Enter on a keyboard: Mark, or the answer in focus once both marks are made.
            Button(action: enter) { EmptyView() }
                .keyboardShortcut(.defaultAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    private func pressButton(_ control: SubtitleEarTool.Control, _ title: String, lit: Bool,
                             held: Bool = false) -> some View {
        Button {
            onPress(control)
        } label: {
            SubtitleToolChip(title: title, lit: lit, held: held)
        }
        .buttonStyle(.plain)
    }

    private func answerButton(_ answer: SubtitleEarTool.Answer, _ title: String) -> some View {
        Button {
            onAnswer(answer)
        } label: {
            SubtitleToolChip(title: title, lit: tool.focusedAnswer == answer)
        }
        .buttonStyle(.plain)
    }

    private func enter() {
        if tool.awaitsAnswer {
            onAnswer(tool.focusedAnswer)
        } else {
            onPress(.mark)
        }
    }
    #endif

    private func prompt(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(1)
    }
}

/// A control of the hand tools: lit when in focus or pressed, ringed while a press waits for its pair.
private struct SubtitleToolChip: View {
    let title: String
    let lit: Bool
    var held = false

    var body: some View {
        Text(title)
            .font(Theme.Typography.label.weight(.semibold))
            .foregroundStyle(lit ? Theme.Palette.onAccent : Theme.Palette.textPrimary)
            .lineLimit(1)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.xs)
            .vortxGlassControl(in: Capsule(), active: lit)
            .overlay { Capsule().strokeBorder(Theme.Palette.textPrimary, lineWidth: held ? 3 : 0) }
    }
}

// MARK: - Own subtitle file (design S6, task A9)

#if os(iOS) || os(macOS)
/// A viewer's own subtitle file: the system file picker the subtitle list's last row opens, or a file dropped
/// onto the player. Cancelling the picker changes nothing; a picker or a drop that cannot hand over its file
/// passes nil. Reading the file, and every check on it, belongs to `ViewerSubtitleFile`.
struct ViewerSubtitleFileTargets: ViewModifier {
    @Binding var isPicking: Bool
    let onFile: @MainActor (URL?) -> Void

    func body(content: Content) -> some View {
        content
            .background {
                Color.clear.frame(width: 0, height: 0)
                    .fileImporter(isPresented: $isPicking, allowedContentTypes: [.data],
                                  allowsMultipleSelection: false) { result in
                        switch result {
                        case .success(let urls): if let url = urls.first { onFile(url) }
                        case .failure: onFile(nil)
                        }
                    }
            }
            #if os(iOS)
            // From Files or another app on iPhone and iPad the drop hands over a copy that lasts only as long as
            // the drop, so the app keeps its own, within the bound.
            .dropDestination(for: ViewerSubtitleDrop.self) { drops, _ in
                guard let drop = drops.first else { return false }
                onFile(drop.url)
                return true
            }
            #elseif os(macOS)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, url.isFileURL else { return false }
                onFile(url)
                return true
            }
            #endif
    }
}
#endif

#if os(iOS)
/// A subtitle file dropped onto the player on iPhone and iPad, kept by `ViewerSubtitleFile.keepDropped` while the
/// drop's own copy still exists; nil when it could not be kept, so the player says the file is unreadable. A drop
/// arrives as data whatever was dragged, so anything not named like a subtitle file (a link, a picture, selected
/// text) is refused here: the drop takes nothing, copies nothing and says nothing.
struct ViewerSubtitleDrop: Transferable {
    let url: URL?

    /// A dragged item that is not a subtitle file.
    struct NotSubtitleFile: Error {}

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .data) { received in
            guard ViewerSubtitleFile.takesDrop(named: received.file.lastPathComponent) else {
                throw NotSubtitleFile()
            }
            return ViewerSubtitleDrop(url: ViewerSubtitleFile.keepDropped(received.file))
        }
    }
}
#endif
