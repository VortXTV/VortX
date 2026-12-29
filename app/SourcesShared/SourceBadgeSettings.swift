import SwiftUI
import Combine
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

extension SourceBadgeColours {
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
        // The selected rim does not change the ink background.
        let glass = VisualEffects.glassEnabled
        let surface = glass ? Self.mix(accent, VortXGlass.normalTint, Self.resolved(theme.canvas))
                            : Self.resolved(theme.surface1)
        let highlighted = glass ? surface : Self.resolved(theme.surface2)
        self.init(accent: accent, glass: glass, style: style, tints: tints, surface: surface, highlightedSurface: highlighted)
    }
}

/// Keep the binding owned by the profile it was created for, including a colour
/// picker that might close after a profile switch. Re-read after a file restore.
private struct SourceBadgeProfile<Content: View>: View {
    @ObservedObject private var projection = NativeBadgeProjection.shared
    @ObservedObject private var profiles = ProfileStore.shared
    // Sign-out can leave the fixed owner UUID on screen without republishing the roster.
    @ObservedObject private var account = VortXSyncManager.shared
    @ViewBuilder let content: (Binding<SourceBadgeChoice>, SourceBadgePack?, SourceBadgeVisit?) -> Content

    private struct Saved: Equatable {
        let visit: SourceBadgeVisit?
        let choice: SourceBadgeChoice
        let local: SourceBadgePack?

        init(_ visit: SourceBadgeVisit?) {
            self.visit = visit
            local = visit.flatMap { SourceBadgePack.read($0.viewer.key) }
            choice = local?.choice ?? visit.map { SourceBadgeChoice.read($0.viewer.key) } ?? SourceBadgeChoice()
        }
    }
    @State private var saved: Saved?

    private func display(_ visit: SourceBadgeVisit?) -> Saved {
        if let saved, saved.visit == visit { return saved }
        return Saved(visit)
    }

    var body: some View {
        let visit = profiles.editableBadgeVisit
        let basis = projection.basis
        let local = display(visit).local
        let binding = Binding(get: {
            guard let visit, visit == profiles.editableBadgeVisit else { return SourceBadgeChoice() }
            return display(visit).choice
        }, set: { value in
            guard let visit, visit == ProfileStore.shared.editableBadgeVisit else { return }
            let previous = display(visit)
            guard (local != nil) == (previous.local != nil) else { return }
            if var pack = previous.local {
                pack.choice = value
                _ = SourceBadgePack.replace(pack, expected: previous.local, visit: visit, current: profiles.editableBadgeVisit)
            } else if SourceBadgePack.read(visit.viewer.key) == nil {
                projection.choose(value, from: previous.choice, viewer: visit.viewer, basis: basis)
            }
            saved = Saved(visit)
        })
        content(binding, local, visit)
            .task(id: visit) {
                guard !Task.isCancelled, visit == profiles.editableBadgeVisit else { return }
                projection.reconcile()
                saved = Saved(visit)
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
                guard let visit, visit == ProfileStore.shared.editableBadgeVisit else { return }
                let next = Saved(visit)
                if saved != next { saved = next }
            }
    }
}

extension ProfileStore {
    var editableBadgeVisit: SourceBadgeVisit? {
        guard active?.isKids == false, !needsPicker, pickerPresentation().pinChallenge == nil else { return nil }
        return sourceBadgeViewer.map { SourceBadgeVisit(viewer: $0, selection: ContinueWatchingPreferences.selectionEpoch) }
    }
}

struct SourceBadgeScope: ViewModifier {
    let rows: Int
    let playback: Bool
    var preview: (() -> SourceRowFacts?)? = nil
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var gate = FullscreenPlaybackGate.shared
    @ObservedObject private var theme = ThemeManager.shared
    @Environment(\.scenePhase) private var phase
    @State private var showing: SourceBadgeVisit?

    private func eligible(_ choice: SourceBadgeChoice) -> SourceBadgeVisit? {
        guard phase == .active, let viewer = profiles.active else { return nil }
        // Both the manual PIN challenge and a PIN opened from the picker
        // belong to the root picker presentation.
        guard choice.shouldShow(rows: rows, kids: viewer.isKids,
                                pin: profiles.pickerPresentation().pinChallenge != nil,
                                picker: profiles.needsPicker, playback: playback || gate.playerActive) else { return nil }
        return profiles.editableBadgeVisit
    }

    func body(content: Content) -> some View {
        SourceBadgeProfile { choice, local, _ in
            let value = choice.wrappedValue
            let offered = eligible(value)
            let palette = value.style == "classic" ? nil : SourceBadgeColours(theme: theme, style: value.style, tints: value.tints)
            content.environment(\.sourceBadgePalette, palette)
                .environment(\.sourceBadgeLayout, local?.layout)
                .task(id: offered) {
                    guard let offered else { showing = nil; return }
                    await Task.yield()
                    guard !Task.isCancelled, eligible(choice.wrappedValue) == offered else { return }
                    showing = offered
                }
                .sheet(isPresented: Binding(get: { offered != nil && showing == offered }, set: { visible in
                    if !visible { answer("back", offered, choice) }
                })) {
                    if let offered, showing == offered, eligible(choice.wrappedValue) == offered {
                        SourceBadgeChooser(theme: theme, tints: value.tints, sample: preview?().map(SourceBadgeSample.init)) { action in
                            answer(action, offered, choice)
                        }
                    }
                }
        }
    }

    private func answer(_ action: String, _ offered: SourceBadgeVisit?, _ choice: Binding<SourceBadgeChoice>) {
        guard let offered, showing == offered, eligible(choice.wrappedValue) == offered else { return }
        showing = nil
        choice.wrappedValue.answer(action)
    }
}

extension SourceBadgeSample {
    init(_ row: SourceRowFacts) {
        self.init(quality: row.quality, pills: row.pills, facts: row.facts, cached: row.showsCached,
                  languages: row.languageCodes, missingSeeders: row.isSwarm && row.seeders == nil)
    }
}

struct SourceBadgePreview: View {
    let sample: SourceBadgeSample
    let palette: SourceBadgeColours?

    var body: some View {
        FlowLayout(spacing: 8, constrainOversizedItems: true) {
            ForEach(Array(sample.badges.enumerated()), id: \.offset) { _, item in
                SourceBadgeItem(badge: item, palette: palette)
            }
            if let note = sample.note {
                Text(verbatim: note).font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: sample.spoken))
    }
}

/// Read preferences once per panel, never per source. A badge is optional
/// presentation only and never owns a selection, URL or provider request.
@MainActor struct PlayerSourceBadges {
    struct Style {
        let visit: SourceBadgeVisit
        let compact: Bool
        let showSourceExplanations: Bool
        let palette: SourceBadgeColours?
        let layout: SourceBadgeLayout?

        @MainActor init?(defaults: UserDefaults = .standard) {
            guard let visit = PlayerSourceBadges.currentVisit else { return nil }
            self.visit = visit
            compact = defaults.object(forKey: "vortx.streams.compactLabels") as? Bool ?? true
            showSourceExplanations = defaults.bool(forKey: "vortx.streams.showSourceExplanations")
            let pack = SourceBadgePack.read(visit.viewer.key, defaults: defaults)
            layout = pack?.layout
            let choice = pack?.choice ?? SourceBadgeChoice.read(visit.viewer.key, defaults: defaults)
            palette = choice.style == "classic" ? nil :
                SourceBadgeColours(theme: ThemeManager.shared, style: choice.style, tints: choice.tints)
        }
    }

    private static var currentVisit: SourceBadgeVisit? {
        ProfileStore.shared.editableBadgeVisit
    }

    let name: String
    let sample: SourceBadgeSample?
    private let style: Style
    private let lines: [String]
    private let summary: String
    private let release: String?
    private let sourceNotes: (@MainActor () -> String)?

    init?(style: Style?, name: String, facts: SourceRowFacts?, stream: CoreStream, summary: String,
          sourceNotes: (@MainActor () -> String)? = nil) {
        guard let style else { return nil }
        self.name = name
        self.style = style
        let available = facts ?? (style.layout == nil ? nil : StreamRanking.customBadgeFacts(stream))
        sample = available.map { SourceBadgeSample($0).applying(style.layout) }
        release = style.layout == nil ? nil : StreamRanking.releaseLabel(stream)
        self.summary = summary
        self.sourceNotes = style.showSourceExplanations ? sourceNotes : nil
        if style.compact && stream.mediaServerSelectionID == nil {
            lines = []
        } else {
            lines = AddonSourceDisplay.lines(name: stream.name, description: stream.description,
                                             filename: stream.behaviorHints?.filename)
                .filter { $0 != name }
        }
    }
    var current: Bool { style.visit == Self.currentVisit }
    var palette: SourceBadgeColours? { current ? style.palette : nil }
    var showsDetails: Bool { current && (sourceNotes != nil || !lines.isEmpty || style.layout != nil || (sample != nil && palette != nil)) }

    var spoken: String? {
        guard showsDetails else { return nil }
        let text = [name] + [release].compactMap { $0 } + lines.map { StreamRanking.spokenSourceText($0.withoutDisplayIsolates) }
        return (text + [sample?.spoken ?? summary, sourceNotes?() ?? ""]).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var line: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: name).font(PlayerSourceCard.titleFont)
            if let release { SourceRowBadge(text: release.uppercased(), spoken: release) }
            if let sample, palette != nil || style.layout != nil {
                if !sample.spoken.isEmpty { SourceBadgePreview(sample: sample, palette: palette) }
            } else if !summary.isEmpty {
                Text(verbatim: summary).font(PlayerSourceCard.detailFont.weight(.medium))
            }
            if let notes = sourceNotes?(), !notes.isEmpty {
                Text(verbatim: notes).font(PlayerSourceCard.detailFont)
            }
            if !lines.isEmpty {
                Text(verbatim: lines.joined(separator: "\n"))
                    .font(PlayerSourceCard.detailFont)
                    .foregroundStyle(Color.white.opacity(0.86))
                    .lineSpacing(2)
            }
        }
        .lineLimit(nil)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Only stream choices get this face. The neutral base keeps moving video out of the text and badges.
struct PlayerSourceCard: View {
    let name: String
    let summary: String
    let badges: PlayerSourceBadges?
    let selected: Bool
    var focused: Bool = false
    @Environment(\.colorSchemeContrast) private var contrast
    #if os(tvOS)
    private var highlighted: Bool { focused }
    private let inset: CGFloat = Theme.Space.md
    private let outer: CGFloat = 0
    private let focusWidth: CGFloat = 4
    static var titleFont: Font { Theme.Typography.body.weight(.semibold) }
    static var detailFont: Font { Theme.Typography.label }
    #else
    @Environment(\.isFocused) private var systemFocus
    private var highlighted: Bool { focused || systemFocus }
    private let inset: CGFloat = Theme.Space.sm
    private let outer: CGFloat = Theme.Space.sm
    private let focusWidth: CGFloat = 2.5
    static var titleFont: Font { .headline }
    static var detailFont: Font { .subheadline }
    #endif

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let tint = Theme.Palette.playerGlassAccent
        let rim = Color.white.opacity(contrast == .increased ? 0.65 : 0.40)
        HStack(alignment: .top, spacing: Theme.Space.xs) {
            if let badges, badges.showsDetails {
                badges.line
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: name).font(Self.titleFont)
                    if !summary.isEmpty {
                        Text(verbatim: summary).font(Self.detailFont.weight(.medium))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .font(Self.titleFont)
                    .accessibilityHidden(true)
            }
        }
        .environment(\.isPlayerSourceCard, true)
        .environment(\.sourceBadgeHighlighted, highlighted || selected)
        .foregroundStyle(Color.white)
        .lineLimit(nil)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, inset).padding(.vertical, Theme.Space.sm)
        .frame(minHeight: 44)
        .background {
            shape.fill(Color(.sRGB, white: 0.10, opacity: 1))
                .overlay(shape.fill(tint.opacity(highlighted ? 0.23 : selected ? 0.17 : 0.08)))
        }
        .overlay {
            shape.strokeBorder(highlighted ? Color.white : selected ? Theme.Palette.accentBright : rim,
                               lineWidth: highlighted ? focusWidth : selected ? 2 : 1)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, outer).padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

private struct SourceBadgeChooser: View {
    @ObservedObject var theme: ThemeManager
    let tints: [String: String]
    let sample: SourceBadgeSample?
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
        .vortxDialogSurface()
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
    }

    private func option(_ style: String) -> some View {
        let palette = SourceBadgeColours(theme: theme, style: style, tints: tints)
        return VStack(alignment: .leading, spacing: 12) {
            Text(sample == nil ? "Example source" : "From this list").font(.caption)
            SourceBadgePreview(sample: sample ?? .example, palette: palette)
            Text("Example with fewer details").font(.caption)
            SourceBadgePreview(sample: .partial, palette: palette)
            Button { answer(style) } label: {
                Text(verbatim: style.capitalized).frame(maxWidth: .infinity)
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle())
            .focused($focused, equals: style)
            #else
            .buttonStyle(PrimaryActionStyle())
            #endif
        }
    }
}

struct SourceBadgeSettings: View {
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var theme = ThemeManager.shared

    @State private var editing: SourceBadgePackEditor.Opening?

    var body: some View {
        SourceBadgeProfile { choice, local, visit in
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
                .buttonStyle(ChipButtonStyle(profileTinted: true))
                #endif
                let palette = selected.style == "classic" ? nil :
                    SourceBadgeColours(theme: theme, style: selected.style, tints: selected.tints)
                Text("Example source").font(.caption)
                let example = SourceBadgeSample.example.applying(local?.layout)
                if example.spoken.isEmpty {
                    Text("All details for this example are hidden.").font(.callout)
                } else {
                    SourceBadgePreview(sample: example, palette: palette)
                }
                if local == nil {
                    Text("Example with fewer details").font(.caption)
                    SourceBadgePreview(sample: .partial, palette: palette)
                }
                Button {
                    guard let visit, visit == profiles.editableBadgeVisit else { return }
                    editing = .init(visit: visit, saved: local, initial: local ?? SourceBadgePack(choice: selected))
                } label: {
                    Label("Edit source badges", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(ChipButtonStyle(profileTinted: true))
                Text(local == nil ? "Change the look, order and visibility of source details."
                                  : "Custom badges are active for this profile on this device. Style and colour changes stay here.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(visit == nil)
            .task(id: visit) {
                if !Task.isCancelled, let editing, editing.visit != visit { self.editing = nil }
            }
            .sheet(item: $editing) { entry in
                if profiles.editableBadgeVisit == entry.visit {
                    SourceBadgePackEditor(opening: entry) { next in
                        SourceBadgePack.replace(next, expected: entry.saved, visit: entry.visit, current: profiles.editableBadgeVisit)
                    }
                }
            }
            if selected.style == "tinted" {
                NavigationLink("Badge colours") { SourceBadgeEditor(choice: choice, theme: theme) }
                    #if os(tvOS)
                    .buttonStyle(ChipButtonStyle())
                    #endif
            }
        }
    }
}

struct SourceBadgeEditor: View {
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
