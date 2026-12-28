import Foundation

@main
struct LiveViewerLeaseTests {
    @MainActor static func main() {
        let lease = LiveViewerLease.shared
        let first = UUID(), second = UUID()
        precondition(lease.claim(first))
        precondition(lease.claim(first))
        precondition(!lease.claim(second))
        lease.release(second)
        precondition(!lease.claim(second))
        lease.release(first)
        precondition(lease.claim(second))
        lease.release(first)
        precondition(!lease.claim(first))
        lease.release(second)
        print("Live viewer lease passed 6 checks")
    }
}
