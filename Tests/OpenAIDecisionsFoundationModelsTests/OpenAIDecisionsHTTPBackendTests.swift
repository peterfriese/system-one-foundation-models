import Testing
import Foundation
import SystemOneCore
@testable import OpenAIDecisionsFoundationModels

// MARK: - Mock URLProtocol for OpenAIDecisionsHTTPBackendTests

final class MockOpenAIURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _responseQueue: [Result<(statusCode: Int, headers: [String: String], body: Data), any Error>] = []
    nonisolated(unsafe) private static var _recordedRequests: [URLRequest] = []

    static func reset() {
        lock.withLock {
            _responseQueue = []
            _recordedRequests = []
        }
    }

    static func enqueue(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        lock.withLock {
            _responseQueue.append(.success((statusCode, headers, body)))
        }
    }

    static var recordedRequests: [URLRequest] {
        lock.withLock { _recordedRequests }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.withLock {
            Self._recordedRequests.append(request)
        }

        let nextItem: Result<(statusCode: Int, headers: [String: String], body: Data), any Error>? = Self.lock.withLock {
            guard !Self._responseQueue.isEmpty else { return nil }
            return Self._responseQueue.removeFirst()
        }

        guard let next = nextItem else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        switch next {
        case .success(let item):
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://api.openai.com/v1/decisions")!,
                statusCode: item.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: item.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: item.body)
            client?.urlProtocolDidFinishLoading(self)

        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Test Suite

@Suite("OpenAI Decisions HTTP Backend Tests", .serialized)
struct OpenAIDecisionsHTTPBackendTests {

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockOpenAIURLProtocol.self]
        return URLSession(configuration: config)
    }

    private let sampleResponseJSON = """
    {
      "id": "dec-test-99",
      "object": "decision",
      "model": "gpt-6-luna",
      "answers": [
        {
          "name": "isSafe",
          "type": "predicate",
          "probability": 0.98,
          "confidence": 0.98
        }
      ],
      "usage": {
        "input_tokens": 42,
        "output_tokens": 0
      }
    }
    """.data(using: .utf8)!

    @Test("HTTP Backend injects Authorization, Organization, Project, and Client Request ID headers")
    func testHeaderInjection() async throws {
        MockOpenAIURLProtocol.reset()
        MockOpenAIURLProtocol.enqueue(
            statusCode: 200,
            headers: ["openai-processing-ms": "24.5"],
            body: sampleResponseJSON
        )

        let endpoint = OpenAIDecisionsEndpoint.hosted(
            organization: "org-apple-dev",
            project: "proj-triage",
            clientRequestID: "req-custom-123"
        )
        let backend = OpenAIDecisionsHTTPBackend(
            endpoint: endpoint,
            apiKey: "sk-test-secret-key-12345",
            session: makeSession()
        )

        let request = SystemOneRequest(
            state: "Check sanity",
            model: "gpt-6-luna",
            questions: ["isSafe": .noul(instructions: "Is safe?")]
        )

        let response = try await backend.evaluate(request: request)

        #expect(response.model == "gpt-6-luna")
        #expect(response.serverDurationMs == 24.5)
        #expect(response.answers["isSafe"]?.noul == 0.98)

        let recorded = MockOpenAIURLProtocol.recordedRequests
        #expect(recorded.count == 1)
        let sentRequest = recorded[0]
        #expect(sentRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-secret-key-12345")
        #expect(sentRequest.value(forHTTPHeaderField: "OpenAI-Organization") == "org-apple-dev")
        #expect(sentRequest.value(forHTTPHeaderField: "OpenAI-Project") == "proj-triage")
        #expect(sentRequest.value(forHTTPHeaderField: "X-Client-Request-Id") == "req-custom-123")
    }

    @Test("HTTP Backend throws missingAPIKey when no key is configured")
    func testMissingAPIKeyThrows() async throws {
        // Construct backend with empty key and isolated empty environmentOverride
        let backend = OpenAIDecisionsHTTPBackend(
            endpoint: .hosted(),
            apiKey: "   ",
            session: makeSession(),
            environmentOverride: [:]
        )

        let request = SystemOneRequest(
            state: "State",
            questions: ["test": .noul(instructions: "Test")]
        )

        await #expect(throws: SystemOneError.self) {
            try await backend.evaluate(request: request)
        }
    }

    @Test("HTTP Backend retries on HTTP 429 with Retry-After header")
    func testRetryAfter429Handling() async throws {
        MockOpenAIURLProtocol.reset()
        // Enqueue 429 with Retry-After: 0, followed by 200 OK
        MockOpenAIURLProtocol.enqueue(
            statusCode: 429,
            headers: ["Retry-After": "0"],
            body: """
            {"error": {"message": "Rate limit exceeded", "type": "rate_limit_error"}}
            """.data(using: .utf8)!
        )
        MockOpenAIURLProtocol.enqueue(
            statusCode: 200,
            headers: ["openai-processing-ms": "15.0"],
            body: sampleResponseJSON
        )

        let policy = RetryPolicy(maxAttempts: 2, initialDelay: .zero)
        let backend = OpenAIDecisionsHTTPBackend(
            endpoint: .hosted(),
            apiKey: "sk-test-retry",
            session: makeSession(),
            retryPolicy: policy
        )

        let request = SystemOneRequest(
            state: "Retry test",
            questions: ["isSafe": .noul(instructions: "Is safe?")]
        )

        let response = try await backend.evaluate(request: request)
        #expect(response.answers["isSafe"]?.noul == 0.98)
        #expect(MockOpenAIURLProtocol.recordedRequests.count == 2)
    }

    @Test("HTTP Backend does not retry non-retryable 401 Unauthorized")
    func testNonRetryable401() async throws {
        MockOpenAIURLProtocol.reset()
        MockOpenAIURLProtocol.enqueue(
            statusCode: 401,
            body: """
            {"error": {"message": "Invalid API key", "type": "invalid_request_error"}}
            """.data(using: .utf8)!
        )

        let policy = RetryPolicy(maxAttempts: 3, initialDelay: .zero)
        let backend = OpenAIDecisionsHTTPBackend(
            endpoint: .hosted(),
            apiKey: "sk-invalid",
            session: makeSession(),
            retryPolicy: policy
        )

        let request = SystemOneRequest(
            state: "Test",
            questions: ["isSafe": .noul(instructions: "Is safe?")]
        )

        do {
            _ = try await backend.evaluate(request: request)
            Issue.record("Expected authenticationFailed for 401")
        } catch let error as SystemOneError {
            if case .authenticationFailed(let message) = error {
                #expect(message.contains("Invalid API key"))
            } else {
                Issue.record("Expected .authenticationFailed, got: \(error)")
            }
        }

        // Should not have retried
        #expect(MockOpenAIURLProtocol.recordedRequests.count == 1)
    }

    @Test("HTTP Backend does not retry 403 Forbidden and throws authenticationFailed")
    func testNonRetryable403() async throws {
        MockOpenAIURLProtocol.reset()
        MockOpenAIURLProtocol.enqueue(
            statusCode: 403,
            body: """
            {"error": {"message": "Project access forbidden", "type": "permission_denied"}}
            """.data(using: .utf8)!
        )

        let policy = RetryPolicy(maxAttempts: 3, initialDelay: .zero)
        let backend = OpenAIDecisionsHTTPBackend(
            endpoint: .hosted(),
            apiKey: "sk-forbidden",
            session: makeSession(),
            retryPolicy: policy
        )

        let request = SystemOneRequest(
            state: "Test",
            questions: ["isSafe": .noul(instructions: "Is safe?")]
        )

        do {
            _ = try await backend.evaluate(request: request)
            Issue.record("Expected authenticationFailed for 403")
        } catch let error as SystemOneError {
            if case .authenticationFailed(let message) = error {
                #expect(message.contains("Project access forbidden"))
            } else {
                Issue.record("Expected .authenticationFailed, got: \(error)")
            }
        }

        #expect(MockOpenAIURLProtocol.recordedRequests.count == 1)
    }

    @Test("HTTP Backend fails fast on 429 with insufficient_quota without retrying")
    func testExhaustedQuotaDoesNotRetry() async throws {
        MockOpenAIURLProtocol.reset()
        MockOpenAIURLProtocol.enqueue(
            statusCode: 429,
            headers: ["Retry-After": "10"],
            body: """
            {
              "error": {
                "message": "You exceeded your current quota, please check your plan and billing details.",
                "type": "insufficient_quota",
                "param": null,
                "code": "insufficient_quota"
              }
            }
            """.data(using: .utf8)!
        )

        let policy = RetryPolicy(maxAttempts: 3, initialDelay: .zero)
        let backend = OpenAIDecisionsHTTPBackend(
            endpoint: .hosted(),
            apiKey: "sk-quota-exhausted",
            session: makeSession(),
            retryPolicy: policy
        )

        let request = SystemOneRequest(
            state: "Test",
            questions: ["isSafe": .noul(instructions: "Is safe?")]
        )

        do {
            _ = try await backend.evaluate(request: request)
            Issue.record("Expected quotaExceeded for insufficient_quota 429")
        } catch let error as SystemOneError {
            if case .quotaExceeded(let message) = error {
                #expect(message.contains("You exceeded your current quota"))
            } else {
                Issue.record("Expected .quotaExceeded, got: \(error)")
            }
        }

        // Verify it failed fast without retrying despite retryPolicy allowing 3 attempts
        #expect(MockOpenAIURLProtocol.recordedRequests.count == 1)
    }

    @Test("HTTP Backend with ProxyCredential suppresses master keys, exposes httpBody for signing, and rotates token per retry attempt")
    func testProxyCredentialAndPerAttemptTokenRotation() async throws {
        actor TokenCounter {
            private var count = 0
            private(set) var observedBodySizes: [Int] = []
            func next(bodySize: Int) -> String {
                count += 1
                observedBodySizes.append(bodySize)
                return "openai-appcheck-\(count)"
            }
        }

        MockOpenAIURLProtocol.reset()
        MockOpenAIURLProtocol.enqueue(
            statusCode: 429,
            headers: ["Retry-After": "0"],
            body: """
            {"error": {"message": "Rate limit exceeded", "type": "rate_limit_error"}}
            """.data(using: .utf8)!
        )
        MockOpenAIURLProtocol.enqueue(
            statusCode: 200,
            headers: ["openai-processing-ms": "14.0"],
            body: sampleResponseJSON
        )

        let counter = TokenCounter()
        let proxyURL = URL(string: "https://us-central1-myapp.cloudfunctions.net/openAIProxy")!
        let backend = OpenAIDecisionsHTTPBackend(
            endpoint: .custom(
                proxyURL,
                organization: "org-must-not-leak",
                project: "proj-must-not-leak",
                clientRequestID: "trace-openai-proxy"
            ),
            apiKey: "sk-must-not-leak-explicit",
            proxyCredential: .custom { req in
                let bodyCount = req.httpBody?.count ?? 0
                let tok = await counter.next(bodySize: bodyCount)
                req.setValue(tok, forHTTPHeaderField: "X-Firebase-AppCheck")
            },
            session: makeSession(),
            retryPolicy: RetryPolicy(maxAttempts: 2, initialDelay: .zero),
            environmentOverride: ["OPENAI_API_KEY": "sk-must-not-leak-env"]
        )

        let request = SystemOneRequest(
            state: "Proxy test",
            questions: ["isSafe": .noul(instructions: "Is safe?")]
        )

        let response = try await backend.evaluate(request: request)
        #expect(response.answers["isSafe"]?.noul == 0.98)

        let bodySizes = await counter.observedBodySizes
        #expect(bodySizes.count == 2)
        #expect(bodySizes.allSatisfy { $0 > 0 })

        let recorded = MockOpenAIURLProtocol.recordedRequests
        #expect(recorded.count == 2)
        #expect(recorded[0].url == proxyURL)
        #expect(recorded[0].value(forHTTPHeaderField: "Authorization") == nil)
        #expect(recorded[1].value(forHTTPHeaderField: "Authorization") == nil)
        #expect(recorded[0].value(forHTTPHeaderField: "OpenAI-Organization") == nil)
        #expect(recorded[0].value(forHTTPHeaderField: "OpenAI-Project") == nil)
        #expect(recorded[0].value(forHTTPHeaderField: "X-Client-Request-Id") == "trace-openai-proxy")
        #expect(recorded[0].value(forHTTPHeaderField: "X-Firebase-AppCheck") == "openai-appcheck-1")
        #expect(recorded[1].value(forHTTPHeaderField: "X-Firebase-AppCheck") == "openai-appcheck-2")
    }

    @Test("HTTP Backend with ProxyCredential rejects insecure remote HTTP endpoint")
    func testProxyCredentialRejectsRemoteHTTP() async throws {
        let insecureURL = URL(string: "http://remote-gateway.example.com/v1/decisions")!
        let backend = OpenAIDecisionsHTTPBackend(
            proxyEndpoint: insecureURL,
            credential: .bearer { "token" },
            session: makeSession()
        )

        let request = SystemOneRequest(
            state: "Test",
            questions: ["isSafe": .noul(instructions: "Is safe?")]
        )

        await #expect(throws: SystemOneError.self) {
            _ = try await backend.evaluate(request: request)
        }
    }
}
