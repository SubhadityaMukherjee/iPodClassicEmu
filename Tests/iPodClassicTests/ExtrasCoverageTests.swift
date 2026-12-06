import XCTest
@testable import iPodClassic

/// Extras variant coverage: every binaural preset driven through the
/// engine seam (not just the defaults the existing tests toggle), the
/// ear-frequency math behind carrier pinning, the engine's parameter
/// clamps (beat 0 = pure tone), the session status line, and the
/// flashlight brightness stepping. All through seams — no audio hardware.
final class ExtrasCoverageTests: XCTestCase {
    /// Silent engine double capturing start parameters.
    private final class MockEngine: BinauralEngineType {
        var starts: [(beat: Double, carrier: Double, volume: Float)] = []
        var stops = 0
        func start(beat: Double, carrier: Double, volume: Float) {
            starts.append((beat, carrier, volume))
        }
        func stop() { stops += 1 }
    }

    private var engine: MockEngine!
    private var model: BinauralModel!

    override func setUp() {
        super.setUp()
        engine = MockEngine()
        model = BinauralModel(engine: engine, recents: nil)
        model.usesSystemRemoteCommands = false
        model.nowPlayingPublisher = { _, _ in }
    }

    // MARK: Binaural presets (variant mandate — every preset, not just default)

    /// Each of the nine presets must reach the engine with its OWN beat,
    /// its pinned (or classic-default) carrier, and the fixed render
    /// gain. Delta and Beta were never toggled by the existing tests.
    func testEveryPresetReachesTheEngineWithExactParameters() {
        for preset in BinauralModel.presets {
            model.toggle(preset)
            XCTAssertEqual(engine.starts.count, 1, "\(preset.name) starts the engine")
            XCTAssertEqual(engine.starts[0].beat, preset.beat, accuracy: 0.001,
                           "\(preset.name)'s beat reaches the engine")
            XCTAssertEqual(engine.starts[0].carrier, preset.carrier ?? BinauralModel.carrierHz,
                           accuracy: 0.001,
                           "\(preset.name) carrier: pinned when set, classic 200 Hz otherwise")
            XCTAssertEqual(engine.starts[0].volume, BinauralModel.renderGain, accuracy: 0.001,
                           "loudness is the device volume — fixed render gain")
            XCTAssertTrue(model.isPlaying)
            XCTAssertEqual(model.active?.name, preset.name)
            model.stop()
            XCTAssertEqual(engine.stops, 1)
            engine.stops = 0
            engine.starts.removeAll()
        }
    }

    // MARK: Ear-frequency math

    /// The ± beat/2 math the renderer uses, pinned per family: Gateway's
    /// carrier pins the ears EXACTLY on 299/302 Hz, Solfeggio rows render
    /// identical tones into both ears, classic presets straddle 200 Hz
    /// symmetrically. A carrier landing ±1 Hz off regresses this.
    func testEarFrequenciesPinGatewaySolfeggioAndClassicCarrier() {
        let gateway = BinauralAudioEngine.earFrequencies(carrier: 300.5, beat: 3)
        XCTAssertEqual(gateway.left, 299, accuracy: 0.0001,
                       "Gateway: 300.5 − 1.5 lands the left ear exactly on 299 Hz")
        XCTAssertEqual(gateway.right, 302, accuracy: 0.0001,
                       "Gateway: 300.5 + 1.5 lands the right ear exactly on 302 Hz")

        for hz in [852.0, 963.0] {
            let ears = BinauralAudioEngine.earFrequencies(carrier: hz, beat: 0)
            XCTAssertEqual(ears.left, ears.right, accuracy: 0.0001,
                           "beat 0 renders one pure tone — identical ears")
            XCTAssertEqual(ears.left, hz, accuracy: 0.0001,
                           "the Solfeggio carrier itself is the tone")
        }

        let schumann = BinauralAudioEngine.earFrequencies(carrier: 200, beat: 7.83)
        XCTAssertEqual(schumann.left, 200 - 7.83 / 2, accuracy: 0.0001)
        XCTAssertEqual(schumann.right, 200 + 7.83 / 2, accuracy: 0.0001)
    }

    // MARK: Engine clamps

    func testEngineClampsBeatAndCarrier() {
        XCTAssertEqual(BinauralAudioEngine.clamped(beat: 3, carrier: 200).beat, 3,
                       accuracy: 0.0001, "in-range beats pass through")
        XCTAssertEqual(BinauralAudioEngine.clamped(beat: 0, carrier: 852).beat, 0,
                       accuracy: 0.0001, "beat 0 is allowed — a pure tone, both ears identical")
        XCTAssertEqual(BinauralAudioEngine.clamped(beat: -5, carrier: 200).beat, 0,
                       accuracy: 0.0001, "negative beats clamp to the pure-tone floor")
        XCTAssertEqual(BinauralAudioEngine.clamped(beat: 45, carrier: 200).beat, 40,
                       accuracy: 0.0001, "beats ceiling at 40 Hz (classic generator range)")
        XCTAssertEqual(BinauralAudioEngine.clamped(beat: 3, carrier: 10).carrier, 50,
                       accuracy: 0.0001, "carriers floor at 50 Hz")
        XCTAssertEqual(BinauralAudioEngine.clamped(beat: 3, carrier: 2500).carrier, 2000,
                       accuracy: 0.0001, "carriers ceiling at 2000 Hz")
        XCTAssertEqual(BinauralAudioEngine.clamped(beat: 3, carrier: 300.5).carrier, 300.5,
                       accuracy: 0.0001, "Gateway's pinned carrier survives the clamp")
    }

    // MARK: Status line

    func testStatusLineOffAndPlaying() {
        XCTAssertEqual(model.statusLine, "Off")
        model.toggle(BinauralModel.presets[0])  // Delta
        XCTAssertEqual(model.statusLine, "Delta · 00:00:00")
        model.stop()
        XCTAssertEqual(model.statusLine, "Off")
    }

    // MARK: Flashlight level stepping

    func testFlashlightLevelStepping() {
        XCTAssertEqual(FlashlightScreen.steppedLevel(0.5, by: 1), 0.55, accuracy: 0.0001)
        XCTAssertEqual(FlashlightScreen.steppedLevel(0.5, by: -1), 0.45, accuracy: 0.0001)
        XCTAssertEqual(FlashlightScreen.steppedLevel(0.5, by: 10), 1,
                       accuracy: 0.0001, "brightness ceilings at 100%")
        XCTAssertEqual(FlashlightScreen.steppedLevel(1, by: 1), 1, accuracy: 0.0001)
        XCTAssertEqual(FlashlightScreen.steppedLevel(0.1, by: -1), 0.1,
                       accuracy: 0.0001, "brightness floors at 10% — the wheel can never turn the torch off")
        XCTAssertEqual(FlashlightScreen.steppedLevel(0.12, by: -1), 0.1, accuracy: 0.0001)
        XCTAssertEqual(FlashlightScreen.steppedLevel(0.5, by: -20), 0.1,
                       accuracy: 0.0001, "deep spins clamp, not underflow")
    }
}
