import AppKit
import Foundation

/// Requests simple enough to run without asking the model: "open Safari", "scroll down", "new tab".
/// They still go through the risk gate and the executor's own checks. Anything this grammar doesn't
/// recognize exactly, or an `open` that fails, goes to the model as usual.
///
/// Shortcuts depend on the app in front: ⌘R is Reload in a browser but Reply in Mail and Run in Xcode,
/// ⌘T is a new tab in a browser but the Fonts panel in Mail, and ⌘W closes the whole window in an app
/// without tabs. Those go to the model unless the frontmost app is one where they mean what was asked.
public enum InstantCommands {

    /// The commands for `instruction`, or nil when it needs the model.
    /// - Parameters:
    ///   - frontmostBundleID: The app that will get the keys (nil when unknown: app-specific
    ///     shortcuts then go to the model).
    ///   - frontIsSelf: Freefall itself is in front (after Settings): every key shortcut would land in its
    ///     own windows ("paste" into a Settings field), so they all go to the model, which hands activation
    ///     back first. Scrolls and `open` stay instant.
    ///   - lastScroll: The last instant scroll and when it ran, for "again" / "more".
    public static func actions(for instruction: String, frontmostBundleID: String? = nil, frontIsSelf: Bool = false,
                               lastScroll: (at: Date, dy: Int)? = nil, now: Date = Date(),
                               runningAppDisplayName: ((String) -> String?)? = nil) -> [Action]? {
        let text = normalized(instruction)
        guard !text.isEmpty, text.count <= 60 else { return nil }
        if frontIsSelf, globalShortcuts[text] != nil || tabShortcuts[text] != nil || browserShortcuts[text] != nil {
            return nil
        }
        if let keys = globalShortcuts[text] { return [.key([keys])] }
        // A gated phrase never falls through to `open` or `scroll` ("new tab" in Mail is not "open tab").
        if let keys = tabShortcuts[text] {
            return frontmostBundleID.map(KnownApps.tabbedBundleIDs.contains) == true ? [.key([keys])] : nil
        }
        if let keys = browserShortcuts[text] {
            return frontmostBundleID.map(KnownApps.browserBundleIDs.contains) == true ? [.key([keys])] : nil
        }
        if let repeated = repeatScroll(text, lastScroll: lastScroll, now: now) { return [repeated] }
        if let scroll = scroll(text) { return [scroll] }
        if let close = closeApp(text, runningAppDisplayName: runningAppDisplayName) { return close }
        if let open = open(text, original: instruction) { return [open] }
        return nil
    }

    // MARK: Grammar

    /// Shortcuts that mean the same in nearly every Mac app.
    private static let globalShortcuts: [String: KeyCombo] = [
        "new window": KeyCombo(modifiers: [.command], key: "n"),
        "open a new window": KeyCombo(modifiers: [.command], key: "n"),
        "undo": KeyCombo(modifiers: [.command], key: "z"),
        "redo": KeyCombo(modifiers: [.command, .shift], key: "z"),
        "copy": KeyCombo(modifiers: [.command], key: "c"),
        "copy that": KeyCombo(modifiers: [.command], key: "c"),
        "paste": KeyCombo(modifiers: [.command], key: "v"),
        "paste it": KeyCombo(modifiers: [.command], key: "v"),
        "select all": KeyCombo(modifiers: [.command], key: "a"),
        "save": KeyCombo(modifiers: [.command], key: "s"),
        "save it": KeyCombo(modifiers: [.command], key: "s"),
        "find": KeyCombo(modifiers: [.command], key: "f"),
        "zoom in": KeyCombo(modifiers: [.command], key: "="),
        "zoom out": KeyCombo(modifiers: [.command], key: "-"),
    ]

    /// Tab shortcuts, only for apps with tabs (`KnownApps.tabbedBundleIDs`).
    private static let tabShortcuts: [String: KeyCombo] = [
        "new tab": KeyCombo(modifiers: [.command], key: "t"),
        "open a new tab": KeyCombo(modifiers: [.command], key: "t"),
        "open new tab": KeyCombo(modifiers: [.command], key: "t"),
        "close tab": KeyCombo(modifiers: [.command], key: "w"),
        "close this tab": KeyCombo(modifiers: [.command], key: "w"),
        "close the tab": KeyCombo(modifiers: [.command], key: "w"),
        "reopen closed tab": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "next tab": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "previous tab": KeyCombo(modifiers: [.command, .shift], key: "["),
    ]

    /// Browser shortcuts, only for browsers (`KnownApps.browserBundleIDs`).
    private static let browserShortcuts: [String: KeyCombo] = [
        "reload": KeyCombo(modifiers: [.command], key: "r"),
        "reload the page": KeyCombo(modifiers: [.command], key: "r"),
        "refresh": KeyCombo(modifiers: [.command], key: "r"),
        "refresh the page": KeyCombo(modifiers: [.command], key: "r"),
        "go back": KeyCombo(modifiers: [.command], key: "["),
        "go forward": KeyCombo(modifiers: [.command], key: "]"),
    ]

    /// How long after an instant scroll "again" or "more" repeats it.
    static let repeatScrollWindow: TimeInterval = 15

    /// "again" / "more" repeat the last instant scroll, "a little more" by half, shortly after it.
    private static func repeatScroll(_ text: String, lastScroll: (at: Date, dy: Int)?, now: Date) -> Action? {
        guard let lastScroll, lastScroll.dy != 0, now.timeIntervalSince(lastScroll.at) <= repeatScrollWindow else { return nil }
        switch text {
        case "again", "more": return .scroll(nil, dx: 0, dy: lastScroll.dy)
        case "a little more", "a bit more":
            let half = lastScroll.dy / 2
            return .scroll(nil, dx: 0, dy: half == 0 ? lastScroll.dy.signum() : half)
        default: return nil
        }
    }

    /// Lines in a "page down".
    static let pageLines = 25

    private static func scroll(_ text: String) -> Action? {
        let amounts: [String: Int] = ["": 5, " a bit": 2, " a little": 2, " a lot": 15, " more": 5, " a page": pageLines]
        for (direction, sign) in [("down", 1), ("up", -1)] {
            if text == "page \(direction)" { return .scroll(nil, dx: 0, dy: sign * pageLines) }
            for (suffix, lines) in amounts where text == "scroll \(direction)\(suffix)" {
                return .scroll(nil, dx: 0, dy: sign * lines)
            }
        }
        return nil
    }

    /// "close Spotify", "quit Spotify" — only for a short, plain app name that is
    /// actually running (otherwise the model handles it, e.g. to report it isn't open).
    /// Returns open → wait → ⌘Q: the executor's `open` fronts the app and tracks it as
    /// this batch's opened app, so the executor's app-scope guard verifies frontmost
    /// before ⌘Q lands. "close tab/window" never reaches here (tab grammar above);
    /// "close the settings" is blocked by the word list.
    private static func closeApp(_ text: String, runningAppDisplayName: ((String) -> String?)?) -> [Action]? {
        let verbs = ["close ", "quit ", "exit ", "kill "]
        guard let verb = verbs.filter({ text.hasPrefix($0) }).max(by: { $0.count < $1.count }) else { return nil }
        let target = String(text.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
        let words = target.split(separator: " ")
        guard !target.isEmpty, words.count <= 3 else { return nil }
        let blocked: Set<Substring> = ["the", "my", "a", "an", "this", "that", "it", "new", "and", "then", "in", "on",
                                       "with", "for", "to", "from", "of", "all", "last", "latest", "first", "next",
                                       "previous", "settings", "preferences", "file", "folder", "tab", "window", "email",
                                       "message", "link", "page", "document"]
        guard words.allSatisfy({ !blocked.contains($0) }),
              target.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "." }) else { return nil }

        let lookup = runningAppDisplayName ?? { name in
            NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier?.lowercased() == name || $0.localizedName?.lowercased() == name
            })?.localizedName
        }
        guard let displayName = lookup(target) else { return nil }
        return [.open(displayName), .wait(milliseconds: 300),
                .key([KeyCombo(modifiers: [.command], key: "q")])]
    }

    /// "open Safari", "launch Notes", "switch to Slack", "go to github.com". Only a short name or address:
    /// "open the settings", "open Safari and search for…" or "open my last email" need the model.
    private static func open(_ text: String, original: String) -> Action? {
        let verbs = ["open ", "launch ", "start ", "switch to ", "go to ", "open up "]
        guard let verb = verbs.filter({ text.hasPrefix($0) }).max(by: { $0.count < $1.count }) else { return nil }
        let target = String(text.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
        let words = target.split(separator: " ")
        guard !target.isEmpty, words.count <= 3 else { return nil }
        let looksLikeAddress = isAddress(target)
        if verb == "go to " && !looksLikeAddress { return nil } // "go to settings" is a place inside an app
        if !looksLikeAddress {
            let blocked: Set<Substring> = ["the", "my", "a", "an", "this", "that", "it", "new", "and", "then", "in", "on",
                                           "with", "for", "to", "from", "of", "all", "last", "latest", "first", "next",
                                           "previous", "settings", "preferences", "file", "folder", "tab", "window", "email",
                                           "message", "link", "page", "document"]
            guard words.allSatisfy({ !blocked.contains($0) }),
                  target.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "." }) else { return nil }
        }
        // The user's own spelling (the app name's case matters for display, not for launching).
        let originalTrimmed = stripPunctuation(original.trimmingCharacters(in: .whitespacesAndNewlines))
        let originalTarget = originalTrimmed.count >= target.count ? String(originalTrimmed.suffix(target.count)) : target
        return .open(originalTarget.lowercased() == target ? originalTarget : target)
    }

    private static func isAddress(_ target: String) -> Bool {
        guard !target.contains(" ") else { return false }
        if target.hasPrefix("http://") || target.hasPrefix("https://") { return true }
        let parts = target.split(separator: ".")
        guard parts.count >= 2, let tld = parts.last, (2...6).contains(tld.count), tld.allSatisfy(\.isLetter) else { return false }
        return parts.allSatisfy { !$0.isEmpty }
    }

    // MARK: Normalizing

    static func normalized(_ instruction: String) -> String {
        var t = stripPunctuation(instruction.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
        for prefix in ["please ", "can you ", "could you ", "hey freefall ", "freefall "] where t.hasPrefix(prefix) {
            t.removeFirst(prefix.count)
        }
        for suffix in [" please", " for me"] where t.hasSuffix(suffix) {
            t.removeLast(suffix.count)
        }
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func stripPunctuation(_ s: String) -> String {
        var t = s
        while let last = t.last, ".!?".contains(last) { t.removeLast() }
        return t
    }
}

/// Bundle ids of apps whose shortcuts instant commands rely on.
public enum KnownApps {
    /// Browsers: ⌘R reloads, ⌘[ and ⌘] go back and forward, and ⌘L focuses the address bar. The one
    /// list for both instant commands and `AppLauncher.frontmostBrowserWithWindow` (loading pages in
    /// the current tab).
    public static let browserBundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
        "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac", "org.mozilla.firefox",
        "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "app.zen-browser.zen", "org.chromium.Chromium",
    ]

    /// Apps where ⌘T, ⌘W and ⇧⌘[ ] mean tabs: the browsers, Finder and the terminals.
    public static let tabbedBundleIDs: Set<String> = browserBundleIDs.union([
        "com.apple.finder", "com.apple.Terminal", "com.googlecode.iterm2",
    ])
}

/// Short tips about an app's quirks, shown to the model in the `<screen>` block while that app is in front.
/// Built in for common apps; `custom` (from the user's AppNotes.json, keyed by bundle id) adds to or
/// replaces them.
public enum AppNotes {
    public static let builtIn: [String: String] = [
        "com.apple.Safari": "⌘L focuses the address bar; ⌘T opens a tab; type a URL then Return to load it",
        "com.google.Chrome": "⌘L focuses the address bar; ⌘T opens a tab; type a URL then Return to load it",
        "company.thebrowser.Browser": "⌘L opens the command bar for URLs and search; ⌘T opens a new tab",
        "org.mozilla.firefox": "⌘L focuses the address bar; ⌘T opens a tab",
        "com.apple.finder": "⇧⌘G opens Go to Folder (type a path); ⌘⌫ moves the selection to the Trash (destructive); Return renames",
        "com.apple.mail": "⌘N starts a message; ⇧⌘D sends it (needs confirmation); the To field takes Return between addresses",
        "com.apple.MobileSMS": "Return sends a message; ⌘N starts a new conversation",
        "com.tinyspeck.slackmacgap": "⌘K jumps to a channel or person; Return sends a message; ⇧Return adds a line break",
        "com.hnc.Discord": "⌘K jumps to a channel or server; Return sends a message",
        "com.apple.Notes": "⌘N makes a note; the first line becomes its title",
        "com.apple.iCal": "⌘N makes an event; type a natural phrase like 'Lunch tomorrow at 1pm'",
        "com.apple.reminders": "⌘N adds a reminder to the selected list",
        "com.apple.Music": "Space plays or pauses; ⌘F searches the library",
        "com.spotify.client": "Space plays or pauses; ⌘L focuses search",
        "com.apple.systempreferences": "⌘F or the sidebar search field finds a setting by name",
        "com.apple.Terminal": "Return runs the typed command: check commands before sending Return",
        "com.googlecode.iterm2": "Return runs the typed command: check commands before sending Return",
        "com.microsoft.VSCode": "⇧⌘P opens the command palette; ⌘P opens a file by name",
        "com.apple.TextEdit": "⌘N makes a document; ⌘S saves",
    ]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var customNotes: [String: String] = [:]
    nonisolated(unsafe) private static var learnedNotes: [String: [String]] = [:]

    /// Notes from the user, keyed by bundle id. An empty string hides a built-in note.
    public static var custom: [String: String] {
        get { lock.withLock { customNotes } }
        set { lock.withLock { customNotes = newValue } }
    }

    public static func note(forBundleID bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        let note = custom[bundleID] ?? builtIn[bundleID]
        return note?.isEmpty == false ? note : nil
    }

    /// What has worked and failed in this app on past tasks (the app target's PlaybookStore),
    /// keyed by bundle id. Additive only: the user's own notes above always win.
    public static var learned: [String: [String]] {
        get { lock.withLock { learnedNotes } }
        set { lock.withLock { learnedNotes = newValue } }
    }

    /// The learned entries for one app, newest last, capped for the prompt.
    public static func learnedNote(forBundleID bundleID: String?) -> String? {
        guard let bundleID, let list = learned[bundleID], !list.isEmpty else { return nil }
        return list.suffix(4).joined(separator: " \u{00B7} ")
    }

    /// Parses an AppNotes.json file: `{"com.apple.Safari": "…"}`. Invalid files give no notes.
    public static func parse(_ data: Data) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}
