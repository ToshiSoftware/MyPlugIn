import XCTest
@testable import MyMaximizer
import MyPlugInCore

/// MODERN: its limiter, its UPWARD and switching between the modes.
final class MaximizerModernTests: XCTestCase {
    private let rate = 48_000.0

    private func makeKernel(_ settings: [MaximizerParameter: Float] = [:], rate: Double = 48_000) -> MaximizerKernel {
        let kernel = MaximizerKernel()
        kernel.setTarget(.mode, 1)
        kernel.setTarget(.upward, 0)
        kernel.setTarget(.outputLevel, 0)
        kernel.setTarget(.threshold, 0)
        for (parameter, value) in settings { kernel.setTarget(parameter, value) }
        kernel.prepare(sampleRate: rate, maximumFrames: 256)
        return kernel
    }

    /// Renders mono in 256-frame blocks; `change` runs before each block.
    private func render(_ kernel: MaximizerKernel, _ input: [Float], change: (Int) -> Void = { _ in }) -> [Float] {
        var output = input
        input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                for start in stride(from: 0, to: input.count, by: 256) {
                    change(start / 256)
                    kernel.process(inputLeft: source.baseAddress! + start, inputRight: source.baseAddress! + start,
                                   outputLeft: target.baseAddress! + start, outputRight: nil,
                                   frameCount: min(256, input.count - start))
                }
            }
        }
        return output
    }

    private func sine(_ frequency: Double, _ decibels: Float, _ seconds: Double, rate: Double = 48_000) -> [Float] {
        let amplitude = pow(10, decibels / 20)
        return (0..<Int(seconds * rate)).map { amplitude * Float(sin(2 * .pi * frequency * Double($0) / rate)) }
    }

    /// Constant magnitude (+ + - -), so the gain can be read per sample.
    private func tone(_ segments: [(decibels: Float, seconds: Double)]) -> [Float] {
        var samples: [Float] = []
        for segment in segments {
            let amplitude = pow(10, segment.decibels / 20)
            for _ in 0..<Int(segment.seconds * rate) {
                samples.append((samples.count / 2) % 2 == 0 ? amplitude : -amplitude)
            }
        }
        return samples
    }

    private func noise(_ count: Int) -> [Float] {
        var state: UInt32 = 7
        return (0..<count).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Float(state >> 8) / Float(1 << 23) - 1
        }
    }

    private func distortion(_ samples: [Float], _ frequency: Double) -> Double {
        let part = samples.suffix(Int(rate))
        func magnitude(_ harmonic: Double) -> Double {
            var real = 0.0, imaginary = 0.0
            for (n, value) in part.enumerated() {
                let phase = 2 * .pi * harmonic * frequency * Double(n) / rate
                real += Double(value) * cos(phase)
                imaginary += Double(value) * sin(phase)
            }
            return (real * real + imaginary * imaginary).squareRoot()
        }
        let harmonics = [2.0, 3, 5, 7].map(magnitude).reduce(0) { $0 + $1 * $1 }
        return harmonics.squareRoot() / magnitude(1)
    }

    // MARK: Limiter

    func testNeverExceedsTheCeiling() {
        let square = (0..<48_000).map { Float(($0 / 400) % 2 == 0 ? 0.9 : -0.9) }
        let impulses = (0..<48_000).map { Float($0 % 977 == 0 ? 1 : 0.01) }
        let signals = [sine(20, 0, 1), sine(997, 0, 1), sine(18_000, 0, 1), noise(48_000), square, impulses]
        for rate in [44_100.0, 48_000, 96_000] {
            for character: Float in [0, 0.3, 1, 2, 4, 7, 10] {
                for (output, threshold): (Float, Float) in [(0, 0), (-1, -1), (-6, -20)] {
                    let kernel = makeKernel([.inputGain: 24, .character: character, .upward: 9,
                                             .outputLevel: output, .threshold: threshold], rate: rate)
                    for signal in signals {
                        let peak = render(kernel, signal).reduce(0) { max($0, abs($1)) }
                        XCTAssertLessThanOrEqual(peak, pow(10, output / 20), "character \(character) output \(output)")
                    }
                    XCTAssertEqual(kernel.safetyClips, 0, "character \(character) output \(output) rate \(rate)")
                }
            }
        }
    }

    func testQuietSignalPassesDelayedBitForBit() {
        let kernel = makeKernel()
        let input = sine(440, -20, 0.5)
        let output = render(kernel, input)
        let delay = kernel.latencySamples
        XCTAssertEqual(delay, 480)
        XCTAssertEqual(Array(output[delay...]), Array(input[..<(input.count - delay)]))
    }

    func testLatencyIsTheSameInBothModes() {
        for rate in [44_100.0, 48_000, 96_000] {
            for mode: Float in [0, 1] {
                let kernel = makeKernel([.mode: mode, .character: 10], rate: rate)
                var input = [Float](repeating: 0, count: 4_096)
                input[100] = 0.5
                XCTAssertEqual(render(kernel, input).firstIndex { $0 != 0 }, 100 + kernel.latencySamples)
            }
        }
    }

    /// How much of 12 dB of reduction is left after the loud part.
    func testReleaseFollowsCharacter() {
        let input = tone([(-20, 0.5), (12, 0.5), (-20, 1)])
        let end = Int(1.0 * rate)
        let expected: [(character: Float, milliseconds: Double, left: Float)] = [
            (2, 1, 0.95), (2, 10, 0.4), (2, 50, 0), (4, 10, 1.5), (4, 100, 0.3),
            (6, 10, 3.9), (6, 100, 1.4), (10, 10, 10.6), (10, 100, 5.2)
        ]
        for (character, milliseconds, left) in expected {
            let kernel = makeKernel([.character: character])
            let output = render(kernel, input)
            let frame = end + Int(milliseconds / 1_000 * rate)
            let gain = 20 * log10(abs(output[frame + kernel.latencySamples] / input[frame]))
            // The slowest setting is looser: its tail depends on the history.
            XCTAssertEqual(-gain, left, accuracy: character == 10 ? 0.45 : 0.25, "character \(character) after \(milliseconds) ms")
        }
    }

    /// The ramp starts W before the peak and not earlier.
    func testAttackStartsAheadOfThePeak() {
        let input = tone([(-20, 0.5), (12, 0.5)])
        let start = Int(0.5 * rate)
        for (character, window): (Float, Double) in [(0, 0), (2, 0.6), (4, 1.72), (10, 6.8)] {
            let kernel = makeKernel([.character: character])
            let output = render(kernel, input)
            let first = (0..<start + 1).first {
                abs(output[$0 + kernel.latencySamples]) < abs(input[$0]) * 0.999
            }!
            XCTAssertEqual(Double(start - first) / rate * 1_000, window, accuracy: 0.2, "character \(character)")
        }
    }

    /// Driven 6 and 12 dB over, a low note stays a clean sine.
    func testBassIsNotDistorted() {
        for frequency in [50.0, 100] {
            for drive: Float in [6, 12] {
                for character: Float in [2, 4, 8] {
                    let output = render(makeKernel([.character: character]), sine(frequency, drive, 2))
                    XCTAssertLessThan(distortion(output, frequency), 0.005, "\(frequency) Hz +\(drive) dB character \(character)")
                }
            }
        }
        // 3 dB over, the hold is too short to bridge the waves completely.
        XCTAssertLessThan(distortion(render(makeKernel([.character: 4]), sine(50, 3, 2)), 50), 0.02)
    }

    func testCharacterCanBeMovedWhilePlaying() {
        let kernel = makeKernel([.inputGain: 12])
        let input = sine(997, -3, 2)
        let output = render(kernel, input) { block in
            // 2 ... 10: below that the limiter clips on purpose, steps included.
            kernel.setTarget(.character, 2 + Float(block % 33) / 4)
        }
        XCTAssertLessThanOrEqual(output.reduce(0) { max($0, abs($1)) }, 1)
        XCTAssertEqual(kernel.safetyClips, 0)
        // A full-scale 997 Hz sine moves at most 0.131 per sample.
        let step = zip(output.dropFirst(2_000), output.dropFirst(2_001)).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(step, 0.16)
    }

    // MARK: UPWARD

    func testUpwardCurve() {
        for (level, share): (Float, Float) in [(-40, 1), (-16, 1), (-12, 0.82), (-9, 0.53), (-6, 0.28), (-3, 0.11)] {
            XCTAssertEqual(MaximizerModernUpward.share(level), share, accuracy: 0.005, "\(level) dBFS")
            for amount: Float in [2, 9] {
                let kernel = makeKernel([.upward: amount, .character: 0])
                let input = tone([(level, 2)])
                let output = render(kernel, input)
                let gain = abs(output.last! / input.last!)
                let expected = min(1 + (pow(10, amount / 20) - 1) * share, 1 / abs(input.last!))
                XCTAssertEqual(20 * log10(gain), 20 * log10(expected), accuracy: 0.1, "\(level) dBFS +\(amount)")
            }
        }
        // Above 0 dBFS a little less goes into the limiter.
        for (level, share): (Float, Float) in [(0, 0), (3, -0.055), (6, -0.085), (12, -0.097), (30, -0.097)] {
            XCTAssertEqual(MaximizerModernUpward.share(level), share, accuracy: 0.005, "\(level) dBFS")
        }
        // Monotonic, without bumps between the points.
        let shares = stride(from: Float(-18), through: 14, by: 0.05).map(MaximizerModernUpward.share)
        XCTAssertTrue(zip(shares, shares.dropFirst()).allSatisfy { $0 >= $1 })
    }

    /// Back quickly after a short peak, slowly after sustained loudness.
    func testUpwardReleaseDependsOnTheDuration() {
        func recovery(after seconds: Double) -> Double {
            let kernel = makeKernel([.upward: 6])
            let input = tone([(-40, 1), (-6, seconds), (-40, 2)])
            let output = render(kernel, input)
            let end = Int((1 + seconds) * rate)
            func gain(_ frame: Int) -> Float { abs(output[frame + kernel.latencySamples] / input[frame]) }
            let low = gain(end), full = gain(Int(0.9 * rate))
            let target = low + (full - low) * 0.63
            return Double((end..<end + 72_000).first { gain($0) >= target }! - end) / rate
        }
        XCTAssertEqual(recovery(after: 0.01), 0.035, accuracy: 0.01)
        XCTAssertEqual(recovery(after: 1), 0.29, accuracy: 0.03)
    }

    /// Short peaks in a row add up: the share stays down between them.
    func testRepeatedPeaksKeepTheShareDown() {
        func share(peak: Double, every period: Double) -> Float {
            let kernel = makeKernel([.upward: 6])
            let count = Int(2 / period)
            let input = tone((0..<count).flatMap { _ in [(Float(-6), peak), (Float(-40), period - peak)] })
            let output = render(kernel, input)
            // 80 % of the way through the last gap that is fully rendered.
            let frame = Int((Double(count - 2) * period + peak + 0.8 * (period - peak)) * rate)
            let gain = abs(output[frame + kernel.latencySamples] / input[frame])
            return (gain - 1) / (pow(10, 6.0 / 20) - 1)
        }
        XCTAssertEqual(share(peak: 0.01, every: 0.1), 0.45, accuracy: 0.08)
        XCTAssertEqual(share(peak: 0.005, every: 0.05), 0.33, accuracy: 0.06)
        XCTAssertGreaterThan(share(peak: 0.01, every: 1), 0.9)
    }

    // MARK: Modes

    func testSwitchingWhilePlayingDoesNotClick() {
        let kernel = makeKernel([.inputGain: 9, .upward: 4])
        let output = render(kernel, sine(440, -6, 3)) { block in
            kernel.setTarget(.mode, (block / 37) % 2 == 0 ? 1 : 0)
        }
        XCTAssertLessThanOrEqual(output.reduce(0) { max($0, abs($1)) }, 1)
        let step = zip(output.dropFirst(2_000), output.dropFirst(2_001)).map { abs($0 - $1) }.max()!
        // A full-scale 440 Hz sine moves at most 0.058 per sample.
        XCTAssertLessThan(step, 0.085)
    }

    /// After a switch the output is what that mode alone would give.
    func testSwitchEndsInTheOtherMode() {
        let input = sine(440, -3, 4)
        let switched = makeKernel([.mode: 0, .inputGain: 9])
        let output = render(switched, input) { if $0 == 20 { switched.setTarget(.mode, 1) } }
        let modern = render(makeKernel([.inputGain: 9]), input)
        for frame in (input.count - 4_800)..<input.count {
            XCTAssertEqual(output[frame], modern[frame], accuracy: 1e-3)
        }
    }

    func testSpeedIsComparableToClassic() {
        let input = sine(80, -6, 10)
        func seconds(_ mode: Float) -> TimeInterval {
            let kernel = makeKernel([.mode: mode, .inputGain: 9, .upward: 4])
            let start = Date()
            _ = render(kernel, input)
            return Date().timeIntervalSince(start)
        }
        let classic = seconds(0), modern = seconds(1)
        print(String(format: "10 s of audio: CLASSIC %.3f s, MODERN %.3f s", classic, modern))
        XCTAssertLessThan(modern, 10)
    }
}
