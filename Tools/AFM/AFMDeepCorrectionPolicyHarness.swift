import Foundation

@main
struct AFMDeepCorrectionPolicyHarness {
    static var checkCount = 0
    static var failureCount = 0

    static func check(_ condition: Bool, _ label: String) {
        checkCount += 1
        if !condition {
            failureCount += 1
            print("FAIL: \(label)")
        }
    }

    static func consume(
        _ policy: AFMDeepCorrectionPolicy,
        token: UInt64,
        isInputting: Bool = true,
        sameClient: Bool = true,
        hasCommand: Bool = false,
        hasControl: Bool = false,
        hasOption: Bool = false
    ) -> Bool {
        policy.shouldConsumeDown(
            currentToken: token,
            isInputting: isInputting,
            sameClient: sameClient,
            hasCommand: hasCommand,
            hasControl: hasControl,
            hasOption: hasOption
        )
    }

    static func main() {
        // Initial state: nothing pending, Down is not consumed.
        var policy = AFMDeepCorrectionPolicy()
        check(policy.pendingToken == nil, "initial pendingToken is nil")
        check(!consume(policy, token: 7), "initial Down not consumed")

        // Start token 7: same-client, inputting, plain Down consumes.
        policy.start(token: 7)
        check(policy.pendingToken == 7, "start(7) sets pendingToken")
        check(consume(policy, token: 7), "token 7 plain Down consumed")

        // Repeated checks remain true and do not mutate pending state.
        for _ in 0..<3 {
            check(consume(policy, token: 7), "repeated check remains true")
        }
        check(policy.pendingToken == 7, "repeated checks leave pendingToken unchanged")

        // Shift is allowed (Shift+Down gesture); modifiers are not
        // represented by a flag in shouldConsumeDown, so plain and
        // Shift-only presses both consume.
        check(consume(policy, token: 7), "Shift+Down (no Cmd/Ctrl/Opt) consumed")

        // Rejections while token 7 is pending.
        check(!consume(policy, token: 6), "current token mismatch rejected")
        check(!consume(policy, token: 8), "future token mismatch rejected")
        check(!consume(policy, token: 7, isInputting: false), "not inputting rejected")
        check(!consume(policy, token: 7, sameClient: false), "different client rejected")
        check(!consume(policy, token: 7, hasCommand: true), "Command rejected")
        check(!consume(policy, token: 7, hasControl: true), "Control rejected")
        check(!consume(policy, token: 7, hasOption: true), "Option rejected")
        check(policy.pendingToken == 7, "rejections leave pendingToken unchanged")

        // Stale finish must not clear the current request.
        policy.finish(token: 6)
        check(policy.pendingToken == 7, "stale finish(6) does not clear token 7")
        check(consume(policy, token: 7), "token 7 still consumed after stale finish")

        // Newer request supersedes; stale finish of the older token
        // must not clear the newer one.
        policy.start(token: 8)
        check(policy.pendingToken == 8, "start(8) supersedes token 7")
        check(!consume(policy, token: 7), "superseded token 7 no longer consumed")
        check(consume(policy, token: 8), "token 8 consumed")
        policy.finish(token: 7)
        check(policy.pendingToken == 8, "stale finish(7) does not clear token 8")
        check(consume(policy, token: 8), "token 8 still consumed after stale finish(7)")

        // Matching finish clears.
        policy.finish(token: 8)
        check(policy.pendingToken == nil, "finish(8) clears pendingToken")
        check(!consume(policy, token: 8), "Down not consumed after finish")

        // Cancel clears.
        policy.start(token: 9)
        check(consume(policy, token: 9), "token 9 consumed before cancel")
        policy.cancel()
        check(policy.pendingToken == nil, "cancel clears pendingToken")
        check(!consume(policy, token: 9), "Down not consumed after cancel")

        // A new request works after cancel.
        policy.start(token: 10)
        check(policy.pendingToken == 10, "start(10) after cancel sets pendingToken")
        check(consume(policy, token: 10), "token 10 consumed after cancel")

        // Simulate 6 repeated Down presses with no cancellation:
        // every press is consumed and the request stays pending.
        var repeated = AFMDeepCorrectionPolicy()
        repeated.start(token: 42)
        for press in 1...6 {
            check(consume(repeated, token: 42), "repeated Down press \(press) of 6 consumed")
            check(repeated.pendingToken == 42, "pendingToken unchanged after press \(press)")
        }

        // Simulate typing / Enter / activate / deactivate using the
        // existing cancel semantics: the controller cancels the
        // pending request on those state changes, so afterwards Down
        // is no longer consumed. This tests only the pure policy.
        for (label, event) in [
            ("typing", { (p: inout AFMDeepCorrectionPolicy) in p.cancel() }),
            ("Enter", { (p: inout AFMDeepCorrectionPolicy) in p.cancel() }),
            ("activate", { (p: inout AFMDeepCorrectionPolicy) in p.cancel() }),
            ("deactivate", { (p: inout AFMDeepCorrectionPolicy) in p.cancel() }),
        ] {
            var simulated = AFMDeepCorrectionPolicy()
            simulated.start(token: 99)
            check(consume(simulated, token: 99), "\(label): consumed before state change")
            event(&simulated)
            check(simulated.pendingToken == nil, "\(label): cancel clears pendingToken")
            check(!consume(simulated, token: 99), "\(label): Down not consumed after cancel")
        }

        // Cancel with nothing pending is a harmless no-op.
        var idle = AFMDeepCorrectionPolicy()
        idle.cancel()
        check(idle.pendingToken == nil, "cancel on idle policy is no-op")
        idle.finish(token: 1)
        check(idle.pendingToken == nil, "finish on idle policy is no-op")

        if failureCount == 0 {
            print("PASS: \(checkCount) checks")
        } else {
            print("FAIL: \(failureCount) of \(checkCount) checks failed")
            exit(1)
        }
    }
}
