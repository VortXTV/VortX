import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
import os

private struct SetupFile: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let id = UUID()
    let code: String
    let owner: SimpleViewVisit
    private let valid = OSAllocatedUnfairLock(initialState: true)

    init(code: String, owner: SimpleViewVisit) { self.code = code; self.owner = owner }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func revoke() { valid.withLock { $0 = false } }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard LegacyWatchOwnership.applicationEpochIsCurrent(owner.selection),
              CredentialScopeRegistry.shared.capture().generation == owner.binding,
              valid.withLock({ $0 }) else { throw CocoaError(.userCancelled) }
        return FileWrapper(regularFileWithContents: Data(code.utf8))
    }
}
#endif

struct PortableSetupButton: View {
    let owner: SimpleViewVisit
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @State private var showing = false

    var body: some View {
        if profiles.active?.hasPin == false, owner == SimpleViewVisit.current(profiles, account) {
            Button {
                showing = profiles.active?.hasPin == false && owner == SimpleViewVisit.current(profiles, account)
            } label: {
                Label("Transfer setup", systemImage: "arrow.left.arrow.right")
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .padding(Theme.Space.md).vortxSettingsCard()
            }
            .vortxCardButton()
            .accessibilityHint("Export, import or reset selected layout choices for this profile.")
            .sheet(isPresented: $showing) { PortableSetupEditor(owner: owner) }
        }
    }
}

private extension PortableSetup.Group {
    var title: String {
        switch self {
        case .gradient: String(localized: "Background gradient")
        case .font: String(localized: "Typeface")
        case .sizing: String(localized: "Comfortable sizing")
        case .simple: String(localized: "Simple view")
        case .navigation: String(localized: "Navigation")
        case .margin: String(localized: "Extra TV edge space")
        }
    }

    func label(_ value: Int) -> String {
        switch self {
        case .gradient: [String(localized: "Off"), String(localized: "Dusk"), String(localized: "Ocean")][value]
        case .font: [String(localized: "Default"), String(localized: "Serif"), String(localized: "Rounded")][value]
        case .navigation: value == 1 ? String(localized: "Top") : String(localized: "Bottom")
        default: value == 1 ? String(localized: "On") : String(localized: "Off")
        }
    }
}

private struct PortableSetupEditor: View {
    private enum Action { case export, restore, reset }
    private enum Step {
        case start, review(Action, PortableSetup), output(String), applied(SimpleViewOptions), undone
    }

    let owner: SimpleViewVisit
    @Environment(\.dismiss) private var dismiss
    @Environment(\.simpleViewVisit) private var visit
    @Environment(\.simpleViewOptions) private var layout
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @State private var before: SimpleViewOptions
    @State private var step = Step.start
    @State private var selected = Set<PortableSetup.Group>()
    @State private var input = ""
    @State private var message: LocalizedStringKey?
    #if os(tvOS)
    private let screen = PortableSetup.Screen.tv
    #else
    #if os(macOS)
    private let screen = PortableSetup.Screen.desktop
    #else
    private let screen = PortableSetup.Screen.compact
    #endif
    @State private var picking = false
    @State private var file: URL?
    @State private var exporting = false
    @State private var document: SetupFile?
    #endif

    init(owner: SimpleViewVisit) {
        self.owner = owner
        _before = State(initialValue: owner.load())
    }

    private var current: Bool {
        // The environment refreshes on edits in another window. Re-read storage at each action too.
        let _ = layout
        return visit == owner && profiles.active?.hasPin == false &&
            owner == SimpleViewVisit.current(profiles, account) && owner.load() == before
    }

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            HStack {
                Text("Portable setup").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close") { dismiss() }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    if !current {
                        Text("Settings changed. Reopen Transfer setup.")
                    } else {
                        if let message { Text(message).font(.headline) }
                        switch step {
                        case .start: start
                        case .review(let action, let setup): review(action, setup)
                        case .output(let code): output(code)
                        case .applied(let original):
                            Text("Selected choices saved for this profile on this device.")
                            Button("Undo changes") { save(original, undo: true) }
                        case .undone: Text("Previous choices restored.")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.Space.sm)
            }
        }
        .buttonStyle(.bordered)
        .padding(Theme.Space.md)
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
        #if os(macOS) || os(tvOS)
        .onExitCommand { dismiss() }
        #endif
        #if !os(tvOS)
        .onDisappear { retire() }
        .onValueChange(of: current) { if !$0 { retire() } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.plainText]) { result in
            guard current, case .start = step else { return }
            if case .success(let url) = result { file = url }
            else if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                message = "Could not open the setup file."
            }
        }
        .task(id: file) {
            guard let url = file, current else { return }
            let data = await Task.detached { try? SourceBadgeImport.readFile(url) }.value
            guard !Task.isCancelled, file == url, current, case .start = step else { return }
            file = nil
            guard let data, data.count <= PortableSetup.limit, let text = String(data: data, encoding: .utf8)
            else { message = "Choose a setup text file up to 32 bytes."; return }
            inspect(text)
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                      defaultFilename: "VortX-setup.txt") { [id = document?.id] result in
            guard id == document?.id, current else { return }
            defer { retire() }
            switch result {
            case .success: message = "Setup file saved."
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { message = "Could not save the setup file." }
            }
        }
        #endif
    }

    @ViewBuilder private var start: some View {
        Text("Choose which layout settings to take with you. Codes contain only the choices you select. Other settings stay as they are.")
        Button("Export choices") { begin(.export, PortableSetup(before, screen: screen)) }
        Button("Review defaults") { begin(.reset, PortableSetup(.init(), screen: screen)) }
        Text("Import").font(.headline).accessibilityAddTraits(.isHeader)
        TextField("Setup code", text: Binding(get: { input }, set: { value in
            guard current else { return }
            #if !os(tvOS)
            file = nil
            #endif
            input = value.utf8.count <= PortableSetup.limit ? value : ""
            message = input == value ? nil : "Setup code is too long."
        }))
        .autocorrectionDisabled()
        #if !os(macOS)
        .textInputAutocapitalization(.characters)
        #endif
        .frame(minHeight: 48)
        Button("Preview code") { inspect(input) }.disabled(input.isEmpty)
        #if !os(tvOS)
        Button("Open text file") {
            guard current else { return }
            message = nil
            input = ""
            picking = true
        }.disabled(file != nil)
        #endif
    }

    private func begin(_ action: Action, _ setup: PortableSetup) {
        guard current else { return }
        #if !os(tvOS)
        file = nil
        #endif
        message = nil
        input = ""
        selected = []
        step = .review(action, setup)
    }

    private func inspect(_ text: String) {
        guard current else { return }
        guard let incoming = PortableSetup(code: text) else {
            message = "Invalid or unsupported setup code. Nothing changed."
            return
        }
        begin(.restore, incoming)
    }

    @ViewBuilder private func review(_ action: Action, _ setup: PortableSetup) -> some View {
        let local = PortableSetup(before, screen: screen)
        let skipped = setup.skipped(on: screen)
        switch action {
        case .export: Text("Include in the code").font(.headline)
        case .restore: Text("Current and incoming choices").font(.headline)
        case .reset: Text("Reset selected choices to defaults").font(.headline)
        }
        ForEach(PortableSetup.Group.allCases, id: \.self) { group in
            if let value = setup.choices[group] {
                if skipped.contains(group) {
                    Text("\(group.title) · Unavailable on this device").foregroundStyle(Theme.Palette.textSecondary)
                } else if let previous = local.choices[group] {
                    if action != .export && value == previous {
                        Text("\(group.title) · \(group.label(value)) · Unchanged").foregroundStyle(Theme.Palette.textSecondary)
                    } else {
                        Toggle(isOn: Binding(get: { selected.contains(group) }, set: { enabled in
                            if enabled { selected.insert(group) } else { selected.remove(group) }
                        })) {
                            VStack(alignment: .leading) {
                                Text(group.title)
                                if action == .export { Text(group.label(value)) }
                                else { Text("\(group.label(previous)) to \(group.label(value))") }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(minHeight: 48)
                    }
                }
            }
        }
        if action == .export {
            Button("Create code") {
                guard current, let code = setup.code(selected) else { return }
                step = .output(code)
            }.disabled(selected.isEmpty)
        } else {
            Button("Apply selected changes") {
                guard !selected.isEmpty else { return }
                save(setup.applying(selected, to: before, screen: screen), undo: false)
            }.disabled(selected.isEmpty)
        }
        Button("Cancel") { step = .start; message = nil }
    }

    private func save(_ next: SimpleViewOptions, undo: Bool) {
        let original = before
        guard current, owner.apply(next, replacing: original, profiles: profiles, account: account) else {
            message = "Could not save these choices. Reopen Transfer setup."
            return
        }
        message = nil
        before = next
        step = undo ? .undone : .applied(original)
    }

    @ViewBuilder private func output(_ code: String) -> some View {
        Text("Enter this setup code on your other device.")
        Text(verbatim: code).font(.body.monospaced())
            #if os(tvOS)
            .focusable()
            #else
            .textSelection(.enabled)
            #endif
        #if !os(tvOS)
        Button("Save text file") {
            guard current else { return }
            document?.revoke()
            document = SetupFile(code: code, owner: owner)
            exporting = true
        }
        #endif
    }

    #if !os(tvOS)
    private func retire() {
        document?.revoke()
        document = nil
        file = nil
    }
    #endif
}
