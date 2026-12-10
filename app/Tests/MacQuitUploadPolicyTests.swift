import Foundation

// Compiled with the production MacQuitUploadPolicy.swift. Only time is a fixture.
@main
struct MacQuitUploadPolicyTests {
    typealias Policy = MacQuitUploadPolicy
    typealias Gate = MacQuitUploadPolicy.Gate

    static func main() {
        uploadIsDueOnlyForHeldOrPendingWork()
        withoutAnUploadTheServerAloneDecides()
        aDueUploadHoldsTheReplyUntilItFinishes()
        theBoundReleasesAStuckUpload()
        aFailedServerStopCancelsTheQuitAtOnce()
        theReplyIsGivenOnce()
        quittingNeverWaitsPastTheBound()
        print("PASS quitting uploads held or pending progress, for at most the bound, and only the server result decides the reply")
    }

    static func uploadIsDueOnlyForHeldOrPendingWork() {
        precondition(Policy.uploadBound == 3)
        precondition(!Policy.uploadIsDue(signedIn: true, pendingPush: false, playbackHeld: false), "nothing to upload: quit as before")
        precondition(Policy.uploadIsDue(signedIn: true, pendingPush: true, playbackHeld: false), "a paused or closed player left progress pending")
        precondition(Policy.uploadIsDue(signedIn: true, pendingPush: false, playbackHeld: true), "a playing player holds progress the queue has not seen")
        precondition(Policy.uploadIsDue(signedIn: true, pendingPush: true, playbackHeld: true))
        for pending in [false, true] {
            for held in [false, true] {
                precondition(!Policy.uploadIsDue(signedIn: false, pendingPush: pending, playbackHeld: held), "signed out: no account to upload to")
            }
        }
    }

    static func withoutAnUploadTheServerAloneDecides() {
        var gate = Gate(uploadDue: false)
        precondition(!gate.awaitsUpload)
        precondition(gate.serverDidStop(true) == true)
        var refused = Gate(uploadDue: false)
        precondition(refused.serverDidStop(false) == false)
    }

    static func aDueUploadHoldsTheReplyUntilItFinishes() {
        var gate = Gate(uploadDue: true)
        precondition(gate.awaitsUpload)
        precondition(gate.serverDidStop(true) == nil, "the server stopped first: the upload may still use its bound")
        precondition(gate.uploadDidSettle() == true)
        // The other order: a fast (or offline, refused) upload never replies before the server result.
        var early = Gate(uploadDue: true)
        precondition(early.uploadDidSettle() == nil)
        precondition(!early.awaitsUpload)
        precondition(early.serverDidStop(true) == true)
    }

    static func theBoundReleasesAStuckUpload() {
        var gate = Gate(uploadDue: true)
        precondition(gate.serverDidStop(true) == nil)
        // The bound passing and the upload finishing are the same event to the gate.
        precondition(gate.uploadDidSettle() == true, "the bound replies even though the upload never finished")
        precondition(gate.uploadDidSettle() == nil, "the late upload completion changes nothing")
    }

    static func aFailedServerStopCancelsTheQuitAtOnce() {
        var gate = Gate(uploadDue: true)
        precondition(gate.serverDidStop(false) == false, "a cancelled quit does not wait for the upload")
        precondition(gate.uploadDidSettle() == nil)
    }

    static func theReplyIsGivenOnce() {
        var gate = Gate(uploadDue: true)
        precondition(gate.uploadDidSettle() == nil)
        precondition(gate.serverDidStop(true) == true)
        precondition(gate.serverDidStop(true) == nil && gate.serverDidStop(false) == nil && gate.uploadDidSettle() == nil)
    }

    /// The delegate's events in time order: the server result, the upload finishing (nil: never, as when a
    /// request hangs) and, only when an upload was due, the bound. Returns when the reply is given.
    static func replyTime(uploadDue: Bool, serverStopsAt: TimeInterval, uploadFinishesAt: TimeInterval?) -> TimeInterval? {
        var gate = Gate(uploadDue: uploadDue)
        var events: [(at: TimeInterval, server: Bool)] = [(serverStopsAt, true)]
        if gate.awaitsUpload {
            events.append((Policy.uploadBound, false))
            if let uploadFinishesAt { events.append((uploadFinishesAt, false)) }
        }
        var replies: [TimeInterval] = []
        for event in events.sorted(by: { $0.at < $1.at }) {
            let reply = event.server ? gate.serverDidStop(true) : gate.uploadDidSettle()
            if reply != nil { replies.append(event.at) }
        }
        precondition(replies.count <= 1, "AppKit must be answered once")
        return replies.first
    }

    static func quittingNeverWaitsPastTheBound() {
        let serverTimes: [TimeInterval] = [0.05, 0.4, 2.9, 3.0, 5.25]
        let uploadTimes: [TimeInterval?] = [0.01, 0.8, 2.99, 3.5, 20, nil]
        for server in serverTimes {
            precondition(replyTime(uploadDue: false, serverStopsAt: server, uploadFinishesAt: nil) == server,
                         "no upload due: exactly the existing quit")
            for upload in uploadTimes {
                let reply = replyTime(uploadDue: true, serverStopsAt: server, uploadFinishesAt: upload)
                let uploadSettles = min(upload ?? .infinity, Policy.uploadBound)
                precondition(reply == max(server, uploadSettles), "server \(server) upload \(String(describing: upload))")
                precondition(reply! <= max(server, Policy.uploadBound), "the upload never holds the quit past its bound")
            }
        }
    }
}
