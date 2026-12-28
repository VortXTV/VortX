import SwiftUI
import CoreMedia

extension SubtitleAppearanceTests {
    @MainActor
    static func checkLibrary(_ check: (Bool, String) -> Void) throws {
        let store = ProfileStore.shared
        let original = store.sourceBadgeViewer
        let owner = SourceBadgeViewer(profile: UUID().uuidString, prefix: "fixture.", epoch: 42)
        let other = SourceBadgeViewer(profile: owner.profile, prefix: "other.", epoch: 43)
        let defaults = UserDefaults.standard
        let key = SubtitleStyle.Local.prefix + owner.key
        let oldLook = SubtitleStyle.activeLook
        defer {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: SubtitleStyle.Local.prefix + other.key)
            oldLook.apply(to: defaults)
            store.sourceBadgeViewer = original
        }
        store.sourceBadgeViewer = owner
        let legacy = #"{"adjustments":{"position":"raised","bold":false,"edge":"automatic","opacity":100,"fill":0},"first":{"font":"modern","size":"m","scale":1,"color":"white","brightness":"100","background":"box","adjustments":{"position":"top","bold":true,"edge":"automatic","opacity":80,"fill":75}}}"#
        defaults.set(Data(legacy.utf8), forKey: key)
        let old = SubtitleStyle.Local.read(owner.key)
        check(CaptionLookStorage.prefix == SubtitleStyle.Local.prefix, "the deletion family matches the actual store")
        check(old.adjustments.position == .raised && old.first?.adjustments.position == .top,
              "a v1 profile and its quick slot remain readable")
        var payload = try JSONSerialization.jsonObject(with: Data(legacy.utf8)) as! [String: Any]
        var adjustments = payload["adjustments"] as! [String: Any]
        adjustments["portrait"] = "top"
        adjustments["backdrop"] = "navy"
        adjustments["shadow"] = "deep"
        payload["adjustments"] = adjustments
        payload["privateStamp"] = "adult"
        payload["named"] = [["id": "bad"]]
        defaults.set(try JSONSerialization.data(withJSONObject: payload), forKey: key)
        check(SubtitleStyle.Local.read(owner.key).first == old.first && SubtitleStyle.Local.read(owner.key).presets.isEmpty,
              "an unreadable new library cannot erase a legacy slot")
        var invalidLook = payload["first"] as! [String: Any]
        invalidLook["font"] = "unrecognized"
        payload["named"] = [["id": UUID().uuidString, "name": "Unsupported", "look": invalidLook]]
        defaults.set(try JSONSerialization.data(withJSONObject: payload), forKey: key)
        check(SubtitleStyle.Local.read(owner.key).presets.isEmpty,
              "unrecognized choices never become account preferences through a preset")
        payload["named"] = [["id": UUID().uuidString, "name": "Night", "look": payload["first"]!]]
        defaults.set(try JSONSerialization.data(withJSONObject: payload), forKey: key)
        SubtitleStyle.Look(background: "box").apply(to: defaults)
        let options = Dictionary(uniqueKeysWithValues: SubtitleStyle.mpvOptions(for: SubtitleStyle.activeLook))
        check(options["sub-back-color"] == "#FF10213D", "a selected box colour reaches playback")
        let menu = SubtitleAppearanceActions()!
        check(menu.saved.contains { $0.title.contains("Night") }, "named preset can be applied during playback")
        let top = SubtitleOverlayView(frame: NSRect(x: 0, y: 0, width: 280, height: 500))
        top.setVideoBottomInset(100)
        top.setText("Portrait")
        top.layoutSubtreeIfNeeded()
        let label = top.subviews.compactMap { $0 as? NSTextField }.first!
        let frame = label.alignmentRect(forFrame: label.frame)
        check(abs((top.isFlipped ? frame.minY : 500 - frame.maxY) - 144) <= 1,
              "portrait captions use their own edge inside the picture")
        check(menu.groups.contains { $0.title == "Portrait position" }, "portrait position is independently adjustable")
        SubtitleStyle.Look().apply(to: defaults)
        let outlined = Dictionary(uniqueKeysWithValues: SubtitleStyle.mpvOptions(for: SubtitleStyle.activeLook))
        check(outlined["sub-shadow-offset"] == "4", "a deep shadow changes playback independently of the edge")
        func current() -> SubtitleAppearanceActions { SubtitleAppearanceActions()! }
        let beforeSave = store.captures
        check(current().perform(.saveNamed("  Night sky  ")), "save with surrounding whitespace")
        let library = current().local.presets
        guard library.count == 2 else { check(false, "both presets reloaded"); return }
        let first = library[0], second = library[1]
        check(second.name == "Night sky" && second.look == SubtitleStyle.activeLook,
              "snapshot captures the six base preferences plus all local adjustments")
        check(!menu.perform(.delete(first.id)), "old menu cannot delete after save")
        for invalid in ["", "  ", "NiGhT", "A\nB", "A\u{202e}B", String(repeating: "a", count: 41)] {
            check(!current().perform(.saveNamed(invalid)), "invalid or duplicate name refused")
        }
        check(!current().perform(.rename(second.id, "night")), "rename rejects another preset’s name")
        check(current().perform(.rename(second.id, "Cinema")), "rename")
        check(!current().perform(.move(first.id, -1)) && !current().perform(.move(first.id, Int.max)),
              "invalid ordering cannot overflow or wrap")
        check(current().perform(.move(second.id, -1)) && current().local.presets.map(\.name) == ["Cinema", "Night"],
              "reorder and names survive reload")
        check(current().local.presets.first?.id == second.id && store.captures == beforeSave,
              "editing the device library never captures profile playback")
        check(current().perform(.apply(first.id)) && SubtitleStyle.activeLook == first.look,
              "apply by stable ID after ordering")
        check(current().perform(.apply(second.id)) && SubtitleStyle.activeLook == second.look,
              "restore all settings including portrait position")
        check(current().perform(.delete(second.id)) && current().local.presets == [first]
              && SubtitleStyle.activeLook == second.look, "deleting a preset leaves active styling intact")
        check(!current().perform(.apply(second.id)) && !current().perform(.delete(second.id)), "stale IDs fail")
        for i in 2...12 { check(current().perform(.saveNamed("Look \(i)")), "library slot \(i)") }
        check(!current().perform(.saveNamed("Overflow")) && current().local.presets.count == 12,
              "library stays bounded")
        let held = current()
        let access = RecommendationFeedback.shared
        access.viewer = nil
        check(current().local.presets.isEmpty && !held.perform(.delete(first.id)) && current().local.first == old.first,
              "PIN, child and pending-account transitions hide private labels while keeping legacy styles")
        access.viewer = .init(stamp: "adult")
        check(!held.perform(.apply(first.id)) && current().local.presets.count == 12,
              "an old editor cannot revive after authority returns")
        access.viewer = .init(stamp: "replacement")
        check(current().local.presets.isEmpty && current().local.first == old.first,
              "the same account and UUID with a replacement binding cannot see the library")
        access.viewer = .init(stamp: "adult")
        PlayerActionSettings.canEdit = false
        check(!held.perform(.apply(first.id)) && !held.perform(.delete(first.id)) &&
              !held.saved.contains(where: { $0.title.contains(first.name) }), "restricted profiles cannot access private labels")
        PlayerActionSettings.canEdit = true
        store.sourceBadgeViewer = other
        check(current().local.presets.isEmpty && !held.perform(.apply(first.id)), "account switch hides the named library")
        store.sourceBadgeViewer = owner
        check(current().local.first == old.first, "library edits keep the old quick slot")
        let tall = CGSize(width: 310, height: 550), wide = CGSize(width: 550, height: 310)
        check(old.adjustments.position(in: tall) == .raised, "legacy placement follows both orientations")
        var edit = old.adjustments.placing(.bottom, portrait: false)
        check(edit.position(in: tall) == .raised && edit.position(in: wide) == .bottom,
              "first landscape edit preserves legacy portrait")
        edit = edit.placing(.top, portrait: true)
        let positioned = SubtitleStyle.Look(adjustments: edit)
        let horizontal = SubtitleStyle.Look(adjustments: edit.placing(.bottom, portrait: true))
        func pixels(_ sample: SubtitleStyle.Look, portrait: Bool) -> Data? {
            let renderer = ImageRenderer(content: SubtitleAppearanceSample(look: sample, portrait: portrait))
            renderer.proposedSize = ProposedViewSize(width: 320, height: nil)
            return renderer.cgImage?.dataProvider?.data as Data?
        }
        let tallImage = pixels(positioned, portrait: true)
        check(tallImage != nil && tallImage != pixels(horizontal, portrait: true),
              "portrait preview follows its own edge")
        let portrait = Dictionary(uniqueKeysWithValues: SubtitleStyle.mpvOptions(for: positioned, viewport: tall))
        check(portrait["sub-pos"] == "0" && portrait["secondary-sub-pos"] == "100", "portrait dual tracks stay apart")
        check(edit.position(in: wide) == .bottom && edit.position(in: .zero) == .bottom, "landscape unchanged")
        check(current().perform(.change(edit)), "choose portrait top")
        let native = CaptionAVFixture()
        let player = CaptionPositionFixture()
        player.updateSubtitlePlacement(tall)
        check(player.writes == ["sub-pos": "0", "secondary-sub-pos": "100"], "rotation moves both tracks")
        player.writes.removeAll()
        player.updateSubtitlePlacement(tall)
        check(player.writes.isEmpty, "same-orientation layouts never rewrite options")
        player.updateSubtitlePlacement(wide)
        check(player.writes == ["sub-pos": "100", "secondary-sub-pos": "0"], "landscape restores both tracks")
        native.updateSubtitleViewport(tall)
        let keyPosition = kCMTextMarkupAttribute_OrthogonalLinePositionPercentageRelativeToWritingDirection as String
        check(native.attributes()[keyPosition] as? Double == 12, "native text uses portrait placement")
        native.updateSubtitleViewport(wide)
        check(native.attributes()[keyPosition] == nil, "native default placement is restored in landscape")
        top.applyStyle()
        top.setSceneFilter { _ in NSAttributedString(string: "•••") }
        top.setFrameSize(wide)
        top.setVideoBottomInset(35)
        top.layoutSubtreeIfNeeded()
        let bottom = label.alignmentRect(forFrame: label.frame)
        check(abs((top.isFlipped ? wide.height - bottom.maxY : bottom.minY) - 78.2) < 1.1 &&
              label.stringValue == "•••", "rotation keeps the mask and uses landscape letterbox margins")
        check(current().perform(.lockPosition(true)) && current().perform(.lockSize(false)), "independent gesture locks")
        let sizeOnly = current().preview(portrait: true, position: .raised, magnification: 4)
        check(sizeOnly.adjustments == edit && sizeOnly.scale == 1.8, "locked drag permits a bounded pinch")
        check(current().perform(.lockSize(true)) && current().perform(.lockPosition(false)), "reverse locks")
        let dragOnly = current().preview(portrait: true, position: .raised, magnification: 2)
        check(dragOnly.adjustments.position(in: tall) == .raised && dragOnly.adjustments.position(in: wide) == .bottom
              && dragOnly.scale == current().look.scale, "locked pinch permits portrait drag")
        check(current().perform(.gesture(portrait: true, position: .raised, magnification: 2)) &&
              SubtitleStyle.activeLook == dragOnly, "preview and committed gesture use the same policy")
        check(!current().perform(.gesture(portrait: true, position: nil, magnification: .infinity)), "invalid pinch refused")
        for colour in SubtitleStyle.Backdrop.allCases {
            var adjusted = edit
            adjusted.backdrop = colour
            adjusted.fill = .half
            let look = SubtitleStyle.Look(background: "box", adjustments: adjusted)
            look.apply(to: defaults)
            check(current().perform(.change(adjusted)), "change box colour")
            let options = Dictionary(uniqueKeysWithValues: SubtitleStyle.mpvOptions(for: look))
            check(options["sub-back-color"] == "#80" + colour.hex.dropFirst() && options["sub-shadow-offset"] == "2",
                  "box colour, opacity and padding agree")
            let background = kCMTextMarkupAttribute_CharacterBackgroundColorARGB as String
            let argb = native.attributes()[background] as? [Double]
            check(argb?.first == 0.5 && argb?.last == Double(Int(colour.hex.suffix(2), radix: 16)!) / 255,
                  "system player applies the selected backing colour")
        }
        try checkFonts(check, other: other)
    }

    @MainActor
    private static func checkFonts(_ check: (Bool, String) -> Void, other: SourceBadgeViewer) throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("local.ttf")
        let source = URL(fileURLWithPath: "android/app/src/main/res/font/lora_regular.ttf")
        try FileManager.default.copyItem(at: source, to: input)
        let link = directory.appendingPathComponent("alias.ttf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: input)
        let bad = directory.appendingPathComponent("invalid.otf")
        try Data("OTTOinvalid".utf8).write(to: bad)
        check(SubtitleLocalFont.read(link) == nil && SubtitleLocalFont.read(bad) == nil,
              "symlinks and invalid font data are refused")
        check(SubtitleLocalFont.read(URL(string: "https://example.invalid/drop.ttf")!) == nil &&
              SubtitleLocalFont.read(URL(string: "file://remote.invalid/drop.ttf")!) == nil,
              "non-local URLs fail before access")
        try Data(repeating: 0, count: SubtitleLocalFont.byteLimit + 1).write(to: bad)
        check(SubtitleLocalFont.read(bad) == nil, "oversized font refused")
        guard let font = SubtitleLocalFont.read(input) else { check(false, "real local font validates"); return }
        let menu = SubtitleAppearanceActions()!
        let root = directory.appendingPathComponent("fonts", isDirectory: true)
        PlayerActionSettings.canEdit = false
        check(!menu.install(font, root: root), "a restricted profile cannot import a font")
        PlayerActionSettings.canEdit = true
        check(menu.install(font, root: root), "import valid local font")
        let selected = SubtitleAppearanceActions()!
        let face = selected.localFont(root: root)
        check(face != nil && selected.look.adjustments.fontID != nil, "local face resolves for this profile")
        if let face {
            let sized = CTFontCreateCopyWithAttributes(face, 18, nil, nil)
            check((CTFontCopyPostScriptName(sized) as String).lowercased().contains("lora"),
                  "the selected font survives native resizing without installation")
        }
        let rights = RecommendationFeedback.shared
        rights.viewer = .init(stamp: "replacement")
        check(SubtitleAppearanceActions()!.localFont(root: root) == nil && selected.localFont(root: root) == nil,
              "same-UUID replacement hides the prior font and invalidates an old picker")
        rights.viewer = .init(stamp: "adult")
        let profileDir = root.appendingPathComponent(menu.viewer.profile, isDirectory: true)
        let flags = try profileDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        check(flags.isExcludedFromBackup == true, "protected font folder is excluded from device backup")
        check(!selected.install(font, root: root), "one local font at a time")
        check(SubtitleStyle.mpvFontName(for: selected.look.font).hasPrefix("Noto"),
              "renderer without local-face support keeps bundled fallback")
        let snapshot = try JSONEncoder().encode(selected.local)
        check(snapshot.count < 24_000 && !String(decoding: snapshot, as: UTF8.self).contains("local.ttf"),
              "stored presets contain neither font bytes nor paths")
        ProfileStore.shared.sourceBadgeViewer = other
        check(selected.localFont(root: root) == nil && !selected.install(font, root: root),
              "stale profile cannot read or replace the active font")
        ProfileStore.shared.sourceBadgeViewer = menu.viewer
        check(SubtitleAppearanceActions()!.perform(.save(0)), "capture the local selection")
        check(SubtitleAppearanceActions()!.removeFont(root: root) &&
              SubtitleAppearanceActions()!.localFont(root: root) == nil, "remove font and clear active selection")
        check(SubtitleAppearanceActions()!.local.first?.adjustments.fontID == nil,
              "removing a font also clears saved references")
        check(SubtitleAppearanceActions()!.install(font, root: root), "re-import")
        let profileID = UUID(uuidString: menu.viewer.profile)!
        let previous = SubtitleAppearanceActions()!.local
        CaptionLookStorage.reconcile(binding: (profileID, "adult"), root: root)
        check(SubtitleAppearanceActions()!.local == previous && FileManager.default.fileExists(atPath: profileDir.path),
              "same durable binding preserves the library and local font")
        CaptionLookStorage.reconcile(binding: (profileID, "new-account"), root: root)
        let purged = SubtitleStyle.Local.read(menu.viewer.key)
        check(purged.first == previous.first && purged.presets.isEmpty && purged.importedFont == nil &&
              !FileManager.default.fileExists(atPath: profileDir.path),
              "replacement retires labels and font bytes without deleting pre-existing slots")
        check(SubtitleAppearanceActions()!.localFont(root: root) == nil, "a prior viewer cannot revive a retired face")
        check(SubtitleAppearanceActions()!.perform(.saveNamed("New")) && SubtitleAppearanceActions()!.install(font, root: root),
              "recreate a test library before remote removal")
        CaptionLookStorage.reconcile(retaining: [UUID()], root: root)
        check(SubtitleAppearanceActions()!.local.presets.isEmpty && !FileManager.default.fileExists(atPath: profileDir.path),
              "an acknowledged roster omission removes the inactive library and fonts")
    }
}
