// Standalone contribution receipt classification (run by scripts/test-source-index-contribution-receipt.sh).
//
// A 2xx acknowledgement is only a delivery receipt when it accepts the exact wire batch. A parsed receipt that
// says ok:false or rejected rows is the worker's answer, not a transient blip: retrying the identical batch in
// the same lifecycle can only be refused again. Only an unparseable or mismatched receipt stays retryable.

import Foundation

@main
enum SourceIndexContributionReceiptTests {
    nonisolated(unsafe) static var failures = 0

    static func expect(_ condition: Bool, _ name: String) {
        if condition { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
    }

    static func receipt(_ body: String, expected: Int = 3) -> SourceIndexContract.ContributionReceipt {
        SourceIndexContract.contributionReceipt(Data(body.utf8), expectedSourceCount: expected)
    }

    static func main() {
        expect(receipt(#"{"ok":true,"accepted":3,"rejected":0}"#) == .accepted,
               "an exact whole-batch acknowledgement is a delivery receipt")
        expect(receipt(#"{ "rejected" : 0, "accepted" : 3, "ok" : true }"#) == .accepted,
               "key order and JSON whitespace do not change an exact receipt")
        expect(receipt(#"{"ok":true,"accepted":1,"rejected":2}"#) == .refused(accepted: 1, rejected: 2),
               "a 2xx that rejected rows is a refusal with its counts, not a transient failure")
        expect(receipt(#"{"ok":false,"accepted":0,"rejected":0}"#) == .refused(accepted: 0, rejected: 0),
               "ok:false is a refusal with its counts")
        expect(receipt(#"{"ok":false,"accepted":0,"rejected":3}"#) == .refused(accepted: 0, rejected: 3),
               "a whole-batch rejection is a refusal")
        expect(receipt(#"{"ok":true,"accepted":2,"rejected":0}"#) == .unrecognized,
               "an accepted-count mismatch without rejections stays unrecognized and retryable")
        expect(receipt("not json") == .unrecognized && receipt("") == .unrecognized,
               "an unparseable body stays unrecognized")
        expect(receipt(#"{"ok":true,"accepted":3,"rejected":0,"extra":1}"#) == .unrecognized,
               "an unknown key is never guessed into a receipt")
        expect(receipt(#"{"ok":true,"accepted":3,"rejected":0}"#, expected: 0) == .unrecognized,
               "an impossible expected count is never acknowledged")
        expect(SourceIndexContract.acknowledgesContribution(Data(#"{"ok":true,"accepted":3,"rejected":0}"#.utf8),
                                                            expectedSourceCount: 3)
               && !SourceIndexContract.acknowledgesContribution(Data(#"{"ok":true,"accepted":1,"rejected":2}"#.utf8),
                                                                expectedSourceCount: 3),
               "the delivery predicate accepts only the exact receipt")
        print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
