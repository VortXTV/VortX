import SwiftUI
import Combine
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

private extension SourceBadgeColours {
    @MainActor static func resolved(_ colour: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if canImport(UIKit)
        guard UIColor(colour).getRed(&r, green: &g, blue: &b, alpha: &a) else { return "#D97706" }
        #else
        guard let srgb = NSColor(colour).usingColorSpace(.sRGB) else { return "#D97706" }
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        #endif
        return hex([Double(r), Double(g), Double(b)])
    }

    @MainActor init(theme: ThemeManager, style: String, tints: [String: String]) {
        let accent = Self.resolved(theme.accent)
        #if os(tvOS)
        let surface = Self.resolved(theme.surface1)
        let highlighted = Self.resolved(theme.surface2)
        let glass = false
        #else
        // The plate itself stays translucent. Choose its ink against the
        // glass that the row draws at rest and when focused or hovered.
        func glassSurface(_ alpha: Double) -> String {
            let veil = Self.mix(Self.resolved(theme.glassVeil), alpha, Self.resolved(theme.canvas))
            return Self.mix("#FFFFFF", 0.05, Self.mix(accent, 0.06, veil))
        }
        let surface = glassSurface(0.50)
        let highlighted = glassSurface(0.64)
        let glass = true
        #endif
        self.init(accent: accent, glass: glass, style: style, tints: tints, surface: surface, highlightedSurface: highlighted)
    }
}

/// Keep the binding owned by the profile it was created for, including a colour
/// picker that might close after a profile switch. Re-read after a file restore.
private struct SourceBadgeProfile<Content: View>: View {
    @ObservedObject private var profiles = ProfileStore.shared
    // Sign-out can leave the fixed owner UUID on screen without republishing the roster.
    @ObservedObject private var account = VortXSyncManager.shared
    @ViewBuilder let content: (Binding<SourceBadgeChoice>) -> Content
    @State private var saved: (id: SourceBadgeViewer, choice: SourceBadgeChoice)?

    private func choice(_ profile: SourceBadgeViewer?) -> SourceBadgeChoice {
        guard let profile else { return SourceBadgeChoice() }
        if let saved, saved.id == profile { return saved.choice }
        return SourceBadgeChoice.read(profile.key)
    }

    var body: some View {
        let profile = profiles.sourceBadgeViewer
        content(Binding(get: { choice(profile) }, set: { value in
            guard let profile, profile == ProfileStore.shared.sourceBadgeViewer else { return }
            saved = (profile, value)
            SourceBadgeChoice.store(value, profile: profile.key)
        }))
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
            guard let profile, profile == ProfileStore.shared.sourceBadgeViewer else { return }
            let next = SourceBadgeChoice.read(profile.key)
            if saved?.id != profile || saved?.choice != next { saved = (profile, next) }
        }
    }
}

struct SourceBadgeScope: ViewModifier {
    let rows: Int
    let playback: Bool
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var gate = FullscreenPlaybackGate.shared
    @ObservedObject private var theme = ThemeManager.shared
    @Environment(\.scenePhase) private var phase
    @State private var showing: SourceBadgeViewer?

    private func eligible(_ choice: SourceBadgeChoice) -> SourceBadgeViewer? {
        guard phase == .active, let viewer = profiles.active else { return nil }
        // Both the manual PIN challenge and a PIN opened from the picker
        // belong to the root picker presentation.
        guard choice.shouldShow(rows: rows, kids: viewer.isKids,
                                pin: profiles.pickerPresentation().pinChallenge != nil,
                                picker: profiles.needsPicker, playback: playback || gate.playerActive) else { return nil }
        return profiles.sourceBadgeViewer
    }

    func body(content: Content) -> some View {
        SourceBadgeProfile { choice in
            let value = choice.wrappedValue
            let offered = eligible(value)
            let palette = value.style == "classic" ? nil : SourceBadgeColours(theme: theme, style: value.style, tints: value.tints)
            content.environment(\.sourceBadgePalette, palette)
                .task(id: offered) { showing = offered }
                .sheet(isPresented: Binding(get: { offered != nil && showing == offered }, set: { visible in
                    if !visible { answer("back", offered, choice) }
                })) {
                    SourceBadgeChooser(theme: theme, tints: value.tints) { action in
                        answer(action, offered, choice)
                    }
                }
        }
    }

    private func answer(_ action: String, _ offered: SourceBadgeViewer?, _ choice: Binding<SourceBadgeChoice>) {
        guard let offered, showing == offered, eligible(choice.wrappedValue) == offered else { return }
        showing = nil
        choice.wrappedValue.answer(action)
    }
}

private struct SourceBadgePreview: View {
    let style: String
    let palette: SourceBadgeColours?
    var second = false

    var body: some View {
        let quality = second ? "1080p" : "4K"
        let range = second ? "HDR10+" : "DV"
        let audio = second ? "DD+ 5.1" : "ATMOS 7.1"
        FlowLayout(spacing: 8, constrainOversizedItems: true) {
            if let palette {
                if let item = SourceBadge.resolve("quality", quality) { SourceBadgePlate(badge: item, palette: palette) }
                if let item = SourceBadge.resolve("pill", range) { SourceBadgePlate(badge: item, palette: palette) }
                if let item = SourceBadge.resolve("pill", audio) { SourceBadgePlate(badge: item, palette: palette) }
            } else {
                SourceRowBadge(text: quality, style: .quality)
                SourceRowBadge(text: range, spoken: StreamRanking.spokenPill(range))
                SourceRowBadge(text: audio, spoken: StreamRanking.spokenPill(audio))
            }
        }
        .accessibilityLabel(Text(verbatim: style.capitalized))
    }
}

private struct SourceBadgeChooser: View {
    @ObservedObject var theme: ThemeManager
    let tints: [String: String]
    let answer: (String) -> Void
    @ReducedMotion private var reduceMotion
    #if os(tvOS)
    @FocusState private var focused: String?
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Choose your source badges").font(.title.bold())
                Text("Source details can now show as badges. Pick a look. You can change it any time in Settings.")
                    .fixedSize(horizontal: false, vertical: true)
                option("plain")
                option("tinted")
                Button("Keep today's look") { answer("keep") }
                    #if os(macOS)
                    .keyboardShortcut(.cancelAction)
                    #elseif os(tvOS)
                    .buttonStyle(ChipButtonStyle())
                    #endif
            }
            .padding(28)
            .frame(maxWidth: 820)
        }
        #if os(tvOS)
        .onAppear { focused = "plain" }
        .onExitCommand { answer("back") }
        #elseif os(macOS)
        .frame(width: 540, height: 520)
        #endif
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
    }

    private func option(_ style: String) -> some View {
        let palette = SourceBadgeColours(theme: theme, style: style, tints: tints)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                SourceBadgePreview(style: style, palette: palette)
                SourceBadgePreview(style: style, palette: palette, second: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Preview of two sources with \(style.capitalized) badges"))
            Button { answer(style) } label: {
                Text(verbatim: style.capitalized).frame(maxWidth: .infinity)
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle())
            .focused($focused, equals: style)
            #else
            .buttonStyle(.borderedProminent)
            #endif
        }
    }
}

struct SourceBadgeSettings: View {
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var theme = ThemeManager.shared

    var body: some View {
        SourceBadgeProfile { choice in
            let selected = choice.wrappedValue
            VStack(alignment: .leading, spacing: 12) {
                Text("Badge style").font(.headline)
                FlowLayout(spacing: 12, constrainOversizedItems: true) {
                    ForEach(SourceBadgeChoice.styles, id: \.self) { style in
                        Button {
                            choice.wrappedValue.answer("settings:" + style)
                        } label: {
                            HStack(spacing: 4) {
                                if selected.style == style { Image(systemName: "checkmark").accessibilityHidden(true) }
                                Text(verbatim: style.capitalized)
                            }
                        }
                        #if os(tvOS)
                        .buttonStyle(ChipButtonStyle(selected: selected.style == style))
                        #endif
                        .accessibilityAddTraits(selected.style == style ? .isSelected : [])
                    }
                }
                #if !os(tvOS)
                .buttonStyle(.bordered)
                #endif
                SourceBadgePreview(style: selected.style, palette: selected.style == "classic" ? nil :
                    SourceBadgeColours(theme: theme, style: selected.style, tints: selected.tints))
                Text("How the details on each source look. Classic is today's look.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .disabled(profiles.sourceBadgeViewer == nil)
            if selected.style == "tinted" {
                NavigationLink("Badge colours") { SourceBadgeEditor(choice: choice, theme: theme) }
                    #if os(tvOS)
                    .buttonStyle(ChipButtonStyle())
                    #endif
            }
        }
    }
}

private struct SourceBadgeEditor: View {
    @Binding var choice: SourceBadgeChoice
    @ObservedObject var theme: ThemeManager
    @ReducedMotion private var reduceMotion

    private static let examples = [
        ("Quality", "quality", "4K"), ("Range", "pill", "DV"), ("Audio", "pill", "ATMOS"),
        ("Source type", "fact", "BluRay"), ("Codec", "fact", "HEVC"), ("Direct", "fact", "Direct"),
        ("Size", "fact", "8.3 GB"), ("Seeders", "fact", "42 seeders"), ("Languages", "fact", "EN FR")
    ]
    #if os(tvOS)
    private let swatchSize: CGFloat = 68
    #else
    private let swatchSize: CGFloat = 44
    #endif

    var body: some View {
        let palette = SourceBadgeColours(theme: theme, style: "tinted", tints: choice.tints)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                Text("Text colour is picked for you so every badge stays easy to read. Cached and the low quality warning keep their own look.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Reset all to match my VortX colour") { choice.tints.removeAll() }
                    #if os(tvOS)
                    .buttonStyle(ChipButtonStyle())
                    #endif
                ForEach(Self.examples.indices, id: \.self) { index in
                    let (title, kind, value) = Self.examples[index]
                    if let badge = SourceBadge.resolve(kind, value) {
                        Divider()
                        section(title, badge, palette)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 1050)
        }
        .navigationTitle("Badge colours")
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
    }

    private func section(_ title: String, _ badge: SourceBadge, _ palette: SourceBadgeColours) -> some View {
        let key = badge.spec.category
        let selected = choice.tints[key]
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(verbatim: title).font(.headline)
                SourceBadgePlate(badge: badge, palette: palette)
            }
            Button {
                choice.tints[key] = nil
            } label: {
                Label("Automatic", systemImage: selected == nil ? "checkmark.circle.fill" : "circle")
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle(selected: selected == nil))
            #endif
            .accessibilityLabel("Automatic, matches your VortX colour")
            .accessibilityAddTraits(selected == nil ? .isSelected : [])
            LazyVGrid(columns: [GridItem(.adaptive(minimum: swatchSize), spacing: 12)], spacing: 12) {
                ForEach(SourceBadgeBook.shared.swatches, id: \.hex) { swatch in
                    Button {
                        choice.tints[key] = swatch.hex
                    } label: {
                        Circle().fill(SourceBadgeColours.colour(swatch.hex))
                            .overlay(Circle().strokeBorder(.primary.opacity(0.4), lineWidth: 1))
                            .padding(4)
                            .overlay(Circle().strokeBorder(.primary, lineWidth: selected == swatch.hex ? 3 : 0))
                            .frame(width: swatchSize, height: swatchSize)
                    }
                    .buttonStyle(VortXButtonStyle(shape: Circle()))
                    .accessibilityLabel(Text(verbatim: swatch.name))
                    .accessibilityAddTraits(selected == swatch.hex ? .isSelected : [])
                }
            }
            #if !os(tvOS)
            ColorPicker("Custom colour", selection: Binding(get: {
                SourceBadgeColours.colour(choice.tints[key] ?? palette.look(key).edge)
            }, set: { colour in
                choice.tints[key] = SourceBadgeColours.resolved(colour)
            }), supportsOpacity: false)
            #endif
            if let note = palette.notes[key] {
                Text(note == "status"
                     ? "This colour is close to the warning or Cached colours, so those badges may be harder to tell apart."
                     : "This colour is close to your VortX colour, which Cached uses, so the two may be harder to tell apart.")
                    .font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
