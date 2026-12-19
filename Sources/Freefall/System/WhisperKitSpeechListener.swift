import AVFoundation
import Foundation
import WhisperKit

/// Local speech-to-text listener using WhisperKit (Core ML Whisper models).
///
/// Provides the same `SpeechListening` contract as `SpeechListener` (Apple SFSpeechRecognizer):
/// live partials while speaking, a committed utterance after `voiceCommitPause` seconds of
/// silence, and input levels. Runs entirely on-device; only Microphone permission is required —
/// no Speech Recognition TCC prompt.
///
/// Implementation: our own `AVAudioEngine` tap converts input audio to 16 kHz mono float
/// samples into a locked buffer; a main-actor loop periodically transcribes the samples
/// accumulated since the last commit and emits the result as the partial. Audio that arrived
/// while a transcription was in flight is kept for the next utterance.
@MainActor
final class WhisperKitSpeechListener: SpeechListening {

    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var isListening = false

    private let settings: AppSettings
    private var whisperKit: WhisperKit?
    private let engine = AVAudioEngine()
    private let bufferState = AudioBufferState()
    private lazy var accumulator = UtteranceAccumulator(bufferState: bufferState)
    private var loopTask: Task<Void, Never>?
    private var generation = 0
    private var transcribing = false

    private enum Tuning {
        /// Loop cadence: how often partials, levels and the silence commit are evaluated.
        static let tickInterval: TimeInterval = 0.2
        /// Minimum new audio before re-transcribing the growing utterance.
        static let minNewAudioSeconds: Float = 0.5
        /// RMS above which a tap chunk counts as speech (keeps the silence timer fed).
        static let speechRMS: Float = 0.02
    }

    init(settings: AppSettings) {
        self.settings = settings
    }

    // MARK: - SpeechListening

    func start() async throws {
        guard !isListening else { return }

        guard await AudioProcessor.requestRecordPermission() else {
            throw SpeechListenerError.microphoneDenied
        }

        if whisperKit == nil {
            try await loadWhisperKit()
        }
        guard let whisperKit, whisperKit.modelState == .loaded, whisperKit.tokenizer != nil else {
            throw SpeechListenerError.recognizerUnavailable(language: "WhisperKit model failed to load")
        }

        bufferState.reset()
        accumulator.reset()

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
            throw SpeechListenerError.noInputDevice
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: AudioBufferState.convertedFormat) else {
            throw SpeechListenerError.audioEngineFailed("Couldn't convert microphone audio to 16 kHz.")
        }

        let state = bufferState
        let speechRMS = Tuning.speechRMS
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            state.appendConverted(buffer, using: converter, speechRMS: speechRMS)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw SpeechListenerError.audioEngineFailed(error.localizedDescription)
        }

        generation += 1
        let gen = generation
        isListening = true
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Tuning.tickInterval * 1_000_000_000))
                guard let self, !Task.isCancelled, self.generation == gen, self.isListening else { return }
                await self.tick(generation: gen)
            }
        }
    }

    func stop() {
        generation += 1
        loopTask?.cancel()
        loopTask = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isListening = false
        accumulator.reset()
    }

    /// Flushes the latest partial as an utterance, then stops (manual mic-off path).
    func stopAndCommit() {
        let pending = accumulator.partial
        stop()
        let trimmed = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            onUtterance?(trimmed)
        }
    }

    // MARK: - Transcription loop

    private func tick(generation gen: Int) async {
        onLevel?(bufferState.level)

        // Re-transcribe when enough new speech arrived since the last pass.
        let snapshot = accumulator.snapshot()
        if !transcribing, snapshot.count >= Int(WhisperKit.sampleRate) / 2,
           snapshot.count - accumulator.lastTranscribedSampleCount >= Int(Tuning.minNewAudioSeconds * Float(WhisperKit.sampleRate)) {
            transcribing = true
            accumulator.lastTranscribedSampleCount = snapshot.count
            let text = (try? await transcribeSamples(snapshot)) ?? ""
            transcribing = false
            guard generation == gen, isListening else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                accumulator.setPartial(trimmed)
                onPartial?(trimmed)
            }
        }

        // Commit after the configured pause once speech actually stops.
        let pause = max(0.25, settings.voiceCommitPause)
        if let committed = accumulator.commitIfSilent(now: bufferState.now, lastSpeechAt: bufferState.lastSpeechAt, pause: pause) {
            onUtterance?(committed)
        }
    }

    /// Transcribes 16 kHz mono float samples. Loads the model on first use.
    /// Internal (not private) so the integration test can exercise the real local model.
    func transcribeSamples(_ samples: [Float]) async throws -> String {
        if whisperKit == nil {
            try await loadWhisperKit()
        }
        guard let whisperKit, whisperKit.modelState == .loaded else {
            throw SpeechListenerError.recognizerUnavailable(language: "WhisperKit model failed to load")
        }
        // The resolved model is English-only (`.en` folder); never ask it for another language.
        let isEnglishOnlyModel = Self.existingModelFolder()?.lastPathComponent.contains(".en") ?? false
        let options = DecodingOptions(
            task: .transcribe,
            language: isEnglishOnlyModel ? "en" : Self.whisperLanguage(forLocale: settings.voiceLocale),
            temperature: 0,
            temperatureFallbackCount: 0,
            sampleLength: 224,
            topK: 1,
            usePrefillPrompt: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            wordTimestamps: false
        )
        let results = await whisperKit.transcribe(audioArrays: [samples], decodeOptions: options)
        let first = results.first ?? nil
        let text = first?.map(\.text).joined(separator: " ") ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whisper language code ("en-IN" → "en"); empty locale = English (the `.en` model).
    nonisolated static func whisperLanguage(forLocale locale: String) -> String {
        let code = locale.trimmingCharacters(in: .whitespaces)
            .split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        return code.isEmpty ? "en" : code
    }

    // MARK: - Model loading

    /// Loads the model ahead of first use so pressing the mic doesn't wait on it.
    /// Failures are swallowed here; `start()` retries and surfaces (or falls back).
    func preload() async {
        guard whisperKit == nil else { return }
        _ = try? await loadWhisperKit()
    }

    private func loadWhisperKit() async throws {
        guard whisperKit == nil else { return }
        let modelFolder = Self.resolveModelFolder()
        let tokenizerFolder = Self.resolveTokenizerFolder()

        guard FileManager.default.fileExists(atPath: modelFolder.path) else {
            throw SpeechListenerError.recognizerUnavailable(language: "WhisperKit model folder not found: \(modelFolder.path)")
        }

        let config = WhisperKitConfig(
            modelFolder: modelFolder.path,
            tokenizerFolder: tokenizerFolder,
            verbose: false,
            logLevel: .none,
            prewarm: false,
            load: true,
            download: false,
            useBackgroundDownloadSession: false
        )

        whisperKit = try await WhisperKit(config)
    }

    /// The first existing local model folder, in priority order: Freefall's own models
    /// directory, then GhostPepper's downloaded WhisperKit model (referenced in place —
    /// never copied or modified).
    nonisolated static func existingModelFolder() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return existingModelFolder(base: base)
    }

    nonisolated static func existingModelFolder(base: URL) -> URL? {
        for candidate in modelFolderCandidates(base: base) where FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        return nil
    }

    nonisolated static func modelFolderCandidates(base: URL) -> [URL] {
        [
            base.appendingPathComponent("Freefall/models/whisper-small.en"),
            base.appendingPathComponent("GhostPepper/whisper-models/models/argmaxinc/whisperkit-coreml/openai_whisper-small.en"),
        ]
    }

    private static func resolveModelFolder() -> URL {
        if let existing = existingModelFolder() {
            return existing
        }
        // Fall back to the GhostPepper path so the error message names where it looked.
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return modelFolderCandidates(base: base).last!
    }

    private static func resolveTokenizerFolder() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        if let own = existingModelFolder(base: base),
           FileManager.default.fileExists(atPath: own.appendingPathComponent("tokenizer.json").path) {
            return own
        }
        let ghostPepperTokenizer = base.appendingPathComponent("GhostPepper/whisper-models/models/openai/whisper-small.en")
        if FileManager.default.fileExists(atPath: ghostPepperTokenizer.appendingPathComponent("tokenizer.json").path) {
            return ghostPepperTokenizer
        }
        return nil
    }
}

// MARK: - Audio buffer state (tap thread ↔ main actor loop)

/// Lock-protected samples + speech timestamps. The audio tap appends here; the loop reads.
final class AudioBufferState: @unchecked Sendable {
    /// 16 kHz mono float32 — what WhisperKit consumes.
    static let convertedFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    private let lock = NSLock()
    private var samples: [Float] = []
    private(set) var level: Float = 0
    private(set) var lastSpeechAt: TimeInterval = 0

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        samples = []
        level = 0
        lastSpeechAt = 0
    }

    func appendConverted(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter, speechRMS: Float) {
        let ratio = 16000.0 / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard let out = AVAudioPCMBuffer(pcmFormat: AudioBufferState.convertedFormat, frameCapacity: capacity) else {
            return
        }
        var converted: NSError?
        var supplied = false
        converter.convert(to: out, error: &converted) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard out.frameLength > 0, let channel = out.floatChannelData?.pointee else { return }

        let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        let rms = chunk.isEmpty ? 0 : (chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot()
        appendSamples(chunk, rms: rms, speechRMS: speechRMS)
    }

    /// Appends converted samples and updates level/speech timestamps. Internal for tests.
    func appendSamples(_ chunk: [Float], rms: Float, speechRMS: Float) {
        lock.lock()
        defer { lock.unlock() }
        samples.append(contentsOf: chunk)
        level = min(1, rms * 8)
        if rms > speechRMS {
            lastSpeechAt = ProcessInfo.processInfo.systemUptime
        }
    }

    func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    func dropFirst(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        if count > 0 && count <= samples.count {
            samples.removeFirst(count)
        } else if count > samples.count {
            samples = []
        }
    }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
}

// MARK: - Utterance accumulator

/// Tracks the samples and partial text of the utterance being dictated. Thread-unsafe by
/// design: only touched on the main actor (samples arrive via `AudioBufferState` snapshots).
final class UtteranceAccumulator {
    private(set) var partial = ""
    /// Samples (from the front of the current buffer) covered by the latest transcription.
    var lastTranscribedSampleCount = 0

    private let bufferState: AudioBufferState

    init(bufferState: AudioBufferState) {
        self.bufferState = bufferState
    }

    func reset() {
        partial = ""
        lastTranscribedSampleCount = 0
        bufferState.reset()
    }

    func snapshot() -> [Float] {
        bufferState.snapshot()
    }

    func setPartial(_ text: String) {
        partial = text
    }

    /// If speech has been silent for `pause`, commits the partial and drops the samples it
    /// was transcribed from (audio arriving during transcription stays for the next utterance).
    func commitIfSilent(now: TimeInterval, lastSpeechAt: TimeInterval, pause: TimeInterval) -> String? {
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, lastSpeechAt > 0, now - lastSpeechAt >= pause else {
            return nil
        }
        bufferState.dropFirst(lastTranscribedSampleCount)
        lastTranscribedSampleCount = 0
        partial = ""
        return trimmed
    }
}