import SwiftUI

extension SceneCareSettings.Action {
    var title: String {
        switch self {
        case .warn: String(localized: "Warn")
        case .mute: String(localized: "Mute player")
        case .skip: String(localized: "Skip")
        }
    }
}

private extension PlayerSceneCare.Notice {
    var title: String {
        switch self {
        case .warn: String(localized: "Your marked scene")
        case .muteSoon: String(localized: "Player will mute for your marked scene")
        case .skipSoon: String(localized: "Your marked scene is set to skip")
        case .muted: String(localized: "Player muted for your marked scene")
        case .unavailable: String(localized: "Couldn’t mute this scene")
        }
    }
}

/// The panel uses native focus on Apple TV. The player's remote catcher is removed
/// while it is open, so text entry, VoiceOver and Back belong to these controls.
@MainActor struct SceneCareHost: View {
    @ObservedObject var session: PlayerSceneCare
    @Binding var editor: PlayerSceneCare.Editor?
    let current: () -> PlayerSceneCare.Input?
    let unavailable: Bool
    let controlsVisible: Bool
    @Environment(\.scenePhase) private var phase

    private func retire() {
        editor = nil
        session.retire()
    }

    private func revalidate() {
        guard session.active || editor != nil else { return }
        guard let now = current(), now.current, editor?.input.matches(now) != false else { retire(); return }
        if !session.matches(now) { retire() }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear.allowsHitTesting(false)
            if editor != nil {
                #if os(tvOS)
                Color.black.opacity(0.94).ignoresSafeArea()
                if let editor { panel(editor).onExitCommand { self.editor = nil } }
                #endif
            } else if !unavailable, let notice = session.notice {
                Label(notice.title, systemImage: notice == .muted ? "speaker.slash.fill" : "eye")
                    .font(.headline).multilineTextAlignment(.center)
                    .padding(.vertical, 10).padding(.horizontal, 18)
                    .foregroundStyle(.white).background(.black.opacity(0.88), in: Capsule())
                    .padding(.horizontal, 18)
                    #if os(tvOS)
                    .padding(.top, controlsVisible ? 150 : 60)
                    #else
                    .padding(.top, controlsVisible ? 80 : 14)
                    #endif
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .combine)
                    .onAppear { announce(notice.title) }
                    .onValueChange(of: notice) { new in announce(new.title) }
            }
        }
        #if !os(tvOS)
        .sheet(item: $editor) { panel($0) }
        #endif
        .onValueChange(of: unavailable) { if $0 { retire() } }
        .onValueChange(of: phase) { if $0 != .active { retire() } }
        .onReceive(NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged)) { _ in revalidate() }
        .onReceive(RecommendationFeedback.shared.$revision.dropFirst().receive(on: DispatchQueue.main)) { _ in revalidate() }
        .onReceive(NotificationCenter.default.publisher(for: CoreBridge.xperienceContextChangedNote)
            .merge(with: NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote))
            .receive(on: DispatchQueue.main)) { _ in revalidate() }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in revalidate() }
        #else
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in revalidate() }
        #endif
        .onDisappear { retire() }
    }

    private func announce(_ text: String) {
        #if os(macOS)
        AccessibilityNotification.Announcement(text).post()
        #else
        UIAccessibility.post(notification: .announcement, argument: text)
        #endif
    }

    private func panel(_ edit: PlayerSceneCare.Editor) -> some View {
        SceneCareEditor(edit: edit, read: {
            guard editor?.id == edit.id, !unavailable, let now = current(),
                  edit.input.matches(now), now.current else { return nil }
            return now
        }, save: { next in
            guard editor?.id == edit.id, !unavailable,
                  session.save(edit, settings: next, current: current()) else { return false }
            editor = nil
            return true
        }, close: { if editor?.id == edit.id { editor = nil } })
    }
}

@MainActor private struct SceneCareEditor: View {
    typealias Rules = SceneCareSettings
    let edit: PlayerSceneCare.Editor
    let read: () -> PlayerSceneCare.Input?
    let save: (Rules) -> Bool
    let close: () -> Void
    @State private var draft: SceneCareDraft
    @State private var selected: Rules.Span?
    @State private var start = ""
    @State private var end = ""
    @State private var action = Rules.Action.warn
    @State private var word = ""
    @State private var error: String?

    init(edit: PlayerSceneCare.Editor, read: @escaping () -> PlayerSceneCare.Input?,
         save: @escaping (Rules) -> Bool, close: @escaping () -> Void) {
        self.edit = edit
        self.read = read
        self.save = save
        self.close = close
        _draft = State(initialValue: SceneCareDraft(settings: edit.settings))
    }

    private var duration: Int { edit.input.title.duration }
    private var pending: Bool { selected != nil || !word.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Button("Cancel", action: close)
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
                Spacer()
                Button("Save") {
                    if !save(draft.settings) {
                        error = String(localized: "Couldn’t save. Check the active profile or remove older ranges.")
                    }
                }
                .disabled(pending)
                .buttonStyle(.borderedProminent)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isStaticText)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Personal scenes").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("Only your marks for this version of the video, on this device. Other scenes can still play. Seeking into a mark plays it normally.")
                        .fixedSize(horizontal: false, vertical: true)
                    if let previous = edit.previous, !pending {
                        Button("Undo last save") { draft = SceneCareDraft(settings: previous); error = nil }
                    }
                    if draft.canUndo, !pending {
                        Button("Undo removal") {
                            error = draft.undo() ? nil : String(localized: "Remove the conflicting range or word first.")
                        }
                    }
                    Divider()
                    sceneList
                    Divider()
                    captionWords
                }
                .padding(.horizontal, 12).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(24)
        .buttonStyle(.bordered)
        .privacySensitive()
        #if os(tvOS)
        .frame(maxWidth: 1320, maxHeight: .infinity)
        .foregroundStyle(.white).preferredColorScheme(.dark)
        .focusSection()
        #elseif os(macOS)
        .frame(minWidth: 460, idealWidth: 530, minHeight: 460, idealHeight: 610)
        #else
        .presentationDetents([.large])
        #endif
    }

    @ViewBuilder private var sceneList: some View {
        Toggle("Enable my scene ranges", isOn: $draft.settings.enabled)
        Text("Warnings appear up to five seconds early. Other playback controls and protected scenes can prevent a skip.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if let selected {
            rangeEditor(selected)
        } else {
            Button("Add scene range") {
                let t = playhead ?? 0
                editRange(.init(start: min(t, duration - 1), end: min(duration, t + 10), action: .warn))
            }
            .disabled(draft.settings.spans.count >= 64)
        }
        ForEach(draft.settings.spans) { span in
            let time = Rules.clock(span.start) + " – " + Rules.clock(span.end)
            VStack(alignment: .leading, spacing: 8) {
                Text(span.action.title).font(.headline)
                Text(time).monospacedDigit()
                HStack {
                    Button("Edit") { editRange(span) }
                        .accessibilityLabel(Text(String(localized: "Edit") + " " + time))
                    Button("Remove", role: .destructive) { draft.remove(span); error = nil }
                        .accessibilityLabel(Text(String(localized: "Remove") + " " + time))
                }
            }
            .disabled(selected != nil)
        }
    }

    private var playhead: Int? {
        guard let playback = read()?.playback, !playback.busy else { return nil }
        return Int(exactly: playback.position.rounded(.down))
    }

    private func editRange(_ span: Rules.Span) {
        selected = span
        action = span.action
        start = Rules.clock(span.start)
        end = Rules.clock(span.end)
        error = nil
    }

    @ViewBuilder private func rangeEditor(_ span: Rules.Span) -> some View {
        Text(String(localized: "Enter seconds or hours, minutes and seconds separated by colons.") + " " + Rules.clock(duration))
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        timeField(String(localized: "Start time"), $start)
        timeField(String(localized: "End time"), $end)
        Picker("Scene action", selection: $action) {
            ForEach(Rules.Action.allCases, id: \.self) { value in Text(value.title).tag(value) }
        }.pickerStyle(.segmented)
        if action == .skip {
            Text("Leave at least two seconds after the skip.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Button("Apply range") {
                guard let first = Rules.seconds(start), let last = Rules.seconds(end),
                      draft.settings.put(.init(id: span.id, start: first, end: last, action: action),
                                         duration: Double(duration)) else {
                    error = String(localized: "Choose a start before the end, inside the video and clear of other ranges.")
                    return
                }
                selected = nil
                error = nil
            }
            Button("Discard edit") { selected = nil; error = nil }
        }
    }

    private func timeField(_ name: String, _ value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name).font(.headline)
            TextField(name, text: value)
                #if !os(tvOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .monospacedDigit().accessibilityLabel(Text(name))
            Button("Use current time") {
                guard let playhead else {
                    error = String(localized: "Wait for the video to finish seeking")
                    return
                }
                value.wrappedValue = Rules.clock(playhead)
                error = nil
            }.accessibilityLabel(Text(name + " · " + String(localized: "Use current time")))
        }
    }

    @ViewBuilder private var captionWords: some View {
        Toggle("Mask words in text captions", isOn: $draft.settings.maskWords)
        Text("Only whole words you enter, ignoring case. Applies to app-drawn text. Other captions, images and audio may still contain these words.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if edit.input.playback.player?.sceneCareOverlay == nil {
            Text("The main captions on this player don’t support word masking.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        TextField("One word", text: $word)
            #if !os(tvOS)
            .textFieldStyle(.roundedBorder)
            #endif
            .autocorrectionDisabled()
            .onSubmit { addWord() }
        Button("Add word") { addWord() }.disabled(word.isEmpty)
        ForEach(draft.settings.words, id: \.self) { value in
            HStack {
                Text(verbatim: value)
                Spacer()
                Button("Remove", role: .destructive) { draft.removeWord(value); error = nil }
                    .accessibilityLabel(Text(String(localized: "Remove") + " " + value))
            }
        }
    }

    private func addWord() {
        guard !word.isEmpty else { return }
        guard draft.settings.addWord(word) else {
            error = String(localized: "Enter a new single word up to 40 characters. The list holds 32 words.")
            return
        }
        word = ""
        error = nil
    }
}
