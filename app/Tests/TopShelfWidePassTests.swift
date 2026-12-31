// `scripts/test-top-shelf-wide-pass.sh` puts the writer's own functions behind these stand-ins for the app.
import Combine
import Foundation
import os

@MainActor enum Device {
    static var root = URL(fileURLWithPath: NSTemporaryDirectory())
    static var group = TopShelfSnapshot.AppGroupSource.signer
    static var fetched: [String] = []
    static var online = true
    /// Runs while an address is being fetched.
    static var duringFetch: (String) -> Void = { _ in }
    nonisolated(unsafe) static var container: URL? = nil
    nonisolated(unsafe) static var caches: URL? = nil

    static func clearShared() { if let container { TopShelfSnapshot.clearWideArtworkCache(inContainer: container) } }
    static func files(in home: URL?) -> Set<String> {
        guard let home else { return [] }
        let folder = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: home)
        return Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
    }
    static var kept: URL? { caches?.appendingPathComponent("top-shelf-kept", isDirectory: true) }
}

enum DiagnosticsLog {
    static let lines = OSAllocatedUnfairLock(initialState: [String]())
    static func log(_ category: String, _ message: String) { lines.withLock { $0.append("\(category) \(message)") } }
    static func count(_ text: String) -> Int { lines.withLock { $0.filter { $0.contains(text) }.count } }
}
enum VXProbe { static func chargedMemoryMB() -> Double? { 321 } }

struct UIBackgroundTaskIdentifier: Equatable, Sendable { var id = 0; static let invalid = Self(id: -1) }
@MainActor final class UIApplication {
    static let shared = UIApplication()
    func beginBackgroundTask(withName: String, expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier { .init() }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) {}
}

@MainActor final class ProfileStore { static let shared = ProfileStore(); var activeID: UUID? = UUID() }
@MainActor final class CredentialScopeRegistry {
    struct Mark { struct Scope { let storageNamespace: String }; let scope: Scope; let epoch: UInt64 }
    static let shared = CredentialScopeRegistry()
    private var mark = Mark(scope: .init(storageNamespace: "account-a"), epoch: 1)
    func ownerMark() -> Mark { mark }
    func signIn(_ name: String) { mark = Mark(scope: .init(storageNamespace: name), epoch: mark.epoch + 1) }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var hasUnappliedTopShelfProfile = false, hasPendingTopShelfSync = false, acceptsWaiter = true, registrations = 0, refusals = 0
    var waiter: (@MainActor @Sendable () -> Void)?
    func deferTopShelfRefresh(profileID: UUID, matching: Never?, refresh: @escaping @MainActor @Sendable () -> Void) -> Bool {
        guard acceptsWaiter, hasPendingTopShelfSync else { refusals += 1; return false }
        registrations += 1
        waiter = refresh
        return true
    }
    /// A merge that ends calls only its waiter, whether it succeeded or failed. With `next` another one is queued
    /// before that waiter runs.
    func finishMerge(next: Bool = false) {
        hasPendingTopShelfSync = next
        let refresh = waiter
        waiter = nil
        refresh?()
    }
}

/// Stores a small file for every address, without a request.
enum TopShelfWideArtFetcher {
    private static func store(_ address: String, _ file: URL, _ measured: (@Sendable (Int) -> Void)?) async -> TopShelfPlan.WideFetchEnd {
        let online = await MainActor.run { Device.fetched.append(address); Device.duringFetch(address); return Device.online }
        guard online else { return .transportError }
        measured?(3840)
        do { try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: file) } catch { return .transportError }
        return .accepted
    }
    static func fetch(_ address: String, to temporary: URL, maxPixelWidth: Int,
                      measured: (@Sendable (Int) -> Void)? = nil) async -> TopShelfPlan.WideFetchEnd {
        await store(address, temporary, measured)
    }
    static func renderTitle(_ title: String, over source: URL, to temporary: URL, maxPixelWidth: Int,
                            measured: (@Sendable (Int) -> Void)? = nil) async -> TopShelfPlan.WideFetchEnd {
        await store("title", temporary, measured)
    }
}

enum TopShelfSnapshotWriter {
    struct Access: Sendable { let isCurrent = true }
    struct ShelfParts: Sendable {
        let slots: [TopShelfPlan.WideSlot]
        let profileID: UUID?
        let gate: TopShelfPlan.Gate
        let catalogAccess: Access? = nil, recommendationsCurrent = true
    }
    struct Notice { mutating func prepareForHome(publicationID: Int, last: TopShelfSnapshot.ProviderReceipt?) {} }
    @MainActor static var lastComposition: ShelfParts?
    @MainActor static var needsProfileRefresh = false, syncRefresh: UUID?, lastEmptyIntent: Int?, selectedIntent: Int?
    @MainActor static var verifiedLocalSettings: Int?, contentNotification = Notice(), lastPublicationID = 0
    static let widePassBudget: TimeInterval = 25, wideBusyPoll: TimeInterval = 0.05
    static let failedWideLifetime: TimeInterval = 600, maxFailedWideAddresses = 32, wideStoredPixelWidth = 1920
    @MainActor static var isPrivateGroup: Bool { Device.group != .signer }
    @MainActor static var compositions = 0, stale = false, isKids = false, hasPIN = false, slots: [TopShelfPlan.WideSlot] = []

    @MainActor static func gateInput(profiles: ProfileStore) -> TopShelfPlan.GateInput {
        .init(showContinueWatching: true, showRecommended: false, profileHasPIN: hasPIN, pinOptInOn: false,
              isKids: isKids, group: Device.group)
    }
    @MainActor static func currentGate() -> TopShelfPlan.Gate { TopShelfPlan.gate(gateInput(profiles: .shared)) }
    @MainActor static func ownsComposition(_ parts: ShelfParts) -> Bool {
        parts.profileID == ProfileStore.shared.activeID && parts.gate == currentGate()
    }
    @MainActor static func retainDuringLocalSync() -> Bool { false }
    @MainActor static func cancelWarm(clearArtwork: Bool) {}
    @MainActor static func publish(_ content: TopShelfSnapshot.Content, reason: String) {}
    @MainActor static func publishCurrent() {
        let gate = currentGate()
        if gate.isClosed { return publishEmpty(.gateClosed) }
        if stale { return publishEmpty(.staleIntent) }
        compose(slots, gate: gate)
    }
}

@main @MainActor enum TopShelfWidePassTests {
    typealias Writer = TopShelfSnapshotWriter
    static var failures = 0, checks = 0
    static func check(_ passed: Bool, _ what: String) {
        checks += 1
        print(passed ? "PASS  \(what)" : "FAIL  \(what)")
        if !passed { failures += 1 }
    }
    static func section(_ title: String) { print("\n== \(title)") }

    static func slot(_ number: Int, title: String? = nil) -> TopShelfPlan.WideSlot {
        .init(id: "tt000\(number)", type: "movie", kind: .continueWatching,
              candidates: ["https://art.example/secret-\(number).jpg"], title: title)
    }
    static var passes: Int { DiagnosticsLog.count("picture pass start") }
    static var shared: Set<String> { Device.files(in: Device.container) }
    static var kept: Set<String> { Device.files(in: Device.kept) }

    @discardableResult static func settle(_ done: () -> Bool) async -> Bool {
        for _ in 0..<300 { if done() { return true }; try? await Task.sleep(nanoseconds: 10_000_000) }
        return done()
    }
    static func rest() async { try? await Task.sleep(nanoseconds: 400_000_000) }

    /// An Apple TV with these titles on the shelf and every picture stored.
    static func start(_ group: TopShelfSnapshot.AppGroupSource = .signer, titles: [Int] = [1, 2, 3], stored: Bool = true) async {
        FullscreenPlaybackGate.shared.playerDidDisappear(player)
        CoreBridge.shared.finishMerge()
        CoreBridge.shared.acceptsWaiter = true
        Writer.movingPreviews = []
        Writer.inBackground = false
        Writer.publishEmpty(.explicitClear)
        let home = Device.root.appendingPathComponent(UUID().uuidString)
        Device.group = group
        Device.container = home.appendingPathComponent("group")
        Device.caches = home.appendingPathComponent("caches")
        Writer.wideShelter = TopShelfWideShelter(home: Device.kept!)
        Device.duringFetch = { _ in }
        Device.online = true
        ProfileStore.shared.activeID = UUID()
        Writer.stale = false; Writer.isKids = false; Writer.hasPIN = false
        Writer.slots = titles.map { slot($0) }
        if stored {
            Writer.publishCurrent()
            await settle { Writer.wideTask == nil && shared.count == titles.count }
        }
        Device.fetched = []
    }
    static let player = UUID()
    static func leave() { Writer.stale = true; Writer.publishCurrent(); Writer.stale = false }

    static func main() async {
        Device.root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("devices")
        await privacy()
        await moves()
        await waiting()
        logLines()
        print("\n\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("FAILED: \(failures)"); exit(1) }
        print("OK")
    }

    static func privacy() async {
        section("a selection that is momentarily not current, on a group other apps can read")
        await start()
        let before = shared
        check(before.count == 3 && kept.isEmpty, "a finished pass stores three pictures, none of them in the app's own folder")
        leave()
        check(shared.isEmpty && kept == before, "the shared folder is empty at once and the pictures wait in the app's own folder")
        leave()
        check(kept == before, "a second empty publication for the same reason keeps them")
        Writer.publishCurrent()
        await rest()
        check(shared == before && kept.isEmpty && Device.fetched.isEmpty,
              "the same profile, account, gate and titles get every picture back, and nothing is fetched")

        await start()
        leave()
        Writer.slots = [slot(2), slot(4)]
        CoreBridge.shared.hasPendingTopShelfSync = true
        Writer.publishCurrent()
        check(shared.count == 1 && shared.isSubset(of: before) && kept.isEmpty,
              "only the picture of a title still on the shelf returns, the others are deleted")

        section("nobody else ever gets a picture")
        func nothingReturns(_ what: String, _ change: () -> Void) async {
            await start()
            leave()
            check(!kept.isEmpty, "\(what): the pictures wait")
            change()
            CoreBridge.shared.hasPendingTopShelfSync = true
            Writer.publishCurrent()
            check(shared.isEmpty && kept.isEmpty, "\(what): none is shown and none is left")
        }
        let owner = UUID()
        await nothingReturns("another profile of the same account") { ProfileStore.shared.activeID = owner }
        await nothingReturns("the same profile id in another account") { CredentialScopeRegistry.shared.signIn("account-b") }
        await nothingReturns("the same account after another one") {
            CredentialScopeRegistry.shared.signIn("account-b"); CredentialScopeRegistry.shared.signIn("account-a")
        }
        await nothingReturns("a profile that became a Kids profile") { Writer.isKids = true }
        await nothingReturns("a profile that was locked") { Writer.hasPIN = true }
        await nothingReturns("a gate that closed and opened again") {
            Writer.hasPIN = true; Writer.publishCurrent(); Writer.hasPIN = false
        }
        await nothingReturns("another profile in between") {
            let first = ProfileStore.shared.activeID
            ProfileStore.shared.activeID = owner
            leave()
            ProfileStore.shared.activeID = first
        }

        await start()
        CredentialScopeRegistry.shared.signIn("account-c")
        leave()
        check(shared.isEmpty && kept.isEmpty, "pictures published for the account before a sign-in are deleted, not kept for the next one")
        await start()
        Writer.isKids = true
        leave()
        check(shared.isEmpty && kept.isEmpty, "a gate that changed before the selection did keeps nothing")

        for reason in [TopShelfPlan.EmptyReason.gateClosed, .historyUnavailable, .nothingToShow, .authBoundary, .explicitClear] {
            await start()
            Writer.publishEmpty(reason)
            check(shared.isEmpty && kept.isEmpty, "\(reason.rawValue) empties both places")
            await start()
            leave()
            Writer.publishEmpty(reason)
            check(shared.isEmpty && kept.isEmpty, "\(reason.rawValue) also deletes what was waiting")
        }

        section("a group no other app can read")
        for group in [TopShelfSnapshot.AppGroupSource.canonical, .dedicated] {
            await start(group)
            let own = shared
            leave()
            check(shared == own && kept.isEmpty, "\(group): the pictures stay where they are")
            Writer.publishEmpty(.gateClosed)
            check(shared.isEmpty && kept.isEmpty, "\(group): a closed gate still wipes them")
        }
    }

    static func moves() async {
        section("the move itself")
        let files = FileManager.default
        func number(_ home: URL?) -> [NSNumber] {
            let folder = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: home!)
            return Device.files(in: home).sorted().compactMap {
                (try? files.attributesOfItem(atPath: folder.appendingPathComponent($0).path))?[.systemFileNumber] as? NSNumber
            }
        }
        await start()
        let original = number(Device.container)
        leave()
        check(original.count == 3 && number(Device.kept) == original, "a picture is moved, not copied: it is the same file afterwards")

        func block(_ home: URL) {
            let folder = TopShelfSnapshot.storageDirectoryURL(inContainer: home)
            try? files.createDirectory(at: folder, withIntermediateDirectories: true)
            try? files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        }
        func unblock(_ home: URL) {
            try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: TopShelfSnapshot.storageDirectoryURL(inContainer: home).path)
        }
        await start()
        block(Device.kept!)
        leave()
        check(shared.isEmpty && kept.isEmpty && Writer.wideShelter.holder == nil, "a move that fails on the way out deletes the pictures")
        unblock(Device.kept!)
        Writer.publishCurrent()
        await settle { Writer.wideTask == nil && shared.count == 3 }
        check(shared.count == 3 && Device.fetched.count == 3, "after a failed move the next publication makes them again")

        leave()
        check(kept.count == 3, "the pictures wait again")
        block(Device.container!)
        CoreBridge.shared.hasPendingTopShelfSync = true
        Writer.publishCurrent()
        check(shared.isEmpty && kept.isEmpty, "a move that fails on the way back deletes the pictures")
        unblock(Device.container!)

        section("a folder an earlier run left")
        await start()
        leave()
        check(kept.count == 3, "a crash now would leave three pictures")
        Writer.removeLeftoverWideArt()
        check(kept.isEmpty, "the start of the app deletes them")
        await start()
        leave()
        _ = TopShelfWideShelter(home: Device.kept!)
        check(kept.isEmpty, "so does the first use in a new process, whoever is signed in")
    }

    static func waiting() async {
        let gate = FullscreenPlaybackGate.shared
        section("a full player")
        await start(titles: [1, 2, 3, 4], stored: false)
        var first = passes
        gate.playerDidAppear(player)
        Writer.publishCurrent()
        await rest()
        check(passes == first && Device.fetched.isEmpty, "no pass starts while a player is open")
        gate.playerDidDisappear(player)
        await settle { shared.count == 4 && Writer.wideTask == nil }
        await rest()
        check(passes == first + 1 && shared.count == 4, "the pass starts once when the player is gone, without another publication")

        await start(titles: [1, 2, 3, 4], stored: false)
        first = passes
        Device.duringFetch = { if $0.contains("secret-2") { gate.playerDidAppear(player) } }
        Writer.publishCurrent()
        await settle { Writer.wideTask == nil && Device.fetched.count >= 2 }
        await rest()
        check(Device.fetched.count == 2 && shared.count == 2, "a player that opens during a pass stops it after the picture being made, which is kept")
        check(DiagnosticsLog.count("picture pass end stored=2 of=4 waits=player") == 1, "the end of that pass says how far it got and what it waits for")
        for _ in 0..<5 {
            gate.playerDidDisappear(player)
            gate.playerDidAppear(player)
            Writer.publishCurrent()
        }
        await rest()
        check(passes == first + 1 && Device.fetched.count == 2, "episode after episode starts nothing in between")
        Writer.prepareForHome()
        Writer.publishCurrent()
        await settle { shared.count == 4 && Writer.wideTask == nil }
        check(shared.count == 4 && Device.fetched.count == 4,
              "leaving the app from the player makes the two missing pictures and no other")

        await start(titles: [1, 2], stored: false)
        first = passes
        gate.playerDidAppear(player)
        Writer.publishCurrent()
        Writer.slots = [slot(7)]
        gate.playerDidDisappear(player)
        Writer.publishCurrent()
        await settle { shared.count == 1 && Writer.wideTask == nil }
        await rest()
        check(passes == first + 1 && Device.fetched == ["https://art.example/secret-7.jpg"], "a publication that starts the pass itself leaves nothing to ask for later")

        await start(titles: [1, 2])
        gate.playerDidAppear(player)
        Writer.slots = [slot(2), slot(5)]
        Writer.publishCurrent()
        check(shared.count == 1, "a title that left the shelf takes its picture out of the shared folder, even while the pass waits")

        await start(titles: [1, 2], stored: false)
        first = passes
        Device.online = false
        gate.playerDidAppear(player)
        Writer.publishCurrent()
        gate.playerDidDisappear(player)
        await settle { passes > first && Writer.wideTask == nil }
        await rest()
        check(passes == first + 1 && shared.isEmpty, "a pass that waited and then finds no network runs once, not over and over")

        section("a moving preview")
        await start(titles: [1, 2], stored: false)
        first = passes
        let home = UUID(), page = UUID()
        Writer.previewMoved(true, on: home)
        Writer.publishCurrent()
        Writer.previewMoved(true, on: page)
        Writer.previewMoved(false, on: home)
        await rest()
        check(passes == first, "no pass starts while a preview moves on any page")
        Writer.previewMoved(false, on: page)
        await settle { shared.count == 2 && Writer.wideTask == nil }
        await rest()
        check(passes == first + 1 && shared.count == 2, "the pass starts once when the last preview stopped")

        section("a pending account merge")
        await start(titles: [1, 2], stored: false)
        first = passes
        CoreBridge.shared.hasPendingTopShelfSync = true
        CoreBridge.shared.registrations = 0
        Writer.publishCurrent()
        let composed = Writer.compositions
        await rest()
        check(passes == first && Writer.compositions == composed && CoreBridge.shared.registrations == 1,
              "a merge that never ends starts no pass and nothing asks again by itself")
        Writer.prepareForHome()
        Writer.publishCurrent()
        await rest()
        check(passes == first && Writer.compositions == composed + 1, "it also holds the pass when the app is left")
        CoreBridge.shared.finishMerge()
        await settle { shared.count == 2 && Writer.wideTask == nil }
        await rest()
        check(passes == first + 1 && shared.count == 2, "the end of the merge starts the pass once")

        await start(titles: [1, 2], stored: false)
        first = passes
        CoreBridge.shared.hasPendingTopShelfSync = true
        CoreBridge.shared.acceptsWaiter = false
        Writer.publishCurrent()
        let asked = Writer.compositions
        await rest()
        check(passes == first && Writer.compositions == asked, "a merge nobody can wait for does not make the writer spin")
        CoreBridge.shared.hasPendingTopShelfSync = false
        Writer.refreshPendingPublication()
        await settle { shared.count == 2 && Writer.wideTask == nil }
        check(passes == first + 1, "the profile update that follows it starts the pass")

        section("a merge that begins just as a player or preview ends")
        for (name, begin, end) in [("player", { gate.playerDidAppear(player) }, { gate.playerDidDisappear(player) }),
                                   ("preview", { Writer.previewMoved(true, on: home) }, { Writer.previewMoved(false, on: home) })] {
            await start(titles: [1, 2], stored: false)
            first = passes
            CoreBridge.shared.registrations = 0
            begin()
            Writer.publishCurrent()
            end()
            CoreBridge.shared.hasPendingTopShelfSync = true
            await settle { CoreBridge.shared.registrations > 0 }
            await rest()
            check(passes == first && CoreBridge.shared.registrations == 1, "\(name): the pass now waits for the merge")
            CoreBridge.shared.finishMerge(next: true)
            check(passes == first && CoreBridge.shared.registrations == 2, "\(name): and for the one queued behind it")
            CoreBridge.shared.finishMerge()
            await settle { shared.count == 2 && Writer.wideTask == nil }
            await rest()
            check(passes == first + 1 && shared.count == 2, "\(name): their end alone starts the pass, once")
        }

        await start(titles: [1, 2], stored: false)
        first = passes
        CoreBridge.shared.acceptsWaiter = false
        CoreBridge.shared.refusals = 0
        gate.playerDidAppear(player)
        Writer.publishCurrent()
        gate.playerDidDisappear(player)
        CoreBridge.shared.hasPendingTopShelfSync = true
        await settle { CoreBridge.shared.refusals > 0 }
        await rest()
        check(passes == first && CoreBridge.shared.refusals == 1, "a merge that takes no waiter is asked once, not over and over")
        gate.playerDidAppear(player)
        await rest()
        CoreBridge.shared.finishMerge()
        gate.playerDidDisappear(player)
        await settle { shared.count == 2 && Writer.wideTask == nil }
        check(passes == first + 1 && shared.count == 2, "the next player that ends still starts the pass")
    }

    static func logLines() {
        section("log lines")
        let lines = DiagnosticsLog.lines.withLock { $0 }
        check(lines.contains { $0.range(of: #"^topshelf picture kind=plain width=3840 ms=\d+ before=321MB after=321MB end=accepted$"#,
                                        options: .regularExpression) != nil },
              "each picture is written with kind, source width, time and charged memory before and after")
        check(["player", "preview", "merge"].allSatisfy { DiagnosticsLog.count("picture pass waits for=\($0)") > 0 }
                && DiagnosticsLog.count("waited=player") > 0,
              "a pass says what it waits for, and its start says what it waited for")
        check(!lines.contains { line in ["secret", "http", "tt000", "account-", "/"].contains { line.contains($0) } },
              "no line holds an address, an id, an account or a path")
    }
}
