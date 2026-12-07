import AVFoundation
import Foundation
import OSLog
import UIKit

private let serverVoiceLogger = Logger(
    subsystem: "com.t3tools.t3code",
    category: "ServerVoiceInput"
)

/// Voice input adapter that records once, resamples to 16 kHz mono Float32 PCM
/// for the server's `POST /api/voice/transcribe` endpoint, and transparently
/// falls back to the local on-device adapter (`LegacyAppleVoiceInputAdapter`
/// on iOS 16.1–25 or `AppleVoiceInputAdapter` on iOS 26+) if server STT fails
/// or is unconfigured on the host.
@MainActor
final class ServerVoiceInputAdapter: FeatureVoiceInputAdapter {
    typealias ServerTranscribeHandler = @MainActor (Data) async throws -> String
    typealias PCMDecoder = @Sendable (URL) throws -> Data

    private let fallback: any FeatureVoiceInputAdapter
    private let transcribeHandler: ServerTranscribeHandler
    private let decodePCM: PCMDecoder
    private let fileManager: FileManager

    private var fallbackPrepared = false
    private var activeServerTask: Task<String, Error>?

    // Used only when `fallback.isSupported == false` so server STT still works
    // on locales without Apple's on-device speech recognizer.
    private var localEngine: AVAudioEngine?
    private var localWriter: AppleVoiceRecordingWriter?
    private var localRecordingURL: URL?
    private var ownedLocalURLs = Set<URL>()
    private var localPreviousIdleTimerDisabled: Bool?
    private var localAudioSessionActive = false

    var isSupported: Bool { true }
    var localeIdentifier: String { fallback.localeIdentifier }

    init(
        fallback: any FeatureVoiceInputAdapter,
        transcribe: @escaping ServerTranscribeHandler
    ) {
        self.fallback = fallback
        self.transcribeHandler = transcribe
        self.decodePCM = Self.extract16kHzMonoFloat32PCM(from:)
        self.fileManager = .default
    }

    init(
        fallback: any FeatureVoiceInputAdapter,
        fileManager: FileManager = .default,
        decodePCM: @escaping PCMDecoder,
        transcribe: @escaping ServerTranscribeHandler
    ) {
        self.fallback = fallback
        self.transcribeHandler = transcribe
        self.decodePCM = decodePCM
        self.fileManager = fileManager
    }

    func prepare() async throws {
        guard fallback.isSupported else {
            fallbackPrepared = false
            return
        }
        do {
            try await fallback.prepare()
            fallbackPrepared = true
        } catch {
            // Do not block server transcription when on-device speech is unavailable.
            fallbackPrepared = false
            serverVoiceLogger.info(
                "On-device voice fallback unavailable during prepare; continuing with server STT: \(error, privacy: .public)"
            )
        }
    }

    func requestMicrophonePermission() async -> FeatureVoiceMicrophonePermission {
        if fallback.isSupported, fallbackPrepared {
            let permission = await fallback.requestMicrophonePermission()
            if permission == .granted {
                return .granted
            }
        }
        return await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted ? .granted : .denied)
            }
        }
    }

    func startRecording(maximumDuration: TimeInterval) throws {
        if fallback.isSupported {
            try fallback.startRecording(maximumDuration: maximumDuration)
            return
        }
        try startLocalRecording(maximumDuration: maximumDuration)
    }

    func stopRecording() async throws -> URL {
        if fallback.isSupported {
            return try await fallback.stopRecording()
        }
        return try stopLocalRecording()
    }

    func transcribe(recordingURL: URL) async throws -> String {
        try Task.checkCancellation()
        let decodePCM = self.decodePCM
        let serverTask = Task<String, Error> { @MainActor in
            let pcmData = try await Task.detached(priority: .userInitiated) {
                try decodePCM(recordingURL)
            }.value
            try Task.checkCancellation()
            return try await self.transcribeHandler(pcmData)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        activeServerTask = serverTask
        defer {
            if activeServerTask == serverTask {
                activeServerTask = nil
            }
        }

        do {
            return try await withTaskCancellationHandler {
                try await serverTask.value
            } onCancel: {
                serverTask.cancel()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            serverVoiceLogger.info(
                "Server voice transcription failed; falling back to on-device recognizer: \(error, privacy: .public)"
            )
            guard fallback.isSupported else {
                throw error
            }
            if !fallbackPrepared {
                try await fallback.prepare()
                fallbackPrepared = true
            }
            return try await fallback.transcribe(recordingURL: recordingURL)
        }
    }

    func cancelTranscription() async {
        activeServerTask?.cancel()
        activeServerTask = nil
        await fallback.cancelTranscription()
    }

    func cleanup() async {
        activeServerTask?.cancel()
        activeServerTask = nil
        stopLocalEngine()
        for url in ownedLocalURLs {
            try? fileManager.removeItem(at: url)
        }
        ownedLocalURLs.removeAll()
        localRecordingURL = nil
        await fallback.cleanup()
    }

    /// Reads any `AVAudioFile`-readable recording (such as `.caf`) and resamples it
    /// to little-endian 16 kHz mono IEEE 754 Float32 PCM bytes for `POST /api/voice/transcribe`.
    nonisolated static func extract16kHzMonoFloat32PCM(from url: URL) throws -> Data {
        let inputFile = try AVAudioFile(forReading: url)
        let inputFormat = inputFile.processingFormat
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw SpeechRequestError.emptyAudio
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: SpeechWireCodec.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw SpeechRequestError.invalidPCMAlignment
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw SpeechRequestError.invalidPCMAlignment
        }

        let inputChunkFrames: AVAudioFrameCount = 4096
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: inputFormat,
            frameCapacity: inputChunkFrames
        ) else {
            throw SpeechRequestError.invalidPCMAlignment
        }
        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let outputChunkFrames = max(AVAudioFrameCount(1024), AVAudioFrameCount(ceil(Double(inputChunkFrames) * ratio)) + 64)
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputChunkFrames
        ) else {
            throw SpeechRequestError.invalidPCMAlignment
        }

        var pcmData = Data()
        var reachedEOF = false
        var readError: Error?

        while pcmData.count < SpeechWireCodec.maxPCMBytes {
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = inputFile.length - inputFile.framePosition
                if remaining <= 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let framesToRead = AVAudioFrameCount(min(Int64(inputChunkFrames), remaining))
                do {
                    try inputFile.read(into: inputBuffer, frameCount: framesToRead)
                    if inputBuffer.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inputBuffer
                } catch {
                    readError = error
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }

            if let readError {
                throw readError
            }
            if status == .error, let conversionError {
                throw conversionError
            }

            let frameCount = Int(outputBuffer.frameLength)
            if frameCount > 0, let channelData = outputBuffer.floatChannelData?[0] {
                let remainingBytes = SpeechWireCodec.maxPCMBytes - pcmData.count
                let maxSamples = remainingBytes / MemoryLayout<Float32>.size
                let sampleCount = min(frameCount, maxSamples)
                if sampleCount > 0 {
                    let bufferPointer = UnsafeBufferPointer(start: channelData, count: sampleCount)
                    pcmData.append(UnsafeBufferPointer(
                        start: UnsafeRawPointer(bufferPointer.baseAddress!).assumingMemoryBound(to: UInt8.self),
                        count: sampleCount * MemoryLayout<Float32>.size
                    ))
                }
            }

            if status == .endOfStream || (reachedEOF && frameCount == 0) {
                break
            }
        }

        guard !pcmData.isEmpty else {
            throw SpeechRequestError.emptyAudio
        }
        return pcmData
    }

    private func startLocalRecording(maximumDuration: TimeInterval) throws {
        stopLocalEngine()
        let url = fileManager.temporaryDirectory
            .appendingPathComponent("t3-server-voice-\(UUID().uuidString)")
            .appendingPathExtension("caf")
        ownedLocalURLs.insert(url)
        localRecordingURL = url

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
        try session.setActive(true)
        localAudioSessionActive = true

        let engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            stopLocalEngine()
            throw AppleVoiceInputError.noMicrophoneInput
        }
        let writer = try AppleVoiceRecordingWriter(
            url: url,
            fileFormat: inputFormat,
            maximumDuration: maximumDuration
        )
        writer.install(on: engine.inputNode, format: inputFormat)
        engine.prepare()
        try engine.start()
        localEngine = engine
        localWriter = writer
        if localPreviousIdleTimerDisabled == nil {
            localPreviousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func stopLocalRecording() throws -> URL {
        guard let url = localRecordingURL else {
            throw AppleVoiceInputError.recordingFailed
        }
        stopLocalEngine()
        return url
    }

    private func stopLocalEngine() {
        if let engine = localEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            localEngine = nil
        }
        localWriter?.finish()
        localWriter = nil
        if let previous = localPreviousIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = previous
            localPreviousIdleTimerDisabled = nil
        }
        if localAudioSessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            localAudioSessionActive = false
        }
    }
}
