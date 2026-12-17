import SwiftUI

struct SourcePatternSettings: View {
    @ObservedObject private var store = SourcePatternStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let state = store.state, !state.kids {
                Toggle("Sync Avoid list on this device", isOn: Binding(
                    get: { state.enabled },
                    set: { store.enable($0, original: state) }))
                    .tint(Theme.Palette.accent)
                Text("Uses this profile’s shared list. Your manual filters and exceptions stay separate. Turning this off keeps the shared list on your other devices.")
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if state.enabled {
                    if let saved = state.saved {
                        Editor(store: store, state: state, saved: saved).id(state.id)
                    } else {
                        Text("The shared list is unavailable. Try again after this profile finishes syncing.")
                        Button("Try again") { store.refresh() }.buttonStyle(ChipButtonStyle())
                    }
                }
            }
        }
        .onAppear { store.refresh() }
    }

    private struct Editor: View {
        let store: SourcePatternStore
        let state: SourcePatternStore.State
        let saved: SourcePatternTerms
        @State private var original: SourcePatternStore.State?
        @State private var draft = ""
        @State private var preview: SourcePatternTerms?
        @State private var message: String?
        @State private var saving = false

        var body: some View {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                if let original {
                    Text("Enter up to 32 literal terms separated by commas. Each can contain up to 48 letters, numbers, spaces, dots, hyphens, underscores or plus signs. Only share public source labels.")
                    TextField("Avoid list", text: Binding(get: { draft }, set: {
                        draft = $0
                        preview = nil
                        message = nil
                    }))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(Theme.Space.sm)
                    .vortxGlassField(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    if !saving && original.baseline != state.baseline {
                        Text("This list changed on another device. Review the latest list before editing again.")
                        Text(saved.text)
                        Button("Load latest list") { edit() }
                    } else if let preview {
                        Text(preview.terms.isEmpty ? "Remove the shared list from this profile on all devices?" :
                             "Replace the shared list on all devices with these terms?")
                        if !preview.terms.isEmpty { Text(preview.text) }
                        Button(preview.terms.isEmpty ? "Remove shared list" : "Save shared list") {
                            saving = true
                            Task { @MainActor in
                                defer { saving = false }
                                do {
                                    try await store.save(preview, original: original)
                                    self.original = nil
                                    message = "Saved for profile sync."
                                } catch {
                                    message = "Could not save this list. Check the latest version and try again."
                                }
                            }
                        }
                    } else {
                        Button("Review changes") {
                            let terms = try? SourcePatternTerms.parse(draft.replacingOccurrences(of: ",", with: "\n"))
                            if let terms, terms != saved { preview = terms }
                            else { message = terms == nil ? "Check the format and length of each term." : "No changes to save." }
                        }
                        if !saved.terms.isEmpty {
                            Button("Remove shared list…") { preview = .empty }
                        }
                    }
                    Button("Cancel") { self.original = nil; message = nil }
                } else {
                    Button(saved.terms.isEmpty ? "Add shared Avoid terms" : "Edit shared Avoid terms") { edit() }
                    if state.exceptions == nil {
                        Text("This device can’t read its local exceptions. All shared terms apply until the exceptions can be read.")
                    } else if let exceptions = state.exceptions, !saved.terms.isEmpty || !exceptions.terms.isEmpty {
                        Text("Use on this device")
                        ForEach(saved.terms + exceptions.terms.filter { !saved.terms.contains($0) }, id: \.self) { term in
                            let present = saved.terms.contains(term)
                            Toggle(present ? term : "\(term) (no longer shared)", isOn: Binding(
                                get: { !exceptions.terms.contains(term) },
                                set: { _ in
                                    do { try store.toggleException(term, original: state); message = nil }
                                    catch { message = "Check this list or remove an exception first. The limit is 32." }
                                }))
                                .tint(Theme.Palette.accent)
                        }
                    }
                }
                if let message { Text(message) }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textPrimary)
            .buttonStyle(ChipButtonStyle(profileTinted: true))
            .disabled(saving)
        }

        private func edit() {
            original = state
            draft = saved.terms.joined(separator: ", ")
            preview = nil
            message = nil
        }
    }
}
