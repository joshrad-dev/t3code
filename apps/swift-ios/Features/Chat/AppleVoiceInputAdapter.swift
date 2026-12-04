import AVFoundation
import Foundation
import OSLog
import Speech
import UIKit

@MainActor
enum FeatureVoiceInputAdapterFactory {
    static func make() -> any FeatureVoiceInputAdapter {
        if #available(iOS 26.0, *) {
            return AppleVoiceInputAdapter()
        }
        return makeLegacy()
    }

    static func makeLegacy(
        locale: Locale = .current,
        recognizerFactory: (Locale) -> SFSpeechRecognizer? = { SFSpeechRecognizer(locale: $0) }
    ) -> any FeatureVoiceInputAdapter {
        if let recognizer = recognizerFactory(locale) ?? recognizerFactory(Locale(identifier: "en-US")) {
            return LegacyAppleVoiceInputAdapter(recognizer: recognizer)
        }
        return UnsupportedVoiceInputAdapter()
    }
}

@MainActor
private final class UnsupportedVoiceInputAdapter: FeatureVoiceInputAdapter {
    let isSupported = false
    let localeIdentifier = Locale.current.identifier

    func prepare() async throws {}
    func requestMicrophonePermission() async -> FeatureVoiceMicrophonePermission { .denied }
    func startRecording(maximumDuration: TimeInterval) throws {}
    func stopRecording() async throws -> URL { throw AppleVoiceInputError.unavailable }
    func transcribe(recordingURL: URL) async throws -> String {
        throw AppleVoiceInputError.unavailable
    }
    func cancelTranscription() async {}
    func cleanup() async {}
}

enum AppleVoiceInputError: Error, Equatable {
    case unavailable
    case unsupportedLocale
    case recordingFailed
    case noMicrophoneInput
}

/// Voice failures show one short message in the composer. The real error goes
/// here so a failure on a device can be read in Console.
private let voiceInputLogger = Logger(subsystem: "com.t3tools.t3code", category: "VoiceInput")

private struct AppleVoiceAudioSessionConfiguration {
    let category: AVAudioSession.Category
    let mode: AVAudioSession.Mode
    let options: AVAudioSession.CategoryOptions
    let preferredInput: AVAudioSessionPortDescription?
}

/// Converts microphone buffers to the file format and writes them to disk.
/// The input tap calls `append` on an audio thread while teardown calls
/// `finish`, so a lock guards the converter and the file.
final class AppleVoiceRecordingWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    // Rebuilt when the input format changes, for example after a route change.
    private var converter: AVAudioConverter?
    private var remainingFrames: AVAudioFramePosition
    private var didLogFailure = false

    init(url: URL, fileFormat: AVAudioFormat, maximumDuration: TimeInterval) throws {
        let file = try AVAudioFile(
            forWriting: url,
            settings: fileFormat.settings,
            commonFormat: fileFormat.commonFormat,
            interleaved: fileFormat.isInterleaved
        )
        self.file = file
        remainingFrames = AVAudioFramePosition(maximumDuration * file.processingFormat.sampleRate)
    }

    /// `format` must be the input node's current output format. A tap in any
    /// other format raises an exception.
    func install(on input: AVAudioInputNode, format: AVAudioFormat) {
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [self] buffer, _ in
            append(buffer)
        }
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        if #available(iOS 18.0, *) {
            file?.close()
        }
        file = nil
        converter = nil
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let file, remainingFrames > 0 else { return }
        do {
            let output = try convert(buffer, to: file.processingFormat)
            output.frameLength = AVAudioFrameCount(
                min(AVAudioFramePosition(output.frameLength), remainingFrames)
            )
            try file.write(from: output)
            remainingFrames -= AVAudioFramePosition(output.frameLength)
        } catch {
            guard !didLogFailure else { return }
            didLogFailure = true
            voiceInputLogger.error("Voice recording dropped audio: \(error, privacy: .public)")
        }
    }

    private func convert(
        _ buffer: AVAudioPCMBuffer,
        to format: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        guard buffer.format != format else { return buffer }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter else { throw AppleVoiceInputError.recordingFailed }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw AppleVoiceInputError.recordingFailed
        }
        var consumed = false
        var conversionError: NSError?
        // `.noDataNow` keeps the converter's resampler state for the next tap buffer.
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw conversionError ?? AppleVoiceInputError.recordingFailed }
        return output
    }
}

/// Captures microphone audio with an `AVAudioEngine` input tap in the hardware
/// format and writes uncompressed PCM (`.caf`). Avoids `AVAudioRecorder` fixed
/// AAC setup failures on device and restarts cleanly after audio route changes.
@MainActor
private final class AppleVoiceEngineRecorder {
    private let audioSession = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var writer: AppleVoiceRecordingWriter?
    private var configurationObserver: (any NSObjectProtocol)?
    private var previousConfiguration: AppleVoiceAudioSessionConfiguration?
    private var preferredInputWasTouched = false
    private var previousIdleTimerDisabled: Bool?

    func start(
        url: URL,
        fileFormat: AVAudioFormat?,
        maximumDuration: TimeInterval
    ) throws {
        stop()
        let previous = AppleVoiceAudioSessionConfiguration(
            category: audioSession.category,
            mode: audioSession.mode,
            options: audioSession.categoryOptions,
            preferredInput: audioSession.preferredInput
        )
        do {
            try audioSession.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
            previousConfiguration = previous
            try audioSession.setActive(true)
            selectPreferredMicrophone()

            let engine = AVAudioEngine()
            self.engine = engine
            let inputFormat = try currentInputFormat(of: engine)
            let writer = try AppleVoiceRecordingWriter(
                url: url,
                fileFormat: fileFormat ?? inputFormat,
                maximumDuration: maximumDuration
            )
            self.writer = writer
            writer.install(on: engine.inputNode, format: inputFormat)
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.restartAfterConfigurationChange() }
            }
            engine.prepare()
            try engine.start()
            if previousIdleTimerDisabled == nil {
                previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            }
            UIApplication.shared.isIdleTimerDisabled = true
            voiceInputLogger.info(
                "Voice recording started. Input: \(inputFormat, privacy: .public). File: \(fileFormat ?? inputFormat, privacy: .public). Route: \(self.audioSession.currentRoute.inputs.map(\.portType.rawValue), privacy: .public)"
            )
        } catch {
            voiceInputLogger.error("Voice recording could not start: \(error, privacy: .public)")
            stop()
            throw error
        }
    }

    func stop() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }
        writer?.finish()
        writer = nil
        if let previousIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled
            self.previousIdleTimerDisabled = nil
        }
        guard let previousConfiguration else { return }
        if preferredInputWasTouched {
            try? audioSession.setPreferredInput(previousConfiguration.preferredInput)
            preferredInputWasTouched = false
        }
        try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        try? audioSession.setCategory(
            previousConfiguration.category,
            mode: previousConfiguration.mode,
            options: previousConfiguration.options
        )
        self.previousConfiguration = nil
    }

    private func restartAfterConfigurationChange() {
        guard let engine, let writer, !engine.isRunning else { return }
        do {
            engine.inputNode.removeTap(onBus: 0)
            let inputFormat = try currentInputFormat(of: engine)
            writer.install(on: engine.inputNode, format: inputFormat)
            engine.prepare()
            try engine.start()
            voiceInputLogger.info("Voice recording moved to input \(inputFormat, privacy: .public)")
        } catch {
            voiceInputLogger.error(
                "Voice recording stopped after a route change: \(error, privacy: .public)"
            )
        }
    }

    private func currentInputFormat(of engine: AVAudioEngine) throws -> AVAudioFormat {
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AppleVoiceInputError.noMicrophoneInput
        }
        return format
    }

    private func selectPreferredMicrophone() {
        // iOS only exposes connected inputs after the recording session is configured.
        let ports = audioSession.availableInputs ?? []
        let inputs = ports.map {
            FeatureMicrophoneInput(uid: $0.uid, name: $0.portName, portType: $0.portType.rawValue)
        }
        let preferences = FeatureMicrophonePreferences.shared
        preferences.remember(inputs)
        guard let preferred = FeatureMicrophonePriority.preferredInput(inputs, order: preferences.entries),
              let port = ports.first(where: { $0.uid == preferred.uid }),
              port.uid != audioSession.preferredInput?.uid else { return }
        preferredInputWasTouched = true
        // A route can disappear between enumeration and selection. Keep the iOS route in that case.
        try? audioSession.setPreferredInput(port)
    }
}

/// iOS 16.1–25 voice input adapter backed by `Speech.framework` (`SFSpeechRecognizer`).
/// Prefers on-device recognition when supported by the device and locale, and uses
/// `AVAudioSession.requestRecordPermission` so zero iOS 17+ APIs are touched.
@MainActor
final class LegacyAppleVoiceInputAdapter: FeatureVoiceInputAdapter {
    private final class RecognitionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        private var task: SFSpeechRecognitionTask?
        private var finished = false

        func bind(
            continuation: CheckedContinuation<String, Error>,
            task: SFSpeechRecognitionTask
        ) {
            lock.lock()
            if finished {
                lock.unlock()
                task.cancel()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            self.task = task
            lock.unlock()
        }

        func resolve(_ result: Result<String, Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            self.task = nil
            lock.unlock()
            continuation?.resume(with: result)
        }

        func cancel() {
            lock.lock()
            let task = self.task
            let continuation = self.continuation
            let wasFinished = finished
            finished = true
            self.continuation = nil
            self.task = nil
            lock.unlock()
            task?.cancel()
            if !wasFinished {
                continuation?.resume(throwing: CancellationError())
            }
        }
    }

    private let recognizer: SFSpeechRecognizer?
    private let fileManager: FileManager
    private let recorder = AppleVoiceEngineRecorder()
    private let currentSpeechAuthorizationStatus: @MainActor () -> SFSpeechRecognizerAuthorizationStatus
    private let requestSpeechAuthorizationHandler: @MainActor () async -> SFSpeechRecognizerAuthorizationStatus
    private let requestMicrophonePermissionHandler: @MainActor () async -> Bool
    private let recognizerAvailability: @MainActor () -> Bool
    private let customTranscribeHandler: (@MainActor (URL) async throws -> String)?
    private let customStartRecordingHandler: (@MainActor (URL, TimeInterval) throws -> Void)?
    private let customStopRecordingHandler: (@MainActor () -> Void)?

    private var speechAuthorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined
    private var recordingURL: URL?
    private var ownedRecordingURLs = Set<URL>()
    private var activeRecognitionGate: RecognitionGate?

    let localeIdentifier: String
    var isSupported: Bool { recognizer != nil || customTranscribeHandler != nil }

    init(
        recognizer: SFSpeechRecognizer,
        fileManager: FileManager = .default
    ) {
        self.recognizer = recognizer
        self.fileManager = fileManager
        self.localeIdentifier = recognizer.locale.identifier
        self.currentSpeechAuthorizationStatus = { SFSpeechRecognizer.authorizationStatus() }
        self.requestSpeechAuthorizationHandler = {
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
        }
        self.requestMicrophonePermissionHandler = {
            await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
        self.recognizerAvailability = { recognizer.isAvailable }
        self.customTranscribeHandler = nil
        self.customStartRecordingHandler = nil
        self.customStopRecordingHandler = nil
    }

    /// Test seam avoiding hardware audio/speech dependencies in unit tests.
    init(
        localeIdentifier: String = "en-US",
        fileManager: FileManager = .default,
        currentSpeechAuthorizationStatus: @escaping @MainActor () -> SFSpeechRecognizerAuthorizationStatus,
        requestSpeechAuthorization: @escaping @MainActor () async -> SFSpeechRecognizerAuthorizationStatus,
        requestMicrophonePermission: @escaping @MainActor () async -> Bool,
        isRecognizerAvailable: @escaping @MainActor () -> Bool = { true },
        startRecording: (@MainActor (URL, TimeInterval) throws -> Void)? = nil,
        stopRecording: (@MainActor () -> Void)? = nil,
        transcribe: @escaping @MainActor (URL) async throws -> String
    ) {
        self.recognizer = nil
        self.fileManager = fileManager
        self.localeIdentifier = localeIdentifier
        self.currentSpeechAuthorizationStatus = currentSpeechAuthorizationStatus
        self.requestSpeechAuthorizationHandler = requestSpeechAuthorization
        self.requestMicrophonePermissionHandler = requestMicrophonePermission
        self.recognizerAvailability = isRecognizerAvailable
        self.customTranscribeHandler = transcribe
        self.customStartRecordingHandler = startRecording
        self.customStopRecordingHandler = stopRecording
    }

    func prepare() async throws {
        var status = currentSpeechAuthorizationStatus()
        if status == .notDetermined {
            status = await requestSpeechAuthorizationHandler()
        }
        speechAuthorizationStatus = status
        if status == .denied || status == .restricted {
            // Defer denial to requestMicrophonePermission() so the controller
            // presents the Open Settings action instead of a Retry loop.
            return
        }
        guard status == .authorized, recognizerAvailability() else {
            voiceInputLogger.error(
                "Speech recognizer unavailable (status: \(status.rawValue, privacy: .public), locale: \(self.localeIdentifier, privacy: .public))"
            )
            throw AppleVoiceInputError.unavailable
        }
    }

    func requestMicrophonePermission() async -> FeatureVoiceMicrophonePermission {
        guard speechAuthorizationStatus == .authorized else {
            return .denied
        }
        return await requestMicrophonePermissionHandler() ? .granted : .denied
    }

    func startRecording(maximumDuration: TimeInterval) throws {
        let url = fileManager.temporaryDirectory
            .appendingPathComponent("t3-voice-\(UUID().uuidString)")
            .appendingPathExtension("caf")
        ownedRecordingURLs.insert(url)
        recordingURL = url
        if let customStartRecordingHandler {
            try customStartRecordingHandler(url, maximumDuration)
            return
        }
        try recorder.start(url: url, fileFormat: nil, maximumDuration: maximumDuration)
    }

    func stopRecording() async throws -> URL {
        guard let recordingURL else { throw AppleVoiceInputError.recordingFailed }
        if let customStopRecordingHandler {
            customStopRecordingHandler()
        } else {
            recorder.stop()
        }
        return recordingURL
    }

    func transcribe(recordingURL: URL) async throws -> String {
        if let customTranscribeHandler {
            return try await customTranscribeHandler(recordingURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let recognizer, recognizer.isAvailable else {
            throw AppleVoiceInputError.unavailable
        }

        let request = SFSpeechURLRecognitionRequest(url: recordingURL)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition

        let gate = RecognitionGate()
        activeRecognitionGate = gate
        defer {
            if activeRecognitionGate === gate { activeRecognitionGate = nil }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        voiceInputLogger.error(
                            "Speech transcription failed: \(error, privacy: .public)"
                        )
                        gate.resolve(.failure(error))
                        return
                    }
                    guard let result, result.isFinal else { return }
                    let text = result.bestTranscription.formattedString
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    gate.resolve(.success(text))
                }
                gate.bind(continuation: continuation, task: task)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    func cancelTranscription() async {
        activeRecognitionGate?.cancel()
        activeRecognitionGate = nil
    }

    func cleanup() async {
        if let customStopRecordingHandler {
            customStopRecordingHandler()
        } else {
            recorder.stop()
        }
        activeRecognitionGate?.cancel()
        activeRecognitionGate = nil
        for url in ownedRecordingURLs {
            try? fileManager.removeItem(at: url)
        }
        ownedRecordingURLs.removeAll()
        recordingURL = nil
    }
}

@available(iOS 26.0, *)
@MainActor
private final class AppleVoiceInputAdapter: FeatureVoiceInputAdapter {
    private let fileManager = FileManager.default
    private let recorder = AppleVoiceEngineRecorder()
    private var transcriber: SpeechTranscriber?
    private var analyzerFormat: AVAudioFormat?
    private var analyzer: SpeechAnalyzer?
    private var recordingURL: URL?
    private var ownedRecordingURLs = Set<URL>()

    var isSupported: Bool { SpeechTranscriber.isAvailable }
    private(set) var localeIdentifier = Locale.current.identifier

    func prepare() async throws {
        do {
            guard SpeechTranscriber.isAvailable else { throw AppleVoiceInputError.unavailable }
            guard let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale.current
            ) else {
                throw AppleVoiceInputError.unsupportedLocale
            }

            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]
            ) {
                try await request.downloadAndInstall()
            }
            self.transcriber = transcriber
            analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber]
            )
            localeIdentifier = locale.identifier
        } catch {
            voiceInputLogger.error("Voice input could not prepare: \(error, privacy: .public)")
            throw error
        }
    }

    func requestMicrophonePermission() async -> FeatureVoiceMicrophonePermission {
        let granted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        return granted ? .granted : .denied
    }

    func startRecording(maximumDuration: TimeInterval) throws {
        let url = fileManager.temporaryDirectory
            .appendingPathComponent("t3-voice-\(UUID().uuidString)")
            .appendingPathExtension("caf")
        ownedRecordingURLs.insert(url)
        recordingURL = url
        try recorder.start(
            url: url,
            fileFormat: analyzerFormat,
            maximumDuration: maximumDuration
        )
    }

    func stopRecording() async throws -> URL {
        guard let recordingURL else { throw AppleVoiceInputError.recordingFailed }
        recorder.stop()
        return recordingURL
    }

    func transcribe(recordingURL: URL) async throws -> String {
        guard let transcriber else { throw AppleVoiceInputError.unavailable }
        let audioFile = try AVAudioFile(forReading: recordingURL)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer

        let collector = Task { () throws -> [String] in
            var segments: [String] = []
            for try await result in transcriber.results where result.isFinal {
                segments.append(String(result.text.characters))
            }
            return segments
        }

        do {
            try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
            let segments = try await collector.value
            if self.analyzer === analyzer { self.analyzer = nil }
            return segments.joined(separator: " ").trimmingCharacters(
                in: .whitespacesAndNewlines
            )
        } catch {
            voiceInputLogger.error("Voice transcription failed: \(error, privacy: .public)")
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            _ = try? await collector.value
            if self.analyzer === analyzer { self.analyzer = nil }
            throw error
        }
    }

    func cancelTranscription() async {
        await analyzer?.cancelAndFinishNow()
    }

    func cleanup() async {
        recorder.stop()
        if let analyzer {
            await analyzer.cancelAndFinishNow()
            self.analyzer = nil
        }
        for url in ownedRecordingURLs {
            try? fileManager.removeItem(at: url)
        }
        ownedRecordingURLs.removeAll()
        recordingURL = nil
        transcriber = nil
        analyzerFormat = nil
    }
}
