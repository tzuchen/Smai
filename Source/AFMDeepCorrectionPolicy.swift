/// Pure value type managing an explicit double-down / Shift+Down
/// whole-sentence correction request.
///
/// Ordinary typing remains immediate: this policy is consulted only for
/// the Down key while AI Bopomofo is enabled. The controller is
/// responsible for calling it only in that context, and for cancelling
/// it on existing state-change / activation / deactivation paths.
///
/// No app or system interactions, timers, asynchronous code, or logs.
struct AFMDeepCorrectionPolicy {
    /// Token identifying the currently pending deep-correction request,
    /// if any. `nil` means no request is pending.
    private(set) var pendingToken: UInt64?

    init() {
        pendingToken = nil
    }

    /// Marks a new deep-correction request as pending.
    ///
    /// Starting a newer request supersedes any older one: only the
    /// newest token can subsequently be finished or consumed.
    mutating func start(token: UInt64) {
        pendingToken = token
    }

    /// Clears any pending deep-correction request.
    mutating func cancel() {
        pendingToken = nil
    }

    /// Clears the pending request only if `token` matches it.
    ///
    /// A stale completion must not clear a newer pending request:
    /// completions can arrive out of order relative to new requests.
    /// If an older request finishes after a newer request has already
    /// started, unconditionally clearing `pendingToken` would discard
    /// the newer request's state and cause its Down key to be handled
    /// as ordinary navigation instead of being consumed for the
    /// pending whole-sentence correction. Matching by token ensures
    /// only the completion belonging to the current request clears it.
    mutating func finish(token: UInt64) {
        guard pendingToken == token else { return }
        pendingToken = nil
    }

    /// Whether a Down key press should be consumed for the pending
    /// deep-correction request.
    ///
    /// Returns `true` only when:
    /// - a request is pending and `currentToken` matches it,
    /// - a composition is in progress (`isInputting`),
    /// - the event belongs to the same client (`sameClient`), and
    /// - no Command, Control, or Option modifier is held.
    ///
    /// Shift is intentionally allowed: Shift+Down is one of the
    /// explicit whole-sentence request gestures. Normal keys and
    /// Enter are unaffected because the controller calls this policy
    /// only for the Down key.
    func shouldConsumeDown(
        currentToken: UInt64,
        isInputting: Bool,
        sameClient: Bool,
        hasCommand: Bool,
        hasControl: Bool,
        hasOption: Bool
    ) -> Bool {
        guard let pendingToken, pendingToken == currentToken else {
            return false
        }
        guard isInputting, sameClient else {
            return false
        }
        guard !hasCommand, !hasControl, !hasOption else {
            return false
        }
        return true
    }
}
