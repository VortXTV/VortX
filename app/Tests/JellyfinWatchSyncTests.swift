import Foundation

@main @MainActor
private enum JellyfinWatchSyncTests {
    static var live = true
    static var local = JellyfinWatchMark(false)
    static var remote = JellyfinWatchMark(false)
    static var writes: [String] = []
    static var afterRead = {}
    static var acknowledged = true

    static func sync(_ previous: Bool?) async -> Bool? {
        await JellyfinWatchSync.reconcile(previous: previous, current: { live }, local: { local },
            remote: { let value = remote; afterRead(); return value },
            apply: { expected, value in
                precondition(local == expected)
                writes.append("local:\(value)")
                if acknowledged { local = JellyfinWatchMark(value) }
                return true
            },
            send: { value in
                writes.append("remote:\(value)")
                if acknowledged { remote = JellyfinWatchMark(value) }
                return true
            })
    }

    static func expect(_ previous: Bool?, _ result: Bool?) async {
        let actual = await sync(previous)
        if result != actual { print("Expected \(String(describing: result)), received \(String(describing: actual))"); exit(1) }
    }

    static func main() async {
        remote = JellyfinWatchMark(true)
        await expect(nil, true)
        await expect(true, true)
        local = JellyfinWatchMark(false)
        await expect(true, false)
        local = JellyfinWatchMark(true)
        await expect(false, true)
        remote = JellyfinWatchMark(false)
        await expect(true, false)
        await expect(false, false)
        precondition(writes == ["local:true", "remote:false", "remote:true", "local:false"])
        writes = []
        remote = JellyfinWatchMark(true)
        local = JellyfinWatchMark(false, positionMS: 15_000)
        await expect(nil, nil)
        await expect(true, nil)
        await expect(false, nil)
        local = JellyfinWatchMark(true)
        remote = JellyfinWatchMark(false, positionMS: 15_000)
        await expect(nil, nil)
        await expect(true, nil)
        await expect(false, nil)
        afterRead = { live = false }
        await expect(false, nil)
        live = true
        afterRead = { local = JellyfinWatchMark(false) }
        await expect(false, nil)
        local = JellyfinWatchMark(true)
        afterRead = { remote = JellyfinWatchMark(true) }
        await expect(false, nil)
        precondition(writes.isEmpty)
        afterRead = {}
        remote = JellyfinWatchMark(false)
        acknowledged = false
        await expect(false, nil)
        precondition(writes == ["remote:true"])
        print("Jellyfin watched reconciliation passed")
    }
}
