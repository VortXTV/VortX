import Foundation

// The runner inserts production admission, settlement, cancellation and dismissal methods.
// These collaborators model a native FIFO that temporarily withholds the playback binding.
private struct PlaybackMutationTarget: Equatable {
    let profile: Int
    let credential: Int
    let installation: Int
}

@MainActor private final class Facade {
    var waiting: CheckedContinuation<Void, Never>?
    func settleNativeMutations() async {
        await withCheckedContinuation { waiting = $0 }
    }
    func finish() { waiting?.resume(); waiting = nil }
}

@MainActor private final class CoreBridge {
    static let shared = CoreBridge()
    struct NativeNavigationTarget {
        struct Owner { let facade: Facade }
        let owner: Owner
        let epoch: Int
    }
    enum Target { case native(Int?) }
    var merging = false
    var hiddenReads = 0
    func captureNativePlaybackTarget() -> Target {
        if merging { hiddenReads += 1 }
        return .native(merging ? nil : 1)
    }
    let facade = Facade()
    var epoch = 1
    func captureNativeNavigationTarget() -> NativeNavigationTarget? {
        .init(owner: .init(facade: facade), epoch: epoch)
    }
    func nativeNavigationTargetIsCurrent(_ viewer: NativeNavigationTarget) -> Bool { viewer.epoch == epoch }
    /* FIFO_SETTLEMENT */
}

@MainActor private final class Harness {
    let viewer = PlaybackMutationTarget(profile: 1, credential: 1, installation: 1)
    private var viewerAtHome: PlaybackMutationTarget?
    var eligibleViewer: PlaybackMutationTarget? {
        get { available() ? viewerAtHome : nil }
        set { viewerAtHome = newValue }
    }
    var pairing = false
    var lastActivity = UUID()
    var sheetAppeared = false
    var checks = 0
    var canOfferSyncSignIn = true
    func available() -> Bool { canOfferSyncSignIn }
    var covered = false
    var shellCovered = false
    var request: Int?
    var presenter: Harness { self }
    var playback: Harness { self }
    var playerActive = false
    var switchOnPresentationCheck = false
    var noOtherPresentation: Bool {
        // An acknowledged A -> B -> A switch can preserve the displayed profile ID.
        checks += 1
        if switchOnPresentationCheck { CoreBridge.shared.epoch += 1 }
        return !covered
    }
    private var pendingSignIn: Request?
    private var signInSheet: Request?
    var presentingNotice = false
    var reservesShell = false
    var noticeAnswered = false
    var launchReady = true
    var selection = 0
    var showSeedingNag = false
    var showReconnectNotice: Bool { reservesShell }
    var sync: Harness { self }
    var updates: Harness { self }
    var updateAvailable = false
    var offers = 0
    func presentAvailableIfNeeded(force: Bool) { if updateAvailable { offers += 1 } }
    func dismissSyncSignInNotice() { noticeAnswered = true }
    /* REQUEST */
    /* QUIET */
    /* INPUT */
    /* WAIT */
    /* RETIRE */
    /* QUEUE */
    /* PRESENT */
    /* BEGIN_PAIRING */
    /* YIELD_SCREEN */
    /* KEEP */
    /* ANSWER */
    /* FINISH */
    /* UPDATE */
    /* RETRY */

    func checkQuietHome() async {
        let timeout = Task {
            try await Task.sleep(for: .seconds(7))
            preconditionFailure("quiet Home wait did not finish")
        }
        defer { timeout.cancel() }
        eligibleViewer = viewer
        covered = true
        let first = QuietHome(viewer: viewer, input: lastActivity)
        let wait = Task { await waitForQuietHome(first) }
        try? await Task.sleep(for: .milliseconds(550))
        precondition(pendingSignIn == nil && checks == 0, "do not offer after one animation delay")
        interacted()
        let later = QuietHome(viewer: viewer, input: lastActivity)
        let began = ContinuousClock.now
        let next = Task { await waitForQuietHome(later) }
        await wait.value
        precondition(pendingSignIn == nil && checks == 0, "the press restarts the quiet window")
        let deadline = began.advanced(by: .seconds(6))
        while checks < 2 && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        precondition(checks >= 2 && pendingSignIn == nil && began.duration(to: .now) >= .seconds(3),
                     "check again if the picker is still dismissing")
        covered = false
        await next.value
        precondition(pendingSignIn?.viewer == viewer, "the same viewer can now see the offer")
        interacted()
        precondition(pendingSignIn == nil, "a press during settlement withdraws the pending request")
        print("PASS TV sign-in waits for quiet and dismissal, then honors fresh input")
    }

    func checkMergeDuringQuietHome() async {
        let core = CoreBridge.shared
        eligibleViewer = viewer
        let quiet = QuietHome(viewer: viewer, input: lastActivity)
        let wait = Task { await waitForQuietHome(quiet) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(6))
            preconditionFailure("quiet Home did not recover from a merge")
        }
        defer { timeout.cancel() }
        try? await Task.sleep(for: .milliseconds(500))
        let before = core.hiddenReads
        core.merging = true
        eligibleViewer = nil
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while core.hiddenReads < before + 2 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        precondition(pendingSignIn == nil && core.hiddenReads >= before + 2, "wait through the missing binding")
        core.merging = false
        eligibleViewer = viewer
        await wait.value
        precondition(pendingSignIn?.viewer == viewer && !reservesShell, "resume without another press")
        print("PASS TV sign-in merge over quiet deadline")
    }

    func checkRetirement() {
        for appeared in [false, true] {
            signInSheet = Request(viewer: viewer, owner: CoreBridge.shared.captureNativeNavigationTarget()!)
            sheetAppeared = appeared
            reservesShell = true
            presentingNotice = true
            retireSignIn()
            precondition(!presentingNotice && reservesShell == appeared && !noticeAnswered,
                         "only a sheet which appeared will receive onDismiss")
            if appeared { finishSignIn() }
            precondition(!reservesShell && !sheetAppeared && signInSheet == nil)
        }
        print("PASS TV sign-in handles a link arriving before the sheet appears")
    }

    func run(_ scenario: String) async {
        let core = CoreBridge.shared
        let owner = core.captureNativeNavigationTarget()!
        eligibleViewer = nil
        queueSignIn(for: viewer, owner: owner)
        guard let first = pendingSignIn else { preconditionFailure("lost notice during pending merge") }
        queueSignIn(for: viewer, owner: owner)
        precondition(pendingSignIn?.id == first.id && !reservesShell, "coalesce repeated presentations")
        let work = Task { await presentSignIn(first) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(4))
            preconditionFailure("sign-in held after leaving Home in \(scenario)")
        }
        defer { timeout.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while core.facade.waiting == nil && ContinuousClock.now < deadline { await Task.yield() }
        precondition(core.facade.waiting != nil, "a pending merge must defer presentation until settlement")
        precondition(!presentingNotice && !reservesShell, "do not open the notice before FIFO settlement")
        eligibleViewer = viewer
        switch scenario {
        case "another merge", "press in merge", "switch in merge", "owner in merge":
            core.merging = true
            eligibleViewer = nil
        case "profile": eligibleViewer = .init(profile: 2, credential: 1, installation: 1)
        case "credential": eligibleViewer = .init(profile: 1, credential: 2, installation: 1)
        case "installation": eligibleViewer = .init(profile: 1, credential: 1, installation: 2)
        case "profile switch back": core.epoch += 1
        case "locked": eligibleViewer = nil
        case "covered", "covered then cleared": covered = true
        case "switch at presentation": switchOnPresentationCheck = true
        case "left Home": canOfferSyncSignIn = false
        case "dismissed": pendingSignIn = nil
        case "cancelled": work.cancel()
        case "replaced":
            pendingSignIn = nil
            queueSignIn(for: viewer, owner: owner)
        case "same viewer", "system dismissal", "merge during QR", "changed during QR", "restricted during QR",
             "link during QR", "play during QR", "player during QR": break
        default: preconditionFailure()
        }
        let earlier = checks
        let hidden = core.hiddenReads
        core.facade.finish()
        if core.merging {
            while core.hiddenReads == hidden && ContinuousClock.now < deadline { await Task.yield() }
            precondition(core.hiddenReads > hidden && pendingSignIn?.id == first.id && !reservesShell,
                         "keep waiting when a new merge starts on settlement")
            if scenario == "press in merge" { interacted() }
            if scenario == "owner in merge" { core.epoch += 1 }
            core.merging = false
            eligibleViewer = scenario == "switch in merge"
                ? .init(profile: 2, credential: 1, installation: 1) : viewer
        }
        if covered {
            while checks == earlier && ContinuousClock.now < deadline { await Task.yield() }
            precondition(checks > earlier && !reservesShell && pendingSignIn?.id == first.id,
                         "a new modal during settlement keeps the notice waiting")
            if scenario == "covered then cleared" { covered = false }
            else { canOfferSyncSignIn = false }
        }
        await work.value
        if scenario == "replaced" {
            precondition(!reservesShell && !presentingNotice && pendingSignIn != nil && pendingSignIn?.id != first.id,
                         "an old completion cannot consume a later request")
            print("PASS TV sign-in replaced")
            return
        }
        let success = scenario == "same viewer" || scenario == "another merge" || scenario.hasSuffix("during QR")
            || scenario == "system dismissal" || scenario == "covered then cleared"
        precondition(reservesShell == success && presentingNotice == success && pendingSignIn == nil, scenario)
        if success {
            precondition(signInSheet?.viewer == viewer, "only the captured viewer can open sign-in")
            updateAvailable = true
            presentUpdateIfReady()
            precondition(offers == 0, "no concurrent update sheet")
            guard let sheet = signInSheet else { preconditionFailure("missing sheet owner") }
            precondition(!pairing, "a warning must not request a QR code")
            for _ in 0..<5 {
                canOfferSyncSignIn = false
                precondition(keepsSheet(sheet, eligible: viewer, blocked: false), "a preview cannot retire the notice")
                canOfferSyncSignIn = true
                precondition(keepsSheet(sheet, eligible: viewer, blocked: false))
            }
            for _ in 0..<2 {
                precondition(keepsSheet(sheet, eligible: nil, blocked: false), "a merge cannot retire the notice")
            }
            beginPairing(Request(viewer: viewer, owner: owner))
            precondition(!pairing, "an old button must not open pairing")
            if scenario != "same viewer" {
                beginPairing(sheet)
                precondition(pairing && signInSheet?.id == sheet.id && !noticeAnswered,
                             "Sign in again advances in the same sheet, with no dismissal")
                pairing = false
            }
            canOfferSyncSignIn = false
            precondition(keepsSheet(sheet, eligible: nil, blocked: false), "a pause or merge must not retire QR")
            canOfferSyncSignIn = true
            answerSignIn(Request(viewer: viewer, owner: owner))
            precondition(!noticeAnswered && presentingNotice, "an old callback cannot answer this prompt")
            let answered = scenario == "same viewer" || scenario == "merge during QR"
            if scenario == "changed during QR" {
                let next = PlaybackMutationTarget(profile: 2, credential: 1, installation: 1)
                precondition(!keepsSheet(sheet, eligible: next, blocked: false))
                core.epoch += 1
                precondition(!keepsSheet(sheet, eligible: nil, blocked: false))
                beginPairing(sheet)
                answerSignIn(sheet)
                precondition(!pairing && !noticeAnswered, "never dismiss or sign in for a switched viewer")
            }
            if scenario == "restricted during QR" {
                precondition(!keepsSheet(sheet, eligible: viewer, blocked: true))
            }
            shellCovered = scenario == "link during QR"
            request = scenario == "play during QR" ? 1 : nil
            playerActive = scenario == "player during QR"
            if shellCovered || request != nil || playerActive {
                precondition(!keepsSheet(sheet, eligible: viewer, blocked: false), "yield QR to an incoming title or player")
                answerSignIn(sheet)
                precondition(!noticeAnswered, "an old sheet callback cannot answer while yielding to playback")
            }
            if answered {
                answerSignIn(sheet)
                precondition(noticeAnswered && !presentingNotice && reservesShell, "wait for onDismiss before updates")
            } else {
                presentingNotice = false
            }
            presentUpdateIfReady()
            precondition(offers == 0, "no update during the dismissal animation")
            finishSignIn()
            precondition(noticeAnswered == answered && !reservesShell && !pairing && signInSheet == nil,
                         "system dismissal and owner changes leave the notice unanswered")
            canOfferSyncSignIn = false
            retryUpdateAfterSignIn()
            precondition(offers == 0, "wait until Home is available after dismissal")
            canOfferSyncSignIn = true
            retryUpdateAfterSignIn()
            precondition(offers == 1, "offer the pending update when the notice closes")
        }
        print("PASS TV sign-in " + scenario)
    }
}

@main @MainActor private enum Tests {
    static func main() async {
        await Harness().checkMergeDuringQuietHome()
        await Harness().checkQuietHome()
        Harness().checkRetirement()
        for scenario in ["another merge", "press in merge", "switch in merge", "owner in merge",
                         "same viewer", "merge during QR", "system dismissal", "changed during QR",
                         "link during QR", "play during QR", "player during QR",
                         "restricted during QR", "profile", "credential", "installation", "profile switch back",
                         "locked", "covered", "covered then cleared", "left Home", "dismissed", "cancelled", "replaced", "switch at presentation"] {
            await Harness().run(scenario)
        }
    }
}
