import Foundation
import Darwin
import os

private enum CProbe {
    static let frees = OSAllocatedUnfairLock(initialState: 0)
    static let invoke: ProtectedNzbControl.Invoke = { control, controlCount, body, bodyCount in
        precondition(controlCount == 2 && control?[0] == 123 && control?[1] == 125)
        precondition(bodyCount == 3 && body?[0] == 1 && body?[1] == 0 && body?[2] == 255)
        return strdup("{}")
    }
    static let release: ProtectedNzbControl.Release = { pointer in
        frees.withLock { $0 += 1 }
        free(pointer)
    }
}

private final class Fixture: Sendable {
    enum Mode: Sendable, Equatable {
        case readerFlag(String, String?)
        case normal, unsupported, corruptLaunch, wrongEcho, duplicate, invalidPort, publicOutcomes,
             malformedAttach, malformedRetirement, pending, mismatchedTicket, invalidBody, badForget,
             unknownError, delayed, noReply, lostStart, staleBeforeSubmit, immediate, invalidSubmit, capacitySubmit, malformedRejection,
             invalidPoll, failedStop, failedBindStop, failedRetireStop, failedRemove, failedCancel, failedCompensation,
             overlappingCreates, lostStopReply, untrustedStopReply, lostAbandon
    }
    struct State {
        var calls: [String] = []
        var attached = 0
        var operation = ""
        var pollCount = 0
        var stopExecutions = 0
        var permitCancellation = false
        var abandonReply: Data?
        var worker = true
    }

    static let key = String(repeating: "a", count: 32)
    static let runtime = String(repeating: "b", count: 48)
    static let ticket = String(repeating: "c", count: 16)
    let mode: Mode
    let state = OSAllocatedUnfairLock(initialState: State())
    let current = OSAllocatedUnfairLock(initialState: true)
    let resume = DispatchSemaphore(value: 0)
    var calls: [String] { state.withLock { $0.calls } }

    init(_ mode: Mode = .normal) { self.mode = mode }

    func client() -> ProtectedNzbControl {
        ProtectedNzbControl(call: { [self] in answer($0, $1) })
    }

    func answer(_ envelope: Data, _ body: Data) -> Data? {
        let command = try! JSONSerialization.jsonObject(with: envelope) as! [String: Any]
        let op = command["op"] as! String
        state.withLock {
            $0.calls.append(op)
            $0.worker = $0.worker && !Thread.isMainThread
        }
        precondition(envelope.count <= 16_384 && body.count <= 2_097_152)
        precondition(op == "submit" || op == "lookup" || body.isEmpty)
        if op != "start" { precondition(command["runtime"] as? String == Self.runtime) }
        func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }
        if op == "start" {
            precondition(command["port"] as? Int == 0 && command["serverHome"] as? String == "fixture")
            let challenge = command["challenge"] as! String
            precondition(challenge.utf8.count == 64 && challenge.contains(where: { $0 != "0" }))
            if mode == .unsupported { return json(["kind": "error", "code": "unsupported"]) }
            if mode == .lostStart { return nil }
            if mode == .corruptLaunch { return Data([255]) }
            var outcomes: [String: Any] = [
                "version": 2, "scope": "ownerMemory", "postHash": "sha256-playable-first-segment-ids-v2",
                "deadIdentity": "sha256-playable-message-ids-v1", "hint": "deadHint",
                "missingCode": "missing_on_every_provider"
            ]
            if mode == .publicOutcomes { outcomes["lookup"] = "unexpected" }
            var caps: [String: Any] = [
                "version": 1, "raw": true, "multipartYenc": true, "checksumsRequired": true,
                "diskPreload": true, "segmentHealth": 1, "operationCancellation": true,
                "operationIdFormat": "uuid", "archives": ["rar4-store", "rar5-store", "7z-copy"],
                "selection": ["fileIdx": true, "fileMustInclude": true, "episode": true,
                              "fileIdxOrder": "nzb-media-or-archive-entry-order", "regexSyntax": "bare-or-js-ims"],
                "outcomes": outcomes
            ]
            if case let .readerFlag(key, value) = mode {
                caps[key] = value.map { try! JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) }
            }
            var response: [String: Any] = [
                "kind": "launched", "version": 1, "runtime": Self.runtime, "port": 4123,
                "challenge": mode == .wrongEcho ? String(repeating: "0", count: 64) : challenge,
                "operations": ["attach", "retire", "stop", "submit", "poll", "abandon", "cancel",
                               "remove", "lookup", "forgetMemory"], "capabilities": caps
            ]
            if mode == .invalidPort { response["port"] = true }
            let bytes = json(response)
            if mode == .duplicate { return Data(#"{"version":1,"#.utf8) + Data(bytes.dropFirst()) }
            return bytes
        }
        let previous = state.withLock { $0.attached }
        let id = String(format: "%016x", previous)
        if op == "attach" {
            precondition(command["expectedOwner"] as? String == (previous == 0 ? "0" : id))
            state.withLock { $0.attached += 1 }
            let malformed = mode == .malformedAttach || mode == .failedBindStop
            return json(["kind": "attached", "owner": malformed ? "bad" : String(format: "%016x", previous + 1)])
        }
        if op == "stop" {
            if mode == .lostStopReply || mode == .untrustedStopReply {
                let attempt = calls.filter { $0 == "stop" }.count
                if attempt == 1 {
                    state.withLock { $0.stopExecutions += 1 }
                    return nil
                }
                if mode == .untrustedStopReply {
                    switch attempt {
                    case 2: return json(["kind": "error", "code": "operation_mismatch"])
                    case 3: return json(["kind": "error", "code": "ticket_missing"])
                    case 4: return json(["kind": "error", "code": "fixtureDetail"])
                    case 5: return json(["kind": "error", "code": "retired", "extra": true])
                    case 6: return Data(#"{"kind":"error","code":"invalid","code":"retired"}"#.utf8)
                    default: break
                    }
                }
                return json(["kind": "error", "code": "retired"])
            }
            if [.failedStop, .failedBindStop, .failedRetireStop].contains(mode),
               calls.filter({ $0 == "stop" }).count == 1 { return nil }
            state.withLock { $0.stopExecutions += 1 }
            return json(["kind": "stopped"])
        }
        precondition(command["owner"] as? String == id)
        switch op {
        case "submit":
            precondition(command["route"] as? String == "saved")
            precondition(command["requestedBytes"] as? Int == 0 && command["freeBytes"] as? Int == 4_000)
            let create = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
            precondition(create["route"] == nil && create["owner"] == nil && create["runtime"] == nil)
            let operation = create["operationId"] as! String
            precondition(UUID(uuidString: operation) != nil)
            state.withLock { $0.operation = operation }
            if calls.filter({ $0 == "submit" }).count == 1 {
                switch mode {
                case .invalidSubmit: return json(["kind": "error", "code": "invalid"])
                case .capacitySubmit: return json(["kind": "error", "code": "capacity"])
                case .malformedRejection: return json(["kind": "error", "code": "invalid", "extra": true])
                default: break
                }
            }
            if mode == .immediate || mode == .overlappingCreates ||
                (mode == .lostAbandon && calls.filter({ $0 == "submit" }).count > 1) {
                return json(["kind": "reply", "status": 200, "body": ["key": Self.key]])
            }
            if mode == .noReply || (mode == .failedCompensation && calls.filter({ $0 == "submit" }).count == 1) {
                return nil
            }
            if mode == .unknownError { return json(["kind": "error", "code": "fixtureDetail"]) }
            if mode == .delayed { precondition(resume.wait(timeout: .now() + 3) == .success) }
            return json(["kind": "pending", "ticket": Self.ticket])
        case "poll":
            precondition(command["ticket"] as? String == Self.ticket)
            let count = state.withLock { $0.pollCount += 1; return $0.pollCount }
            if mode == .lostAbandon { return nil }
            if mode == .invalidPoll { return json(["kind": "error", "code": "invalid"]) }
            if mode == .mismatchedTicket {
                return json(["kind": "pending", "ticket": String(repeating: "d", count: 16)])
            }
            if mode == .pending || count == 1 { return json(["kind": "pending", "ticket": Self.ticket]) }
            if mode == .invalidBody { return json(["kind": "reply", "status": 200, "body": ["key": "bad"]]) }
            return json(["kind": "reply", "status": 200, "body": ["key": Self.key]])
        case "abandon":
            precondition(command["ticket"] as? String == Self.ticket)
            if mode == .lostAbandon {
                precondition(previous == 1, "old ticket reached a successor")
                return state.withLock { $0.abandonReply }
            }
            return json(["kind": "abandoned"])
        case "cancel", "remove":
            // Count a spurious pre-dispatch cancellation in the caller's assertion.
            let operation = state.withLock { $0.operation }
            if mode != .staleBeforeSubmit { precondition(command["operationId"] as? String == operation) }
            if op == "cancel" && mode == .overlappingCreates && !state.withLock({ $0.permitCancellation }) { return nil }
            if op == "cancel" && mode == .failedCompensation && calls.filter({ $0 == op }).count < 3 { return nil }
            if ((op == "remove" && mode == .failedRemove) || (op == "cancel" && mode == .failedCancel)),
               calls.filter({ $0 == op }).count == 1 { return nil }
            if op == "remove" { precondition(command["key"] as? String == Self.key) }
            return json(["kind": op == "remove" ? "removed" : "cancelled"])
        case "lookup":
            precondition(command["route"] as? String == "addon")
            return json(["kind": "reply", "status": 200, "body": ["links": [], "posts": []]])
        case "forgetMemory":
            return json(["kind": "forgotten", "scope": mode == .badForget ? "device" : "ownerMemory"])
        case "retire":
            let malformed = mode == .malformedRetirement || mode == .failedRetireStop
            return json(["kind": malformed ? "stopped" : "retired"])
        default: preconditionFailure("unexpected control")
        }
    }
}

@main
private enum ProtectedNzbControlTests {
    typealias Client = ProtectedNzbControl
    static let validBody = Data(#"{"servers":["synthetic"],"nzbUrls":["synthetic"]}"#.utf8)

    @MainActor static func reject(_ action: () async throws -> Void) async {
        do {
            try await action()
            preconditionFailure("expected refusal")
        } catch {
            precondition(!String(describing: error).contains("fixtureDetail"))
        }
    }

    static func create(_ client: Client, _ owner: Client.Owner, body: Data = validBody) async throws -> Client.Created {
        try await client.create(owner, route: .saved, request: body, requestedBytes: 0, freeBytes: 4_000,
                                isCurrent: { true })
    }

    @MainActor static func checkDeadlines() async throws {
        let f = Fixture(.pending)
        let c = f.client()
        let owner = try await c.start(home: "fixture", isCurrent: { true })
        let forged = Data(#"{"servers":["synthetic"],"nzbUrls":["synthetic"],"preparationBudgetMs":1}"#.utf8)
        await reject { _ = try await create(c, owner, body: forged) }
        do {
            _ = try await c.create(owner, route: .saved, request: validBody, requestedBytes: 0, freeBytes: 4_000,
                                   routeDeadline: .now.advanced(by: .microseconds(500)), isCurrent: { true })
            preconditionFailure("less than a millisecond cannot start work")
        } catch Client.Failure.expired {}
        precondition(f.calls == ["start", "attach"], "no expired submit or spurious cleanup")
        do {
            _ = try await c.create(owner, route: .saved, request: validBody, requestedBytes: 0, freeBytes: 4_000,
                                   routeDeadline: .now.advanced(by: .milliseconds(300)), isCurrent: { true })
            preconditionFailure("old launches still honour local expiration")
        } catch Client.Failure.expired {}
        precondition(f.calls.filter { $0 == "submit" }.count == 1 && f.calls.suffix(2) == ["abandon", "cancel"],
                     "a timed-out pending operation settles both ticket and operation")
        try await c.stop(owner)
        print("PASS caller budget rejected, expired submission withheld and timed-out ticket compensated")
    }

    @MainActor static func checkAdmission() async throws {
        let lost = Fixture(.lostStart)
        let unverified = lost.client()
        for _ in 0..<2 { await reject { _ = try await unverified.start(home: "fixture", isCurrent: { true }) } }
        precondition(lost.calls == ["start"])

        for mode in [Fixture.Mode.staleBeforeSubmit, .immediate] {
            let f = Fixture(mode)
            let c = f.client()
            let o = try await c.start(home: "fixture", isCurrent: { true })
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let staleAt = mode == .staleBeforeSubmit ? 2 : 3
            await reject {
                _ = try await c.create(o, route: .saved, request: validBody, requestedBytes: 0, freeBytes: 4_000,
                                       isCurrent: { checks.withLock { $0 += 1; return $0 < staleAt } })
            }
            precondition(checks.withLock { $0 } == staleAt)
            if mode == .staleBeforeSubmit {
                precondition(f.calls == ["start", "attach"], "no tombstone before native submission")
            } else {
                precondition(f.calls == ["start", "attach", "submit", "cancel"], "compensate a lost success")
            }
            try await c.stop(o)
        }
        for mode in [Fixture.Mode.invalidSubmit, .capacitySubmit] {
            let f = Fixture(mode)
            let c = f.client()
            let o = try await c.start(home: "fixture", isCurrent: { true })
            await reject { _ = try await create(c, o) }
            precondition(f.calls == ["start", "attach", "submit"], "a rejected admission has nothing to cancel")
            let first = f.state.withLock { $0.operation }
            let made = try await create(c, o)
            precondition(made.operation.uuidString.lowercased() != first && made.reply.status == 200)
            precondition(!f.calls.contains("cancel"))
            try await c.remove(o, operation: made.operation, key: Fixture.key)
            try await c.stop(o)
        }
    }

    @MainActor static func checkStop() async throws {
        let interrupted = Fixture()
        let client = interrupted.client()
        let bootstrap = try await client.start(home: "fixture", isCurrent: { true })
        try await client.retire(bootstrap)
        await reject { _ = try await client.attach(after: bootstrap, isCurrent: { false }) }
        precondition(interrupted.calls == ["start", "attach", "retire", "stop"],
                     "a superseded handover must still settle its verified runtime")
        try await client.retryFailedStop(ifPending: true)
        for mode in [Fixture.Mode.failedStop, .failedRetireStop] {
            let f = Fixture(mode)
            let c = f.client()
            let o = try await c.start(home: "fixture", isCurrent: { true })
            if mode == .failedStop { await reject { try await c.stop(o) } }
            else { await reject { try await c.retire(o) } }
            let before = f.calls
            precondition(before.last == "stop" && f.state.withLock { $0.stopExecutions } == 0)
            await reject { _ = try await c.attach(after: o, isCurrent: { true }) }
            await reject { _ = try await c.start(home: "fixture", isCurrent: { true }) }
            await reject { _ = try await create(c, o) }
            await reject { try await c.forgetMemory(o) }
            await reject { try await c.retire(o) }
            await reject { try await c.cancel(o, operation: UUID()) }
            precondition(f.calls == before)
            try await c.stop(o)
            await reject { try await c.stop(o) }
            precondition(f.calls == before + ["stop"] && f.state.withLock { $0.stopExecutions } == 1)
        }
        let failed = Fixture(.failedBindStop)
        let orphan = failed.client()
        await reject { try await orphan.retryFailedStop() }
        await reject { _ = try await orphan.start(home: "fixture", isCurrent: { true }) }
        precondition(failed.calls == ["start", "attach", "stop"])
        try await orphan.retryFailedStop()
        await reject { try await orphan.retryFailedStop() }
        precondition(failed.calls == ["start", "attach", "stop", "stop"])
        let live = Fixture()
        let running = live.client()
        let owner = try await running.start(home: "fixture", isCurrent: { true })
        await reject { try await running.retryFailedStop() }
        precondition(live.calls == ["start", "attach"])
        try await running.stop(owner)
        // No owner was delivered. Teardown can still stop the verified runtime.
        let abandoned = Fixture(.failedBindStop)
        await reject { _ = try await abandoned.client().start(home: "fixture", isCurrent: { true }) }
        for _ in 0..<200 {
            if abandoned.state.withLock({ $0.stopExecutions }) == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(abandoned.calls == ["start", "attach", "stop", "stop"])
        precondition(abandoned.state.withLock { $0.stopExecutions } == 1)
    }

    @MainActor static func checkAbandonCleanup() async throws {
        enum Finish { case acknowledged, missing, handover }
        for finish in [Finish.acknowledged, .missing, .handover] {
            let f = Fixture(.lostAbandon)
            let c = f.client()
            let old = try await c.start(home: "fixture", isCurrent: { true })
            await reject { _ = try await create(c, old) }
            precondition(f.calls.prefix(4) == ["start", "attach", "submit", "poll"])
            precondition(f.calls.dropFirst(4).sorted() == ["abandon", "abandon", "cancel"],
                         "a confirmed cancel does not release a native poll ticket")
            let live: Client.Owner
            if finish == .handover {
                try await c.retire(old)
                live = try await c.attach(after: old, isCurrent: { true })
                let before = f.calls
                await reject { _ = try await create(c, old) }
                precondition(f.calls == before)
            } else {
                live = old
                if finish == .missing {
                    for bad in [#"{"kind":"error","code":"ticket_missing","extra":1}"#,
                                #"{"kind":"error","code":"operation_mismatch"}"#,
                                #"{"kind":"error","code":"retired"}"#,
                                #"{"kind":"error","code":"invalid","code":"ticket_missing"}"#] {
                        f.state.withLock { $0.abandonReply = Data(bad.utf8) }
                        let count = f.calls.count
                        await reject { _ = try await create(c, old) }
                        let attempts = f.calls.dropFirst(count)
                        precondition(!attempts.isEmpty && attempts.allSatisfy { $0 == "abandon" })
                    }
                }
                let receipt = finish == .missing ? #"{"kind":"error","code":"ticket_missing"}"# : #"{"kind":"abandoned"}"#
                f.state.withLock { $0.abandonReply = Data(receipt.utf8) }
            }
            let before = f.calls
            let next = try await create(c, live)
            let expected = finish == .handover ? ["submit"] : ["abandon", "submit"]
            precondition(next.reply.status == 200 && f.calls == before + expected)
            precondition(f.calls.filter { $0 == "cancel" }.count == 1)
            try await c.remove(live, operation: next.operation, key: Fixture.key)
            try await c.stop(live)
        }
    }

    @MainActor static func checkLeaseCleanup() async throws {
        let ambiguous = Fixture(.failedCompensation)
        let client = ambiguous.client()
        let owner = try await client.start(home: "fixture", isCurrent: { true })
        await reject { _ = try await create(client, owner) }
        precondition(ambiguous.calls == ["start", "attach", "submit", "cancel", "cancel"])
        let made = try await create(client, owner)
        precondition(ambiguous.calls == ["start", "attach", "submit", "cancel", "cancel", "cancel",
                                         "submit", "poll", "poll"])
        try await client.remove(owner, operation: made.operation, key: Fixture.key)
        try await client.stop(owner)

        for mode in [Fixture.Mode.failedRemove, .failedCancel] {
            let f = Fixture(mode)
            let c = f.client()
            let o = try await c.start(home: "fixture", isCurrent: { true })
            let made = try await create(c, o)
            func finish() async throws {
                if mode == .failedRemove { try await c.remove(o, operation: made.operation, key: Fixture.key) }
                else { try await c.cancel(o, operation: made.operation) }
            }
            await reject { try await finish() }
            try await finish()
            let op = mode == .failedRemove ? "remove" : "cancel"
            precondition(f.calls.suffix(2) == [op, op])
            try await c.retire(o)
            let fresh = try await c.attach(after: o, isCurrent: { true })
            let before = f.calls
            await reject { try await finish() }
            precondition(before == f.calls)
            try await c.stop(fresh)
        }
    }

    @MainActor static func checkLostStopReply() async throws {
        for mode in [Fixture.Mode.lostStopReply, .untrustedStopReply] {
            let f = Fixture(mode)
            let c = f.client()
            let owner = try await c.start(home: "fixture", isCurrent: { true })
            await reject { try await c.stop(owner) }
            precondition(f.state.withLock { $0.stopExecutions } == 1)
            if mode == .untrustedStopReply {
                for _ in 0..<5 {
                    await reject { try await c.retryFailedStop() }
                    let before = f.calls
                    await reject { _ = try await c.attach(after: owner, isCurrent: { true }) }
                    await reject { try await c.forgetMemory(owner) }
                    precondition(f.calls == before)
                }
                try await c.retryFailedStop()
            } else {
                try await c.stop(owner)
            }
            let expected = ["start", "attach"] + Array(repeating: "stop", count: mode == .lostStopReply ? 2 : 7)
            await reject { try await c.stop(owner) }
            await reject { try await c.retryFailedStop() }
            precondition(f.calls == expected && f.state.withLock { $0.stopExecutions } == 1)
        }
    }

    @MainActor static func checkImmediateHandover() async throws {
        enum Change: Sendable { case cancelBeforeSubmit, cancelDuringDelivery, replaceDuringDelivery }
        for change in [Change.cancelBeforeSubmit, .cancelDuringDelivery, .replaceDuringDelivery] {
            let f = Fixture(.immediate)
            let c = f.client()
            let o = try await c.start(home: "fixture", isCurrent: { true })
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let pauseAt = change == .cancelBeforeSubmit ? 2 : 3
            let task = Task.detached {
                try await c.create(o, route: .saved, request: validBody, requestedBytes: 0, freeBytes: 4_000, isCurrent: {
                    if checks.withLock({ $0 += 1; return $0 }) == pauseAt {
                        precondition(f.resume.wait(timeout: .now() + 5) == .success)
                    }
                    return true
                })
            }
            for _ in 0..<200 {
                if checks.withLock({ $0 }) == pauseAt { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(checks.withLock { $0 } == pauseAt)
            let live: Client.Owner
            if change == .replaceDuringDelivery {
                try await c.retire(o)
                live = try await c.attach(after: o, isCurrent: { true })
            } else {
                task.cancel()
                live = o
            }
            f.resume.signal()
            await reject { _ = try await task.value }
            switch change {
            case .cancelBeforeSubmit: precondition(f.calls == ["start", "attach"])
            case .cancelDuringDelivery: precondition(f.calls == ["start", "attach", "submit", "cancel"])
            case .replaceDuringDelivery: precondition(f.calls == ["start", "attach", "submit", "retire", "attach"])
            }
            try await c.forgetMemory(live)
            try await c.stop(live)
        }
    }

    // DispatchQueue can be a TaskExecutor on macOS 15.4. Pause only B's continuation,
    // leaving the native worker free to record A's lost cancellation acknowledgements.
    @available(macOS 15.4, *)
    @MainActor static func checkOverlappingCreates() async throws {
        for permit in [false, true] {
            let f = Fixture(.overlappingCreates)
            let c = f.client()
            let o = try await c.start(home: "fixture", isCurrent: { true })
            let firstChecks = OSAllocatedUnfairLock(initialState: 0)
            let first = Task.detached(executorPreference: DispatchQueue(label: "first-create")) {
                try await c.create(o, route: .saved, request: validBody, requestedBytes: 0, freeBytes: 4_000, isCurrent: {
                    if firstChecks.withLock({ $0 += 1; return $0 }) == 3 {
                        precondition(f.resume.wait(timeout: .now() + 5) == .success)
                        return false
                    }
                    return true
                })
            }
            for _ in 0..<200 {
                if firstChecks.withLock({ $0 }) == 3 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(firstChecks.withLock { $0 } == 3)
            let firstID = f.state.withLock { $0.operation }
            let queue = DispatchQueue(label: "second-create")
            let parked = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let secondChecks = OSAllocatedUnfairLock(initialState: 0)
            let second = Task.detached(executorPreference: queue) {
                try await c.create(o, route: .saved, request: validBody, requestedBytes: 0, freeBytes: 4_000, isCurrent: {
                    if secondChecks.withLock({ $0 += 1; return $0 }) == 1 {
                        queue.async {
                            parked.signal()
                            precondition(resume.wait(timeout: .now() + 5) == .success)
                        }
                        precondition(parked.wait(timeout: .now() + 5) == .success)
                        // B already holds the serial worker for payload preparation. A's
                        // cleanup gets the next turn before B can enqueue its submit.
                        f.resume.signal()
                    }
                    return true
                })
            }
            await reject { _ = try await first.value }
            let debt = ["start", "attach", "submit", "cancel", "cancel"]
            precondition(f.calls == debt && secondChecks.withLock { $0 } == 1)
            f.state.withLock { $0.permitCancellation = permit }
            resume.signal()
            let made: Client.Created
            if permit {
                made = try await second.value
            } else {
                await reject { _ = try await second.value }
                precondition(f.calls == debt + ["cancel"], "unacknowledged cleanup must prevent B's submit")
                f.state.withLock { $0.permitCancellation = true }
                made = try await create(c, o)
            }
            let expected = debt + (permit ? [] : ["cancel"]) + ["cancel", "submit"]
            precondition(f.calls == expected && made.operation.uuidString.lowercased() != firstID)
            try await c.remove(o, operation: made.operation, key: Fixture.key)
            try await c.stop(o)
        }
    }

    @MainActor static func checkReplacementDuringCreate() async throws {
        let f = Fixture(.pending)
        let c = f.client()
        let o = try await c.start(home: "fixture", isCurrent: { true })
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let task = Task.detached {
            try await c.create(o, route: .saved, request: validBody, requestedBytes: 0, freeBytes: 4_000, isCurrent: {
                if checks.withLock({ $0 += 1; return $0 }) == 3 {
                    // The submit has returned and the serial invoker is free for handover.
                    precondition(f.resume.wait(timeout: .now() + 3) == .success)
                }
                return true
            })
        }
        for _ in 0..<200 {
            if checks.withLock({ $0 }) == 3 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(checks.withLock { $0 } == 3)
        try await c.retire(o)
        let next = try await c.attach(after: o, isCurrent: { true })
        task.cancel()
        f.resume.signal()
        await reject { _ = try await task.value }
        precondition(f.calls == ["start", "attach", "submit", "retire", "attach"])
        try await c.forgetMemory(next)
        try await c.stop(next)
    }

    @MainActor static func main() async throws {
        try await checkDeadlines()
        let bridge = Client.bridge(CProbe.invoke, release: CProbe.release)
        precondition(bridge(Data("{}".utf8), Data([1, 0, 255])) == Data("{}".utf8))
        precondition(CProbe.frees.withLock { $0 } == 1)
        await reject { _ = try await Client(call: nil).start(home: "fixture", isCurrent: { true }) }

        for key in ["checksumsRequired", "multipartYenc"] {
            for value in [nil, "false", "1", #""true""#] as [String?] {
                let fixture = Fixture(.readerFlag(key, value))
                do {
                    _ = try await fixture.client().start(home: "fixture", isCurrent: { true })
                    preconditionFailure("Accepted invalid \(key)")
                } catch Client.Failure.invalid {}
                precondition(fixture.calls == ["start"])
            }
        }

        for mode in [Fixture.Mode.unsupported, .corruptLaunch, .wrongEcho, .duplicate, .invalidPort, .publicOutcomes, .malformedAttach] {
            let fixture = Fixture(mode)
            await reject { _ = try await fixture.client().start(home: "fixture", isCurrent: { true }) }
            precondition(fixture.calls == (mode == .malformedAttach ? ["start", "attach", "stop"] : ["start"]))
        }

        let fixture = Fixture()
        let client = fixture.client()
        let owner = try await client.start(home: "fixture", isCurrent: { fixture.current.withLock { $0 } })
        precondition(owner.port == 4123)
        await reject { _ = try await client.start(home: "fixture", isCurrent: { true }) }
        let count = fixture.calls.count
        for bad in [Data(#"{"route":"saved"}"#.utf8), Data(#"{"servers":[],"servers":[]}"#.utf8),
                    Data(#"{"operationId":"supplied"}"#.utf8), Data(repeating: 32, count: 2_097_153)] {
            await reject { _ = try await create(client, owner, body: bad) }
        }
        precondition(fixture.calls.count == count)
        let result = try await create(client, owner)
        precondition(result.reply.status == 200 && fixture.state.withLock { $0.pollCount } == 2)
        try await client.remove(owner, operation: result.operation, key: Fixture.key)
        let lookup = try await client.lookup(owner, route: .addon, request: Data(#"{"nzbUrls":[],"postHashes":[]}"#.utf8))
        precondition(lookup.status == 200)
        try await client.forgetMemory(owner)
        fixture.current.withLock { $0 = false }
        await reject { _ = try await create(client, owner) }
        try await client.retire(owner)
        let replacement = try await client.attach(after: owner, isCurrent: { true })
        let before = fixture.calls
        await reject { try await client.cancel(owner, operation: result.operation) }
        await reject { try await client.stop(owner) }
        precondition(fixture.calls == before)
        try await client.stop(replacement)
        precondition(fixture.state.withLock { $0.worker })

        if #available(macOS 15.4, *) { try await checkOverlappingCreates() }
        try await checkImmediateHandover()
        try await checkLostStopReply()
        try await checkAdmission()
        try await checkStop()
        try await checkAbandonCleanup()
        try await checkLeaseCleanup()
        try await checkReplacementDuringCreate()

        for mode in [Fixture.Mode.mismatchedTicket, .invalidBody, .unknownError, .noReply, .malformedRejection,
                     .invalidPoll, .badForget, .malformedRetirement] {
            let f = Fixture(mode)
            let c = f.client()
            let o = try await c.start(home: "fixture", isCurrent: { true })
            switch mode {
            case .badForget: await reject { try await c.forgetMemory(o) }
            case .malformedRetirement:
                await reject { try await c.retire(o) }
                precondition(f.calls.last == "stop")
                continue
            default:
                await reject { _ = try await create(c, o) }
                precondition(f.calls.filter { $0 == "cancel" }.count == 1)
                if mode == .invalidPoll { precondition(f.calls.suffix(2) == ["abandon", "cancel"]) }
            }
            try await c.stop(o)
        }

        for mode in [Fixture.Mode.delayed, .pending] {
            let f = Fixture(mode)
            let c = f.client()
            let o = try await c.start(home: "fixture", isCurrent: { true })
            let task = Task { try await create(c, o) }
            for _ in 0..<200 {
                if f.calls.contains(mode == .delayed ? "submit" : "poll") { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            task.cancel()
            f.resume.signal()
            await reject { _ = try await task.value }
            precondition(f.calls.suffix(2) == ["abandon", "cancel"])
            try await c.stop(o)
        }
        print("PASS protected native controls, strict receipts, owner retirement, cancellation and cleanup")
    }
}
