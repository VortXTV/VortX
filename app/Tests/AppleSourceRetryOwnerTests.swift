import Combine
import Foundation
import os

// PRODUCTION_EPOCH
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    @Published var activeID = UUID()
}

@MainActor final class Owner {
    typealias AuthOperationCapture = UUID
    private var accountReconnectRequired = false
    // PRODUCTION_AUTH
    // PRODUCTION_OBSERVER

    func signOut() { authOperationGeneration &+= 1 }
    func queueRestore() { credentialOwnerRetryFence = UUID() }
    func finishRestore() { credentialOwnerRetryFence = nil }
}

@MainActor private final class Path {
    var permitsSourceRetry = true
    // PRODUCTION_PATH
    func goOffline() { sourceRetryPathEpoch.withLock { $0 &+= 1 } }
}

@main @MainActor private enum AppleSourceRetryOwnerTests {
    static func main() async {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", label)
        }
        let owner = Owner()
        let path = Path()
        let first = owner.captureSourceRetryOwner()!
        check(await Task.detached { first() }.value, "the established viewer is admitted on the transport worker")
        owner.signOut()
        check(await Task.detached { !first() }.value, "sign-out revokes queued work before the credential changes")
        let second = owner.captureSourceRetryOwner()!
        let profile = ProfileStore.shared.activeID
        ProfileStore.shared.activeID = UUID()
        ProfileStore.shared.activeID = profile
        check(!second(), "switching away and back cannot revive the old viewer")
        let third = owner.captureSourceRetryOwner()!
        owner.queueRestore()
        check(!third() && owner.captureSourceRetryOwner() == nil, "pending ownership work blocks new and old submissions")
        owner.finishRestore()
        check(!third() && owner.captureSourceRetryOwner() != nil, "only a fresh submission resumes after restore")
        let connected = path.captureSourceRetryPath()!
        path.goOffline()
        check(await Task.detached { !connected() }.value, "a raw offline event revokes queued work before banner debounce")
        if failures != 0 { exit(1) }
    }
}
