// One dictation at a time: recorder -> streaming transcriber -> Paragraphs.split -> Cleanup -> Paragraphs.tidy -> optional Polish -> Inserter -> history.
// Ownership (PLAN decision 19): one owner from `start` until the utterance is inserted, cancelled or failed; another
// control caller gets `busy` unless it forces; the human (hotkeys, pill, GUI: caller "user") always wins.
import AppKit
import ObjCExceptionCatch
import AVFoundation
import TalkReadCore

extension DictationController.State {
    /// Done or failed: the pill shows the result (and Copy when there is something to copy).
    var showsResult: Bool { if case .done = self { true } else if case .failed = self { true } else { false } }
}

struct DictationEntry: Codable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    let text: String
    let app: String?
    /// The frontmost app's bundle identifier when it was said (nil in older histories; the Home list uses it for the app icon).
    var bundleID: String? = nil
}

enum DictationError: LocalizedError, Equatable {
    case busy(owner: String)
    var errorDescription: String? {
        switch self { case .busy(let owner): "Dictation is in use by \(owner)" }
    }
}

@MainActor final class DictationController: ObservableObject {
    enum State: Equatable { case idle, recording(level: Float, partial: String), transcribing, done(String), failed(String) }
    @Published private(set) var state: State = .idle {
        didSet { if !state.showsResult { copyable = nil; copied = false } }
    }
    @Published private(set) var history: [DictationEntry] = []
    /// The model is loading, or cancelled work is still leaving the recogniser (the pill says "Preparing…").
    @Published private(set) var preparing = false
    /// What the pill's Copy button copies: the dictation it shows once done but not confirmed to have landed, or not typed
    /// but kept in the history. nil otherwise (a confirmed paste needs no Copy), and never for a password field.
    @Published private(set) var copyable: String?
    /// Copy was just pressed (the button says "Copied" for a moment).
    @Published private(set) var copied = false
    /// How long a confirmed, an unconfirmed (`done`) and a failed pill stay, and how often a hovered pill checks again (seconds; the self-test
    /// shortens them). The pointer over the pill holds it.
    var holdSeconds = (confirmed: 1.5, done: 5.0, failed: 8.0, recheck: 0.5)
    /// The pointer is over the pill (hover pauses its hide); the self-test swaps it.
    lazy var pointerOverPill: () -> Bool = { [weak self] in self?.pill?.containsPointer ?? false }
    /// The last 11 input levels, newest last (the pill's meter).
    @Published private(set) var levels = [Float](repeating: 0, count: 11)
    /// The latest partial transcript, kept through `.transcribing`.
    private(set) var lastPartial = ""
    /// Settings.dictationMicrophone: the input for the next recording (nil = system default, `Microphone.automatic` =
    /// the default unless it is a Bluetooth headset, then the Mac's own mic).
    var microphoneUID: String?
    /// Set while recording when the saved microphone is not connected and the default is used instead (the pill shows it).
    @Published private(set) var micNotice: String?
    /// Set while recording when other languages are chosen but their model is not downloaded yet, so this one is English.
    @Published private(set) var languageNotice: String?
    static let languageFallback = "English only: download the multilingual model in Settings"

    static let user = "user"
    /// The one admission slot for live dictation and file transcription: one owner at a time; other control callers
    /// get `busy` unless forced; "user" (hotkeys, GUI) always wins.
    private(set) var owner: String? { didSet { updateBusy() } }
    /// Recording, transcribing (live or a file), typing, draining cancelled work or loading the model (activity
    /// tracking and idle unload, Sol #24).
    @Published private(set) var isBusy = false
    /// No pill and no sounds (self-tests).
    var quiet = false
    /// Use Apple's on-device recogniser instead of Parakeet (lead: a Settings choice; default Parakeet). Apple's is also
    /// used, with no setting, while Parakeet's model is not on the Mac, so dictation works before any download.
    var preferApple = false
    let apple = AppleTranscriber()
    private var appleInstalled = false
    /// Learn from the user's corrections after a dictation (opt-in, off by default; lead: a Settings toggle).
    var learnCorrections = false
    /// Respell American spellings the British dictionary rejects (Junior writes British English; lead: a Settings row).
    var britishSpelling = true
    /// Settings.historyLimit: the dictations kept in the history (lead: set with the other settings).
    var historyLimit = 200
    /// Settings.dictationLanguages. English alone uses `asr` (or Apple's); anything else uses `multilingual` once its
    /// model is on the Mac, and the clean-up treats each sentence in its own language.
    var languages = ["en"]
    /// Re-spellings seen in two dictations, offered for the vocabulary (the pill offers the first one).
    @Published private(set) var suggestions: [AutoLearn.Correction] = []
    /// The suggestion the pill is offering, once each (ignored ones stay in `suggestions`).
    @Published private(set) var offering: AutoLearn.Correction?
    private var offered: Set<AutoLearn.Correction> = []
    private var watcher: Task<Void, Never>?

    /// Types `text`; `isCurrent` is checked inside the pasteboard transaction just before the paste. `requireField`: the
    /// end of a dictation, when nothing may be focused (paste last and Insert again are deliberate, so they paste anyway).
    typealias Insert = @MainActor (_ text: String, _ targetPID: pid_t?, _ requireField: Bool, _ isCurrent: @MainActor () -> Bool) async -> InsertResult
    let audio: DictationAudio
    let asr: DictationASR
    let multilingual: DictationASR
    private let insert: Insert
    private var fileJob: Task<Transcript, Error>?           // set while the owner's work is a file transcription
    private var feed: AsyncStream<AVAudioPCMBuffer>.Continuation?
    private var transcript: Task<Transcript, Error>?
    private var work: Task<String?, Never>?
    private var generation = 0                            // bumped on every start/cancel; stale work changes nothing
    private var insertOnStop = true
    private var inserting = 0 { didSet { updateBusy() } }  // paste-last and insert-again in flight
    /// Cancelled transcripts and file jobs still running; the next recording starts only after them (Sol #23).
    private var draining: Task<Void, Never>? { didSet { updateBusy() } }
    private var drains = 0
    private var warming = false
    private let decode: @Sendable (URL) throws -> [Float]
    private var pill: DictationPill?
    /// The start and stop sounds; silent in checks, which pass their own to see them asked for.
    let chimes: Chimes
    static let startSound = "Tink", stopSound = "Pop"

    init(audio: DictationAudio? = nil, asr: DictationASR? = nil, multilingual: DictationASR? = nil,
         historyWriter: PersistenceQueue = PersistenceQueue(), insert: Insert? = nil,
         decode: (@Sendable (URL) throws -> [Float])? = nil, chimes: Chimes? = nil) {
        self.audio = audio ?? Recorder()
        let silent: Chimes.Make = { _ in nil }
        self.chimes = chimes ?? Chimes(make: TalkReadMain.invisibleChecks ? silent : Chimes.systemSound)
        if chimes == nil, !TalkReadMain.invisibleChecks {
            self.chimes.prepare([Self.startSound, Self.stopSound])
            DispatchQueue.global(qos: .utility).async { _ = Microphone.inputs() }   // the first listing takes ~400 ms
        }
        self.asr = asr ?? Transcriber()
        self.multilingual = multilingual ?? ParakeetV3Transcriber()
        self.historyWriter = historyWriter
        self.insert = insert ?? { await Inserter.insert($0, targetPID: $1, requireField: $2, isCurrent: $3) }
        self.decode = decode ?? { try Transcriber.samples(of: $0) }
        history = AppModel.loadJSON(Paths.history) ?? []   // a bad file is kept as .bad, not overwritten
        self.asr.onLoadingChange = { [weak self] in self?.updateBusy() }
        self.multilingual.onLoadingChange = { [weak self] in self?.updateBusy() }
        Task { [weak self] in
            let installed = await AppleTranscriber.isInstalled(.speech)
            self?.appleInstalled = installed
        }
    }

    /// The recogniser for the next utterance: Parakeet, unless Apple's is preferred, or Parakeet's model is not on the
    /// Mac yet and Apple's is installed (no download needed).
    private func recogniser() -> DictationASR {
        if languages != ["en"], multilingual.isLoaded || multilingual.isLoading || multilingual.isDownloaded {
            return multilingual
        }
        // Until the multilingual model is downloaded (Settings ▸ Dictation offers it), dictation stays English and the pill
        // says so (`languageNotice`); a file transcription is refused instead.
        guard asr is Transcriber, appleInstalled else { return asr }
        let parakeetReady = asr.isLoaded || asr.isLoading || Transcriber.isDownloaded
        guard preferApple || !parakeetReady else { return asr }
        apple.contextualStrings = Cleanup.terms(vocabulary())
        return apple
    }

    /// The local model the next dictation uses, including the fallback when Apple's recogniser is unavailable.
    private var selectedModel: DictationASR? {
        let selected = recogniser()
        return selected is AppleTranscriber ? nil : selected
    }

    /// Prepare model loading and first inference before dictation, without audio input or history changes.
    /// A user request shares loading; priming already in progress finishes on the normal recogniser queue.
    func warmUpIfInstalled() async {
        guard !isBusy, let selected = selectedModel, selected.isDownloaded,
              !selected.isLoaded, !selected.isLoading else { return }
        warming = true
        updateBusy()
        defer { warming = false; updateBusy() }
        do {
            try await selected.loadCached()
            try Task.checkCancellation()
            guard owner == nil else { return }
            _ = try await selected.transcribe(samples: [Float](repeating: 0, count: 16_000))
        } catch is CancellationError {
            // The backend keeps its shared load alive for another caller.
        } catch {
            Log.write("dictation warm-up failed: \(error)")
        }
    }

    // MARK: Control (CLI/MCP pass their caller and force; hotkeys and the GUI pass "user")

    func start(caller: String, force: Bool = false) throws {
        if let current = owner {
            if current == caller, fileJob == nil { return }       // already recording for them
            guard caller == Self.user || force else { throw DictationError.busy(owner: current) }
            discard()                                             // theirs is dropped: nothing of it is inserted
        }
        owner = caller
        generation += 1
        let gen = generation
        pressedAt = ProcessInfo.processInfo.systemUptime
        soundAt = nil
        liveAt = nil
        watcher?.cancel()                                         // a new dictation ends the last one's watch
        offering = nil
        pillToken += 1                                            // the last result's hide no longer applies
        micNotice = nil
        languageNotice = nil
        insertOnStop = true
        levels = levels.map { _ in 0 }
        lastPartial = ""
        state = .recording(level: 0, partial: "")
        // The pill shows once the microphone has started (`finish`): making it first held the mic up (~100 ms).
        // This utterance keeps the languages it started with; on the English fallback it is cleaned as English alone.
        let asr = recogniser()
        var languages = languages
        if languages != ["en"], asr !== multilingual {
            languageNotice = Self.languageFallback
            languages = ["en"]
        }
        if !asr.isLoaded { Task { try? await asr.load(progress: nil) } }   // load alongside any drain ("Preparing…")
        let (stream, feed) = AsyncStream.makeStream(of: AVAudioPCMBuffer.self)
        self.feed = feed
        audio.onBuffer = { feed.yield($0) }
        audio.onLevel = { [weak self] level in self?.update(gen, level: level) }
        let onPartial: @MainActor (String) -> Void = { [weak self] text in self?.update(gen, partial: text) }
        let transcript = Task { try await asr.run(stream, partial: onPartial) }
        self.transcript = transcript
        let drain = draining                                      // the slot is reserved; the microphone waits for it
        work = Task { [weak self] in
            if let drain {                                        // "Preparing…" while it waits
                self?.showPill()
                await drain.value
            }
            return await self?.finish(gen, transcript, languages: languages)
        }
    }

    /// The hold key went down; a recording may start 150 ms later. Its microphone is resolved and its engine made now,
    /// inside that wait, so the start only has to start the input. Not for a Bluetooth input (left exactly as before:
    /// its call-profile switch costs a second or more anyway). Nothing is recorded and the mic is not in use.
    func primeHold(at time: TimeInterval, makeEngine: Bool = true) {
        heldAt = time
        guard makeEngine, owner == nil, !quiet, let recorder = audio as? Recorder,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let inputs = Microphone.inputs()
        let mic = Microphone.resolve(microphoneUID, in: inputs)
        primed = (time, mic)
        guard Microphone.effective(mic.device?.uid, in: inputs)?.isBluetooth == false else { return }
        recorder.prebuild(uid: mic.device?.uid)
    }

    /// Makes the next recording's engine while nothing is recorded or read, so the next start, Control+` included (no hold
    /// to make it in), only has to start it: making it took 70 to 110 ms after the key (alpha, 19 Nov). Kept until used;
    /// the start drops it if the input changed. Never with a Bluetooth input or output: making an engine joins the mic to
    /// the output, and AirPods could switch to their call profile.
    func readyEngine() {
        guard owner == nil, !quiet, !isReading(), let recorder = audio as? Recorder,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, !Microphone.defaultOutputMayBeBluetooth() else { return }
        let inputs = Microphone.inputs()
        let mic = Microphone.resolve(microphoneUID, in: inputs)
        guard mic.notice == nil, Microphone.effective(mic.device?.uid, in: inputs)?.isBluetooth == false else { return }
        recorder.prebuild(uid: mic.device?.uid, keep: true)
    }

    /// A read is playing (the app sets it): no engine is made then, as it would briefly join the mic to the voice's output.
    var isReading: () -> Bool = { false }

    /// When the hold key went down, and the microphone `primeHold` resolved then.
    private var heldAt: TimeInterval = 0
    private var primed: (at: TimeInterval, mic: (device: InputDevice?, notice: String?))?

    /// When the key was let go, for the log's "text N ms after release".
    private var releasedAt: TimeInterval?
    /// When the key was pressed, the input went live and the start sound began, for the log's timings.
    private var pressedAt: TimeInterval = 0
    private var liveAt: TimeInterval?
    private var soundAt: TimeInterval?

    func stop(insert: Bool, caller: String, force: Bool = false) throws {
        guard let current = owner else { return }
        guard current == caller || caller == Self.user || force else { throw DictationError.busy(owner: current) }
        guard case .recording = state else { return }             // already transcribing
        insertOnStop = insert
        releasedAt = ProcessInfo.processInfo.systemUptime
        feed?.finish()                                            // the recogniser finishes while the input stops
        feed = nil
        audio.stop()
        micNotice = nil
        state = .transcribing
        play(Self.stopSound)
        // A recogniser that never answers must not hold dictation until a relaunch (9 Nov audit).
        let gen = generation
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.transcribeLimit))
            guard let self, gen == generation, state == .transcribing else { return }
            Log.write("dictation: no transcript \(Self.transcribeLimit) s after release, dropped")
            discard()
            show(failure: .failed("Could not transcribe: it took too long"))
        }
    }

    /// Longer than a cold model load (13 to 29 s after a purged Core ML cache).
    static let transcribeLimit = 90.0
    /// How long a dropped utterance may hold the next recording before it goes ahead without it.
    static let drainLimit = 5.0

    /// Waits for `task` at most `seconds`; the task itself carries on.
    static func settle<T: Sendable>(_ task: Task<T, Error>?, within seconds: Double) async {
        guard let task else { return }
        let once = Once()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            once.continuation = done
            Task { @MainActor in _ = await task.result; once.fire() }
            Task { @MainActor in try? await Task.sleep(for: .seconds(seconds)); once.fire() }
        }
    }

    @MainActor private final class Once {
        var continuation: CheckedContinuation<Void, Never>?
        func fire() { continuation?.resume(); continuation = nil }
    }

    func cancel(caller: String, force: Bool = false) throws {
        guard let current = owner else { return }
        guard current == caller || caller == Self.user || force else { throw DictationError.busy(owner: current) }
        discard()
        state = .idle
        pill?.hide()
    }

    /// The pill's ✕: cancels a dictation in progress, or closes the result it shows.
    func dismiss() {
        if owner != nil { try? cancel(caller: Self.user); return }
        pillToken += 1
        state = .idle
        pill?.hide()
    }

    /// The pill's Copy: the dictation goes on the clipboard the inserter uses (the self-test swaps in a private one).
    /// Queued as a transaction, so it lands after any running capture or paste has restored and a capture waiting for an
    /// app's copy never takes it for that copy (Sol verification 15 #2); written without `gate.write`, so its own restore
    /// leaves it, a deliberate copy, in place. "Copied" only once it is written (Sol verification 16). The returned task
    /// finishes then.
    @discardableResult func copyResult() -> Task<Void, Never>? {
        guard let text = copyable else { return nil }
        let gate = Inserter.gate, token = pillToken
        return Task { [weak self] in
            let wrote = await gate.transaction { () -> Bool in
                guard gate.prepareToChange() != nil else { return false }   // quitting: change nothing
                gate.pasteboard.clearContents()
                return gate.pasteboard.setString(text, forType: .string)
            }
            guard wrote, let self, self.pillToken == token else { return }
            self.copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                if self?.pillToken == token { self?.copied = false }
            }
        }
    }

    /// Transcribes an audio file without the microphone and without typing (dictate-file). It takes the same slot as
    /// live dictation: busy while either runs, whoever the caller; the human (or a forced caller) starting a dictation
    /// cancels it, and it then throws `busy` with the new owner.
    func transcribe(file: URL, caller: String) async throws -> String {
        if let busy = owner { throw DictationError.busy(owner: busy) }
        let asr = recogniser(), decode = decode, languages = languages
        if languages != ["en"], asr !== multilingual {
            throw AppError(code: "model_missing", message: "Dictation languages are \(languages.joined(separator: ", ")), but the multilingual model is not downloaded yet: download it in Settings ▸ Dictation, or set dictationLanguages to en.")
        }
        owner = caller                                            // admitted before the first await
        let job = Task {
            // ponytail: the decode reads the whole file and cannot be interrupted; a takeover waits for it (the drain),
            // a few ms for a dictation clip. Make it chunked and cancellable if hour-long files ever matter.
            let samples = try await Task.detached { try decode(file) }.value
            try Task.checkCancellation()                          // taken over while decoding: never enters (Sol #23)
            return try await asr.transcribe(samples: samples)
        }
        fileJob = job
        defer { if fileJob == job { fileJob = nil; owner = nil } }   // after a takeover the slot is no longer ours
        let raw = await job.result
        guard fileJob == job else { throw DictationError.busy(owner: owner ?? Self.user) }
        return await clean(try raw.get(), languages: languages)
    }

    func pasteLast() {
        guard let last = history.first else { return }
        Task {
            let result = await reinsert(last.id, targetPID: nil)
            if state == .idle, !result.landed { show(failure: result, text: last.text) }
        }
    }

    /// Types a history entry's text again through the guarded Inserter (paste last, "Insert again"). With
    /// `targetPID`, the paste goes to that process only.
    func reinsert(_ id: UUID, targetPID: pid_t?) async -> InsertResult {
        guard let entry = history.first(where: { $0.id == id }) else { return .failed("That dictation is no longer in the history") }
        inserting += 1
        defer { inserting -= 1 }
        return await insert(entry.text, targetPID, false, { true })
    }

    /// Control callers wait for the saved result; the result pill and next recording never wait for disk.
    func result() async -> String? {
        guard let work else { return nil }
        let text = await work.value
        await flushHistoryInBackground()
        return text
    }

    /// Hotkey actions; reading actions belong to the AppModel.
    func handle(_ action: HotkeyAction) {
        switch action {
        case .startRecording: try? start(caller: Self.user)
        case .stopAndInsert: if owner == Self.user { try? stop(insert: true, caller: Self.user) }
        case .cancelRecording: try? cancel(caller: Self.user)
        case .toggleRecording:
            if owner == Self.user, case .recording = state { try? stop(insert: true, caller: Self.user) }
            else { try? start(caller: Self.user) }
        case .pasteLast: pasteLast()
        case .read, .readHere, .pause, .screenshot, .increaseSpeed, .decreaseSpeed, .skipBackward, .skipForward: break
        }
    }

    /// Frees the recogniser. False, freeing nothing, while dictation, a file, a drain or the model load still runs: the
    /// caller keeps its idle timer and tries again later (Sol #24). `keepSelected` (the timing benchmark) leaves the chosen
    /// languages' model loaded: once freed, a purged Core ML cache makes the next load recompile for 13 to 29 s.
    @discardableResult func unloadModel(keepSelected: Bool = false) -> Bool {
        guard !isBusy else { return false }
        let keep = keepSelected ? selectedModel : nil
        let english = keep === asr || asr.unload(), other = keep === multilingual || multilingual.unload()
        return english && other
    }

    // MARK: Utterance

    private func finish(_ gen: Int, _ transcript: Task<Transcript, Error>, languages: [String]) async -> String? {
        // The microphone is asked for only by the current utterance, and only while it is still recording: a stale
        // task never starts audio (it would stop the newer utterance's input) and a stop that came first is honoured.
        guard gen == generation else { return nil }
        defer { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.readyEngine() } }   // after the Pop
        guard case .recording = state else { return released() }
        // The microphone starts now, after any drain; the pill and the start sound come once it is live.
        audio.onStarted = { [weak self] live in
            guard let self, generation == gen else { return }
            showPill()
            guard live, case .recording = state else { return }
            liveAt = ProcessInfo.processInfo.systemUptime
            play(Self.startSound, gen: gen)
        }
        // Decided per recording, never mid-recording; the hold key's press resolved it a moment ago.
        let fresh = primed.flatMap { ProcessInfo.processInfo.systemUptime - $0.at < Recorder.spareLife ? $0.mic : nil }
        primed = nil
        let mic = fresh ?? Microphone.resolve(microphoneUID, in: Microphone.inputs())
        micNotice = mic.notice
        (audio as? Recorder)?.microphoneUID = mic.device?.uid
        (audio as? Recorder)?.onLost = { [weak self] notice in
            guard let self, gen == generation, case .recording = state else { return }
            micNotice = notice
        }
        (audio as? Recorder)?.onFallback = { [weak self] notice in   // mid-recording, the default took over
            guard let self, gen == generation, case .recording = state else { return }
            micNotice = notice
        }
        do {
            try await audio.start()
        } catch {
            guard gen == generation else { return nil }           // stale: the input running now is not ours to stop
            if case RecorderError.stopped = error { return released() }   // released before the microphone delivered audio
            discard()
            show(failure: .failed(error.localizedDescription))
            return nil
        }
        guard gen == generation else { return nil }               // discard() has already stopped the input
        if let notice = audio.fallbackNotice { micNotice = notice }   // the chosen mic went away after it was resolved
        if case .recording = state {} else { audio.stop() }       // stopped while starting
        let began = ProcessInfo.processInfo.systemUptime
        // From the key going down: the hold key's press (the 150 ms hold included), else the toggle or a control call.
        let held = pressedAt - heldAt < 1, pressed = held ? heldAt : pressedAt   // the sound's time is read at the log line
        let via = held ? "right-Option hold" : owner == Self.user ? "shortcut" : "control"
        releasedAt = nil
        let raw: Transcript
        do { raw = try await transcript.value } catch {
            guard gen == generation else { return nil }
            discard()
            show(failure: .failed("Could not transcribe: \(error.localizedDescription)"))
            return nil
        }
        let heard = ProcessInfo.processInfo.systemUptime
        let text = await clean(raw, languages: languages)
        let cleaned = ProcessInfo.processInfo.systemUptime
        guard gen == generation else { return nil }
        guard !text.isEmpty else {
            owner = nil
            show(failure: .failed("Didn't catch that"))
            return nil
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let app = frontmost?.localizedName, bundleID = frontmost?.bundleIdentifier
        // Re-checked inside the pasteboard transaction right before the paste: a cancelled utterance is never typed.
        let result = insertOnStop ? await insert(text, nil, true, { [weak self] in self?.generation == gen }) : .inserted(confirmed: false)
        guard gen == generation else { return nil }
        Log.write("dictation: \(text.split(whereSeparator: \.isWhitespace).count) words into \(app ?? "?"), held \(String(format: "%.1f", (releasedAt ?? heard) - began)) s, text \(Int((heard - (releasedAt ?? heard)) * 1000)) ms after release, cleanup \(Int((cleaned - heard) * 1000)) ms, insert \(Int((ProcessInfo.processInfo.systemUptime - cleaned) * 1000)) ms, typed \(Int((ProcessInfo.processInfo.systemUptime - (releasedAt ?? heard)) * 1000)) ms after release, by \(via): mic live \(liveAt.map { "\(Int(($0 - pressed) * 1000)) ms" } ?? "?"), first audio \(Int((began - pressed) * 1000)) ms after the key, start sound \(soundAt.map { "\(Int(($0 - pressed) * 1000)) ms" } ?? "not played"), \(result.landed ? "inserted" : "not inserted")")
        if result != .refusedSecure {
            remember(text, app: app, bundleID: bundleID)   // never keep what was said into a password field
        }
        owner = nil
        if case .inserted(let confirmed) = result { show(done: text, confirmed: confirmed) } else { show(failure: result, text: text) }
        if result.landed, insertOnStop, learnCorrections {
            watcher = Task { [weak self] in
                let found = await CorrectionWatcher.watch(text: text)
                self?.learn(found)
            }
        }
        return result.landed ? text : nil
    }

    private func clean(_ raw: Transcript, languages: [String]) async -> String {
        let settings = Settings.load()
        // Paragraphs are chosen on the raw text, where the pauses line up with its sentences; Cleanup keeps the breaks.
        let spoken = settings.paragraphs ? Paragraphs.split(raw.text, pauses: raw.pauses) : raw.text
        let dictionaries = Self.dictionaries(for: languages)
        var text = Cleanup.apply(spoken, vocabulary: vocabulary(), removeFillers: settings.removeFillers, languages: languages,
                                 isWord: { Self.isCommonWord($0, dictionaries: dictionaries) })
        if britishSpelling { text = BritishSpelling.apply(text, languages: languages) }
        if settings.paragraphs { text = Paragraphs.tidy(text) }
        return settings.polishWithAppleIntelligence ? await Polish.polish(text) : text
    }

    /// In the British or American dictionary in lower case, so names ("Donahue", "Nevis") are not common words: near-miss
    /// vocabulary correction leaves common words alone (Sol inspection 4 #4).
    static func isCommonWord(_ word: String) -> Bool { isCommonWord(word, dictionaries: ["en_GB", "en_US"]) }

    /// The spell checker's dictionaries for the dictation's languages, so a French word ("chaise") is not taken for a near
    /// miss either. Looked up once per dictation.
    static func dictionaries(for languages: [String]) -> [String] {
        var available: [String] = []
        _ = TRCatchException { available = NSSpellChecker.shared.availableLanguages }   // see BritishSpelling.spelledRight
        return languages.flatMap { code -> [String] in
            code == "en" ? ["en_GB", "en_US"] : available.filter { $0 == code || $0.hasPrefix(code + "_") }
        }
    }

    static func isCommonWord(_ word: String, dictionaries: [String]) -> Bool {
        // An unanswered check counts as a word: near-miss correction must not turn "contact" into a vocabulary "contract".
        dictionaries.contains { BritishSpelling.spelledRight(word.lowercased(), $0) != false }
    }

    private func vocabulary() -> [String: String] {
        AppModel.loadJSON(Paths.vocabulary) ?? [:]
    }

    // MARK: Learning from corrections (opt-in)

    private static var learntFile: URL { Paths.dataRoot.appendingPathComponent("learned-corrections.json") }

    /// Counts the corrections of one dictation; those seen twice and not yet in the vocabulary are offered.
    func learn(_ found: [AutoLearn.Correction]) {
        guard !found.isEmpty else { return }
        var counts: [String: Int] = AppModel.loadJSON(Self.learntFile) ?? [:]
        let ready = AutoLearn.record(found, in: &counts)
        try? JSONEncoder().encode(counts).write(to: Self.learntFile, options: .atomic)
        let known = vocabulary()
        let new = ready.filter { known[$0.heard.lowercased()] != $0.typed && !suggestions.contains($0) }
        guard !new.isEmpty else { return }
        suggestions += new
        if owner == nil, state == .idle { offerOrHide() }          // else when this dictation's result has gone
    }

    /// While idle: the pill offers the next suggestion not yet offered for 8 s, or hides.
    private func offerOrHide() {
        offering = quiet ? nil : suggestions.first { !offered.contains($0) }
        guard let shown = offering else { pill?.hide(); return }
        offered.insert(shown)
        showPill()
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, gen == self.generation, self.owner == nil, self.offering == shown else { return }
            self.offering = nil                                   // ignored: still listed in `suggestions`
            self.pill?.hide()
        }
    }

    /// Adds the suggestion to the vocabulary ("heard as" → "type instead").
    func acceptSuggestion(_ c: AutoLearn.Correction) throws {
        var map = vocabulary()
        map[c.heard.lowercased()] = c.typed
        do {
            try FileManager.default.createDirectory(at: Paths.vocabulary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(map).write(to: Paths.vocabulary, options: .atomic)
        } catch { throw AppError(code: "failed", message: "Could not save: \(error.localizedDescription)") }
        dismissSuggestion(c)
    }

    func dismissSuggestion(_ c: AutoLearn.Correction) {
        suggestions.removeAll { $0 == c }
        if offering == c { offering = nil }
        if owner == nil, state == .idle { offerOrHide() }
    }

    /// Drops the current utterance or file transcription: stops the input, cancels its startup and transcript (or the
    /// file job), releases the owner. Called only for the current owner, so the input it stops is the current one.
    /// The cancelled backend work drains: the next recording and the idle unload wait until it has exited (Sol #23).
    private func discard() {
        generation += 1
        micNotice = nil
        languageNotice = nil
        work?.cancel()
        audio.stop()
        feed?.finish()
        feed = nil
        transcript?.cancel()
        fileJob?.cancel()
        if transcript != nil || fileJob != nil {
            drains += 1
            let id = drains, before = draining, transcript = transcript, fileJob = fileJob
            draining = Task { [weak self] in
                await before?.value
                await Self.settle(transcript, within: Self.drainLimit)
                await Self.settle(fileJob, within: Self.drainLimit)
                if self?.drains == id { self?.draining = nil }
            }
        }
        transcript = nil
        fileJob = nil
        owner = nil
    }

    /// The utterance ended before any audio: nothing to transcribe or type.
    private func released() -> String? {
        discard()
        state = .idle
        pill?.hide()
        return nil
    }

    private func updateBusy() {
        let preparing = warming || draining != nil || asr.isLoading || multilingual.isLoading
        if self.preparing != preparing { self.preparing = preparing }
        let busy = owner != nil || inserting > 0 || preparing
        if isBusy != busy { isBusy = busy }
    }

    private func update(_ gen: Int, level: Float? = nil, partial: String? = nil) {
        guard gen == generation, case .recording(let l, let p) = state else { return }
        if let level { levels = Array(levels.dropFirst()) + [level] }
        if let partial { lastPartial = partial }
        state = .recording(level: level ?? l, partial: partial ?? p)
    }

    private let historyWriter: PersistenceQueue

    /// Removal is reversible from the window's standard Edit > Undo command.
    func delete(_ id: UUID, undoManager: UndoManager? = nil) {
        guard let index = history.firstIndex(where: { $0.id == id }) else { return }
        let entry = history.remove(at: index)
        saveHistory()
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] controller in
            controller.restore(entry, at: index, undoManager: undoManager)
        }
        undoManager?.setActionName("Delete dictation")
    }

    private func restore(_ entry: DictationEntry, at index: Int, undoManager: UndoManager?) {
        guard !history.contains(where: { $0.id == entry.id }) else { return }
        history.insert(entry, at: min(index, history.count))
        saveHistory()
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] controller in controller.delete(entry.id, undoManager: undoManager) }
        undoManager?.setActionName("Delete dictation")
    }

    func flushHistory() { historyWriter.flush() }
    @discardableResult func flushHistoryInBackground() async -> Bool {
        await Task.detached(priority: .utility) { [historyWriter] in historyWriter.flush() }.value
    }

    private func remember(_ text: String, app: String?, bundleID: String?) {
        history.insert(DictationEntry(id: UUID(), date: Date(), text: text, app: app, bundleID: bundleID), at: 0)
        history = Array(history.prefix(historyLimit))
        saveHistory()
    }

    private func saveHistory() { historyWriter.save(history, to: Paths.history, immediately: true) }

    // MARK: Pill and sounds

    /// `confirmed`: the focus was known to take the text, so the pill shows the words briefly with no Copy and no tip;
    /// otherwise (the app did not say, or nothing was typed) Copy and the tip stay for longer.
    private func show(done text: String, confirmed: Bool) {
        state = .done(text)
        copyable = confirmed ? nil : text
        hideLater(after: confirmed ? holdSeconds.confirmed : holdSeconds.done)
    }

    /// `text`: what was said, kept in the history, so Copy offers it (never after a password field refused it).
    private func show(failure: InsertResult, text: String? = nil) {
        if case .failed(let reason) = failure { Log.write("dictation failed: \(reason)") }
        switch failure {
        case .refusedSecure: state = .failed(Inserter.refusal()); copyable = nil
        case .failed(let reason): state = .failed(reason); copyable = text
        case .inserted: return
        }
        showPill()
        hideLater(after: holdSeconds.failed)
    }

    /// Bumped by every result shown, a new dictation and the ✕: a stale hide or "Copied" reset does nothing.
    private var pillToken = 0

    /// The result goes after `seconds`; while the pointer is over the pill, or a file transcription holds the slot (a
    /// new dictation bumps the token instead), it waits, checking again every `holdSeconds.recheck` (Sol verification 15 #3).
    private func hideLater(after seconds: Double) {
        pillToken += 1
        let token = pillToken
        func fire(after seconds: Double) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self, token == self.pillToken else { return }
                if self.owner != nil || self.pointerOverPill() { return fire(after: self.holdSeconds.recheck) }
                self.state = .idle
                self.offerOrHide()
            }
        }
        fire(after: seconds)
    }

    private func showPill() {
        guard !quiet else { return }
        if pill == nil { pill = DictationPill(dictation: self) }
        pill?.show()
    }

    /// Never waits: `NSSound.play` on the main thread waited on the audio server, 1.5 to 5 s with AirPods waking up
    /// (freeze sample, 18 Nov), so the mic opened late and short dictations came back empty. `gen` notes when the start
    /// sound began, for the log.
    private func play(_ name: String, gen: Int? = nil) {
        guard !quiet else { return }
        chimes.play(name) { [weak self] playing in
            let at = ProcessInfo.processInfo.systemUptime
            guard playing, let gen else { return }
            DispatchQueue.main.async { if self?.generation == gen { self?.soundAt = at } }
        }
    }
}
