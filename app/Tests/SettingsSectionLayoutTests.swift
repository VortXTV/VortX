// Compile with SourcesShared/SettingsSectionLayout.swift and SourcesTV/TVSettingsCategoryPolicy.swift.
// Uses only synthetic settings, a disposable defaults suite and read-only source checks.
import Foundation
import SwiftUI

private enum Item: String, SettingsSectionItem {
    case profile, account, playback, language, downloads, restore, newSection
    var title: String { "Translated \(rawValue)" }
    var mayHide: Bool { ![.profile, .account, .restore].contains(self) }
}

@main
private enum SettingsSectionLayoutTests {
    @MainActor static func main() throws {
        typealias Layout = SettingsSectionLayout<Item>
        let stock = Layout()
        precondition(stock.sections() == Item.allCases && stock.rawValue.isEmpty)
        for malformed in ["", "v1", "v1;playback;language", "v0;playback;language;account",
                          "v1;profile;;;", "{}", "v1;\(String(repeating: "a", count: 4096));;language"] {
            precondition(Layout(rawValue: malformed) == stock)
        }
        let repaired = Layout(rawValue: "v1;retired,account,account,downloads;playback,playback,retired;profile,account,restore,language,language,playback")
        precondition(repaired.pinned == [.playback])
        precondition(repaired.hidden == [.language])
        precondition(repaired.sections() == [.playback, .account, .downloads, .profile, .restore, .newSection])
        precondition(Layout(rawValue: repaired.rawValue) == repaired)
        print("PASS malformed, oversized, stale, duplicated and newly introduced sections")

        var layout = stock
        for item in Item.allCases where !item.mayHide {
            precondition(!layout.canEdit(item, .visibility))
            layout.edit(item, .visibility)
        }
        precondition(layout == stock)
        layout.edit(.playback, .pin)
        layout.edit(.downloads, .pin)
        layout.edit(.downloads, .up)
        layout.edit(.downloads, .up)
        precondition(layout.pinned == [.downloads, .playback])
        precondition(!layout.canEdit(.profile, .up) && !layout.canEdit(.playback, .down))
        layout.edit(.downloads, .down)
        layout.edit(.language, .up)
        precondition(layout.sections() == [.playback, .downloads, .profile, .language, .account, .restore, .newSection])
        layout.edit(.downloads, .visibility)
        precondition(!layout.canEdit(.downloads, .up) && layout.hidden == [.downloads] && layout.pinned == [.playback])
        let visible = layout.sections()
        precondition(!visible.contains(.downloads) && layout.sections(showingAll: true) == visible + [.downloads])
        precondition(layout.sections(showingAll: true, available: [.account, .language]) == [.language, .account])
        precondition(layout.sections(available: [.downloads, .playback]) == [.playback])
        precondition(layout.sections(available: []) == [] && layout.sections() == visible)
        precondition(layout.selection(.downloads) == .playback && layout.selection(.language) == .language)
        precondition(layout.selection(.downloads, showingAll: true) == .downloads)
        print("PASS partitioned moves, protected controls, Show all, availability and desktop selection")

        let suite = "SettingsLayoutTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = AppStorage(wrappedValue: stock, Layout.key, store: defaults)
        preference.wrappedValue = layout
        let saved = defaults.string(forKey: Layout.key)!
        precondition(!saved.contains("Translated") && Layout(rawValue: saved) == layout)
        layout.edit(.downloads, .visibility)
        layout.edit(.playback, .pin)
        precondition(layout.sections() == [.profile, .language, .playback, .account, .downloads, .restore, .newSection])
        layout.reset()
        preference.wrappedValue = layout
        precondition(layout == stock && defaults.string(forKey: Layout.key) == "")
        print("PASS stable AppStorage round-trip, unhide, unpin and reset")

        let profile = UUID()
        let owner = SettingsLayoutViewer(profileID: profile, unlocked: true, kids: false, account: 3, sync: 4)
        precondition(owner != nil)
        precondition(SettingsLayoutViewer(profileID: nil, unlocked: true, kids: false, account: 3, sync: 4) == nil)
        precondition(SettingsLayoutViewer(profileID: profile, unlocked: false, kids: false, account: 3, sync: 4) == nil)
        precondition(SettingsLayoutViewer(profileID: profile, unlocked: true, kids: true, account: 3, sync: 4) == nil)
        precondition(SettingsLayoutViewer(profileID: UUID(), unlocked: true, kids: false, account: 3, sync: 4) != owner)
        precondition(SettingsLayoutViewer(profileID: profile, unlocked: true, kids: false, account: 5, sync: 4) != owner)
        precondition(SettingsLayoutViewer(profileID: profile, unlocked: true, kids: false, account: 3, sync: 6) != owner)
        print("PASS child, picker, missing profile and stale viewer guards")

        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? FileManager.default.currentDirectoryPath)
        func read(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("app/" + path), encoding: .utf8)
        }
        let touch = try read("SourcesiOS/iOSSettingsView.swift")
        let tv = try read("SourcesTV/SettingsView.swift")
        let editor = try read("SourcesShared/SettingsSectionEditor.swift")
        let backup = try read("SourcesShared/SettingsBackup.swift")
        let localKeys = backup.components(separatedBy: "static let deviceLocalKeys: Set<String> = [").last?
            .components(separatedBy: "\n    ]").first ?? ""
        precondition(localKeys.contains("\"\(Layout.key)\""))
        precondition(touch.contains("SettingsSectionLayout<SettingsSearchSection>") &&
                     touch.contains("SettingsSectionLayout<MacSettingsCategory>") &&
                     touch.contains("ForEach(touchVisibleSettingsSections, id: \\.self)") &&
                     touch.contains("ForEach(macVisibleCategories)") &&
                     touch.contains("sectionLayout.selection(macSettingsCategory") &&
                     touch.contains("return SettingsSearchSection.allCases.filter(sectionMatches)") &&
                     touch.contains("case .profiles, .account, .backup: return false") &&
                     touch.contains("case .profile, .account, .maintenance: return false"))
        precondition(tv.contains("SettingsSectionLayout<TVSettingsCategory>") &&
                     tv.contains("ForEach(sectionLayout.sections(showingAll: showAllSettings))") &&
                     tv.contains("case .account, .backupAbout: return false") &&
                     tv.contains("SettingsSearchSection.matchingSections(for: settingsQuery)") &&
                     tv.contains("settingsSearch?.admits(destination) == true"))
        for source in [touch, tv] {
            precondition(source.contains("SettingsSectionControls(layout: $sectionLayout, showAll: $showAllSettings, searching: isSearching)") &&
                         source.contains("@AppStorage(") && source.contains("NavigationStack {"))
        }
        precondition(editor.contains("profiles.pickerPresentation().pinChallenge == nil") &&
                     editor.contains("ProfileStore.activeIsKids()") &&
                     editor.contains("CredentialScopeRegistry.shared.capture().generation") &&
                     editor.contains("guard currentViewer == owner") &&
                     editor.contains(".macBackAffordance(reservingSpace: true)") &&
                     editor.contains("if !searching, !layout.hidden.isEmpty") &&
                     editor.contains(".onValueChange(of: layout)") &&
                     editor.contains(".focused(") && editor.contains(".accessibilityLabel("))
        precondition(SettingsSearchSection.matchingSections(for: "subtitle") == [.audioSubtitle, .subtitle])
        precondition(SettingsSearchSection.matchingSections(for: "restore") == [.backup])
        print("PASS phone, tablet, desktop and TV routes, full search and backup exclusion")
    }
}
