import AVFoundation
import XCTest
@testable import Freefall

// MARK: - Engine selection (pure)

final class SpeechEngineSelectionTests: XCTestCase {

    func testSelectedFromSetting() {
        XCTAssertEqual(SpeechEngine.selected(fromSetting: "auto"), .auto)
        XCTAssertEqual(SpeechEngine.selected(fromSetting: "apple"), .apple)
        XCTAssertEqual(SpeechEngine.selected(fromSetting: "whisperkit"), .whisperKit)
        XCTAssertEqual(SpeechEngine.selected(fromSetting: "WhisperKit"), .whisperKit)
        XCTAssertEqual(SpeechEngine.selected(fromSetting: "nonsense"), .auto)
        XCTAssertEqual(SpeechEngine.selected(fromSetting: ""), .auto)
    }

    func testResolveAutoPrefersWhisperKitWhenModelExists() {
        XCTAssertEqual(SpeechEngine.resolve(selected: .auto, whisperKitModelExists: true), .whisperKit)
        XCTAssertEqual(SpeechEngine.resolve(selected: .auto, whisperKitModelExists: false), .apple)
    }

    func testResolveHonoursExplicitChoices() {
        XCTAssertEqual(SpeechEngine.resolve(selected: .apple, whisperKitModelExists: true), .apple)
        XCTAssertEqual(SpeechEngine.resolve(selected: .whisperKit, whisperKitModelExists: false), .whisperKit)
    }

    func testWhisperLanguageFromLocale() {
        XCTAssertEqual(WhisperKitSpeechListener.whisperLanguage(forLocale: "en-IN"), "en")
        XCTAssertEqual(WhisperKitSpeechListener.whisperLanguage(forLocale: "en-US"), "en")
        XCTAssertEqual(WhisperKitSpeechListener.whisperLanguage(forLocale: ""), "en")
        XCTAssertEqual(WhisperKitSpeechListener.whisperLanguage(forLocale: "hi-IN"), "hi")
    }
}

// MARK: - Model folder resolution

final class WhisperModelFolderTests: XCTestCase {

    private func tempBase() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FreefallSpeechTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Creates a folder with all three CoreML components (a valid model folder).
    private func makeModelFolder(at url: URL) throws {
        for component in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            try FileManager.default.createDirectory(
                at: url.appendingPathComponent("\(component).mlmodelc"), withIntermediateDirectories: true)
        }
    }

    func testPrefersFreefallModelOverGhostPepper() throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let own = base.appendingPathComponent("Freefall/models/whisper-small.en")
        let ghost = base.appendingPathComponent("GhostPepper/whisper-models/models/argmaxinc/whisperkit-coreml/openai_whisper-small.en")
        try makeModelFolder(at: own)
        try makeModelFolder(at: ghost)

        let found = WhisperKitSpeechListener.existingModelFolder(base: base)
        XCTAssertEqual(found?.path, own.path)
    }

    func testFallsBackToGhostPepperModel() throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let ghost = base.appendingPathComponent("GhostPepper/whisper-models/models/argmaxinc/whisperkit-coreml/openai_whisper-small.en")
        try makeModelFolder(at: ghost)

        let found = WhisperKitSpeechListener.existingModelFolder(base: base)
        XCTAssertEqual(found?.path, ghost.path)
    }

    func testPartialFolderDoesNotShadowCompleteModel() throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        // Freefall's own folder exists but is incomplete (interrupted copy): skipped.
        let own = base.appendingPathComponent("Freefall/models/whisper-small.en")
        try FileManager.default.createDirectory(
            at: own.appendingPathComponent("AudioEncoder.mlmodelc"), withIntermediateDirectories: true)
        let ghost = base.appendingPathComponent("GhostPepper/whisper-models/models/argmaxinc/whisperkit-coreml/openai_whisper-small.en")
        try makeModelFolder(at: ghost)

        let found = WhisperKitSpeechListener.existingModelFolder(base: base)
        XCTAssertEqual(found?.path, ghost.path)
        XCTAssertFalse(WhisperKitSpeechListener.isValidModelFolder(own))
        XCTAssertTrue(WhisperKitSpeechListener.isValidModelFolder(ghost))
    }

    func testNoModelAnywhereIsNil() throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        XCTAssertNil(WhisperKitSpeechListener.existingModelFolder(base: base))
        XCTAssertEqual(WhisperKitSpeechListener.modelFolderCandidates(base: base).count, 2)
    }
}

// MARK: - Utterance accumulator (commit-on-silence decisions)

@MainActor
final class UtteranceAccumulatorTests: XCTestCase {

    private func makeAccumulator(sampleCount: Int) -> (UtteranceAccumulator, AudioBufferState) {
        let state = AudioBufferState()
        state.appendSamples(Array(repeating: 0.1, count: sampleCount), rms: 0.5, speechRMS: 0.02)
        let accumulator = UtteranceAccumulator(bufferState: state)
        return (accumulator, state)
    }

    func testCommitAfterPauseDropsTranscribedSamples() {
        let (accumulator, state) = makeAccumulator(sampleCount: 16000)
        accumulator.setPartial("open settings")
        accumulator.lastTranscribedSampleCount = 16000
        // 100 more samples arrive after the snapshot (still speaking, then a pause).
        state.appendSamples(Array(repeating: 0.1, count: 100), rms: 0.5, speechRMS: 0.02)

        let committed = accumulator.commitIfSilent(now: state.lastSpeechAt + 1.0, lastSpeechAt: state.lastSpeechAt, pause: 0.7)
        XCTAssertEqual(committed, "open settings")
        XCTAssertEqual(state.snapshot().count, 100, "audio after the snapshot stays for the next utterance")
        XCTAssertEqual(accumulator.lastTranscribedSampleCount, 0)
        XCTAssertTrue(accumulator.partial.isEmpty)
    }

    func testNoCommitWhileStillSpeaking() {
        let (accumulator, state) = makeAccumulator(sampleCount: 8000)
        accumulator.setPartial("still talking")
        accumulator.lastTranscribedSampleCount = 8000

        let committed = accumulator.commitIfSilent(now: state.lastSpeechAt + 0.2, lastSpeechAt: state.lastSpeechAt, pause: 0.7)
        XCTAssertNil(committed)
        XCTAssertEqual(state.snapshot().count, 8000)
    }

    func testNoCommitWithoutPartialOrSpeech() {
        let (accumulator, state) = makeAccumulator(sampleCount: 8000)
        XCTAssertNil(accumulator.commitIfSilent(now: 1000, lastSpeechAt: state.lastSpeechAt, pause: 0.7))

        accumulator.setPartial("   ")
        XCTAssertNil(accumulator.commitIfSilent(now: 1000, lastSpeechAt: state.lastSpeechAt, pause: 0.7))
        XCTAssertNil(accumulator.commitIfSilent(now: 1000, lastSpeechAt: 0, pause: 0.7))
    }
}

// MARK: - SpeechService forwarding / fallback

@MainActor
final class FakeSpeechListener: SpeechListening {
    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var isListening = false
    private(set) var stopCallCount = 0
    var startError: Error?

    func start() async throws {
        if let startError {
            throw startError
        }
        isListening = true
    }

    func stop() {
        stopCallCount += 1
        isListening = false
    }

    func emitPartial(_ text: String) { onPartial?(text) }
    func emitUtterance(_ text: String) { onUtterance?(text) }
    func emitError(_ message: String) { onError?(message) }
}

@MainActor
final class SpeechServiceTests: XCTestCase {

    private func makeSettings(engine: String) -> AppSettings {
        let suite = "FreefallSpeechServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults)
        settings.speechEngine = engine
        return settings
    }

    func testAutoUsesWhisperKitWhenModelExists() async throws {
        let fake = FakeSpeechListener()
        let service = SpeechService(settings: makeSettings(engine: "auto"))
        service.modelExistsOverride = { true }
        var requested: [SpeechEngine] = []
        service.listenerFactory = { requested.append($0); return fake }

        try await service.start()

        XCTAssertEqual(requested, [.whisperKit])
        XCTAssertTrue(service.isListening)
        XCTAssertEqual(service.activeEngine, .whisperKit)
    }

    func testAutoUsesAppleWhenModelMissing() async throws {
        let fake = FakeSpeechListener()
        let service = SpeechService(settings: makeSettings(engine: "auto"))
        service.modelExistsOverride = { false }
        var requested: [SpeechEngine] = []
        service.listenerFactory = { requested.append($0); return fake }

        try await service.start()

        XCTAssertEqual(requested, [.apple])
        XCTAssertEqual(service.activeEngine, .apple)
    }

    func testExplicitAppleIgnoresLocalModel() async throws {
        let fake = FakeSpeechListener()
        let service = SpeechService(settings: makeSettings(engine: "apple"))
        service.modelExistsOverride = { true }
        var requested: [SpeechEngine] = []
        service.listenerFactory = { requested.append($0); return fake }

        try await service.start()

        XCTAssertEqual(requested, [.apple])
    }

    func testWhisperFailureFallsBackToApple() async throws {
        let failing = FakeSpeechListener()
        failing.startError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "model missing"])
        let apple = FakeSpeechListener()
        let service = SpeechService(settings: makeSettings(engine: "whisperkit"))
        var requested: [SpeechEngine] = []
        service.listenerFactory = { engine in
            requested.append(engine)
            return engine == .whisperKit ? failing : apple
        }

        try await service.start()

        XCTAssertEqual(requested, [.whisperKit, .apple])
        XCTAssertTrue(service.isListening)
        XCTAssertEqual(service.activeEngine, .apple)
    }

    func testCallbacksAreForwardedToServiceHandlers() async throws {
        let fake = FakeSpeechListener()
        let service = SpeechService(settings: makeSettings(engine: "apple"))
        service.listenerFactory = { _ in fake }
        try await service.start()

        let partialExpectation = expectation(description: "partial forwarded")
        let utteranceExpectation = expectation(description: "utterance forwarded")
        service.onPartial = { text in
            if text == "hello freefall" { partialExpectation.fulfill() }
        }
        service.onUtterance = { text in
            if text == "open settings" { utteranceExpectation.fulfill() }
        }

        fake.emitPartial("hello freefall")
        fake.emitUtterance("open settings")

        await fulfillment(of: [partialExpectation, utteranceExpectation], timeout: 2)
    }

    func testStopClearsListeningState() async throws {
        let fake = FakeSpeechListener()
        let service = SpeechService(settings: makeSettings(engine: "apple"))
        service.listenerFactory = { _ in fake }
        try await service.start()
        XCTAssertTrue(service.isListening)

        service.stop()

        XCTAssertFalse(service.isListening)
        XCTAssertEqual(fake.stopCallCount, 1)
    }
}

// MARK: - Whisper silence handling (energy gate + hallucination filter)

@MainActor
final class WhisperSilenceHandlingTests: XCTestCase {

    func testNonSpeechMarkersDetected() {
        for text in ["[BLANK_AUDIO]", "[INAUDIBLE]", "[Silence]", "(silence)", "[noise]", "[blank audio]", " [BLANK_AUDIO] ", "(coughing)", "(keyboard clacking)", "[music]", "[background noise]"] {
            XCTAssertTrue(WhisperKitSpeechListener.isNonSpeechMarker(text), text)
        }
    }

    func testRealInstructionsAreNotMarkers() {
        for text in ["Open Mail and write to Sam", "[BLANK_AUDIO] open settings", "play [music] please", "good morning", "", "[Unknown word] extra", "say (hello) there"] {
            XCTAssertFalse(WhisperKitSpeechListener.isNonSpeechMarker(text), text)
        }
    }

    func testRMSOfSilenceAndTone() {
        XCTAssertEqual(WhisperKitSpeechListener.rms(of: ArraySlice(Array(repeating: Float(0), count: 100))), 0, accuracy: 0.0001)
        XCTAssertEqual(WhisperKitSpeechListener.rms(of: ArraySlice([])), 0, accuracy: 0.0001)
        let tone = (0..<16000).map { $0 % 2 == 0 ? Float(0.1) : Float(-0.1) }
        XCTAssertEqual(WhisperKitSpeechListener.rms(of: ArraySlice(tone)), 0.1, accuracy: 0.001)
        // The gate the tick uses: silence below, voiced tone above.
        XCTAssertLessThan(WhisperKitSpeechListener.rms(of: ArraySlice(Array(repeating: Float(0.001), count: 8000))), 0.008)
        XCTAssertGreaterThanOrEqual(WhisperKitSpeechListener.rms(of: ArraySlice(tone)), 0.008)
    }

    func testDiscardSilenceSamplesClearsBufferAndCounts() {
        let state = AudioBufferState()
        state.appendSamples(Array(repeating: 0.001, count: 40000), rms: 0.001, speechRMS: 0.02)
        let accumulator = UtteranceAccumulator(bufferState: state)
        accumulator.lastTranscribedSampleCount = 40000

        accumulator.discardSilenceSamples()

        XCTAssertEqual(state.snapshot().count, 0)
        XCTAssertEqual(accumulator.lastTranscribedSampleCount, 0)
        XCTAssertTrue(accumulator.partial.isEmpty)
    }
}

// MARK: - Integration: real local model (opt-in)

/// Loads the actual GhostPepper WhisperKit model and transcribes generated speech.
/// Skipped unless FREEFALL_WHISPERKIT_INTEGRATION=1 (first load specializes the Core ML
/// models and can take a while; it is not part of the normal test run).
@MainActor
final class WhisperKitIntegrationTests: XCTestCase {

    func testLocalWhisperKitTranscribesGeneratedSpeech() async throws {
        guard ProcessInfo.processInfo.environment["FREEFALL_WHISPERKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Set FREEFALL_WHISPERKIT_INTEGRATION=1 to run against the real local model.")
        }
        guard let modelFolder = WhisperKitSpeechListener.existingModelFolder() else {
            throw XCTSkip("No local Whisper model folder found.")
        }
        print("WhisperKit integration: model at \(modelFolder.path)")

        let samples = try Self.generatedSpeechSamples()
        let defaults = UserDefaults(suiteName: "FreefallWhisperIntegration-\(UUID().uuidString)")!
        let listener = WhisperKitSpeechListener(settings: AppSettings(defaults: defaults))

        let text = try await listener.transcribeSamples(samples)
        print("WhisperKit integration transcript: \(text)")
        XCTAssertTrue(text.lowercased().contains("freefall"), "Expected 'freefall' in transcript, got: \(text)")
    }

    /// Generates "Open Freefall settings" with macOS `say`, converts to 16 kHz mono float WAV
    /// with `afconvert`, and returns the samples.
    private static func generatedSpeechSamples() throws -> [Float] {
        let tmp = FileManager.default.temporaryDirectory
        let aiff = tmp.appendingPathComponent("freefall-stt-test.aiff")
        let wav = tmp.appendingPathComponent("freefall-stt-test.wav")
        defer {
            try? FileManager.default.removeItem(at: aiff)
            try? FileManager.default.removeItem(at: wav)
        }

        try run("/usr/bin/say", ["-o", aiff.path, "Open Freefall settings"])
        try run("/usr/bin/afconvert", [aiff.path, "-f", "WAVE", "-d", "LEF32@16000", "-c", "1", wav.path])

        let file = try AVAudioFile(forReading: wav)
        let capacity = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
            throw XCTSkip("Couldn't allocate audio buffer for generated speech.")
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?.pointee else {
            throw XCTSkip("Generated speech has no float channel data.")
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw XCTSkip("\(executable) \(arguments.joined(separator: " ")) exited with \(process.terminationStatus)")
        }
    }
}