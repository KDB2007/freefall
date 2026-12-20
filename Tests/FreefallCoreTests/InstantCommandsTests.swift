import XCTest
@testable import FreefallCore

final class InstantCommandsTests: XCTestCase {

    func testOpenSimpleNames() {
        XCTAssertEqual(InstantCommands.actions(for: "Open Safari."), [.open("Safari")])
        XCTAssertEqual(InstantCommands.actions(for: "please launch Visual Studio Code"), [.open("Visual Studio Code")])
        XCTAssertEqual(InstantCommands.actions(for: "switch to Slack"), [.open("Slack")])
        XCTAssertEqual(InstantCommands.actions(for: "go to github.com"), [.open("github.com")])
        XCTAssertEqual(InstantCommands.actions(for: "open https://example.com/a?b=1"), [.open("https://example.com/a?b=1")])
    }

    func testCloseApp() {
        // A running app (looked up through the injected seam): open → wait → ⌘Q.
        let spotifyRunning: (String) -> String? = { $0.lowercased() == "spotify" ? "Spotify" : nil }
        let expected: [Action] = [.open("Spotify"), .wait(milliseconds: 300),
                                  .key([KeyCombo(modifiers: [.command], key: "q")])]
        XCTAssertEqual(InstantCommands.actions(for: "close Spotify", runningAppDisplayName: spotifyRunning), expected)
        XCTAssertEqual(InstantCommands.actions(for: "quit Spotify", runningAppDisplayName: spotifyRunning), expected)
        XCTAssertEqual(InstantCommands.actions(for: "exit Spotify", runningAppDisplayName: spotifyRunning), expected)
        XCTAssertEqual(InstantCommands.actions(for: "please close Spotify", runningAppDisplayName: spotifyRunning), expected)
    }

    func testCloseAppRejectsBlockedWordsAndNonRunningApps() {
        let spotifyRunning: (String) -> String? = { $0.lowercased() == "spotify" ? "Spotify" : nil }
        for text in ["close the Spotify", "close my Spotify", "close settings", "close window"] {
            XCTAssertNil(InstantCommands.actions(for: text, runningAppDisplayName: spotifyRunning), text)
        }
        // Not running: no instant actions (the model reports/handles it).
        XCTAssertNil(InstantCommands.actions(for: "close Spotify", runningAppDisplayName: { _ in nil }))
        XCTAssertNil(InstantCommands.actions(for: "quit NonExistentApp12345", runningAppDisplayName: { _ in nil }))
        // "close tab" stays with the tab grammar, never the app path.
        XCTAssertNil(InstantCommands.actions(for: "close tab", runningAppDisplayName: spotifyRunning))
        XCTAssertEqual(InstantCommands.actions(for: "close tab", frontmostBundleID: "com.apple.Safari"),
                       [.key([KeyCombo(modifiers: [.command], key: "w")])])
    }

    func testRequestsThatNeedTheModel() {
        for text in ["open the settings", "open Safari and search for cats", "open my last email", "go to settings",
                     "open a new folder in Finder", "send an email to Sam", "open", "scroll to the bottom", "open file.txt in Notes",
                     "delete this", "open Notes then write a list"] {
            XCTAssertNil(InstantCommands.actions(for: text), text)
        }
    }

    func testShortcutsGoToTheModelWhenFreefallIsInFront() {
        for text in ["paste", "undo", "select all", "save", "new tab", "reload"] {
            XCTAssertNil(InstantCommands.actions(for: text, frontmostBundleID: "com.apple.Safari", frontIsSelf: true), text)
        }
        XCTAssertEqual(InstantCommands.actions(for: "scroll down", frontIsSelf: true), [.scroll(nil, dx: 0, dy: 5)])
        XCTAssertEqual(InstantCommands.actions(for: "open Safari", frontIsSelf: true), [.open("Safari")])
    }

    func testShortcutsAndScrolling() {
        XCTAssertNil(InstantCommands.actions(for: "New tab"), "unknown app: ⌘T may not mean a tab")
        XCTAssertEqual(InstantCommands.actions(for: "New tab", frontmostBundleID: "com.apple.Safari"),
                       [.key([KeyCombo(modifiers: [.command], key: "t")])])
        XCTAssertEqual(InstantCommands.actions(for: "undo please"), [.key([KeyCombo(modifiers: [.command], key: "z")])])
        XCTAssertEqual(InstantCommands.actions(for: "scroll down"), [.scroll(nil, dx: 0, dy: 5)])
        XCTAssertEqual(InstantCommands.actions(for: "Scroll up a lot!"), [.scroll(nil, dx: 0, dy: -15)])
    }

    func testShortcutsDependOnTheFrontmostApp() {
        let cmd = { (key: String) -> [Action] in [.key([KeyCombo(modifiers: [.command], key: key)])] }
        let cases: [(String, String?, [Action]?)] = [
            ("refresh", "com.apple.mail", nil), // ⌘R is Reply in Mail
            ("refresh", "com.apple.dt.Xcode", nil), // and Run in Xcode
            ("refresh", nil, nil),
            ("refresh", "com.apple.Safari", cmd("r")),
            ("reload the page", "com.google.Chrome", cmd("r")),
            ("new tab", "com.apple.finder", cmd("t")),
            ("new tab", "com.apple.TextEdit", nil), // ⌘T is the Fonts panel
            ("new tab", "com.apple.mail", nil), // and never `open "tab"`
            ("close tab", "com.apple.Preview", nil), // ⌘W would close the window
            ("close tab", "com.googlecode.iterm2", cmd("w")),
            ("undo", nil, cmd("z")),
            ("copy", "com.apple.mail", cmd("c")),
            ("find", "com.apple.mail", cmd("f")),
            ("go back", "com.apple.Safari", cmd("[")),
            ("go back", "com.apple.dt.Xcode", nil), // ⌘[ outdents
            ("go forward", "org.mozilla.firefox", cmd("]")),
            ("go back to the inbox", "com.apple.Safari", nil),
        ]
        for (text, bundle, expected) in cases {
            XCTAssertEqual(InstantCommands.actions(for: text, frontmostBundleID: bundle), expected, "\(text) in \(bundle ?? "nil")")
        }
        XCTAssertTrue(KnownApps.tabbedBundleIDs.isSuperset(of: KnownApps.browserBundleIDs))
        // The one browser list, also used to load pages in the current tab (AppLauncher).
        XCTAssertEqual(KnownApps.browserBundleIDs, [
            "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
            "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac", "org.mozilla.firefox",
            "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "app.zen-browser.zen", "org.chromium.Chromium",
        ], "the same list AppLauncher had, so loading pages in the current tab is unchanged")
    }

    func testPageScrollsAndAgain() {
        XCTAssertEqual(InstantCommands.actions(for: "page down"), [.scroll(nil, dx: 0, dy: 25)])
        XCTAssertEqual(InstantCommands.actions(for: "Page up."), [.scroll(nil, dx: 0, dy: -25)])
        XCTAssertEqual(InstantCommands.actions(for: "scroll down a page"), [.scroll(nil, dx: 0, dy: 25)])
        let now = Date()
        let recent = (at: now.addingTimeInterval(-5), dy: -15)
        XCTAssertEqual(InstantCommands.actions(for: "again", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -15)])
        XCTAssertEqual(InstantCommands.actions(for: "more", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -15)])
        XCTAssertEqual(InstantCommands.actions(for: "a little more", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -7)])
        XCTAssertNil(InstantCommands.actions(for: "again", lastScroll: (now.addingTimeInterval(-20), 5), now: now), "too long ago")
        XCTAssertNil(InstantCommands.actions(for: "again"), "no scroll to repeat")
        XCTAssertEqual(InstantCommands.actions(for: "scroll down more"), [.scroll(nil, dx: 0, dy: 5)])
    }

    func testAppNotesInTheScreenBlock() {
        let safari = ScreenObservation(appName: "Safari", bundleID: "com.apple.Safari", canvas: .unknown, elements: [])
        XCTAssertTrue(ObservationFormatter.format(safari).contains("app notes: ⌘L focuses the address bar"))
        AppNotes.custom = ["com.apple.Safari": "", "com.example.App": "Use the sidebar <b>"]
        defer { AppNotes.custom = [:] }
        XCTAssertFalse(ObservationFormatter.format(safari).contains("app notes:"), "an empty custom note hides the built-in one")
        let custom = ScreenObservation(appName: "App", bundleID: "com.example.App", canvas: .unknown, elements: [])
        XCTAssertTrue(ObservationFormatter.format(custom).contains("app notes: Use the sidebar ‹b>"), "cleaned like screen text")
        XCTAssertEqual(AppNotes.parse(Data(#"{"a": "b"}"#.utf8)), ["a": "b"])
        XCTAssertEqual(AppNotes.parse(Data("not json".utf8)), [:])
    }
}
