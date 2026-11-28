// AVAudioEngine input tap -> 16 kHz mono Float buffers plus a level meter. The engine exists only while recording:
// an idle running input engine pins Bluetooth headsets into the low-quality HFP profile.
import AVFoundation
import ObjCExceptionCatch
import QuartzCore
import TalkReadCore

/// What the dictation controller needs from an audio source (the real `Recorder`, or a fake in the self-test).
@MainActor protocol DictationAudio: AnyObject {
    /// Each converted 16 kHz mono buffer, called on the audio thread.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)? { get set }
    /// Input level 0...1, about 30 times a second, on the main thread.
    var onLevel: ((Float) -> Void)? { get set }
    /// Returns once the first buffer has arrived; throws at once without permission or a device, after 1 s (4 s for a
    /// Bluetooth mic, which first switches the headset to its call profile) when no audio comes, and throws
    /// `RecorderError.stopped` if `stop()` comes first. A new `start()` stops any earlier input.
    func start() async throws
    /// Called once by the next `start()`, on the main thread, as soon as the input is live (true), before its first
    /// buffer, or cannot start at all (false).
    var onStarted: ((Bool) -> Void)? { get set }
    /// Stops the input. Nothing is kept: the recogniser has had every buffer through `onBuffer`.
    func stop()
    /// Set by `start()` when the chosen input could not be opened (unplugged after it was resolved) and the system default
    /// records instead: the notice the pill shows. nil otherwise.
    var fallbackNotice: String? { get }
}

enum RecorderError: LocalizedError {
    case noPermission, noDevice, noAudio, stopped
    var errorDescription: String? {
        switch self {
        case .noPermission: "Microphone access is off for Talk & Read"
        case .noDevice: "No microphone found"
        case .noAudio: "The microphone sent no audio"
        case .stopped: "Recording stopped"
        }
    }
}

final class Recorder: DictationAudio {
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onLevel: ((Float) -> Void)?
    /// CoreAudio UID of the input to record from; nil follows the system default. Read at `start` only, so changing it
    /// never touches a recording in progress.
    var microphoneUID: String?
    private(set) var fallbackNotice: String?
    /// Called on the main thread when the input is lost mid-recording and cannot be reopened (what was said so far stays).
    var onLost: ((String) -> Void)?
    /// Called on the main thread when the input reopened mid-recording on the system default instead of the chosen mic,
    /// with the notice the pill shows (the recording carries on).
    var onFallback: ((String) -> Void)?
    /// True once the input is live: the pill and the start sound come then, so neither holds up the microphone. A sound
    /// started while the engine was being made was lost, and one started while it was being prepared held the start up
    /// 50 to 150 ms; waiting for the first buffer as well made it 0.7 s late on Control+` (alpha, 19 Nov).
    var onStarted: ((Bool) -> Void)?
    /// Selects `uid` as the engine's input; false when it is gone or will not open. Replaceable so the self-test can inject
    /// that failure without touching a device.
    var selectDevice: (String, AVAudioEngine) -> Bool = { uid, engine in
        guard let device = Microphone.deviceID(uid: uid) else { return false }
        return (try? engine.inputNode.auAudioUnit.setDeviceID(device)) != nil
    }
    private var engine: AVAudioEngine?
    /// An engine made ahead, on `uid`, for the recording that may follow (`prebuild`). Never started.
    private typealias Spare = (engine: AVAudioEngine, uid: String?, device: AudioDeviceID?, at: TimeInterval, keep: Bool)
    private var spare: Spare?
    private let lock = NSLock()                                 // guards the three below (the tap runs on the audio thread)
    private var first: Result<Void, Error>?                  // how the wait for the first buffer ended
    private var firstWaiter: CheckedContinuation<Void, Error>?
    /// Bumped by every start and stop: a late buffer, timeout or failure of an older session changes nothing, and an
    /// older start's error path can never stop a newer engine.
    private var session = 0
    /// The running engine's configuration-change observer (route or format changed under it).
    private var configObserver: NSObjectProtocol?
    /// Reopens after a configuration change in this recording; capped so a device that keeps changing cannot loop.
    private var reopens = 0
    /// In-place restarts in this recording (see `inputChanged`), capped like `reopens` but higher, as each costs ~10 ms.
    private var restarts = 0
    /// The format the running engine's tap was installed with.
    private var tapFormat: AVAudioFormat?

    @MainActor func start() async throws {
        guard !TalkReadMain.invisibleChecks, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            opening(false)                                      // the pill says why
            throw RecorderError.noPermission
        }
        do { try await attempt() } catch RecorderError.noAudio {
            // The mic kept changing or stayed silent while it woke (19 Nov, ZOOM mic): open it once more from scratch.
            Log.write("dictation: no audio at first, opening the input again")
            try await attempt()
        }
    }

    /// One opening of the input, returning once its first buffer arrives.
    @MainActor private func attempt() async throws {
        stop()
        let id = lock.withLock { session += 1; first = nil; return session }
        reopens = 0
        restarts = 0
        try openInput(session: id)
        let using = Microphone.effective(fallbackNotice == nil ? microphoneUID : nil, in: Microphone.inputs())
        DispatchQueue.main.asyncAfter(deadline: .now() + Microphone.firstBufferLimit(bluetooth: using?.isBluetooth ?? false)) { [weak self] in
            self?.finishWait(.failure(RecorderError.noAudio), session: id)
        }
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let done: Result<Void, Error>? = lock.withLock {
                    if first == nil { firstWaiter = c }
                    return first
                }
                if let done { c.resume(with: done) }
            }
        } catch {
            if lock.withLock({ session == id }) { stop() }   // its own timeout; after a stop or newer start, not ours
            throw error
        }
    }

    /// Starts the input for recording `id`: the chosen device, else the system default with the notice. That includes a
    /// chosen device that was selected and then went away before it started (format, converter or start failing): that
    /// attempt is cleaned up and the whole opening runs once more on a fresh default engine (Sol verification 8). The
    /// saved choice is never changed. Throws `noDevice` when nothing starts.
    @MainActor func openInput(session id: Int) throws {
        var live = false
        defer { opening(live) }
        if let spare = takeSpare() {
            do { try (startInput ?? begin)(spare, id); fallbackNotice = nil; live = true; return } catch {}   // gone stale: open afresh
        }
        let (engine, notice) = makeEngine()
        fallbackNotice = notice
        do {
            try (startInput ?? begin)(engine, id)
        } catch {
            guard notice == nil, microphoneUID != nil else { stop(); throw RecorderError.noDevice }
            fallbackNotice = Microphone.fallbackNotice(Microphone.inputs())
            do { try (startInput ?? begin)(AVAudioEngine(), id) } catch { stop(); throw RecorderError.noDevice }
        }
        live = true
    }

    @MainActor private func opening(_ live: Bool) {
        let call = onStarted
        onStarted = nil
        call?(live)
    }

    /// Makes the next recording's engine on `uid` (nil = the system default) now, so the start only has to start it
    /// (making it took 70 to 110 ms). It is never started here, so nothing is heard and the mic is not in use. The hold
    /// key's press makes one inside the 150 ms hold, dropped unused after a second; `keep` (made between dictations, for
    /// Control+` and the next hold) stays until a start uses it or finds the input changed.
    @MainActor func prebuild(uid: String?, keep: Bool = false) {
        guard engine == nil else { return }
        if let s = spare {
            if usable(s, for: uid) { return }
            spare = nil
            Self.release(s.engine)
        }
        let (made, notice) = build(uid)
        guard notice == nil else { Self.release(made); return }
        spare = (made, uid, Self.device(for: uid), ProcessInfo.processInfo.systemUptime, keep)
        guard !keep else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.spareLife) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let s = self.spare, s.engine === made else { return }
                self.spare = nil
                Self.release(made)
            }
        }
    }

    static let spareLife = 1.0
    /// The engine `prebuild` made and nothing has used yet (the self-test).
    var spareEngine: AVAudioEngine? { spare?.engine }

    /// The spare engine when it was made for this recording's input and that input is still the same device (the default
    /// not changed, the chosen mic not replugged); otherwise it is dropped and nil.
    @MainActor private func takeSpare() -> AVAudioEngine? {
        guard let s = spare else { return nil }
        spare = nil
        guard usable(s, for: microphoneUID) else { Self.release(s.engine); return nil }
        return s.engine
    }

    private func usable(_ s: Spare, for uid: String?) -> Bool {
        s.uid == uid && (s.keep || ProcessInfo.processInfo.systemUptime - s.at < Self.spareLife) && s.device == Self.device(for: uid)
    }

    private static func device(for uid: String?) -> AudioDeviceID? {
        guard let uid else { return Microphone.defaultInputID() }
        return Microphone.deviceID(uid: uid)
    }

    /// Frees a stopped engine off the main thread: freeing one took about 100 ms there, right after the key was let go,
    /// before the recogniser could finish. Later than now, so the callers' own references are gone by then.
    static func release(_ engine: AVAudioEngine) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { withExtendedLifetime(engine) {} }
    }

    /// The input's format at the rate its device really runs at (see `StreamConverter.tapFormat`).
    private static func tapFormat(_ input: AVAudioInputNode) -> AVAudioFormat {
        let device = input.auAudioUnit.deviceID
        return StreamConverter.tapFormat(client: input.outputFormat(forBus: 0),
                                         hardwareRate: device == 0 ? nil : Microphone.nominalSampleRate(device),
                                         hardwareChannels: input.inputFormat(forBus: 0).channelCount)
    }

    /// Replaces `begin` in the self-test, which fails it after a successful selection without opening a device.
    var startInput: ((AVAudioEngine, Int) throws -> Void)?

    /// The engine for one recording: on the chosen input, else (it went away after the controller resolved it, or will
    /// not open) a fresh engine on the system default and the notice; the saved choice is kept for next time (Sol 0.5.0
    /// #2). Nothing is captured here.
    func makeEngine() -> (engine: AVAudioEngine, notice: String?) { build(microphoneUID) }

    private func build(_ uid: String?) -> (engine: AVAudioEngine, notice: String?) {
        let engine = AVAudioEngine()
        guard let uid else {
            // The default input is opened on its own too. Left to itself AVAudioEngine records through a private device
            // joining it to the default output (speakers, AirPods): 250 to 800 ms to start instead of about 140, and it
            // restarts that output under the start sound. Checks never touch the hardware.
            if !TalkReadMain.invisibleChecks, let id = Microphone.defaultInputID() {
                _ = try? engine.inputNode.auAudioUnit.setDeviceID(id)
            }
            return (engine, nil)
        }
        guard !selectDevice(uid, engine) else { return (engine, nil) }
        return (AVAudioEngine(), Microphone.fallbackNotice(Microphone.inputs()))
    }

    /// Reads the input's format, installs the tap and starts `engine` for recording `id`. A failure leaves nothing behind
    /// (the tap removed, the engine stopped), so `openInput` can try again on another engine.
    @MainActor private func begin(_ engine: AVAudioEngine, _ id: Int) throws {
        guard !TalkReadMain.invisibleChecks else { throw RecorderError.noPermission }
        let onBuffer = onBuffer, onLevel = onLevel                // this session's consumers
        let input = engine.inputNode
        let format = Self.tapFormat(input)   // the chosen input, else the system default
        guard let converter = StreamConverter(from: format) else { throw RecorderError.noDevice }
        var lastLevel = 0.0
        // The converter follows the buffers' own format, so a Bluetooth profile switch mid-stream is resampled, not garbled.
        let tap: AVAudioNodeTapBlock = { [weak self] buffer, _ in
            guard let self, let out = converter.convert(buffer), let data = out.floatChannelData else { return }
            let chunk = UnsafeBufferPointer(start: data[0], count: Int(out.frameLength))
            // No copy of the recording is kept (a 6-minute dictation held 25 MB that nothing read).
            let current = self.lock.withLock { self.session == id }
            guard current else { return }                          // a late buffer from a stopped engine
            onBuffer?(out)
            let now = CACurrentMediaTime()
            if now - lastLevel >= 1.0 / 30 {
                lastLevel = now
                let level = StreamConverter.level(chunk)
                DispatchQueue.main.async { onLevel?(level) }
            }
            self.finishWait(.success(()), session: id)
        }
        self.engine = engine
        tapFormat = format
        // AVFAudio raises (an Objective-C exception Swift cannot catch) when the format changes between reading it and
        // installing the tap, which is exactly what a headset switching profiles does.
        var failure: Error?
        let raised = TRCatchException {
            input.installTap(onBus: 0, bufferSize: 1024, format: format, block: tap)
            engine.prepare()
            do { try engine.start() } catch { failure = error }
        }
        if let problem = raised ?? failure {
            Log.write("dictation: input would not start at \(Int(format.sampleRate)) Hz (engine said \(Int(input.outputFormat(forBus: 0).sampleRate)), device \(input.auAudioUnit.deviceID)): \(problem.localizedDescription)")
            _ = TRCatchException { input.removeTap(onBus: 0) }
            engine.stop()
            self.engine = nil
            Self.release(engine)
            throw RecorderError.noDevice
        }
        configObserver.map(NotificationCenter.default.removeObserver)
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                                queue: .main) { [weak self, weak engine] _ in
            MainActor.assumeIsolated {
                guard let self, let engine else { return }
                self.inputChanged(engine, session: id)
            }
        }
    }

    /// The input's device or format changed under a running recording (a Bluetooth headset moving to its call profile,
    /// a mic unplugged): AVAudioEngine has stopped itself, so the input reopens with the new format. What was recorded so
    /// far is kept, and the wait for the first buffer carries on.
    @MainActor private func inputChanged(_ engine: AVAudioEngine, session id: Int) {
        guard self.engine === engine, lock.withLock({ session == id }) else { return }
        // Usually only the output side moved (the speakers waking for the start sound, after a read or a long idle) and
        // the mic is untouched: restart this engine as it is. Rebuilding it re-woke the output and changed it again,
        // three times running, and once held the first audio back 3.3 s (19 Nov).
        if restarts < 10, Self.tapFormat(engine.inputNode) == tapFormat,
           engine.inputNode.auAudioUnit.deviceID == Self.device(for: microphoneUID) {
            var failure: Error?
            let raised = TRCatchException { do { try engine.start() } catch { failure = error } }
            if raised == nil, failure == nil, engine.isRunning {
                restarts += 1
                Log.write("dictation: input changed, restarted in place")
                return
            }
        }
        detach(engine)
        reopens += 1
        guard reopens <= 3 else {
            Log.write("dictation: input kept changing, stopped")
            lost(.noAudio, session: id)
            return
        }
        // A device still settling changed again straight after each instant reopen (three in a second, 19 Nov): let it
        // settle first. Unless the recording stopped or moved on meanwhile.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.engine == nil, self.lock.withLock({ self.session == id }) else { return }
                self.reopen(session: id)
            }
        }
    }

    /// Internal, not private, for the self-test.
    @MainActor func reopen(session id: Int) {
        // Not `openInput`: its failure path stops the recording, which would throw away what was already said.
        let (fresh, built) = makeEngine()
        let open = startInput ?? begin
        do {
            // The chosen mic went away: the default, and the pill is told, as `onLost` tells it of a loss.
            let notice = try Microphone.reopen(built: built, chosen: microphoneUID, devices: Microphone.inputs,
                                               { try open(fresh, id) }, else: { try open(AVAudioEngine(), id) })
            if let notice {
                fallbackNotice = notice
                onFallback?(notice)
            }
            Log.write("dictation: input changed, reopened at \(Int(tapFormat?.sampleRate ?? 0)) Hz")
        } catch {
            Log.write("dictation: input changed and would not reopen: \(error.localizedDescription)")
            lost(.noDevice, session: id)
        }
    }

    /// Before the first buffer the start throws `error`; after it, the recording carries on without input and the
    /// controller is told, so the pill says so instead of looking as if it were still listening.
    @MainActor private func lost(_ error: RecorderError, session id: Int) {
        let started = lock.withLock { first != nil }
        finishWait(.failure(error), session: id)
        if started { onLost?("Microphone lost: only what came before is kept") }
    }

    /// Stops `engine` and forgets it, leaving the session alone.
    @MainActor private func detach(_ engine: AVAudioEngine) {
        configObserver.map(NotificationCenter.default.removeObserver)
        configObserver = nil
        _ = TRCatchException { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
        if self.engine === engine { self.engine = nil }
        Self.release(engine)
    }

    @MainActor func stop() {
        if let engine { detach(engine) }
        lock.withLock { session += 1 }
        finishWait(.failure(RecorderError.stopped), session: nil)
    }

    /// The first outcome wins (first buffer, timeout or stop); later calls and other sessions' calls are ignored.
    /// `session` nil (stop) ends whatever wait is pending.
    private func finishWait(_ result: Result<Void, Error>, session id: Int?) {
        let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
            guard first == nil, id == nil || id == session else { return nil }
            first = result
            defer { firstWaiter = nil }
            return firstWaiter
        }
        waiter?.resume(with: result)
    }
}
