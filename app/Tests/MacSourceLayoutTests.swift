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
        defaults.set(true, forKey: "vortx.streams.compactLabels")
        let profiles = ProfileStore.shared
        let id = UUID()
        let viewer = SourceBadgeViewer(profile: id.uuidString, prefix: SourceBadgeChoice.ownerPrefix("one"), epoch: 4)
        profiles.active = .init(id: id, isKids: false)
        profiles.sourceBadgeViewer = viewer
        let visit = profiles.editableBadgeVisit!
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
            let badges = PlayerSourceBadges(style: PlayerSourceBadges.Style(defaults: defaults), name: "Example", facts: facts, stream: stream,
                                            summary: "Dolby Vision")!
            precondition(badges.showsDetails && badges.sample?.badges.map(\.spec.id) == [
                "cached.cached", "warning.cam", "quality.4k", "codec.hevc", "source.web", "size"
            ], "Player uses the saved order for \(style)")
            precondition(badges.spoken?.contains("Dolby Vision") == false && badges.spoken?.contains("Unavailable") == true,
                         "Hidden detail stays out of VoiceOver, release stays in")
            let compact = paint(badges.line, width: 240)
            precondition(compact.pixelsHigh > wide.pixelsHigh)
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
