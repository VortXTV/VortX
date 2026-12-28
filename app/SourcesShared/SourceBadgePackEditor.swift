import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private extension SourceBadgeLayout.Preset {
    var title: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .essentials: "Essentials"
        case .technical: "Technical"
        }
    }
}

private enum BadgeExample: CaseIterable {
    case cinema, direct, torrent, warning, filename

    var title: LocalizedStringKey {
        switch self {
        case .cinema: "Cinema"
        case .direct: "Direct"
        case .torrent: "Torrent"
        case .warning: "Low quality"
        case .filename: "Filename"
        }
    }

    func sample(_ filename: String) -> SourceBadgeSample {
        switch self {
        case .cinema:
            return .init(quality: "4K", pills: ["DV", "HDR10", "ATMOS 7.1"], facts: ["Remux", "HEVC", "28 GB", "EN FR"],
                         cached: true, languages: ["en", "fr"])
        case .direct:
            return .init(quality: "1080p", pills: ["AAC 5.1"], facts: ["WEB", "AV1", "Direct", "2.1 GB", "DE EN"],
                         languages: ["de", "en"])
        case .torrent:
            return .init(quality: "1080p", pills: ["DTS-HD MA 5.1"], facts: ["BluRay", "H.264", "8.3 GB", "42 seeders"])
        case .warning:
            return .init(quality: "720p", pills: ["CAM"], facts: ["850 MB"])
        case .filename:
            // Only the filename reaches the display parser. No URL, add-on or selection is created.
            guard let data = try? JSONEncoder().encode(["behaviorHints": ["filename": filename]]),
                  let stream = try? JSONDecoder().decode(CoreStream.self, from: data) else { return .init(quality: nil, pills: [], facts: []) }
            return SourceBadgeSample(StreamRanking.customBadgeFacts(stream))
        }
    }
}

private struct BadgePackPreview: View {
    let pack: SourceBadgePack
    let sample: SourceBadgeSample
    @ObservedObject private var theme = ThemeManager.shared

    var body: some View {
        let choice = pack.choice
        let palette = choice.style == "classic" ? nil : SourceBadgeColours(theme: theme, style: choice.style, tints: choice.tints)
        let visible = sample.applying(pack.layout)
        VStack(alignment: .leading, spacing: 8) {
            Text("Preview").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if visible.spoken.isEmpty {
                Text("All details for this example are hidden.").font(.callout)
            } else {
                SourceBadgePreview(sample: visible, palette: palette)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(theme.surface1, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// The editor owns a draft. Only Save or a confirmed removal can change this profile's local pack.
struct SourceBadgePackEditor: View {
    struct Opening: Identifiable {
        let id = UUID()
        let visit: SourceBadgeVisit
        let saved: SourceBadgePack?
        let initial: SourceBadgePack
    }

    let opening: Opening
    let save: (SourceBadgePack?) -> Bool
    @State private var draft: SourceBadgePack
    @ObservedObject private var theme = ThemeManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @ReducedMotion private var reduceMotion
    @State private var example = BadgeExample.cinema
    @State private var filename = "Example.2160p.WEB-DL.DV.Atmos.5.1.HEVC.mkv"
    @State private var confirmingReset = false
    @State private var conflict = false

    init(opening: Opening, save: @escaping (SourceBadgePack?) -> Bool) {
        self.opening = opening
        self.save = save
        _draft = State(initialValue: opening.initial)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(ChipButtonStyle())
                        #if os(macOS)
                        .keyboardShortcut(.cancelAction)
                        #endif
                    Spacer()
                    Button("Save") { finish(draft) }
                        .buttonStyle(ChipButtonStyle(selected: true, profileTinted: true))
                        #if os(macOS)
                        .keyboardShortcut(.defaultAction)
                        #endif
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                GeometryReader { area in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18, pinnedViews:
                            area.size.height > 420 && !typeSize.isAccessibilitySize ? [.sectionHeaders] : []) {
                            Section {
                                examples
                                appearance
                                categories
                                transfer
                            } header: {
                                BadgePackPreview(pack: draft, sample: example.sample(filename))
                                    .padding(.vertical, 8).background(theme.canvas)
                            }
                        }
                        .padding(.horizontal, 24).padding(.bottom, 36)
                        .frame(maxWidth: 1050)
                    }
                }
            }
            .navigationTitle("Source badges")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #elseif os(tvOS)
            .onExitCommand { dismiss() }
            #endif
            .background(theme.canvas.ignoresSafeArea())
        }
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 640, minHeight: 420, idealHeight: 680)
        #endif
        .alert("Remove custom badges?", isPresented: $confirmingReset) {
            Button("Remove", role: .destructive) { finish(nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved layout and draft on this device. Your original badge style and colours will return.")
        }
        .alert("Badges changed elsewhere", isPresented: $conflict) {
            Button("Close") { dismiss() }
        } message: {
            Text("Your draft was not saved. Open the badge editor again to see the latest settings.")
        }
    }

    private func finish(_ value: SourceBadgePack?) {
        if save(value) { dismiss() } else { conflict = true }
    }

    @ViewBuilder private var examples: some View {
        FlowLayout(spacing: 4, constrainOversizedItems: true) {
            ForEach(BadgeExample.allCases, id: \.self) { item in
                Button(item.title) { example = item }
                    .buttonStyle(ChipButtonStyle(selected: item == example, profileTinted: true))
                    .accessibilityAddTraits(item == example ? .isSelected : [])
            }
        }
        if example == .filename {
            TextField("Example filename", text: Binding(get: { filename }, set: { next in
                if next.utf8.count <= 512 { filename = next }
            }))
            .autocorrectionDisabled()
            .privacySensitive()
            #if !os(macOS)
            .textInputAutocapitalization(.never)
            #endif
            #if !os(tvOS)
            .textFieldStyle(.roundedBorder)
            #endif
            Text("For preview only. The filename stays on this device and is left out of exports.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var appearance: some View {
        Text("Badge style").font(.headline)
        FlowLayout(spacing: 4, constrainOversizedItems: true) {
            ForEach(SourceBadgeChoice.styles, id: \.self) { style in
                Button { draft.choice.answer(style) } label: {
                    Text(verbatim: style.capitalized)
                }
                .buttonStyle(ChipButtonStyle(selected: draft.choice.style == style, profileTinted: true))
                .accessibilityAddTraits(draft.choice.style == style ? .isSelected : [])
            }
            if draft.choice.style == "tinted" {
                NavigationLink {
                    SourceBadgeEditor(choice: $draft.choice, theme: theme)
                } label: {
                    Label("Badge colours", systemImage: "paintpalette")
                }
                .buttonStyle(ChipButtonStyle())
            }
        }
        Text("Presets").font(.headline)
        FlowLayout(spacing: 4, constrainOversizedItems: true) {
            ForEach(SourceBadgeLayout.Preset.allCases, id: \.self) { preset in
                let layout = SourceBadgeLayout.preset(preset)
                Button(preset.title) { draft.layout = layout }
                    .buttonStyle(ChipButtonStyle(selected: layout == draft.layout, profileTinted: true))
                    .accessibilityAddTraits(layout == draft.layout ? .isSelected : [])
            }
        }
        Text("Presets change the order and visibility. Choose Tinted to edit each colour.")
            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var categories: some View {
        Text("Order and visibility").font(.headline)
        Text("Only details reported by the source are shown. Cache status, warnings, provider names and release notes stay visible.")
            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        ForEach(draft.layout.order, id: \.self) { key in
            category(key)
        }
    }

    private func category(_ key: String) -> some View {
        let name = Self.displayName(key)
        let shown = !draft.layout.hidden.contains(key)
        let position = (draft.layout.order.firstIndex(of: key) ?? 0) + 1
        return HStack(spacing: 8) {
            Button { draft.layout.toggle(key) } label: {
                HStack(spacing: 12) {
                    Image(systemName: shown ? "eye" : "eye.slash").frame(width: 24)
                    Text(verbatim: name).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(shown ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .frame(minHeight: 44).padding(.horizontal, 12)
            }
            .vortxCardButton()
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(shown ? Text("Shown, position \(position)") : Text("Hidden, position \(position)"))
            .accessibilityHint("Show or hide this badge")
            moveButton(key, name, earlier: true)
            moveButton(key, name, earlier: false)
        }
        .padding(6)
        .background(theme.surface1, in: RoundedRectangle(cornerRadius: 14))
    }

    private func moveButton(_ key: String, _ name: String, earlier: Bool) -> some View {
        let disabled = (earlier ? draft.layout.order.first : draft.layout.order.last) == key
        return Button {
            draft.layout.move(key, by: earlier ? -1 : 1)
        } label: {
            Image(systemName: earlier ? "arrow.up" : "arrow.down")
                .font(.body.bold())
                #if os(tvOS)
                .frame(width: 64, height: 64)
                #else
                .frame(width: 44, height: 44)
                #endif
                .foregroundStyle(disabled ? Theme.Palette.textSecondary : Theme.Palette.textPrimary)
                .background(.primary.opacity(disabled ? 0.02 : 0.09), in: Circle())
        }
        .buttonStyle(VortXButtonStyle(shape: Circle()))
        .disabled(disabled)
        .accessibilityLabel(earlier ? Text("Move \(name) up") : Text("Move \(name) down"))
    }

    static func displayName(_ key: String) -> String {
        switch key {
        case "quality": String(localized: "Quality")
        case "range": String(localized: "Dynamic range")
        case "audio": String(localized: "Audio")
        case "sourceType": String(localized: "Source type")
        case "codec": String(localized: "Video codec")
        case "direct": String(localized: "Direct")
        case "size": String(localized: "File size")
        case "seeders": String(localized: "Seeders")
        default: String(localized: "Languages")
        }
    }

    @ViewBuilder private var transfer: some View {
        Divider()
        Text("Saved for this profile on this device. Use a badge pack to share a layout with another device.")
            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        NavigationLink {
            SourceBadgePackTransfer(draft: $draft, visit: opening.visit)
        } label: {
            Label("Import or export a pack", systemImage: "arrow.left.arrow.right")
        }
        .buttonStyle(ChipButtonStyle())
        Button("Reset draft to Classic") { draft = .init(choice: .init()) }
            .buttonStyle(ChipButtonStyle())
        if opening.saved != nil {
            Button("Remove custom badges", role: .destructive) { confirmingReset = true }
                .buttonStyle(ChipButtonStyle())
        }
    }
}

#if !os(tvOS)
import UniformTypeIdentifiers

private struct BadgePackDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let bytes: Data

    init(_ pack: SourceBadgePack) { bytes = Data(pack.json.utf8) }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw SourceBadgePack.Failure.malformed }
        self.init(try SourceBadgePack.decode(data))
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}
#endif

private struct SourceBadgePackTransfer: View {
    private struct Read: Identifiable, Sendable {
        enum Input: Sendable { case text(String), link(String), file(URL) }
        let id = UUID()
        let input: Input

        func preview() async throws -> SourceBadgePack.Preview {
            let data: Data
            try Task.checkCancellation()
            switch input {
            case .text(let text): data = Data(text.utf8)
            case .link(let address): data = try await SourceBadgeImport.load(address)
            case .file(let url):
                #if os(tvOS)
                throw SourceBadgePack.Failure.unavailable
                #else
                data = try SourceBadgeImport.readFile(url)
                #endif
            }
            try Task.checkCancellation()
            return try SourceBadgePack.preview(data)
        }
    }

    @Binding var draft: SourceBadgePack
    let visit: SourceBadgeVisit
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var theme = ThemeManager.shared
    @State private var input = ""
    @State private var read: Read?
    @State private var review: SourceBadgePack.Preview?
    @State private var message: LocalizedStringKey?
    #if os(tvOS)
    @State private var code: CGImage?
    #else
    @State private var choosing = false
    @State private var exporting = false
    @State private var copied = false
    #endif

    private var current: Bool { visit == ProfileStore.shared.editableBadgeVisit }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let review {
                    confirmation(review)
                } else {
                    importControls
                    if let message {
                        Text(message).foregroundStyle(Theme.Palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    exportControls
                }
            }
            .padding(24)
            .frame(maxWidth: 940, alignment: .leading)
        }
        .background(theme.canvas.ignoresSafeArea())
        .navigationTitle("Badge packs")
        .task(id: read?.id) {
            guard let read, current else { return }
            do {
                let preview = try await read.preview()
                guard !Task.isCancelled, current, read.id == self.read?.id else { return }
                review = preview
                input = ""
            } catch {
                guard !Task.isCancelled, current, read.id == self.read?.id else { return }
                switch error {
                case SourceBadgePack.Failure.tooLarge:
                    message = "This pack exceeds 64 KB. Choose a smaller pack."
                case SourceBadgePack.Failure.unsupported:
                    message = "This format or version is unsupported. Choose a version 1 pack or a filter list with recognised categories."
                case SourceBadgePack.Failure.unavailable, is URLError:
                    message = "Couldn’t open this pack. Choose a local JSON file or a direct public HTTPS address without redirects or query parameters."
                default:
                    message = "This pack is invalid. Check the categories, colours and JSON format."
                }
            }
            self.read = nil
        }
        .onDisappear { read = nil }
        #if !os(tvOS)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { result in
            guard current else { return }
            switch result {
            case .success(let url): start(.file(url))
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { message = "Couldn’t open the selected file." }
            }
        }
        .fileExporter(isPresented: $exporting, document: BadgePackDocument(draft), contentType: .json, defaultFilename: "Source Badges") { result in
            guard current else { return }
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                message = "Couldn’t save the badge pack."
            }
        }
        #endif
    }

    private func start(_ source: Read.Input) {
        guard current else { return }
        message = nil
        read = Read(input: source)
    }

    private func accept(_ text: String) {
        guard current else { return }
        read = nil
        if text.utf8.count > SourceBadgePack.maximumBytes {
            input = ""
            message = "This pack exceeds 64 KB. Choose a smaller pack."
        } else {
            input = text
            message = nil
        }
    }

    @ViewBuilder private var importControls: some View {
        Text("Import").font(.headline)
        Text("Review a JSON pack up to 64 KB before replacing the draft. Only Preview link contacts the chosen HTTPS address.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        #if os(tvOS)
        Text("Use the Apple TV Remote keyboard on your phone to paste a pack or a public link.")
            .font(.callout).foregroundStyle(.secondary)
        #endif
        TextField("JSON or direct HTTPS link", text: Binding(get: { input }, set: accept))
            .autocorrectionDisabled()
            .privacySensitive()
            #if !os(macOS)
            .textInputAutocapitalization(.never)
            #endif
            #if !os(tvOS)
            .textFieldStyle(.roundedBorder)
            #endif
        if read != nil {
            HStack {
                ProgressView()
                Button("Cancel import") { read = nil }.buttonStyle(ChipButtonStyle())
            }
        } else {
            FlowLayout(spacing: 6, constrainOversizedItems: true) {
                #if !os(tvOS)
                PasteButton(payloadType: String.self) { values in
                    if values.count == 1 { accept(values[0]) }
                }
                Button("Choose file") { choosing = true }.buttonStyle(ChipButtonStyle())
                #endif
                let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.lowercased().hasPrefix("https://") {
                    Button("Preview link") { start(.link(value)) }
                        .buttonStyle(ChipButtonStyle(selected: true, profileTinted: true))
                } else {
                    Button("Preview JSON") { start(.text(input)) }
                        .buttonStyle(ChipButtonStyle(selected: !value.isEmpty, profileTinted: true))
                        .disabled(value.isEmpty)
                }
            }
        }
    }

    @ViewBuilder private func confirmation(_ preview: SourceBadgePack.Preview) -> some View {
        let pack = preview.pack
        let shown = pack.layout.order.filter { !pack.layout.hidden.contains($0) }.map(Self.title)
        let hidden = pack.layout.order.filter(pack.layout.hidden.contains).map(Self.title)
        Text("Review imported badges").font(.title2.bold())
        if let mapped = preview.mapped {
            Text("Matched \(mapped) categories by name. Skipped \(preview.ignored) unrecognised or repeated filters. Only the first match for a category is used. Patterns, custom text and artwork are ignored.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        BadgePackPreview(pack: pack, sample: BadgeExample.cinema.sample(""))
        BadgePackPreview(pack: pack, sample: BadgeExample.torrent.sample(""))
        Text("Style · \(pack.choice.style.capitalized) · \(pack.choice.tints.count) custom colours")
        if shown.isEmpty { Text("All editable categories will be hidden.") }
        else { Text("Shown in order · \(shown.joined(separator: " · "))") }
        if !hidden.isEmpty { Text("Hidden · \(hidden.joined(separator: " · "))") }
        Text("This replaces the draft. Save in the editor to apply it to this profile.")
            .font(.callout).foregroundStyle(.secondary)
        FlowLayout(spacing: 6, constrainOversizedItems: true) {
            Button("Keep current draft") { review = nil }.buttonStyle(ChipButtonStyle())
            Button("Replace draft") {
                guard current else { return }
                draft = pack
                dismiss()
            }
            .buttonStyle(ChipButtonStyle(selected: true, profileTinted: true))
        }
    }

    private static func title(_ key: String) -> String { SourceBadgePackEditor.displayName(key) }

    @ViewBuilder private var exportControls: some View {
        Text("Export draft").font(.headline)
        Text("Includes the style, category order, visibility and colours only.")
            .font(.callout).foregroundStyle(.secondary)
        #if os(tvOS)
        Button("Show QR code") {
            guard current else { return }
            code = QRCodeImage.make(draft.json)
            if code == nil { message = "Couldn’t create a QR code." }
        }
        .buttonStyle(ChipButtonStyle())
        if let code {
            Image(decorative: code, scale: 1)
                .interpolation(.none).resizable().scaledToFit()
                .frame(width: 480, height: 480).padding(40).background(.white)
                .accessibilityLabel("QR code for the badge pack")
            Button("Hide QR code") { self.code = nil }.buttonStyle(ChipButtonStyle())
        }
        #else
        FlowLayout(spacing: 6, constrainOversizedItems: true) {
            Button {
                guard current else { return }
                #if os(macOS)
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(draft.json, forType: .string)
                #else
                UIPasteboard.general.string = draft.json
                copied = true
                #endif
            } label: {
                if copied { Label("Copied", systemImage: "checkmark") }
                else { Label("Copy JSON", systemImage: "doc.on.doc") }
            }
            .buttonStyle(ChipButtonStyle())
            ShareLink(item: draft.json) { Label("Share", systemImage: "square.and.arrow.up") }
                .buttonStyle(ChipButtonStyle())
            Button("Save file") { exporting = true }
                .buttonStyle(ChipButtonStyle())
        }
        #endif
    }
}
