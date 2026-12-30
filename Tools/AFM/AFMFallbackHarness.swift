import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Stubs (only Preferences and VoiceMode; no real preferences / network)

public enum VoiceMode: String, Sendable {
    case dictate
    case helpMeWrite
    case translate
}

enum Preferences {
    static var afmQwenServerURL: String = ""
    static var afmEdgeServerURL: String = ""
    static var afmPunctuationFixEnabled: Bool = true
    static var afmNearPhoneticFixEnabled: Bool = true
    static var afmSemanticFluencyRewriteEnabled: Bool = false
    static var afmClozeFillingEnabled: Bool = false
    static var afmPromptOptimizerEnabled: Bool = true
}

// MARK: - Mock URLProtocol

final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest {
        let url: String
        let timeoutInterval: TimeInterval
    }

    static var handler: @Sendable (URLRequest) -> (Data, URLResponse)? = { _ in nil }

    private static let lock = NSLock()
    private static var recorded: [RecordedRequest] = []

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        recorded = []
    }

    static func requests() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    static func requests(to url: String) -> [RecordedRequest] {
        requests().filter { $0.url == url }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        MockURLProtocol.lock.lock()
        MockURLProtocol.recorded.append(
            MockURLProtocol.RecordedRequest(
                url: request.url?.absoluteString ?? "",
                timeoutInterval: request.timeoutInterval
            )
        )
        MockURLProtocol.lock.unlock()

        let result = MockURLProtocol.handler(request)
        guard let (data, response) = result else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Helpers

func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockURLProtocol.self]
    return URLSession(configuration: config)
}

func makeClient() -> AFMAssistClient {
    AFMAssistClient(session: makeSession())
}

func jsonReply(_ content: String, status: Int = 200) -> (Data, URLResponse) {
    let payload: [String: Any] = [
        "choices": [
            ["message": ["role": "assistant", "content": content]]
        ]
    ]
    let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    let url = URL(string: "http://mock.invalid/v1/chat/completions")!
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    return (data, response)
}

func failureResponse(status: Int = 500) -> (Data, URLResponse) {
    let url = URL(string: "http://mock.invalid/v1/chat/completions")!
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    return (Data(), response)
}

func resetState() {
    Preferences.afmQwenServerURL = ""
    Preferences.afmEdgeServerURL = ""
    Preferences.afmPunctuationFixEnabled = true
    Preferences.afmNearPhoneticFixEnabled = true
    Preferences.afmSemanticFluencyRewriteEnabled = false
    Preferences.afmClozeFillingEnabled = false
    Preferences.afmPromptOptimizerEnabled = true
    // Clear any cached working Qwen URL left by previous tests.
    for url in [
        "http://spark-test.invalid:8000/v1/chat/completions",
        "http://192.168.31.128:8000/v1/chat/completions",
        "http://spark-727f:8000/v1/chat/completions",
        "http://100.88.14.123:8000/v1/chat/completions"
    ] {
        AFMEndpointResolver.shared.markQwenFailure(url: url)
    }
    MockURLProtocol.reset()
}

func setCustomEndpoints(primary: String, afm: String) {
    Preferences.afmQwenServerURL = primary
    Preferences.afmEdgeServerURL = afm
}

var failures = 0
var currentTest = ""

func check(_ condition: Bool, _ message: String) {
    if !condition {
        failures += 1
        print("  FAIL: \(message)")
    }
}

func runTest(_ name: String, _ body: () async -> Void) async {
    currentTest = name
    let before = failures
    resetState()
    await body()
    print("\(failures == before ? "PASS" : "FAIL"): \(name)")
    _ = currentTest
}

// MARK: - Main

@main
struct AFMFallbackHarness {
    static func main() async {
        // Optional explicit live test, using only caller-provided synthetic text.
        if CommandLine.arguments.count == 5 && CommandLine.arguments[1] == "--live" {
            setCustomEndpoints(primary: CommandLine.arguments[2], afm: CommandLine.arguments[3])
            let start = ProcessInfo.processInfo.systemUptime
            let result = await AFMAssistClient().correctSentence(sentence: CommandLine.arguments[4])
            print("LIVE RESULT: \(String(describing: result)), elapsed=\(ProcessInfo.processInfo.systemUptime - start)s")
            return
        }
        let primary = "http://spark-test.invalid:8000/v1/chat/completions"
        let afm = "http://afm-test.invalid:1975/v1/chat/completions"

        // 1. Primary corrected reply => no backup; timeout >3 and <=3.2
        await runTest("1 primary success, no AFM fallback") {
            setCustomEndpoints(primary: primary, afm: afm)
            MockURLProtocol.handler = { request in
                if request.url?.absoluteString == primary {
                    return jsonReply("地球有多圓")
                }
                return failureResponse()
            }
            let result = await makeClient().correctSentence(sentence: "地球有多元")
            check(result == "地球有多圓", "expected corrected reply, got \(String(describing: result))")
            check(MockURLProtocol.requests(to: afm).isEmpty, "AFM should not be called")
            guard let req = MockURLProtocol.requests(to: primary).first else {
                check(false, "primary request not recorded")
                return
            }
            check(req.timeoutInterval > 3.0 && req.timeoutInterval <= 3.2,
                  "primary timeout \(req.timeoutInterval) not in (3.0, 3.2]")
        }

        // 2. Primary immediate failure (custom URL) => AFM fallback; AFM timeout >2.5 <=3
        await runTest("2 primary failure falls back to AFM") {
            setCustomEndpoints(primary: primary, afm: afm)
            MockURLProtocol.handler = { request in
                if request.url?.absoluteString == primary {
                    return failureResponse(status: 500)
                }
                if request.url?.absoluteString == afm {
                    return jsonReply("地球有多圓")
                }
                return failureResponse()
            }
            let result = await makeClient().correctSentence(sentence: "地球有多元")
            check(result == "地球有多圓", "expected AFM corrected reply, got \(String(describing: result))")
            check(MockURLProtocol.requests(to: primary).count == 1, "primary should be called once")
            guard let req = MockURLProtocol.requests(to: afm).first else {
                check(false, "AFM request not recorded")
                return
            }
            check(req.timeoutInterval > 2.5 && req.timeoutInterval <= 3.0,
                  "AFM timeout \(req.timeoutInterval) not in (2.5, 3.0]")
        }

        // 3. Thinking-only empty content => AFM fallback
        await runTest("3 thinking-only empty primary content falls back") {
            setCustomEndpoints(primary: primary, afm: afm)
            MockURLProtocol.handler = { request in
                if request.url?.absoluteString == primary {
                    return jsonReply("")
                }
                if request.url?.absoluteString == afm {
                    return jsonReply("地球有多圓")
                }
                return failureResponse()
            }
            let result = await makeClient().correctSentence(sentence: "地球有多元")
            check(result == "地球有多圓", "expected AFM reply after thinking-only primary, got \(String(describing: result))")
            check(MockURLProtocol.requests(to: afm).count == 1, "AFM should be called once")
        }

        // 4. All routes fail => nil
        await runTest("4 all routes fail returns nil") {
            setCustomEndpoints(primary: primary, afm: afm)
            MockURLProtocol.handler = { _ in failureResponse(status: 503) }
            let result = await makeClient().correctSentence(sentence: "地球有多元")
            check(result == nil, "expected nil, got \(String(describing: result))")
            check(MockURLProtocol.requests(to: primary).count == 1, "primary should be called once")
            check(MockURLProtocol.requests(to: afm).count == 1, "AFM should be called once")
        }

        // 5. Valid unchanged returns original, no AFM
        await runTest("5 unchanged valid reply returns original, no AFM") {
            setCustomEndpoints(primary: primary, afm: afm)
            MockURLProtocol.handler = { request in
                if request.url?.absoluteString == primary {
                    return jsonReply("地球有多圓")
                }
                return failureResponse()
            }
            let result = await makeClient().correctSentence(sentence: "地球有多圓")
            check(result == "地球有多圓", "expected original, got \(String(describing: result))")
            check(MockURLProtocol.requests(to: afm).isEmpty, "AFM should not be called")
        }

        // 6. Default 3 aliases, first 500 after ~1.1s => only one Spark call then AFM
        await runTest("6 slow first default alias stops Spark loop, falls back to AFM") {
            // Default URLs (resetState cleared customs and cache).
            let first = "http://192.168.31.128:8000/v1/chat/completions"
            let afmDefault = "http://127.0.0.1:1975/v1/chat/completions"
            MockURLProtocol.handler = { request in
                if request.url?.absoluteString == first {
                    Thread.sleep(forTimeInterval: 1.1)
                    return failureResponse(status: 500)
                }
                if request.url?.absoluteString == afmDefault {
                    return jsonReply("地球有多圓")
                }
                return failureResponse()
            }
            let result = await makeClient().correctSentence(sentence: "地球有多元")
            check(result == "地球有多圓", "expected AFM reply, got \(String(describing: result))")
            check(MockURLProtocol.requests(to: first).count == 1, "first alias should be called once")
            let sparkCalls = MockURLProtocol.requests().filter {
                $0.url.contains("192.168.31.128") || $0.url.contains("spark-727f") || $0.url.contains("100.88.14.123")
            }
            check(sparkCalls.count == 1, "expected exactly one Spark call, got \(sparkCalls.count)")
            check(MockURLProtocol.requests(to: afmDefault).count == 1, "AFM default should be called once")
        }

        // 7. DeepContext corrected fallback, primary 5s AFM 3s
        await runTest("7 deepContext falls back with 5s/3s budgets") {
            setCustomEndpoints(primary: primary, afm: afm)
            MockURLProtocol.handler = { request in
                if request.url?.absoluteString == primary {
                    return failureResponse(status: 500)
                }
                if request.url?.absoluteString == afm {
                    return jsonReply("匝道口")
                }
                return failureResponse()
            }
            let result = await makeClient().deepContextCorrectSentence(
                sentence: "紮到口",
                precedingContext: "塞車 道路 交通"
            )
            check(result == "匝道口", "expected deep-context AFM reply, got \(String(describing: result))")
            guard let p = MockURLProtocol.requests(to: primary).first else {
                check(false, "primary request not recorded"); return
            }
            guard let a = MockURLProtocol.requests(to: afm).first else {
                check(false, "AFM request not recorded"); return
            }
            check(p.timeoutInterval > 4.9 && p.timeoutInterval <= 5.0,
                  "deep primary timeout \(p.timeoutInterval) not in (4.9, 5.0]")
            check(a.timeoutInterval > 2.9 && a.timeoutInterval <= 3.0,
                  "deep AFM timeout \(a.timeoutInterval) not in (2.9, 3.0]")
        }

        // 8. Explicit marker: timeout >5 <=6 and 4s AFM; safe text or nil, no prompt assertion
        await runTest("8 explicit marker uses 6s/4s budgets") {
            setCustomEndpoints(primary: primary, afm: afm)
            MockURLProtocol.handler = { request in
                if request.url?.absoluteString == primary {
                    return failureResponse(status: 500)
                }
                if request.url?.absoluteString == afm {
                    // Return a same-length safe correction for the inner sentence if possible;
                    // harness accepts either a non-nil safe result or nil.
                    return jsonReply("地球有多圓")
                }
                return failureResponse()
            }
            let result = await makeClient().correctSentence(sentence: ">>地球有多元")
            // Do not assert prompt text; only that result is nil or a safe non-empty string.
            if let result {
                check(!result.isEmpty, "explicit result should be non-empty if present")
            }
            guard let p = MockURLProtocol.requests(to: primary).first else {
                check(false, "primary request not recorded"); return
            }
            guard let a = MockURLProtocol.requests(to: afm).first else {
                check(false, "AFM request not recorded"); return
            }
            check(p.timeoutInterval > 5.0 && p.timeoutInterval <= 6.0,
                  "explicit primary timeout \(p.timeoutInterval) not in (5.0, 6.0]")
            check(a.timeoutInterval > 3.9 && a.timeoutInterval <= 4.0,
                  "explicit AFM timeout \(a.timeoutInterval) not in (3.9, 4.0]")
        }

        // 9. Cancellation never starts AFM after cancelled
        await runTest("9 cancellation does not start AFM") {
            setCustomEndpoints(primary: primary, afm: afm)
            MockURLProtocol.handler = { request in
                if request.url?.absoluteString == primary {
                    Thread.sleep(forTimeInterval: 0.3)
                    return failureResponse(status: 503)
                }
                if request.url?.absoluteString == afm {
                    return jsonReply("地球有多圓")
                }
                return failureResponse()
            }
            let client = makeClient()
            let task = Task<String?, Never> {
                await client.correctSentence(sentence: "地球有多元")
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            task.cancel()
            let result = await task.value
            check(result == nil, "expected nil after cancellation, got \(String(describing: result))")
            // Give any erroneous fallback a brief chance to appear.
            try? await Task.sleep(nanoseconds: 100_000_000)
            check(MockURLProtocol.requests(to: afm).isEmpty, "AFM must not start after cancellation")
        }

        // Restore defaults for any subsequent use.
        resetState()

        if failures > 0 {
            print("RESULT: \(failures) assertion(s) failed")
            exit(1)
        }
        print("RESULT: all tests passed")
    }
}
