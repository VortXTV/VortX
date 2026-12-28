import Foundation
import CoreMedia
import SwiftUI

@main
enum SubtitleAppearanceTests {
    @MainActor static func main() throws {
        if try run() > 0 { exit(1) }
    }

    @MainActor static func run() throws -> Int {
        var total = 0
        var failures = 0
        func check(_ pass: Bool, _ message: String) {
            total += 1
            if !pass {
                failures += 1
                print("FAIL \(message)")
            }
        }
        let base = URL(fileURLWithPath: "app")
        func source(_ name: String) throws -> String {
            try String(contentsOf: base.appendingPathComponent(name + ".swift"), encoding: .utf8)
        }
        for file in ["SourcesiOS/iOSSettingsView", "SourcesTV/SettingsView"] {
            let settings = try source(file)
            check(settings.contains("SubtitleAppearanceSettings("), "\(file) live preview")
        }
        for file in ["Sources/PlayerScreen", "SourcesTV/TVPlayerView"] {
            let player = try source(file)
            check(player.contains("SubtitleAppearanceActions") && player.contains("applySubtitleStyle()"),
                  "\(file) current player applies a change")
            check(player.contains("privatePlayback == nil, let menu = SubtitleAppearanceActions()") &&
                  player.contains("item.appearanceID"), "\(file) private playback hides the named list and focus IDs omit names")
        }
        let profile = SourceBadgeViewer(profile: UUID().uuidString, prefix: "accountA.", epoch: 1)
        let other = SourceBadgeViewer(profile: UUID().uuidString, prefix: profile.prefix, epoch: 1)
        let switched = SourceBadgeViewer(profile: profile.profile, prefix: "accountB.", epoch: 2)
        let store = ProfileStore.shared
        let preferences = UserDefaults.standard
        let keys = [SubtitleStyle.Key.font, SubtitleStyle.Key.size, SubtitleStyle.Key.sizeScale, SubtitleStyle.Key.color,
                    SubtitleStyle.Key.brightness, SubtitleStyle.Key.background]
            + [profile, other, switched].map { SubtitleStyle.Local.prefix + $0.key }
        let original = keys.map { ($0, preferences.object(forKey: $0)) }
        defer {
            for (key, value) in original { preferences.set(value, forKey: key) }
        }
        SubtitleStyle.Look().apply(to: preferences)
        let defaults = Dictionary(uniqueKeysWithValues: SubtitleStyle.mpvOptions)
        check(defaults["sub-pos"] == "100", "reset returns primary to bottom")
        check(defaults["secondary-sub-pos"] == "0", "reset returns secondary to top")
        check(defaults["sub-bold"] == "no", "reset clears bold")
        check(defaults["sub-color"] == "#FFFFFF" && defaults["sub-scale"] == "1.000", "legacy default")
        check(defaults["secondary-sub-scale"] == "1.000", "reset restores both subtitle sizes")
        check(defaults["sub-ass-override"] == "scale" && defaults["sub-scale-signs"] == "no",
              "selective dialogue scaling leaves authored signs at their script size")
        let native = CaptionAVFixture()
        let placement = kCMTextMarkupAttribute_OrthogonalLinePositionPercentageRelativeToWritingDirection as String
        let edgeKey = kCMTextMarkupAttribute_CharacterEdgeStyle as String
        let defaultRule = native.attributes()
        check(!defaultRule.isEmpty && defaultRule[placement] == nil && defaultRule[edgeKey] == nil,
              "native default leaves authored position and edge alone")
        let originalLook = SubtitleStyle.Look(font: "classic", size: "xl", scale: 1.8, color: "yellow",
                                               brightness: "80", background: "outline")
        originalLook.apply(to: preferences)
        store.sourceBadgeViewer = profile
        check(SubtitleStyle.activeLook == originalLook, "older profile inherits original six controls")
        let start = SubtitleAppearanceActions()!
        let extras = SubtitleStyle.Adjustments(position: .top, bold: true, edge: .strong, opacity: .medium, fill: .dark)
        check(start.perform(.change(extras)), "change controls")
        let topLook = SubtitleStyle.activeLook
        let topOptions = Dictionary(uniqueKeysWithValues: SubtitleStyle.mpvOptions(for: topLook))
        check(topOptions["sub-pos"] == "0" && topOptions["secondary-sub-pos"] == "100", "dual captions stay opposite")
        check(topOptions["sub-bold"] == "yes" && topOptions["sub-border-size"] == "5", "bold and strong outline")
        check(topOptions["sub-color"] == "#CCCCCC00" && topLook.rgb == "#CCCC00", "opacity independent of brightness")
        check(topLook.points == 166 && topOptions["sub-scale"] == "3.011", "named size and fine multiplier")
        check(topOptions["secondary-sub-scale"] == topOptions["sub-scale"] &&
              topOptions["sub-ass-override"] == "scale" && topOptions["sub-scale-signs"] == "no",
              "both dialogue tracks follow the chosen size with selective primary scaling")
        check(topOptions["secondary-sub-ass-override"] == nil,
              "the secondary track keeps the player's separate opposite-edge placement")
        let topRule = native.attributes()
        check(topRule[placement] as? Double == 12 && topRule[edgeKey] as? String == kCMTextMarkupCharacterEdgeStyle_Uniform as String,
              "native top placement and strong outline")
        check(topRule[kCMTextMarkupAttribute_BoldStyle as String] as? Bool == true &&
              topRule[kCMTextMarkupAttribute_ForegroundColorARGB as String] as? [Double] == [0.8, 0.8, 0.8, 0],
              "native foreground opacity, colour and bold")
        let outlineMenu = SubtitleAppearanceActions()!
        check(outlineMenu.groups.allSatisfy { $0.choices.filter(\.selected).count == 1 }, "one active choice in each group")
        check(outlineMenu.groups.last?.choices.count == 3, "outline choices available without a box")
        let noEdge = outlineMenu.groups.last!.choices.last!
        check(outlineMenu.perform(noEdge.action), "outline off through actual picker")
        let noEdgeOptions = Dictionary(uniqueKeysWithValues: SubtitleStyle.mpvOptions(for: SubtitleStyle.activeLook))
        check(noEdgeOptions["sub-border-size"] == "0" && noEdgeOptions["sub-shadow-offset"] == "0" &&
              native.attributes()[edgeKey] as? String == kCMTextMarkupCharacterEdgeStyle_None as String,
              "outline off removes stroke and shadow")
        check(!outlineMenu.perform(.save(0)), "a stale appearance menu cannot overwrite a newer change")
        check(SubtitleAppearanceActions()!.perform(.change(extras)), "restore original outline")
        let savedMenu = SubtitleAppearanceActions()!
        check(savedMenu.perform(savedMenu.saved.first!.action), "save first through displayed action")
        var changed = topLook
        changed.background = "shaded"
        changed.adjustments.position = .raised
        changed.adjustments.opacity = .full
        changed.apply(to: preferences)
        check(SubtitleAppearanceActions()!.perform(.change(changed.adjustments)), "switch background and position")
        let raisedOptions = Dictionary(uniqueKeysWithValues: SubtitleStyle.mpvOptions(for: SubtitleStyle.activeLook))
        check(raisedOptions["sub-pos"] == "65" && raisedOptions["secondary-sub-pos"] == "0", "raised leaves lower third clear")
        check(raisedOptions["sub-back-color"] == "#BF000000" && raisedOptions["sub-color"] == "#CCCC00", "independent box opacity")
        check(SubtitleAppearanceActions()!.groups.last?.choices.count == 5 && raisedOptions["sub-border-size"] == "3",
              "box offers fill levels and ignores saved outline thickness")
        let raisedRule = native.attributes()
        check(raisedRule[placement] as? Double == 62 && raisedRule[edgeKey] == nil,
              "native raised text leaves lower third clear and skips the outline for a box")
        check(raisedRule[kCMTextMarkupAttribute_CharacterBackgroundColorARGB as String] as? [Double] == [0.75, 0, 0, 0],
              "native background uses selected opacity")
        check(SubtitleAppearanceActions()!.perform(.save(1)), "save second")
        check(SubtitleAppearanceActions()!.perform(.reset), "reset")
        check(SubtitleStyle.activeLook == SubtitleStyle.Look(), "complete reset")
        check(native.attributes()[placement] == nil && native.attributes()[kCMTextMarkupAttribute_BoldStyle as String] == nil,
              "native reset clears overrides")
        check(SubtitleAppearanceActions()!.perform(.recall(1)) && SubtitleStyle.activeLook == changed, "restore second")
        check(SubtitleAppearanceActions()!.perform(.recall(0)) && SubtitleStyle.activeLook == topLook, "restore first")
        check(store.captures == 3, "only reset and restore write existing profile preferences")
        let priorVisit = SubtitleAppearanceActions()!
        LegacyWatchOwnership.beginProfileMutation(retire: false)
        check(SubtitleAppearanceActions() == nil, "cannot capture an unsettled profile")
        check(!priorVisit.perform(.change(extras)), "an in-flight profile change blocks a tap")
        LegacyWatchOwnership.endProfileMutation()
        check(priorVisit.perform(.change(extras)), "same settled profile can still edit")
        for next in [other, profile] {
            LegacyWatchOwnership.beginProfileMutation(retire: true)
            store.sourceBadgeViewer = next
            LegacyWatchOwnership.endProfileMutation()
        }
        check(!priorVisit.perform(.recall(0)), "returning to the same account and profile retires the old action")
        check(store.captures == 3 && SubtitleStyle.activeLook == topLook, "stale recall writes no playback preferences")
        let beforeSwitch = SubtitleAppearanceActions()!
        store.sourceBadgeViewer = other
        check(SubtitleStyle.activeLook.adjustments == .init() && SubtitleAppearanceActions()!.local.first == nil,
              "profile without a local record gets no custom settings")
        check(!beforeSwitch.perform(.reset), "old callback blocked after profile switch")
        store.sourceBadgeViewer = switched
        check(SubtitleAppearanceActions()!.local == .init(), "fixed owner ID separated by account")
        store.sourceBadgeViewer = SourceBadgeViewer(profile: profile.profile, prefix: profile.prefix, epoch: 3)
        check(!beforeSwitch.perform(.clear(0)), "old callback blocked on return")
        check(SubtitleAppearanceActions()!.local.first == topLook, "return restores own saved style")
        check(SubtitleAppearanceActions()!.perform(.clear(1)) && SubtitleAppearanceActions()!.local.second == nil, "clear one slot")
        store.sourceBadgeViewer = nil
        check(SubtitleAppearanceActions() == nil && SubtitleStyle.activeLook.adjustments == .init(), "no owner cannot mutate")
        store.sourceBadgeViewer = profile
        check(SubtitleStyle.safeScale(.nan) == 1 && SubtitleStyle.safeScale(.infinity) == 1,
              "malformed scale falls back safely")
        let backup = try source("SourcesShared/SettingsBackup")
        check(backup.contains(#""stremiox.profile.""#) && SubtitleStyle.Local.prefix.hasPrefix("stremiox.profile."),
              "local profile data excluded from transfer")
        let controller = try source("Sources/Player/MPVMetalViewController")
        check(controller.components(separatedBy: "SubtitleStyle.mpvOptions(for: SubtitleStyle.activeLook, viewport: view.bounds.size)").count == 3,
              "mount and live renderer use viewer choices")
        for (width, height, bar) in [(1280.0, 720.0, 0.0), (1280.0, 720.0, 92.0), (320.0, 180.0, 23.0)] {
            let overlay = SubtitleOverlayView(frame: CGRect(x: 0, y: 0, width: width, height: height))
            overlay.setVideoBottomInset(bar)
            overlay.setText("Almost there.\nLook up!")
            let label = overlay.subviews.compactMap { $0 as? NSTextField }.first!
            overlay.setSceneFilter { _ in NSAttributedString(string: "•••") }
            check(label.stringValue == "•••", "caption mask updates current text without a tick")
            overlay.applyStyle()
            check(label.stringValue == "•••", "restyling retains the caption mask")
            overlay.setSceneFilter(nil)
            check(label.stringValue == "Almost there.\nLook up!", "removing a filter restores the original cue")
            for position in [SubtitleStyle.Position.top, .raised, .bottom, .top] {
                var active = extras
                active.position = position
                _ = SubtitleAppearanceActions()!.perform(.change(active))
                overlay.applyStyle()
                overlay.layoutSubtreeIfNeeded()
                let frame = label.alignmentRect(forFrame: label.frame)
                let measured = label.attributedStringValue.boundingRect(
                    with: NSSize(width: frame.width - 6, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading])
                check(measured.height <= frame.height + 2 && measured.width <= frame.width,
                      "two lines fit \(measured.size) in \(frame.size)")
                let top = overlay.isFlipped ? frame.minY : height - frame.maxY
                let bottom = overlay.isFlipped ? height - frame.maxY : frame.minY
                let gap = position.inset(height: height, letterbox: bar, normal: 44)
                check(abs((position == .top ? top : bottom) - gap) < 1.1,
                      "\(width) \(position) correct gap \(gap), actual \(top) / \(bottom)")
                check(top + 1 >= bar && bottom + 1 >= bar && frame.width <= width - 47 && frame.height > 0,
                      "\(width) \(position) inside picture \(frame)")
                if position != .bottom {
                    check(bottom + 1 >= height * 0.3, "\(width) \(position) clears visible lower controls")
                }
                let transport = height * 0.27
                overlay.setControlsHeight(transport)
                overlay.layoutSubtreeIfNeeded()
                let visible = label.alignmentRect(forFrame: label.frame)
                let clear = overlay.isFlipped ? height - visible.maxY : visible.minY
                if position == .top {
                    check(abs(clear - bottom) < 1, "the transport leaves an explicit top choice alone")
                } else {
                    check(clear >= transport, "the measured transport clears \(position) text on \(width)")
                }
                overlay.setControlsHeight(0)
                overlay.layoutSubtreeIfNeeded()
                let hidden = label.alignmentRect(forFrame: label.frame)
                let restored = overlay.isFlipped ? height - hidden.maxY : hidden.minY
                check(abs(restored - bottom) < 1.1, "hiding the transport restores original layout")
                check(label.attributedStringValue.attribute(.strokeWidth, at: 0, effectiveRange: nil) != nil,
                      "\(width) \(position) strong edge drawn on live text")
            }
            if width == 1280 && bar == 0 {
                var active = extras
                active.position = .bottom
                _ = SubtitleAppearanceActions()!.perform(.change(active))
                overlay.applyStyle()
                func baseline() -> CGFloat {
                    overlay.layoutSubtreeIfNeeded()
                    let frame = label.alignmentRect(forFrame: label.frame)
                    return overlay.isFlipped ? height - frame.maxY : frame.minY
                }
                let file = SubtitleReferenceNativeQuery.RetimedFile(
                    originalJob: UUID(), srt: Data("1\n00:00:00,000 --> 00:00:03,000\nOne\n\n2\n00:00:01,000 --> 00:00:02,000\nTwo\n\n".utf8),
                    cues: [.init(startMs: 0, endMs: 3000, text: "One"), .init(startMs: 1000, endMs: 2000, text: "Two")],
                    offsetMs: 0, driftPpm: 0, confidence: 1000)
                let prepared = try SubtitleReferencePresentation.prepare(file)
                var clock = SubtitleReferencePresentation.Clock()
                let pair = clock.sample(prepared, mediaSeconds: 1.5, manualDelaySeconds: 0).presentation
                overlay.setPreparedPresentation(pair)
                let saved = baseline()
                overlay.setControlsHeight(180)
                check(pair?.activeCueCount == 2 && abs(baseline() - saved) < 1.1, "overlapping captions retain their placement")
                overlay.setPreparedPresentation(clock.sample(prepared, mediaSeconds: 2.5, manualDelaySeconds: 0).presentation)
                check(baseline() >= 180, "a single remaining cue clears visible controls")
                let renderer = SubtitleCueRenderer()
                renderer.load(cues: SubtitleCueRenderer.parse(text: """
                WEBVTT

                00:00.000 --> 00:01.000 line:75% position:60%
                Again

                00:01.000 --> 00:02.000
                Again

                00:02.000 --> 00:03.000
                {\\an8}Again
                """))
                overlay.setCue(renderer.activeCue(atClock: 0.5))
                check(label.stringValue == "Again" && abs(baseline() - saved) < 1.1, "WebVTT placement opts out of the lift")
                overlay.setCue(renderer.activeCue(atClock: 1.5))
                check(label.stringValue == "Again" && baseline() >= 180, "same text can regain automatic clearance")
                overlay.setCue(renderer.activeCue(atClock: 2))
                check(baseline() >= 180, "adjacent timestamps do not make a caption jump for one tick")
                overlay.setCue(renderer.activeCue(atClock: 2.5))
                check(abs(baseline() - saved) < 1.1, "inline positioning survives text cleanup")
                overlay.setCue(renderer.activeCue(atClock: 0.25))
                overlay.applyStyle()
                check(abs(baseline() - saved) < 1.1, "seek and style changes preserve cue eligibility")
                let mixed = SubtitleCueRenderer.parse(text: """
                WEBVTT

                00:00.000 --> 00:01.000 line:75%
                Sign

                00:01.000 --> 00:02.000
                5,Default,Hello

                00:02.000 --> 00:03.000
                6,Default,Hello

                00:03.000 --> 00:04.000
                7,Default,Hello
                """)
                check(mixed.map(\.text) == ["Sign", "Hello", "Hello", "Hello"] &&
                      mixed.map(\.followsControls) == [false, true, true, true],
                      "cleaning leaked style fields keeps the opt-out on positioned cues")
                renderer.load(cues: [.init(start: 0, end: 3, text: "One"),
                                     .init(start: 1, end: 2, text: "Two"),
                                     .init(start: 2.6, end: 2.8, text: "Three")])
                for time in [2.5, 1.5, 2.5, 2.7, 2.9] {
                    overlay.setCue(renderer.activeCue(atClock: time))
                    let overlapping = time == 1.5 || time == 2.7
                    check(label.stringValue == "One" && (overlapping ? abs(baseline() - saved) < 1.1 : baseline() >= 180),
                          "ordinary and adjusted captions track only current overlaps at \(time)")
                }
                overlay.setControlsHeight(0)
            }
            if width == 320 && bar > 0 {
                let longCue = "I didn't think we'd make the last train.\nBut we have ten minutes to spare."
                let marked = "<u>I</u>" + longCue.dropFirst()
                let file = SubtitleReferenceNativeQuery.RetimedFile(
                    originalJob: UUID(), srt: Data("1\n00:00:00,000 --> 00:00:02,000\n\(marked)\n\n".utf8),
                    cues: [.init(startMs: 0, endMs: 2000, text: marked)],
                    offsetMs: 0, driftPpm: 0, confidence: 1000)
                let prepared = try SubtitleReferencePresentation.prepare(file)
                var clock = SubtitleReferencePresentation.Clock()
                let aligned = clock.sample(prepared, mediaSeconds: 1, manualDelaySeconds: 0).presentation
                for position in [SubtitleStyle.Position.top, .raised, .bottom] {
                    overlay.setText(longCue)
                    var active = extras
                    active.position = position
                    _ = SubtitleAppearanceActions()!.perform(.change(active))
                    overlay.applyStyle()
                    overlay.layoutSubtreeIfNeeded()
                    let frame = label.alignmentRect(forFrame: label.frame)
                    let measured = label.attributedStringValue.boundingRect(
                        with: NSSize(width: frame.width - 6, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading])
                    check(frame.minY >= bar - 1 && frame.maxY <= height - bar + 1 &&
                          measured.height <= frame.height + 2 && label.stringValue == longCue,
                          "wrapped \(position) text fits the picture \(measured.size) in \(frame)")
                    overlay.setPreparedPresentation(aligned)
                    overlay.layoutSubtreeIfNeeded()
                    let alignedFrame = label.alignmentRect(forFrame: label.frame)
                    let value = label.attributedStringValue
                    let projected = value.boundingRect(
                        with: NSSize(width: alignedFrame.width - 6, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading])
                    check(alignedFrame.minY >= bar - 1 && alignedFrame.maxY <= height - bar + 1 &&
                          projected.height <= alignedFrame.height + 2 && value.string == longCue,
                          "aligned \(position) text fits the picture \(projected.size) in \(alignedFrame)")
                    check(value.length > 1 && value.attribute(.underlineStyle, at: 0, effectiveRange: nil) != nil &&
                          value.attribute(.underlineStyle, at: 1, effectiveRange: nil) == nil,
                          "aligned \(position) keeps the authored underline")
                    overlay.setSceneFilter { _ in NSAttributedString(string: "•••") }
                    check(label.stringValue == "•••", "prepared active set uses the display filter")
                    overlay.setSceneFilter(nil)
                    check(label.stringValue == longCue, "removing mask redraws prepared presentation")
                    overlay.setText("Short")
                    let shortFont = label.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                    let alignedFont = value.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                    check((shortFont?.pointSize ?? 0) > (alignedFont?.pointSize ?? 0),
                          "short cue restores \(position) size")
                }
            }
            _ = SubtitleAppearanceActions()!.perform(.change(.init()))
            overlay.applyStyle()
            check(label.attributedStringValue.attribute(.strokeWidth, at: 0, effectiveRange: nil) == nil,
                  "reset removes active edge")
        }
        func pixels(_ look: SubtitleStyle.Look) -> Data? {
            let sample = ImageRenderer(content: SubtitleAppearanceSample(look: look))
            sample.proposedSize = ProposedViewSize(width: 320, height: nil)
            return sample.cgImage?.dataProvider?.data as Data?
        }
        let baseline = pixels(.init())
        let controls: [SubtitleStyle.Look] = [
            .init(font: "classic"), .init(size: "l"), .init(scale: 1.1),
            .init(color: "yellow"), .init(brightness: "60"), .init(background: "shaded"),
            .init(adjustments: .init(position: .raised)), .init(adjustments: .init(position: .top)),
            .init(adjustments: .init(bold: true)), .init(adjustments: .init(edge: .strong)),
            .init(adjustments: .init(edge: .off)), .init(adjustments: .init(opacity: .low))
        ]
        for control in controls {
            let rendered = pixels(control)
            check(rendered != nil && baseline != nil && rendered != baseline, "live preview changes for \(control)")
        }
        let box = pixels(.init(background: "box"))
        let translucent = pixels(.init(background: "box", adjustments: .init(fill: .light)))
        check(box != nil && translucent != nil && box != translucent, "preview responds to background opacity")
        for look in [topLook, changed, SubtitleStyle.Look()] {
            let sample = ImageRenderer(content: SubtitleAppearanceSample(look: look))
            sample.proposedSize = ProposedViewSize(width: 220, height: nil)
            let image = sample.cgImage
            check(image?.width == 220 && (image?.height ?? 0) >= 144, "narrow two-line preview renders")
        }
        let navy = pixels(.init(background: "box", adjustments: .init(backdrop: .navy)))
        let shadow = pixels(.init(adjustments: .init(shadow: .deep)))
        check(navy != nil && navy != box, "background palette changes preview pixels")
        check(shadow != nil && shadow != baseline, "shadow changes preview pixels")
        let editor = try source("SourcesShared/SubtitleAppearanceSettings")
        check(editor.contains("SubtitleLookEditor("), "the named list and controls open from Settings")
        let editorBody = try source("SourcesShared/SubtitleLookEditor")
        check(!editorBody.contains("menu.localFont()"), "redrawing the editor never reads font bytes")
        let viewer = try source("SourcesShared/RecommendationFeedback")
        check(viewer.contains("CaptionLookStorage.reconcile(binding:") && viewer.contains("CaptionLookStorage.reconcile(retaining:"),
              "acknowledged bindings and rosters retire private caption data")
        let player = try source("Sources/PlayerScreen")
        let tvPlayer = try source("SourcesTV/TVPlayerView")
        check([player, tvPlayer].allSatisfy { $0.contains("RecommendationFeedback.shared.$revision") },
              "open player menus refresh after private access is retired")
        let targets = try source("SourcesShared/SubtitleTimingViews")
        check(player.contains(".modifier(viewerSubtitleFileTargets)") && targets.contains(".dropDestination(for: URL.self)") &&
              targets.contains(".dropDestination(for: ViewerSubtitleDrop.self)"), "existing pointer drops stay connected")
        try checkLibrary(check)
        print("Apple caption appearance \(total - failures)/\(total) passed")
        return failures
    }
}
