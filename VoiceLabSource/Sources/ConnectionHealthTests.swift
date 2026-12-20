import Foundation

private final class ConnectionHTTPFixture: URLProtocol {
    private static let lock = NSLock()
    private static var queued: [(Int, [String: String], Data)] = []
    private static var count = 0
    static var requests: Int {
        get { lock.lock(); defer { lock.unlock() }; return count }
        set { lock.lock(); defer { lock.unlock() }; count = newValue }
    }
    static var responses: [(Int, [String: String], Data)] {
        get { lock.lock(); defer { lock.unlock() }; return queued }
        set { lock.lock(); defer { lock.unlock() }; queued = newValue }
    }
    private static func next() -> (Int, [String: String], Data)? {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return queued.isEmpty ? nil : queued.removeFirst()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let reply = Self.next() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: reply.1)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.2)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor enum ConnectionHealthTests {
    static func run() async {
        func check(_ condition: Bool, _ name: String) { SelfTests.assert(condition, "connection HTTP: " + name) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConnectionHTTPFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: URL(string: "https://fixture.invalid/audio")!)
        func reply(_ status: Int, _ body: String, _ headers: [String: String] = [:]) -> (Int, [String: String], Data) {
            (status, headers, Data(body.utf8))
        }
        ConnectionHTTPFixture.requests = 0
        ConnectionHTTPFixture.responses = [reply(429, "{\"error\":{\"code\":\"insufficient_quota\"}}")]
        do { _ = try await StreamingHTTP.open(request, session: session, label: "fixture"); check(false, "quota must fail") }
        catch { check(ConnectionHTTPFixture.requests == 1, "quota 429 is terminal") }
        for code in ["credit_balance_exhausted", "api_key_spend_limit_exceeded", "project_spend_limit_exceeded"] {
            ConnectionHTTPFixture.requests = 0
            ConnectionHTTPFixture.responses = [reply(429, "{\"error\":{\"code\":\"\(code)\"}}")]
            do { _ = try await StreamingHTTP.open(request, session: session, label: "fixture"); check(false, "terminal quota must fail") }
            catch { check(ConnectionHTTPFixture.requests == 1, "terminal quota code \(code) is not retried") }
        }
        check(StreamingHTTP.delay(attempt: 0, retryAfter: "inf").isFinite, "malformed infinite delay remains finite")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        let future = formatter.string(from: Date().addingTimeInterval(60))
        check(StreamingHTTP.delay(attempt: 0, retryAfter: future) > 50, "HTTP date Retry-After is honored")
        ConnectionHTTPFixture.requests = 0
        ConnectionHTTPFixture.responses = [reply(429, "{}", ["Retry-After": "60"])]
        do { _ = try await StreamingHTTP.open(request, session: session, label: "fixture"); check(false, "long Retry-After must fail") }
        catch { check(ConnectionHTTPFixture.requests == 1, "long Retry-After is never shortened") }
        ConnectionHTTPFixture.requests = 0
        ConnectionHTTPFixture.responses = [reply(200, "first-successful-byte")]
        do {
            let (bytes, _) = try await StreamingHTTP.open(request, session: session, label: "fixture")
            var iterator = bytes.makeAsyncIterator()
            let byte = try await iterator.next()
            bytes.task.cancel()
            check(byte == UInt8(ascii: "f") && ConnectionHTTPFixture.requests == 1, "successful byte delivery is never replayed")
        } catch { check(false, "successful stream fixture failed") }
        ConnectionHTTPFixture.requests = 0
        ConnectionHTTPFixture.responses = [reply(429, "{}", ["Retry-After": "3"])]
        let pending = Task { try await StreamingHTTP.open(request, session: session, label: "fixture") }
        while ConnectionHTTPFixture.requests == 0 { await Task.yield() }
        pending.cancel()
        do { _ = try await pending.value; check(false, "cancel must fail") }
        catch { check(ConnectionHTTPFixture.requests == 1, "cancel prevents retry") }
        ConnectionHTTPFixture.requests = 0
        ConnectionHTTPFixture.responses = [reply(429, String(repeating: "x", count: 16_385)), reply(429, "{}", ["Retry-After": "0"]), reply(429, "{}", ["Retry-After": "0"])]
        do { _ = try await StreamingHTTP.open(request, session: session, label: "fixture"); check(false, "oversize body must fail eventually") }
        catch { check(ConnectionHTTPFixture.requests <= 3, "oversize error body remains bounded") }
        ConnectionHTTPFixture.requests = 0
        ConnectionHTTPFixture.responses = [reply(429, "{}", ["Retry-After": "0"]), reply(429, "{}", ["Retry-After": "0"]), reply(429, "{}", ["Retry-After": "0"])]
        do { _ = try await StreamingHTTP.open(request, session: session, label: "fixture"); check(false, "retry budget must exhaust") }
        catch { check(ConnectionHTTPFixture.requests == 3, "transient 429 obeys attempt budget") }
    }
}
