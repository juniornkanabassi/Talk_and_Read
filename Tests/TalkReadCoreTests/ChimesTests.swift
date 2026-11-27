import Foundation
import TalkReadCore
import XCTest

/// A player that never makes a sound: it notes what was asked of it, and on which thread.
private final class FakeSound: ChimeSound, @unchecked Sendable {
    let name: String
    let delay: TimeInterval
    var volume: Float = 1
    var currentTime: TimeInterval = 0.4
    private(set) var plays = 0, prepared = 0, rewound = 0
    private(set) var playedOnMain = false
    init(_ name: String, delay: TimeInterval = 0) { self.name = name; self.delay = delay }
    func prepareToPlay() -> Bool { prepared += 1; return true }
    func play() -> Bool {
        if currentTime == 0 { rewound += 1 }
        playedOnMain = playedOnMain || Thread.isMainThread
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }   // the audio server taking its time
        plays += 1
        currentTime = 0.4
        return true
    }
}

final class ChimesTests: XCTestCase {
    private final class Made: @unchecked Sendable {
        var sounds: [FakeSound] = []
        let lock = NSLock()
        func add(_ s: FakeSound) { lock.withLock { sounds.append(s) } }
        var all: [FakeSound] { lock.withLock { sounds } }
    }

    func testEachSoundIsPlayedOffTheMainThreadAtAQuarterVolume() {
        let made = Made()
        let chimes = Chimes { name in let s = FakeSound(name); made.add(s); return s }
        chimes.play("Tink")
        chimes.play("Pop")
        chimes.flush()
        XCTAssertEqual(made.all.map(\.name), ["Tink", "Pop"])
        for sound in made.all {
            XCTAssertEqual(sound.plays, 1)
            XCTAssertEqual(sound.prepared, 1)
            XCTAssertEqual(sound.volume, 0.25)
            XCTAssertFalse(sound.playedOnMain)
        }
    }

    /// The alpha's chimes were local objects handed to a queue: nothing kept them once `play()` had returned.
    func testThePlayerIsKeptUntilItHasFinishedAndReusedAfter() {
        let made = Made()
        let chimes = Chimes { name in let s = FakeSound(name); made.add(s); return s }
        weak var first: FakeSound?
        chimes.play("Tink")
        chimes.flush()
        first = made.all.first
        made.lock.withLock { made.sounds = [] }                 // nothing but the chimes holds it now
        XCTAssertNotNil(first, "released while it could still be playing")
        chimes.play("Tink")
        chimes.flush()
        XCTAssertTrue(made.all.isEmpty, "a second player was made instead of reusing the first")
        XCTAssertEqual(first?.plays, 2)
        XCTAssertEqual(first?.rewound, 2, "a repeat must start from the beginning, not be refused mid-sound")
    }

    func testASlowAudioServerNeverHoldsTheCaller() {
        let chimes = Chimes { name in FakeSound(name, delay: 0.3) }
        let started = Date()
        chimes.play("Tink")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.05)
        let answered = expectation(description: "started")
        chimes.play("Pop") { playing in XCTAssertTrue(playing); answered.fulfill() }
        wait(for: [answered], timeout: 2)
    }

    func testPreparingLoadsAheadAndAMissingSoundIsQuiet() {
        let made = Made()
        let chimes = Chimes { name in
            guard name != "Missing" else { return nil }
            let s = FakeSound(name); made.add(s); return s
        }
        chimes.prepare(["Tink", "Pop"])
        chimes.flush()
        XCTAssertEqual(made.all.map(\.name), ["Tink", "Pop"])
        XCTAssertEqual(made.all.map(\.plays), [0, 0])
        let answered = expectation(description: "answered")
        chimes.play("Missing") { playing in XCTAssertFalse(playing); answered.fulfill() }
        wait(for: [answered], timeout: 2)
    }
}
