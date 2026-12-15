// Game controller action table: the Apple twin replayed against scripts/fixtures/controller-actions-v1.json
// (the Android and web tests replay the same file). Run: scripts/test-controller-actions.sh

import Foundation
#if canImport(AppKit)
import AppKit
#endif

@MainActor private var failures = 0
@MainActor private var passes = 0
@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { passes += 1 } else { failures += 1; print("FAIL  \(name)") }
}

typealias JSON = [String: Any]

private func object(_ value: Any?) -> JSON { value as? JSON ?? [:] }
private func list(_ value: Any?) -> [Any] { value as? [Any] ?? [] }
private func int(_ value: Any?) -> Int { (value as? NSNumber)?.intValue ?? Int.min }
private func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? .nan }
private func string(_ value: Any?) -> String? { value as? String }

@main
@MainActor
enum ControllerActionTableTests {
    static func main() {
        let path = CommandLine.arguments.dropFirst().first ?? "scripts/fixtures/controller-actions-v1.json"
        guard let data = FileManager.default.contents(atPath: path),
              let fixture = (try? JSONSerialization.jsonObject(with: data)) as? JSON else {
            print("FAIL  the fixture \(path) could not be read")
            exit(1)
        }
        checkSettingAndVocabulary(fixture)
        checkContexts(fixture)
        checkSystemOwned(fixture)
        checkSeekAcceleration(object(fixture["seekAcceleration"]))
        checkNavigationRepeat(object(fixture["navigationRepeat"]))
        checkAnalogGates(object(fixture["analogGates"]))
        checkShoulders(object(fixture["shoulders"]))
        checkSequences(object(fixture["sequences"]))
        checkGlyphs(object(fixture["glyphs"]))
        checkAppleBindings(object(object(fixture["bindings"])["apple"]))
        checkInputOwners()
        checkDestinationMenu()
        print("controller action table: \(passes) checks passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    static func checkDestinationMenu() {
        var pad = ControllerInputState(platform: .apple, context: .browse)
        let routes = [0, 1, 3, 5, 6] // hidden Live, merged Search, compact overflow still reachable
        let open = pad.press(.a, atMs: 0)[0]
        check("A first opens a menu without selecting content", ControllerMenuStep.opens(open))
        let back = pad.press(.b, atMs: 1)[0]
        check("B on a closed menu is not intercepted", !ControllerMenuStep.opens(back))
        let down = pad.press(.down, atMs: 2)[0]
        check("D-pad can open the menu", ControllerMenuStep.opens(down))
        let held = pad.tick(atMs: 402)[0]
        check("holding a direction cannot reopen after dismissal", !ControllerMenuStep.opens(held))
        func step(_ event: ControllerInputEvent, _ focus: Int) -> ControllerMenuStep {
            ControllerMenuStep.next(event, focused: focus, visible: routes)
        }
        check("D-pad skips a hidden item", step(down, 1) == .focus(3))
        check("repeat only moves the highlight", step(held, 3) == .focus(5))
        check("last row stays reachable on a hold", step(held, 6) == .none)
        let left = pad.stick(x: -1, y: 0, atMs: 450)[0]
        let right = pad.stick(x: 1, y: 0, atMs: 500)[0]
        check("left stick honours the current list", step(left, 5) == .focus(3) && step(right, 5) == .focus(6))
        check("first row stays reachable", step(left, 0) == .none)
        check("up acts as previous", step(pad.press(.up, atMs: 520)[0], 1) == .focus(0))
        check("A selects exactly the highlighted overflow item", step(open, 5) == .choose(5))
        check("B dismisses without changing tabs", step(back, 3) == .dismiss)
        check("B works even after the destination disappears",
              ControllerMenuStep.next(back, focused: nil, visible: []) == .dismiss)
        check("a stale highlight cannot activate a replacement", step(open, 2) == .none)
        check("an absent highlight is never an implicit choice",
              ControllerMenuStep.next(open, focused: nil, visible: routes) == .none)
        let repeatA = ControllerInputEvent(atMs: 0, action: .select, button: .a, multiplier: 1, isRepeat: true)
        check("no repeated confirmations", !ControllerMenuStep.opens(repeatA) && step(repeatA, 0) == .none)
        check("controller input outside the browse map stays out", pad.press(.x, atMs: 540).isEmpty)
        pad.setContext(.browse)
        check("teardown releases every held direction", pad.tick(atMs: 2000).isEmpty)
        var sticks = ControllerMenuSticks<Int>()
        func moves(_ id: Int, x: Double, y: Double) -> Bool {
            guard sticks.admits(id, x: x, y: y) else { return false }
            return pad.stick(x: x, y: y, atMs: 2100).contains(where: ControllerMenuStep.opens)
        }
        sticks.handoff([(1, 0.94, 0), (2, 0, -0.8)])
        check("a held stick cannot reopen after Back", !moves(1, x: 0.95, y: 0))
        check("the other controller cannot take over with a held direction", !moves(2, x: 0, y: -0.95))
        check("crossing axes while still held does not wake the next owner", !moves(1, x: 0.2, y: -0.7))
        check("only reaching neutral arms that pad", !moves(1, x: 0.3, y: 0.28))
        check("a second controller is still held", !moves(2, x: 0, y: -0.92))
        check("a new press works after neutral", moves(1, x: 0.9, y: 0))
        pad.setContext(.browse)
        sticks.handoff([(1, 0.92, 0)])
        check("presenting the sheet requires another release", !moves(1, x: 0.92, y: 0))
        check("a newly connected neutral pad remains usable", moves(3, x: 0, y: 1))
    }

    static func checkSettingAndVocabulary(_ fixture: JSON) {
        let setting = object(fixture["setting"])
        check("the setting key is shared", ControllerActionTable.settingKey == string(setting["key"]))
        check("the setting is off until the viewer turns it on",
              ControllerActionTable.settingDefault == (setting["default"] as? Bool))
        let empty = UserDefaults(suiteName: "controller-actions-\(UUID().uuidString)")!
        check("a device that never chose reads the default", ControllerActionTable.isEnabled(empty) == false)
        empty.set(true, forKey: ControllerActionTable.settingKey)
        check("a stored choice is read back", ControllerActionTable.isEnabled(empty))
        empty.set("yes", forKey: ControllerActionTable.settingKey)
        check("a stored value that is not a switch reads as off", ControllerActionTable.isEnabled(empty) == false)

        let buttons = list(fixture["buttons"]).compactMap(string)
        check("the buttons are the shared list in order", ControllerButton.allCases.map(\.rawValue) == buttons)
        let actions = object(fixture["actions"])
        check("the actions are the shared list", Set(ControllerAction.allCases.map(\.rawValue)) == Set(actions.keys))
        for action in ControllerAction.allCases {
            check("\(action.rawValue) reads \(string(actions[action.rawValue]) ?? "?")", action.title == string(actions[action.rawValue]))
        }
    }

    static func checkContexts(_ fixture: JSON) {
        let contexts = object(fixture["contexts"])
        check("the contexts are the shared list", Set(ControllerContext.allCases.map(\.rawValue)) == Set(contexts.keys))
        for context in ControllerContext.allCases {
            let map = object(contexts[context.rawValue])
            for button in ControllerButton.allCases {
                let expected = string(map[button.rawValue])
                check("\(context.rawValue): \(button.rawValue) does \(expected ?? "nothing")",
                      ControllerActionTable.action(for: button, in: context)?.rawValue == expected)
            }
        }
    }

    static func checkSystemOwned(_ fixture: JSON) {
        let owned = object(fixture["systemOwned"])
        for platform in ControllerPlatform.allCases {
            let names = Set(list(owned[platform.rawValue]).compactMap(string))
            for button in ControllerButton.allCases {
                check("\(platform.rawValue) system owns \(button.rawValue): \(names.contains(button.rawValue))",
                      ControllerActionTable.systemOwns(button, on: platform) == names.contains(button.rawValue))
            }
            check("\(platform.rawValue) system owns the stick: \(names.contains("stick"))",
                  ControllerActionTable.systemOwnsStick(on: platform) == names.contains("stick"))
        }
        #if os(tvOS)
        check("this build is Apple TV", ControllerPlatform.current == .appleTV)
        #else
        check("this build is iPhone, iPad or Mac", ControllerPlatform.current == .apple)
        #endif
    }

    static func checkSeekAcceleration(_ seek: JSON) {
        check("seek delay", ControllerSeekAcceleration.schedule.delayMs == int(seek["delayMs"]))
        check("seek interval", ControllerSeekAcceleration.schedule.intervalMs == int(seek["intervalMs"]))
        let tiers = list(seek["tiers"]).map(object).map { ControllerSeekAcceleration.Tier(heldMs: int($0["heldMs"]), multiplier: int($0["multiplier"])) }
        check("seek tiers", ControllerSeekAcceleration.tiers == tiers)
        for vector in list(seek["multipliers"]).map(object) {
            let held = int(vector["heldMs"])
            check("held \(held) ms multiplies by \(int(vector["multiplier"]))",
                  ControllerSeekAcceleration.multiplier(heldMs: held) == int(vector["multiplier"]))
        }
        for vector in list(seek["emissions"]).map(object) {
            let after = int(vector["afterMs"]), through = int(vector["throughMs"])
            let expected = list(vector["multipliers"]).map(int)
            check("seeks after \(after) through \(through) ms: \(expected)",
                  ControllerSeekAcceleration.emissions(afterMs: after, throughMs: through) == expected)
        }
        for vector in list(seek["seconds"]).map(object) {
            let step = double(vector["stepSeconds"]), held = int(vector["heldMs"])
            check("a \(step) s step held \(held) ms jumps \(double(vector["seconds"])) s",
                  ControllerSeekAcceleration.seconds(stepSeconds: step, heldMs: held) == double(vector["seconds"]))
        }
        check("a step that is not a number never jumps", ControllerSeekAcceleration.seconds(stepSeconds: .nan, heldMs: 0) == 0)
        check("a negative step never jumps backwards", ControllerSeekAcceleration.seconds(stepSeconds: -10, heldMs: 0) == 0)
    }

    static func checkNavigationRepeat(_ repeatTimes: JSON) {
        check("navigation repeat delay", ControllerActionTable.navigationRepeat.delayMs == int(repeatTimes["delayMs"]))
        check("navigation repeat interval", ControllerActionTable.navigationRepeat.intervalMs == int(repeatTimes["intervalMs"]))
    }

    static func checkAnalogGates(_ gates: JSON) {
        let trigger = object(gates["trigger"]), stick = object(gates["stick"])
        check("trigger press point", ControllerAnalogGate.trigger.pressAt == double(trigger["pressAt"]))
        check("trigger release point", ControllerAnalogGate.trigger.releaseAt == double(trigger["releaseAt"]))
        check("stick press point", ControllerAnalogGate.stick.pressAt == double(stick["pressAt"]))
        check("stick release point", ControllerAnalogGate.stick.releaseAt == double(stick["releaseAt"]))
        for vector in list(gates["triggerVectors"]).map(object) {
            var gate = ControllerAnalogGate.trigger
            let edges = list(vector["values"]).map(double).map { value -> String in
                switch gate.update(value) {
                case .press?: return "press"
                case .release?: return "release"
                case nil: return ""
                }
            }
            check(string(vector["name"]) ?? "trigger vector", edges == list(vector["edges"]).compactMap(string))
        }
        var gate = ControllerAnalogGate.trigger
        check("a value that is not a number never presses", gate.update(.nan) == nil && !gate.isPressed)
    }

    static func checkShoulders(_ shoulders: JSON) {
        check("restart point", ControllerShoulder.restartAfterSeconds == double(shoulders["restartAfterSeconds"]))
        check("landing slack", ControllerShoulder.landingSlackSeconds == double(shoulders["landingSlackSeconds"]))
        for vector in list(shoulders["vectors"]).map(object) {
            let result = object(vector["result"])
            let expected: ControllerShoulderTarget
            switch string(result["kind"]) {
            case "chapter": expected = .chapter(seconds: double(result["seconds"]))
            case "episode": expected = .episode
            default: expected = .none
            }
            let actual = ControllerShoulder.resolve(
                direction: string(vector["direction"]) == "next" ? .next : .previous,
                position: double(vector["position"]),
                chapters: list(vector["chapters"]).map(double),
                hasPreviousEpisode: vector["hasPreviousEpisode"] as? Bool ?? false,
                hasNextEpisode: vector["hasNextEpisode"] as? Bool ?? false,
                isLive: vector["live"] as? Bool ?? false)
            check(string(vector["name"]) ?? "shoulder vector", actual == expected)
        }
        check("chapter marks that are not numbers are ignored",
              ControllerShoulder.resolve(direction: .next, position: 10, chapters: [.nan, 0, 60, .infinity, -5],
                                         hasPreviousEpisode: false, hasNextEpisode: false, isLive: false) == .chapter(seconds: 60))
    }

    static func checkSequences(_ sequences: JSON) {
        for sequence in list(sequences["cases"]).map(object) {
            let name = string(sequence["name"]) ?? "sequence"
            guard let platform = ControllerPlatform(rawValue: string(sequence["platform"]) ?? ""),
                  let context = ControllerContext(rawValue: string(sequence["context"]) ?? "") else {
                check("\(name): platform and context are known", false)
                continue
            }
            var state = ControllerInputState(platform: platform, context: context)
            var events: [ControllerInputEvent] = []
            for step in list(sequence["steps"]).map(object) {
                let at = int(step["at"])
                if let name = string(step["press"]), let button = ControllerButton(rawValue: name) {
                    events += state.press(button, atMs: at)
                } else if let name = string(step["release"]), let button = ControllerButton(rawValue: name) {
                    events += state.release(button, atMs: at)
                } else if let name = string(step["analog"]), let button = ControllerButton(rawValue: name) {
                    events += state.analog(button, value: double(step["value"]), atMs: at)
                } else if let axes = step["stick"] as? [Any], axes.count == 2 {
                    events += state.stick(x: double(axes[0]), y: double(axes[1]), atMs: at)
                } else if step["tick"] as? Bool == true {
                    events += state.tick(atMs: at)
                } else {
                    check("\(name): every step is understood", false)
                }
            }
            let expected = list(sequence["events"]).map(object).compactMap { event -> ControllerInputEvent? in
                guard let action = ControllerAction(rawValue: string(event["action"]) ?? ""),
                      let button = ControllerButton(rawValue: string(event["button"]) ?? "") else { return nil }
                return ControllerInputEvent(atMs: int(event["at"]), action: action, button: button,
                                            multiplier: int(event["multiplier"]), isRepeat: event["repeat"] as? Bool ?? false)
            }
            check(name, events == expected)
            if events != expected { print("      got \(events)") }
        }

        var state = ControllerInputState(platform: .web, context: .player)
        _ = state.analog(.r2, value: 1, atMs: 0)
        check("a held trigger asks for its first repeat after the delay", state.nextRepeatMs == 400)
        _ = state.tick(atMs: 400)
        check("then every interval", state.nextRepeatMs == 800)
        _ = state.press(.down, atMs: 500)
        check("the soonest repeat of two held buttons comes first", state.nextRepeatMs == 800)
        _ = state.tick(atMs: 950)
        check("a late tick moves the next repeat on", state.nextRepeatMs == 1050)
        state.setContext(.browse)
        check("changing screens lets go of every held button", state.nextRepeatMs == nil && state.tick(atMs: 5000).isEmpty)
        check("a trigger still held from the last screen does not start seeking",
              state.analog(.r2, value: 1, atMs: 5100).isEmpty)
        let menu = ControllerInputState(platform: .web, context: .player)
        check("nothing held means no repeat to schedule", menu.nextRepeatMs == nil)
    }

    static func checkGlyphs(_ glyphs: JSON) {
        let families = object(glyphs["families"])
        check("the glyph families are the shared list", Set(ControllerGlyphFamily.allCases.map(\.rawValue)) == Set(families.keys))
        let directions = object(glyphs["directions"])
        var symbols = Set<String>()
        for family in ControllerGlyphFamily.allCases {
            let table = object(families[family.rawValue])
            for button in ControllerButton.allCases {
                let entry = object(table[button.rawValue] ?? directions[button.rawValue])
                let expected = ControllerGlyph(label: string(entry["label"]) ?? "?", spoken: string(entry["spoken"]) ?? "?",
                                               symbol: string(entry["symbol"]))
                let actual = ControllerGlyphs.glyph(for: button, family: family)
                check("\(family.rawValue) \(button.rawValue) glyph", actual == expected)
                if let symbol = actual.symbol { symbols.insert(symbol) }
            }
        }
        #if canImport(AppKit)
        for symbol in symbols.sorted() {
            check("the symbol \(symbol) exists", NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil)
        }
        #endif
        for vector in list(glyphs["appleCategories"]).map(object) {
            let category = string(vector["category"]) ?? ""
            check("\(category) reads as \(string(vector["family"]) ?? "not a game controller")",
                  ControllerGlyphFamily(appleProductCategory: category)?.rawValue == string(vector["family"]))
        }
    }

    static func checkAppleBindings(_ apple: JSON) {
        let elements = object(apple["elements"])
        for (element, name) in elements {
            guard let name = string(name), let button = ControllerButton(rawValue: name) else { continue }
            check("\(element) is \(name)", GameControllerElementName.button(forElement: element) == button)
        }
        check("an element outside the map has no button", GameControllerElementName.button(forElement: "buttonHome") == nil)
    }

    /// Two player screens alive at once, as when SwiftUI starts the next episode's player before it stops the one
    /// it replaces. The newest started screen gets the presses, an older one stopping late changes nothing, and
    /// when the newest stops the one before it takes over again.
    static func checkInputOwners() {
        final class Screen {}
        let owners = ControllerInputOwners<Screen>()
        let first = Screen(), second = Screen()
        check("nobody has the controller at first", owners.current == nil && owners.isEmpty)
        check("the first screen takes over from nobody", owners.start(first) == nil)
        check("the first screen gets the presses", owners.current === first)
        check("the replacing screen takes over from the first", owners.start(second) === first)
        check("the replacing screen gets the presses", owners.current === second)
        check("the first screen stopping late hands over nothing", owners.stop(first) == nil)
        check("the replacing screen keeps the presses after the first one stops", owners.current === second)
        check("the last screen stopping leaves nobody", owners.stop(second) == nil && owners.isEmpty && owners.current == nil)

        _ = owners.start(first)
        _ = owners.start(second)
        check("closing the newer screen hands the presses back", owners.stop(second) === first && owners.current === first)
        check("starting the current screen again changes nothing", owners.start(first) == nil && owners.all.count == 1)
        _ = owners.start(second)
        check("an older screen started again comes back on top", owners.start(first) === second && owners.current === first)
        check("every live screen hears about controller changes, oldest first", owners.all.map(ObjectIdentifier.init)
              == [ObjectIdentifier(second), ObjectIdentifier(first)])
        check("stopping a screen that never started changes nothing", owners.stop(Screen()) == nil && owners.all.count == 2)
        _ = owners.stop(first)
        _ = owners.stop(second)

        var gone: Screen? = Screen()
        if let gone { _ = owners.start(gone) }
        _ = owners.start(second)
        gone = nil
        check("a screen freed without stopping is forgotten", owners.all.count == 1)
        check("and is never handed the presses", owners.stop(second) == nil && owners.isEmpty)
    }
}
