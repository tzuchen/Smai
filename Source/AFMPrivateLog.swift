import Foundation
import Darwin

import Carbon

// MARK: - AFMPrivateLogStore

final class AFMPrivateLogStore {
    let directory: URL
    let maxBytes: Int

    enum Stream {
        case metadata
        case sentences

        var filename: String {
            switch self {
            case .metadata: return "diagnostic.jsonl"
            case .sentences: return "sentences.jsonl"
            }
        }
    }

    init(directory: URL, maxBytes: Int = 1048576) {
        self.directory = directory
        self.maxBytes = maxBytes
    }

    // MARK: Helpers

    private var effectiveMaxBytes: Int {
        max(1, min(maxBytes, 1048576))
    }

    private func isDirectoryMode(_ mode: mode_t) -> Bool {
        (mode & 0o170000) == 0o040000
    }

    private func isRegularMode(_ mode: mode_t) -> Bool {
        (mode & 0o170000) == 0o100000
    }

    private func validateDirectoryStat(_ st: stat) -> Bool {
        isDirectoryMode(st.st_mode)
            && (st.st_mode & 0o7777) == 0o700
            && st.st_uid == getuid()
    }

    private func validateRegularStat(_ st: stat) -> Bool {
        isRegularMode(st.st_mode)
            && (st.st_mode & 0o7777) == 0o600
            && st.st_uid == getuid()
            && st.st_nlink == 1
    }

    /// lstat a path relative to dirfd (or absolute if dirfd < 0).
    /// Returns true if exists and is a valid regular file, false if ENOENT,
    /// and sets `missing` accordingly. Returns false on any other error.
    private func checkExistingRegular(dirfd: Int32, name: String, missing: inout Bool) -> Bool {
        missing = false
        var st = stat()
        let result: Int32
        if dirfd >= 0 {
            result = fstatat(dirfd, name, &st, AT_SYMLINK_NOFOLLOW)
        } else {
            result = lstat(name, &st)
        }
        if result != 0 {
            if errno == ENOENT {
                missing = true
                return true // missing is acceptable
            }
            return false
        }
        return validateRegularStat(st)
    }

    private func validateExistingIfPresent(dirfd: Int32, name: String) -> Bool {
        var missing = false
        return checkExistingRegular(dirfd: dirfd, name: name, missing: &missing)
    }

    /// Validate an existing file at dirfd/name if present, then unlink it.
    /// Missing is acceptable. Returns false on unsafe existing file or error.
    private func validatedUnlink(dirfd: Int32, name: String) -> Bool {
        var missing = false
        if !checkExistingRegular(dirfd: dirfd, name: name, missing: &missing) {
            return false
        }
        if missing { return true }
        return unlinkat(dirfd, name, 0) == 0
    }

    private func openValidatedRegular(dirfd: Int32, name: String, create: Bool) -> Int32 {
        var missing = false
        if !checkExistingRegular(dirfd: dirfd, name: name, missing: &missing) {
            return -1
        }
        if missing && !create { return -1 }
        var flags: Int32 = O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        if create { flags |= O_CREAT }
        let fd = openat(dirfd, name, flags, mode_t(0o600))
        if fd < 0 { return -1 }
        var st = stat()
        if fstat(fd, &st) != 0 || !validateRegularStat(st) {
            close(fd)
            return -1
        }
        return fd
    }

    // MARK: Append

    func append(data: Data, stream: Stream) -> Bool {
        let recordLimit = min(effectiveMaxBytes, 16384)
        guard !data.isEmpty, data.count <= recordLimit else { return false }

        let path = directory.path
        // Split into parent + final component.
        var parentPath = (directory.deletingLastPathComponent().path)
        if parentPath.isEmpty { parentPath = "/" }
        let lastComponent = directory.lastPathComponent
        guard !lastComponent.isEmpty, lastComponent != "/", lastComponent != "." else { return false }

        // Parent must be an existing directory (lstat).
        var parentStat = stat()
        guard lstat(parentPath, &parentStat) == 0, isDirectoryMode(parentStat.st_mode) else {
            return false
        }

        // mkdir only the final component, mode 0700. EEXIST is acceptable
        // (subsequent open/fstat validation decides safety).
        if mkdir(path, mode_t(0o700)) != 0 && errno != EEXIST {
            return false
        }

        // Open directory itself with no-follow, validate current state.
        let dirfd = open(path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirfd >= 0 else { return false }
        defer { close(dirfd) }

        var dirStat = stat()
        guard fstat(dirfd, &dirStat) == 0, validateDirectoryStat(dirStat) else { return false }

        // Lock file: validate existing, create 0600 if missing, flock NB.
        let lockFd = openValidatedRegular(dirfd: dirfd, name: ".lock", create: true)
        guard lockFd >= 0 else { return false }
        defer { close(lockFd) }
        if flock(lockFd, LOCK_EX | LOCK_NB) != 0 {
            return false // busy
        }

        let filename = stream.filename
        for name in [filename, filename + ".1", filename + ".2"] {
            guard validateExistingIfPresent(dirfd: dirfd, name: name) else { return false }
        }

        // Open current file (validate existing or create).
        var fd = openValidatedRegular(dirfd: dirfd, name: filename, create: true)
        guard fd >= 0 else { return false }

        // Recheck after open; rotate if this record would exceed the cap.
        var st = stat()
        guard fstat(fd, &st) == 0, validateRegularStat(st) else {
            close(fd)
            return false
        }
        guard st.st_size >= 0, st.st_size <= Int64(effectiveMaxBytes) else { close(fd); return false }
        if st.st_size + Int64(data.count) > Int64(effectiveMaxBytes) {
            close(fd)
            // Rotate: .1 -> .2, current -> .1, using only validated renameat/unlinkat.
            // Validate .2 first; if present it must be a safe regular file, then unlink.
            if !validatedUnlink(dirfd: dirfd, name: filename + ".2") { return false }
            // Move the previous backup to .2; never delete it in place.
            var backupMissing = false
            guard checkExistingRegular(dirfd: dirfd, name: filename + ".1", missing: &backupMissing) else { return false }
            if !backupMissing && renameat(dirfd, filename + ".1", dirfd, filename + ".2") != 0 { return false }
            // Re-validate current before renaming it.
            var missing = false
            if !checkExistingRegular(dirfd: dirfd, name: filename, missing: &missing) || missing {
                return false
            }
            if renameat(dirfd, filename, dirfd, filename + ".1") != 0 { return false }
            // Open fresh current file.
            fd = openValidatedRegular(dirfd: dirfd, name: filename, create: true)
            guard fd >= 0 else { return false }
            var freshStat = stat()
            guard fstat(fd, &freshStat) == 0, validateRegularStat(freshStat),
                  freshStat.st_size <= Int64(effectiveMaxBytes) else {
                close(fd)
                return false
            }
        }

        // Recheck immediately before writing.
        guard fstat(fd, &st) == 0, validateRegularStat(st),
              st.st_size >= 0, st.st_size + Int64(data.count) <= Int64(effectiveMaxBytes) else {
            close(fd)
            return false
        }

        // Write loop, retrying on EINTR.
        var written = 0
        while written < data.count {
            let n = data.withUnsafeBytes { raw -> Int in
                Darwin.write(fd, raw.baseAddress!.advanced(by: written), data.count - written)
            }
            if n < 0 {
                if errno == EINTR { continue }
                close(fd)
                return false
            }
            if n == 0 {
                close(fd)
                return false
            }
            written += n
        }
        close(fd)
        return true
    }
}

// MARK: - AFMDevLogger

final class AFMDevLogger {
    static let shared = AFMDevLogger()

    private let store: AFMPrivateLogStore
    private let secureInput: () -> Bool
    private let sentenceCapture: () -> Bool
    private let lock = NSLock()
    private let isoFormatter: ISO8601DateFormatter

    init(store: AFMPrivateLogStore? = nil,
         secureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() },
         sentenceCapture: @escaping () -> Bool = {
             UserDefaults.standard.bool(forKey: "SmaiSentenceDiagnosticsEnabled")
         }) {
        if let store {
            self.store = store
        } else {
            let base = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/Smai", isDirectory: true)
            self.store = AFMPrivateLogStore(directory: base)
        }
        self.secureInput = secureInput
        self.sentenceCapture = sentenceCapture
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = f
    }

    // MARK: Route table (longest prefix first)

    private struct Route {
        let prefix: String
        let event: String
        let timing: Bool
    }

    private static let routes: [Route] = {
        var r: [Route] = []
        func add(_ prefix: String, _ event: String, _ timing: Bool = false) {
            r.append(Route(prefix: prefix, event: event, timing: timing))
        }
        // Longest / most specific first.
        add("DEEP-CONTEXT (DEEP-QWEN) REQUEST", "deep_qwen_request", true)
        add("DEEP-CONTEXT (DEEP-QWEN) REPLY", "deep_qwen_reply", true)
        add("DEEP-CONTEXT (DEEP-QWEN) REJECTED", "deep_qwen_rejected")
        add("DEEP-CONTEXT (DEEP-AFM) REQUEST", "deep_afm_request", true)
        add("DEEP-CONTEXT (DEEP-AFM) REPLY", "deep_afm_reply", true)
        add("DEEP-CONTEXT (DEEP-AFM) REJECTED", "deep_afm_rejected")
        add("DEEP-CONTEXT FALLING BACK TO AFM", "deep_fallback")
        add("DEEP-CONTEXT REQUEST FAILED", "deep_failed", true)
        add("DEEP-CONTEXT DIRECT REQUEST", "deep_direct_request")
        add("DEEP-CONTEXT DIRECT REPLY", "deep_direct_reply", true)
        add("DEEP-CONTEXT HTTP ERROR", "deep_http_error")
        add("DEEP-CONTEXT ALL ROUTES FAILED", "deep_all_failed")
        add("DEEP-CONTEXT TRIGGERED", "deep_trigger")
        add("DEEP-CONTEXT APPLIED", "deep_applied")
        add("DEEP-CONTEXT UNCHANGED", "deep_unchanged")
        add("DEEP-CONTEXT STALE", "deep_stale")
        add("DEEP-CONTEXT UNAVAILABLE", "deep_unavailable")
        add("AFM WHOLE-SENTENCE SCHEDULED", "whole_scheduled", true)
        add("AFM WHOLE-SENTENCE APPLIED", "whole_applied")
        add("AFM WHOLE-SENTENCE UNCHANGED", "whole_unchanged")
        add("AFM WHOLE-SENTENCE UNAVAILABLE", "whole_unavailable")
        add("AFM WHOLE-SENTENCE LENGTH MISMATCH", "whole_length_mismatch")
        add("WHOLE-SENTENCE (QWEN) REQUEST", "whole_qwen_request", true)
        add("WHOLE-SENTENCE (QWEN) REPLY", "whole_qwen_reply", true)
        add("WHOLE-SENTENCE (QWEN) HTTP ERROR", "whole_qwen_http_error")
        add("WHOLE-SENTENCE (QWEN) INVALID REPLY", "whole_qwen_invalid_reply")
        add("WHOLE-SENTENCE (QWEN) UNAVAILABLE", "whole_qwen_unavailable")
        add("WHOLE-SENTENCE (QWEN) LENGTH MISMATCH", "whole_qwen_length_mismatch")
        add("WHOLE-SENTENCE (AFM) REQUEST", "whole_afm_request", true)
        add("WHOLE-SENTENCE (AFM) REPLY", "whole_afm_reply", true)
        add("WHOLE-SENTENCE (AFM) HTTP ERROR", "whole_afm_http_error")
        add("WHOLE-SENTENCE (AFM) INVALID REPLY", "whole_afm_invalid_reply")
        add("WHOLE-SENTENCE (AFM) UNAVAILABLE", "whole_afm_unavailable")
        add("WHOLE-SENTENCE (AFM) LENGTH MISMATCH", "whole_afm_length_mismatch")
        add("WHOLE-SENTENCE FALLING BACK", "whole_fallback")
        add("WHOLE-SENTENCE ALL ROUTES FAILED", "whole_all_failed")
        add("MENU ITEM CHECK FOR UPDATE", "menu_check_update")
        add("SMAI SERVER ACTIVATED", "server_activated")
        add("URL CANCELLED", "url_cancelled", true)
        add("AFM STALE", "whole_stale")
        add("ENTER AFM", "enter_afm")
        add("TIMEOUT", "timeout", true)
        add("CANCELLED", "cancelled", true)
        return r.sorted { $0.prefix.count > $1.prefix.count }
    }()

    // MARK: Timing scanner (anchored, only before payload)

    /// Parses ` in <digits>ms` or ` delay=<digits>ms` at the start of remainder.
    /// Returns elapsed ms only if followed by end or one of ` :,.[]`.
    private func parseTiming(remainder: String) -> Int? {
        var rest = remainder
        if rest.hasPrefix(" in ") {
            rest.removeFirst(4)
        } else if rest.hasPrefix(" delay=") {
            rest.removeFirst(7)
        } else {
            return nil
        }
        var digits = ""
        for ch in rest {
            if ch.isNumber && ch.isASCII {
                digits.append(ch)
                if digits.count > 6 { return nil }
            } else { break }
        }
        guard !digits.isEmpty, rest.dropFirst(digits.count).hasPrefix("ms") else { return nil }
        let after = rest.dropFirst(digits.count + 2)
        if let first = after.first, !":,.[] ".contains(first) { return nil }
        return Int(digits)
    }

    // MARK: Emission

    private func emitMetadata(event: String, elapsedMs: Int? = nil, length: Int? = nil) {
        var obj: [String: Any] = [
            "time": isoFormatter.string(from: Date()),
            "event": event,
        ]
        if let elapsedMs { obj["elapsedMs"] = elapsedMs }
        if let length { obj["length"] = min(max(length, 0), 10_000) }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        var line = data
        line.append(0x0A)
        _ = store.append(data: line, stream: .metadata)
    }

    private func emitSentence(event: String, fields: [String: String]) {
        guard !secureInput(), sentenceCapture() else { return }
        var obj = fields
        obj["time"] = isoFormatter.string(from: Date())
        obj["event"] = event
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        var line = data
        line.append(0x0A)
        _ = store.append(data: line, stream: .sentences)
    }

    // MARK: Public API

    func log(_ message: String) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard !secureInput() else { return }

        for route in Self.routes {
            guard message.hasPrefix(route.prefix) else { continue }
            let remainder = String(message.dropFirst(route.prefix.count))
            if !remainder.isEmpty {
                guard let first = remainder.first, " :;".contains(first) else { continue }
            }
            var elapsed: Int? = nil
            if route.timing {
                elapsed = parseTiming(remainder: remainder)
            }
            emitMetadata(event: route.event, elapsedMs: elapsed)
            return
        }
        // Unknown (including KEY DOWN, TYPELESS, SHELL, PROMPT-OPT): ignore.
    }

    func logCommit(text: String) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard !secureInput() else { return }
        emitMetadata(event: "commit", length: text.count)
        if sentenceCapture(), Self.isEligibleSentence(text) {
            emitSentence(event: "sentence_commit", fields: ["text": text])
        }
    }

    func logDeepPair(original: String, corrected: String) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard !secureInput() else { return }
        guard sentenceCapture(), Self.isEligibleSentence(original), Self.isEligibleSentence(corrected) else { return }
        emitSentence(event: "deep_pair", fields: ["original": original, "corrected": corrected])
    }

    // MARK: Sentence eligibility

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x20000...0x2A6DF).contains(v)
            || (0x2A700...0x2B73F).contains(v)
            || (0x2B740...0x2B81F).contains(v)
            || (0x2B820...0x2CEAF).contains(v)
            || (0xF900...0xFAFF).contains(v)
    }

    private static let chinesePunctuation: Set<Character> = [
        "，", "。", "！", "？", "；", "：", "、", "“", "”", "‘", "’",
        "（", "）", "《", "》", "【", "】", "「", "」", "『", "』",
        "…", "—", "·", "、", "。", "！", "？", "！", "～", "～",
        "〈", "〉", "〔", "〕", "〖", "〗", "〝", "〞", "∶", "．",
    ]

    static func isEligibleSentence(_ text: String) -> Bool {
        let count = text.count // grapheme clusters
        guard (6...120).contains(count) else { return false }
        var hanCount = 0
        for ch in text {
            if ch == " " || ch == "\u{3000}" { continue }
            if chinesePunctuation.contains(ch) { continue }
            // Han check per scalar; reject anything else (ASCII letters/digits,
            // control, Latin, other scripts, etc.).
            var allHan = true
            var anyScalar = false
            for scalar in ch.unicodeScalars {
                anyScalar = true
                if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) { return false }
                if !isHan(scalar) { allHan = false }
            }
            guard anyScalar, allHan else { return false }
            hanCount += 1
        }
        return hanCount >= 6
    }
}
