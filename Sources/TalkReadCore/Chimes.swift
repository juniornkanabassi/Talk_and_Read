// The dictation start and stop sounds (macOS's Tink and Pop, at a quarter volume, on the current output).
import AVFoundation
import Foundation

/// A sound the chimes can play: `AVAudioPlayer`, or a fake in the tests (which must never reach the speakers).
public protocol ChimeSound: AnyObject {
    var volume: Float { get set }
    var currentTime: TimeInterval { get set }
    @discardableResult func prepareToPlay() -> Bool
    @discardableResult func play() -> Bool
}

extension AVAudioPlayer: ChimeSound {}

/// Each sound plays on its own queue, so a slow audio server (AirPods waking or changing profile held `NSSound.play` on
/// the main thread for 1.5 to 5 s) never holds the main thread or the microphone. Each player is made once and kept for
/// the life of the app: a sound is never released while it plays, and a repeat restarts it instead of being refused, as
/// `NSSound` refused a Pop still playing from the last dictation.
public final class Chimes: @unchecked Sendable {   // `players` is touched only on `queue`
    public typealias Make = @Sendable (String) -> (any ChimeSound)?
    private let queue = DispatchQueue(label: "Talk & Read dictation sounds", qos: .userInitiated)
    private let make: Make
    private let volume: Float
    private var players: [String: any ChimeSound] = [:]

    public init(volume: Float = 0.25, make: @escaping Make = Chimes.systemSound) {
        self.volume = volume
        self.make = make
    }

    /// Loads `names` before the first dictation, off the calling thread, so the first sound starts as fast as the rest.
    public func prepare(_ names: [String]) {
        queue.async { for name in names { _ = self.player(name) } }
    }

    /// Plays `name` from its start and returns at once. `started` gets the player's answer, on the sounds' queue.
    public func play(_ name: String, started: (@Sendable (Bool) -> Void)? = nil) {
        queue.async {
            guard let player = self.player(name) else { started?(false); return }
            player.currentTime = 0
            let playing = player.play()
            started?(playing)
        }
    }

    /// Waits for every sound asked for so far to have been started (the tests).
    public func flush() { queue.sync {} }

    private func player(_ name: String) -> (any ChimeSound)? {
        if let player = players[name] { return player }
        guard let player = make(name) else { return nil }
        player.volume = volume
        player.prepareToPlay()
        players[name] = player
        return player
    }

    /// macOS's own sound `name` (Tink, Pop), the file `NSSound(named:)` plays, on the current default output.
    public static let systemSound: Make = { name in
        try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: "/System/Library/Sounds/\(name).aiff"))
    }
}
