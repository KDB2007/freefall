import Foundation
import FreefallCore

/// Learned per-app playbooks: what has worked (and what failed) in each app, recorded from
/// real executions and shown to the model in later tasks in that app (AppNotes.learned).
/// Stored as Playbook.json next to the user's AppNotes.json; the user's own notes always
/// win - learned entries are additive, capped, and never contain typed text.
@MainActor
final class PlaybookStore {
    static let shared = PlaybookStore()

    private var entries: [String: [String]] = [:]
    /// This task's outcomes, held until the task actually completes: a step that executed
    /// cleanly in a task that ultimately failed is flailing, not a lesson.
    private var pending: [String: [String]] = [:]
    private let maxEntries = 12

    private var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Freefall/Playbook.json")
    }

    func load() {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            entries = decoded.mapValues { $0.filter { !Self.isCoordinateClick($0) } }.filter { !$0.value.isEmpty }
        }
        AppNotes.learned = entries
    }

    func record(bundleID: String, command: String, succeeded: Bool, error: String?) {
        let clean = Self.singleLine(command, max: 90)
        guard !clean.isEmpty, !Self.isCoordinateClick(clean) else { return }
        let text = succeeded ? clean : "avoid: \(clean) \u{2014} \(Self.singleLine(error ?? "failed", max: 60))"
        var list = pending[bundleID] ?? []
        if !list.contains(text) {
            list.append(text)
            if list.count > maxEntries { list.removeFirst(list.count - maxEntries) }
            pending[bundleID] = list
        }
    }

    /// The task completed: merge its outcomes into the playbook and persist. Outcomes from a
    /// step-limit pause stay pending across the next task ("keep going"), so they are committed
    /// when that continuation completes. Stopped and failed tasks call `discardPending` instead.
    func commitPending() {
        guard !pending.isEmpty else { return }
        for (bundleID, list) in pending {
            var merged = entries[bundleID] ?? []
            for text in list where !merged.contains(text) { merged.append(text) }
            if merged.count > maxEntries { merged.removeFirst(merged.count - maxEntries) }
            entries[bundleID] = merged
        }
        pending.removeAll()
        AppNotes.learned = entries
        save()
    }

    /// The task failed, was stopped or declined: its outcomes teach nothing.
    func discardPending() {
        pending.removeAll()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Raw point clicks ("Click 640,760") are window-position noise, not lessons.
    private static func isCoordinateClick(_ entry: String) -> Bool {
        guard entry.hasPrefix("Click ") else { return false }
        let rest = entry.dropFirst(6)
        return !rest.isEmpty && rest.allSatisfy { $0.isNumber || $0 == "," }
    }

    private static func singleLine(_ text: String, max: Int) -> String {
        let collapsed = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return collapsed.count > max ? String(collapsed.prefix(max)) + "\u{2026}" : collapsed
    }
}
