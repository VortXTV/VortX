import Foundation

@main
@MainActor
enum PlayerShortcutTests {
    private static var checks = 0

    static func main() async {
        defaultsAndEdits()
        visitBoundStorage()
        pressLifetimes()
        await scheduledHolds()
        print("PASS \(checks) playback shortcut checks")
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
        checks += 1
    }

    static func defaultsAndEdits() {
        for device in PlayerShortcutLayout.Device.allCases {
            let stock = PlayerShortcutLayout(device: device)
            check(stock.overrides.isEmpty, "an untouched layout always defers to the original handler")
            check(!device.actions.contains(.back), "Escape cannot be a destination")
            check(device.actions.contains(.fullScreen) == (device == .mac), "only Mac can enter fullscreen")
            check(device.actions.contains(.mute) == (device != .tv), "no Apple TV volume")
            check(device.keys.contains(.remotePlayPause) == (device == .tv), "Apple TV remote only")
            check(device.keys.contains(.left) == (device != .tv), "keyboard directions on TV belong to focus")
            check(device.keys.contains(.f) == (device == .mac), "do not advertise an unsupported shortcut")
            for key in device.keys {
                let pair = stock.pair(key)
                check(pair.long == nil, "holds are opt-in")
                if device == .legacyPhone {
                    check(pair.short == nil, "iOS 16 has no stock hardware actions")
                } else if let character = key.character {
                    check(PlayerKeyboardAction(character: character) == pair.short, "match original keyboard")
                    check(PlayerShortcutKey(character: character.uppercased()) == key, "key identity")
                } else {
                    check(pair.short != nil, "directions and transport have defaults")
                }
            }
        }
        for protected in ["h", "H", "Escape", "\u{1b}", "\n", "\t", "remoteLeft", ".", ""] {
            check(PlayerShortcutKey(character: protected) == nil, "protected key \(protected)")
        }
        var draft = PlayerShortcutLayout(device: .phone)
        draft.set(.k, long: true, action: .playPause)
        check(draft.conflicts == [.k], "an implicit default also participates in collisions")
        draft.set(.k, long: false, action: .mute)
        check(draft.conflicts.isEmpty, "aliases on different keys are legal")
        draft.set(.left, long: false, action: .mute)
        draft.set(.k, long: true, action: nil)
        check(draft.pair(.k) == .init(short: .mute, long: nil), "remove just the hold")
        draft.reset(.k)
        check(draft.overrides[.k] == nil && draft.pair(.left).short == .mute, "reset one key")
        draft.set(.left, long: false, action: .seekBackward)
        check(draft.overrides.isEmpty, "restoring the default restores its repeat path")
        draft.set(.k, long: true, action: .back)
        draft.set(.f, long: true, action: .mute)
        draft.set(.k, long: false, action: .fullScreen)
        check(draft.overrides.isEmpty, "foreign and protected edits are rejected")
        let tv = PlayerShortcutLayout(device: .tv)
        check(tv.pair(.remoteLeft).short == .seekBackward && tv.pair(.remoteRight).short == .seekForward,
              "the remote's hidden arrows match their physical direction")
        check(tv.pair(.remotePlayPause).short == .playPause, "play/pause is separate from space")
    }

    static func visitBoundStorage() {
        let name = "test.shortcuts." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let visit = PlayerShortcutVisit(key: "one", owner: 1, selection: UUID())
        let other = PlayerShortcutVisit(key: "two", owner: 2, selection: UUID())
        let returned = PlayerShortcutVisit(key: visit.key, owner: 1, selection: UUID())
        let stock = visit.load(device: .mac, defaults: defaults)
        var draft = stock
        draft.set(.k, long: true, action: .playPause)
        check(!visit.save(draft, replacing: stock, current: visit, defaults: defaults), "collisions never persist")
        draft.set(.k, long: true, action: .mute)
        for stale in [nil, other, returned] {
            check(!visit.save(draft, replacing: stock, current: stale, defaults: defaults), "locked or replaced editor")
        }
        check(visit.save(draft, replacing: stock, current: visit, defaults: defaults), "save local draft")
        check(other.load(device: .mac, defaults: defaults) == stock, "another viewer has isolated defaults")
        check(returned.load(device: .mac, defaults: defaults) == draft, "revert to last save across visits")
        check(!visit.save(stock, replacing: stock, current: visit, defaults: defaults), "stale window cannot clobber a new save")
        check(visit.save(stock, replacing: draft, current: visit, defaults: defaults), "save reset")
        check(defaults.object(forKey: visit.storageKey) == nil, "reset removes persisted customization")
        for bad in ["bad JSON", #"{"k":{"short":"back"}}"#, #"{"k":{"short":"mute","long":"mute"}}"#,
                    #"{"remoteLeft":{"short":"mute"}}"#, #"{"k":{"short":"unknown"}}"#, String(repeating: "x", count: 8193)] {
            defaults.set(Data(bad.utf8), forKey: visit.storageKey)
            check(visit.load(device: .mac, defaults: defaults) == stock, "invalid storage must fail closed")
        }
    }

    static func scheduledHolds() async {
        let input = PlayerShortcutInput<Int>()
        var actions: [PlayerKeyboardAction] = []
        let binding = PlayerShortcutBinding(pair: .init(short: .playPause, long: .audioMenu)) { action, _ in
            actions.append(action)
        }
        _ = input.press(0, repeating: false, binding: binding)
        _ = input.press(1, repeating: false, binding: binding)
        _ = input.end(1, cancelled: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while actions.isEmpty && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        check(actions == [.audioMenu], "only the active hold fires while down")
        check(input.end(0) && actions == [.audioMenu], "scheduled hold consumes the release")
    }

    static var admitted = true

    static func pressLifetimes() {
        var seconds = 0.0
        let input = PlayerShortcutInput<Int>(now: { seconds })
        var calls: [PlayerKeyboardAction] = []
        let pair = PlayerShortcutBinding(pair: .init(short: .playPause, long: .mute)) { action, _ in
            if admitted { calls.append(action) }
        }
        check(!input.press(1, repeating: false, binding: nil), "pass through an untouched key")
        check(input.press(1, repeating: false, binding: pair), "claim configured key")
        check(input.press(1, repeating: true, binding: nil), "repeat retains ownership even after settings change")
        seconds = 0.499
        check(input.end(1) && calls == [.playPause], "short on release exactly once")
        check(!input.end(1), "duplicate release")
        seconds = 1
        _ = input.press(1, repeating: false, binding: pair)
        seconds = 1.5
        check(input.end(1) && calls == [.playPause, .mute], "late timer cannot turn a hold into a tap")
        seconds = 2
        _ = input.press(1, repeating: false, binding: pair)
        let ticket = input.ticket(for: 1)!
        seconds = 2.45
        input.fire(1, ticket: ticket)
        check(calls.count == 2, "an early wake cannot trigger a long press")
        seconds = 2.5
        input.fire(1, ticket: ticket)
        input.fire(1, ticket: ticket)
        check(calls.count == 3 && calls.last == .mute, "hold fires once at the deadline")
        check(input.end(1) && calls.count == 3, "no short after a hold")
        _ = input.press(1, repeating: false, binding: pair)
        input.fire(1, ticket: ticket)
        check(calls.count == 3, "a prior hold cannot fire on a re-press")
        check(input.end(1, cancelled: true) && calls.count == 3, "cancelled press is silent")
        _ = input.press(2, repeating: false, binding: pair)
        admitted = false
        seconds += 0.6
        _ = input.end(2)
        check(calls.count == 3, "recheck ownership before dispatch")
        admitted = true
        _ = input.press(2, repeating: false, binding: pair)
        input.cancelAll()
        check(!input.end(2) && calls.count == 3, "a drawer or lost focus cancels outstanding work")
        let seek = PlayerShortcutBinding(pair: .init(short: .seekForward, long: nil)) { action, _ in calls.append(action) }
        _ = input.press(3, repeating: false, binding: seek)
        _ = input.press(3, repeating: true, binding: seek)
        check(calls.count == 4, "repeat storms are bounded")
        seconds += 0.14
        _ = input.press(3, repeating: true, binding: seek)
        check(input.end(3) && calls.count == 5, "single-action seeks can repeat")
        let once = PlayerShortcutBinding(pair: .init(short: .mute, long: nil)) { action, _ in calls.append(action) }
        _ = input.press(4, repeating: false, binding: once)
        seconds += 1
        _ = input.press(4, repeating: true, binding: once)
        check(input.end(4) && calls.count == 6, "a held toggle never repeats")
        check(input.press(4, repeating: true, binding: once) && calls.count == 6, "orphan repeat cannot start a new press")
        let holdOnly = PlayerShortcutBinding(pair: .init(short: nil, long: .subtitleMenu)) { action, _ in calls.append(action) }
        _ = input.press(5, repeating: false, binding: holdOnly)
        let retired = input.ticket(for: 5)!
        input.cancelAll()
        seconds += 1
        _ = input.press(5, repeating: false, binding: holdOnly)
        input.fire(5, ticket: retired)
        check(input.end(5) && calls.count == 6, "a stolen release cannot swallow a fresh key or act on a hold-only tap")
        _ = input.press(6, repeating: false, binding: holdOnly)
        seconds += 1
        check(input.end(6) && calls.last == .subtitleMenu, "a hold-only assignment works")
        let disabled = PlayerShortcutBinding(pair: .init(short: nil, long: nil)) { action, _ in calls.append(action) }
        check(input.press(7, repeating: false, binding: disabled) && input.end(7) && calls.count == 7,
              "explicitly disabling an action does not fall through to its stock handler")
    }
}
