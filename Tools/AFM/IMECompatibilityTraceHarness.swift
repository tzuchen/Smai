import Foundation

@main
struct IMECompatibilityTraceHarness {
    static func main() {
        var passed = 0

        func check(_ condition: Bool) {
            if condition {
                passed += 1
            } else {
                exit(1)
            }
        }

        // Exact app classification.
        check(IMECompatibilityTrace.classify(bundleID: "com.meta.endo") == .muse)
        check(IMECompatibilityTrace.classify(bundleID: "com.apple.TextEdit") == .textedit)
        check(IMECompatibilityTrace.classify(bundleID: nil) == .unknown)
        check(IMECompatibilityTrace.classify(bundleID: "com.example.arbitrary") == .other)
        check(IMECompatibilityTrace.classify(bundleID: "com.meta.endo.evil") == .other)
        check(IMECompatibilityTrace.classify(bundleID: "") == .other)

        // Event raw values are exactly the fixed set and distinct.
        let eventRawValues = IMECompatibilityTrace.Event.allCases.map(\.rawValue)
        check(Set(eventRawValues).count == eventRawValues.count)
        check(Set(eventRawValues) == [
            "activate", "deactivate", "activateReturn", "deactivateReturn", "menuRequest", "menuReturn", "selectionChanged", "recognized", "keyDown",
            "flagsChanged", "handleResult", "stateTransition",
            "markedCall", "commitCall"
        ])

        // State raw values are exactly the fixed set and distinct.
        let stateRawValues = IMECompatibilityTrace.State.allCases.map(\.rawValue)
        check(Set(stateRawValues).count == stateRawValues.count)
        check(Set(stateRawValues) == ["empty", "inputting", "choosing", "committing", "other"])

        // AppKind raw values are exactly the fixed set and distinct.
        let appKindRawValues = IMECompatibilityTrace.AppKind.allCases.map(\.rawValue)
        check(Set(appKindRawValues).count == appKindRawValues.count)
        check(Set(appKindRawValues) == ["muse", "textedit", "other", "unknown"])

        // Sequential, opaque, unique session IDs.
        let first = IMECompatibilityTrace()
        let second = IMECompatibilityTrace()
        check(first.sessionID != second.sessionID)
        check(second.sessionID == first.sessionID + 1)

        print("PASS \(passed)")
    }
}
