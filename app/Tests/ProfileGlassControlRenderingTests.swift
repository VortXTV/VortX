import AppKit
import SwiftUI

// This fixture compiles exact production GlassStyle and ChipButtonStyle, root tab components,
// and the adopted production compact shell. RAM-only theme glue is generated
// from current ThemeManager members; it neither opens preferences nor creates app owners.
@main @MainActor
enum ProfileGlassControlRenderingTests {
    static var checks = 0
    static func check(_ result: Bool, _ message: String) {
        precondition(result, message)
        checks += 1
    }
    static func render<V: View>(_ view: V, width: Int, height: Int) -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bitmapFormat: [], bytesPerRow: 0, bitsPerPixel: 0)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }
    static func rgb(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> NSColor {
        bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
    }
    static func delta(_ a: NSColor, _ b: NSColor) -> Double {
        Double(abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
            + abs(a.blueComponent - b.blueComponent))
    }
    @MainActor
    static func checkActionInk(_ dark: NSColor, _ bright: NSColor, _ label: String) {
        let ink = luminance(NSColor(Theme.Palette.onAccent).usingColorSpace(.sRGB)!)
        for background in [dark, bright] {
            let fill = luminance(background)
            let ratio = (max(fill, ink) + 0.05) / (min(fill, ink) + 0.05)
            check(ratio >= 4.5, "\(label) text contrast is \(ratio) over \(background)")
        }
    }
    static func luminance(_ value: NSColor) -> Double {
        func linear(_ c: CGFloat) -> Double {
            let c = Double(c)
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(value.redComponent) + 0.7152 * linear(value.greenComponent)
            + 0.0722 * linear(value.blueComponent)
    }
    static func face(active: Bool, reduced: Bool, contrast: Bool, enabled: Bool, backdrop: Color) -> some View {
        ZStack {
            backdrop
            Color.clear.frame(width: 120, height: 56)
                .vortxGlassControl(in: RoundedRectangle(cornerRadius: 12, style: .continuous), active: active)
                .disabled(!enabled)
        }
        .frame(width: 180, height: 110)
        // These public, underscored writable environment hooks are fixture-only. The installed SDK
        // exposes read-only public accessibility values plus these setters; no system setting changes.
        .environment(\._accessibilityReduceTransparency, reduced)
        .environment(\._colorSchemeContrast, contrast ? .increased : .standard)
    }
    static func menu() -> some View {
        CinemaTabBarChrome {
            HStack(spacing: 0) {
                ForEach(["Home", "Library", "Search", "More"], id: \.self) { title in
                    Button {} label: {
                        CinemaCompactTabLabel(title: title, icon: "house", selected: title == "Home")
                    }.buttonStyle(.plain)
                }
            }
        }
    }
    // AppKit's detached cacheDisplay can return a fully transparent bitmap for a
    // ScrollView. ImageRenderer draws the SwiftUI bar and backdrop. Measure the
    // scroll layout independently because its native pixels can be omitted.
    private static func renderShell<V: View>(_ view: V) -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(width: 390, height: 844)
        guard let image = renderer.cgImage else { preconditionFailure("compact shell render unavailable") }
        return NSBitmapImageRep(cgImage: image)
    }
    private final class ShellLayout {
        var viewport: CGFloat = -1
        var reserved: CGFloat = -1
        var menuHeight: CGFloat = -1
        var content: CGFloat = -1
    }
    private static func screen(_ layout: ShellLayout) -> some View {
        // Match the GeometryReader in measuredTabContent at the real call site.
        GeometryReader { view in
            let _ = layout.viewport = view.size.height
            let _ = layout.reserved = view.safeAreaInsets.bottom
            ScrollView {
                Color.blue.frame(height: 1200).background {
                    GeometryReader { content in
                        let _ = layout.content = content.size.height
                        Color.clear
                    }
                }
            }
            .background(Color(.sRGB, red: 1, green: 0, blue: 1).ignoresSafeArea(.container, edges: .bottom))
        }
    }
    private static func measuredMenu(_ layout: ShellLayout) -> some View {
        menu().background {
            GeometryReader { bar in
                let _ = layout.menuHeight = bar.size.height
                Color.clear
            }
        }
    }

    private static func click(_ panel: NSPanel, x: Int, y: Int) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
            panel.sendEvent(event)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.012))
        }
    }

    // The title can truncate. All actions must fit at their natural width
    // and take a single click, even near the edges of the visible glass.
    private static func checkUpNext() {
        final class Taps { var credits = 0, play = 0, source = 0 }
        for width in [272, 327, 480] {
            let taps = Taps()
            let card = PlayerUpNextCard(
                details: AnyView(Text("S3 E12 · The long journey back to the station").lineLimit(1)),
                compact: false, chooseSource: { taps.source += 1 },
                watchCredits: { taps.credits += 1 }, goToNextEpisode: { taps.play += 1 })
                .frame(width: CGFloat(width), height: 210, alignment: .bottom)
                .environment(\.locale, Locale(identifier: "en_US"))
                .environment(\.layoutDirection, .leftToRight)
                .environmentObject(ThemeManager.shared)
            let panel = NSPanel(contentRect: NSRect(x: -5000, y: -5000, width: width, height: 210),
                                styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = NSHostingView(rootView: card)
            panel.orderBack(nil)
            defer { panel.orderOut(nil) }
            panel.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            click(panel, x: width < 480 ? width - 90 : width - 325, y: width < 480 ? 88 : 35)
            check(taps.source == 1 && taps.credits == 0 && taps.play == 0,
                  "Choose Source at \(width) should fire alone")
            for (index, offset) in [0, -30, 30].enumerated() {
                click(panel, x: width - 184 + offset, y: 35)
                check(taps.credits == index + 1 && taps.play == index,
                      "Watch Credits at \(width), offset \(offset) should fire alone")
                click(panel, x: width - 65 + offset, y: 35)
                check(taps.credits == index + 1 && taps.play == index + 1,
                      "Play Now at \(width), offset \(offset) should fire alone")
            }
        }
    }

    // Deliver to our own offscreen panel only. A Button with clear padding
    // can pass centre-only tests while clicks on its visible face fall through.
    private static func checkMacPresses() {
        final class Presses {
            var watch = 0, play = 0, row = 0, download = 0
            var counts: [Int] { [watch, play, row, download] }
        }
        let presses = Presses()
        let tested = VStack(spacing: 0) {
            Button { presses.watch += 1 } label: {
                Label("Watch in 1080p", systemImage: "play.fill")
            }
            .buttonStyle(PrimaryActionStyle())
            .frame(height: 80)
            Button { presses.play += 1 } label: { Label("Play", systemImage: "play.fill") }
                .buttonStyle(HeroPlayButtonStyle())
                .frame(width: 400, height: 80)
            HStack(spacing: 10) {
                Button { presses.row += 1 } label: {
                    HStack {
                        Image(systemName: "play.circle.fill")
                        Text("Source")
                        Spacer()
                    }.padding(20).frame(width: 340, height: 84)
                }
                .buttonStyle(iOSSourceRowFocusStyle(reduceTransparency: false, highContrast: false))
                .contextMenu { Button("Options") {} }
                Button { presses.download += 1 } label: {
                    Image(systemName: "arrow.down.circle").frame(width: 50, height: 50).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.frame(height: 100)
        }
        .frame(width: 440, height: 260)
        .environmentObject(ThemeManager.shared)
        let panel = NSPanel(contentRect: NSRect(x: -5000, y: -5000, width: 440, height: 260),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: tested)
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        panel.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.10))
        let tests: [(Int?, [Int], [Int])] = [
            (0, [145, 220, 295], [202, 220, 238]),
            (1, [34, 170, 220, 265, 406], [122, 140, 158]),
            (2, [33, 52, 160, 310, 347], [27, 50, 73]),
            (3, [391, 401, 414], [50]),
            (nil, [6, 365, 433], [50])
        ]
        var missed: [String] = []
        for (target, xs, ys) in tests {
            for x in xs {
                for y in ys {
                    var expected = presses.counts
                    if let target { expected[target] += 1 }
                    click(panel, x: x, y: y)
                    if presses.counts != expected { missed.append("\(target ?? -1) at \(x),\(y)") }
                }
            }
        }
        print("Mac first presses \(presses.counts) missed \(missed)")
        check(missed.isEmpty, "Wrong first press \(missed)")
    }
    private static func checkArtwork() {
        // Run the TV face helpers on the Mac host. Sample the text band, including nested badges.
        // Shadows around text and the focus stroke must not be needed for the reading contrast.
        var minimum = Double.infinity, failures = 0, count = 0
        let secondary = luminance(NSColor(Theme.Palette.textSecondary).usingColorSpace(.sRGB)!)
        let primary = luminance(NSColor(Theme.Palette.textPrimary).usingColorSpace(.sRGB)!)
        for option in ThemeManager.accents {
            ThemeManager.shared.accentID = option.id
            let backgrounds = [Color.white, .yellow, .cyan, Color(.sRGB, red: 1, green: 0, blue: 1), .black]
            let modes = backgrounds.map { ($0, false, false) } + [
                (Color.white, true, false), (.black, true, false), (.white, false, true), (.black, false, true)
            ]
            for (backdrop, reduced, contrast) in modes {
                let sample = VStack(spacing: 12) {
                    Color.clear.frame(width: 134, height: 44)
                        .vortxTVChip(selected: false, tint: Theme.Palette.accent)
                        .frame(height: 66)
                    Color.clear.frame(width: 134, height: 38)
                        .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)
                        .frame(width: 150, height: 66).vortxTVArtwork(in: RoundedRectangle(cornerRadius: 12))
                    Color.clear.frame(width: 150, height: 66)
                        .overlay { Theme.Palette.textPrimary.opacity(0.88).frame(width: 8, height: 24).offset(x: 24) }
                        .vortxTVArtwork(in: RoundedRectangle(cornerRadius: 12))
                    Color.clear.frame(width: 150, height: 66)
                        .vortxTVArtwork(in: RoundedRectangle(cornerRadius: 12), focused: true)
                    Color.clear.frame(width: 150, height: 66)
                        .vortxTVArtwork(in: RoundedRectangle(cornerRadius: 12)).environment(\.hasGlassAncestor, true)
                    Color.clear.frame(width: 134, height: 44)
                        .vortxTVChip(selected: true, tint: Theme.Palette.accent)
                        .frame(height: 66)
                }
                .frame(width: 190, height: 456)
                .background(backdrop)
                .environment(\._accessibilityReduceTransparency, reduced)
                .environment(\._colorSchemeContrast, contrast ? .increased : .standard)
                .environmentObject(ThemeManager.shared)
                let bitmap = render(sample, width: 190, height: 456)
                for row in 0..<6 {
                    let ink = row == 5 ? luminance(NSColor(Theme.Palette.onAccent).usingColorSpace(.sRGB)!)
                        : row < 2 ? primary : secondary
                    for dy in [-7, 0, 7] {
                        let fill = luminance(rgb(bitmap, 95, row * 78 + 33 + dy))
                        let ratio = (max(fill, ink) + 0.05) / (min(fill, ink) + 0.05)
                        minimum = min(minimum, ratio)
                        count += 1
                        if row == 2 {
                            let locked = luminance(rgb(bitmap, 119, row * 78 + 33 + dy))
                            let lockedRatio = (locked + 0.05) / (fill + 0.05)
                            count += 1
                            minimum = min(minimum, lockedRatio)
                            if lockedRatio < 4.5 { failures += 1 }
                        }
                        if ratio < 4.5 {
                            if failures < 4 { print("FAIL artwork", option.id, backdrop, row, dy, ratio) }
                            failures += 1
                        }
                    }
                }
            }
        }
        print("TV artwork control and source contrast, samples", count, "minimum", minimum, "failures", failures)
        if failures > 0 { exit(1) }
        ThemeManager.shared.accentID = "vortx"
    }

    private static func renderSourceControls(in out: String) throws {
        func chip(_ label: String, _ systemImage: String, selected: Bool = false) -> some View {
            Label(label, systemImage: systemImage)
                .font(Theme.Typography.label)
                .padding(.horizontal, Theme.Space.md).padding(.vertical, Theme.Space.xs + 2)
                .foregroundStyle(selected ? Theme.Palette.onAccent : Theme.Palette.textPrimary)
                .vortxGlassInk(!selected)
                .vortxTVChip(selected: selected, tint: Theme.Palette.accent)
        }
        let controls = VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                chip("Surprise me", "shuffle")
                chip("Watch Party", "person.2.fill")
                chip("Play from start", "arrow.counterclockwise")
                chip("Queue", "text.badge.plus")
            }
            HStack(spacing: 14) {
                chip("Quality", "chevron.up.chevron.down")
                chip("Player", "play.rectangle")
                chip("Audio", "captions.bubble")
                chip("Download", "arrow.down.circle")
                chip("All sources", "list.bullet", selected: true)
                chip("Re-find sources", "arrow.clockwise")
            }
            HStack {
                Text("4K").font(.caption.bold()).padding(7)
                    .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)
                    .overlay(Capsule().strokeBorder(Theme.Palette.accent))
                Text("SAMPLE PROVIDER").font(.caption.weight(.semibold)).padding(7)
                    .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)
                Text("HDR · 7.1 · 18 GB").font(Theme.Typography.label)
                Spacer()
            }
            .padding(14).foregroundStyle(Theme.Palette.textPrimary)
            .vortxTVArtwork(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .padding(18)
        .frame(width: 850, height: 244)
        .background(LinearGradient(colors: [.yellow, .white, .cyan, .pink], startPoint: .leading, endPoint: .trailing))
        .environmentObject(ThemeManager.shared)
        let bitmap = render(controls, width: 850, height: 244)
        try bitmap.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: out + "/artwork-controls.png"))
    }

    private static func checkDialogControls() {
        check(VortXGlass.dialogItemTint == 0.50, "Only dialog items take the stronger profile tint")
        let theme = ThemeManager.shared
        let oldAccent = theme.accentID, oldOLED = theme.oled
        defer { theme.accentID = oldAccent; theme.oled = oldOLED }
        for oled in [true, false] {
            theme.oled = oled
            for option in ThemeManager.accents {
                theme.accentID = option.id
                func dialog(_ backdrop: Color) -> NSBitmapImageRep {
                    render(ZStack {
                        backdrop
                        HStack(spacing: 16) {
                            Color.clear.frame(width: 80, height: 44)
                                .vortxGlassChip(selected: false, tint: Theme.Palette.accent)
                            Color.clear.frame(width: 80, height: 44)
                                .vortxGlassChip(selected: true, tint: Theme.Palette.accent)
                        }
                        .frame(width: 220, height: 96)
                        .vortxDialogSurface()
                    }, width: 220, height: 96)
                }
                let light = dialog(.white), dark = dialog(.black)
                let canvas = NSColor(Theme.Palette.canvas).usingColorSpace(.sRGB)!
                check(delta(rgb(light, 6, 6), canvas) < 0.05, "The form covers the presenting screen")
                check(delta(rgb(light, 6, 6), rgb(dark, 6, 6)) < 0.03, "Background text must not bleed through")
                let idle = rgb(light, 62, 48), selected = rgb(light, 158, 48)
                check(delta(idle, canvas) > 0.14, "An unselected dialog item has a visible face")
                check(delta(idle, selected) > 0.13, "Selection stays distinct from an idle item")
                check(1.05 / (luminance(idle) + 0.05) >= 4.5, "White dialog label contrast for \(option.id) on \(oled) \(idle)")
                checkActionInk(selected, rgb(dark, 158, 48), "Selected dialog item \(option.id)")
                // A selected chip's rim must follow the curve, including at its sides.
                for x in [118, 197] {
                    check(delta(rgb(light, x, 37), canvas) < 0.22, "Selection must stay inside the capsule for \(option.id), OLED \(oled)")
                }

                // The TV path normally shades bright posters. In an editor, match the
                // profile tint even when a chip is inside another tinted card.
                let tv = render(HStack(spacing: 16) {
                    Theme.Palette.accent.opacity(VortXGlass.dialogItemTint).frame(width: 80, height: 44)
                    Color.clear.frame(width: 80, height: 44)
                        .vortxTVChip(selected: false, tint: Theme.Palette.accent)
                    Color.clear.frame(width: 80, height: 44)
                        .vortxTVChip(selected: false, tint: Theme.Palette.accent)
                        .vortxCinemaCard()
                    Color.clear.frame(width: 80, height: 44)
                        .vortxTVChip(selected: true, tint: Theme.Palette.accent)
                }.frame(width: 408, height: 88).vortxDialogSurface(), width: 408, height: 88)
                let reference = rgb(tv, 60, 44), tvSelected = rgb(tv, 348, 44)
                for x in [156, 252] {
                    let tvIdle = rgb(tv, x, 44)
                    check(delta(tvIdle, reference) < 0.05, "TV dialog tint must match one profile wash for \(option.id), OLED \(oled)")
                    check(1.05 / (luminance(tvIdle) + 0.05) >= 4.5, "TV dialog text contrast for \(option.id)")
                    check(delta(tvIdle, tvSelected) > 0.13, "TV selection must be distinct from an idle chip")
                }
                checkActionInk(tvSelected, selected, "Selected TV and standard dialog items \(option.id)")
            }
        }
    }

    static func main() throws {
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = CommandLine.arguments[1], out = CommandLine.arguments[2]
        let source = try String(contentsOfFile: root + "/app/SourcesiOS/iOSRootView.swift", encoding: .utf8)
        let adopted = source.contains("struct CinemaCompactNavigationShell<")
        if adopted {
            check(source.contains("CinemaCompactNavigationShell {"), "shipping compact branch uses rendered shell")
        } else {
            print("NOTE shared compact shell is generated proposal; shipping safe-area routing is source-checked only")
            check(source.contains(".safeAreaInset(edge: .bottom, spacing: 0) { bottomTabBarRow }"),
                  "shipping compact branch contains the intended inset")
        }
        checkDialogControls()
        checkArtwork()
        try renderSourceControls(in: out)
        checkMacPresses()
        checkUpNext()
        for backdrop in [Color.white, Color.black, Color.yellow] {
            let bar = render(ZStack {
                backdrop
                Color.clear.frame(width: 142, height: 48).vortxNavigationGlass(in: Capsule())
            }, width: 180, height: 110)
            let disc = render(ZStack {
                backdrop
                Color.clear.frame(width: 44, height: 44).vortxNavigationDisc()
            }, width: 180, height: 110)
            let party = render(ZStack {
                backdrop
                Button(action: {}) { Color.clear.frame(width: 75, height: 23) }
                    .buttonStyle(ChipButtonStyle(profileTinted: true, overArtwork: true))
            }, width: 180, height: 110)
            for control in [disc, party] {
                check(delta(rgb(bar, 90, 55), rgb(control, 90, 55)) < 0.04,
                      "toolbar actions use the menu's backing over \(backdrop)")
            }
        }
        let foreground = NSColor(Theme.Palette.textPrimary).usingColorSpace(.sRGB)!
        for oled in [false, true] {
            ThemeManager.shared.oled = oled
            for option in ThemeManager.accents {
                ThemeManager.shared.accentID = option.id
                for active in [false, true] {
                    for mode in ["normal", "reduced", "contrast"] {
                        let reduced = mode == "reduced", contrast = mode == "contrast"
                        let dark = render(face(active: active, reduced: reduced, contrast: contrast,
                                               enabled: true, backdrop: .black), width: 180, height: 110)
                        let bright = render(face(active: active, reduced: reduced, contrast: contrast,
                                                 enabled: true, backdrop: .white), width: 180, height: 110)
                        let a = rgb(dark, 90, 55), b = rgb(bright, 90, 55)
                        if reduced || contrast {
                            check(delta(a, b) < 0.025 && b.alphaComponent >= 0.98,
                                  "opaque \(option.id)/oled=\(oled)/active=\(active)/\(mode) ignores backdrop")
                            let fg = luminance(active ? NSColor(Theme.Palette.onAccent).usingColorSpace(.sRGB)! : foreground), bg = luminance(b)
                            check((max(fg, bg) + 0.05) / (min(fg, bg) + 0.05) >= 4.5,
                                  "accessible control ink in \(option.id)/\(mode)")
                        } else if active {
                            checkActionInk(a, b, "selected \(option.id), OLED \(oled)")
                            check((0.25...0.74).contains(delta(a, b)),
                                  "selection has a clear profile fill and still transmits the scene in \(option.id): \(a), \(b)")
                        } else {
                            check(delta(a, b) > 2.30 && b.redComponent > 0.78,
                                  "glass keeps the scene visible in \(option.id)/active=\(active)")
                        }
                    }
                }
            }
        }
        for option in ThemeManager.accents {
            ThemeManager.shared.accentID = option.id
            let sample: (Color) -> NSColor = { backdrop in
                let view = ZStack {
                    backdrop
                    Color.clear.frame(width: 90, height: 44)
                        .vortxGlassProminent(in: RoundedRectangle(cornerRadius: 14))
                }.frame(width: 120, height: 66)
                return rgb(render(view, width: 120, height: 66), 60, 33)
            }
            let a = sample(.black), b = sample(.white)
            checkActionInk(a, b, "primary \(option.id)")
            let accent = NSColor(Theme.Palette.accent).usingColorSpace(.sRGB)!
            check(delta(a, accent) < 0.19 && delta(b, accent) < 0.19 && (0.08...0.29).contains(delta(a, b)),
                  "prominent \(option.id) stays filled over both bright and dark backgrounds")
        }
        // Imported highlights may be white even when the validated accent needs white ink.
        let importedBase = Color(.sRGB, white: 96.0 / 255, opacity: 1)
        ThemeManager.shared.localAppearance = .init(
            accent: importedBase, bright: .white, onAccent: .white, canvas: .black,
            surface1: .black, surface2: .black, surface3: .black, hairline: .gray, focusRing: .white,
            playerAccent: importedBase, oled: true, textScale: 1, isCurrent: { true })
        for background in [Color.white, .black] {
            let selected = render(face(active: true, reduced: false, contrast: false,
                                       enabled: true, backdrop: background), width: 180, height: 110)
            let primary = render(ZStack {
                background
                Color.clear.frame(width: 100, height: 48)
                    .vortxGlassProminent(in: Capsule(), tint: Theme.Palette.accentBright)
            }, width: 180, height: 110)
            for panel in [selected, primary] {
                check(1.05 / (luminance(rgb(panel, 90, 55)) + 0.05) >= 4.5,
                      "imported accent must not put light ink on a white highlight")
            }
        }
        ThemeManager.shared.localAppearance = nil
        for enabled in [true, false] {
            ThemeManager.shared.accentID = "ocean"
            let blue = render(face(active: true, reduced: false, contrast: false, enabled: enabled, backdrop: .white),
                              width: 180, height: 110)
            ThemeManager.shared.accentID = "crimson"
            let red = render(face(active: true, reduced: false, contrast: false, enabled: enabled, backdrop: .white),
                             width: 180, height: 110)
            check(delta(rgb(blue, 31, 55), rgb(red, 31, 55)) > 0.25, "selection follows the live profile rim")
            check(delta(rgb(blue, 90, 55), rgb(red, 90, 55)) > 0.06 && rgb(red, 90, 55).redComponent > 0.78,
                  "enabled and disabled glass follows the profile colour")
        }

        for id in ["ocean", "crimson", "gold"] {
            ThemeManager.shared.accentID = id
            let accent = NSColor(Theme.Palette.accent).usingColorSpace(.sRGB)!
            let expected = NSColor(srgbRed: 0.35 + 0.65 * accent.redComponent,
                                   green: 0.35 + 0.65 * accent.greenComponent,
                                   blue: 0.35 + 0.65 * accent.blueComponent, alpha: 1)
            let sidebar = render(ZStack {
                Color.white
                Color.clear.frame(width: 144, height: 88).vortxPartyChatPanel()
            }, width: 180, height: 110)
            let inline = render(ZStack {
                Color.white
                Color.clear.frame(width: 60, height: 42).vortxPartyChatPanel()
                    .frame(width: 144, height: 88).vortxGlassPanel(in: RoundedRectangle(cornerRadius: 16))
            }, width: 180, height: 110)
            let centre = rgb(sidebar, 90, 55)
            let control = NSColor(srgbRed: 0.2 + 0.8 * accent.redComponent,
                                  green: 0.2 + 0.8 * accent.greenComponent,
                                  blue: 0.2 + 0.8 * accent.blueComponent, alpha: 1)
            let chatControls = HStack(spacing: 8) {
                Color.clear.frame(width: 44, height: 32)
                    .vortxGlassControl(in: RoundedRectangle(cornerRadius: 10))
                Color.clear.frame(width: 32, height: 32).vortxGlassControl(in: Circle())
            }.frame(width: 122, height: 66).vortxPartyChatPanel()
            let actions = render(ZStack { Color.white; chatControls }, width: 180, height: 110)
            let inlineActions = render(ZStack {
                Color.white
                chatControls.frame(width: 162, height: 100).vortxGlassPanel(in: RoundedRectangle(cornerRadius: 16))
            }, width: 180, height: 110)
            for bitmap in [actions, inlineActions] {
                for x in [70, 116] {
                    let sample = rgb(bitmap, x, 55)
                    check(delta(sample, control) < 0.07, "chat controls use 80% total in \(id), sampled \(sample), expected \(control)")
                }
            }
            let topBand = (17...26).map { delta(rgb(sidebar, 90, $0), centre) }
            check(topBand.max()! < 0.04, "drop shadow stays outside the top of chat in \(id) sampled \(topBand)")
            check(delta(centre, expected) < 0.07, "chat uses 65% of the active profile accent in \(id) sampled \(centre) expected \(expected)")
            check(delta(centre, rgb(inline, 90, 55)) < 0.04, "inline chat counts the outer tint once in \(id) sampled \(rgb(inline, 90, 55)) expected \(centre)")
        }

        let nested = render(ZStack {
            Color.white
            Color.clear.frame(width: 60, height: 42).vortxGlassControl(in: Capsule())
                .frame(width: 144, height: 88).vortxGlassPanel(in: RoundedRectangle(cornerRadius: 16))
        }, width: 180, height: 110)
        check(delta(rgb(nested, 90, 55), rgb(nested, 42, 55)) < 0.03,
              "a control inside a glass panel does not darken its center a second time")

        let inset = ShellLayout()
        let shell = CinemaCompactNavigationShell {
            screen(inset)
        } navigation: { measuredMenu(inset) }
        .frame(width: 390, height: 844).background(Color.black)
        let bitmap = renderShell(shell)
        let margin = rgb(bitmap, 4, 815)
        check(margin.redComponent > 0.85 && margin.blueComponent > 0.85,
              "outside floating pill remains the screen backdrop, not the black parent")
        check(bitmap.pixelsWide == 390 && bitmap.pixelsHigh == 844, "navigation inset preserves exact viewport")
        // Compare in ImageRenderer's output colour space, including its wide-gamut conversion.
        let reference = renderShell(ZStack {
            Color(.sRGB, red: 1, green: 0, blue: 1)
            Theme.Palette.accent.opacity(0.24)
            Color.black.opacity(0.38)
        })
        let expectedMenu = rgb(reference, 190, 815)
        let pill = rgb(bitmap, 190, 815)
        check(margin.alphaComponent >= 0.98 && delta(margin, pill) > 0.08 && delta(pill, expectedMenu) < 0.07,
              "the menu protects its 24% profile tint over magenta, sampled \(pill) expected \(expectedMenu)")
        check(inset.menuHeight > 0 && inset.reserved == inset.menuHeight && inset.viewport + inset.reserved == 844,
              "the compact screen reserves the measured navigation height")
        try bitmap.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: out + "/proposed-compact-shell.png"))
        // Keep the screen, backdrop and bar identical. Only their layout changes.
        let sibling = ShellLayout()
        let legacy = VStack(spacing: 0) {
            screen(sibling)
            measuredMenu(sibling)
        }.frame(width: 390, height: 844).background(Color.black)
        let legacyBitmap = renderShell(legacy)
        let legacyMargin = rgb(legacyBitmap, 4, 815)
        check(legacyMargin.redComponent < 0.2 && legacyMargin.blueComponent < 0.2,
              "negative sibling-strip control rejects black backing")
        check(legacyMargin.alphaComponent >= 0.98 && legacyMargin.greenComponent < 0.2,
              "a missing render cannot pass as the black sibling strip")
        check(sibling.reserved == 0 && sibling.menuHeight == inset.menuHeight && sibling.viewport == inset.viewport,
              "the old sibling strip has no bottom safe-area inset")
        check(sibling.content == 1200 && inset.content == 1200, "both screens lay out the full scroll content")
        try legacyBitmap.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: out + "/legacy-compact-shell.png"))
        print("Compact inset \(inset.reserved), sibling inset \(sibling.reserved), menu \(inset.menuHeight), viewport \(inset.viewport)")
        print("Margin at (4,815) in sRGB: \(margin) versus \(legacyMargin)")
        print("PASS \(checks) offscreen macOS production control/palette checks; compact shell adopted=\(adopted); no device render")
    }
}

