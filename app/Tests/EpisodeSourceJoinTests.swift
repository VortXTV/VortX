import Foundation

@main
struct EpisodeSourceJoinTests {
    @MainActor final class Owner {
        var active = true
        var calls = 0
    }

    @MainActor static func main() async {
        let owner = Owner()
        let now = ProcessInfo.processInfo.systemUptime
        @MainActor func make(_ deadline: TimeInterval = .infinity) -> EpisodeSourceJoin {
            EpisodeSourceJoin(episodeID: "s1e2", generation: 7, sourceDeadline: deadline) { owner.active }
        }
        @MainActor func join(_ flight: EpisodeSourceJoin, _ id: String = "s1e2", _ generation: Int = 7,
                  start: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            flight.join(episodeID: id, generation: generation, startedAt: start, admissionDeadline: start + 10) {
                owner.calls += 1
            }
        }
        @MainActor func settle(_ flight: EpisodeSourceJoin) async {
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while flight.isWaiting && ProcessInfo.processInfo.systemUptime < deadline {
                try? await Task.sleep(for: .milliseconds(2))
            }
            precondition(!flight.isWaiting)
        }

        precondition(EpisodeSourceJoin.cutoff(startedAt: 1, sourceDeadline: 10, admissionDeadline: 9) == 1.35)
        precondition(EpisodeSourceJoin.cutoff(startedAt: 1, sourceDeadline: 1.1, admissionDeadline: 9) == 1.1)
        precondition(EpisodeSourceJoin.cutoff(startedAt: 1, sourceDeadline: 10, admissionDeadline: 1.2) == 1.2)
        let promoted = make()
        precondition(join(promoted))
        var picked = false
        precondition(promoted.join(episodeID: "s1e2", generation: 7, startedAt: now,
                                    admissionDeadline: now + 5, replaceWaiting: true) { picked = true })
        precondition(join(promoted), "a late EOF may join, but never overwrite an explicit pick")
        promoted.finish()
        await settle(promoted)
        precondition(picked && owner.calls == 0 && !promoted.isWaiting)
        let ready = make()
        ready.finish()
        precondition(!join(ready) && !join(make(now - 1)) && !join(make(), start: now - 1))

        let source = make()
        precondition(!join(source, "s1e3") && !join(source, "s1e2", 8))
        precondition(join(source) && source.isWaiting)
        precondition(source.join(episodeID: "s1e2", generation: 7, startedAt: now, admissionDeadline: now + 30) {
            preconditionFailure("a second press replaced the original advance")
        })
        source.finish()
        source.finish()
        await settle(source)
        precondition(owner.calls == 1 && !join(source))

        let cancelled = make()
        precondition(join(cancelled))
        cancelled.finish()
        cancelled.cancel() // view removed after publication, before the scheduled handoff
        let retired = make()
        precondition(join(retired))
        owner.active = false
        retired.finish()
        await settle(retired)
        precondition(owner.calls == 1 && !join(make()))
        owner.active = true

        let credits = make()
        precondition(credits.withdraw() == nil)
        precondition(join(credits) && credits.withdraw() == "s1e2")
        precondition(!credits.isWaiting && join(credits)) // Play Next can still be chosen.
        credits.finish()
        precondition(credits.withdraw() == "s1e2") // Interruption just after publication.
        let replaced = make()
        precondition(join(replaced))
        owner.active = false
        precondition(replaced.withdraw() == nil && !replaced.isWaiting)
        owner.active = true

        let slow = make(ProcessInfo.processInfo.systemUptime + 0.05)
        precondition(join(slow))
        await settle(slow)
        slow.finish() // original source producer completed after cold admission
        precondition(owner.calls == 2 && !join(slow))
        // A pending Next has exactly one delivery path, even if the player
        // withdraws the press or changes owner while the lookup completes.
        for action in ["withdraw", "replace", "retire", "deliver"] {
            let flight = make()
            let calls = owner.calls
            precondition(join(flight))
            switch action {
            case "withdraw": precondition(flight.withdraw() == "s1e2")
            case "replace": flight.cancel()
            default:
                owner.active = action != "retire"
                flight.finish()
                await settle(flight)
                owner.active = true
            }
            precondition(!flight.isWaiting)
            precondition(owner.calls == calls + (action == "deliver" ? 1 : 0))
            flight.cancel()
        }
        print("PASS bounded episode source join, reentry, cancellation, owner change and timeout")
    }
}
