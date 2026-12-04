import Foundation
import XCTest
@testable import T3Code

@MainActor
final class T3ClientTierOneTests: XCTestCase {
    func testProbeSucceedsOnLiveSocketAndTimesOutOrFailsWhenUnavailable() async throws {
        // 1. Disconnected client fails immediately without connecting.
        let idleConnection = TierOneTestConnection()
        let idleClient = makeClient(connection: idleConnection)
        do {
            try await idleClient.probe(timeout: .milliseconds(50))
            XCTFail("Expected disconnected error")
        } catch RPCError.disconnected {
            let calls = await idleConnection.calls
            XCTAssertTrue(calls.isEmpty)
        }

        // 2. Live connection answering server.probe succeeds.
        let healthyConnection = TierOneTestConnection(probeBehavior: .succeed)
        let healthyClient = makeClient(connection: healthyConnection)
        await healthyClient.connect()
        _ = try await healthyClient.waitForConnection(after: nil)
        try await healthyClient.probe(timeout: .seconds(1))
        let healthyTags = await healthyConnection.calls.map(\.tag)
        XCTAssertEqual(healthyTags, [RPCMethod.serverProbe.rawValue])
        await healthyClient.disconnect()

        // 3. Silent live connection times out at the caller's deadline.
        let silentConnection = TierOneTestConnection(probeBehavior: .hang)
        let silentClient = makeClient(connection: silentConnection)
        await silentClient.connect()
        _ = try await silentClient.waitForConnection(after: nil)
        do {
            try await silentClient.probe(timeout: .milliseconds(40))
            XCTFail("Expected responseTimedOut")
        } catch RPCError.responseTimedOut {
            let tags = await silentConnection.calls.map(\.tag)
            XCTAssertEqual(tags, [RPCMethod.serverProbe.rawValue])
        }
        await silentClient.disconnect()
    }

    func testInterruptDispatchesThreadStopWhenSupported() async throws {
        let connection = TierOneTestConnection()
        let client = makeClient(
            connection: connection,
            capabilities: ["threadStop": .bool(true), "threadForceStop": .bool(true)]
        )
        _ = try await client.interrupt(threadID: "thread-1")
        await client.disconnect()

        let calls = await connection.calls
        XCTAssertEqual(calls.map(\.tag), [RPCMethod.dispatchCommand.rawValue])
        XCTAssertEqual(calls.first?.payload["type"], .string("thread.stop"))
        XCTAssertEqual(calls.first?.payload["threadId"], .string("thread-1"))
    }

    func testForceStopThreadCallsRPCWhenSupportedAndFallsBackWithoutCapability() async throws {
        // 1. Supported server calls orchestration.forceStopThread with runId.
        let modernConnection = TierOneTestConnection()
        let modernClient = makeClient(
            connection: modernConnection,
            capabilities: ["threadStop": .bool(true), "threadForceStop": .bool(true)]
        )
        try await modernClient.forceStopThread(threadID: "thread-1", runID: "run-9")
        await modernClient.disconnect()

        let modernCalls = await modernConnection.calls
        XCTAssertEqual(modernCalls.map(\.tag), ["orchestration.forceStopThread"])
        XCTAssertEqual(modernCalls.first?.payload["threadId"], .string("thread-1"))
        XCTAssertEqual(modernCalls.first?.payload["runId"], .string("run-9"))

        // 2. Server without threadForceStop falls back to thread.stop when runID is nil.
        let fallbackConnection = TierOneTestConnection()
        let fallbackClient = makeClient(
            connection: fallbackConnection,
            capabilities: ["threadStop": .bool(true), "threadForceStop": .bool(false)]
        )
        try await fallbackClient.forceStopThread(threadID: "thread-1", runID: nil)
        await fallbackClient.disconnect()

        let fallbackCalls = await fallbackConnection.calls
        XCTAssertEqual(fallbackCalls.map(\.tag), [RPCMethod.dispatchCommand.rawValue])
        XCTAssertEqual(fallbackCalls.first?.payload["type"], .string("thread.stop"))
    }

    func testPromptSuggestionsStreamsSuggestionAndClearEvents() async throws {
        let connection = TierOneTestConnection()
        let client = makeClient(connection: connection)
        let stream = try await client.promptSuggestions(threadID: "thread-42")
        var iterator = stream.makeAsyncIterator()

        let first = try await iterator.next()
        XCTAssertEqual(
            first,
            OrchestrationV2PromptSuggestion(runId: "run-1", text: "Run the unit tests")
        )
        let cleared = try await iterator.next()
        XCTAssertEqual(cleared, Optional<OrchestrationV2PromptSuggestion>.none)

        let calls = await connection.calls
        XCTAssertEqual(calls.map(\.tag), ["orchestration.subscribePromptSuggestion"])
        XCTAssertEqual(calls.first?.payload["threadId"], .string("thread-42"))
        await client.disconnect()
    }

    private func makeClient(
        connection: TierOneTestConnection,
        capabilities: [String: JSONValue] = [:]
    ) -> T3Client {
        let environment = Environment(
            id: "environment-1",
            label: "Studio",
            httpBaseURL: URL(string: "https://studio.example")!,
            webSocketBaseURL: URL(string: "wss://studio.example")!
        )
        return T3Client(
            environment: environment,
            credentialStore: InMemoryCredentialStore(credentials: [
                environment.id: EnvironmentCredential(accessToken: "token"),
            ]),
            httpTransport: TierOneHTTPTransport(capabilities: capabilities),
            webSocketConnector: TierOneConnector(connection: connection)
        )
    }
}

private struct TierOneHTTPTransport: HTTPTransport {
    let capabilities: [String: JSONValue]

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body: Data
        if request.url?.path == "/.well-known/t3/environment" {
            var caps = capabilities
            caps["repositoryIdentity"] = caps["repositoryIdentity"] ?? .bool(false)
            body = try JSONEncoder.t3.encode(JSONValue.object([
                "environmentId": .string("environment-1"),
                "label": .string("Studio"),
                "platform": .object(["os": .string("darwin"), "arch": .string("arm64")]),
                "serverVersion": .string("1.0.0"),
                "orchestrationProtocolVersion": .number(2),
                "capabilities": .object(caps),
            ]))
        } else {
            body = Data(#"{"ticket":"tier1-ticket","expiresAt":"2099-01-01T00:00:00.000Z"}"#.utf8)
        }
        return (
            body,
            HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
        )
    }
}

private struct TierOneConnector: WebSocketConnecting {
    let connection: TierOneTestConnection
    func connect(to _: URL) async throws -> any WebSocketConnection { connection }
}

private actor TierOneTestConnection: WebSocketConnection {
    enum ProbeBehavior { case succeed, hang }
    struct Call: Sendable { let tag: String; let payload: JSONValue }

    private let probeBehavior: ProbeBehavior
    private(set) var calls: [Call] = []
    private var responses: [Data] = []
    private var receiver: CheckedContinuation<Data, Error>?

    init(probeBehavior: ProbeBehavior = .succeed) {
        self.probeBehavior = probeBehavior
    }

    func send(_ data: Data) throws {
        let request = try JSONDecoder.t3.decode(JSONValue.self, from: data)
        guard let tag = request["tag"]?.stringValue,
              case let .number(rawID) = request["id"] else { return }
        let id = Int(rawID)
        let payload = request["payload"] ?? .object([:])
        calls.append(.init(tag: tag, payload: payload))

        switch tag {
        case RPCMethod.serverProbe.rawValue:
            if probeBehavior == .succeed {
                try reply(id: id, value: .object(["serverTime": .string("2026-12-03T16:00:00.000Z")]))
            }
        case RPCMethod.dispatchCommand.rawValue:
            try reply(id: id, value: .object(["sequence": .number(1)]))
        case "orchestration.forceStopThread":
            try reply(id: id, value: .object([
                "outcome": .string("killed"),
                "sharedWithThreadIds": .array([]),
            ]))
        case "orchestration.subscribePromptSuggestion":
            try enqueue(.object([
                "_tag": .string("Chunk"),
                "requestId": .number(Double(id)),
                "values": .array([
                    .object(["runId": .string("run-1"), "text": .string("Run the unit tests")]),
                    .null,
                ]),
            ]))
        default:
            try reply(id: id, value: .object([:]))
        }
    }

    func receive() async throws -> Data {
        if !responses.isEmpty { return responses.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func close() {
        receiver?.resume(throwing: CancellationError())
        receiver = nil
    }

    private func reply(id: Int, value: JSONValue) throws {
        try enqueue(.object([
            "_tag": .string("Exit"),
            "requestId": .number(Double(id)),
            "exit": .object([
                "_tag": .string("Success"),
                "value": value,
            ]),
        ]))
    }

    private func enqueue(_ value: JSONValue) throws {
        let data = try JSONEncoder.t3.encode(value)
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: data)
        } else {
            responses.append(data)
        }
    }
}
