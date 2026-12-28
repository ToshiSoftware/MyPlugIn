import Accelerate
import AVFoundation
import XCTest
@testable import MyOverDrive
import MyPlugInCore

final class MyOverDriveTests: XCTestCase {
    private let block = 512
    private let latency = OverDriveOversampler.latency

    private func makeKernel(_ settings: [OverDriveParameter: Float] = [:], rate: Double = 48_000) -> OverDriveKernel {
        let kernel = OverDriveKernel()
        for (parameter, value) in settings { kernel.setTarget(parameter, value) }
        kernel.prepare(sampleRate: rate, maximumFrames: block)
        return kernel
    }

    private func render(_ kernel: OverDriveKernel, _ left: [Float], _ right: [Float]? = nil) -> ([Float], [Float]) {
        var outLeft = left
        var outRight = right ?? left
        let inRight = right ?? left
        for start in stride(from: 0, to: left.count, by: block) {
            let count = min(block, left.count - start)
            left.withUnsafeBufferPointer { l in inRight.withUnsafeBufferPointer { r in
                outLeft.withUnsafeMutableBufferPointer { ol in outRight.withUnsafeMutableBufferPointer { or in
                    kernel.process(inputLeft: l.baseAddress! + start,
                                   inputRight: (right == nil ? l : r).baseAddress! + start,
                                   outputLeft: ol.baseAddress! + start,
                                   outputRight: right == nil ? nil : or.baseAddress! + start, frameCount: count)
                } }
            } }
        }
        return (outLeft, outRight)
    }

    private func sine(_ frequency: Double, _ amplitude: Double, count: Int, rate: Double = 48_000) -> [Float] {
        (0..<count).map { Float(amplitude * sin(2 * .pi * frequency * Double($0) / rate)) }
    }

    private func largestStep(_ samples: [Float]) -> Float {
        zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    }

    private let size = 16_384

    /// Magnitudes of the last `size` samples, which hold whole cycles.
    private func spectrum(_ samples: [Float]) -> [Float] {
        let log2n = vDSP_Length(14)
        let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        var real = Array(samples.suffix(size))
        var imaginary = [Float](repeating: 0, count: size)
        return real.withUnsafeMutableBufferPointer { re in
            imaginary.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                return (0..<(size / 2)).map { hypot(re[$0], im[$0]) }
            }
        }
    }

    private func frequency(bin: Int) -> Double { Double(bin) * 48_000 / Double(size) }

    // MARK: Shaper

    func testShaper() {
        for softness: Float in [0, 0.01, 0.5, 1] {
            for asymmetry: Float in [0, 1] {
                let shaper = OverDriveShaper(ceiling: 0.25, softness: softness, asymmetry: asymmetry)
                let inputs = (0...4_000).map { Float($0 - 2_000) / 500 }
                let outputs = inputs.map { shaper($0) }
                XCTAssertLessThanOrEqual(outputs.max()!, 0.25)
                XCTAssertGreaterThanOrEqual(outputs.min()!, asymmetry == 0 ? -0.25 : -0.0751)
                XCTAssertTrue(zip(outputs, outputs.dropFirst()).allSatisfy { $0 <= $1 })
                XCTAssertEqual(shaper(0.25 * (1 - softness) * 0.99), 0.25 * (1 - softness) * 0.99)
                XCTAssertEqual(shaper(0.001), 0.001, accuracy: 1e-6)
            }
        }
        XCTAssertEqual(OverDriveShaper(ceiling: 0.25, softness: 0, asymmetry: 0)(0.26), 0.25)
    }

    func testQuantizerSteps() {
        for (bits, levels) in [(2, 3), (4, 15), (8, 255)] {
            let quantizer = OverDriveQuantizer(bits: bits)
            let outputs = Set((-2_000...2_000).map { quantizer(Float($0) / 2_000 * 0.25, ceiling: 0.25) })
            XCTAssertEqual(outputs.count, levels)
            XCTAssertEqual(outputs.max()!, 0.25)
            XCTAssertEqual(quantizer(0, ceiling: 0.25), 0)
        }
    }

    // MARK: Oversampling

    /// Unclipped, the 4x path is the input delayed: flat, and in phase with
    /// the dry sound, so MIX 50 % loses nothing.
    func testUnclippedSoundIsTheDelayedInput() {
        for frequency in [100.0, 1_000, 10_000, 18_000] {
            let input = sine(frequency, 0.1, count: 4_800)
            for mix: Float in [50, 100] {
                let output = render(makeKernel([.gain: 0, .threshold: 0, .softness: 0, .mix: mix]), input).0
                for frame in 1_000..<4_800 {
                    XCTAssertEqual(output[frame], input[frame - latency], accuracy: 1e-4)
                }
            }
        }
    }

    /// Hard clipping: folded harmonics below 20 kHz, relative to the
    /// fundamental, near what the design calculated for 4x.
    func testAliasing() {
        for (bin, over, expected) in [(341, 24.0, -66.0), (1_707, 12.0, -54.0)] {
            let input = sine(frequency(bin: bin), 1, count: size + 4_096)
            let output = render(makeKernel([.gain: Float(over), .threshold: 0, .softness: 0]), input).0
            let magnitudes = spectrum(output)
            let top = Int(20_000 / 48_000 * Double(size))
            let worst = (1..<top).filter { $0 % bin != 0 }.map { magnitudes[$0] }.max()!
            let relative = 20 * log10(Double(worst / magnitudes[bin]))
            print("aliasing \(Int(frequency(bin: bin))) Hz +\(over) dB: \(relative) dB")
            XCTAssertLessThan(relative, expected + 3)
        }
    }

    func testAsymmetryAddsEvenHarmonicsAndNoDC() {
        let bin = 341
        let input = sine(frequency(bin: bin), 0.5, count: size + 24_000)
        func harmonic(_ asymmetry: Float) -> (second: Double, dc: Double) {
            let magnitudes = spectrum(render(makeKernel([.asymmetry: asymmetry]), input).0)
            return (20 * log10(Double(magnitudes[2 * bin] / magnitudes[bin])),
                    20 * log10(Double(magnitudes[0] / magnitudes[bin])))
        }
        XCTAssertLessThan(harmonic(0).second, -90)
        XCTAssertGreaterThan(harmonic(60).second, -30)
        XCTAssertLessThan(harmonic(60).dc, -50)
    }

    // MARK: Crush

    func testCrushHoldsAndRounds() {
        let input = sine(200, 0.9, count: 9_600)
        let output = render(makeKernel([.crushOn: 1, .crushBits: 4, .crushRate: 6_000]), input).0
        let ceiling = Float(pow(10, -12.0 / 20))
        let part = Array(output[1_000...])
        XCTAssertLessThanOrEqual(Set(part.map { ($0 / ceiling * 7).rounded() }).count, 15)
        for value in part { XCTAssertEqual(value / ceiling * 7, (value / ceiling * 7).rounded(), accuracy: 1e-3) }
        // 48 kHz / 6 kHz: changes only every 8 samples.
        let changes = part.indices.dropFirst().filter { part[$0] != part[$0 - 1] }
        XCTAssertFalse(changes.isEmpty)
        XCTAssertEqual(Set(changes.map { $0 % 8 }).count, 1)
        XCTAssertTrue(render(makeKernel([.crushOn: 1, .crushBits: 2]), [Float](repeating: 0, count: 2_000)).0
            .allSatisfy { $0 == 0 })
    }

    // MARK: Filters, mix, level

    func testFilters() {
        func gain(_ frequency: Double, _ settings: [OverDriveParameter: Float]) -> Double {
            let input = sine(frequency, 0.05, count: 24_000)
            var all: [OverDriveParameter: Float] = [.gain: 0, .threshold: 0, .softness: 0]
            all.merge(settings) { $1 }
            let output = render(makeKernel(all), input).0.suffix(12_000)
            let square = output.reduce(0.0) { $0 + Double($1 * $1) } / 12_000
            return 20 * log10((2 * square).squareRoot() / 0.05)
        }
        XCTAssertEqual(gain(200, [.lowCut: 200]), -3, accuracy: 0.3)
        XCTAssertEqual(gain(5_000, [.lowCut: 200]), 0, accuracy: 0.2)
        XCTAssertEqual(gain(4_000, [.tone: 4_000]), -3, accuracy: 0.1)
        XCTAssertLessThan(gain(12_000, [.tone: 4_000]), -18)
        XCTAssertEqual(gain(1_000, [.level: -6]), -6, accuracy: 0.05)
    }

    func testMixZeroAndBypassAreTheDelayedInput() {
        let input = sine(997, 0.8, count: 4_000)
        let expected = [Float](repeating: 0, count: latency) + input.dropLast(latency)
        XCTAssertTrue(render(makeKernel([.mix: 0, .gain: 30, .crushOn: 1]), input).0 == expected)
        let kernel = makeKernel([.gain: 30])
        kernel.isBypassed = true
        kernel.reset()
        XCTAssertTrue(render(kernel, input).0 == expected)
    }

    func testChannelsAreIndependentAndMonoMatches() {
        let left = sine(300, 0.7, count: 6_000)
        let right = sine(1_100, 0.4, count: 6_000)
        let settings: [OverDriveParameter: Float] = [.asymmetry: 40, .crushOn: 1, .tone: 6_000, .lowCut: 90]
        let stereo = render(makeKernel(settings), left, right)
        XCTAssertTrue(stereo.0 == render(makeKernel(settings), left).0)
        XCTAssertTrue(stereo.1 == render(makeKernel(settings), right).0)
    }

    func testChangesDoNotClick() {
        let input = sine(100, 0.2, count: 9_600)
        let kernel = makeKernel([.gain: 0, .threshold: -12])
        let limit: Float = 0.02
        _ = render(kernel, input)
        let changes: [(OverDriveParameter, Float)] = [
            (.gain, 12), (.threshold, -18), (.softness, 0), (.asymmetry, 80), (.asymmetry, 0), (.lowCut, 300),
            (.lowCut, 20), (.tone, 1_000), (.tone, 20_000), (.level, 3), (.mix, 0), (.mix, 100)
        ]
        for (parameter, value) in changes {
            kernel.setTarget(parameter, value)
            XCTAssertLessThan(largestStep(render(kernel, input).0), limit, "\(parameter) \(value)")
        }
        for bypassed in [true, false] {
            kernel.isBypassed = bypassed
            XCTAssertLessThan(largestStep(render(kernel, input).0), limit)
        }
    }

    func testOtherSampleRates() {
        for rate in [44_100.0, 96_000] {
            let input = sine(1_000, 0.5, count: 9_600, rate: rate)
            let output = render(makeKernel([.crushOn: 1, .tone: 19_000, .asymmetry: 50], rate: rate), input).0
            XCTAssertTrue(output.allSatisfy { $0.isFinite && abs($0) < 0.5 })
            XCTAssertGreaterThan(output.map(abs).max()!, 0.1)
        }
    }

    // MARK: Picture

    func testPictureUsesTheSettings() {
        func graph(bits: Int?, rate: Double?) -> OverDriveGraph {
            OverDriveGraph(drive: 3, softness: 0, asymmetry: 0, bits: bits, rate: rate, gain: 0,
                           onBegin: {}, onChange: { _ in }, onEnd: {}, onReset: {})
        }
        XCTAssertEqual(graph(bits: nil, rate: nil).output(at: 0.001), 1)
        XCTAssertEqual(graph(bits: nil, rate: nil).sine(at: 0.001), 3, accuracy: 1e-9)
        let held = graph(bits: nil, rate: 2_000)
        XCTAssertEqual(held.output(at: 0.0004), 0)
        XCTAssertEqual(Set((0..<400).map { graph(bits: 2, rate: nil).output(at: Double($0) / 100_000) }), [-1, 0, 1])
    }

    // MARK: Parameters and unit

    func testParameters() {
        let parameters = OverDriveParameter.allCases
        XCTAssertEqual(parameters.map(\.rawValue), [0, 1, 2, 3, 10, 11, 12, 20, 21, 30, 31])
        XCTAssertEqual(parameters.map(\.identifier), ["gain", "threshold", "softness", "asymmetry", "crush_on", "crush_bits",
                                                      "crush_rate", "low_cut", "tone", "level", "mix"])
        for parameter in parameters {
            let value = parameter.defaultValue
            XCTAssertEqual(parameter.clamped(value), value)
            XCTAssertEqual(parameter.value(fromDisplayString: parameter.displayString(for: value)), value, "\(parameter)")
            XCTAssertEqual(OverDriveTaper.value(parameter, OverDriveTaper.fraction(parameter, value)), value, accuracy: 0.01)
        }
        XCTAssertEqual(OverDriveParameter.crushRate.value(fromDisplayString: "8"), 8_000)
        XCTAssertEqual(OverDriveParameter.lowCut.value(fromDisplayString: "80"), 80)
        XCTAssertEqual(OverDriveParameter.softness.displayString(for: 0), "HARD")
    }

    func testUnitStateLatencyAndEditor() throws {
        let unit = try MyOverDriveAudioUnit(componentDescription: MyOverDriveAudioUnit.componentDescription)
        XCTAssertEqual(unit.parameterTree?.allParameters.map(\.identifier), OverDriveParameter.allCases.map(\.identifier))
        unit.parameterTree?.parameter(withAddress: OverDriveParameter.crushBits.address)?.value = 5
        let restored = try MyOverDriveAudioUnit(componentDescription: MyOverDriveAudioUnit.componentDescription)
        restored.fullState = unit.fullState
        XCTAssertEqual(restored.overDriveKernel.target(.crushBits), 5)
        try unit.allocateRenderResources()
        XCTAssertEqual(unit.latency, 37.0 / 48_000, accuracy: 1e-9)
        unit.deallocateRenderResources()
        XCTAssertEqual(unit.makeEditorViewController().view.frame.size, MyOverDriveAudioUnit.editorSize)
    }
}
