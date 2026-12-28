import SwiftUI
import UniformTypeIdentifiers

/// The preview stays in view while the viewer tries a look or manages saved styles.
@MainActor
struct SubtitleLookEditor: View {
    typealias Menu = SubtitleAppearanceActions
    @State private var owner: Menu
    let changed: () -> Void
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @Environment(\.dismiss) private var dismiss
    @State private var revision = 0
    @State private var portrait = false
    @State private var failed = false
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSize
    #endif

    init(owner: Menu, changed: @escaping () -> Void) {
        _owner = State(initialValue: owner)
        self.changed = changed
    }

    var body: some View {
        let _ = revision
        VStack(spacing: 16) {
            HStack {
                Text("Subtitle Style").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    #if os(tvOS)
                    .buttonStyle(ChipButtonStyle(selected: false))
                    #else
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            if let menu = Menu(), menu.viewer == owner.viewer, menu.profileVisit == owner.profileVisit, menu.grant == owner.grant {
                if failed {
                    Text("The style could not be saved. Check the active profile and try again.")
                        .font(.callout.weight(.medium))
                }
                #if os(tvOS)
                HStack(alignment: .top, spacing: 48) {
                    SubtitleAppearanceSample(look: menu.look).frame(maxWidth: 640)
                    controls(menu)
                }
                #elseif os(iOS)
                if verticalSize == .compact {
                    HStack(alignment: .top) {
                        preview(menu).frame(maxWidth: 310)
                        controls(menu)
                    }
                } else {
                    preview(menu)
                    controls(menu)
                }
                #else
                preview(menu)
                controls(menu)
                #endif
            } else {
                Text("Choose a profile to adjust position, opacity and saved styles.")
            }
        }
        .padding()
        .privacySensitive()
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 640, minHeight: 540, idealHeight: 740)
        #endif
    }

    #if !os(tvOS)
    private func preview(_ menu: Menu) -> some View {
        VStack(spacing: 8) {
            Picker("Preview orientation", selection: $portrait) {
                Text("Landscape").tag(false)
                Text("Portrait").tag(true)
            }.pickerStyle(.segmented)
            SubtitleGestureSample(menu: menu, portrait: portrait) { apply($0, menu) }
                .id(portrait)
        }
    }
    #endif

    private func controls(_ menu: Menu) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(Menu.limits).font(.footnote).foregroundStyle(.secondary)
                #if !os(tvOS)
                Text("Drag the preview to the top, raised or bottom position. Pinch to resize.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Lock position gesture", isOn: Binding(
                    get: { menu.local.positionLocked == true }, set: { apply(.lockPosition($0), menu) }))
                Toggle("Lock size gesture", isOn: Binding(
                    get: { menu.local.sizeLocked == true }, set: { apply(.lockSize($0), menu) }))
                #endif
                if menu.mayManage {
                    SubtitlePresetList(menu: menu) { apply($0, menu) }
                    #if !os(tvOS)
                    SubtitleFontPicker(menu: menu) { refresh($0) }
                    #endif
                }
                Divider()
                ForEach(menu.baseGroups + menu.groups, id: \.title) { group in
                    choices(group, menu)
                }
                fineSize(menu)
                Divider()
                Text("Quick styles").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(menu.quickSlots, id: \.appearanceID) { choice in
                    Button { apply(choice.action, menu) } label: {
                        HStack {
                            Text(choice.title)
                            if choice.selected { Image(systemName: "checkmark") }
                        }
                    }
                    .accessibilityAddTraits(choice.selected ? .isSelected : [])
                    #if os(tvOS)
                    .buttonStyle(ChipButtonStyle(selected: choice.selected))
                    #else
                    .buttonStyle(.bordered)
                    #endif
                }
                Text("Extra controls and saved styles are for this profile on this device.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder private func choices(_ group: Menu.Group, _ menu: Menu) -> some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: 8) {
            Text(group.title).font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(group.choices, id: \.title) { choice in
                        Button(choice.title) { apply(choice.action, menu) }
                            .buttonStyle(ChipButtonStyle(selected: choice.selected))
                            .accessibilityAddTraits(choice.selected ? .isSelected : [])
                    }
                }
            }
        }.focusSection()
        #else
        HStack {
            Text(group.title)
            Spacer()
            Picker(group.title, selection: Binding(
                get: { group.choices.first(where: \.selected)?.title ?? "" },
                set: { title in
                    if let choice = group.choices.first(where: { $0.title == title }) {
                        if let vertical = group.portrait { portrait = vertical }
                        apply(choice.action, menu)
                    }
                })) {
                ForEach(group.choices, id: \.title) { choice in Text(choice.title).tag(choice.title) }
            }
            .labelsHidden().pickerStyle(.menu)
        }
        #endif
    }

    private func fineSize(_ menu: Menu) -> some View {
        let scale = SubtitleStyle.safeScale(menu.look.scale)
        return HStack {
            Text("Fine size  ·  \(Int((scale * 100).rounded()))%")
            Spacer()
            ForEach([-1, 1], id: \.self) { delta in
                let next = SubtitleStyle.safeScale((scale * 100).rounded() / 100 + Double(delta) * SubtitleStyle.sizeScaleStep)
                Button {
                    var look = menu.look
                    look.scale = (next * 100).rounded() / 100
                    apply(.base(look), menu)
                } label: {
                    Image(systemName: delta < 0 ? "minus" : "plus").frame(minWidth: 36, minHeight: 36)
                }
                .accessibilityLabel(delta < 0 ? Text("Smaller") : Text("Bigger"))
                .disabled(next == scale)
                #if os(tvOS)
                .buttonStyle(ChipButtonStyle(selected: false))
                #else
                .buttonStyle(.bordered)
                #endif
            }
        }
    }

    private func apply(_ action: Menu.Action, _ menu: Menu) {
        refresh(menu.perform(action))
    }

    private func refresh(_ saved: Bool) {
        failed = !saved
        revision &+= 1
        changed()
    }
}

private extension SubtitleAppearanceActions {
    var baseGroups: [Group] {
        func group(_ name: String, _ key: WritableKeyPath<Look, String>, _ options: [(String, String)]) -> Group {
            Group(title: name, choices: options.map { id, label in
                var next = look
                next[keyPath: key] = id
                return Choice(title: String(localized: LocalizedStringResource(stringLiteral: label)),
                              selected: look[keyPath: key] == id, action: .base(next))
            })
        }
        return [
            group(String(localized: "Font"), \.font, SubtitleStyle.fonts),
            group(String(localized: "Size"), \.size, SubtitleStyle.sizes.map { ($0.id, $0.label) }),
            group(String(localized: "Colour"), \.color, SubtitleStyle.colors.map { ($0.id, $0.label) }),
            group(String(localized: "Brightness"), \.brightness, SubtitleStyle.brightnessLevels.map { ($0.id, $0.label) }),
            group(String(localized: "Background"), \.background, SubtitleStyle.backgrounds)
        ]
    }
}

private struct SubtitlePresetList: View {
    let menu: SubtitleAppearanceActions
    let apply: (SubtitleAppearanceActions.Action) -> Void
    @State private var editing: UUID?
    @State private var naming = false
    @State private var name = ""
    @State private var deleting: SubtitleStyle.Preset?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Saved styles").font(.headline).accessibilityAddTraits(.isHeader)
            if naming && editing == nil {
                nameField
            } else {
                Button("Save current style") { beginNaming(nil) }
                    .disabled(menu.local.presets.count >= SubtitleStyle.Preset.limit)
                if menu.local.presets.count >= SubtitleStyle.Preset.limit {
                    Text("You can keep 12 named styles. Delete one to save another.").font(.footnote)
                }
            }
            ForEach(menu.local.presets) { preset in
                let selected = preset.look == menu.look
                HStack {
                    Button {
                        apply(.apply(preset.id))
                    } label: {
                        HStack {
                            Text(verbatim: preset.name).lineLimit(2)
                            if selected { Image(systemName: "checkmark") }
                        }
                    }
                    .accessibilityLabel(String(localized: "Apply “\(preset.name)”"))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    Spacer()
                    Button {
                        naming = false
                        editing = editing == preset.id ? nil : preset.id
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(minWidth: 40, minHeight: 40)
                    }
                    .accessibilityLabel(String(localized: "Manage “\(preset.name)”"))
                }
                if editing == preset.id {
                    if naming { nameField }
                    else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                Button("Rename") { beginNaming(preset) }
                                Button("Move up") { apply(.move(preset.id, -1)) }
                                    .disabled(menu.local.presets.first?.id == preset.id)
                                Button("Move down") { apply(.move(preset.id, 1)) }
                                    .disabled(menu.local.presets.last?.id == preset.id)
                                Button("Delete", role: .destructive) { deleting = preset }
                            }
                        }
                    }
                }
            }
        }
        #if os(tvOS)
        .buttonStyle(ChipButtonStyle(selected: false))
        .focusSection()
        #else
        .buttonStyle(.bordered)
        #endif
        .alert("Delete saved style?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { entry in
            Button("Delete", role: .destructive) { apply(.delete(entry.id)); editing = nil }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text(verbatim: entry.name)
        }
    }

    private var nameField: some View {
        let valid = menu.local.availableName(name, excluding: editing) != nil
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Style name", text: $name).focused($focused)
                #if !os(tvOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .onSubmit { if valid { save() } }
            Text("Choose a unique name of up to 40 characters.").font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button("Save") { save() }.disabled(!valid)
                Button("Cancel", role: .cancel) { naming = false; name = "" }
            }
        }
        .onAppear { focused = true }
    }

    private func beginNaming(_ preset: SubtitleStyle.Preset?) {
        editing = preset?.id
        name = preset?.name ?? ""
        naming = true
    }

    private func save() {
        apply(editing.map { .rename($0, name) } ?? .saveNamed(name))
        naming = false
        name = ""
    }
}

#if os(iOS) || os(macOS)
private struct SubtitleGestureSample: View {
    let menu: SubtitleAppearanceActions
    let portrait: Bool
    let apply: (SubtitleAppearanceActions.Action) -> Void
    private struct Change {
        var edge: SubtitleStyle.Position?
        var scale: CGFloat = 1
    }
    @GestureState private var movement = Change()

    var body: some View {
        let look = menu.preview(portrait: portrait, position: movement.edge, magnification: movement.scale)
        SubtitleAppearanceSample(look: look, portrait: portrait)
            .overlay {
                GeometryReader { area in
                    Color.clear.contentShape(Rectangle())
                        .gesture(MagnificationGesture().simultaneously(with: DragGesture(minimumDistance: 10))
                            .updating($movement) { value, live, _ in
                                live.scale = value.first ?? 1
                                live.edge = value.second.map { edge($0.location.y, area.size.height) }
                            }
                            .onEnded { value in
                                let target = value.second.map { edge($0.location.y, area.size.height) }
                                apply(.gesture(portrait: portrait, position: target, magnification: value.first ?? 1))
                            })
                }
                .allowsHitTesting(menu.local.positionLocked != true || menu.local.sizeLocked != true)
                .accessibilityHidden(true)
            }
    }

    private func edge(_ y: CGFloat, _ height: CGFloat) -> SubtitleStyle.Position {
        let fraction = y / max(height, 1)
        return fraction < 0.33 ? .top : fraction < 0.72 ? .raised : .bottom
    }
}

private struct SubtitleFontPicker: View {
    let menu: SubtitleAppearanceActions
    let refresh: (Bool) -> Void
    @State private var picking = false
    @State private var confirming = false
    @State private var owner: SubtitleAppearanceActions?
    @State private var request: URL?
    @State private var unreadable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Local subtitle font").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Choose one local TTF or OTF file up to 4 MB. The preview and supported text overlays can use this private copy. Other players keep the built-in font.")
                .font(.footnote).foregroundStyle(.secondary)
            if let id = menu.local.importedFont {
                Toggle("Use local font", isOn: Binding(get: { menu.look.adjustments.fontID == id }, set: { use in
                    var next = menu.look.adjustments
                    next.fontID = use ? id : nil
                    refresh(menu.perform(.change(next)))
                }))
                Button("Remove font", role: .destructive) { confirming = true }
            } else if request != nil {
                ProgressView("Checking font…")
            } else {
                Button("Choose font file") { owner = menu; unreadable = false; picking = true }
            }
            if unreadable {
                Text("Could not read this font. Choose a valid file stored on this device.").font(.callout)
            }
        }
        .buttonStyle(.bordered)
        .alert("Remove local font?", isPresented: $confirming) {
            Button("Remove font", role: .destructive) { refresh(menu.removeFont()) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saved styles that used this font will return to their built-in font.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.font]) { result in
            guard owner?.current == true else { return }
            switch result {
            case .success(let url): request = url
            case .failure(let error): unreadable = (error as? CocoaError)?.code != .userCancelled
            }
        }
        .task(id: request) {
            guard let url = request, let owner else { return }
            defer { if request == url { request = nil } }
            guard owner.current else { return }
            let job = Task.detached(priority: .userInitiated) { SubtitleLocalFont.read(url) }
            let font = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, request == url, owner.current else { return }
            guard let font else { unreadable = true; return }
            refresh(owner.install(font))
        }
    }
}
#endif
