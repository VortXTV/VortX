import Foundation

@main
enum SourceControlsLayoutContractTests {
    static func main() throws {
        let source = try String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        let controls = source.components(separatedBy: "@ViewBuilder private var controlBar: some View {")[1]
            .components(separatedBy: "\n    }")[0]
            .components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }.joined(separator: "\n")
        let stack = "VStack(alignment: .leading, spacing: Theme.Space.sm) {"
        precondition(controls.hasPrefix(stack + "\nif let best = bestStream,")
                     && controls.contains("\n\(stack)\nif showsPrimaryPlayButton {"),
                     "Play and selectors stack vertically above the All sources row")
        let play = controls.components(separatedBy: "if showsPrimaryPlayButton {")[1]
            .components(separatedBy: "FlowLayout(")[0]
        precondition(play.contains("let waitingForWatch = loading && earlyWatchGeneration == nil")
                     && play.contains(".disabled(waitingForWatch || watchPreparation != nil)"),
                     "Watch waits for sources without an early offer and blocks duplicate preparation")
        precondition(play.contains("playBest(groups.flatMap(\\.streams), best)"))
        precondition(controls.contains("}\nFlowLayout(spacing: Theme.Space.sm) {\nqualityMenu\nlaunchPlayerMenu\naudioLanguageMenu\n}"),
                     "all selectors wrap below the optional Play button")
        precondition(controls.contains("showAllSources.toggle()"))
        let glass = try String(contentsOfFile: "app/SourcesShared/GlassStyle.swift", encoding: .utf8)
        let chip = glass.components(separatedBy: "func vortxGlassChip(selected: Bool, tint: Color = Theme.Palette.accent) -> some View {")[1]
            .components(separatedBy: "/// A list-row / stream-row")[0]
        precondition(chip.contains("VortXGlassControlModifier(shape: Capsule(style: .continuous), tint: tint,"))
        precondition(chip.contains("#if os(tvOS)\n        vortxTVChip(selected: selected, tint: tint)"))
        precondition(!chip.contains("opaqueTVFill") && !chip.contains(".overlay("))
        let face = glass.components(separatedBy: "private struct VortXGlassControlModifier")[1]
            .components(separatedBy: "extension View {")[0]
        let menuChip = glass.components(separatedBy: "func vortxMenuChip(")[1].components(separatedBy: "\n    }")[0]
        precondition(menuChip.contains("cap: .frost") && !menuChip.contains(".overlay("),
                     "compact menu faces cannot emit a second native glass rim")
        // Check both movie and episode paths. A plain Download button has no menu wrapper.
        for marker in ["private func qualityMenu(", "private var qualityMenu:", "private var movieAudioLanguageMenu:",
                       "private var audioLanguageMenu:", "private var launchPlayerMenu:", "private func episodeDownloadMenu("] {
            let matches = source.components(separatedBy: marker).dropFirst()
            precondition(matches.count == (marker == "private var launchPlayerMenu:" ? 2 : 1), marker)
            for match in matches {
                let menu = match.components(separatedBy: "\n    }")[0]
                let phone = menu.components(separatedBy: "#if os(iOS)").last!.components(separatedBy: "#else")[0]
                precondition(menu.contains("Menu {") && phone.components(separatedBy: ".menuStyle(.button)").count == 2
                             && phone.components(separatedBy: ".buttonStyle(ChipButtonStyle(").count == 2
                             && phone.contains("menu: true")
                             && !menu.contains(".glassEffect(") && !menu.contains(".vortxGlassChip("),
                             "one chip surface for " + marker)
            }
        }
        precondition(face.contains("selectedFace: active"))
        precondition(face.contains("tint ?? Theme.Palette.accent") && face.contains("role: .chrome"))
        precondition(glass.contains("if tvArtwork") && glass.contains("if resolved == .solid"))
        precondition(glass.contains("role: role, cap: .tint") && glass.contains("selectedFace: selected, tvArtwork: !selected")
                     && glass.contains("focused: focused, role: .content"))
        precondition(face.components(separatedBy: ".strokeBorder(").count == 2)
        let chrome = try String(contentsOfFile: "app/SourcesShared/ChipButtonStyle.swift", encoding: .utf8)
        precondition(chrome.contains("Color.clear.vortxGlassChip(selected: selected, tint:"))
        precondition(!chrome.contains("Color.clear.vortxGlassControl("))
        precondition(source.components(separatedBy: "max(0, compactBottomInset - geo.safeAreaInsets.bottom)").count == 3)
        precondition(source.contains("episodeHeader(videos, count: visibleEpisodes.count)"))
        precondition(source.contains("FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) { actions }"))
        let tabs = source.components(separatedBy: "private var sourceAddonTabs: some View {")[1]
            .components(separatedBy: "private func selectSourceAddon(_ addon: String?) {")[0]
        precondition(tabs.contains(".foregroundStyle(selected ? Theme.Palette.onAccent : .white)"))
        precondition(tabs.contains(".accessibilityAddTraits(selected ? [.isSelected] : [])"))
        precondition(tabs.contains("selected: selectedSourceAddon == nil") && tabs.contains("selectSourceAddon(nil)"))
        precondition(tabs.contains("selected: selectedSourceAddon == group.id") && tabs.contains("selectSourceAddon(group.id)"))
        let selection = source.components(separatedBy: "private func selectSourceAddon(_ addon: String?) {")[1]
            .components(separatedBy: "// MARK: Sort control")[0]
        precondition(selection.contains("selectedSourceAddon = addon") && selection.contains("sourceFilter = addon"))
        // All must reveal the list too, before the optional per-addon expansion branch is evaluated.
        precondition(selection.components(separatedBy: "if let addon {")[0].contains("showAllSources = true"))
        precondition(selection.contains("collapsed.remove(addon)"))
        precondition(selection.contains("groups.first { $0.id == id }?.id"))
        precondition(selection.contains("?? \"cinema-source-list\""))
        precondition(selection.contains("DispatchQueue.main.async { jumpToSource?(anchor) }"))
        precondition(source.contains(".id(\"cinema-source-\\(wg.group.id)\")")
                     && source.contains(".id(\"cinema-source-list\")"))
        print("Source controls layout: wrapping selectors, retained actions and one-rim chip rendering passed")
    }
}
