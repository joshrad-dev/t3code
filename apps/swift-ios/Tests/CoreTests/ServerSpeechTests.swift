import AVFoundation
import Foundation
import XCTest
@testable import T3Code

@MainActor
final class ServerSpeechTests: XCTestCase {
    func testEncodePcmRequestMatchesTypeScriptBinaryFramingByteForByte() throws {
        // Two IEEE-754 little-endian Float32 samples: 1.0 and -0.5.
        let pcm = Data([0x00, 0x00, 0x80, 0x3F, 0x00, 0x00, 0x00, 0xBF])
        let encoded = try SpeechWireCodec.encodePcmRequest(pcmFloat32: pcm, options: .default)

        let expectedJSON = #"{"speechCustomWords":[],"speechLanguage":"auto","speechRemoveFillerWords":true,"speechSilenceFiltering":true,"speechTranslateToEnglish":false}"#
        let expectedMetadata = Data(expectedJSON.utf8)
        XCTAssertEqual(expectedMetadata.count, 142)
        XCTAssertEqual(encoded.count, 154)
        XCTAssertEqual(Array(encoded.prefix(4)), [142, 0, 0, 0])
        XCTAssertEqual(Data(encoded[4..<(4 + 142)]), expectedMetadata)
        XCTAssertEqual(Data(encoded[(4 + 142)...]), pcm)

        let decoded = try SpeechWireCodec.decodePcmRequest(encoded)
        XCTAssertEqual(decoded.options, .default)
        XCTAssertEqual(decoded.pcmFloat32, pcm)
    }

    func testEncodePcmRequestRejectsEmptyOrMisalignedPCM() {
        XCTAssertThrowsError(try SpeechWireCodec.encodePcmRequest(pcmFloat32: Data())) { error in
            XCTAssertEqual(error as? SpeechRequestError, .emptyAudio)
        }
        XCTAssertThrowsError(try SpeechWireCodec.encodePcmRequest(pcmFloat32: Data([1, 2, 3]))) { error in
            XCTAssertEqual(error as? SpeechRequestError, .invalidPCMAlignment)
        }
    }

    func testEnvironmentAPITranscribeSpeechPostsOctetStreamAndDecodesText() async throws {
        let environment = Environment(
            id: "env-speech",
            label: "Studio",
            httpBaseURL: URL(string: "https://studio.example")!,
            webSocketBaseURL: URL(string: "wss://studio.example")!
        )
        let credentials = InMemoryCredentialStore(credentials: [
            environment.id: EnvironmentCredential(accessToken: "bearer-speech"),
        ])
        let transport = SpeechRecordingHTTPTransport(responseText: "Fix the iPad layout")
        let api = EnvironmentAPI(transport: transport, credentials: credentials)
        let pcm = Data([0x00, 0x00, 0x80, 0x3F, 0x00, 0x00, 0x00, 0xBF])

        let text = try await api.transcribeSpeech(
            pcmFloat32: pcm,
            options: SpeechTranscriptionOptions(
                speechLanguage: "en",
                speechCustomWords: [.init(term: "T3Code", aliases: ["tee three code"])],
                speechHints: ["GhosttyKit"]
            ),
            environment: environment
        )
        XCTAssertEqual(text, "Fix the iPad layout")

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/voice/transcribe")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer bearer-speech")

        let body = try XCTUnwrap(request.httpBody)
        let decoded = try SpeechWireCodec.decodePcmRequest(body)
        XCTAssertEqual(decoded.pcmFloat32, pcm)
        XCTAssertEqual(decoded.options.speechLanguage, "en")
        XCTAssertEqual(decoded.options.speechCustomWords.first?.term, "T3Code")
        XCTAssertEqual(decoded.options.speechHints, ["GhosttyKit"])
    }

    func testServerVoiceInputAdapterUsesServerFirstAndFallsBackOnFailure() async throws {
        let fakeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("speech-test-\(UUID().uuidString).caf")
        let fakePCM = Data([0x00, 0x00, 0x80, 0x3F, 0x00, 0x00, 0x00, 0x00])

        // 1. Server succeeds -> fallback.transcribe is never called.
        let fallback1 = StubVoiceFallbackAdapter(transcript: "fallback text")
        var uploadedPCM: Data?
        let adapter1 = ServerVoiceInputAdapter(
            fallback: fallback1,
            decodePCM: { _ in fakePCM },
            transcribe: { data in
                uploadedPCM = data
                return "  server transcript  "
            }
        )
        let serverResult = try await adapter1.transcribe(recordingURL: fakeURL)
        XCTAssertEqual(serverResult, "server transcript")
        XCTAssertEqual(uploadedPCM, fakePCM)
        XCTAssertEqual(fallback1.transcribeCallCount, 0)

        // 2. Server fails (e.g., speech_unavailable / unconfigured host) -> falls back transparently.
        let fallback2 = StubVoiceFallbackAdapter(transcript: "on-device transcript")
        let adapter2 = ServerVoiceInputAdapter(
            fallback: fallback2,
            decodePCM: { _ in fakePCM },
            transcribe: { _ in
                throw HTTPError.status(400, message: "speech_unavailable", traceID: nil)
            }
        )
        let fallbackResult = try await adapter2.transcribe(recordingURL: fakeURL)
        XCTAssertEqual(fallbackResult, "on-device transcript")
        XCTAssertEqual(fallback2.transcribeCallCount, 1)

        // 3. Explicit cancellation propagates without invoking fallback.
        let fallback3 = StubVoiceFallbackAdapter(transcript: "should not run")
        let adapter3 = ServerVoiceInputAdapter(
            fallback: fallback3,
            decodePCM: { _ in fakePCM },
            transcribe: { _ in throw CancellationError() }
        )
        do {
            _ = try await adapter3.transcribe(recordingURL: fakeURL)
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertEqual(fallback3.transcribeCallCount, 0)
        }
    }

    func testExtract16kHzMonoFloat32PCMResamplesStereoAudioFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("speech-resample-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }

        let sourceFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let file = try AVAudioFile(forWriting: url, settings: sourceFormat.settings)
        // Write 0.1s (4,800 frames at 48 kHz) of a clean sine tone.
        let frameCount: AVAudioFrameCount = 4_800
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        for channel in 0..<2 {
            let ptr = try XCTUnwrap(buffer.floatChannelData?[channel])
            for i in 0..<Int(frameCount) {
                ptr[i] = sin(2.0 * .pi * 440.0 * Float(i) / 48_000.0) * 0.25
            }
        }
        try file.write(from: buffer)

        let pcm = try ServerVoiceInputAdapter.extract16kHzMonoFloat32PCM(from: url)
        XCTAssertFalse(pcm.isEmpty)
        XCTAssertEqual(pcm.count % 4, 0)
        // 0.1s at 16 kHz mono Float32 ≈ 1,600 samples = 6,400 bytes (allow filter tail tolerance).
        let sampleCount = pcm.count / 4
        XCTAssertGreaterThan(sampleCount, 1_400)
        XCTAssertLessThan(sampleCount, 1_900)
    }

    func testForkThreadDispatchesSideChatAndEnforcesCapability() async throws {
        // 1. Supported host dispatches thread.fork with sideChat: true and latest_stable sourcePoint.
        let supportedSocket = SideChatForkConnection()
        let supportedClient = makeClient(connection: supportedSocket, supportsSideChats: true)
        _ = try await supportedClient.forkThread(
            sourceThreadID: "parent-1",
            targetThreadID: "side-1",
            title: "Side chat",
            sideChat: true
        )
        await supportedClient.disconnect()

        let dispatched = await supportedSocket.dispatchedPayloads
        XCTAssertEqual(dispatched.count, 1)
        XCTAssertEqual(dispatched.first?["type"], .string("thread.fork"))
        XCTAssertEqual(dispatched.first?["sourceThreadId"], .string("parent-1"))
        XCTAssertEqual(dispatched.first?["targetThreadId"], .string("side-1"))
        XCTAssertEqual(dispatched.first?["sideChat"], .bool(true))
        XCTAssertEqual(dispatched.first?["sourcePoint"]?["type"], .string("latest_stable"))

        // 2. Host without sideChats capability fails before dispatching.
        let unsupportedSocket = SideChatForkConnection()
        let unsupportedClient = makeClient(connection: unsupportedSocket, supportsSideChats: false)
        do {
            _ = try await unsupportedClient.forkThread(
                sourceThreadID: "parent-1",
                targetThreadID: "side-2",
                sideChat: true
            )
            XCTFail("Expected unsupported side chat error")
        } catch {
            let calls = await unsupportedSocket.dispatchedPayloads
            XCTAssertTrue(calls.isEmpty)
        }
        await unsupportedClient.disconnect()
    }

    private func makeClient(
        connection: SideChatForkConnection,
        supportsSideChats: Bool
    ) -> T3Client {
        let environment = Environment(
            id: "env-sidechat",
            label: "Studio",
            httpBaseURL: URL(string: "https://studio.example")!,
            webSocketBaseURL: URL(string: "wss://studio.example")!
        )
        return T3Client(
            environment: environment,
            credentialStore: InMemoryCredentialStore(credentials: [
                environment.id: EnvironmentCredential(accessToken: "token"),
            ]),
            httpTransport: SideChatDescriptorTransport(supportsSideChats: supportsSideChats),
            webSocketConnector: SideChatForkConnector(connection: connection)
        )
    }
}

private actor SpeechRecordingHTTPTransport: HTTPTransport {
    private let responseText: String
    private(set) var requests: [URLRequest] = []

    init(responseText: String) {
        self.responseText = responseText
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let body = try JSONEncoder.t3.encode(SpeechTranscriptionResult(text: responseText))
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

@MainActor
private final class StubVoiceFallbackAdapter: FeatureVoiceInputAdapter {
    let isSupported = true
    let localeIdentifier = "en-US"
    private let transcript: String
    private(set) var transcribeCallCount = 0

    init(transcript: String) {
        self.transcript = transcript
    }

    func prepare() async throws {}
    func requestMicrophonePermission() async -> FeatureVoiceMicrophonePermission { .granted }
    func startRecording(maximumDuration: TimeInterval) throws {}
    func stopRecording() async throws -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("stub.caf")
    }
    func transcribe(recordingURL: URL) async throws -> String {
        transcribeCallCount += 1
        return transcript
    }
    func cancelTranscription() async {}
    func cleanup() async {}
}

private struct SideChatDescriptorTransport: HTTPTransport {
    let supportsSideChats: Bool

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body: Data
        if request.url?.path == "/.well-known/t3/environment" {
            body = try JSONEncoder.t3.encode(JSONValue.object([
                "environmentId": .string("env-sidechat"),
                "label": .string("Studio"),
                "platform": .object(["os": .string("darwin"), "arch": .string("arm64")]),
                "serverVersion": .string("1.0.0"),
                "orchestrationProtocolVersion": .number(2),
                "capabilities": .object([
                    "repositoryIdentity": .bool(false),
                    "sideChats": .bool(supportsSideChats),
                ]),
            ]))
        } else {
            body = Data(#"{"ticket":"sidechat-ticket","expiresAt":"2099-01-01T00:00:00.000Z"}"#.utf8)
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

private struct SideChatForkConnector: WebSocketConnecting {
    let connection: SideChatForkConnection
    func connect(to _: URL) async throws -> any WebSocketConnection { connection }
}

private actor SideChatForkConnection: WebSocketConnection {
    private(set) var dispatchedPayloads: [JSONValue] = []
    private var responses: [Data] = []
    private var receiver: CheckedContinuation<Data, Error>?

    func send(_ data: Data) throws {
        let request = try JSONDecoder.t3.decode(JSONValue.self, from: data)
        guard let tag = request["tag"]?.stringValue,
              case let .number(rawID) = request["id"] else { return }
        let id = Int(rawID)
        if tag == RPCMethod.dispatchCommand.rawValue, let payload = request["payload"] {
            dispatchedPayloads.append(payload)
        }
        try enqueue(.object([
            "_tag": .string("Exit"),
            "requestId": .number(Double(id)),
            "exit": .object([
                "_tag": .string("Success"),
                "value": .object(["sequence": .number(1)]),
            ]),
        ]))
    }

    func receive() async throws -> Data {
        if !responses.isEmpty { return responses.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func close() {
        receiver?.resume(throwing: CancellationError())
        receiver = nil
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
