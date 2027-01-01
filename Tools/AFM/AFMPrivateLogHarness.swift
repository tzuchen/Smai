import Foundation
import Darwin

// Standalone harness for Source/AFMPrivateLog.swift
// Compile:
//   swiftc Source/AFMPrivateLog.swift Tools/AFM/AFMPrivateLogHarness.swift -o /tmp/dorian-smai-ime-compat/private-log-test
// Run: /tmp/dorian-smai-ime-compat/private-log-test
// Exit code is non-zero on any failure. Only pass/fail labels are printed.

@main
struct AFMPrivateLogHarness {
    static var failures = 0
    static var checks = 0

    static func check(_ condition: Bool, _ label: String) {
        checks += 1
        if condition {
            print("PASS: \(label)")
        } else {
            failures += 1
            print("FAIL: \(label)")
        }
    }

    // MARK: - POSIX helpers (numeric masks; S_ISREG/S_ISDIR macros unavailable)

    static func lstatPath(_ path: String) -> stat? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st
    }

    static func isDir(_ st: stat) -> Bool { (st.st_mode & 0o170000) == 0o040000 }
    static func isRegular(_ st: stat) -> Bool { (st.st_mode & 0o170000) == 0o100000 }
    static func isSymlink(_ st: stat) -> Bool { (st.st_mode & 0o170000) == 0o120000 }
    static func isFifo(_ st: stat) -> Bool { (st.st_mode & 0o170000) == 0o010000 }
    static func perm(_ st: stat) -> mode_t { st.st_mode & 0o7777 }

    static func makeDir(_ url: URL, _ mode: mode_t = 0o700) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
            return true
        } catch { return false }
    }

    static func writeFile(_ url: URL, _ data: Data, _ mode: mode_t = 0o600) -> Bool {
        do {
            try data.write(to: url, options: .atomic)
            // .atomic may not preserve mode reliably; enforce explicitly.
            _ = chmod(url.path, mode)
            return true
        } catch { return false }
    }

    static func readData(_ url: URL) -> Data? {
        try? Data(contentsOf: url)
    }

    static func readText(_ url: URL) -> String? {
        guard let d = readData(url) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func parseJSONL(_ url: URL) -> [[String: Any]] {
        guard let text = readText(url) else { return [] }
        var out: [[String: Any]] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if let d = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                out.append(obj)
            }
        }
        return out
    }

    static func makeRecord(_ n: Int, _ byte: UInt8 = 0x61) -> Data {
        Data(repeating: byte, count: n)
    }

    static func recordWithTag(_ tag: String, total: Int) -> Data {
        var s = tag
        while s.utf8.count < total { s.append("x") }
        return Data(s.utf8.prefix(total))
    }

    static func main() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("private-log-test-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
        // Unique private root; clean up only this root.
        defer { try? fm.removeItem(at: root) }
        guard makeDir(root, 0o700) else {
            print("FAIL: setup unique temporary root")
            exit(1)
        }

        test1FirstUse(root)
        test2AppendPreserves(root)
        test3Rotation(root)
        test4InvalidDirectory(root)
        test5UnsafeCurrent(root)
        test6UnsafeBackup(root)
        test7LockSafety(root)
        test8MetadataRouting(root)
        test9SecureInputBlocks(root)
        test10OptInSentences(root)
        test11SensitiveASCIIExcluded(root)
        test12Timing(root)

        print("CHECKS: \(checks) FAILURES: \(failures)")
        if failures > 0 { exit(1) }
    }

    // MARK: - Test 1: first-use directory 0700, current/lock 0600

    static func test1FirstUse(_ root: URL) {
        let dir = root.appendingPathComponent("t1", isDirectory: true)
        let store = AFMPrivateLogStore(directory: dir, maxBytes: 1048576)
        let ok = store.append(data: makeRecord(10), stream: .metadata)
        check(ok, "1 first-use append succeeds")
        if let st = lstatPath(dir.path) {
            check(isDir(st) && perm(st) == 0o700 && st.st_uid == getuid(), "1 directory mode 0700 owned by uid")
        } else { check(false, "1 directory exists") }
        if let st = lstatPath(dir.appendingPathComponent("diagnostic.jsonl").path) {
            check(isRegular(st) && perm(st) == 0o600 && st.st_uid == getuid() && st.st_nlink == 1, "1 current file mode 0600 regular nlink 1")
        } else { check(false, "1 current file exists") }
        if let st = lstatPath(dir.appendingPathComponent(".lock").path) {
            check(isRegular(st) && perm(st) == 0o600 && st.st_uid == getuid() && st.st_nlink == 1, "1 lock file mode 0600 regular nlink 1")
        } else { check(false, "1 lock file exists") }
    }

    // MARK: - Test 2: appends preserve both records

    static func test2AppendPreserves(_ root: URL) {
        let dir = root.appendingPathComponent("t2", isDirectory: true)
        let store = AFMPrivateLogStore(directory: dir)
        let a = Data("AAAA\n".utf8)
        let b = Data("BBBB\n".utf8)
        check(store.append(data: a, stream: .metadata), "2 first append")
        check(store.append(data: b, stream: .metadata), "2 second append")
        check(readData(dir.appendingPathComponent("diagnostic.jsonl")) == a + b, "2 appends preserve both records in order")
        check(store.append(data: Data("CCCC\n".utf8), stream: .sentences), "2 sentences stream append")
        check(readData(dir.appendingPathComponent("sentences.jsonl")) == Data("CCCC\n".utf8), "2 sentences stream separate file")
    }

    // MARK: - Test 3: bounded rotation, cap 48, 24-byte records

    static func test3Rotation(_ root: URL) {
        let dir = root.appendingPathComponent("t3", isDirectory: true)
        let store = AFMPrivateLogStore(directory: dir, maxBytes: 48)
        let records = (1...7).map { recordWithTag("R\($0)", total: 24) }
        for (i, record) in records.enumerated() {
            check(store.append(data: record, stream: .metadata), "3 append R\(i+1)")
        }
        check(readData(dir.appendingPathComponent("diagnostic.jsonl")) == records[6], "3 current contains newest R7")
        check(readData(dir.appendingPathComponent("diagnostic.jsonl.1")) == records[4] + records[5], "3 .1 retains R5 and R6")
        check(readData(dir.appendingPathComponent("diagnostic.jsonl.2")) == records[2] + records[3], "3 .2 retains R3 and R4")
        var anyOldest = false
        for name in ["diagnostic.jsonl", "diagnostic.jsonl.1", "diagnostic.jsonl.2"] {
            if let d = readData(dir.appendingPathComponent(name)), d.range(of: records[0]) != nil || d.range(of: records[1]) != nil { anyOldest = true }
        }
        check(!anyOldest, "3 oldest R1 and R2 discarded")
        for name in ["diagnostic.jsonl", "diagnostic.jsonl.1", "diagnostic.jsonl.2"] {
            if let st = lstatPath(dir.appendingPathComponent(name).path) {
                check(isRegular(st) && perm(st) == 0o600, "3 \(name) mode 0600")
            } else { check(false, "3 \(name) exists") }
        }
        // Oversize record rejected, state unchanged.
        let beforeCurrent = readData(dir.appendingPathComponent("diagnostic.jsonl"))
        let before1 = readData(dir.appendingPathComponent("diagnostic.jsonl.1"))
        let before2 = readData(dir.appendingPathComponent("diagnostic.jsonl.2"))
        check(!store.append(data: makeRecord(49), stream: .metadata), "3 oversize record rejected")
        check(!store.append(data: makeRecord(16385), stream: .metadata), "3 record over 16384 rejected")
        check(!store.append(data: Data(), stream: .metadata), "3 empty record rejected")
        check(readData(dir.appendingPathComponent("diagnostic.jsonl")) == beforeCurrent
              && readData(dir.appendingPathComponent("diagnostic.jsonl.1")) == before1
              && readData(dir.appendingPathComponent("diagnostic.jsonl.2")) == before2,
              "3 oversize rejection leaves files unchanged")
    }

    // MARK: - Test 4: invalid directory: symlink and 0755

    static func test4InvalidDirectory(_ root: URL) {
        // Symlink as log directory.
        let real = root.appendingPathComponent("t4-real", isDirectory: true)
        _ = makeDir(real, 0o700)
        let link = root.appendingPathComponent("t4-link", isDirectory: true)
        _ = symlink(real.path, link.path)
        let storeLink = AFMPrivateLogStore(directory: link)
        check(!storeLink.append(data: makeRecord(8), stream: .metadata), "4 symlinked directory rejected")
        check(!FileManager.default.fileExists(atPath: real.appendingPathComponent("diagnostic.jsonl").path), "4 symlink rejection does not mutate target")

        // 0755 directory.
        let dir755 = root.appendingPathComponent("t4-755", isDirectory: true)
        _ = makeDir(dir755, 0o755)
        _ = chmod(dir755.path, mode_t(0o755))
        let store755 = AFMPrivateLogStore(directory: dir755)
        check(!store755.append(data: makeRecord(8), stream: .metadata), "4 directory mode 0755 rejected")
        check(!FileManager.default.fileExists(atPath: dir755.appendingPathComponent("diagnostic.jsonl").path), "4 0755 rejection creates no current file")
        check(!FileManager.default.fileExists(atPath: dir755.appendingPathComponent(".lock").path), "4 0755 rejection creates no lock file")
    }

    // MARK: - Test 5: unsafe current path

    static func test5UnsafeCurrent(_ root: URL) {
        func setup(_ name: String) -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            _ = makeDir(dir, 0o700)
            return dir
        }
        // Symlink current -> victim.
        do {
            let dir = setup("t5-symlink")
            let victim = root.appendingPathComponent("t5-victim.txt")
            _ = writeFile(victim, Data("VICTIM".utf8))
            _ = symlink(victim.path, dir.appendingPathComponent("diagnostic.jsonl").path)
            let store = AFMPrivateLogStore(directory: dir)
            check(!store.append(data: makeRecord(8), stream: .metadata), "5 current symlink rejected")
            check(readText(victim) == "VICTIM", "5 current symlink target unchanged")
        }
        // 0644 file.
        do {
            let dir = setup("t5-0644")
            let f = dir.appendingPathComponent("diagnostic.jsonl")
            _ = writeFile(f, Data("ORIGINAL".utf8), 0o644)
            _ = chmod(f.path, mode_t(0o644))
            let store = AFMPrivateLogStore(directory: dir)
            check(!store.append(data: makeRecord(8), stream: .metadata), "5 current mode 0644 rejected")
            check(readText(f) == "ORIGINAL", "5 0644 file unchanged")
        }
        // Hardlink (nlink 2).
        do {
            let dir = setup("t5-hardlink")
            let f = dir.appendingPathComponent("diagnostic.jsonl")
            _ = writeFile(f, Data("ORIGINAL".utf8))
            let alias = root.appendingPathComponent("t5-alias.txt")
            check(link(f.path, alias.path) == 0, "5 hardlink fixture created")
            let store = AFMPrivateLogStore(directory: dir)
            check(!store.append(data: makeRecord(8), stream: .metadata), "5 hardlinked current rejected")
            check(readText(f) == "ORIGINAL", "5 hardlinked file unchanged")
        }
        // FIFO.
        do {
            let dir = setup("t5-fifo")
            let f = dir.appendingPathComponent("diagnostic.jsonl")
            check(mkfifo(f.path, mode_t(0o600)) == 0, "5 fifo fixture created")
            let store = AFMPrivateLogStore(directory: dir)
            check(!store.append(data: makeRecord(8), stream: .metadata), "5 fifo current rejected")
            if let st = lstatPath(f.path) { check(isFifo(st), "5 fifo still fifo") } else { check(false, "5 fifo still exists") }
        }
    }

    // MARK: - Test 6: unsafe backup .1 / .2 fails before mutation

    static func test6UnsafeBackup(_ root: URL) {
        // Unsafe .1 (symlink).
        do {
            let dir = root.appendingPathComponent("t6-b1", isDirectory: true)
            _ = makeDir(dir, 0o700)
            let current = dir.appendingPathComponent("diagnostic.jsonl")
            _ = writeFile(current, Data("CURRENT".utf8))
            let victim = root.appendingPathComponent("t6-victim1.txt")
            _ = writeFile(victim, Data("VICTIM".utf8))
            _ = symlink(victim.path, dir.appendingPathComponent("diagnostic.jsonl.1").path)
            let store = AFMPrivateLogStore(directory: dir)
            check(!store.append(data: makeRecord(8), stream: .metadata), "6 unsafe .1 symlink rejected")
            check(readText(current) == "CURRENT", "6 unsafe .1 leaves current unchanged")
            check(readText(victim) == "VICTIM", "6 unsafe .1 leaves target unchanged")
        }
        // Unsafe .2 (0644).
        do {
            let dir = root.appendingPathComponent("t6-b2", isDirectory: true)
            _ = makeDir(dir, 0o700)
            let current = dir.appendingPathComponent("diagnostic.jsonl")
            _ = writeFile(current, Data("CURRENT".utf8))
            let b2 = dir.appendingPathComponent("diagnostic.jsonl.2")
            _ = writeFile(b2, Data("BACKUP2".utf8), 0o644)
            _ = chmod(b2.path, mode_t(0o644))
            let store = AFMPrivateLogStore(directory: dir)
            check(!store.append(data: makeRecord(8), stream: .metadata), "6 unsafe .2 mode rejected")
            check(readText(current) == "CURRENT", "6 unsafe .2 leaves current unchanged")
            check(readText(b2) == "BACKUP2", "6 unsafe .2 leaves backup unchanged")
        }
        // Unsafe backup during rotation (cap forces rotation).
        do {
            let dir = root.appendingPathComponent("t6-rot", isDirectory: true)
            _ = makeDir(dir, 0o700)
            let current = dir.appendingPathComponent("diagnostic.jsonl")
            _ = writeFile(current, makeRecord(24, 0x41)) // 24 bytes, cap 48
            let victim = root.appendingPathComponent("t6-victim-rot.txt")
            _ = writeFile(victim, Data("VICTIM".utf8))
            _ = symlink(victim.path, dir.appendingPathComponent("diagnostic.jsonl.1").path)
            let store = AFMPrivateLogStore(directory: dir, maxBytes: 48)
            check(!store.append(data: makeRecord(24, 0x42), stream: .metadata), "6 unsafe .1 rejected during rotation")
            check(readData(current) == makeRecord(24, 0x41), "6 rotation rejection leaves current unchanged")
            check(readText(victim) == "VICTIM", "6 rotation rejection leaves target unchanged")
            check(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("diagnostic.jsonl.2").path), "6 rotation rejection creates no .2")
        }
    }

    // MARK: - Test 7: lock file symlink and held lock

    static func test7LockSafety(_ root: URL) {
        // Lock symlink.
        do {
            let dir = root.appendingPathComponent("t7-symlink", isDirectory: true)
            _ = makeDir(dir, 0o700)
            let victim = root.appendingPathComponent("t7-victim.txt")
            _ = writeFile(victim, Data("VICTIM".utf8))
            _ = symlink(victim.path, dir.appendingPathComponent(".lock").path)
            let store = AFMPrivateLogStore(directory: dir)
            check(!store.append(data: makeRecord(8), stream: .metadata), "7 lock symlink rejected")
            check(readText(victim) == "VICTIM", "7 lock symlink target unchanged")
            check(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("diagnostic.jsonl").path), "7 lock symlink creates no current file")
        }
        // Held lock: second fd holds LOCK_EX; append must fail quickly (non-blocking).
        do {
            let dir = root.appendingPathComponent("t7-held", isDirectory: true)
            _ = makeDir(dir, 0o700)
            let store = AFMPrivateLogStore(directory: dir)
            check(store.append(data: makeRecord(4), stream: .metadata), "7 setup append creates lock")
            let lockPath = dir.appendingPathComponent(".lock").path
            let fd = open(lockPath, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            check(fd >= 0, "7 held-lock fixture opens lock")
            if fd >= 0 {
                check(flock(fd, LOCK_EX | LOCK_NB) == 0, "7 held-lock fixture acquires flock")
                let start = Date()
                let ok = store.append(data: makeRecord(4), stream: .metadata)
                let elapsed = Date().timeIntervalSince(start)
                check(!ok, "7 held lock causes append to fail")
                check(elapsed < 2.0, "7 held lock fails quickly without blocking")
                _ = flock(fd, LOCK_UN)
                close(fd)
                check(store.append(data: makeRecord(4), stream: .metadata), "7 append succeeds after lock released")
            }
        }
    }

    // MARK: - Test 8: metadata routing, no payload leakage

    static func test8MetadataRouting(_ root: URL) {
        let dir = root.appendingPathComponent("t8", isDirectory: true)
        let store = AFMPrivateLogStore(directory: dir)
        let logger = AFMDevLogger(store: store, secureInput: { false }, sentenceCapture: { false })

        logger.log("DEEP-CONTEXT (DEEP-QWEN) REPLY in 325ms: '[synthetic secret]'")
        logger.log("DEEP-CONTEXT TRIGGERED: sentence='synthetic-trigger-payload'")
        logger.log("WHOLE-SENTENCE (QWEN) REQUEST [synthetic-request-payload]")
        logger.log("AFM WHOLE-SENTENCE SCHEDULED delay=350ms synthetic-scheduled-payload")
        logger.log("AFM STALE synthetic-stale-payload")
        logger.log("DEEP-CONTEXT REQUEST FAILED in 5019ms https://example.invalid/secret?key=synthetic-key")
        // Unknown / sensitive-looking: must be ignored entirely.
        logger.log("KEY DOWN synthetic-key-payload")
        logger.log("TYPELESS synthetic-typeless-payload")
        logger.log("SHELL synthetic-shell-payload")
        logger.log("VOICE synthetic-voice-payload")
        logger.log("PROMPT-OPT synthetic-prompt-payload")
        logger.log("UNRELATED synthetic-unrelated-payload")

        let rows = parseJSONL(dir.appendingPathComponent("diagnostic.jsonl"))
        check(rows.count == 6, "8 only routed metadata events emitted")
        func event(_ i: Int) -> String? { rows.indices.contains(i) ? rows[i]["event"] as? String : nil }
        func elapsed(_ i: Int) -> Int? { rows.indices.contains(i) ? rows[i]["elapsedMs"] as? Int : nil }
        check(event(0) == "deep_qwen_reply" && elapsed(0) == 325, "8 deep_qwen_reply with elapsed 325")
        check(event(1) == "deep_trigger" && elapsed(1) == nil, "8 deep_trigger without elapsed")
        check(event(2) == "whole_qwen_request" && elapsed(2) == nil, "8 whole_qwen_request without elapsed")
        check(event(3) == "whole_scheduled" && elapsed(3) == 350, "8 whole_scheduled with delay 350")
        check(event(4) == "whole_stale" && elapsed(4) == nil, "8 AFM STALE maps to whole_stale")
        check(event(5) == "deep_failed" && elapsed(5) == 5019, "8 deep_failed with elapsed 5019")
        check(rows.allSatisfy { ($0["time"] as? String)?.isEmpty == false }, "8 all rows have time")
        check(rows.allSatisfy { Set($0.keys).isSubset(of: ["time", "event", "elapsedMs", "length"]) }, "8 rows contain only time/event/elapsedMs/length keys")
        let raw = readText(dir.appendingPathComponent("diagnostic.jsonl")) ?? ""
        for needle in ["synthetic secret", "synthetic-trigger-payload", "synthetic-request-payload",
                       "synthetic-scheduled-payload", "synthetic-stale-payload", "example.invalid",
                       "synthetic-key", "synthetic-key-payload", "synthetic-typeless-payload",
                       "synthetic-shell-payload", "synthetic-voice-payload", "synthetic-prompt-payload",
                       "synthetic-unrelated-payload", "sentence=", "https://"] {
            check(!raw.contains(needle), "8 metadata excludes payload marker")
        }
        check(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("sentences.jsonl").path), "8 no sentences file when capture disabled")
    }

    // MARK: - Test 9: secure input blocks everything

    static func test9SecureInputBlocks(_ root: URL) {
        let dir = root.appendingPathComponent("t9", isDirectory: true)
        let store = AFMPrivateLogStore(directory: dir)
        let logger = AFMDevLogger(store: store, secureInput: { true }, sentenceCapture: { true })
        logger.log("DEEP-CONTEXT TRIGGERED: synthetic-secure-payload")
        logger.logCommit(text: "这是一个用于测试的中文句子。")
        logger.logDeepPair(original: "这是一个用于测试的中文句子。", corrected: "这是一个用于测试的中文句子。")
        check(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("diagnostic.jsonl").path), "9 secure input prevents metadata file")
        check(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("sentences.jsonl").path), "9 secure input prevents sentences file")
    }

    // MARK: - Test 10: explicit opt-in sentences

    static func test10OptInSentences(_ root: URL) {
        let dir = root.appendingPathComponent("t10", isDirectory: true)
        let store = AFMPrivateLogStore(directory: dir)
        let logger = AFMDevLogger(store: store, secureInput: { false }, sentenceCapture: { true })

        let valid1 = "这是一个用于测试的中文句子。"
        let valid2 = "这是另一个用于测试的中文句子。"
        check(AFMDevLogger.isEligibleSentence(valid1), "10 valid CJK sentence eligible")
        check(!AFMDevLogger.isEligibleSentence("hello world"), "10 ASCII rejected by eligibility")
        check(!AFMDevLogger.isEligibleSentence("1234567890"), "10 digits rejected by eligibility")
        check(!AFMDevLogger.isEligibleSentence("短句"), "10 short text rejected by eligibility")
        check(!AFMDevLogger.isEligibleSentence("这是一个包含\u{0001}控制字符的句子。"), "10 control character rejected by eligibility")

        logger.logCommit(text: valid1)
        logger.logDeepPair(original: valid1, corrected: valid2)
        // Rejections must add nothing.
        logger.logCommit(text: "hello world")
        logger.logCommit(text: "1234567890")
        logger.logCommit(text: "短句")
        logger.logCommit(text: "这是一个包含\u{0001}控制字符的句子。")
        logger.logDeepPair(original: valid1, corrected: "hello world")
        logger.logDeepPair(original: "hello world", corrected: valid2)

        let meta = parseJSONL(dir.appendingPathComponent("diagnostic.jsonl"))
        check(meta.count == 5 && meta.allSatisfy { $0["event"] as? String == "commit" && $0["text"] == nil }, "10 all commits retain metadata length only")
        check(meta.first?["event"] as? String == "commit", "10 commit metadata event")
        check(meta.first?["length"] as? Int == valid1.count, "10 commit metadata length only")
        check(meta.first?["text"] == nil, "10 commit metadata has no text field")

        let rows = parseJSONL(dir.appendingPathComponent("sentences.jsonl"))
        check(rows.count == 2, "10 only valid commit and pair stored as sentences")
        if rows.count == 2 {
            check(rows[0]["event"] as? String == "sentence_commit" && rows[0]["text"] as? String == valid1, "10 sentence_commit stored with text")
            check(rows[1]["event"] as? String == "deep_pair" && rows[1]["original"] as? String == valid1 && rows[1]["corrected"] as? String == valid2, "10 deep_pair stored with original/corrected")
            check(rows.allSatisfy { ($0["time"] as? String)?.isEmpty == false }, "10 sentence rows have time")
        }
        let metaRaw = readText(dir.appendingPathComponent("diagnostic.jsonl")) ?? ""
        check(!metaRaw.contains(valid1) && !metaRaw.contains(valid2), "10 raw CJK text absent from metadata")
    }

    // MARK: - Test 11: sensitive-looking raw ASCII excluded even when opted in

    static func test11SensitiveASCIIExcluded(_ root: URL) {
        let dir = root.appendingPathComponent("t11", isDirectory: true)
        let store = AFMPrivateLogStore(directory: dir)
        let logger = AFMDevLogger(store: store, secureInput: { false }, sentenceCapture: { true })
        logger.logCommit(text: "password=synthetic-secret-value")
        logger.logCommit(text: "https://example.invalid/token?key=synthetic-secret-value")
        logger.log("DEEP-CONTEXT (DEEP-QWEN) REPLY in 100ms: 'password=synthetic-secret-value'")
        check(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("sentences.jsonl").path), "11 ASCII sensitive commits create no sentences file")
        let raw = readText(dir.appendingPathComponent("diagnostic.jsonl")) ?? ""
        check(!raw.contains("synthetic-secret-value") && !raw.contains("password=") && !raw.contains("example.invalid"), "11 sensitive ASCII absent from metadata")
        let rows = parseJSONL(dir.appendingPathComponent("diagnostic.jsonl"))
        check(rows.count == 3 && rows.compactMap { $0["event"] as? String } == ["commit", "commit", "deep_qwen_reply"], "11 only safe length and routed metadata events emitted")
    }

    // MARK: - Test 12: timing (optional, not a UI benchmark)

    static func test12Timing(_ root: URL) {
        let dir = root.appendingPathComponent("t12", isDirectory: true)
        let store = AFMPrivateLogStore(directory: dir)
        var durations: [Double] = []
        var allOk = true
        for _ in 0..<100 {
            let start = Date()
            if !store.append(data: makeRecord(16), stream: .metadata) { allOk = false }
            durations.append(Date().timeIntervalSince(start))
        }
        check(allOk, "12 100 appends succeed")
        durations.sort()
        if durations.count == 100 {
            let median = durations[49]
            let p95 = durations[94]
            check(median < 1.0 && p95 < 1.0, "12 append median/p95 under 1s (median=\(median), p95=\(p95))")
        } else {
            check(false, "12 timing sample count")
        }
    }
}
