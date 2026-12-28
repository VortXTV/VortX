import SwiftUI

extension SubtitleStyle {
    @MainActor static var activeLook: Look {
        SubtitleAppearanceActions()?.look ?? .read(Adjustments())
    }
}

/// Retire private data on an acknowledged roster removal or binding replacement, including
/// an inactive profile. Keep both legacy quick styles and their original device-local keys.
extension CaptionLookStorage {
    @MainActor static func reconcile(retaining profiles: Set<UUID>? = nil,
                                     binding: (id: UUID, stamp: String)? = nil,
                                     defaults: UserDefaults = .standard, root: URL? = root) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            guard let suffix = key.split(separator: ".").last, let id = UUID(uuidString: String(suffix)),
                  profiles?.contains(id) == false || binding?.id == id else { continue }
            let viewerKey = String(key.dropFirst(prefix.count))
            var record = SubtitleStyle.Local.read(viewerKey, defaults: defaults)
            guard let stamp = record.privateStamp, stamp != binding?.stamp else { continue }
            record.clearPrivateLibrary()
            let clean = record
            VortXSyncManager.suppressHousekeeping { clean.store(viewerKey, defaults: defaults) }
            removeFonts(profileID: id, root: root)
        }
    }
}

/// Each control keeps the account and profile that displayed it. A menu can outlive a profile switch.
@MainActor
struct SubtitleAppearanceActions {
    typealias Look = SubtitleStyle.Look
    typealias Extras = SubtitleStyle.Adjustments
    enum Action {
        case change(Extras), save(Int), recall(Int), clear(Int), reset
        case base(Look), saveNamed(String), rename(UUID, String), apply(UUID), move(UUID, Int), delete(UUID)
        case gesture(portrait: Bool, position: SubtitleStyle.Position?, magnification: Double)
        case lockPosition(Bool), lockSize(Bool)
    }
    struct Choice {
        let title: String
        let selected: Bool
        let action: Action

        var appearanceID: String {
            switch action {
            case .apply(let id): "subtitle.preset." + id.uuidString
            case .save(let i): "subtitle.save.\(i)"
            case .recall(let i): "subtitle.recall.\(i)"
            case .clear(let i): "subtitle.clear.\(i)"
            case .reset: "subtitle.reset"
            default: "subtitle.adjust"
            }
        }
    }
    struct Group {
        let title: String
        let choices: [Choice]
        var portrait: Bool?
    }

    let viewer: SourceBadgeViewer
    let profileVisit: UUID
    let grant: RecommendationFeedback.Viewer?
    private let stored: SubtitleStyle.Local
    let local: SubtitleStyle.Local
    let look: Look

    init?(base: Look? = nil) {
        guard let visit = LegacyWatchOwnership.captureApplicationEpoch(),
              let viewer = ProfileStore.shared.sourceBadgeViewer else { return nil }
        profileVisit = visit
        self.viewer = viewer
        grant = Self.authorizedViewer
        stored = SubtitleStyle.Local.read(viewer.key)
        var visible = stored
        if grant == nil || stored.privateStamp != grant?.stamp { visible.clearPrivateLibrary() }
        local = visible
        var current = base ?? .read(local.adjustments)
        current.adjustments = local.adjustments
        look = current
    }

    private static var authorizedViewer: RecommendationFeedback.Viewer? {
        PlayerActionSettings.canEdit ? RecommendationFeedback.shared.viewer : nil
    }

    var mayManage: Bool {
        grant != nil && grant == Self.authorizedViewer && viewer == ProfileStore.shared.sourceBadgeViewer &&
            LegacyWatchOwnership.applicationEpochIsCurrent(profileVisit)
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
        func placement(_ title: String, portrait: Bool) -> Group {
            let selected = portrait ? a.portrait ?? a.position : a.position
            return Group(title: title, choices: SubtitleStyle.Position.allCases.map { value in
                let name: String = switch value {
                case .bottom: String(localized: "Bottom")
                case .raised: String(localized: "Raised")
                case .top: String(localized: "Top")
                }
                return Choice(title: name, selected: selected == value, action: .change(a.placing(value, portrait: portrait)))
            }, portrait: portrait)
        }
        var result = [
            Group(title: String(localized: "Bold"), choices: [
                option(\.bold, false, String(localized: "Off")), option(\.bold, true, String(localized: "On"))
            ]),
            Group(title: String(localized: "Text opacity"), choices:
                SubtitleStyle.Opacity.allCases.map { option(\.opacity, $0, "\($0.rawValue)%") })
        ]
        #if os(tvOS)
        result.insert(placement(String(localized: "Position"), portrait: false), at: 0)
        #else
        result.insert(placement(String(localized: "Portrait position"), portrait: true), at: 0)
        result.insert(placement(String(localized: "Landscape position"), portrait: false), at: 0)
        #endif
        if look.background == "outline" {
            result.append(Group(title: String(localized: "Text shadow"), choices: [
                option(\.shadow, nil, String(localized: "Default")),
                option(\.shadow, .soft, String(localized: "Soft")),
                option(\.shadow, .deep, String(localized: "Deep")),
                option(\.shadow, .off, String(localized: "Off"))
            ]))
            result.append(Group(title: String(localized: "Outline"), choices: [
                option(\.edge, .automatic, String(localized: "Default")),
                option(\.edge, .strong, String(localized: "Strong")),
                option(\.edge, .off, String(localized: "Off"))
            ]))
        } else {
            result.append(Group(title: String(localized: "Background colour"), choices: SubtitleStyle.Backdrop.allCases.map { value in
                let name: String = switch value {
                case .black: String(localized: "Black")
                case .navy: String(localized: "Navy")
                case .charcoal: String(localized: "Charcoal")
                case .plum: String(localized: "Plum")
                }
                var next = a
                next.backdrop = value
                return Choice(title: name, selected: (a.backdrop ?? .black) == value, action: .change(next))
            }))
            result.append(Group(title: String(localized: "Background opacity"), choices:
                SubtitleStyle.Fill.allCases.map {
                    option(\.fill, $0, $0 == .automatic ? String(localized: "Default") : "\($0.rawValue)%")
                }))
        }
        return result
    }

    var saved: [Choice] {
        guard mayManage else { return quickSlots }
        let entries = local.presets.map { preset in
            Choice(title: String(localized: "Apply “\(preset.name)”"), selected: preset.look == look, action: .apply(preset.id))
        }
        return entries + quickSlots
    }

    var quickSlots: [Choice] {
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

    var current: Bool {
        LegacyWatchOwnership.applicationEpochIsCurrent(profileVisit) &&
            viewer == ProfileStore.shared.sourceBadgeViewer && grant == Self.authorizedViewer &&
            stored == SubtitleStyle.Local.read(viewer.key)
    }

    func preview(portrait: Bool, position: SubtitleStyle.Position?, magnification: Double) -> Look {
        var result = look
        if local.positionLocked != true, let position {
            result.adjustments = result.adjustments.placing(position, portrait: portrait)
        }
        if local.sizeLocked != true, magnification.isFinite, magnification > 0 {
            result.scale = SubtitleStyle.safeScale((look.scale * magnification * 100).rounded() / 100)
        }
        return result
    }

    func persist(_ value: SubtitleStyle.Local, applyingBase: Bool = false) -> Bool {
        guard current else { return false }
        if applyingBase { return value.store(viewer.key) }
        var saved = false
        VortXSyncManager.suppressHousekeeping { saved = value.store(viewer.key) }
        return saved
    }

    @discardableResult
    func perform(_ action: Action) -> Bool {
        guard current else { return false }
        var record = local
        var restore: Look?
        var presets = record.presets
        switch action {
        case .base(let next):
            guard look == .read(local.adjustments), next.supported else { return false }
            restore = next
        case .saveNamed(let raw):
            guard mayManage, look.supported, presets.count < SubtitleStyle.Preset.limit,
                  look == .read(local.adjustments), let name = record.availableName(raw) else { return false }
            record.privateStamp = grant?.stamp
            presets.append(.init(id: UUID(), name: name, look: look))
            record.named = presets
        case .rename(let id, let raw):
            guard mayManage, let index = presets.firstIndex(where: { $0.id == id }),
                  let name = record.availableName(raw, excluding: id) else { return false }
            presets[index].name = name
            record.named = presets
        case .move(let id, let delta):
            guard mayManage, delta == -1 || delta == 1,
                  let index = presets.firstIndex(where: { $0.id == id }), presets.indices.contains(index + delta) else { return false }
            presets.swapAt(index, index + delta)
            record.named = presets
        case .delete(let id):
            guard mayManage, let index = presets.firstIndex(where: { $0.id == id }) else { return false }
            presets.remove(at: index)
            record.named = presets
        case .apply(let id):
            guard mayManage, let chosen = presets.first(where: { $0.id == id }) else { return false }
            restore = chosen.look
        case .lockPosition(let value):
            record.positionLocked = value
        case .lockSize(let value):
            record.sizeLocked = value
        case .gesture(let portrait, let position, let magnification):
            guard look == .read(local.adjustments), magnification.isFinite, magnification > 0 else { return false }
            let next = preview(portrait: portrait, position: position, magnification: magnification)
            record.adjustments = next.adjustments
            if next.scale != look.scale { restore = next }
        case .change(let extra):
            if extra.fontID != local.adjustments.fontID {
                guard mayManage, extra.fontID == nil || extra.fontID == local.importedFont else { return false }
            }
            record.adjustments = extra
        case .save(let index):
            guard look == .read(local.adjustments) else { return false }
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
        }
        if grant == nil {
            // A temporary lock hides the private library without treating it as a deletion.
            record.named = stored.named
            record.importedFont = stored.importedFont
            record.privateStamp = stored.privateStamp
        }
        guard persist(record, applyingBase: restore != nil) else { return false }
        if let restore {
            restore.apply(to: .standard)
            ProfileStore.shared.capturePlayback()
        }
        return true
    }
}

struct SubtitleAppearanceSettings: View {
    let base: SubtitleStyle.Look
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var revision = 0
    @State private var editing = false

    var body: some View {
        let _ = revision
        let menu = SubtitleAppearanceActions(base: base)
        SubtitleAppearanceSample(look: menu?.look ?? base)
        if let menu {
            Button {
                editing = true
            } label: {
                Label("Position, opacity and saved styles", systemImage: "slider.horizontal.3")
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle(selected: editing))
            .fullScreenCover(isPresented: $editing) {
                SubtitleLookEditor(owner: menu) { revision &+= 1 }
            }
            #else
            .sheet(isPresented: $editing) {
                SubtitleLookEditor(owner: menu) { revision &+= 1 }
            }
            #endif
            .id(menu.profileVisit)
        } else {
            Text("Choose a profile to adjust position, opacity and saved styles.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// A two-line sample spans the light and dark areas at once, without opening a video or downloading a file.
struct SubtitleAppearanceSample: View {
    let look: SubtitleStyle.Look

    var portrait = false
    @State private var imported: CTFont?
    @State private var missingFont = false

    private func colour(_ hex: String, opacity: Double) -> Color {
        let rgb = Int(hex.dropFirst(), radix: 16) ?? 0xFFFFFF
        return Color(.sRGB, red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255, opacity: opacity)
    }

    var body: some View {
        let placement = portrait ? look.adjustments.portrait ?? look.adjustments.position : look.adjustments.position
        let top = placement == .top
        let raised = placement == .raised
        let classic = look.font == "classic"
        let weight: Font.Weight = look.adjustments.bold ? (classic ? .heavy : .bold) : (classic ? .bold : .semibold)
        #if os(tvOS)
        let points = CGFloat(look.points) * 0.6
        #else
        let points = max(12, CGFloat(look.points) * 0.42)
        #endif
        let edge = look.boxAlpha > 0 ? 0 : CGFloat(look.edgeWidth) * 0.5
        let outline = Color.black.opacity(edge > 0 ? 0.95 : 0)
        let shadow = Color.black.opacity(look.drawsShadow ? 0.9 : 0)
        let font = imported.map { Font(CTFontCreateCopyWithAttributes($0, points, nil, nil)) }
            ?? Font.system(size: points, weight: weight)
        VStack(spacing: 0) {
            Text("Almost there.")
            Text("Look up!")
        }
        .font(font)
        .lineLimit(1)
        .minimumScaleFactor(0.25)
        .foregroundStyle(colour(look.rgb, opacity: look.textAlpha))
        .shadow(color: outline, radius: edge / 2, x: -edge, y: 0)
        .shadow(color: outline, radius: edge / 2, x: edge, y: 0)
        .shadow(color: outline, radius: edge / 2, x: 0, y: edge)
        .shadow(color: outline, radius: edge / 2, x: 0, y: -edge)
        .shadow(color: shadow, radius: look.deepShadow ? 4 : 2, x: 0, y: look.deepShadow ? 3 : 1)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(colour(look.boxRGB, opacity: look.boxAlpha))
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
        .accessibilityValue(top ? Text("Top") : raised ? Text("Raised") : Text("Bottom"))
        .allowsHitTesting(false)
        #if !os(tvOS)
        .task(id: look.adjustments.fontID) {
            imported = nil
            missingFont = false
            guard let id = look.adjustments.fontID, let menu = SubtitleAppearanceActions(),
                  menu.look.adjustments.fontID == id else { return }
            imported = await menu.previewFont()
            missingFont = !Task.isCancelled && imported == nil && menu.current
        }
        #endif
        if missingFont {
            Text("The local copy is unavailable. Remove it and choose the file again.").font(.footnote)
        }
    }
}
