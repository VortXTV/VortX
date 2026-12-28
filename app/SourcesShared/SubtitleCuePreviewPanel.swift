import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
import os

/// The system save panel can outlive the sheet that opened it. Recheck the original permission at handoff.
private struct CueSidecarDocument: FileDocument {
    static let type = UTType(filenameExtension: "srt", conformingTo: .data) ?? .data
    static var readableContentTypes: [UTType] { [type] }
    let data: Data
    let permits: @Sendable () -> Bool
    private let active = OSAllocatedUnfairLock(initialState: true)

    init(data: Data, permits: @escaping @Sendable () -> Bool) {
        self.data = data
        self.permits = permits
    }

    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func revoke() { active.withLock { $0 = false } }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard active.withLock({ $0 }), permits() else { throw CocoaError(.userCancelled) }
        return FileWrapper(regularFileWithContents: data)
    }
}
#endif

struct SubtitleCuePreviewRequest: Identifiable {
    let id = UUID()
    let position: Int64
    let current: @MainActor () -> Bool
    let display: @MainActor (String) -> String
    let permits: @Sendable () -> Bool
    struct Mounted {
        let data: Data
        let initialTenths: Int64
        let apply: @MainActor (Int64) -> Bool
    }
    let mounted: Mounted?
}

/// The mounted file supports Apply through the original player. Only a separate pick supports export.
/// No preview action changes the playback clock.
@MainActor
struct SubtitleCuePreviewPanel: View {
    let request: SubtitleCuePreviewRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var draft: SubtitleCuePreview?
    @State private var notice: String?
    @State private var closed = false
    @State private var busy = false
    @State private var operation: Task<Void, Never>?
    @State private var peaks: [Double]?
    #if os(tvOS)
    private enum Control { case done, offset, previous, next, earlier, later }
    @FocusState private var focused: Control?
    #else
    @State private var picking = false
    @State private var choosingAudio = false
    @State private var audioFile: URL?
    @State private var audioID = UUID()
    @State private var measured: AudioWindow?
    @State private var audioFailed = false
    @State private var exporting = false
    @State private var document: CueSidecarDocument?
    private struct AudioWindow: Hashable {
        let url: URL
        let id: UUID
        let range: Range<Int64>
    }
    private var audioWindow: AudioWindow? {
        guard let url = audioFile, let range = draft?.window else { return nil }
        return .init(url: url, id: audioID, range: range)
    }
    #endif

    private var current: Bool { !closed && request.current() && request.permits() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Subtitle preview").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { close() }
                    #if os(tvOS)
                    .focused($focused, equals: .done)
                    #else
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            if busy { ProgressView() }
            if let notice {
                Text(verbatim: notice).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let draft {
                        editor(draft)
                        Divider()
                    }
                    #if !os(tvOS)
                    fileActions
                    #endif
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .disabled(busy)
            }
        }
        .padding()
        .privacySensitive()
        .opacity(phase == .active && !closed ? 1 : 0)
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 580, minHeight: 380, idealHeight: 640)
        #elseif os(tvOS)
        .frame(maxWidth: 1320)
        .onExitCommand { close() }
        #endif
        .task {
            if request.mounted != nil, draft == nil, !busy { load(nil) }
            while !Task.isCancelled {
                guard current else { close(); return }
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        .onDisappear { retire() }
        #if !os(tvOS)
        .fileImporter(isPresented: $picking, allowedContentTypes: choosingAudio ? [.wav] : [.data]) { result in
            guard current else { close(); return }
            switch result {
            case .success(let url):
                if choosingAudio {
                    peaks = nil
                    audioFailed = false
                    audioID = UUID()
                    audioFile = url
                }
                else { load(url) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { notice = SubtitleTimingContract.N_FILE_UNREADABLE.text }
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: CueSidecarDocument.type,
                      defaultFilename: "Subtitles.srt") { result in
            document?.revoke()
            document = nil
            guard current else { close(); return }
            switch result {
            case .success: notice = String(localized: "Saved a plain UTF-8 SRT file.")
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    notice = String(localized: "Could not save the file. Try again.")
                }
            }
        }
        .task(id: audioWindow) { await readWaveform() }
        #endif
    }

    @ViewBuilder private func editor(_ preview: SubtitleCuePreview) -> some View {
        let cue = preview.selected
        HStack {
            Text("Cue").font(.headline)
            Text(verbatim: "\(preview.index + 1) / \(preview.cues.count)").monospacedDigit()
            Spacer()
            Text(verbatim: "UTF-8").font(.caption.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
        Text(verbatim: request.display(cue.text))
            .font(.body.weight(.medium)).frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        Text(verbatim: SubtitleLineComparison.time(cue.startMs) + " → " + SubtitleLineComparison.time(cue.endMs))
            .font(.callout.monospacedDigit())
            .environment(\.layoutDirection, .leftToRight)
        #if os(tvOS)
        SubtitleCueRuler(preview: preview, peaks: nil)
        #else
        SubtitleCueRuler(preview: preview, peaks: measured == audioWindow ? peaks : nil)
        #endif
        navigation(preview)
        #if !os(tvOS)
        if preview.cues.count > 1 {
            Slider(value: Binding(get: { Double(preview.index) }, set: { value in
                if current, value.isFinite { draft?.seek(to: Int(value.rounded())) }
            }), in: 0...Double(preview.cues.count - 1), step: 1)
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityLabel("Cue position")
            .accessibilityValue(Text(verbatim: "\(preview.index + 1) / \(preview.cues.count)"))
        }
        #endif
        let offset = SubtitleTimingMath.delayText(tenths: preview.tenths) + " s"
        HStack {
            Text("Total offset")
            Text(verbatim: offset).font(.headline.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
        .accessibilityAdjustableAction { change in shift(change == .increment ? 1 : -1) }
        #if os(tvOS)
        .padding(12)
        .background(.primary.opacity(focused == .offset ? 0.16 : 0), in: Capsule())
        .focusable()
        .focused($focused, equals: .offset)
        .onMoveCommand { direction in
            switch direction {
            case .left: shift(-1)
            case .right: shift(1)
            case .up: focused = preview.index > 0 ? .previous : preview.cues.count > 1 ? .next : .done
            case .down: focused = preview.canNudge(-1) ? .earlier : .later
            default: break
            }
        }
        .onAppear { focused = .offset }
        #endif
        #if os(tvOS)
        Text("Press left or right on Total offset to move all cues by 0.1 s.")
            .font(.callout).foregroundStyle(.secondary)
        HStack(spacing: 16) { shifts(preview) }
        #else
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { shifts(preview) }
            VStack(alignment: .leading, spacing: 8) { shifts(preview) }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        #endif
        if !preview.exportable, let mounted = request.mounted {
            Button("Apply timing") {
                guard current, mounted.apply(preview.tenths) else {
                    notice = String(localized: "Wait for playback to settle, then try again.")
                    return
                }
                close()
            }
            .disabled(preview.tenths == mounted.initialTenths)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        #if os(tvOS)
        Text("To save a copy or compare a WAV file, open your subtitles on iPhone, iPad or Mac.")
            .font(.callout).foregroundStyle(.secondary)
        #endif
    }

    private func navigation(_ preview: SubtitleCuePreview) -> some View {
        HStack(spacing: 16) {
            Button("Previous cue") { if current { draft?.move(-1) } }
                .disabled(preview.index == 0)
                #if os(tvOS)
                .focused($focused, equals: .previous)
                #else
                .keyboardShortcut(.upArrow, modifiers: [])
                #endif
            Button("Next cue") { if current { draft?.move(1) } }
                .disabled(preview.index + 1 >= preview.cues.count)
                #if os(tvOS)
                .focused($focused, equals: .next)
                #else
                .keyboardShortcut(.downArrow, modifiers: [])
                #endif
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }

    @ViewBuilder private func shifts(_ preview: SubtitleCuePreview) -> some View {
        Button(SubtitleTimingContract.R_STEP_EARLIER_FINE.text) { shift(-1) }
            .disabled(!preview.canNudge(-1))
            #if os(tvOS)
            .focused($focused, equals: .earlier)
            #else
            .keyboardShortcut(.leftArrow, modifiers: [])
            #endif
        Button(SubtitleTimingContract.R_STEP_LATER_FINE.text) { shift(1) }
            .disabled(!preview.canNudge(1))
            #if os(tvOS)
            .focused($focused, equals: .later)
            #else
            .keyboardShortcut(.rightArrow, modifiers: [])
            #endif
        Button("Undo") { if current { notice = nil; draft?.undo() } }
            .disabled(!preview.canUndo)
            #if !os(tvOS)
            .keyboardShortcut("z", modifiers: .command)
            #endif
    }

    private func shift(_ direction: Int) {
        guard current, !busy else { return }
        notice = nil
        draft?.nudge(direction)
    }

    private func load(_ url: URL?) {
        guard current, !busy else { return }
        busy = true
        notice = nil
        draft = nil
        #if !os(tvOS)
        audioFile = nil
        audioFailed = false
        peaks = nil
        #endif
        let request = request
        operation = Task {
            let work = Task.detached(priority: .userInitiated) { () throws -> SubtitleCuePreview in
                #if !os(tvOS)
                if let url { return try .picked(url, at: request.position, permits: request.permits) }
                #endif
                guard let mounted = request.mounted else { throw CocoaError(.fileReadUnknown) }
                return try .mounted(mounted.data, at: request.position, tenths: mounted.initialTenths, permits: request.permits)
            }
            defer { busy = false }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard current, !Task.isCancelled else { return }
            switch result {
            case .success(let value):
                draft = value
            case .failure:
                #if os(tvOS)
                notice = String(localized: "Couldn’t preview these cues. Send a plain UTF-8 SRT file with valid cue times.")
                #else
                notice = String(localized: "Choose plain UTF-8 SRT or WebVTT with valid cue times, up to 8 MiB and 12,000 cues.")
                #endif
            }
        }
    }

    #if !os(tvOS)
    @ViewBuilder private var fileActions: some View {
        if let draft {
            if draft.exportable {
                Button("Export plain SRT") { save(draft) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Text("The new copy includes your offset. Playback and the original file stay unchanged.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("To export, choose the original subtitle file below and adjust its timing in a new preview.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            Button("Choose a WAV reference") { choosingAudio = true; picking = true }
                .buttonStyle(.bordered)
            if audioFailed {
                Text("No usable audio in this window. Choose a local 16-bit PCM WAV with matching timing.")
                    .font(.callout)
            } else if audioFile == nil {
                Text("Optional. Compare the cues with a local 16-bit PCM WAV starting at the same time as the video.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if peaks == nil { ProgressView() }
            if audioFile != nil {
                Button("Remove audio reference") { audioFile = nil; peaks = nil }
            }
            Divider()
        }
        Text("Choose your own plain UTF-8 SRT or WebVTT file. Embedded, licensed and streamed subtitles cannot be exported.")
            .font(.callout).foregroundStyle(.secondary)
        Button("Choose subtitle file") { choosingAudio = false; picking = true }
            .buttonStyle(.bordered).controlSize(.large)
    }

    private func readWaveform() async {
        audioFailed = false
        peaks = nil
        guard let selected = audioWindow, current else { return }
        let permits = request.permits
        let work = Task.detached(priority: .utility) {
            try SubtitleCueWaveform.read(selected.url, window: selected.range, permits: permits)
        }
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        guard !Task.isCancelled, selected == audioWindow, current else { return }
        measured = selected
        peaks = try? result.get()
        audioFailed = peaks == nil
    }

    private func save(_ draft: SubtitleCuePreview) {
        guard current, !busy, !exporting else { return }
        notice = nil
        busy = true
        let permits = request.permits
        operation = Task {
            defer { busy = false }
            let work = Task.detached(priority: .userInitiated) { try draft.export(permits: permits) }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard !Task.isCancelled, current else { return }
            guard let data = try? result.get() else {
                notice = String(localized: "Could not save the file. Try again.")
                return
            }
            document = CueSidecarDocument(data: data, permits: permits)
            exporting = true
        }
    }
    #endif

    private func retire() {
        closed = true
        operation?.cancel()
        draft = nil
        peaks = nil
        #if !os(tvOS)
        document?.revoke()
        document = nil
        exporting = false
        picking = false
        audioFile = nil
        #endif
    }

    private func close() {
        retire()
        dismiss()
    }
}

private struct SubtitleCueRuler: View {
    let preview: SubtitleCuePreview
    let peaks: [Double]?

    var body: some View {
        let range = preview.window
        let start = SubtitleLineComparison.time(range.lowerBound), end = SubtitleLineComparison.time(range.upperBound)
        VStack(spacing: 4) {
            Canvas { context, size in
                for i in 0...10 {
                    let x = size.width * CGFloat(i) / 10
                    let tick = CGRect(x: x, y: 0, width: 1, height: i.isMultiple(of: 5) ? 15 : 8)
                    context.fill(Path(tick), with: .color(.secondary))
                }
                if let peaks, let maximum = peaks.max(), maximum > 0 {
                    let stride = size.width / CGFloat(peaks.count)
                    for (index, peak) in peaks.enumerated() where peak > 0 {
                        let half = 20 * peak / maximum
                        let bar = CGRect(x: CGFloat(index) * stride, y: 40 - half, width: stride * 0.8, height: half * 2)
                        context.fill(Path(bar), with: .color(.primary.opacity(0.8)))
                    }
                }
                for mark in preview.markers(width: size.width) {
                    let selected = mark.index == preview.index
                    let rect = CGRect(x: mark.left, y: size.height - (selected ? 15 : 7),
                                      width: max(1, mark.right - mark.left), height: selected ? 15 : 7)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2),
                                 with: .color(selected ? .primary : .secondary.opacity(0.7)))
                    if selected {
                        context.fill(Path(CGRect(x: mark.left, y: 0, width: 2, height: size.height)),
                                     with: .color(.accentColor))
                        let badge = context.resolve(Text(verbatim: "#\(mark.index + 1)").font(.caption.bold()))
                        let width = badge.measure(in: size).width
                        let x = mark.left + width + 5 <= size.width ? mark.left + 5 : max(0, mark.left - width - 5)
                        context.draw(badge, at: CGPoint(x: x, y: size.height - 17), anchor: .bottomLeading)
                    }
                }
            }
            .frame(height: peaks == nil ? 68 : 106)
            HStack {
                Text(verbatim: start)
                Spacer()
                Text(verbatim: end)
            }
            .font(.caption.monospacedDigit())
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(peaks == nil ? Text("Cue timeline") : Text("Cue timeline with audio waveform"))
        .accessibilityValue(Text(verbatim: start + " → " + end))
    }
}
