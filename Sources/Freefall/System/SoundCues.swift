import AppKit
import Foundation

/// Subtle completion sounds: a soft tick while the agent acts, a chime when a task
/// finishes. Off unless "Play action sounds" is enabled in Settings.
@MainActor
final class SoundCues {
    private let settings: AppSettings
    private var lastTickAt = Date.distantPast

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// A quiet tick for an agent step. Throttled so a burst of steps doesn't chatter.
    func tick() {
        guard settings.soundCues else { return }
        let now = Date()
        guard now.timeIntervalSince(lastTickAt) >= 0.15 else { return }
        lastTickAt = now
        play("Tink")
    }

    /// Task finished: a gentle chime on success, a low tone on failure.
    func finish(successfully: Bool) {
        guard settings.soundCues else { return }
        play(successfully ? "Glass" : "Basso")
    }

    private func play(_ name: String) {
        guard let sound = NSSound(named: NSSound.Name(name)) else { return }
        sound.volume = 0.35
        sound.play()
    }
}