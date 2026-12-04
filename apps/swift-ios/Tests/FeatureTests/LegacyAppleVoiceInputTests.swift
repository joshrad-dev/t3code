import AVFoundation
import Foundation
import Speech
import Testing
@testable import T3Code

@Suite("iOS 16 legacy voice input")
@MainActor
struct LegacyAppleVoiceInputTests {
    @Test
    func legacyFactoryFallsBackToUnsupportedWhenRecognizerIsUnavailable() {
        let adapter = FeatureVoiceInputAdapterFactory.makeLegacy(
            locale: Locale(identifier: "en-US"),
            recognizerFactory: { _ in nil }
        )
        #expect(!adapter.isSupported)
    }

    @Test
    func legacyAdapterRequestsSpeechAndMicrophonePermissionsAndTranscribes() async throws {
        var speechRequested = false
        var micRequested = false
        var recordedURL: URL?

        let adapter = LegacyAppleVoiceInputAdapter(
            localeIdentifier: "en-US",
            currentSpeechAuthorizationStatus: { .notDetermined },
            requestSpeechAuthorization: {
                speechRequested = true
                return .authorized
            },
            requestMicrophonePermission: {
                micRequested = true
                return true
            },
            isRecognizerAvailable: { true },
            startRecording: { url, duration in
                #expect(duration == 5 * 60)
                try Data("pcm".utf8).write(to: url)
                recordedURL = url
            },
            stopRecording: {},
            transcribe: { url in
                #expect(url == recordedURL)
                return "  Ship the fix  \n"
            }
        )

        #expect(adapter.isSupported)
        try await adapter.prepare()
        #expect(speechRequested)

        let permission = await adapter.requestMicrophonePermission()
        #expect(permission == .granted)
        #expect(micRequested)

        try adapter.startRecording(maximumDuration: 5 * 60)
        let url = try await adapter.stopRecording()
        #expect(FileManager.default.fileExists(atPath: url.path))

        let transcript = try await adapter.transcribe(recordingURL: url)
        #expect(transcript == "Ship the fix")

        await adapter.cleanup()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: [SFSpeechRecognizerAuthorizationStatus.denied, .restricted])
    func deniedOrRestrictedSpeechAuthorizationMapsToDeniedPermission(
        status: SFSpeechRecognizerAuthorizationStatus
    ) async throws {
        var micRequested = false
        let adapter = LegacyAppleVoiceInputAdapter(
            currentSpeechAuthorizationStatus: { status },
            requestSpeechAuthorization: {
                Issue.record("Should not re-request already decided speech permission")
                return status
            },
            requestMicrophonePermission: {
                micRequested = true
                return true
            },
            transcribe: { _ in "" }
        )

        try await adapter.prepare()
        let permission = await adapter.requestMicrophonePermission()
        #expect(permission == .denied)
        #expect(!micRequested)
    }

    @Test
    func unavailableRecognizerThrowsUnavailableOnPrepare() async {
        let adapter = LegacyAppleVoiceInputAdapter(
            currentSpeechAuthorizationStatus: { .authorized },
            requestSpeechAuthorization: { .authorized },
            requestMicrophonePermission: { true },
            isRecognizerAvailable: { false },
            transcribe: { _ in "" }
        )

        await #expect(throws: AppleVoiceInputError.unavailable) {
            try await adapter.prepare()
        }
    }

    @Test
    func recordingWriterRespectsMaximumDurationAndClosesFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("t3-voice-writer-test-\(UUID().uuidString)")
            .appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: url) }

        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let writer = try AppleVoiceRecordingWriter(url: url, fileFormat: format, maximumDuration: 0.25)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        writer.append(buffer)
        writer.finish()

        let reader = try AVAudioFile(forReading: url)
        #expect(reader.length == 4_000)
    }
}
