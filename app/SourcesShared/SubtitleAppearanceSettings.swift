import SwiftUI

extension SubtitleStyle {
    @MainActor static var activeLook: Look {
        .read(Local.read(ProfileStore.shared.sourceBadgeViewer?.key).adjustments)
    }
}

/// Each control keeps the account and profile that displayed it. A menu can outlive a profile switch.
@MainActor
struct SubtitleAppearanceActions {
    typealias Look = SubtitleStyle.Look
    typealias Extras = SubtitleStyle.Adjustments
    enum Action {
        case change(Extras), save(Int), recall(Int), clear(Int), reset
    }
    struct Choice {
        let title: String
        let selected: Bool
        let action: Action
    }
    struct Group {
        let title: String
        let choices: [Choice]
    }

    let viewer: SourceBadgeViewer
    private let profileVisit: UUID
    let local: SubtitleStyle.Local
    let look: Look

    init?(base: Look? = nil) {
        guard let visit = LegacyWatchOwnership.captureApplicationEpoch(),
              let viewer = ProfileStore.shared.sourceBadgeViewer else { return nil }
        profileVisit = visit
        self.viewer = viewer
        local = SubtitleStyle.Local.read(viewer.key)
        var current = base ?? .read(local.adjustments)
        current.adjustments = local.adjustments
        look = current
    }

    static var limits: String {
        String(localized: "For text subtitles. Images, styled tracks and system playback may keep their own appearance or position.")
    }

    var groups: [Group] {
        let a = look.adjustments
        func option<T: Equatable>(_ key: WritableKeyPath<Extras, T>, _ value: T, _ name: String) -> Choice {
            var next = a
            next[keyPath: key] = value
            return Choice(title: name, selected: a[keyPath: key] == value, action: .change(next))
        }
        var result = [
            Group(title: String(localized: "Position"), choices: [
                option(\.position, .bottom, String(localized: "Bottom")),
                option(\.position, .raised, String(localized: "Raised")),
                option(\.position, .top, String(localized: "Top"))
            ]),
            Group(title: String(localized: "Bold"), choices: [
                option(\.bold, false, String(localized: "Off")), option(\.bold, true, String(localized: "On"))
            ]),
            Group(title: String(localized: "Text opacity"), choices:
                SubtitleStyle.Opacity.allCases.map { option(\.opacity, $0, "\($0.rawValue)%") })
        ]
        if look.background == "outline" {
            result.append(Group(title: String(localized: "Outline"), choices: [
                option(\.edge, .automatic, String(localized: "Default")),
                option(\.edge, .strong, String(localized: "Strong")),
                option(\.edge, .off, String(localized: "Off"))
            ]))
        } else {
            result.append(Group(title: String(localized: "Background opacity"), choices:
                SubtitleStyle.Fill.allCases.map {
                    option(\.fill, $0, $0 == .automatic ? String(localized: "Default") : "\($0.rawValue)%")
                }))
        }
        return result
    }

    var saved: [Choice] {
        var choices: [Choice] = []
        for (index, slot) in [local.first, local.second].enumerated() {
            let number = index + 1
            if let slot {
                choices.append(Choice(title: String(localized: "Apply style \(number)"),
                                      selected: slot == look, action: .recall(index)))
                choices.append(Choice(title: String(localized: "Clear style \(number)"),
                                      selected: false, action: .clear(index)))
            } else {
                choices.append(Choice(title: String(localized: "Save as style \(number)"),
                                      selected: false, action: .save(index)))
            }
        }
        choices.append(Choice(title: String(localized: "Reset appearance"), selected: false, action: .reset))
        return choices
    }

    @discardableResult
    func perform(_ action: Action) -> Bool {
        guard LegacyWatchOwnership.applicationEpochIsCurrent(profileVisit),
              viewer == ProfileStore.shared.sourceBadgeViewer,
              local == SubtitleStyle.Local.read(viewer.key) else { return false }
        var record = local
        var restore: Look?
        switch action {
        case .change(let extra):
            record.adjustments = extra
        case .save(let index):
            if index == 0 { record.first = look } else { record.second = look }
        case .clear(let index):
            if index == 0 { record.first = nil } else { record.second = nil }
        case .recall(let index):
            restore = index == 0 ? local.first : local.second
        case .reset:
            restore = Look()
        }
        if let restore {
            record.adjustments = restore.adjustments
            restore.apply(to: .standard)
        }
        record.store(viewer.key)
        if restore != nil { ProfileStore.shared.capturePlayback() }
        return true
    }
}

struct SubtitleAppearanceSettings: View {
    let base: SubtitleStyle.Look
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared
    @State private var revision = 0
    @State private var expanded = false

    var body: some View {
        let _ = revision
        let menu = SubtitleAppearanceActions(base: base)
        SubtitleAppearanceSample(look: menu?.look ?? base)
        if let menu {
            Button {
                expanded.toggle()
            } label: {
                Label("Position, opacity and saved styles", systemImage: expanded ? "chevron.up" : "chevron.down")
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle(selected: expanded))
            #endif
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            if expanded { controls(menu) }
        } else {
            Text("Choose a profile to adjust position, opacity and saved styles.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func controls(_ menu: SubtitleAppearanceActions) -> some View {
        ForEach(menu.groups, id: \.title) { group in
            #if os(tvOS)
            VStack(alignment: .leading, spacing: 8) {
                Text(group.title).font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(group.choices, id: \.title) { choice in
                            Button(choice.title) { apply(choice, menu) }
                                .buttonStyle(ChipButtonStyle(selected: choice.selected))
                        }
                    }
                }
            }
            .focusSection()
            #else
            Picker(group.title, selection: Binding(
                get: { group.choices.first(where: \.selected)?.title ?? "" },
                set: { value in
                    if let choice = group.choices.first(where: { $0.title == value }) { apply(choice, menu) }
                })) {
                ForEach(group.choices, id: \.title) { choice in Text(choice.title).tag(choice.title) }
            }
            #endif
        }
        ForEach(menu.saved, id: \.title) { choice in
            Button { apply(choice, menu) } label: {
                HStack {
                    Text(choice.title)
                    if choice.selected { Image(systemName: "checkmark") }
                }
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle(selected: choice.selected))
            #endif
        }
        Text("Extra controls and saved styles are for this profile on this device.")
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func apply(_ choice: SubtitleAppearanceActions.Choice, _ menu: SubtitleAppearanceActions) {
        if menu.perform(choice.action) { revision &+= 1 }
    }
}

/// A two-line sample spans the light and dark areas at once, without opening a video or downloading a file.
struct SubtitleAppearanceSample: View {
    let look: SubtitleStyle.Look

    private var ink: Color {
        let rgb = Int(look.rgb.dropFirst(), radix: 16) ?? 0xFFFFFF
        return Color(.sRGB, red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255, opacity: look.textAlpha)
    }

    var body: some View {
        let top = look.adjustments.position == .top
        let raised = look.adjustments.position == .raised
        let classic = look.font == "classic"
        let weight: Font.Weight = look.adjustments.bold ? (classic ? .heavy : .bold) : (classic ? .bold : .semibold)
        #if os(tvOS)
        let points = CGFloat(look.points) * 0.6
        #else
        let points = max(12, CGFloat(look.points) * 0.42)
        #endif
        let edge = look.boxAlpha > 0 ? 0 : CGFloat(look.edgeWidth) * 0.5
        let outline = Color.black.opacity(edge > 0 ? 0.95 : 0)
        VStack(spacing: 0) {
            Text("Almost there.")
            Text("Look up!")
        }
        .font(.system(size: points, weight: weight))
        .lineLimit(1)
        .minimumScaleFactor(0.25)
        .foregroundStyle(ink)
        .shadow(color: outline, radius: edge / 2, x: -edge, y: 0)
        .shadow(color: outline, radius: edge / 2, x: edge, y: 0)
        .shadow(color: outline, radius: edge / 2, x: 0, y: edge)
        .shadow(color: outline, radius: edge / 2, x: 0, y: -edge)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Color.black.opacity(look.boxAlpha))
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: max(144, points * 3.6),
               alignment: top ? .top : raised ? .center : .bottom)
        .background(LinearGradient(colors: [Color(red: 0.94, green: 0.92, blue: 0.82),
                                            Color(red: 0.57, green: 0.69, blue: 0.75),
                                            Color(red: 0.05, green: 0.10, blue: 0.17)],
                                   startPoint: .leading, endPoint: .trailing))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Subtitle preview")
        .allowsHitTesting(false)
    }
}
