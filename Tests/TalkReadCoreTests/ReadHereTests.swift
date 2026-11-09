import XCTest
@testable import TalkReadCore

/// Read from here (1.0): the reveal key's state machine, a paragraph's start in plain text, the node join, and the
/// two settings.
final class ReadHereTests: XCTestCase {
    func testOnlyT3CodesOwnInterfaceIsLimitedToTheChat() {
        XCTAssertTrue(ReadHere.isT3Interface(url: URL(string: "t3code://app/thread/1")))
        XCTAssertTrue(ReadHere.isT3Interface(url: nil), "no URL keeps the chat-only rule")
        for preview in ["about:srcdoc", "data:text/html,<p>hi</p>", "http://localhost:5173/", "https://claude.ai/artifact/x", "file:///tmp/a.html"] {
            XCTAssertFalse(ReadHere.isT3Interface(url: URL(string: preview)), preview)
        }
    }

    func testGlyphShowsOnceTheKeyIsHeldAloneForTheDelay() {
        var r = RevealState()
        XCTAssertEqual(r.handle(.keyDown, at: 0), [])
        XCTAssertEqual(r.tick(at: RevealState.delay - 0.01), [])
        XCTAssertEqual(r.tick(at: RevealState.delay), [.show])
        XCTAssertTrue(r.isShown)
        XCTAssertEqual(r.tick(at: 2), [], "shows once")
        XCTAssertEqual(r.handle(.keyUp, at: 3), [.hide])
        XCTAssertFalse(r.isShown)
    }

    func testAShortcutBeforeTheDelayNeverShowsTheGlyph() {
        var r = RevealState()
        _ = r.handle(.keyDown, at: 0)
        XCTAssertEqual(r.handle(.otherKey, at: 0.1), [], "⌥D on its way")
        XCTAssertEqual(r.tick(at: 1), [])
        XCTAssertEqual(r.handle(.keyUp, at: 1.2), [])
        _ = r.handle(.keyDown, at: 2)
        XCTAssertEqual(r.tick(at: 2 + RevealState.delay), [.show], "a fresh hold shows again")
    }

    func testAnotherKeyHidesAGlyphOnShowAndAMissedKeyUpHeals() {
        var r = RevealState()
        _ = r.handle(.keyDown, at: 0)
        _ = r.tick(at: 1)
        XCTAssertEqual(r.handle(.otherKey, at: 1.5), [.hide])
        XCTAssertEqual(r.tick(at: 2), [])
        _ = r.handle(.keyUp, at: 2.5)
        _ = r.handle(.keyDown, at: 3)
        _ = r.tick(at: 4)
        XCTAssertEqual(r.handle(.keyDown, at: 5), [.hide], "a second key-down means the key-up was missed")
        XCTAssertEqual(r.tick(at: 6), [.show])   // not 5 + delay: 5.35 - 5 is just under 0.35 in Double
        XCTAssertEqual(r.reset(), [.hide])
        XCTAssertEqual(r.reset(), [])
    }

    func testParagraphStart() {
        let text = "First paragraph.\nSecond one, with more words.\r\n\nThird."
        let ns = text as NSString
        XCTAssertEqual(ReadHere.paragraphStart(text, at: 5), 0)
        let second = ns.range(of: "Second").location
        XCTAssertEqual(ReadHere.paragraphStart(text, at: ns.range(of: "more").location), second)
        XCTAssertEqual(ReadHere.paragraphStart(text, at: second), second, "the first character of a paragraph is its start")
        XCTAssertEqual(ReadHere.paragraphStart(text, at: ns.range(of: "Third").location + 2), ns.range(of: "Third").location)
        XCTAssertEqual(ReadHere.paragraphStart(text, at: 10_000), ns.range(of: "Third").location, "past the end: the last paragraph")
        XCTAssertEqual(ReadHere.paragraphStart("😀 emoji first\nnext", at: 4), 0, "a surrogate pair is no break")
    }

    func testTrailingTimestampLineIsDropped() {
        XCTAssertEqual(ReadHere.withoutTrailingTimestamp("Done.\n\nNothing else is queued.\n22:48\n"), "Done.\n\nNothing else is queued.")
        XCTAssertEqual(ReadHere.withoutTrailingTimestamp("I left them.\u{FFFC}\u{FFFC}23:01"), "I left them.")
        XCTAssertEqual(ReadHere.withoutTrailingTimestamp("  Lead space kept.\r\nToday\r\n"), "  Lead space kept.")
        XCTAssertEqual(ReadHere.withoutTrailingTimestamp("Meet at 22:48"), "Meet at 22:48")
        XCTAssertEqual(ReadHere.withoutTrailingTimestamp("22:48"), "22:48")
        XCTAssertEqual(ReadHere.withoutTrailingTimestamp("I saved this plan.\u{FFFC}\u{FFFC}4:17\u{FFFC}\u{FFFC}\u{FFFC}Scroll to end\u{FFFC}"), "I saved this plan.")
        XCTAssertEqual(ReadHere.withoutTrailingTimestamp("Press Copy"), "Press Copy", "a word in the sentence stays")
        XCTAssertEqual(ReadHere.withoutTrailingTimestamp("Use this label:\nCopy\n4:17"), "Use this label:\nCopy", "a last line that is a label stays")
        XCTAssertEqual(ReadHere.withoutT3Tail("Run it again.3 changed files\u{FFFC}\u{FFFC}Open diffResources\u{FFFC}Sources/VideoPrompter/Presenter"), "Run it again.")
        XCTAssertEqual(ReadHere.withoutT3Tail("I fixed 3 changed files in the tests."), "I fixed 3 changed files in the tests.", "prose stays")
        XCTAssertEqual(ReadHere.withoutT3Tail("Done.\u{FFFC}\u{FFFC}4:17"), "Done.")
    }

    func testJoinKeepsLinesTogetherAndParagraphsApart() {
        let joined = ReadHere.join([
            ("Talk & Read reads the paragraph ", 100, 140, nil, nil),   // two lines of 20 pt
            ("under the pointer", 120, 140, nil, nil),                  // a link on the second line
            (" to the end.", 120, 140, nil, nil),
            ("A new paragraph after a 16 pt gap.", 156, 176, nil, nil),
            ("   ", 180, 190, nil, nil),                                // whitespace only: dropped
            ("No frame, so a space.", nil, nil, nil, nil),
        ])
        XCTAssertEqual(joined, "Talk & Read reads the paragraph under the pointer to the end.\n\nA new paragraph after a 16 pt gap. No frame, so a space.")
        XCTAssertEqual(ReadHere.join([]), "")
        // One word split by styling, and punctuation in a node of its own, touch: nothing between them. Apart, a space.
        XCTAssertEqual(ReadHere.join([("inter", 100, 120, 10, 40), ("national", 100, 120, 40, 90), (".", 100, 120, 90.5, 93),
                                      ("Next", 100, 120, 98, 130)]), "international. Next")
    }

    func testSettings() throws {
        var s = Settings()
        XCTAssertEqual(s.readHereKey, .leftOption)
        XCTAssertEqual(s.readHereShortcut.display, "⌃⇧A")
        XCTAssertFalse(s.readHereHover, "hover mode is opt in")
        try s.set("readHereHover", to: "on")
        XCTAssertTrue(s.readHereHover)
        XCTAssertEqual(s.readHereHoverApps, [], "hover is everywhere until apps are listed")
        try s.set("readHereHoverApps", to: "com.t3tools.t3code, com.anthropic.claudefordesktop")
        XCTAssertEqual(s.readHereHoverApps, ["com.t3tools.t3code", "com.anthropic.claudefordesktop"])
        try s.set("readHereHoverApps", to: "all")
        XCTAssertEqual(s.readHereHoverApps, [])
        try s.set("readHereKey", to: "off")
        XCTAssertEqual(s.readHereKey, .off)
        XCTAssertThrowsError(try s.set("readHereKey", to: "rightOption"))
        try s.set("dictationHoldKey", to: "fn")
        XCTAssertThrowsError(try s.set("readHereKey", to: "fn"), "Fn is the dictation key")
        try s.set("dictationHoldKey", to: "rightOption")
        try s.set("readHereKey", to: "fn")
        XCTAssertEqual(s.readHereKey, .fn)
        try s.set("dictationHoldKey", to: "fn")
        XCTAssertEqual(s.readHereKey, .leftOption, "dictation takes Fn; the glyph goes back to left Option")
        s.resetShortcuts()
        XCTAssertEqual(s.readHereKey, .leftOption)
        XCTAssertEqual(s.readHereShortcut, Settings().readHereShortcut)
        // A file from before 1.0 that already gave ⌃⇧A to another action keeps it; Read from here starts off.
        let clash = try JSONDecoder().decode(Settings.self, from: Data(#"{"pauseShortcut":{"keyCode":0,"modifiers":393216,"display":"⌃⇧A"}}"#.utf8))
        XCTAssertTrue(clash.readHereShortcut.isOff)
        XCTAssertEqual(clash.action(keyCode: 0, modifiers: Settings.Shortcut.control | Settings.Shortcut.shift), .pause)
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"speed":2.0}"#.utf8))
        XCTAssertEqual(old.readHereKey, .leftOption, "a file from before 1.0 gets the default")
        XCTAssertEqual(old.action(keyCode: 0, modifiers: Settings.Shortcut.control | Settings.Shortcut.shift), .readHere)
    }

    func testAnOlderFileWithNoClashGetsTheDefault() throws {
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"readShortcut":{"keyCode":0,"modifiers":262144,"display":"⌃A"}}"#.utf8))
        XCTAssertEqual(old.readHereShortcut, Settings().readHereShortcut)
    }

    // MARK: hit tests that could reach our own process (the 7 Nov freezes)

    private func win(_ x: Double, _ y: Double, _ w: Double, _ h: Double, layer: Int = 0, alpha: Double = 1, pid: Int32,
                     name: String? = nil) -> ReadHere.ScreenWindow {
        ReadHere.ScreenWindow(bounds: CGRect(x: x, y: y, width: w, height: h), layer: layer, alpha: alpha, pid: pid, name: name)
    }

    func testHitMayReachUsOnlyWhereOurWindowOrTheMenuBarIsOnTop() {
        let me: Int32 = 10, chrome: Int32 = 20, server: Int32 = 1
        let p = CGPoint(x: 500, y: 400)
        let reach = { (w: [ReadHere.ScreenWindow]) in ReadHere.hitMayReachUs(w, at: p, pid: me, clickThrough: "HL") }
        XCTAssertTrue(reach([win(400, 300, 300, 200, layer: 3, pid: me), win(0, 0, 1000, 800, pid: chrome)]), "our mini player on top")
        XCTAssertFalse(reach([win(0, 0, 1000, 800, pid: chrome), win(400, 300, 300, 200, pid: me)]), "our window behind Chrome")
        XCTAssertFalse(reach([win(0, 0, 1000, 800, layer: 3, pid: me, name: "HL"), win(0, 0, 1000, 800, pid: chrome)]), "the click-through highlight")
        XCTAssertFalse(reach([win(0, 0, 1000, 800, alpha: 0, pid: me), win(0, 0, 1000, 800, pid: chrome)]), "an invisible window of ours")
        XCTAssertTrue(reach([win(500, 400, 1, 1, layer: 2_147_483_630, pid: server), win(400, 300, 300, 200, pid: me)]),
                      "the cursor's 1x1 window does not hide ours")
        XCTAssertTrue(reach([win(0, 380, 1920, 30, layer: 24, pid: server)]), "the menu bar, where our status item lives")
        XCTAssertTrue(reach([win(480, 380, 40, 30, layer: 25, pid: 99)]), "a status item")
        XCTAssertTrue(reach([win(450, 350, 200, 300, layer: 101, pid: me)]), "our open menu")
        XCTAssertFalse(reach([win(450, 350, 200, 300, layer: 101, pid: chrome)]), "another app's menu")
        XCTAssertFalse(reach([]), "nothing there")
    }
}
