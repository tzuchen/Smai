import Foundation
import Cocoa
import Carbon
import os
import InputMethodKit

/// Privacy-safe, opt-in diagnostic helper for native macOS InputMethodKit
/// client compatibility.
///
/// Safety properties:
/// - Disabled by default via `UserDefaults.standard.bool(forKey: "IMECompatibilityTraceEnabled")`.
/// - Never writes to UserDefaults, the filesystem, or the network.
/// - Checks `IsSecureEventInputEnabled()` before querying an IMK client or logging.
/// - Never logs key codes, characters, text, lengths, clipboard contents,
///   selection ranges, raw payloads, frontmost-window information, or
///   arbitrary bundle identifiers.
/// - Only fixed event/state/app-kind strings and booleans are logged.
/// - Process-wide event count is bounded to 400.
public final class IMECompatibilityTrace {

    public enum Event: String, CaseIterable {
        case activate
        case deactivate
        case activateReturn
        case deactivateReturn
        case menuRequest
        case menuReturn
        case selectionChanged
        case recognized
        case keyDown
        case flagsChanged
        case handleResult
        case stateTransition
        case markedCall
        case commitCall
    }

    public enum State: String, CaseIterable {
        case empty
        case inputting
        case choosing
        case committing
        case other
    }

    /// Fixed, privacy-safe classification of an IMK client's bundle identifier.
    /// Arbitrary bundle identifiers are never emitted.
    public enum AppKind: String, CaseIterable {
        case muse
        case textedit
        case other
        case unknown
    }

    private static let defaultsKey = "IMECompatibilityTraceEnabled"
    private static let maxEvents = 400

    private static let lock = NSLock()
    private static var totalEvents = 0
    private static var nextSessionID = 0
    private static var selectionObserver: NSObjectProtocol?
    private var activeAppKind: AppKind = .unknown

    private static let logger = Logger(
        subsystem: "IMECompatibilityTrace",
        category: "compatibility"
    )

    /// Opaque, sequential per-controller session identifier.
    /// Contains no client, user, or application information.
    public let sessionID: Int

    public init() {
        Self.lock.lock()
        Self.nextSessionID += 1
        self.sessionID = Self.nextSessionID
        Self.lock.unlock()
    }

    // MARK: - Pure helpers

    /// Pure classification of a bundle identifier using fixed strings only.
    ///
    /// - Parameter bundleID: The bundle identifier to classify, or `nil`.
    /// - Returns: `.muse` for `com.meta.endo`, `.textedit` for
    ///   `com.apple.TextEdit`, `.unknown` for `nil`, and `.other` otherwise.
    public static func classify(bundleID: String?) -> AppKind {
        guard let bundleID else {
            return .unknown
        }
        switch bundleID {
        case "com.meta.endo":
            return .muse
        case "com.apple.TextEdit":
            return .textedit
        default:
            return .other
        }
    }

    // MARK: - Lifecycle

    public func activate(_ client: Any?) {
        // Opt-in and secure-input guards come before any IMK query or logging.
        guard Self.isEnabled, !Self.isSecureEventInputEnabled else {
            return
        }

        var appKind: AppKind = .unknown
        if let imkClient = client as? IMKTextInput {
            appKind = Self.classify(bundleID: imkClient.bundleIdentifier())
        } else if client != nil {
            appKind = .other
        }

        activeAppKind = appKind
        emit(
            .activate,
            client: client,
            state: .empty,
            handled: nil,
            appKind: appKind
        )
    }

    public func deactivate(_ client: Any?) {
        // Secure-input guard comes before any IMK query or logging.
        // Do not query the bundle identifier on deactivation.
        guard Self.isEnabled, !Self.isSecureEventInputEnabled else {
            return
        }

        emit(
            .deactivate,
            client: client,
            state: .empty,
            handled: nil,
            appKind: activeAppKind
        )
    }

    // MARK: - Recording

    public func record(
        _ event: Event,
        client: Any? = nil,
        state: State = .other,
        handled: Bool? = nil, menuCount: Int? = nil
    ) {
        // Secure-input guard comes before any IMK query or logging.
        // Do not query the bundle identifier per keystroke; only record
        // whether the client conforms to IMKTextInput.
        guard Self.isEnabled, !Self.isSecureEventInputEnabled else {
            return
        }

        emit(
            event,
            client: client,
            state: state,
            handled: handled,
            appKind: activeAppKind, menuCount: menuCount
        )
        if event == .deactivateReturn { activeAppKind = .unknown }
    }

    // MARK: - Internal emission

    private func emit(
        _ event: Event,
        client: Any?,
        state: State,
        handled: Bool?,
        appKind: AppKind, menuCount: Int? = nil
    ) {
        // Re-check the secure-input guard immediately before logging.
        guard !Self.isSecureEventInputEnabled else {
            return
        }

        // Atomically enforce the process-wide bound.
        Self.lock.lock()
        guard Self.totalEvents < Self.maxEvents else {
            Self.lock.unlock()
            return
        }
        Self.totalEvents += 1
        Self.lock.unlock()

        let lifecycle: Set<Event> = [.activate,.activateReturn,.deactivate,.deactivateReturn,.menuRequest,.menuReturn,.selectionChanged]
        let selected = lifecycle.contains(event) ? Self.selectedSmaiStatus() : "na"
        let count = event == .menuReturn ? String(max(0, min(menuCount ?? 0, 1000))) : "na"
        let clientIsIMK = client is IMKTextInput
        let handledText = handled.map { $0 ? "true" : "false" } ?? "nil"

        // Only fixed enum raw values, booleans, and the opaque session ID
        // are logged. Marked/commit events indicate a call was made,
        // not that it succeeded.
        Self.logger.log(
            "IMECompatibilityTrace event=\(event.rawValue, privacy: .public) state=\(state.rawValue, privacy: .public) app=\(appKind.rawValue, privacy: .public) clientIsIMK=\(clientIsIMK, privacy: .public) handled=\(handledText, privacy: .public) session=\(self.sessionID, privacy: .public) selectedSmai=\(selected, privacy: .public) menuCount=\(count, privacy: .public) uptime=\(ProcessInfo.processInfo.systemUptime, privacy: .public)"
        )
    }

    public static func startSelectionObserver() {
        guard isEnabled, !isSecureEventInputEnabled, selectionObserver == nil else { return }
        let trace = IMECompatibilityTrace()
        selectionObserver = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { _ in trace.record(.selectionChanged) }
        trace.record(.selectionChanged)
    }

    private static func selectedSmaiStatus() -> String {
        guard !isSecureEventInputEnabled, let ref = TISCopyCurrentKeyboardInputSource() else { return "unknown" }
        let source = ref.takeRetainedValue()
        guard let p = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return "unknown" }
        let id = withExtendedLifetime(source) { Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String }
        return (id == "org.orin.inputmethod.Smai" || id.hasPrefix("org.orin.inputmethod.Smai.")) ? "yes" : "no"
    }

    // MARK: - Guards

    private static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey)
    }

    private static var isSecureEventInputEnabled: Bool {
        IsSecureEventInputEnabled()
    }
}
