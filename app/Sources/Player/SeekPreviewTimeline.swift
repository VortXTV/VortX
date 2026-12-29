import Foundation

extension SeekPreviewWindow {
    init?(duration: Double, timeline: SkipTimeline, pending: Bool, personal: [Range<Double>]) {
        // During duration retirement the last boundary can outlive its spans.
        // A partial timeline cannot tell us which side of the scene this tile is on.
        guard duration.isFinite, duration > 0, !pending, !timeline.hasIncompleteCache,
              timeline.protectedUntil.isFinite,
              timeline.protectedUntil <= (timeline.protectedScenes.map(\.upperBound).max() ?? 0) else { return nil }
        var ranges = timeline.protectedScenes + personal
        for segment in timeline.segments where segment.kind == .credits || segment.kind == .preview {
            guard segment.start.isFinite, segment.end.isFinite, segment.start < segment.end else { return nil }
            ranges.append(segment.start..<segment.end)
        }
        self.init(duration: duration, pending: false, protected: ranges,
                  hasHiddenScenes: !timeline.protectedScenes.isEmpty || !personal.isEmpty)
    }
}
