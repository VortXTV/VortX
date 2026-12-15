import SwiftUI

// Signature stubs for scripts/test-source-row-views.sh. Each mirrors the real declaration's name, labels,
// defaults and isolation (Theme.swift, GlassStyle.swift and the ranker's peripheral boundaries), so the real
// source row views type check per platform SDK without building the app. Behavior is irrelevant here.

enum Theme {
    enum Palette {
        static let textPrimary = Color.white, textSecondary = Color.gray, textTertiary = Color.gray
        @MainActor static var accent: Color { .orange }
    }
    enum Space { static let md: CGFloat = 20 }
    enum Radius { static let card: CGFloat = 16 }
    @MainActor enum Typography {
        static var cardTitle: Font { .headline }
        static var label: Font { .caption }
        static var eyebrow: Font { .caption2 }
    }
}

enum VortXGlassRole { case badge }

enum VortXGlass {
    static let normalTint = 0.10
    static let barFillAlpha = normalTint
    static let badgeFillAlpha = normalTint
    struct Shadow {
        let radius: CGFloat
        static let bar = Shadow(radius: 22)
        static let flat = Shadow(radius: 0)
    }
    enum Tone { case lift, scrim }
}

extension View {
    func vortxGlass<S: InsettableShape>(
        in shape: S,
        fillAlpha: Double = VortXGlass.barFillAlpha,
        highlight: Double = 0.14,
        shadow: VortXGlass.Shadow = .bar,
        tone: VortXGlass.Tone = .lift,
        materialOpacity: Double = 1,
        role: VortXGlassRole? = nil
    ) -> some View {
        background(shape.fill(Theme.Palette.accent.opacity(fillAlpha)))
    }
}

// The ranker's peripheral boundaries (same shape as RankingCacheConcurrencyTests.swift).
extension CoreStream {
    var playableURL: URL? { url.flatMap(URL.init(string:)) }
    var isYouTubeTrailer: Bool { url == nil && infoHash == nil && ytId != nil }
}
enum ProfileStore { nonisolated static func activeIsKids() -> Bool { false } }
struct RankingAudioSnapshot { let audioLanguages: [String] }
enum TrackPreferences {
    @TaskLocal static var audioLanguagesOverride: [String]?
    static var current: RankingAudioSnapshot { RankingAudioSnapshot(audioLanguages: audioLanguagesOverride ?? []) }
}
