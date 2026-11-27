import XCTest
@testable import TalkReadCore

/// Runs the compiled `TalkReadCLI` (TALKREAD_TEST_CLI, or the product beside the test bundle) against an in-process
/// ControlServer in a disposable TALKREAD_HOME. No app, no microphone, nothing outside /private/tmp/talkread-wp2-home.
final class CLITests: XCTestCase {
    private var home: URL!
    private var socket: URL { home.appendingPathComponent("control.sock") }
    private let mcpDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("mcp")

    override func setUpWithError() throws { home = try makeTestDir("cli") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func compiledCLI() throws -> URL {
        let url = ProcessInfo.processInfo.environment["TALKREAD_TEST_CLI"].map { URL(fileURLWithPath: $0) }
            ?? Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("TalkReadCLI")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw XCTSkip("No compiled CLI at \(url.path); run `swift build` first or set TALKREAD_TEST_CLI.")
        }
        return url
    }

    struct Run { let code: Int32; let out: String; let err: String
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any]) ?? [:] } }

    private func run(_ executable: URL, _ args: [String], stdin: String? = nil, cwd: URL? = nil, env: [String: String] = [:]) throws -> Run {
        let child = Process()
        child.executableURL = executable
        child.arguments = args
        child.environment = ProcessInfo.processInfo.environment.merging(["TALKREAD_HOME": home.path]) { $1 }.merging(env) { $1 }
        if let cwd { child.currentDirectoryURL = cwd }
        let out = home.appendingPathComponent("out-\(UUID().uuidString)"), err = home.appendingPathComponent("err-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: out.path, contents: nil); FileManager.default.createFile(atPath: err.path, contents: nil)
        child.standardOutput = try FileHandle(forWritingTo: out); child.standardError = try FileHandle(forWritingTo: err)
        let input = Pipe()
        child.standardInput = input
        try child.run()
        if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
        try? input.fileHandleForWriting.close()
        child.waitUntilExit()
        return Run(code: child.terminationStatus, out: try String(contentsOf: out, encoding: .utf8), err: try String(contentsOf: err, encoding: .utf8))
    }

    private func cli(_ args: [String], stdin: String? = nil, cwd: URL? = nil) throws -> Run {
        try run(compiledCLI(), args, stdin: stdin, cwd: cwd)
    }

    /// Echo server that records every request.
    private func startServer(_ seen: Recorder, delay: UInt64 = 0, response: ControlResponse = ControlResponse(ok: true, message: "done")) throws -> ControlServer {
        try ControlServer(path: socket) { r in
            seen.add(r)
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            return response
        }
    }

    // MARK: exit codes and output

    func testAppNotRunningExitsThree() throws {
        let human = try cli(["status"])
        XCTAssertEqual(human.code, 3)
        XCTAssertTrue(human.err.hasPrefix("app_not_running: "), human.err)
        XCTAssertTrue(human.err.contains("Open Talk & Read first"))
        let machine = try cli(["status", "--json"])
        XCTAssertEqual(machine.code, 3)
        XCTAssertEqual(machine.json["code"] as? String, "app_not_running")
    }

    func testHumanAndJSONOutput() throws {
        let seen = Recorder()
        let server = try startServer(seen, response: ControlResponse(ok: true, message: "Reading", data: ["state": "playing", "speed": 1.25, "queued": 3]))
        defer { server.stop() }
        let human = try cli(["status"])
        XCTAssertEqual(human.code, 0)
        XCTAssertEqual(human.out, "Reading\nqueued=3 speed=1.25 state=playing\n")
        let machine = try cli(["status", "--json"])
        XCTAssertEqual(machine.code, 0)
        XCTAssertEqual(machine.json["ok"] as? Bool, true)
        XCTAssertEqual((machine.json["data"] as? [String: Any])?["state"] as? String, "playing")
        XCTAssertEqual(machine.out.components(separatedBy: "\n").filter { !$0.isEmpty }.count, 1, "--json prints one line")
    }

    func testAppErrorExitsOneWithCodeAndMessage() throws {
        let server = try startServer(Recorder(), response: ControlResponse(ok: false, code: "busy", message: "Agent 'mcp-1' is reading. Use --force to take over."))
        defer { server.stop() }
        let human = try cli(["speak", "hi"])
        XCTAssertEqual(human.code, 1)
        XCTAssertEqual(human.err, "busy: Agent 'mcp-1' is reading. Use --force to take over.\n")
        XCTAssertEqual(human.out, "")
        let machine = try cli(["speak", "hi", "--json"])
        XCTAssertEqual(machine.code, 1)
        XCTAssertEqual(machine.json["code"] as? String, "busy")
    }

    func testTextResultsPrintAsPlainText() throws {
        let server = try startServer(Recorder(), response: ControlResponse(ok: true, data: ["text": "Hello, world.", "words": 2]))
        defer { server.stop() }
        XCTAssertEqual(try cli(["dictation-last"]).out, "Hello, world.\n")
    }

    func testHistoryArgumentsAndListing() throws {
        let seen = Recorder()
        let entries: JSONValue = [["kind": "read", "date": "2026-10-24T14:32:00Z", "app": "Safari", "bundleID": "com.apple.Safari", "text": "First line\nsecond line"],
                                  ["kind": "dictated", "date": "2026-10-24T09:00:00Z", "app": .null, "bundleID": .null, "text": "Hello"]]
        let server = try startServer(seen, response: ControlResponse(ok: true, data: ["entries": entries, "count": 2, "matching": 2]))
        defer { server.stop() }
        XCTAssertEqual(try cli(["history", "--kind", "read", "--limit", "5", "--search", "ferry"]).out,
                       "2026-10-24T14:32:00Z  read  Safari  First line second line\n2026-10-24T09:00:00Z  dictated  Hello\n")
        XCTAssertEqual(seen.requests.first?.args, ["kind": "read", "limit": "5", "search": "ferry"])
        XCTAssertFalse(seen.requests.first?.force ?? true)
        XCTAssertEqual(try cli(["history", "--kind", "everything"]).code, 2)
        XCTAssertEqual(try cli(["history", "--limit", "x"]).code, 2)
        XCTAssertEqual(try cli(["history", "--force"]).code, 2)
        XCTAssertFalse(ControlServer.mutatingCommands.contains("history"))
    }

    func testVoicesListing() throws {
        let voices: JSONValue = [["id": "af_heart", "name": "Heart", "accent": "American", "installed": true],
                                 ["id": "bf_emma", "name": "Emma", "accent": "British", "installed": false]]
        let server = try startServer(Recorder(), response: ControlResponse(ok: true, data: ["voices": voices]))
        defer { server.stop() }
        XCTAssertEqual(try cli(["voices"]).out, "af_heart  Heart  American\nbf_emma  Emma  British (not installed)\n")
    }

    func testVoicesListingWithModelLanguageAndCurrent() throws {
        func voice(_ id: String, _ name: String, _ accent: String, _ model: String, _ language: String, _ installed: Bool) -> JSONValue {
            ["id": .string(id), "name": .string(name), "accent": .string(accent), "gender": "Female", "engine": "neural",
             "model": .string(model), "language": .string(language), "installed": .bool(installed)]
        }
        let voices: JSONValue = .array([voice("af_heart", "Heart", "American", "Kokoro", "en", true),
                                        voice("qwen.us_warm", "Warm", "American", "Qwen3", "en", false),
                                        voice("ff_siwis", "Siwis", "French", "Kokoro", "fr", true)])
        let server = try startServer(Recorder(), response: ControlResponse(ok: true, data: ["voices": voices, "current": "af_heart",
                                                                                              "english": "af_heart", "french": "ff_siwis"]))
        defer { server.stop() }
        XCTAssertEqual(try cli(["voices"]).out, """
            af_heart  Heart  American  Female  Kokoro  en  <- English voice
            qwen.us_warm  Warm  American  Female  Qwen3  en (not installed)
            ff_siwis  Siwis  French  Female  Kokoro  fr  <- French voice

            """)
        let json = try cli(["voices", "--json"]).json
        let data = json["data"] as? [String: Any]
        XCTAssertEqual(data?["french"] as? String, "ff_siwis")
        XCTAssertEqual(((data?["voices"] as? [[String: Any]])?.last)?["language"] as? String, "fr")
    }

    // MARK: usage

    func testUsageErrorsExitTwo() throws {
        for args in [["nonsense"], ["speak"], ["speed"], ["speed", "fast"], ["skip", "x"], ["models", "explode"], ["status", "--bogus", "1"],
                     ["status", "extra"], ["voice"], ["settings-set", "speed"], ["status", "--force"], ["speak", "hi", "--speed"]] {
            let r = try cli(args)
            XCTAssertEqual(r.code, 2, "\(args): \(r.out) \(r.err)")
            XCTAssertTrue(r.err.hasPrefix("usage: "), "\(args): \(r.err)")
        }
        // A flag that follows a missing value is not swallowed as that value.
        for args in [["speak", "hi", "--voice", "--json"], ["--json"], ["--json", "nonsense"]] {
            let r = try cli(args)
            XCTAssertEqual(r.code, 2, "\(args)")
            XCTAssertEqual(r.json["code"] as? String, "usage", "\(args): \(r.out)")
        }
    }

    func testHelp() throws {
        let top = try cli(["--help"])
        XCTAssertEqual(top.code, 0)
        for name in ["status", "voices", "speak", "read-selection", "read-here", "read-file", "pause", "resume", "stop", "skip", "speed", "voice", "mic", "dictate-start",
                     "dictate-stop", "dictation-last", "history", "dictate-file", "open", "settings-get", "settings-set", "models", "update-check",
                     "dictate-cancel", "insert-again", "history-delete", "read-again", "open-url", "read-pasted", "library", "library-open",
                     "library-remove", "shortcuts-reset", "vocabulary", "vocabulary-set", "vocabulary-remove", "vocabulary-suggestion",
                     "pronunciations", "pronunciation-set", "pronunciation-remove"] {
            XCTAssertTrue(top.out.contains("  \(name) "), name)
            let one = try cli([name, "--help"])
            XCTAssertEqual(one.code, 0, name)
            XCTAssertTrue(one.out.contains("Example: talkread \(name)"), "\(name): \(one.out)")
        }
    }

    func testManifestListsOneToolPerCommand() throws {
        let manifest = try cli(["mcp-manifest"])
        let tools = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(manifest.out.utf8)) as? [[String: Any]])
        XCTAssertEqual(tools.count, 40)
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }).count, 40)
        let history = try XCTUnwrap(tools.first { $0["name"] as? String == "history" }?["inputSchema"] as? [String: Any])
        XCTAssertEqual(Set((history["properties"] as? [String: Any])?.keys.map { $0 } ?? []), ["kind", "limit", "search"])   // read-only: no force
        let speak = try XCTUnwrap(tools.first { $0["name"] as? String == "speak" })
        let schema = try XCTUnwrap(speak["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["text"])
        XCTAssertEqual(Set((schema["properties"] as? [String: Any])?.keys.map { $0 } ?? []), ["text", "voice", "speed", "force"])
        XCTAssertNotNil(tools.first { $0["name"] as? String == "dictate_file" })
        XCTAssertTrue(tools.allSatisfy { ($0["description"] as? String)?.isEmpty == false })
    }

    func testVersionMatchesTheInfoPlist() throws {
        let plist = NSDictionary(contentsOf: mcpDir.deletingLastPathComponent().appendingPathComponent("Resources/Info.plist"))
        let version = try XCTUnwrap(plist?["CFBundleShortVersionString"] as? String)
        let r = try cli(["--version"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(r.out, "talkread \(version)\n")
        XCTAssertEqual(try cli(["status", "--version"]).out, r.out)   // offline: never contacts the app
        let enveloped = try cli(["--version", "--json"])
        XCTAssertEqual(enveloped.code, 0)
        XCTAssertEqual(enveloped.json["ok"] as? Bool, true)
        XCTAssertEqual((enveloped.json["data"] as? [String: Any])?["version"] as? String, version)
        XCTAssertEqual(enveloped.out.split(separator: "\n").count, 1)
    }

    /// Root help is byte-identical to 1.3.0: the new commands are documented by `talkread manifest --help` instead.
    func testRootHelpUnchangedAndManifestHelp() throws {
        let root = try cli(["--help"])
        XCTAssertEqual(root.code, 0)
        XCTAssertFalse(root.out.contains("--version"))
        XCTAssertFalse(root.out.contains("talkread manifest"))
        XCTAssertTrue(root.out.contains("Global options: --json  --force  --yes  --caller <name>  --request-id <uuid>  --timeout <seconds>  --help\n"))
        XCTAssertEqual(try cli(["status", "--help", "--version"]).out, try cli(["status", "--help"]).out)   // help wins
        let help = try cli(["manifest", "--help"])
        XCTAssertEqual(help.code, 0)
        XCTAssertTrue(help.out.contains("talkread --version") && help.out.contains("Example: talkread manifest"), help.out)
        let enveloped = try cli(["manifest", "--json"])
        XCTAssertEqual(enveloped.json["ok"] as? Bool, true)
        XCTAssertEqual(((enveloped.json["data"] as? [String: Any])?["tools"] as? [Any])?.count, 40)
    }

    func testManifestObjectAddsTitlesAndHints() throws {
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try cli(["mcp-manifest"]).out.utf8)) as? [[String: Any]])
        let r = try cli(["manifest"])
        XCTAssertEqual(r.code, 0, r.err)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [String: Any])
        XCTAssertEqual(object["name"] as? String, "talkread")
        XCTAssertEqual(object["version"] as? String, try cli(["--version"]).out.split(separator: " ").last?.trimmingCharacters(in: .newlines))
        let tools = try XCTUnwrap(object["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, legacy.compactMap { $0["name"] as? String })
        for (tool, old) in zip(tools, legacy) {
            let name = tool["name"] as? String ?? "?"
            XCTAssertEqual(NSDictionary(dictionary: tool["inputSchema"] as? [String: Any] ?? [:]), NSDictionary(dictionary: old["inputSchema"] as? [String: Any] ?? [:]), name)
            XCTAssertFalse((tool["title"] as? String ?? "").isEmpty, name)
            let hints = try XCTUnwrap(tool["annotations"] as? [String: Bool], name)
            XCTAssertEqual(Set(hints.keys), ["readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"], name)
            if hints["readOnlyHint"] == true { XCTAssertEqual(hints["destructiveHint"], false, name) }
            // Network side effects (downloads, fetches, update checks a setting turns on) and overwrites of saved state.
            let network: Set = ["speak", "read_selection", "read_here", "read_file", "read_again", "read_pasted", "open", "open_url",
                                "library_open", "dictate_start", "dictate_stop", "dictate_file", "settings_set", "models", "update_check"]
            XCTAssertEqual(hints["openWorldHint"], network.contains(name), name)
            if ["speed", "voice", "mic", "settings_set", "library_open", "vocabulary_set", "pronunciation_set", "dictate_cancel",
                "dictate_start", "dictate_stop", "insert_again"].contains(name) { XCTAssertEqual(hints["destructiveHint"], true, name) }
            // The modern description keeps the legacy one and adds why a hint is the safer value.
            let text = tool["description"] as? String ?? "", legacyText = old["description"] as? String ?? "?"
            XCTAssertTrue(text.hasPrefix(legacyText), name)
            if network.contains(name) && !["open_url", "models", "update_check"].contains(name) { XCTAssertTrue(text.count > legacyText.count, name) }
            if (old["inputSchema"] as? [String: Any])?["properties"].flatMap({ $0 as? [String: Any] })?["force"] != nil {
                XCTAssertTrue(text.contains("force: true"), name)
            }
            // Every removal that needs --yes is marked destructive.
            if (old["inputSchema"] as? [String: Any])?["required"].flatMap({ $0 as? [String] })?.contains("yes") == true {
                XCTAssertEqual(hints["destructiveHint"], true, name)
            }
        }
    }

    /// Review fix 3: each force note says what that handler does. Reads and dictation have separate owners
    /// (AppModel.checkOwner, DictationController.start/stop/cancel), so a read's note never claims to drop dictation.
    func testForceNotesMatchEachHandler() throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try cli(["manifest"]).out.utf8)) as? [String: Any])
        let text = Dictionary(uniqueKeysWithValues: try XCTUnwrap(object["tools"] as? [[String: Any]]).map {
            ($0["name"] as? String ?? "?", $0["description"] as? String ?? "")
        })
        for name in ["speak", "read_selection", "read_here", "read_file", "read_again", "read_pasted", "library_open", "open", "open_url"] {
            XCTAssertTrue(text[name]!.contains("read stops first, then this one starts"), name)
            XCTAssertTrue(text[name]!.contains("It never takes over a dictation."), name)
        }
        for name in ["pause", "resume", "skip", "speed", "voice"] {   // claim(): the read becomes theirs, nothing stops
            XCTAssertTrue(text[name]!.contains("takes over another caller's current read (the read becomes yours)"), name)
            XCTAssertFalse(text[name]!.contains("stops"), name)
        }
        XCTAssertTrue(text["stop"]!.contains("it stops another caller's read"))
        for (name, effect) in [("dictate_start", "another caller's dictation is dropped"), ("dictate_stop", "types their text where the cursor is"),
                               ("dictate_cancel", "cancels another caller's dictation"), ("insert_again", "does not stop, cancel or take over their dictation"),
                               ("dictate_file", "does not take over")] {
            XCTAssertTrue(text[name]!.contains(effect), name)
        }
        for (name, description) in text where !name.hasPrefix("dictate") && name != "insert_again" {
            XCTAssertFalse(description.lowercased().contains("dictation is dropped"), name)
            XCTAssertFalse(description.contains("without being typed"), name)
        }
    }

    // MARK: destructive commands, Library and word lists

    func testDestructiveCommandsNeedYes() throws {
        let seen = Recorder()
        let server = try startServer(seen)
        defer { server.stop() }
        let id = "0F8E2C1A-4B7D-4E3A-9C55-1D2E3F4A5B6C"
        for args in [["history-delete", id], ["library-remove", id], ["shortcuts-reset"], ["vocabulary-remove", "marlow"],
                     ["pronunciation-remove", "Nguyen"], ["history-delete", id, "--yes=false"], ["status", "--yes"], ["history-delete", id, "--yes=maybe"]] {
            let r = try cli(args)
            XCTAssertEqual(r.code, 2, "\(args): \(r.err)")
            XCTAssertTrue(r.err.hasPrefix("usage: "), "\(args): \(r.err)")
        }
        XCTAssertEqual(seen.count, 0, "nothing reaches the app without --yes")
        _ = try cli(["history-delete", id, "--yes", "--kind", "read"])
        _ = try cli(["library-remove", id, "--yes=true"])   // the MCP adapter's form
        _ = try cli(["vocabulary-remove", "marlow", "key", "--yes"])
        XCTAssertEqual(seen.requests.map(\.args), [["id": id, "kind": "read", "yes": "1"], ["id": id, "yes": "1"], ["heard": "marlow key", "yes": "1"]])
        XCTAssertTrue(try cli(["library-remove", "--help"]).out.contains("--yes (required)"))

        let manifest = try cli(["mcp-manifest"])
        let tools = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(manifest.out.utf8)) as? [[String: Any]])
        func schema(_ name: String) throws -> [String: Any] { try XCTUnwrap(tools.first { $0["name"] as? String == name }?["inputSchema"] as? [String: Any]) }
        let delete = try schema("history_delete")
        XCTAssertEqual(delete["required"] as? [String], ["id", "yes"])
        XCTAssertEqual(Set((delete["properties"] as? [String: Any])?.keys.map { $0 } ?? []), ["id", "kind", "yes"])
        XCTAssertEqual(Set((try schema("library_remove")["properties"] as? [String: Any])?.keys.map { $0 } ?? []), ["id", "yes", "force"])
        XCTAssertNil((try schema("library")["properties"] as? [String: Any])?["yes"])
        for name in ["history-delete", "library-remove", "shortcuts-reset", "vocabulary-remove", "pronunciation-remove",
                     "dictate-cancel", "insert-again", "open-url", "read-pasted", "read-again", "library-open", "vocabulary-set",
                     "vocabulary-suggestion", "pronunciation-set"] {
            XCTAssertTrue(ControlServer.mutatingCommands.contains(name), "\(name) must be replay-protected")
        }
        for name in ["library", "vocabulary", "pronunciations"] { XCTAssertFalse(ControlServer.mutatingCommands.contains(name), name) }
    }

    func testLibraryAndWordListArguments() throws {
        let seen = Recorder()
        let server = try startServer(seen)
        defer { server.stop() }
        let id = "0F8E2C1A-4B7D-4E3A-9C55-1D2E3F4A5B6C"
        _ = try cli(["library-open", id, "--read", "1", "--from", "start"])
        _ = try cli(["open-url", "example.com/page", "--show=1"])
        _ = try cli(["read-pasted", "-", "--title", "Monday"], stdin: "Notes\nfor Monday")
        _ = try cli(["vocabulary-set", "marlow key", "Marlowe", "Quay"])
        _ = try cli(["vocabulary-suggestion", "accept", "--heard", "okafor", "--typed", "Okafor"])
        _ = try cli(["pronunciation-set", "Nguyen", "win"])
        _ = try cli(["models", "download", "--model", "qwen"])
        _ = try cli(["insert-again"]); _ = try cli(["read-again", id]); _ = try cli(["dictate-cancel", "--force"])
        XCTAssertEqual(seen.requests.map(\.args), [
            ["id": id, "read": "1", "from": "start"], ["url": "example.com/page", "show": "1"], ["text": "Notes\nfor Monday", "title": "Monday"],
            ["heard": "marlow key", "typed": "Marlowe Quay"], ["action": "accept", "heard": "okafor", "typed": "Okafor"],
            ["word": "Nguyen", "say": "win"], ["action": "download", "model": "qwen"], [:], ["id": id], [:]])
        XCTAssertTrue(seen.requests.last?.force ?? false)
        XCTAssertEqual(try cli(["models", "download", "--model", "breeze"]).code, 2, "Breeze is not offered")
        XCTAssertEqual(try cli(["vocabulary-suggestion", "accept", "--heard", "okafor"]).code, 2)
        XCTAssertEqual(try cli(["library-open"]).code, 2)
        XCTAssertEqual(try cli(["vocabulary", "--force"]).code, 2)
    }

    func testLibraryAndVocabularyListings() throws {
        let items: JSONValue = [["id": "A1", "title": "Ferry times", "kind": "web", "added": "2026-10-24T09:00:00Z", "position": 12, "reading": true],
                                ["id": "B2", "title": "Notes", "kind": "pasted", "added": "2026-10-23T09:00:00Z", "position": 0, "reading": false]]
        var server = try startServer(Recorder(), response: ControlResponse(ok: true, data: ["items": items, "count": 2]))
        XCTAssertEqual(try cli(["library"]).out, "A1  web  Ferry times  <- reading\nB2  pasted  Notes\n")
        server.stop()
        let entries: JSONValue = [["heard": "marlow key", "typed": "Marlowe Quay"]]
        let suggestions: JSONValue = [["heard": "okafor", "typed": "Okafor"]]
        server = try startServer(Recorder(), response: ControlResponse(ok: true, data: ["entries": entries, "suggestions": suggestions]))
        defer { server.stop() }
        XCTAssertEqual(try cli(["vocabulary"]).out, """
            marlow key  ->  Marlowe Quay
            Suggestions from your corrections (talkread vocabulary-suggestion accept|dismiss --heard … --typed …):
              okafor  ->  Okafor

            """)
    }

    // MARK: request mapping

    func testArgumentsReachTheApp() throws {
        let seen = Recorder()
        let server = try startServer(seen)
        defer { server.stop() }
        let cwd = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        _ = try cli(["speak", "Hello", "there", "world", "--voice", "bf_emma", "--speed=1.2", "--force", "--caller", "agent-7", "--request-id", "req-1"])
        _ = try cli(["speak", "--", "-5 degrees"])
        _ = try cli(["speak", "-"], stdin: "text from stdin\n")
        _ = try cli(["read-file", "docs/a.pdf"], cwd: cwd)
        _ = try cli(["dictate-file", "../b.wav"], cwd: cwd)
        _ = try cli(["skip"]); _ = try cli(["skip", "-2"]); _ = try cli(["speed", "1.5"]); _ = try cli(["voice", "bf_emma"]); _ = try cli(["mic"]); _ = try cli(["mic", "default"])
        _ = try cli(["settings-set", "speed", "1.25"]); _ = try cli(["settings-get"]); _ = try cli(["settings-get", "voiceID"])
        _ = try cli(["models"]); _ = try cli(["models", "download"]); _ = try cli(["update-check"])
        let r = seen.requests
        XCTAssertEqual(r.count, 17)
        XCTAssertEqual(r[0].command, "speak")
        XCTAssertEqual(r[0].args, ["text": "Hello there world", "voice": "bf_emma", "speed": "1.2"])
        XCTAssertEqual(r[0].caller, "agent-7"); XCTAssertEqual(r[0].id, "req-1"); XCTAssertTrue(r[0].force)
        XCTAssertEqual(r[1].args, ["text": "-5 degrees"])
        XCTAssertFalse(r[1].force)
        XCTAssertEqual(r[2].args, ["text": "text from stdin\n"])
        XCTAssertTrue(r[1].caller.range(of: "^cli-\\d+$", options: .regularExpression) != nil, r[1].caller)
        XCTAssertNotEqual(r[1].id, r[2].id)
        XCTAssertEqual(r[3].args, ["path": cwd.appendingPathComponent("docs/a.pdf").standardizedFileURL.path])
        XCTAssertEqual(r[4].args, ["path": home.appendingPathComponent("b.wav").standardizedFileURL.path])
        XCTAssertEqual(r[5].args, ["sentences": "1"]); XCTAssertEqual(r[6].args, ["sentences": "-2"])
        XCTAssertEqual(r[7].args, ["value": "1.5"]); XCTAssertEqual(r[8].args, ["id": "bf_emma"])
        XCTAssertEqual(r[9].command, "mic"); XCTAssertEqual(r[9].args, [:]); XCTAssertEqual(r[10].args, ["uid": "default"])
        XCTAssertEqual(r[11].command, "settings-set"); XCTAssertEqual(r[11].args, ["key": "speed", "value": "1.25"])
        XCTAssertEqual(r[12].args, [:]); XCTAssertEqual(r[13].args, ["key": "voiceID"])
        XCTAssertEqual(r[14].args, ["action": "status"]); XCTAssertEqual(r[15].args, ["action": "download"])
        XCTAssertEqual(r[16].command, "update-check"); XCTAssertEqual(r[16].args, [:])
    }

    func testOpenShowAndReadFlags() throws {
        let seen = Recorder()
        let server = try startServer(seen)
        defer { server.stop() }
        let doc = home.appendingPathComponent("a.pdf").standardizedFileURL.path
        _ = try cli(["open", doc])
        _ = try cli(["open", doc, "--show", "1", "--read=1"])
        XCTAssertEqual(try cli(["open", doc, "--show", "yes"]).code, 2)
        XCTAssertEqual(seen.requests.map(\.args), [["path": doc], ["path": doc, "show": "1", "read": "1"]])
        let manifest = try cli(["mcp-manifest"])
        let tools = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(manifest.out.utf8)) as? [[String: Any]])
        let open = try XCTUnwrap(tools.first { $0["name"] as? String == "open" }?["inputSchema"] as? [String: Any])
        XCTAssertEqual(Set((open["properties"] as? [String: Any])?.keys.map { $0 } ?? []), ["path", "show", "read", "force"])
    }

    func testRetryWithTheSameRequestIdActsOnce() throws {
        let seen = Recorder()
        let server = try startServer(seen)
        defer { server.stop() }
        let args = ["speak", "hello", "--request-id", "retry-1", "--caller", "agent", "--json"]
        let first = try cli(args), second = try cli(args)
        XCTAssertEqual(seen.count, 1)
        XCTAssertNil((first.json["data"] as? [String: Any])?["replayed"])
        XCTAssertEqual((second.json["data"] as? [String: Any])?["replayed"] as? Bool, true)
        let changed = try cli(["speak", "different", "--request-id", "retry-1", "--caller", "agent", "--json"])
        XCTAssertEqual(changed.code, 1)
        XCTAssertEqual(changed.json["code"] as? String, "request_id_conflict")
    }

    func testTimeoutFlag() throws {
        let server = try startServer(Recorder(), delay: 2_000_000_000)
        defer { server.stop() }
        let r = try cli(["status", "--timeout", "0.4", "--json"])
        XCTAssertEqual(r.code, 1)
        XCTAssertEqual(r.json["code"] as? String, "timeout")
    }

    // MARK: MCP

    private func node(_ args: [String], env: [String: String] = [:]) throws -> Run {
        let which = try run(URL(fileURLWithPath: "/usr/bin/env"), ["which", "node"])
        guard which.code == 0 else { throw XCTSkip("node is not installed") }
        return try run(URL(fileURLWithPath: which.out.trimmingCharacters(in: .whitespacesAndNewlines)), args, env: env)
    }

    func testMCPAdapterAgainstAFakeCLI() throws {
        let r = try node([mcpDir.appendingPathComponent("test-mcp.mjs").path])
        XCTAssertEqual(r.code, 0, r.out + r.err)
        XCTAssertTrue(r.out.contains("MCP adapter checks passed"), r.out)
    }

    func testMCPSyntax() throws {
        for script in ["talkread-mcp.mjs", "check-mcp.mjs", "test-mcp.mjs"] {
            let r = try node(["--check", mcpDir.appendingPathComponent(script).path])
            XCTAssertEqual(r.code, 0, "\(script): \(r.err)")
        }
    }

    /// The whole chain on a bundle-shaped folder: check-mcp.mjs -> adapter -> bundled helper -> socket -> server.
    func testCheckMCPAgainstABundleLayout() throws {
        let seen = Recorder()
        let server = try ControlServer(path: socket) { r in
            seen.add(r)
            return ControlResponse(ok: true, data: r.command == "voices" ? ["voices": [["id": "af_heart"]]] : ["state": "idle"])
        }
        defer { server.stop() }
        let app = home.appendingPathComponent("Fake.app/Contents", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: app.appendingPathComponent("Resources/mcp"), withIntermediateDirectories: true)
        try fm.createDirectory(at: app.appendingPathComponent("Helpers"), withIntermediateDirectories: true)
        try fm.copyItem(at: mcpDir.appendingPathComponent("talkread-mcp.mjs"), to: app.appendingPathComponent("Resources/mcp/talkread-mcp.mjs"))
        try fm.copyItem(at: try compiledCLI(), to: app.appendingPathComponent("Helpers/talkread"))
        try fm.copyItem(at: mcpDir.deletingLastPathComponent().appendingPathComponent("Resources/Info.plist"), to: app.appendingPathComponent("Info.plist"))
        let r = try node([mcpDir.appendingPathComponent("check-mcp.mjs").path, home.appendingPathComponent("Fake.app").path])
        XCTAssertEqual(r.code, 0, r.out + r.err)
        XCTAssertTrue(r.out.contains("MCP check passed"), r.out)
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist"))
        let version = try XCTUnwrap(plist?["CFBundleShortVersionString"] as? String)
        XCTAssertTrue(r.out.contains("initialize  version \(version)"), "version comes from the bundle's Info.plist: \(r.out)")
        XCTAssertEqual(seen.requests.map(\.command), ["status", "voices"])
        let callers = Set(seen.requests.map(\.caller))
        XCTAssertEqual(callers.count, 1)
        XCTAssertTrue(callers.first?.range(of: "^mcp-\\d+-[0-9a-f-]{36}$", options: .regularExpression) != nil, "\(callers)")
        // Without a server the same check must fail.
        server.stop()
        let down = try node([mcpDir.appendingPathComponent("check-mcp.mjs").path, home.appendingPathComponent("Fake.app").path])
        XCTAssertEqual(down.code, 1, down.out)
    }
}
