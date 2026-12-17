import Foundation

/// In-memory wire. Held responses ignore cancellation to test the actual publication fence.
@MainActor
private final class Fixture {
    let base = "https://cloud.invalid:8443/team"
    let token = String(repeating: "p", count: 64)
    let flow = String(repeating: "f", count: 64)
    var clock = ContinuousClock.now
    var admitted = true
    var waits = 0
    var calls: [URLRequest] = []
    var replies: [(Int, String)] = []
    var hold: Int?
    var held: CheckedContinuation<Void, Never>?
    var replacedURL: URL?

    var login: String { base + "/login/v2/flow/" + flow }
    var initial: String {
        #"{"login":"\#(login)","poll":{"token":"\#(token)","endpoint":"\#(base)/index.php/login/v2/poll"}}"#
    }
    var grant: String {
        #"{"loginName":"viewer@invalid","server":"\#(base)/","appPassword":"fixture-only"}"#
    }
    let identity = #"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"uid"}}}"#
    var ok: [(Int, String)] { [(200, initial), (200, grant), (200, identity)] }

    func session(_ access: NextcloudTVAccess? = nil) -> NextcloudTVSession {
        NextcloudTVSession(admitted: { self.admitted }, access: access, send: { request, _ in
            await self.respond(request)
        }, now: { self.clock }, pause: { self.waits += 1 })
    }

    func respond(_ request: URLRequest) async -> NextcloudTVSession.Reply {
        calls.append(request)
        precondition(!replies.isEmpty, "Unexpected additional request")
        let (status, text) = replies.removeFirst()
        if calls.count == hold { await withCheckedContinuation { held = $0 } }
        return .init(url: replacedURL ?? request.url!, status: status, data: Data(text.utf8))
    }

    func waitForRequest() async {
        for _ in 0..<10_000 {
            if held != nil { return }
            await Task.yield()
        }
        fatalError("Expected a held request")
    }
}

/// The production certified-store implementation with a memory-only backend. No test touches a device account.
private final class LocalAccess {
    private var slots: [String: String] = [:]
    var failWrites = false
    var keys: [String] { Array(slots.keys) }
    lazy var storage = KeychainFailureClosedStore(
        readSecure: { [unowned self] key in self.slots[key].map(CredentialDurableReadResult.value) ?? .missing },
        writeSecure: { [unowned self] value, key in
            guard !self.failWrites else { return .failure }
            self.slots[key] = value
            return .success
        },
        invalidationAccount: { "marker." + $0 }, invalidationSentinel: "invalid",
        isLegacyInvalidated: { _ in false }, clearLegacyInvalidated: { _ in },
        purgeAllLegacy: {}, purgeLegacy: { _ in }
    )

    @MainActor func access(_ fixture: Fixture, account: UUID, profile: UUID) -> NextcloudTVAccess {
        NextcloudTVAccess(account: account, profile: profile, owns: { fixture.admitted },
                          read: storage.confirmedRead, replace: storage.compareAndSetConfirmed)
    }
}

@main @MainActor
enum NextcloudTVLoginTests {
    static func main() async {
        var count = 0
        func check(_ value: Bool, _ message: String) {
            precondition(value, message)
            count += 1
        }
        let config = NextcloudTVWire.configuration()
        check(config.urlCredentialStorage == nil && config.httpCookieStorage == nil && !config.httpShouldSetCookies
              && config.urlCache == nil && config.timeoutIntervalForResource == 15, "No ambient credentials, state or endless response")
        check(NextcloudTVWire.challenge(NSURLAuthenticationMethodHTTPBasic).0 == .cancelAuthenticationChallenge
              && NextcloudTVWire.challenge(NSURLAuthenticationMethodServerTrust).0 == .performDefaultHandling, "TLS only")
        for address in ["http://cloud.invalid", "https://u:p@cloud.invalid", "https://cloud.invalid/../next",
                        "https://cloud.invalid/next%2fadmin", "https://cloud.invalid?token=x", "https://cloud.invalid/#q",
                        "https://cloud.invalid//", "https://cloud.invalid:70000", "https://cloud.invalid/a//b"] {
            check(NextcloudTVSession.instance(address) == nil, "Reject ambiguous address")
        }

        let f = Fixture(), home = "/team/remote.php/dav/files/uid/"
        let listing = """
            <d:multistatus xmlns:d="DAV:">
            <d:response><d:href>\(home)My%20films/</d:href><d:collection/></d:response>
            <d:response><d:href>\(home)x.mp4</d:href></d:response>
            <d:response><d:href>\(home)%252e%252e/</d:href><d:collection/></d:response>
            <d:response><d:href>\(home)secret/?token=1</d:href><d:collection/></d:response>
            <d:response><d:href>https://other.invalid\(home)X/</d:href><d:collection/></d:response>
            <d:response><d:href>/team2/remote.php/dav/files/uid/X/</d:href><d:collection/></d:response>
            </d:multistatus>
            """
        let empty = "<d:multistatus xmlns:d=\"DAV:\"/>"
        f.replies = [(200, f.initial), (404, ""), (200, f.grant), (200, f.identity),
                     (207, listing), (207, empty), (207, empty), (401, "")]
        let browser = f.session()
        await browser.connect(f.base)?.value
        guard case .approved = browser.phase else { fatalError("Valid approval") }
        check(f.calls.count == 4 && f.waits == 1, "No DAV access before choosing a folder")
        check(!browser.canRemember && !browser.canRevoke, "Temporary adult sessions have no saved-owner controls")
        check(f.calls[0].url?.absoluteString == f.base + "/index.php/login/v2" && f.calls[0].httpMethod == "POST"
              && f.calls[0].httpBody == nil, "Anonymous initiation on the chosen instance")
        check(f.calls.prefix(3).allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil && !$0.httpShouldHandleCookies },
              "No account or Basic credentials on login or poll")
        check(f.calls[1].httpBody == Data("token=\(f.token)".utf8) && f.calls[1].httpMethod == "POST"
              && f.calls[1].url?.absoluteString == f.base + "/index.php/login/v2/poll", "Poll secret only in body")
        let expected = NetworkSharePolicy.authorization(username: "viewer@invalid", password: "fixture-only")
        check(f.calls[3].url?.absoluteString == f.base + "/ocs/v1.php/cloud/user"
              && f.calls[3].value(forHTTPHeaderField: "OCS-APIRequest") == "true"
              && f.calls[3].value(forHTTPHeaderField: "Authorization") == expected, "Resolve UID separately from email login")
        await browser.chooseFolder()?.value
        guard case .listing(let files) = browser.phase else { fatalError("DAV listing") }
        check(files.entries.count == 2 && files.choosing && !files.canGoUp, "Only safe direct children")
        check(f.calls[4].url?.absoluteString == f.base + "/remote.php/dav/files/uid/" && f.calls[4].httpMethod == "PROPFIND"
              && f.calls[4].value(forHTTPHeaderField: "Depth") == "1", "Exact authenticated home")
        check(browser.browse(.open(files.entries[1]), listing: files.id) == nil, "No implicit playback")
        await browser.browse(.open(files.entries[0]), listing: files.id)?.value
        guard case .listing(let folder) = browser.phase else { fatalError("Open folder") }
        check(browser.browse(.choose, listing: files.id) == nil && folder.canGoUp, "Old listing rejected")
        await browser.browse(.choose, listing: folder.id)?.value
        guard case .listing(let selected) = browser.phase else { fatalError("Choose folder") }
        check(!selected.choosing && selected.entries.isEmpty && browser.browse(.up, listing: selected.id) == nil
              && f.calls[6].url?.absoluteString == f.base + "/remote.php/dav/files/uid/My%20films/",
              "Fresh selected root, no parent re-entry")
        await browser.browse(.refresh, listing: selected.id)?.value
        guard case .failed = browser.phase else { fatalError("Revocation must forget grant") }
        check(browser.browse(.refresh, listing: selected.id) == nil && f.calls.count == 8, "Revoked listing cannot retry")
        for wrong in ["https://other.invalid/team", "https://cloud.invalid:8443/team2", "https://cloud.invalid/team",
                      f.base + "/../team", f.base + "?x=1"] {
            for leg in 0..<3 {
                let bad = Fixture()
                let challenge = bad.initial.replacingOccurrences(of: leg == 0 ? bad.login : bad.base + "/index.php",
                    with: leg == 0 ? wrong + "/login/v2/flow/" + bad.flow : wrong + "/index.php")
                bad.replies = leg == 2 ? [(200, bad.initial), (200, bad.grant.replacingOccurrences(of: bad.base, with: wrong))]
                    : [(200, challenge)]
                let session = bad.session()
                await session.connect(bad.base)?.value
                guard case .failed = session.phase else { fatalError("Wrong instance") }
                check(bad.calls.count == (leg == 2 ? 2 : 1), "No dispatch against mismatched QR, poll or grant")
            }
        }
        for status in [301, 307, 401, 429, 500] {
            let bad = Fixture()
            bad.replies = [(200, bad.initial), (status, bad.grant)]
            let session = bad.session()
            await session.connect(bad.base)?.value
            guard case .failed = session.phase else { fatalError("Only 404 can continue polling") }
            check(bad.calls.count == 2 && bad.waits == 0, "Poll refusal is terminal")
        }
        for mode in 0..<7 {
            let bad = Fixture()
            bad.replies = bad.ok
            if mode == 0 { bad.replacedURL = URL(string: bad.base + "/moved") }
            if mode == 1 { bad.replies[0].1 = bad.initial.replacingOccurrences(of: bad.flow, with: bad.token) }
            if mode == 2 { bad.replies[0].1 = bad.initial + String(repeating: " ", count: 32_768) }
            if mode == 3 { bad.replies[2].1 = bad.identity.replacingOccurrences(of: "uid", with: "../other") }
            if mode == 4 { bad.replies[2].1 = bad.identity.replacingOccurrences(of: "100", with: "401") }
            if mode == 5 { bad.replies[2].1 = bad.identity.replacingOccurrences(of: "uid", with: "   ") }
            if mode == 6 { bad.replies[1].1 = bad.grant.replacingOccurrences(of: "viewer@invalid", with: "   ") }
            let session = bad.session()
            await session.connect(bad.base)?.value
            guard case .failed = session.phase else { fatalError("Reject untrusted payload") }
            check(session.chooseFolder() == nil, "No retained grant on malformed payload")
        }
        let denied = Fixture()
        denied.admitted = false
        check(denied.session().connect(denied.base) == nil && denied.calls.isEmpty, "No dispatch without a viewer")
        for mode in 0..<5 {
            let slow = Fixture()
            slow.hold = mode == 3 ? 4 : 2
            slow.replies = slow.ok + [(207, listing)]
            let session = slow.session()
            var task = session.connect(slow.base)
            if mode == 3 { await task?.value; task = session.chooseFolder() }
            await slow.waitForRequest()
            if mode != 3 {
                guard case .scan(let code) = session.phase else { fatalError("Missing QR") }
                check(code == slow.login && !code.contains(slow.token), "QR contains only provider login")
            }
            switch mode {
            case 0: session.retire()
            case 1: slow.clock = slow.clock.advanced(by: .seconds(300))
            case 2, 3: slow.admitted = false
            default: slow.admitted = false; session.checkLifetime(); slow.admitted = true
            }
            slow.held?.resume()
            await task?.value
            switch session.phase {
            case .expired where mode == 1, .retired where mode != 1: break
            default: fatalError("Stale or expired response was published")
            }
            check(slow.calls.count == slow.hold && session.chooseFolder() == nil, "No work after cancellation or viewer switch")
        }
        let expire = Fixture()
        expire.replies = expire.ok
        let session = expire.session()
        await session.connect(expire.base)?.value
        expire.clock = expire.clock.advanced(by: .seconds(900))
        session.checkLifetime()
        check(session.chooseFolder() == nil && expire.calls.count == 3, "Session has an absolute expiry")
        let owner = UUID(), adult = UUID()
        let cloud = Fixture(), secure = LocalAccess()
        let access = secure.access(cloud, account: owner, profile: adult)
        cloud.replies = cloud.ok
        let temporary = cloud.session(access)
        await temporary.connect(cloud.base)?.value
        check(temporary.canRemember && !temporary.remembered && secure.keys.isEmpty, "QR approval never persists by itself")
        temporary.retire()
        check(!temporary.remember() && secure.keys.isEmpty, "Close retires the pending save")
        cloud.replies = cloud.ok
        let first = cloud.session(access)
        await first.connect(cloud.base)?.value
        check(first.remember() && first.remembered && !first.canRemember, "Explicit secure save")
        check(secure.keys.count == 1 && !secure.keys[0].contains(owner.uuidString.lowercased()) &&
              !secure.keys[0].contains(adult.uuidString.lowercased()) && !secure.keys[0].contains("viewer") &&
              !secure.keys[0].contains("cloud.invalid"), "No identity or server in the secure slot label")
        first.retire()
        let other = cloud.session(secure.access(cloud, account: UUID(), profile: adult))
        let sibling = cloud.session(secure.access(cloud, account: owner, profile: UUID()))
        check(!other.remembered && !sibling.remembered && other.reconnect() == nil &&
              sibling.revoke() == nil && !sibling.forget(), "Separate profile and account slots")
        let restored = cloud.session(access)
        check(restored.remembered && cloud.calls.count == 6 && restored.connect(cloud.base) == nil,
              "Reopening neither reconnects nor overwrites a remembered grant")
        cloud.replies = [(200, cloud.identity), (207, listing)]
        await restored.reconnect()?.value
        guard case .approved = restored.phase else { fatalError("Revalidate identity on explicit reconnect") }
        check(cloud.calls.count == 7 && cloud.calls.last?.httpMethod == "GET" &&
              cloud.calls.last?.value(forHTTPHeaderField: "Authorization") == expected, "No new QR or automatic folder access")
        await restored.chooseFolder()?.value
        guard case .listing(let reopened) = restored.phase else { fatalError("Reconnect and browse") }
        check(reopened.choosing && !reopened.canGoUp, "Reopening does not persist a private directory")
        restored.retire()
        let old = cloud.session(access)
        let replacement = cloud.session(access)
        check(replacement.forget() && secure.keys.isEmpty && cloud.calls.count == 8, "Local forget is offline")
        cloud.replies = cloud.ok
        await replacement.connect(cloud.base)?.value
        check(replacement.remember(), "Re-approval after removal")
        check(!old.forget() && old.revoke() == nil && cloud.calls.count == 11 &&
              cloud.session(access).remembered, "An old screen cannot remove or revoke a replacement with identical credentials")
        let revoked = cloud.session(access)
        cloud.replies = [(200, #"{"ocs":{"meta":{"status":"ok","statuscode":200},"data":[]}}"#)]
        await revoked.revoke()?.value
        check(secure.keys.isEmpty && !revoked.remembered && revoked.notice == .revoked &&
              revoked.reconnect() == nil && revoked.chooseFolder() == nil, "Local and remote grant revoked")
        let request = cloud.calls.last!
        check(request.httpMethod == "DELETE" && request.url?.absoluteString == cloud.base + "/ocs/v2.php/core/apppassword" &&
              request.value(forHTTPHeaderField: "OCS-APIRequest") == "true" &&
              request.value(forHTTPHeaderField: "Authorization") == expected && request.httpBody == nil,
              "Revoke only this app password, at the original installation")
        for failure in [(500, ""), (200, "{}"), (200, #"{"ocs":{"meta":{"status":"failure","statuscode":200}}}"#)] {
            let mock = Fixture(), local = LocalAccess()
            mock.replies = mock.ok + [failure]
            let connected = mock.session(local.access(mock, account: owner, profile: adult))
            await connected.connect(mock.base)?.value
            check(connected.remember(), "Prepare revoke")
            await connected.revoke()?.value
            check(local.keys.isEmpty && connected.notice == .unconfirmed && connected.revoke() == nil &&
                  mock.calls.count == 4, "Remove locally before the one attempt, never claim an unconfirmed revoke")
        }
        for mode in 0..<7 {
            let mock = Fixture(), local = LocalAccess()
            let ownerSlot = local.access(mock, account: owner, profile: adult)
            mock.replies = mock.ok
            let connected = mock.session(ownerSlot)
            await connected.connect(mock.base)?.value
            check(connected.remember(), "Prepare stored grant")
            connected.retire()
            let opened = mock.session(ownerSlot)
            switch mode {
            case 0:
                mock.admitted = false
                check(opened.reconnect() == nil && opened.revoke() == nil && !opened.forget() &&
                      !local.keys.isEmpty && mock.calls.count == 3, "No storage change or request under a retired viewer")
            case 1, 2:
                mock.hold = 4
                mock.replies = [(200, mock.identity)]
                let pending = mode == 1 ? opened.reconnect() : opened.revoke()
                await mock.waitForRequest()
                if mode == 2 { check(local.keys.isEmpty, "Local revoke precedes the provider call") }
                mock.admitted = false
                opened.checkLifetime()
                mock.admitted = true
                mock.held?.resume()
                await pending?.value
                guard case .retired = opened.phase else { fatalError("Late provider response after switch back") }
                check(opened.chooseFolder() == nil && opened.notice == nil && mock.calls.count == 4, "No late restore or success")
            case 3, 4:
                mock.replies = mode == 3 ? [(401, "")] : [(200, mock.identity.replacingOccurrences(of: "uid", with: "other"))]
                await opened.reconnect()?.value
                check(local.keys.isEmpty && opened.reconnect() == nil && opened.chooseFolder() == nil &&
                      mock.calls.count == 4, "Denied or changed identity must never gain DAV access")
            case 5:
                local.failWrites = true
                check(opened.revoke() == nil && !local.keys.isEmpty && mock.calls.count == 3 &&
                      opened.notice == .storage, "An uncertain local removal cannot report success or dispatch")
            default:
                mock.hold = 4
                mock.replies = [(200, mock.identity)]
                let pending = opened.reconnect()
                await mock.waitForRequest()
                check(mock.session(ownerSlot).forget(), "Revoke pending access from another screen")
                mock.held?.resume()
                await pending?.value
                check(opened.chooseFolder() == nil && local.keys.isEmpty && mock.calls.count == 4,
                      "In-flight responses cannot restore removed access")
            }
        }
        for deniedDAV in [true, false] {
            let mock = Fixture(), local = LocalAccess()
            let ownerSlot = local.access(mock, account: owner, profile: adult)
            let connected = mock.session(ownerSlot)
            mock.replies = mock.ok
            await connected.connect(mock.base)?.value
            check(connected.remember(), "Set up explicit authenticated denial")
            if deniedDAV {
                mock.replies = [(403, "")]
                await connected.chooseFolder()?.value
            } else {
                connected.retire()
                mock.replies = [(200, #"{"ocs":{"meta":{"status":"failure","statuscode":401},"data":[]}}"#)]
                await mock.session(ownerSlot).reconnect()?.value
            }
            check(local.keys.isEmpty && !mock.session(ownerSlot).remembered && mock.calls.count == 4,
                  "Both HTTP and nested OCS authentication denials invalidate the saved grant")
        }
        // Two independently approved screens may receive the same provider app password.
        // Replacement before dispatch, including save then forget, must retire the stale DELETE.
        for mode in 0..<5 {
            let mock = Fixture(), local = LocalAccess()
            let firstSlot = local.access(mock, account: owner, profile: adult)
            let secondSlot = local.access(mock, account: owner, profile: adult)
            let earlier = mock.session(firstSlot), later = mock.session(secondSlot)
            mock.replies = mock.ok + mock.ok + [(200, #"{"ocs":{"meta":{"status":"ok","statuscode":200},"data":[]}}"#)]
            await earlier.connect(mock.base)?.value
            await later.connect(mock.base)?.value
            check(earlier.canRemember && later.canRemember, "Two approvals with separate owner screens")
            if mode == 0 { check(earlier.remember(), "Remember the first approval") }
            if mode == 4 {
                mock.hold = 7
                let pending = earlier.revoke()
                await mock.waitForRequest()
                check(!later.remember() && local.keys.isEmpty, "Do not save during an in-flight DELETE")
                mock.held?.resume()
                await pending?.value
                check(earlier.notice == .revoked && local.keys.isEmpty, "Held DELETE can finish for the original owner")
                check(!later.remember() && later.revoke() == nil, "A revoked temporary approval cannot be saved or revoked again")
                continue
            }
            var pending = mode <= 1 ? earlier.revoke() : nil
            check(later.remember(), "Replace from the second screen before dispatch")
            if mode == 3 { check(later.forget(), "The slot is empty again, with a new revision") }
            if mode >= 2 { pending = earlier.revoke() }
            await pending?.value
            check(mock.calls.allSatisfy { $0.httpMethod != "DELETE" } && earlier.notice != .revoked &&
                  mock.session(secondSlot).remembered == (mode != 3), "No stale provider mutation or success")
        }
        let expiredSave = Fixture(), offline = LocalAccess()
        let unavailable = expiredSave.session(offline.access(expiredSave, account: owner, profile: adult))
        expiredSave.replies = expiredSave.ok
        await unavailable.connect(expiredSave.base)?.value
        expiredSave.clock = expiredSave.clock.advanced(by: .seconds(900))
        check(!unavailable.remember() && unavailable.revoke() == nil && offline.keys.isEmpty,
              "Do not persist or revive expired temporary grant")
        let resume = Fixture(), durable = LocalAccess()
        let saved = resume.session(durable.access(resume, account: owner, profile: adult))
        resume.replies = resume.ok + [(500, ""), (200, resume.identity)]
        await saved.connect(resume.base)?.value
        check(saved.remember(), "Prepare explicit retry")
        resume.clock = resume.clock.advanced(by: .seconds(900))
        saved.checkLifetime()
        await saved.reconnect()?.value
        check(saved.remembered && resume.calls.count == 4 && saved.chooseFolder() == nil, "Offline does not impersonate revocation")
        await saved.reconnect()?.value
        guard case .approved = saved.phase else { fatalError("Manual retry after a transient error") }
        check(saved.forget() && saved.chooseFolder() == nil && resume.calls.count == 5, "Forget removes active and saved grants")
        print("PASS Nextcloud TV login, \(count) checks")
    }
}
