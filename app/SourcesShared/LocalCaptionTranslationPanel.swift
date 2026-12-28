import SwiftUI
#if canImport(Translation) && (os(iOS) || os(macOS))
import Translation
#endif
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

/// A preview has no player authority. Only the original selection can adopt it.
struct LocalCaptionDraft: Sendable, Identifiable {
    let id = UUID()
    let label: String
    let cues: [SubtitleCue]

    init(_ lines: [SubtitleTimedCue], label: String) throws {
        try LocalCaptionTranslation.validate(lines)
        self.label = label
        cues = lines.map {
            SubtitleCue(start: Double($0.startMs) / 1000, end: Double($0.endMs) / 1000, text: $0.text)
        }
    }
}

@MainActor final class LocalCaptionSelection {
    let draft: LocalCaptionDraft
    let session: CaptionReadingSession
    let original: UUID
    let key: String
    private var seeking = false

    init(_ draft: LocalCaptionDraft, session: CaptionReadingSession, original: UUID, key: String, offset: Int64) {
        self.draft = draft
        self.session = session
        self.original = original
        self.key = key
        session.playback.use(draft.cues)
        update(offset: offset)
    }

    func update(offset: Int64) {
        let delta = Int(offset) - session.playback.delayTenths
        if delta != 0 { session.playback.adjust(tenths: delta) }
        if !seeking { session.refresh(language: "") }
    }

    func sample(_ seconds: Double, settled: Bool) {
        if !settled {
            seeking = true
            session.playback.refresh(clock: .nan, language: "", hasNativeSecond: true, read: { nil })
        } else if seeking {
            seeking = false
            guard session.matches(session.scope) else { session.retire(); return }
            session.playback.refresh(clock: seconds, language: "", hasNativeSecond: session.nativeSecond, read: { nil })
        } else {
            session.sample(clock: seconds, language: "")
        }
    }
}

/// Use the existing second-caption renderer, on the same accepted media clock. A native second track or
/// an independent reading aid always takes precedence. A lost original revokes the entire display.
@MainActor struct LocalCaptionOverlay: View {
    let selection: LocalCaptionSelection
    let scope: CaptionReadingSession.Scope?
    let occupied: Bool
    let offset: @MainActor () -> Int64?
    let retire: @MainActor () -> Void

    var body: some View {
        ZStack {
            if !occupied, offset() != nil {
                CaptionReadingOverlay(session: selection.session, playback: selection.session.playback,
                                      scope: scope, retire: retire)
            }
        }
        .task(id: scope) {
            while !Task.isCancelled {
                guard selection.session.matches(scope), let value = offset() else {
                    selection.session.retire()
                    retire()
                    return
                }
                if selection.session.playback.delayTenths != Int(value) { selection.update(offset: value) }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            }
        }
    }
}

@MainActor struct LocalCaptionRequest: Identifiable {
    let id = UUID()
    let data: Data
    let permits: @Sendable () -> Bool
    let current: @MainActor () -> Bool
    let available: @MainActor () -> Bool
    let apply: @MainActor (LocalCaptionDraft?) -> Bool
    let off: @MainActor () -> Void

    static func make(scope: CaptionReadingSession.Scope, player: any PlayerEngine, original: UUID, key: String,
                     data: Data, selection: Binding<LocalCaptionSelection?>, offset: @escaping @MainActor () -> Int64?,
                     occupied: @escaping @MainActor () -> Bool, off: @escaping @MainActor () -> Void) -> Self? {
        guard let authority = CaptionReadingSession(scope: scope, player: player) else { return nil }
        let current: @MainActor () -> Bool = {
            authority.matches(scope) && CaptionReadingSession.eligible(scope.viewer) && offset() != nil
        }
        guard current() else { return nil }
        if let old = selection.wrappedValue, old.original != original || old.key != key || !old.session.matches(scope) {
            old.session.retire()
            selection.wrappedValue = nil
        }
        let available: @MainActor () -> Bool = { !occupied() && !authority.nativeSecond }
        let apply: @MainActor (LocalCaptionDraft?) -> Bool = { draft in
            guard current(), let value = offset() else { return false }
            var next: LocalCaptionSelection?
            if let draft {
                guard available(), let display = CaptionReadingSession(scope: scope, player: player),
                      display.matches(scope) else { return false }
                next = LocalCaptionSelection(draft, session: display, original: original, key: key, offset: value)
                guard display.playback.hasCompanion else { return false }
            }
            selection.wrappedValue?.session.retire()
            selection.wrappedValue = next
            return true
        }
        return Self(data: data, permits: authority.permitsUse, current: current, available: available, apply: apply,
                    off: { if available(), apply(nil) { off() } })
    }
}

@MainActor struct LocalCaptionTranslationPanel: View {
    let request: LocalCaptionRequest
    @Binding var selection: LocalCaptionSelection?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var draft: LocalCaptionDraft?
    @State private var index = 0
    @State private var pending: Task<Void, Never>?
    @State private var notice: String?
    @State private var closed = false
    #if os(tvOS)
    @StateObject private var transfer = TVSubtitleTransfer()
    #else
    @State private var picking = false
    #endif
    #if canImport(Translation) && (os(iOS) || os(macOS))
    @State private var languages: [Locale.Language] = []
    @State private var source = Locale.Language(identifier: "en")
    @State private var target = Locale.Language(identifier: "es")
    @State private var checked: [Locale.Language] = []
    #endif

    private var current: Bool { !closed && request.permits() && request.current() }
    private var live: Bool { phase == .active && current }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Translate local subtitles").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { close() }
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("For this play only. The original stays selected. No cloud translation or language downloads.")
                        .font(.callout).foregroundStyle(.secondary)
                    if let notice { Text(verbatim: notice).font(.callout) }
                    if pending != nil {
                        ProgressView("Preparing captions on this device…")
                        Button("Cancel") { cancel() }
                    } else {
                        if let draft { preview(draft); Divider() }
                        #if canImport(Translation) && (os(iOS) || os(macOS))
                        if #available(iOS 26, macOS 26, *) { installedControls }
                        #endif
                        Text("Use an existing translated file with its own lines and times.")
                            .font(.callout).foregroundStyle(.secondary)
                        #if os(tvOS)
                        fileTransfer
                        #else
                        Button("Choose a translated file") { if live { picking = true } }
                        #endif
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
        }
        .padding()
        .privacySensitive()
        .opacity(live ? 1 : 0)
        .accessibilityHidden(!live)
        .allowsHitTesting(live)
        .onAppear {
            if draft == nil { index = 0; draft = selection?.draft }
        }
        .task {
            while !Task.isCancelled {
                guard current else { close(); return }
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        .onDisappear {
            #if !os(tvOS)
            if picking { return }
            #endif
            retire()
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 560, minHeight: 390, idealHeight: 580)
        #endif
        #if os(tvOS)
        .frame(maxWidth: 1200)
        .onExitCommand { if transfer.phase == .idle { close() } else { transfer.cancel() } }
        .onChange(of: phase) { if phase != .active { transfer.cancel(); cancel() } }
        #else
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            guard current else { close(); return }
            switch result {
            case .success(let url):
                prepare { permits in
                    let file = try SubtitleCuePreview.picked(url, at: 0, permits: permits)
                    return try .init(file.cues, label: String(localized: "Translated file"))
                }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { notice = failure }
            }
        }
        #endif
    }

    @ViewBuilder private func preview(_ value: LocalCaptionDraft) -> some View {
        let cue = value.cues[index]
        Text(verbatim: value.label + " · \(index + 1) / \(value.cues.count)")
            .font(.headline).accessibilityAddTraits(.isHeader)
        Text(verbatim: cue.text).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
        Text(verbatim: SubtitleLineComparison.time(Int64((cue.start * 1000).rounded())) + " → " +
             SubtitleLineComparison.time(Int64((cue.end * 1000).rounded())))
            .font(.callout.monospacedDigit()).environment(\.layoutDirection, .leftToRight)
        HStack {
            Button("Previous cue") { if live, index > 0 { index -= 1 } }.disabled(index == 0)
            Button("Next cue") { if live, index + 1 < value.cues.count { index += 1 } }
                .disabled(index + 1 == value.cues.count)
        }
        if !request.available() {
            Text("Second captions and pinyin take priority. Turn them off to show a translation.")
        } else if selection?.draft.id != value.id {
            Button("Show alongside original") {
                guard live, request.apply(value) else { notice = failure; return }
                notice = nil
            }
            .buttonStyle(.borderedProminent)
        }
        if selection != nil {
            Button("Show original only") { if live { _ = request.apply(nil) } }
        }
        Button("Clear translation") {
            if live, request.apply(nil) { draft = nil; index = 0; notice = nil }
        }
        if request.available() {
            Button("Turn off both captions") {
                if live { request.off(); close() }
            }
        }
    }

    private var failure: String {
        String(localized: "Could not prepare these captions. Check the language pair or choose a plain UTF-8 SRT or WebVTT file.")
    }

    private func prepare(_ make: @escaping @Sendable (@escaping @Sendable () -> Bool) async throws -> LocalCaptionDraft) {
        guard current, pending == nil else { return }
        notice = nil
        let permit = request.permits
        pending = Task {
            let worker = Task.detached(priority: .utility) { try await make(permit) }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard current, !Task.isCancelled else { return }
            pending = nil
            switch result {
            case .success(let value):
                index = 0
                draft = value
                notice = String(localized: "Preview ready. Your current captions are unchanged.")
            case .failure: notice = failure
            }
        }
    }

    #if canImport(Translation) && (os(iOS) || os(macOS))
    private func label(_ language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }

    @available(iOS 26, macOS 26, *)
    @ViewBuilder private var installedControls: some View {
        if languages.count >= 2 {
            Picker("From", selection: $source) {
                ForEach(languages, id: \.self) { language in Text(verbatim: label(language)).tag(language) }
            }
            Picker("To", selection: $target) {
                ForEach(languages, id: \.self) { language in Text(verbatim: label(language)).tag(language) }
            }
            if checked == [source, target] {
                Button("Translate on this device") {
                    guard live else { return }
                    let data = request.data, from = source, to = target, title = label(source) + " → " + label(target)
                    prepare { permits in
                        let input = try SubtitleCuePreview.mounted(data, at: 0, tenths: 0, permits: permits)
                        let output = try await LocalCaptionTranslation.installed(input.cues, from: from, to: to,
                                                                                permits: permits)
                        return try .init(output, label: title)
                    }
                }
            } else {
                Button("Check selected languages") {
                    guard live, source != target else { return }
                    let from = source, to = target
                    pending = Task {
                        let status = await LanguageAvailability().status(from: from, to: to)
                        guard current, !Task.isCancelled else { return }
                        pending = nil
                        checked = status == .installed ? [from, to] : []
                        notice = status == .installed ? nil :
                            String(localized: "This pair is unavailable offline. Choose a translated file.")
                    }
                }
                .disabled(source == target)
            }
        } else {
            Button("Choose translation languages") {
                guard live else { return }
                pending = Task {
                    let list = await LocalCaptionTranslation.languages()
                    guard current, !Task.isCancelled else { return }
                    pending = nil
                    languages = list.sorted { label($0).localizedStandardCompare(label($1)) == .orderedAscending }
                    guard languages.count >= 2 else { notice = failure; return }
                    source = languages.first { $0.languageCode?.identifier == "en" } ?? languages[0]
                    target = languages.first { $0.languageCode?.identifier == "es" && $0 != source }
                        ?? (languages[0] == source ? languages[1] : languages[0])
                }
            }
        }
    }
    #endif

    #if os(tvOS)
    @ViewBuilder private var fileTransfer: some View {
        switch transfer.phase {
        case .idle, .closed, .unavailable, .unreadable:
            if transfer.phase != .idle { Text("Transfer ended. Scan a new code to try again.") }
            Text("Local HTTP is unencrypted. Use a trusted network only.").font(.callout)
            Button("Receive a translated file from a phone") {
                guard live else { return }
                transfer.start(live: { live }, permitsUse: request.permits) { file in
                    guard live, pending == nil else { file.retire(); return }
                    prepare { permits in
                        defer { file.retire() }
                        let input = try SubtitleCuePreview.mounted(file.source.data, at: 0, tenths: 0,
                            permits: { permits() && file.source.permitsUse() })
                        return try .init(input.cues, label: String(localized: "Translated file"))
                    }
                }
            }
        case .waiting:
            Text("Scan with a phone on your home network. The code expires in two minutes.")
            if let image = transfer.qrImage { TVSubtitleTransferCode(image: image) }
        case .starting, .checking: ProgressView()
        case .review(let count):
            Text("Received \(count) subtitle cues. Only continue if you sent them.")
            if let ticket = transfer.ticket {
                Button("Preview translated file") { if live { transfer.confirm(ticket) } }
            }
        }
        if transfer.ticket != nil { Button("Cancel") { transfer.cancel() } }
    }
    #endif

    private func cancel() {
        pending?.cancel()
        pending = nil
    }

    private func retire() {
        closed = true
        cancel()
        draft = nil
        #if os(tvOS)
        transfer.cancel()
        #endif
    }

    private func close() { retire(); dismiss() }
}
