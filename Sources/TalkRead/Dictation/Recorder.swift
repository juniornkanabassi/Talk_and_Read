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
    /// Called once by the next `start()`, on the main thread, as soon as the input's engine exists and before it starts
    /// (or when it cannot start at all): the start sound. Making the engine briefly opens the default output, and doing
    /// that while the sound was starting on it lost the sound (alpha, 19 Nov).
    var onOpening: (() -> Void)?
    /// Selects `uid` as the engine's input; false when it is gone or will not open. Replaceable so the self-test can inject
    /// that failure without touching a device.
    var selectDevice: (String, AVAudioEngine) -> Bool = { uid, engine in
        guard let device = Microphone.deviceID(uid: uid) else { return false }
        return (try? engine.inputNode.auAudioUnit.setDeviceID(device)) != nil
    }
    private var engine: AVAudioEngine?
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

    @MainActor func start() async throws {
        guard !TalkReadMain.invisibleChecks, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            opening()                                           // the sound still plays, as before; the pill says why
            throw RecorderError.noPermission
        }
        stop()
        let id = lock.withLock { session += 1; first = nil; return session }
        reopens = 0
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
        let (engine, notice) = makeEngine()
        fallbackNotice = notice
        opening()
        do {
            try (startInput ?? begin)(engine, id)
        } catch {
            guard notice == nil, microphoneUID != nil else { stop(); throw RecorderError.noDevice }
            fallbackNotice = Microphone.fallbackNotice(Microphone.inputs())
            do { try (startInput ?? begin)(AVAudioEngine(), id) } catch { stop(); throw RecorderError.noDevice }
        }
    }

    @MainActor private func opening() {
        let call = onOpening
        onOpening = nil
        call?()
    }

    /// Replaces `begin` in the self-test, which fails it after a successful selection without opening a device.
    var startInput: ((AVAudioEngine, Int) throws -> Void)?

    /// The engine for one recording: on the chosen input, else (it went away after the controller resolved it, or will
    /// not open) a fresh engine on the system default and the notice; the saved choice is kept for next time (Sol 0.5.0
    /// #2). Nothing is captured here.
    func makeEngine() -> (engine: AVAudioEngine, notice: String?) {
        let engine = AVAudioEngine()
        guard let uid = microphoneUID else {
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
        let format = input.outputFormat(forBus: 0)   // the chosen input, else the system default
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
        // AVFAudio raises (an Objective-C exception Swift cannot catch) when the format changes between reading it and
        // installing the tap, which is exactly what a headset switching profiles does.
        var failure: Error?
        let raised = TRCatchException {
            input.installTap(onBus: 0, bufferSize: 1024, format: format, block: tap)
            engine.prepare()
            do { try engine.start() } catch { failure = error }
        }
        if let problem = raised ?? failure {
            Log.write("dictation: input would not start at \(Int(format.sampleRate)) Hz: \(problem.localizedDescription)")
            _ = TRCatchException { input.removeTap(onBus: 0) }
            engine.stop()
            self.engine = nil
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
        detach(engine)
        reopens += 1
        guard reopens <= 3 else {
            Log.write("dictation: input kept changing, stopped")
            lost(.noAudio, session: id)
            return
        }
        // Not `openInput`: its failure path stops the recording, which would throw away what was already said.
        let (fresh, notice) = makeEngine()
        let open = startInput ?? begin
        do {
            do { try open(fresh, id) } catch { try open(AVAudioEngine(), id) }   // the chosen mic went away: the default
            if let notice { fallbackNotice = notice }
            Log.write("dictation: input changed, reopened at \(Int(self.engine?.inputNode.outputFormat(forBus: 0).sampleRate ?? 0)) Hz")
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
