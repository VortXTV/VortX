import SwiftUI
import AppKit

@main @MainActor
enum MacSourceLayoutTests {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let palette = SourceBadgeColours(accent: "#D97706", glass: false, style: "tinted", tints: [:])
        let row = SourceBadgeRow(quality: "4K", addon: "Example", torrent: false, cached: true,
            pills: ["UPSCALED"], facts: ["HEVC", "1.88 GB", "JA RU"], device: "mac", languageCodes: ["ja", "ru"])
        precondition(row.tail.map(\.id) == ["codec.hevc", "size", "languages"])
        let lines = SourceBadgeLines(row: row, palette: palette, pinned: false)
        let theme = ThemeManager.shared
        func paint<V: View>(_ view: V, width: CGFloat) -> NSBitmapImageRep {
            let renderer = ImageRenderer(content: view
                .environmentObject(theme)
                .environment(\.colorScheme, .dark)
                .frame(width: width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color.black))
            renderer.scale = 2
            guard let image = renderer.cgImage else { preconditionFailure("Missing badge render") }
            return NSBitmapImageRep(cgImage: image)
        }
        // The same card renders rich badges and the compact or profile-restricted fallback.
        func card(_ selected: Bool, _ focused: Bool, on background: Color, summary: String = "4K · WEB · 7.29 GB") -> NSBitmapImageRep {
            paint(PlayerSourceCard(name: "Source 1", summary: summary, badges: nil,
                                   selected: selected, focused: focused).background(background), width: 280)
        }
        func pixel(_ image: NSBitmapImageRep, _ y: Int, x: Int? = nil) -> NSColor {
            image.colorAt(x: x ?? image.pixelsWide / 2, y: y)!.usingColorSpace(.sRGB)!
        }
        func colour(_ image: NSBitmapImageRep, _ y: Int) -> String {
            let color = pixel(image, y)
            return SourceBadgeColours.hex([color.redComponent, color.greenComponent, color.blueComponent])
        }
        func samples(of swatch: Color, in image: NSBitmapImageRep) -> Int {
            // Send the reference swatch through the same display profile as the card.
            let reference = pixel(paint(swatch.frame(height: 8), width: 8), 8)
            var matches = 0
            for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: image.pixelsWide, by: 2) where pixel(image, y, x: x) == reference {
                    matches += 1
                }
            }
            return matches
        }
        let neutral = SourceRowBadge(text: "UNAVAILABLE")
        let playerNotice = paint(neutral.environment(\.isPlayerSourceCard, true), width: 160)
        precondition(samples(of: Theme.Palette.textPrimary, in: playerNotice) > 5,
                     "Player release and classic pills need primary ink over the tinted card")
        precondition(samples(of: Theme.Palette.textSecondary, in: paint(neutral, width: 160)) > 5,
                     "Detail badges keep their own secondary ink")
        let idle = card(false, false, on: .white)
        let dark = card(false, false, on: .black)
        let focused = card(false, true, on: .black)
        let playing = card(true, false, on: .black)
        let face = colour(idle, 20)
        precondition(SourceBadgeColours.contrast("#FFFFFF", face) >= 4.5 && face == colour(dark, 20),
                     "An idle source needs its own dark face even over white video")
        precondition(colour(idle, 2) == "#FFFFFF" && colour(dark, 2) == "#000000", "Keep a gap between cards")
        let idleContrast = SourceBadgeColours.contrast(colour(dark, 8), colour(dark, 20))
        precondition(idleContrast >= 3 && colour(focused, 8) == "#FFFFFF",
                     "Separate idle cards with a rim and mark remote focus clearly, idle contrast \(idleContrast)")
        precondition(colour(playing, 8) != colour(dark, 8), "Keep the current choice visible without focus")
        precondition(idle.pixelsHigh >= 2 * 44 && idle.pixelsHigh == focused.pixelsHigh,
                     "Preserve a full touch target without a jump on focus")
        let long = String(repeating: "2160p WEB HEVC 7.29 GB ", count: 10)
        precondition(card(true, true, on: .white, summary: long).pixelsHigh > idle.pixelsHigh * 2,
                     "Even the current choice wraps its full summary")
        print("PASS bright and dark frames, selection, focus, spacing, wrapping and idle rim contrast \(idleContrast)")
        let wide = paint(lines, width: 960)
        let narrow = paint(lines, width: 240)
        precondition(wide.pixelsHigh > 24 && wide.pixelsHigh <= 60, "All badges should fit on one wide line")
        precondition(narrow.pixelsHigh > wide.pixelsHigh, "Small windows should wrap the badges")
        // An exactly fitting last item used to rewrap at placement and overlap the next line.
        for width in [192.0, 240, 276.5, 362.5, 444, 508, 600, 960] {
            let image = paint(VStack(alignment: .leading, spacing: 6) {
                lines
                Color.green.frame(height: 5)
            }.padding(.leading, 3.5), width: width)
            let lastGap = image.pixelsHigh - 16
            let marker = image.pixelsHigh - 5
            for x in stride(from: 10, to: image.pixelsWide - 1, by: 3) {
                let gap = image.colorAt(x: x, y: lastGap)!.usingColorSpace(.sRGB)!
                let line = image.colorAt(x: x, y: marker)!.usingColorSpace(.sRGB)!
                precondition(max(gap.redComponent, gap.greenComponent, gap.blueComponent) < 0.05,
                             "Badge overflow at \(width) points")
                precondition(line.greenComponent > 0.4, "Missing separator in source render")
            }
        }
        let suite = "MacSourceLayoutTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let profiles = ProfileStore.shared
        let id = UUID()
        let viewer = SourceBadgeViewer(profile: id.uuidString, prefix: SourceBadgeChoice.ownerPrefix("one"), epoch: 4)
        profiles.active = .init(id: id, isKids: false)
        profiles.sourceBadgeViewer = viewer
        let visit = profiles.editableBadgeVisit!
        precondition(PlayerSourceBadges.Style(defaults: defaults)?.compact == false)
        precondition(PlayerSourceBadges.Style(defaults: defaults)?.showSourceExplanations == false)
        defaults.set(false, forKey: "vortx.streams.compactLabels")
        precondition(PlayerSourceBadges.Style(defaults: defaults)?.compact == false)
        defaults.set(true, forKey: "vortx.streams.compactLabels")
        precondition(PlayerSourceBadges.Style(defaults: defaults)?.compact == true)
        let facts = SourceRowFacts(quality: "4K", pills: ["DV", "CAM"],
            facts: ["WEB", "HEVC", "8.3 GB"], showsCached: true, languageCodes: [], flavorTags: [], size: "8.3 GB")
        let stream = try! JSONDecoder().decode(CoreStream.self, from: Data(#"{"name":"Example"}"#.utf8))
        var previous: SourceBadgePack?
        for style in SourceBadgeChoice.styles {
            var layout = SourceBadgeLayout.preset(.technical)
            layout.toggle("range")
            let pack = SourceBadgePack(choice: .init(style: style), layout: layout)
            precondition(SourceBadgePack.replace(pack, expected: previous, visit: visit, current: profiles.editableBadgeVisit, defaults: defaults))
            previous = pack
            func playerRow() -> PlayerSourceBadges {
                PlayerSourceBadges(style: PlayerSourceBadges.Style(defaults: defaults), name: "Example", facts: facts, stream: stream,
                                   summary: "Dolby Vision", sourceNotes: { "Reported codec fits hardware" })!
            }
            let badges = playerRow()
            precondition(badges.spoken?.contains("Reported codec fits hardware") == false)
            defaults.set(true, forKey: "vortx.streams.showSourceExplanations")
            let explained = playerRow()
            precondition(explained.spoken?.contains("Reported codec fits hardware") == true)
            precondition(paint(explained.line, width: 240).pixelsHigh > paint(badges.line, width: 240).pixelsHigh)
            defaults.set(false, forKey: "vortx.streams.showSourceExplanations")
            precondition(playerRow().spoken == badges.spoken)
            precondition(badges.showsDetails && badges.sample?.badges.map(\.spec.id) == [
                "cached.cached", "warning.cam", "quality.4k", "codec.hevc", "source.web", "size"
            ], "Player uses the saved order for \(style)")
            precondition(badges.spoken?.contains("Dolby Vision") == false && badges.spoken?.contains("Unavailable") == true,
                         "Hidden detail stays out of VoiceOver, release stays in")
            let compact = paint(badges.line, width: 240)
            precondition(compact.pixelsHigh > wide.pixelsHigh)
            if let palette = badges.palette {
                let current = paint(PlayerSourceCard(name: "Example", summary: "4K", badges: badges,
                                                     selected: true, focused: true), width: 240)
                let plate = SourceBadgeColours.colour(palette.look("cached", highlighted: true).plate)
                precondition(samples(of: plate, in: current) > 250,
                             "Paint the validated cached badge plate on the focused player card")
            }
            profiles.active = .init(id: id, isKids: true)
            precondition(!badges.showsDetails && badges.spoken == nil && PlayerSourceBadges.Style(defaults: defaults) == nil)
            profiles.active = .init(id: id, isKids: false)
            profiles.needsPicker = true
            precondition(!badges.showsDetails && profiles.editableBadgeVisit == nil)
            profiles.needsPicker = false
            profiles.pinChallenge = profiles.active
            precondition(!badges.showsDetails && profiles.editableBadgeVisit == nil)
            profiles.pinChallenge = nil
            profiles.sourceBadgeViewer = SourceBadgeViewer(profile: id.uuidString, prefix: viewer.prefix, epoch: 5)
            precondition(!badges.showsDetails && badges.spoken == nil)
            profiles.sourceBadgeViewer = viewer
        }
        print("PASS real player badge rendering, spoken order, child, picker, PIN and account switch")
        print("PASS full-width and wrapped Mac badge rows, including fractional placement and following content")
    }
}
