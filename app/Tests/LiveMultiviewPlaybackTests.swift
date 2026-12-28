import Foundation

@main
struct LiveMultiviewPlaybackTests {
    static func main() {
        typealias Health = LiveMultiviewPlayback
        var count = 0
        func check(_ result: Bool, line: Int = #line) {
            precondition(result, "Failed at line \(line)")
            count += 1
        }
        check(Health.capacity(memory: 8 << 30, cores: 8, hardware: true, thermal: .nominal) == 4)
        check(Health.capacity(memory: 2 << 30, cores: 8, hardware: true, thermal: .nominal) == 2)
        check(Health.capacity(memory: 8 << 30, cores: 2, hardware: true, thermal: .nominal) == 2)
        check(Health.capacity(memory: 8 << 30, cores: 8, hardware: false, thermal: .nominal) == 1)
        check(Health.capacity(memory: 8 << 30, cores: 8, hardware: true, thermal: .fair) == 2)
        check(Health.capacity(memory: 8 << 30, cores: 8, hardware: true, thermal: .serious) == 1)
        check(Health.capacity(memory: 8 << 30, cores: 8, hardware: true, thermal: .critical) == 0)
        var health = Health(now: 0)
        check(health.poll(now: 1, advancing: true, verified: false, position: 10) == .waiting)
        check(health.poll(now: 2, advancing: true, verified: true, position: .nan) == .waiting)
        check(health.poll(now: 3, advancing: true, verified: true, position: 11) == .waiting)
        check(health.poll(now: 4, advancing: true, verified: true, position: 12) == .playing)
        check(health.poll(now: 5, advancing: false, verified: true, position: 12) == .waiting)
        check(health.poll(now: 6, advancing: true, verified: true, position: 13) == .playing)
        check(health.poll(now: 10, advancing: true, verified: true, position: 13) == .waiting)
        check(health.poll(now: 30, advancing: true, verified: true, position: 13) == .timedOut)
        var noMedia = Health(now: 1)
        check(noMedia.poll(now: 26, advancing: true, verified: false, position: 99) == .timedOut)
        print("Multiview playback passed \(count) checks")
    }
}
