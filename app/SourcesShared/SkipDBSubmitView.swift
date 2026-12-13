import SwiftUI

/// Sheet for submitting or correcting skip segments to the keyless skip.vortx.tv worker. Opened from
/// the player while an episode is playing; pre-fills times from the current playhead so users can
/// scrub to the right point and tap Submit. The inline `skipDBEditBar` in PlayerScreen is the primary
/// editor on iOS/Mac; this sheet shares the `SegmentType` enum and stays available as a form-based path.
struct SkipDBSubmitView: View {
    let mediaType: String
    let isCurrent: @MainActor () -> Bool
    let imdbId: String
    let season: Int?
    let episode: Int?
    let episodeTitle: String
    let currentTimeSec: Double
    let durationSec: Double
    /// Already-resolved segments from the player (all sources). Shown so the user can tap one
    /// to correct it rather than re-entering times from scratch.
    let existingSegments: [SkipDBSegmentItem]
    let onSubmitted: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var selectedType: SegmentType = .intro
    @State private var startSec: Double
    @State private var endSec: Double
    @State private var submitting = false
    @State private var submitResult: SubmitResult?
    @State private var destinations: SkipDBClient.Destinations?
    @State private var presentation = UUID()

    enum SegmentType: String, CaseIterable, Identifiable {
        case intro, recap, outro, preview
        var id: String { rawValue }
        static func available(in mediaType: String) -> [Self] {
            allCases.filter { $0 != .recap || mediaType.lowercased() == "series" }
        }
        var label: String {
            switch self {
            case .intro: "Intro"
            case .recap: "Recap"
            case .outro: "Outro / Credits"
            case .preview: "Preview"
            }
        }
    }

    enum SubmitResult {
        case report(SkipDBClient.Report)
    }

    init(mediaType: String, isCurrent: @escaping @MainActor () -> Bool, imdbId: String, season: Int?, episode: Int?, episodeTitle: String,
         currentTimeSec: Double, durationSec: Double,
         existingSegments: [SkipDBSegmentItem], onSubmitted: @escaping () -> Void) {
        self.mediaType = mediaType
        self.isCurrent = isCurrent
        self.imdbId = imdbId
        self.season = season
        self.episode = episode
        self.episodeTitle = episodeTitle
        self.currentTimeSec = currentTimeSec
        self.durationSec = durationSec
        self.existingSegments = existingSegments
        self.onSubmitted = onSubmitted
        // Pre-fill start to current playhead; end to start + 30s as a sane default.
        _startSec = State(initialValue: max(0, currentTimeSec))
        _endSec = State(initialValue: min(max(0, currentTimeSec) + 30, durationSec > 0 ? durationSec : .infinity))
    }

    var body: some View {
        NavigationStack {
            Form {
                // macOS has no title/cancel toolbar items (the shared-window NSToolbar bridge is the
                // Beta 7 crash, so both are compiled out below); carry an in-content header so the
                // sheet stays labeled and dismissable on Mac.
                #if os(macOS)
                Section {
                    HStack {
                        Text("Submit skip segment").font(.headline)
                        Spacer()
                        Button("Cancel") { dismiss() }
                    }
                }
                #endif
                episodeSection
                if !editableSegments.isEmpty { existingSection.disabled(submitting) }
                inputSection.disabled(submitting)
                submitSection
            }
            .formStyle(.grouped)
            .onAppear {
                presentation = UUID()
                destinations = .configured()
                submitting = false
                submitResult = nil
            }
            .onDisappear { destinations = nil }
            .onValueChange(of: selectedType) { _ in submitResult = nil }
            .onValueChange(of: startSec) { _ in submitResult = nil }
            .onValueChange(of: endSec) { _ in submitResult = nil }
            // navigationTitle + the cancellation ToolbarItem bridge into the single shared window
            // NSToolbar on macOS and crash in _insertNewItemWithItemIdentifier; iOS/tvOS only.
            #if !os(macOS)
            .navigationTitle("Submit skip segment")
            #endif
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if !os(macOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            #endif
        }
    }

    // MARK: - Sections

    private var episodeSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(episodeTitle).font(.headline)
                if let season, let episode {
                    Text("Season \(season) · Episode \(episode)")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Text(imdbId).font(.caption.monospaced()).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
        }
    }

    private var editableSegments: [SkipDBSegmentItem] {
        existingSegments.filter { SegmentType.available(in: mediaType).contains($0.skipDBType) }
    }

    private var existingSection: some View {
        Section("Existing segments (tap to correct)") {
            ForEach(editableSegments) { seg in
                Button {
                    selectedType = seg.skipDBType
                    startSec = seg.startSec
                    endSec = seg.endSec
                    submitResult = nil
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(seg.label).foregroundStyle(.primary)
                            Text("\(formatTime(seg.startSec)) → \(formatTime(seg.endSec))")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "pencil").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var inputSection: some View {
        Section {
            Picker("Type", selection: $selectedType) {
                ForEach(SegmentType.available(in: mediaType)) { t in
                    Text(t.label).tag(t)
                }
            }
            timeRow("Start", seconds: $startSec)
            timeRow("End", seconds: $endSec)
            if durationSec > 0 {
                LabeledContent("Stream duration") {
                    Text(formatTime(durationSec))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Segment times (seconds)")
        } footer: {
            Text("Scrub to the right position in the player before opening this sheet to pre-fill the start time.")
        }
    }

    private var submitSection: some View {
        Section {
            if let destinations { Text(destinations.summary(for: edit)) }
            if let issue = edit.issue { Text(issue).foregroundStyle(.red) }
            Button {
                doSubmit()
            } label: {
                HStack {
                    Spacer()
                    if submitting {
                        ProgressView().controlSize(.small)
                        Text("Submitting…")
                    } else {
                        Text("Submit segment")
                    }
                    Spacer()
                }
            }
            .disabled(submitting || destinations == nil || !isCurrent() || edit.issue != nil || submitResult != nil)
            if case .report(let report) = submitResult { Text(report.message) }
        }
    }

    // MARK: - Time field

    @ViewBuilder private func timeRow(_ label: String, seconds: Binding<Double>) -> some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                TextField("sec", value: seconds, format: .number.precision(.fractionLength(1)))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 72)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                Text(formatTime(seconds.wrappedValue))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }
        }
    }

    // MARK: - Submit

    private var edit: SkipEditPolicy.Submission {
        .init(mediaType: mediaType, imdbId: imdbId, season: season, episode: episode, kind: selectedType.rawValue,
              startSeconds: startSec, endSeconds: endSec,
              durationMs: SkipEditPolicy.submissionDurationMs(playerDurationSeconds: durationSec, fallbackRuntimeSeconds: nil))
    }

    private func doSubmit() {
        let draft = edit
        let id = presentation
        let current: @MainActor () -> Bool = { presentation == id && destinations != nil && isCurrent() }
        guard let destinations, current(), !submitting, submitResult == nil, draft.issue == nil else { return }
        submitting = true
        Task { @MainActor in
            let report = await SkipDBClient.submit(draft, to: destinations, current: current)
            guard current() else { return }
            if report.stored {
                await SkipDBClient.invalidateCache(imdbId: imdbId, season: season,
                                                   episode: episode, durationSeconds: durationSec)
                guard current() else { return }
            }
            submitting = false
            submitResult = .report(report)
            if report.stored { onSubmitted() }
        }
    }

    // MARK: - Helpers

    private func formatTime(_ sec: Double) -> String {
        guard sec.isFinite, sec >= 0, sec <= Double(Int32.max) else { return "–" }
        let s = Int(sec)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// A resolved segment surfaced to the submit view so the user can tap to correct it.
struct SkipDBSegmentItem: Identifiable {
    let id: String
    let label: String
    let skipDBType: SkipDBSubmitView.SegmentType
    let startSec: Double
    let endSec: Double
}
