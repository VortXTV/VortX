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
        print("PASS full-width and wrapped Mac badge rows, including fractional placement and following content")
    }
}
