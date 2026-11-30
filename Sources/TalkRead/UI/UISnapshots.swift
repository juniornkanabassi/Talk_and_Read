// `TalkRead --selftest-ui-snapshots` (the lead wires the argv case to `UISnapshots.run()`): renders every screen offscreen
// to PNG in light and dark, never showing a window, and checks the reader's click and highlight geometry. Owned by WP6.
import AppKit
import PDFKit
import SwiftUI
import TalkReadCore

@MainActor enum UISnapshots {
    static let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TALKREAD_SHOTS"] ?? "/private/tmp/talkread-wp6-shots", isDirectory: true)
    /// Source checkout root (fixtures and icon); this is a developer self-test, not a shipped feature.
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    static let sampleText = """
    The harbour town of Marlowe Quay woke slowly on a grey Tuesday. By a quarter to seven the first ferry had left, carrying \
    two hundred passengers and a van full of fresh bread. "You'll miss it if you dawdle," shouted Mrs Okafor, waving her umbrella \
    at a boy who was, in fact, already running.

    At the council office, the new harbour liaison spread out her notes. The agenda was short but dense: repair the sea wall \
    before the autumn storms, agree the summer ferry timetable, and decide what to do about the gulls.

    Nobody expected the gulls to take the longest.
    """

    static func run() -> Int32 {
        guard let home = ProcessInfo.processInfo.environment["TALKREAD_HOME"], !home.isEmpty else {
            print("Set TALKREAD_HOME to a disposable folder first (the self-test writes sample files there).")
            return 2
        }
        NSApplication.shared.setActivationPolicy(.prohibited)   // no Dock icon, no activation, no windows on screen
        if let icon = NSImage(contentsOf: repo.appendingPathComponent("Resources/AppIcon.icns")) { NSApp.applicationIconImage = icon }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Paths.documents, withIntermediateDirectories: true)
        let pdfFixture = repo.appendingPathComponent("Tests/Fixtures/documents/sample.pdf")
        try? FileManager.default.removeItem(at: Paths.documents.appendingPathComponent("sample.pdf"))
        try? FileManager.default.copyItem(at: pdfFixture, to: Paths.documents.appendingPathComponent("sample.pdf"))
        WordMapEditor.save([.init(key: "Okafor", value: "oh-KAH-for"), .init(key: "Nguyen", value: "win")], to: Paths.pronunciations)
        WordMapEditor.save([.init(key: "talk and read", value: "Talk & Read"), .init(key: "marlow key", value: "Marlowe Quay")], to: Paths.vocabulary)

        let model = AppModel.shared
        model.settings.voiceID = "bf_emma"
        model.settings.speed = 1.5
        let data = sample()
        let empty = ViewData(voices: data.voices, library: [], recentReads: [], dictations: [], permissions: Permissions(),
                             voiceModel: .missing(megabytes: 330), dictationModel: .missing(megabytes: 570), documentText: { _ in "" })
        let tokens = TextKit.tokenize(sampleText)
        let line = ReadingText.karaoke(text: sampleText, tokens: tokens, sentences: ReadingText.sentenceRanges(tokens), token: 9)

        func router(_ pane: WindowRouter.Pane, _ path: [LibraryItem] = []) -> WindowRouter {
            let r = WindowRouter()
            r.pane = pane
            r.libraryPath = path
            return r
        }
        let main = CGSize(width: 980, height: 680)
        var pdfData = data
        pdfData.previewToken = 24
        var shots: [(String, CGSize, Bool, AnyView)] = [
            ("main-home", main, true, AnyView(MainWindowContent(model: model, data: data, router: router(.home)))),
            ("main-home-first-run", main, true, AnyView(MainWindowContent(model: model, data: empty, router: router(.home)))),
            ("main-library", main, true, AnyView(MainWindowContent(model: model, data: data, router: router(.library)))),
            ("main-library-empty", main, true, AnyView(MainWindowContent(model: model, data: empty, router: router(.library)))),
            ("main-reader-text", main, true, AnyView(MainWindowContent(model: model, data: data, router: router(.library, [data.library[1]])))),
            ("main-reader-pdf", main, true, AnyView(MainWindowContent(model: model, data: pdfData, router: router(.library, [data.library[0]])))),
            ("main-dictation", main, true, AnyView(MainWindowContent(model: model, data: data, router: router(.dictation)))),
            ("main-dictation-vocabulary", main, true, AnyView(DictationPane(model: model, data: data, showVocabulary: true).frame(width: 760, height: 620))),
            ("main-voices", CGSize(width: 980, height: 1120), true, AnyView(SettingsContent(model: model, data: data, tab: .voices))),
            ("main-settings", main, true, AnyView(SettingsContent(model: model, data: data, tab: .general))),
            ("open-web-page", CGSize(width: 480, height: 240), true, AnyView(WebPageSheet(model: model, router: router(.library)))),
        ]
        for tab in SettingsContent.Tab.allCases {
            let height: CGFloat
            switch tab {
            case .voices: height = 1120
            case .shortcuts: height = 1180
            case .models: height = 900
            default: height = 560
            }
            shots.append(("settings-\(tab.rawValue)", CGSize(width: 760, height: height), true, AnyView(SettingsContent(model: model, data: data, tab: tab))))
        }
        // D8: the Home history. The whole page, then the section alone in each state (hover, filters, search, paging, empty).
        let history = historySample(base: data)
        shots.append(("main-home-history", CGSize(width: 980, height: 1400), true, AnyView(MainWindowContent(model: model, data: history, router: router(.home)))))
        func section(_ d: ViewData, _ height: CGFloat, filter: HistoryFilter = .all, search: String = "", hovered: UUID? = nil, page: Int = History.pageSize) -> AnyView {
            AnyView(HomeHistory(model: model, data: d, filter: filter, search: search, hoveredID: hovered, pageSize: page)
                .padding(28).frame(width: 880, height: height, alignment: .topLeading).background(Theme.surface))
        }
        shots += [
            ("home-history", CGSize(width: 880, height: 1160), false, section(history, 1160, hovered: history.recentReads[1].id)),
            ("home-history-read", CGSize(width: 880, height: 700), false, section(history, 700, filter: .read)),
            ("home-history-dictated", CGSize(width: 880, height: 700), false, section(history, 700, filter: .dictated)),
            ("home-history-search", CGSize(width: 880, height: 420), false, section(history, 420, search: "ferry")),
            ("home-history-search-app", CGSize(width: 880, height: 420), false, section(history, 420, search: "NOTES")),
            ("home-history-no-match", CGSize(width: 880, height: 240), false, section(history, 240, search: "zzzz")),
            ("home-history-paged", CGSize(width: 880, height: 440), false, section(history, 440, page: 3)),
            ("home-history-empty", CGSize(width: 880, height: 240), false, section(empty, 240)),
        ]
        // Every step allowed and downloaded, then first-run states: nothing allowed, the download under way (shown from the
        // welcome step on), and a failed download with its retry.
        func onboarding(_ name: String, _ d: ViewData, _ step: OnboardingContent.Step) {
            shots.append((name, CGSize(width: 600, height: 540), true, AnyView(OnboardingContent(model: model, data: d, onFinish: {}, step: step.rawValue))))
        }
        for step in OnboardingContent.Step.allCases { onboarding("onboarding-\(step.rawValue + 1)", data, step) }
        var downloading = empty
        downloading.voiceModel = .downloading(progress: 0.42)
        downloading.dictationModel = .missing(megabytes: 570)
        var failed = empty
        failed.voiceModel = .ready
        failed.dictationModel = .failed("The Internet connection appears to be offline.")
        var ready = data
        ready.permissions = Permissions(accessibility: true, microphone: true, screenRecording: true)
        (ready.voiceModel, ready.dictationModel) = (.ready, .ready)
        onboarding("onboarding-models-ready", ready, .models)
        onboarding("onboarding-welcome-downloading", downloading, .welcome)
        onboarding("onboarding-accessibility-not-allowed", downloading, .accessibility)
        onboarding("onboarding-microphone-not-allowed", empty, .microphone)
        onboarding("onboarding-screen-recording-not-allowed", failed, .screenRecording)
        onboarding("onboarding-models-downloading", downloading, .models)
        onboarding("onboarding-models-failed", failed, .models)
        onboarding("onboarding-models-missing", empty, .models)
        // One primary action per step, and a way past each one that waits on the user.
        let actions: [(String, ViewData, OnboardingContent.Step, String, OnboardingContent.Action, String?)] = [
            ("welcome", empty, .welcome, "Get started", .next, nil),
            ("accessibility refused", empty, .accessibility, "Allow Accessibility…", .allow(.accessibility), "Not now"),
            ("accessibility allowed", data, .accessibility, "Continue", .next, nil),
            ("screen recording optional", empty, .screenRecording, "Allow Screen Recording…", .allow(.screenRecording), "Skip"),
            ("models missing", empty, .models, "Download, \(Theme.size(900))", .download, "Skip for now"),
            ("models downloading", downloading, .models, "Continue", .next, nil),
            ("models ready", ready, .models, "Continue", .next, nil),
            ("models failed", failed, .models, "Try again", .download, "Skip for now"),
            ("reading demo", data, .tryReading, "Continue", .next, "Skip demo"),
            ("dictation demo", data, .tryDictation, "Continue", .next, "Skip demo"),
            ("last step", data, .shortcuts, "Start using Talk & Read", .finish, nil),
        ]
        var actionFailures = 0
        for (name, d, step, title, action, skip) in actions {
            let got = OnboardingContent.primary(step: step.rawValue, data: d)
            let gotSkip = OnboardingContent.skip(step: step.rawValue, data: d)?.title
            if got.title != title || got.action != action || gotSkip != skip {
                actionFailures += 1
                print("FAIL onboarding action \(name): \(got.title) / \(gotSkip ?? "-")")
            }
        }
        var firstRun = TalkReadCore.Settings()
        let autoOK = OnboardingView.autoDownloads(firstRun, data: empty, checks: false)
            && !OnboardingView.autoDownloads(firstRun, data: empty, checks: true)      // never in a self-test
            && !OnboardingView.autoDownloads(firstRun, data: ready, checks: false)     // nothing left to fetch
        firstRun.onboardingDone = true
        if !autoOK || OnboardingView.autoDownloads(firstRun, data: empty, checks: false) || firstRun.voiceID != "af_heart" {   // reopened from the menu
            actionFailures += 1
            print("FAIL onboarding auto-download gate or af_heart default")
        }
        if actionFailures == 0 { print("ok   onboarding: one primary action per step, skips, first-run download gate") }
        let voices = data.voices
        func player(_ line: KaraokeLine?, _ state: ReadSession.State?, _ status: String, note: String? = nil, expanded: Bool = false,
                    voiceName: String = "Emma", notice: String? = nil) -> AnyView {
            AnyView(MiniPlayerView(model: model, voices: voices, line: line, state: state, status: status, note: note,
                                   voiceName: voiceName, notice: notice, expanded: .constant(expanded), close: {}).padding(24))
        }
        shots += [
            ("mini-player", CGSize(width: 488, height: 144), false, player(line, .playing, "")),
            // V3: the read fell back to Kokoro; the player names the voice speaking and says why.
            ("mini-player-fallback", CGSize(width: 488, height: 144 + MiniPlayerView.noticeHeight), false,
             player(line, .playing, "", voiceName: "Heart", notice: "Qwen3 could not keep up at 2.50×, so Kokoro is reading the rest.")),
            ("mini-player-subtitles", CGSize(width: 488, height: 244), false, player(line, .playing, "", expanded: true)),
            ("mini-player-clipboard", CGSize(width: 488, height: 144), false, player(line, .paused, "", note: "Reading clipboard")),
            ("mini-player-preparing", CGSize(width: 488, height: 144), false, player(nil, .preparing, "Preparing voice… 34 %")),
            ("mini-player-nothing-selected", CGSize(width: 488, height: 144), false, player(nil, nil, "Select some text first")),
        ]
        // The speed panel at Junior's 2.5x, at a speed off the 0.25 grid (scrolled), above 3x (the blur note) and at both ends.
        func speedPanel(_ speed: Double) -> AnyView {
            AnyView(SpeedPanel(speed: speed, faster: "⌥D", slower: "⌥S", set: { _ in }, step: { _ in })
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous)).padding(24))
        }
        for (name, speed, height) in [("speed-panel", 2.5, 330.0), ("speed-panel-off-grid", 2.6, 330), ("speed-panel-fast", 3.5, 370),
                                      ("speed-panel-min", 0.5, 330), ("speed-panel-max", 4.0, 370)] {
            shots.append((name, CGSize(width: SpeedPanel.width + 48, height: height), false, speedPanel(speed)))
        }

        // The dictation pill (340 pt wide, one line): newest words shown, meter underneath; Copy and the tip once done.
        let wave: [Float] = [0.1, 0.35, 0.6, 0.9, 0.5, 0.25, 0.7, 1, 0.55, 0.3, 0.45]
        let long = "so what I wanted to say is that the quarterly numbers look much better than anyone expected, and the team has been working very hard to get the new release out of the door before the end of the month, which means we should probably celebrate"
        func pill(_ message: String, recording: Bool = true, words: Bool = true, copy: Bool = false, copied: Bool = false) -> AnyView {
            AnyView(DictationPillStatus(message: message, levels: recording ? wave : [], recording: recording, words: words,
                                        copy: copy ? {} : nil, copied: copied, closes: !recording,
                                        tip: copy ? DictationPillStatus.pasteTip(TalkReadCore.Settings().pasteLastShortcut) : nil,
                                        cancel: {}).fixedSize(horizontal: false, vertical: true).padding(24))
        }
        shots += [
            ("pill-listening", CGSize(width: 508, height: 120), false, pill("Listening", words: false)),
            ("pill-partial", CGSize(width: 508, height: 130), false, pill("Hello, this is a short sentence")),
            ("pill-long", CGSize(width: 508, height: 172), false, pill(long)),
            ("pill-long-wide", CGSize(width: 508, height: 172), false, pill(String(repeating: "WWMMWW ", count: 30))),
            ("pill-notice", CGSize(width: 508, height: 172), false, pill("Mic not found, using MacBook Pro Microphone", words: false)),
            ("pill-done", CGSize(width: 508, height: 172), false, pill(long, recording: false)),
            ("pill-done-short", CGSize(width: 508, height: 120), false, pill("Hello, this is a short sentence", recording: false)),
            // P-B: a paste not confirmed (the app did not say it takes text) or not typed, with Copy and the paste-last tip;
            // a confirmed paste ("pill-done", "pill-done-short" above) and a failure with nothing to copy have neither.
            ("pill-done-copy", CGSize(width: 508, height: 120), false, pill(long, recording: false, copy: true)),
            ("pill-done-copied", CGSize(width: 508, height: 120), false, pill("Hello, this is a short sentence", recording: false, copy: true, copied: true)),
            ("pill-failed-copy", CGSize(width: 508, height: 120), false, pill(Inserter.noField, recording: false, words: false, copy: true)),
            ("pill-failed-nothing", CGSize(width: 508, height: 120), false, pill("Didn't catch that", recording: false, words: false)),
        ]

        // Dictating while a read is on screen: one card, the dictation docked on top of the player (Junior, 25 Oct).
        func both(_ message: String, recording: Bool = true, words: Bool = true, copy: Bool = false, expanded: Bool = false) -> AnyView {
            AnyView(CombinedCard {
                DictationPillStatus(message: message, levels: recording ? wave : [], recording: recording, words: words,
                                    copy: copy ? {} : nil, closes: !recording,
                                    tip: copy ? DictationPillStatus.pasteTip(TalkReadCore.Settings().pasteLastShortcut) : nil,
                                    docked: true, cancel: {}).fixedSize(horizontal: false, vertical: true)
            } player: {
                MiniPlayerView(model: model, voices: voices, line: line, state: .playing, status: "", note: nil,
                               voiceName: "Emma", notice: nil, expanded: .constant(expanded), close: {}, surface: false)
            }.padding(24))
        }
        shots += [
            ("combined-listening", CGSize(width: 488, height: 230), false, both("Listening", words: false)),
            ("combined-partial", CGSize(width: 488, height: 230), false, both(long)),
            ("combined-done-copy", CGSize(width: 488, height: 230), false, both(long, recording: false, copy: true)),
            ("combined-subtitles", CGSize(width: 488, height: 330), false, both("Hello, this is a short sentence", expanded: true)),
        ]

        var failures = actionFailures
        let required = Set(["main-home", "main-library", "main-reader-text", "main-reader-pdf", "main-dictation", "open-web-page"]
            + SettingsContent.Tab.allCases.map { "settings-" + $0.rawValue }
            + (1...OnboardingContent.count).map { "onboarding-\($0)" })
        let names = shots.map(\.0)
        if !required.isSubset(of: Set(names)) || Set(names).count != names.count {
            failures += 1
            print("FAIL snapshot coverage: missing or duplicate surfaces")
        } else { print("ok   snapshot coverage: every page, Settings category, onboarding and web sheet") }
        var written = 0
        for (name, size, titled, view) in shots {
            for dark in [false, true] {
                let url = output.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
                if render(view, size: size, titled: titled, dark: dark, to: url, wait: name.contains("pdf") ? 3 : 0.7) { written += 1 } else { failures += 1; print("FAIL render \(url.lastPathComponent)") }
            }
        }
        // The Shortcuts page (S2, S5) at full height: as it opens, listening for keys, a refused duplicate, Speechify open.
        let focus = RecorderFocus.shared
        let duplicate = TalkReadCore.Settings().readShortcut
        let pages: [(String, () -> Void, Bool)] = [
            ("shortcuts", {}, false),
            ("shortcuts-recording", { focus.begin("pauseShortcut") }, false),
            ("shortcuts-duplicate", {
                focus.begin("increaseSpeedShortcut")
                focus.refusal = model.settings.refusal(duplicate, for: "increaseSpeedShortcut").map { ShortcutsPage.message($0, duplicate) }
            }, false),
            ("shortcuts-speechify", {}, true),
        ]
        for (name, setUp, speechify) in pages {
            for dark in [false, true] {
                setUp()
                let url = output.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
                let page = AnyView(ShortcutsPage(model: model, speechifyRunning: { speechify }))
                if render(page, size: CGSize(width: 680, height: speechify ? 1400 : 1320), titled: true, dark: dark, to: url) { written += 1 } else { failures += 1; print("FAIL render \(url.lastPathComponent)") }
                if let key = focus.active { focus.end(key) }
            }
        }
        // The Voices page (V1, V2, V5) at full height, English and French sections: Kokoro chosen, Qwen3 chosen, and Qwen3
        // chosen but not downloaded (its size and a Download button; another voice reads meanwhile).
        var notDownloaded = data
        notDownloaded.voices = data.voices.map { v in var v = v; if v.engine == .qwen { v.installed = false }; return v }
        notDownloaded.models = sampleModels(qwen: false)
        let voicePages: [(String, String, String, ViewData)] = [
            ("voices-kokoro", "af_heart", "ff_siwis", data),
            ("voices-qwen", "qwen.us_warm", "qwen.fr_warm", data),
            ("voices-qwen-not-downloaded", "qwen.us_calm", "ff_siwis", notDownloaded),
        ]
        for (name, english, french, pageData) in voicePages {
            model.settings.voiceID = english
            model.settings.frenchVoiceID = french
            for dark in [false, true] {
                let url = output.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
                let page = AnyView(VoicesPane(model: model, data: pageData))
                if render(page, size: CGSize(width: 820, height: 1060), titled: true, dark: dark, to: url) { written += 1 } else { failures += 1; print("FAIL render \(url.lastPathComponent)") }
            }
        }
        model.settings.voiceID = "bf_emma"
        model.settings.frenchVoiceID = TalkReadCore.Settings().frenchVoiceID
        print("rendered \(written) PNGs to \(output.path)")

        failures += checks(tokens: tokens, line: line)

        let menuBar = MenuBarMenu(model: model, openMain: {}, openSettings: {}, openOnboarding: {})
        print("\nMenu bar menu (stub model state):")
        for row in menuBar.dump() { print("  " + row) }
        print("\nMicrophone submenu (this Mac's inputs, system default chosen):")
        for row in menuBar.dump(menuBar.microphoneMenu(Microphone.inputs(), chosen: nil)) { print("  " + row) }
        print("\nVoice submenu (sample voices, English af_heart, French ff_siwis):")
        for row in menuBar.dump(menuBar.voiceMenu(data.voices, english: "af_heart", french: "ff_siwis")) { print("  " + row) }
        print(failures == 0 ? "PASS ui self-test" : "FAIL ui self-test: \(failures) failing")
        return failures == 0 ? 0 : 1
    }

    /// Offscreen window (never ordered in) → bitmap. Titled windows include the title bar and toolbar.
    static func render(_ view: AnyView, size: CGSize, titled: Bool, dark: Bool, to url: URL, wait: Double = 0.7) -> Bool {
        let style: NSWindow.StyleMask = titled ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.borderless]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if !titled {
            window.isOpaque = false
            window.backgroundColor = dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.86, alpha: 1)   // stand-in desktop
        }
        window.contentView = NSHostingView(rootView: view.environment(\.offscreenRender, true))
        window.setContentSize(size)
        RunLoop.current.run(until: Date().addingTimeInterval(wait))   // let SwiftUI lay out and run .task loads
        guard let content = window.contentView else { return false }
        let target = titled ? content.superview ?? content : content
        target.layoutSubtreeIfNeeded()
        guard let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return false }
        target.cacheDisplay(in: target.bounds, to: rep)
        window.close()
        guard hasVisibleContent(rep), let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }

    /// A written PNG alone can still be blank; inspect a grid of RGB samples for variation.
    static func hasVisibleContent(_ bitmap: NSBitmapImageRep) -> Bool {
        guard bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else { return false }
        var colours = Set<Int>()
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: max(1, bitmap.pixelsHigh / 64)) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: max(1, bitmap.pixelsWide / 64)) {
                guard let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                colours.insert((Int(colour.redComponent * 31) << 10) | (Int(colour.greenComponent * 31) << 5) | Int(colour.blueComponent * 31))
                if colours.count > 8 { return true }
            }
        }
        return false
    }

    // MARK: Logic checks (no windows, no input events)

    static func checks(tokens: [Token], line: KaraokeLine?) -> Int {
        var failures = 0
        func check(_ ok: Bool, _ label: String, _ detail: String) {
            print("\(ok ? "ok  " : "FAIL") \(label.padding(toLength: 34, withPad: " ", startingAt: 0)) \(detail)")
            if !ok { failures += 1 }
        }

        let blank = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for x in 0..<64 { for y in 0..<64 { blank.setColor(.white, atX: x, y: y) } }
        check(!hasVisibleContent(blank), "blank snapshot rejected", "solid bitmap")
        func luminance(_ colour: NSColor) -> Double {
            let c = colour.usingColorSpace(.sRGB)!
            func linear(_ v: CGFloat) -> Double {
                let d = Double(v)
                return d <= 0.04045 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
        }
        for (name, background) in [(NSAppearance.Name.aqua, "#F7F7F4"), (.darkAqua, "#16181D")] {
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                let bg = luminance(NSColor(hex: background)!)
                let fg = luminance(Theme.accentTextNS)
                let ratio = (max(bg, fg) + 0.05) / (min(bg, fg) + 0.05)
                check(ratio >= 4.5, "accent text contrast \(name.rawValue)", String(format: "%.2f:1", ratio))
            }
        }
        check([Space.xs, Space.sm, Space.md, Space.lg, Space.xl, Space.xxl, Space.spacious, Space.section].allSatisfy { $0.truncatingRemainder(dividingBy: 4) == 0 },
              "spacing scale", "every spacing token is a multiple of 4 pt")
        // Text reader: the centre of each word's drawn box maps back to that word (click → read from it), and the box is
        // glyph-tight (not the 1.5× line height).
        let view = ReaderTextView.make()
        view.setFrameSize(NSSize(width: 900, height: 400))
        view.textStorage?.setAttributedString(ReaderTextView.styled(sampleText, wider: false))
        if let lm = view.layoutManager, let tc = view.textContainer { lm.ensureLayout(for: tc) }
        let probes = [0, 9, tokens.count / 2, tokens.count - 1]
        var hits: [String] = []
        var tight = true
        for t in probes {
            let r = NSRange(location: tokens[t].range.lowerBound, length: tokens[t].range.count)
            guard let box = view.glyphRects(r).first else { hits.append("\(t):no box"); continue }
            let found = ReadingText.token(at: view.characterIndexForInsertion(at: NSPoint(x: box.midX, y: box.midY)), in: tokens)
            hits.append("\(t)→\(found.map(String.init) ?? "nil")")
            if found != t { tight = false }
            if box.height > ReaderTextView.font.pointSize * 1.4 { tight = false }
        }
        check(tight, "text click maps to word", hits.joined(separator: " ") + " (box height \(view.glyphRects(NSRange(location: tokens[9].range.lowerBound, length: 1)).first.map { String(format: "%.1f", $0.height) } ?? "?") pt)")
        let between = ReadingText.token(at: tokens[3].range.upperBound + 1, in: tokens)
        check(between == 4, "click between words → next word", "offset after token 3 → \(between.map(String.init) ?? "nil")")

        // PDF reader: a word's selection on page 2 maps back through the page offsets to the same word.
        if let pdf = PDFDocument(url: repo.appendingPathComponent("Tests/Fixtures/documents/sample.pdf")) {
            let (text, starts) = Importer.pdfText(pdf)
            let pdfTokens = TextKit.tokenize(text)
            let pdfView = ClickPDFView()
            pdfView.document = pdf
            pdfView.pageStarts = starts
            var detail: [String] = []
            var ok = starts.count == 2
            for t in [5, pdfTokens.firstIndex { $0.range.lowerBound >= starts[1] }.map { $0 + 3 } ?? 0] {
                let r = NSRange(location: pdfTokens[t].range.lowerBound, length: pdfTokens[t].range.count)
                guard let sel = pdfView.selection(for: r), let page = sel.pages.first else { ok = false; detail.append("\(t):no selection"); continue }
                let b = sel.bounds(for: page)
                let offset = starts[pdf.index(for: page)] + page.characterIndex(at: NSPoint(x: b.midX, y: b.midY))
                let found = ReadingText.token(at: offset, in: pdfTokens)
                detail.append("\(t) \"\(pdfTokens[t].text)\" p\(pdf.index(for: page) + 1)→\(found.map(String.init) ?? "nil")")
                if found != t || sel.string != pdfTokens[t].text { ok = false }
            }
            check(ok, "PDF click maps to word", detail.joined(separator: ", "))
        } else {
            check(false, "PDF click maps to word", "fixture missing")
        }

        // Mini player karaoke: the highlighted range is the spoken word.
        if let line, let w = line.word {
            let shown = (line.current as NSString).substring(with: NSRange(location: w.lowerBound, length: w.count))
            check(shown == tokens[9].text && line.previous == nil && line.next != nil, "karaoke word", "\"\(shown)\" in \"\(line.current.prefix(48))…\"")
        } else { check(false, "karaoke word", "no line") }
        check(ReadingText.sentenceRanges(tokens).count == (tokens.last?.sentence ?? -1) + 1, "sentence ranges", "\(ReadingText.sentenceRanges(tokens).count) sentences")

        // Shortcut recorder and menu key equivalents.
        let r = ShortcutRecorder.make(keyCode: 15, flags: [.control, .option], characters: "r")
        check(r.display == "⌃⌥R" && r.modifiers == (1 << 18 | 1 << 19), "record ⌃⌥R", "\(r.display) modifiers=\(r.modifiers)")
        let s = ShortcutRecorder.make(keyCode: 49, flags: [.command, .shift], characters: " ")
        check(s.display == "⇧⌘Space", "record ⇧⌘Space", s.display)
        let defaults = TalkReadCore.Settings()
        let refusals = [ShortcutRecorder.make(keyCode: 15, flags: [.shift], characters: "r"), ShortcutRecorder.make(keyCode: 15, flags: [], characters: "r"),
                        ShortcutRecorder.make(keyCode: 12, flags: [.command], characters: "q"), ShortcutRecorder.make(keyCode: 0, flags: [.control], characters: "a")]
            .map { s in defaults.refusal(s, for: "pauseShortcut").map { ShortcutsPage.message($0, s) } ?? "accepted" }
        check(refusals[0].contains("Add ⌃") && refusals[1].contains("Add ⌃") && refusals[2].contains("macOS") && refusals[3].contains("Read selection"),
              "refusal messages", refusals.joined(separator: " | "))
        // Sol #15: the hotkeys stand down while a recorder listens; only one listens; a stale end changes nothing.
        let focus = RecorderFocus.shared, a = "readShortcut", b = "pauseShortcut"
        var paused: [Bool] = []
        focus.begin(a); paused.append(AppModel.shared.hotkeysPaused)
        focus.begin(b); paused.append(AppModel.shared.hotkeysPaused && focus.active == b)
        focus.end(a); paused.append(AppModel.shared.hotkeysPaused && focus.active == b)
        focus.end(b); paused.append(AppModel.shared.hotkeysPaused || focus.active != nil)
        check(paused == [true, true, true, false], "recorder pauses hotkeys", "begin a, begin b, end a, end b → \(paused)")
        let key = MenuBarMenu.keyEquivalent(TalkReadCore.Settings().readShortcut)
        check(key?.0 == "a" && key?.1 == [.control], "menu key equivalent", "\(key.map { "\($0.0) \($0.1.rawValue)" } ?? "nil")")
        check(Theme.speedPresets == [1, 1.5, 2, 2.5, 2.75, 3] && Theme.wordsPerMinute(2.5) == Int((Theme.wordsPerMinuteAt1x * 2.5 / 5).rounded()) * 5,
              "speed panel presets", Theme.speedPresets.map { Theme.speed($0) }.joined(separator: " "))

        // 0.3.0 pickers (V1, V2, V5): female model voices only, by model, American first; French separately.
        let voices = sampleVoices
        let en = VoiceGroups.byModel(voices, language: "en"), fr = VoiceGroups.byModel(voices, language: "fr")
        let offered = en.flatMap(\.voices)
        let kokoro = en.first?.voices ?? []
        let noMale = !offered.contains { $0.id.hasPrefix("am_") || $0.id.hasPrefix("bm_") || $0.engine == .system }
        check(en.map(\.model) == [.neural, .qwen] && noMale && offered.allSatisfy { $0.gender == "Female" && $0.language == "en" }
              && kokoro.count == 15 && kokoro.first.map(VoiceGroups.isBritish) == false && kokoro.last.map(VoiceGroups.isBritish) == true,
              "English picker: female, by model", en.map { "\($0.model.modelName) \($0.voices.count)" }.joined(separator: ", ")
                + ", first \(kokoro.first?.id ?? "-"), no male or system voice: \(noMale)")
        check(fr.map { "\($0.model.modelName):\($0.voices.map(\.id).joined())" } == ["Kokoro:ff_siwis", "Qwen3:qwen.fr_warm"],
              "French picker", fr.map { "\($0.model.modelName): \($0.voices.map(\.id).joined(separator: " "))" }.joined(separator: ", "))
        let starts = [VoiceGroups.startVoice(kokoro, kokoro: "bf_emma"), VoiceGroups.startVoice(en.last?.voices ?? [], kokoro: "af_heart"),
                      VoiceGroups.startVoice(fr.first?.voices ?? [], kokoro: "ff_siwis")]
        check(starts == ["bf_emma", "qwen.us_warm", "ff_siwis"], "picking a model starts on", starts.map { $0 ?? "nil" }.joined(separator: ", "))

        // Recovery (PLAN 0.3.0 rev. 8): a voice that cannot play yet → same-language Kokoro → that language's system voice.
        let noQwen = voices.map { v in var v = v; if v.engine == .qwen { v.installed = false }; return v }
        let noKokoro = voices.map { v in var v = v; if v.engine == .neural { v.installed = false }; return v }
        let got = [AppModel.playable("qwen.us_warm", language: "en", englishKokoro: "af_heart", in: voices),
                   AppModel.playable("qwen.us_warm", language: "en", englishKokoro: "bf_emma", in: noQwen),
                   AppModel.playable("qwen.fr_warm", language: "fr", englishKokoro: "af_heart", in: noQwen),
                   AppModel.playable("ff_siwis", language: "fr", englishKokoro: "af_heart", in: noKokoro),
                   AppModel.playable("af_heart", language: "en", englishKokoro: "af_heart", in: noKokoro)]
        check(got.prefix(3).map(\.id) == ["qwen.us_warm", "bf_emma", "ff_siwis"] && got[3].engine == .system && got[3].language == "fr"
              && got[4].engine == .system && got[4].language == "en",
              "voice recovery", got.map { "\($0.name) (\($0.engine.modelName), \($0.language))" }.joined(separator: " | "))

        // Downloads a model needs, as one row with what is left to fetch.
        let qwenRows = sampleModels(qwen: false).filter { VoiceGroups.needs(.qwen, language: "en", title: $0.title) }
        let needs = [VoiceGroups.needs(.neural, language: "en", title: "Kokoro French voice"), VoiceGroups.needs(.neural, language: "fr", title: "Kokoro French voice"),
                     VoiceGroups.needs(.qwen, language: "fr", title: "Parakeet v3 word timing"), VoiceGroups.needs(.neural, language: "fr", title: "Qwen3-TTS 1.7B")]
        let during = ModelStatusRow.combined([ModelRow(title: "Qwen3-TTS 1.7B", megabytes: 3_100, state: .downloading(progress: 0.5))] + qwenRows.dropFirst())
        let halfway = { if case .downloading(let p) = during { abs(p - 0.5 * 3_100 / 3_576) < 0.001 } else { false } }()
        check(qwenRows.count == 2 && needs == [false, true, true, false] && ModelStatusRow.combined(qwenRows) == .missing(megabytes: 3_576)
              && Theme.size(3_576) == "3.6 GB" && halfway,
              "model downloads", "Qwen3 needs \(qwenRows.map(\.title).joined(separator: " + ")) = \(Theme.size(ModelStatusRow.megabytes(qwenRows))); half of Qwen3 → \(during)")

        // Menu bar Voice submenu: grouped by model, female only, ticks on the English and the French voice.
        let bar = MenuBarMenu(model: AppModel.shared, openMain: {}, openSettings: {}, openOnboarding: {})
        let lines = bar.dump(bar.voiceMenu(voices, english: "af_heart", french: "ff_siwis"))
        let headers = lines.filter { $0.hasPrefix("[") }, ticks = lines.filter { $0.hasPrefix("✓ ") }
        let others = lines.filter { l in ["George", "Michael", "Serena", "Ava"].contains { l.contains($0) } }
        check(headers == ["[Kokoro]", "[Qwen3]", "[French]"] && ticks == ["✓ Heart", "✓ Siwis (Kokoro)"] && others.isEmpty && lines.last == "More voices…",
              "voice submenu", "\(headers.joined(separator: " ")), ticked \(ticks.joined(separator: " / ")), \(lines.count) lines, male/system \(others.count)")

        check(MiniPlayerView.height(expanded: false, notice: true) == 118 && MiniPlayerView.height(expanded: true) == 196,
              "mini player grows for the notice", "96 → \(Int(MiniPlayerView.height(expanded: false, notice: true))) pt")
        print("info Language.detect(French sample) = \(Language.detect("Bonjour, je vous lis ce texte en français pour vérifier la langue."))")
        return failures
    }

    // MARK: Sample data (invented)

    /// What the engines list once V-A and V-B are in (plain values; the real Qwen3 names come from its engine): every
    /// Kokoro English voice of both genders in Kokoro's order (British first), French Siwis, the Qwen3 voices, two system voices.
    static let sampleVoices: [Voice] = {
        func kokoro(_ id: String) -> Voice {
            Voice(id: id, name: String(id.dropFirst(3)).capitalized, accent: id.hasPrefix("b") ? "British" : "American",
                  gender: id.dropFirst().hasPrefix("f") ? "Female" : "Male", engine: .neural, installed: true)
        }
        return ["bf_alice", "bf_emma", "bf_isabella", "bf_lily", "bm_george", "bm_lewis", "af_alloy", "af_aoede", "af_bella", "af_heart",
                "af_jessica", "af_kore", "af_nicole", "af_nova", "af_river", "af_sarah", "af_sky", "am_adam", "am_michael"].map(kokoro) + [
            Voice(id: "ff_siwis", name: "Siwis", accent: "French", gender: "Female", engine: .neural, installed: true, language: "fr"),
            Voice(id: "qwen.us_warm", name: "Warm", accent: "American", gender: "Female", engine: .qwen, installed: true),
            Voice(id: "qwen.us_calm", name: "Calm", accent: "American", gender: "Female", engine: .qwen, installed: true),
            Voice(id: "qwen.fr_warm", name: "Warm", accent: "French", gender: "Female", engine: .qwen, installed: true, language: "fr"),
            Voice(id: "com.apple.voice.premium.en-GB.Serena", name: "Serena (Premium)", accent: "British", gender: "Female", engine: .system, installed: true),
            Voice(id: "com.apple.voice.enhanced.en-US.Ava", name: "Ava (Enhanced)", accent: "American", gender: "Female", engine: .system, installed: true),
        ]
    }()

    /// `Engines.downloadables()` as V-A plans them (sizes approximate).
    static func sampleModels(qwen installed: Bool) -> [ModelRow] {
        [ModelRow(title: "Qwen3-TTS 1.7B", megabytes: 3_100, state: installed ? .ready : .missing(megabytes: 3_100)),
         ModelRow(title: "Parakeet v3 word timing", megabytes: 476, state: installed ? .ready : .missing(megabytes: 476)),
         ModelRow(title: "Kokoro French voice", megabytes: 100, state: .ready)]
    }

    /// Reads and dictations over three days with real bundle ids (Notes, Safari, Chrome, ChatGPT, Claude), an old entry that
    /// has a name only (Preview), one app that is not installed and one read inside Talk & Read.
    static func historySample(base: ViewData) -> ViewData {
        let cal = Calendar.current
        func at(_ daysAgo: Int, _ hour: Int, _ minute: Int) -> Date {
            cal.date(byAdding: .minute, value: hour * 60 + minute, to: cal.date(byAdding: .day, value: -daysAgo, to: cal.startOfDay(for: Date()))!)!
        }
        func read(_ d: Int, _ h: Int, _ m: Int, _ app: String?, _ id: String?, _ text: String) -> ReadEntry {
            ReadEntry(id: UUID(), date: at(d, h, m), app: app, text: text, bundleID: id)
        }
        func said(_ d: Int, _ h: Int, _ m: Int, _ app: String?, _ id: String?, _ text: String) -> DictationEntry {
            DictationEntry(id: UUID(), date: at(d, h, m), text: text, app: app, bundleID: id)
        }
        let longRead = "The harbour authority has confirmed that the summer ferry timetable will run from the first of May to the end of September, with an extra late sailing on Fridays and Saturdays. Fares are unchanged, but the council has agreed to review concessions for residents after a long debate about the gulls, the car park and the cost of repainting the lighthouse. Visitors are asked to arrive twenty minutes before departure."
        var data = base
        data.recentReads = [
            read(0, 14, 32, "Safari", "com.apple.Safari", "The council agreed the summer ferry timetable after a long debate about the gulls."),
            read(0, 9, 48, "Google Chrome", "com.google.Chrome", longRead),
            read(1, 16, 2, "Claude", "com.anthropic.claudefordesktop", "Here is the plan. First, split the work into three bounded tasks, then review each diff before anything is merged."),
            read(1, 12, 15, nil, nil, "Pasted into Talk & Read to listen to while I made lunch."),
            read(2, 17, 40, "Preview", nil, "Section 4: the duty of care owed by a harbour authority to visitors."),
            read(2, 8, 5, "Mail", "com.apple.mail", "Hi Junior, the draft is attached. Could you read it before Thursday?"),
        ]
        data.dictations = [
            said(0, 11, 5, "Notes", "com.apple.Notes", "Remember to book the ferry for the 14th, the early one at 6:10, and ask about the bike space."),
            said(1, 18, 20, "ChatGPT", "com.openai.chat", "Can you summarise the difference between a licence and a lease in two short paragraphs?"),
            said(1, 9, 30, "Obscure Editor", "com.example.not-installed", "Rename the variable, then run the tests again."),
            said(2, 13, 10, "Messages", nil, "Can we move the call to 3 pm?"),
            said(2, 10, 0, nil, nil, "Dictated with no app known."),
        ]
        return data
    }

    static func sample() -> ViewData {
        let now = Date()
        let voices = sampleVoices
        func item(_ title: String, _ kind: String, _ file: String, _ days: Double, _ position: Int) -> LibraryItem {
            LibraryItem(id: UUID(), title: title, kind: kind, fileName: file, added: now.addingTimeInterval(-days * 86_400), position: position)
        }
        let library = [
            item("Marlowe Quay Lighthouse", "pdf", "sample.pdf", 1, 40),
            item("The harbour town of Marlowe Quay", "pasted", "pasted.txt", 0.1, 9),
            item("Ferry news & times", "web", "web.txt", 3, 0),
            item("Harbour ledger", "docx", "ledger.docx", 6, 999),
            item("The EPUB Fixture", "epub", "book.epub", 12, 30),
            item("Tide tables", "markdown", "tides.md", 20, 0),
        ]
        let reads = [
            ReadEntry(id: UUID(), date: now.addingTimeInterval(-300), app: "Safari", text: "The council agreed the summer ferry timetable after a long debate about the gulls."),
            ReadEntry(id: UUID(), date: now.addingTimeInterval(-7_200), app: "Mail", text: "Hi Junior, the draft is attached. Could you read it before Thursday?"),
            ReadEntry(id: UUID(), date: now.addingTimeInterval(-90_000), app: "Preview", text: "Section 4: the duty of care owed by a harbour authority to visitors."),
        ]
        let dictations = [
            DictationEntry(id: UUID(), date: now.addingTimeInterval(-600), text: "Thanks for this. I'll send the edits over by Friday afternoon.", app: "Mail"),
            DictationEntry(id: UUID(), date: now.addingTimeInterval(-5_400), text: "Remember to book the ferry for the 14th, the early one at 6:10.", app: "Notes"),
            DictationEntry(id: UUID(), date: now.addingTimeInterval(-80_000), text: "Can we move the call to 3 pm?", app: "Messages"),
        ]
        let pdfURL = Paths.documents.appendingPathComponent("sample.pdf")
        return ViewData(voices: voices, library: library, recentReads: reads, dictations: dictations,
                        permissions: Permissions(accessibility: true, microphone: false, screenRecording: false),
                        voiceModel: .downloading(progress: 0.34), dictationModel: .missing(megabytes: 570), models: sampleModels(qwen: true),
                        documentText: { $0.kind == "pdf" ? ((try? Importer.load(pdfURL))?.text ?? "") : sampleText },
                        previewToken: 9)
    }
}
