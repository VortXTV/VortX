import SwiftUI
import UniformTypeIdentifiers

/// Keep the aid opposite the original caption. No input surface, animation,
/// translation service or new playback clock is involved.
@MainActor struct CaptionReadingOverlay: View {
    let session: CaptionReadingSession
    @ObservedObject var playback: CaptionReadingPlayback
    let scope: CaptionReadingSession.Scope?
    let retire: @MainActor () -> Void
    @Environment(\.scenePhase) private var phase
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1

    var body: some View {
        ZStack {
            if phase == .active, playback.pinyin != nil || playback.companion != nil,
               session.matches(scope), !session.nativeSecond {
                let look = SubtitleStyle.activeLook
                #if os(tvOS)
                let points = max(28, CGFloat(look.points) * 0.7)
                #else
                let points = max(16, CGFloat(look.points) * 0.36)
                #endif
                GeometryReader { viewport in
                    VStack(spacing: 4) {
                        if let text = playback.pinyin {
                            Text(verbatim: text).font(.system(size: points * textScale, weight: .medium))
                                .accessibilityLabel(Text("Pinyin") + Text(verbatim: ", " + text))
                        }
                        if let text = playback.companion {
                            Text(verbatim: text).font(.system(size: points * textScale, weight: .semibold))
                                .accessibilityLabel(Text("Local second subtitle") + Text(verbatim: ", " + text))
                        }
                    }
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: look.adjustments.position(in: viewport.size) == .top ? .bottom : .top)
                }
            }
        }
        .privacySensitive()
        .allowsHitTesting(false)
        .task(id: scope) {
            // A paused player can lose its physical load, output route or profile
            // without a new media-clock event. Check authority only, never advance it.
            while !Task.isCancelled {
                guard session.matches(scope) else { session.retire(); retire(); return }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }
}

@MainActor struct CaptionReadingPanel: View {
    let session: CaptionReadingSession
    @ObservedObject var playback: CaptionReadingPlayback
    let language: String
    let current: @MainActor () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var words: [CaptionReading.Word]?
    @State private var review: CaptionReading.Line?
    @State private var reviewID = UUID()
    @State private var checking = true
    @State private var showing = true
    @State private var notice: String?
    @State private var loading = false
    @State private var pending: Task<Void, Never>?
    #if os(tvOS)
    @StateObject private var transfer = TVSubtitleTransfer()
    @Environment(\.scenePhase) private var phase
    #else
    @State private var picking = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Chinese reading").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Toggle("Show pinyin", isOn: Binding(get: { playback.enabled }, set: { value in
                        guard current() else { return }
                        playback.setPinyin(value)
                        session.refresh(language: language)
                    }))
                    .toggleStyle(.switch)
                    Text("Mandarin readings use on-device text. Names and characters with several readings may be wrong. Image-only and some system subtitles have no readable text.")
                        .font(.callout).foregroundStyle(.secondary)
                    if session.nativeSecond {
                        Text("Turn off the player’s second subtitle to see pinyin or a local second subtitle.")
                    }
                    if let notice { Text(verbatim: notice).font(.callout.weight(.medium)) }
                    Divider()
                    reviewSection
                    Divider()
                    companionSection
                    Divider()
                    Text("My glossary").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("Only words you save are kept for this profile on this device. The second file and reading settings last for this playback.")
                        .font(.callout).foregroundStyle(.secondary)
                    if let words {
                        if words.isEmpty { Text("Choose a word from a caption to save it here.").foregroundStyle(.secondary) }
                        ForEach(words.filter { session.permits($0) }) { word in wordButton(word, saved: true) }
                    } else {
                        Text("Your glossary is unavailable.")
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 12)
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 430, idealWidth: 540, minHeight: 380, idealHeight: 600)
        #elseif os(tvOS)
        .frame(maxWidth: 1200)
        .onExitCommand { if transfer.phase == .idle { dismiss() } else { transfer.cancel() } }
        .onChange(of: phase) { if phase != .active { transfer.cancel() } }
        #endif
        .privacySensitive()
        .onAppear {
            showing = true
            if current() { words = session.savedWords }
        }
        .onValueChange(of: playback.maskRevision) { _ in
            review = nil
            reviewID = UUID()
            words = current() ? session.savedWords : nil
        }
        .task {
            // A full-screen sheet can suspend the underlying overlay, including
            // while paused. The open review and file transfer have their own guard.
            while !Task.isCancelled {
                guard current() else {
                    pending?.cancel()
                    #if os(tvOS)
                    transfer.cancel()
                    #else
                    picking = false
                    #endif
                    words = nil
                    review = nil
                    session.retire()
                    dismiss()
                    return
                }
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        .task(id: reviewID) {
            guard current() else { return }
            checking = true
            let result = await CaptionReading.read(session.reviewText ?? "", language: language)
            guard !Task.isCancelled, current() else { return }
            review = result
            checking = false
        }
        .onDisappear {
            showing = false
            pending?.cancel()
            #if os(tvOS)
            transfer.cancel()
            #endif
        }
        #if !os(tvOS)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            guard showing, current() else { return }
            switch result {
            case .success(let url):
                importFile { CaptionReadingFile.local(url) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { notice = SubtitleTimingContract.N_FILE_UNREADABLE.text }
            }
        }
        #endif
    }

    private var reviewSection: some View {
        Group {
            Text("Review a line").font(.headline).accessibilityAddTraits(.isHeader)
            Button("Read current caption") { reviewID = UUID() }
                .disabled(checking)
            if checking {
                ProgressView()
            } else if let review {
                if review.partial { Text("Some characters have no available reading.").foregroundStyle(.secondary) }
                ForEach(review.words.filter { session.permits($0) }) { word in
                    wordButton(word, saved: words?.contains(word) == true)
                }
            } else {
                Text("Pause on a Chinese text caption, then read the line here.").foregroundStyle(.secondary)
            }
        }
    }

    private func wordButton(_ word: CaptionReading.Word, saved: Bool) -> some View {
        Button {
            guard current(), session.permits(word) else { return }
            if let updated = session.save(word, saved: !saved) {
                words = updated
                notice = nil
            } else { notice = String(localized: "Couldn’t change your glossary. It holds up to 200 words.") }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: word.han).font(.title3.weight(.semibold))
                    Text(verbatim: word.pinyin).font(.body)
                }
                Spacer()
                Image(systemName: saved ? "bookmark.fill" : "bookmark").accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .disabled(words == nil)
        .accessibilityLabel(Text(verbatim: word.han + ", " + word.pinyin))
        .accessibilityHint(saved ? Text("Remove from glossary") : Text("Save to glossary"))
    }

    private var companionSection: some View {
        Group {
            Text("Local second subtitle").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Choose a timed file in another language for this video. The file follows the video clock with its own delay. No translation is generated.")
                .font(.callout).foregroundStyle(.secondary)
            if loading {
                ProgressView("Checking your subtitles…")
                Button("Cancel") { pending?.cancel(); loading = false }
            } else {
                #if os(tvOS)
                transferControls
                #else
                Button("Choose subtitle file") { if current() { picking = true } }
                #endif
            }
            if playback.hasCompanion {
                Text("Second subtitle delay").font(.headline)
                Text(verbatim: String(format: "%+.1f s", Double(playback.delayTenths) / 10)).monospacedDigit()
                ViewThatFits {
                    HStack { delayControls }
                    VStack(alignment: .leading) { delayControls }
                }
                Button("Remove second file", role: .destructive) {
                    guard current() else { return }
                    playback.removeCompanion()
                }
            }
        }
    }

    @ViewBuilder private var delayControls: some View {
        Button("Earlier  −0.1s") { adjust(-1) }.disabled(playback.delayTenths <= -1200)
        Button("Later  +0.1s") { adjust(1) }.disabled(playback.delayTenths >= 1200)
        Button("Reset") { adjust(-playback.delayTenths) }.disabled(playback.delayTenths == 0)
    }

    private func adjust(_ tenths: Int) {
        guard current() else { return }
        playback.adjust(tenths: tenths)
        session.refresh(language: language)
    }

    private func importFile(retire: @escaping @Sendable () -> Void = {},
                            read: @escaping @Sendable () -> Result<Data, ViewerSubtitleFile.Failure>) {
        guard showing, current() else { retire(); return }
        pending?.cancel()
        notice = nil
        loading = true
        let permit = session.permitsUse
        pending = Task {
            let result = await CaptionReadingFile.prepare(permit: permit, retire: retire, read: read)
            guard !Task.isCancelled, showing, current() else { return }
            loading = false
            switch result {
            case .success(let cues) where !cues.isEmpty:
                playback.use(cues)
                session.refresh(language: language)
            case .failure(.tooBig): notice = SubtitleTimingContract.N_FILE_TOO_BIG.text
            default: notice = SubtitleTimingContract.N_FILE_UNREADABLE.text
            }
        }
    }

    #if os(tvOS)
    @ViewBuilder private var transferControls: some View {
        switch transfer.phase {
        case .idle, .unavailable, .unreadable, .closed:
            if transfer.phase == .unavailable {
                Text("Check your home network and allow local network access for this app.")
            } else if transfer.phase == .unreadable {
                Text(SubtitleTimingContract.N_FILE_UNREADABLE.text)
            } else if transfer.phase == .closed {
                Text("Transfer ended. Scan a new code to try again.")
            }
            Text("Local HTTP is unencrypted. Use a trusted network only.").foregroundStyle(.secondary)
            Button("Receive a second file from a phone") {
                guard current(), phase == .active else { return }
                transfer.start(live: { showing && current() && phase == .active }, permitsUse: session.permitsUse) { file in
                    importFile(retire: { file.retire() }) {
                        file.source.permitsUse() ? .success(file.source.data) : .failure(.unreadable)
                    }
                }
            }
        case .waiting:
            Text("Scan with a phone on your home network. The code expires in two minutes.")
            if let image = transfer.qrImage { TVSubtitleTransferCode(image: image) }
        case .starting, .checking:
            ProgressView()
        case .review(let count):
            Text("Received \(count) subtitle cues. Only continue if you sent them.")
            if let ticket = transfer.ticket {
                Button("Use as second subtitle") {
                    guard current(), phase == .active else { transfer.cancel(); return }
                    transfer.confirm(ticket)
                }
            }
        }
        if transfer.ticket != nil { Button("Cancel") { transfer.cancel() } }
    }
    #endif
}

/// The same bounded reader and parser as the primary caption path. This copy
/// stays in memory and never enters track selection, pooling or timing uploads.
enum CaptionReadingFile {
    static func local(_ url: URL) -> Result<Data, ViewerSubtitleFile.Failure> {
        ViewerSubtitleFile.read(contentsOf: url).flatMap { bytes in
            ViewerSubtitleFile.load(bytes, fileName: url.lastPathComponent).map { $0.source.data }
        }
    }

    static func prepare(permit: @escaping @Sendable () -> Bool, retire: @escaping @Sendable () -> Void = {},
                        read: @escaping @Sendable () -> Result<Data, ViewerSubtitleFile.Failure>) async
        -> Result<[SubtitleCue], ViewerSubtitleFile.Failure> {
        let worker = Task.detached(priority: .userInitiated) { () -> Result<[SubtitleCue], ViewerSubtitleFile.Failure> in
            defer { retire() }
            guard !Task.isCancelled, permit() else { return .failure(.unreadable) }
            return read().flatMap { data in
                guard !Task.isCancelled, permit() else { return .failure(.unreadable) }
                let cues = SubtitleCueRenderer.parse(data: data)
                guard !Task.isCancelled, permit(), !cues.isEmpty else { return .failure(.unreadable) }
                return .success(cues)
            }
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
