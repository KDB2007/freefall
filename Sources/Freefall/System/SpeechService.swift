import Foundation

/// Which speech-to-text engine to use. `"auto"` prefers the local WhisperKit model when it
/// is present on disk and falls back to Apple speech recognition.
enum SpeechEngine: String {
    case auto = "Auto"
    case apple = "Apple"
    case whisperKit = "WhisperKit"

    /// The engine the user selected in settings ("auto" / "apple" / "whisperkit").
    static func selected(fromSetting raw: String) -> SpeechEngine {
        switch raw.lowercased() {
        case "apple": return .apple
        case "whisperkit": return .whisperKit
        default: return .auto
        }
    }

    /// Resolves a selection to a concrete engine. Pure — unit-tested.
    static func resolve(selected: SpeechEngine, whisperKitModelExists: Bool) -> SpeechEngine {
        switch selected {
        case .apple:
            return .apple
        case .whisperKit:
            return .whisperKit
        case .auto:
            return whisperKitModelExists ? .whisperKit : .apple
        }
    }
}

/// A façade over the current speech-to-text engine (Apple or WhisperKit) that implements
/// `SpeechListening` and adds `stopAndCommit()` for flushing uncommitted speech on manual stop.
/// Handles engine selection per `AppSettings.speechEngine` with automatic fallback to Apple
/// when the selected engine fails to start.
@MainActor
final class SpeechService: SpeechListening {

    // MARK: - SpeechListening

    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var isListening = false

    // MARK: - Internal state

    private let settings: AppSettings
    private var currentListener: SpeechListening?
    private(set) var activeEngine: SpeechEngine = .apple
    /// Whisper listener created (and model preloading) at init when the local engine is
    /// the resolved one, so the first mic press doesn't pay the model load time.
    private var preloadedWhisperKit: WhisperKitSpeechListener?

    /// Test seams (internal for @testable): override where the local model is looked for,
    /// and which listener a concrete engine produces.
    var modelExistsOverride: (() -> Bool)?
    var listenerFactory: ((_ engine: SpeechEngine) -> SpeechListening)?

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// Starts loading the local Whisper model in the background when the resolved engine
    /// is WhisperKit, so the first mic press doesn't wait on it. Called once at app launch.
    func preloadIfNeeded() {
        guard preloadedWhisperKit == nil, resolvedEngine() == .whisperKit else { return }
        let listener = WhisperKitSpeechListener(settings: settings)
        preloadedWhisperKit = listener
        Task { await listener.preload() }
    }

    // MARK: - Public API

    /// Starts listening with the configured engine, falling back to Apple on failure.
    func start() async throws {
        guard !isListening else { return }

        let engine = resolvedEngine()
        do {
            let listener = makeWiredListener(for: engine)
            try await listener.start()
            currentListener = listener
            activeEngine = engine
            isListening = true
        } catch where engine != .apple {
            ActivityLog.append("speech: \(engine.rawValue) failed (\(error.localizedDescription)), falling back to Apple")
            let listener = makeWiredListener(for: .apple)
            try await listener.start()
            currentListener = listener
            activeEngine = .apple
            isListening = true
        }
    }

    func stop() {
        currentListener?.stop()
        currentListener = nil
        isListening = false
    }

    /// Flushes uncommitted partial speech as an utterance (used on manual stop), then stops.
    func stopAndCommit() {
        if let apple = currentListener as? SpeechListener {
            apple.stopAndCommit()
        } else if let whisper = currentListener as? WhisperKitSpeechListener {
            whisper.stopAndCommit()
        } else {
            currentListener?.stop()
        }
        currentListener = nil
        isListening = false
    }

    /// Currently active engine (may differ from the selection if fallback occurred).
    var currentEngineName: String {
        activeEngine.rawValue
    }

    // MARK: - Engine resolution

    func resolvedEngine() -> SpeechEngine {
        SpeechEngine.resolve(
            selected: SpeechEngine.selected(fromSetting: settings.speechEngine),
            whisperKitModelExists: whisperKitModelExists()
        )
    }

    func whisperKitModelExists() -> Bool {
        if let modelExistsOverride {
            return modelExistsOverride()
        }
        return WhisperKitSpeechListener.existingModelFolder() != nil
    }

    /// Human-readable local-model status for the Settings voice section.
    static var localModelStatusText: String {
        if let folder = WhisperKitSpeechListener.existingModelFolder() {
            return "Local model found: \(folder.lastPathComponent)"
        }
        return "No local Whisper model found (checked Freefall and GhostPepper model folders)."
    }

    // MARK: - Listener wiring

    /// Creates the listener for a concrete engine and forwards every callback to this
    /// service's own handlers, so callers set handlers once on the service. (Without this,
    /// utterances from the inner listener would never reach AppDelegate.)
    private func makeWiredListener(for engine: SpeechEngine) -> SpeechListening {
        let listener = listenerFactory?(engine) ?? makeListener(for: engine)
        listener.onPartial = { [weak self] text in
            Task { @MainActor [weak self] in self?.onPartial?(text) }
        }
        listener.onUtterance = { [weak self] text in
            Task { @MainActor [weak self] in self?.onUtterance?(text) }
        }
        listener.onLevel = { [weak self] level in
            Task { @MainActor [weak self] in self?.onLevel?(level) }
        }
        listener.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentListener = nil
                self.isListening = false
                self.onError?(message)
            }
        }
        return listener
    }

    private func makeListener(for engine: SpeechEngine) -> SpeechListening {
        switch engine {
        case .whisperKit:
            if let preloadedWhisperKit {
                self.preloadedWhisperKit = nil
                return preloadedWhisperKit
            }
            return WhisperKitSpeechListener(settings: settings)
        case .apple, .auto:
            return SpeechListener(settings: settings)
        }
    }
}