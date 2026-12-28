import Accelerate
import AVFoundation
import XCTest
@testable import MyAmbient
import MyPlugInCore

final class MyAmbientTests: XCTestCase {
    private let block = 512

    private func makeKernel(_ settings: [AmbientParameter: Float] = [:], rate: Double = 48_000) -> AmbientKernel {
        let kernel = AmbientKernel()
        for (parameter, value) in settings { kernel.setTarget(parameter, value) }
        kernel.prepare(sampleRate: rate, maximumFrames: block)
        return kernel
    }

    /// `right` nil renders mono. In place, as a host does.
    private func render(_ kernel: AmbientKernel, _ left: [Float], _ right: [Float]? = nil, block: Int = 512,
                        before: (Int) -> Void = { _ in }) -> (left: [Float], right: [Float]) {
        var outLeft = left
        var outRight = right ?? left
        for start in stride(from: 0, to: left.count, by: block) {
            before(start)
            let count = min(block, left.count - start)
            outLeft.withUnsafeMutableBufferPointer { l in outRight.withUnsafeMutableBufferPointer { r in
                let l = l.baseAddress! + start, r = r.baseAddress! + start
                kernel.process(inputLeft: l, inputRight: right == nil ? l : r,
                               outputLeft: l, outputRight: right == nil ? nil : r, frameCount: count)
            } }
        }
        return (outLeft, outRight)
    }

    private func impulse(_ seconds: Double, rate: Double = 48_000) -> [Float] {
        [1] + [Float](repeating: 0, count: Int(seconds * rate) - 1)
    }

    private func noise(_ seconds: Double, amplitude: Float = 0.3) -> [Float] {
        var state: UInt32 = 9
        return (0..<Int(seconds * 48_000)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return amplitude * Float(Int32(bitPattern: state)) / Float(Int32.max)
        }
    }

    private func energy(_ samples: ArraySlice<Float>) -> Double { samples.reduce(0) { $0 + Double($1 * $1) } }
    private func energy(_ samples: [Float]) -> Double { energy(samples[...]) }

    /// Magnitude squared at 65,536 frequencies up to the sample rate.
    private func spectrum(_ samples: [Float]) -> [Float] {
        let size = 65_536
        let real = Array(samples.prefix(size)) + [Float](repeating: 0, count: max(0, size - samples.count))
        let zeros = [Float](repeating: 0, count: size)
        var outReal = zeros, outImaginary = zeros
        let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD)!
        vDSP_DFT_Execute(setup, real, zeros, &outReal, &outImaginary)
        vDSP_DFT_DestroySetup(setup)
        return vDSP.add(vDSP.square(outReal), vDSP.square(outImaginary))
    }

    private func power(_ samples: [Float], _ frequency: Double) -> Double {
        Double(spectrum(samples)[Int(frequency / 48_000 * 65_536)])
    }

    /// Mean gain in dB over 200 Hz to 6 kHz, equal steps of pitch.
    private func loudness(_ response: [Float], rate: Double = 48_000) -> Double {
        let powers = spectrum(response)
        var sum = 0.0, weights = 0.0
        for bin in Int(200 / rate * 65_536)...Int(6_000 / rate * 65_536) {
            sum += Double(powers[bin]) / Double(bin)
            weights += 1 / Double(bin)
        }
        return 10 * log10(sum / weights)
    }

    private let types = AmbientType.allCases.map { Float($0.rawValue) }

    // MARK: Dry sound

    func testRoomOffAndBypassPassTheInput() {
        let input = noise(0.2), other = noise(0.2, amplitude: 0.1)
        let off = render(makeKernel([.room: -40]), input, other)
        XCTAssertEqual(off.left, input)
        XCTAssertEqual(off.right, other)
        let kernel = makeKernel()
        kernel.isBypassed = true
        kernel.reset()
        let bypassed = render(kernel, input, other)
        XCTAssertEqual(bypassed.left, input)
        XCTAssertEqual(bypassed.right, other)
    }

    /// ROOM adds to the dry sound, whose level and timing stay.
    func testDrySoundIsUntouched() {
        for type in types {
            for size in [Float(0), 100] {
                let output = render(makeKernel([.type: type, .size: size, .mic: 100, .room: 0]), impulse(0.1), impulse(0.1))
                XCTAssertEqual(output.left[0], 1)
                XCTAssertEqual(output.left[1..<144].map(abs).max(), 0, "nothing within 3 ms")
                XCTAssertGreaterThan(energy(output.left[144...]), 0.01)
            }
        }
    }

    // MARK: Room

    /// The first arrivals are the graph's reflections (before the diffusers'
    /// and filters' spread: at their times, nothing earlier).
    func testReflectionsMatchTheGraph() {
        for type in types {
            let kernel = makeKernel([.type: type, .size: 100, .roomOnly: 1, .room: 0, .lowCut: 20])
            let output = render(kernel, impulse(0.1), impulse(0.1))
            let room = AmbientRoom(AmbientKernel.settings(kernel.target), sampleRate: 48_000)
            for (side, samples) in [output.left, output.right].enumerated() {
                let first = (0..<room.character.taps).map { room.tap(side: side, $0) }.min { $0.time < $1.time }!
                let begins = samples.firstIndex { abs($0) > 1e-7 }!
                XCTAssertEqual(Double(begins) / 48_000, first.time, accuracy: 0.0001)
                // Two diffusers of gain 0.5 pass a quarter at once, through the wall's filter.
                XCTAssertEqual(Double(samples[begins]), first.gain * 0.25 * room.coefficient(band: 0), accuracy: 1e-4)
            }
        }
    }

    /// Same loudness for every room (200 Hz to 6 kHz), at ROOM's level.
    func testLoudnessStaysTheSame() {
        var lowest = 100.0, highest = -100.0
        for type in types {
            for (size, mic, decay, tone) in [(Float(0), Float(0), Float(100), Float(0)), (40, 30, 100, 0), (100, 100, 100, 0),
                                             (100, 0, 200, 50), (0, 100, 50, -50)] {
                let kernel = makeKernel([.type: type, .size: size, .mic: mic, .decay: decay, .tone: tone,
                                         .roomOnly: 1, .room: -10, .lowCut: 20])
                let output = render(kernel, impulse(1.5), impulse(1.5))
                let decibels = 10 * log10((pow(10, loudness(output.left) / 10) + pow(10, loudness(output.right) / 10)) / 2)
                print(String(format: "loudness type %.0f size %.0f mic %.0f: %.2f dB", type, size, mic, decibels))
                lowest = min(lowest, decibels)
                highest = max(highest, decibels)
            }
        }
        XCTAssertEqual(lowest, -10, accuracy: 1.5)
        XCTAssertEqual(highest, -10, accuracy: 1.5)
    }

    /// Falls 60 dB in the time the editor shows (octave around 500 Hz).
    func testTailLength() {
        for type in types {
            for size in [Float(0), 40, 100] {
                let kernel = makeKernel([.type: type, .size: size, .mic: 100, .roomOnly: 1, .room: 0])
                let room = AmbientRoom(AmbientKernel.settings(kernel.target), sampleRate: 48_000)
                let output = render(kernel, impulse(room.reverbTime * 2 + 0.2), impulse(room.reverbTime * 2 + 0.2)).left
                // Band-pass: a resonator, twice.
                var band = output.map(Double.init)
                for _ in 0..<2 {
                    let g = tan(Double.pi * 500 / 48_000), k = 1.4, a = 1 / (1 + g * (g + k))
                    var s1 = 0.0, s2 = 0.0
                    band = band.map { x in
                        let v1 = a * (s1 + g * (x - s2)), v2 = s2 + g * v1
                        s1 = 2 * v1 - s1
                        s2 = 2 * v2 - s2
                        return v1
                    }
                }
                var left = 0.0
                var decay = [Double](repeating: 0, count: band.count)
                for index in band.indices.reversed() {
                    left += band[index] * band[index]
                    decay[index] = left
                }
                let begin = Int(room.last * 48_000)
                func reaches(_ decibels: Double) -> Int { decay[begin...].firstIndex { $0 < decay[begin] * pow(10, decibels / 10) }! }
                let measured = Double(reaches(-35) - reaches(-5)) / 48_000 * 2
                print(String(format: "tail type %.0f size %.0f: %.3f s, shown %.3f s", type, size, measured, room.reverbTime))
                XCTAssertEqual(measured, room.reverbTime, accuracy: room.reverbTime * 0.25)
            }
        }
    }

    /// The strongest repeat of the whole output against the dry sound.
    func testNoStrongRepeats() {
        var worst = -100.0
        for type in types {
            for size in [Float(0), 20, 40, 60, 80, 100] {
                let output = render(makeKernel([.type: type, .size: size]), impulse(0.5), impulse(0.5))
                let mono = zip(output.left, output.right).map { ($0 + $1) / 2 }
                for samples in [output.left, output.right, mono] {
                    let total = energy(samples)
                    var correlations = [Float](repeating: 0, count: 4_800)
                    let padded = Array(samples.prefix(9_600)) + [Float](repeating: 0, count: 4_800)
                    vDSP_conv(padded, 1, padded, 1, &correlations, 1, 4_800, 9_600)
                    let strongest = Double(correlations[24...].map(abs).max()!)
                    worst = max(worst, 20 * log10(strongest / total))
                }
            }
        }
        print(String(format: "strongest repeat: %.1f dB", worst))
        XCTAssertLessThan(worst, -22)
    }

    func testSidesAndWidth() {
        let input = impulse(0.3), silence = [Float](repeating: 0, count: input.count)
        let panned = render(makeKernel([.roomOnly: 1]), input, silence)
        let early = 240..<960
        XCTAssertGreaterThan(energy(panned.left[early]), 2 * energy(panned.right[early]))
        XCTAssertGreaterThan(energy(panned.right), 0.1 * energy(panned.left), "the other side is not dead")
        let narrow = render(makeKernel([.roomOnly: 1, .width: 0]), input, silence)
        XCTAssertEqual(narrow.left, narrow.right)
        let wide = render(makeKernel([.roomOnly: 1]), input, input)
        XCTAssertNotEqual(wide.left, wide.right)
        XCTAssertEqual(energy(wide.left) / energy(wide.right), 1, accuracy: 0.3)
    }

    func testLowCut() {
        func level(_ cut: Float, _ frequency: Double) -> Double {
            10 * log10(power(render(makeKernel([.roomOnly: 1, .lowCut: cut]), impulse(1)).left, frequency))
        }
        XCTAssertEqual(level(200, 50) - level(20, 50), -24, accuracy: 1)
        XCTAssertEqual(level(200, 2_000) - level(20, 2_000), 0, accuracy: 0.1)
    }

    // MARK: Changes

    func testChangesDoNotClick() {
        let sine: [Float] = (0..<48_000).map { (index: Int) -> Float in 0.5 * Float(sin(Double(index) * 2 * Double.pi * 220 / 48_000)) }
        /// The sharpest bend: a click stands out, a change of level does not.
        func bend(_ samples: ArraySlice<Float>) -> Float {
            let samples = Array(samples)
            return (2..<samples.count).map { abs(samples[$0] - 2 * samples[$0 - 1] + samples[$0 - 2]) }.max()!
        }
        func check(_ output: [Float], at change: Int, _ name: String) {
            let around = max(bend(output[(change - 4_800)..<(change - 10)]), bend(output[(change + 9_600)..<(change + 11_500)]),
                             bend(sine[0..<4_800]))
            XCTAssertLessThan(bend(output[(change - 10)..<(change + 9_600)]), around + 0.0012, name)
        }
        for (parameter, value) in [(AmbientParameter.type, Float(3)), (.size, 100), (.size, 0), (.mic, 100), (.decay, 200),
                                   (.tone, 100), (.lowCut, 500), (.width, 0), (.room, -40), (.roomOnly, 1)] {
            let kernel = makeKernel([.room: -3])
            let output = render(kernel, sine, sine) { if $0 == 24_064 { kernel.setTarget(parameter, value) } }
            check(output.left, at: 24_064, "\(parameter)")
        }
        let kernel = makeKernel([.room: -3])
        let output = render(kernel, sine, sine) {
            if $0 == 24_064 { kernel.isBypassed = true }
            if $0 == 36_352 { kernel.isBypassed = false }
        }
        check(output.left, at: 24_064, "bypass on")
        check(output.left, at: 36_352, "bypass off")
        XCTAssertEqual(output.left[30_000..<36_000], sine[30_000..<36_000])
    }

    /// Dragging SIZE keeps the tail ringing (the crossfades cost a little).
    func testTailSurvivesDragging() {
        let input = noise(2)
        func late(_ drags: Bool) -> Double {
            let kernel = makeKernel([.type: 3, .roomOnly: 1])
            let output = render(kernel, input, input) { start in
                if drags { kernel.setTarget(.size, 40 + 20 * Float(sin(Double(start) / 9_600))) }
            }
            return energy(output.left[48_000...])
        }
        XCTAssertEqual(10 * log10(late(true) / late(false)), 0, accuracy: 3)
    }

    func testSilenceAfterTheTail() {
        for type in types {
            let kernel = makeKernel([.type: type, .size: 100, .decay: 200])
            let output = render(kernel, noise(0.1) + [Float](repeating: 0, count: Int(48_000 * (kernel.tailTime * 2 + 0.3))))
            XCTAssertTrue(output.left.suffix(4_800).allSatisfy { $0 == 0 })
            XCTAssertTrue(output.left.allSatisfy { $0.isFinite })
        }
        // And it wakes up the same as new.
        let kernel = makeKernel()
        _ = render(kernel, noise(0.1) + [Float](repeating: 0, count: 48_000 * 2))
        let again = render(kernel, impulse(0.3)).left, fresh = render(makeKernel(), impulse(0.3)).left
        XCTAssertLessThan(zip(again, fresh).map { abs($0 - $1) }.max()!, 1e-6)
    }

    func testBlockSizesAndRates() {
        let input = noise(0.3)
        let whole = render(makeKernel(), input, input).left
        for size in [1, 7, 64, 333] {
            let pieces = render(makeKernel(), input, input, block: size).left
            XCTAssertLessThan(zip(whole, pieces).map { abs($0 - $1) }.max()!, 1e-5, "\(size)")
        }
        for rate in [44_100.0, 88_200, 96_000, 192_000] {
            let output = render(makeKernel([.size: 0, .mic: 100, .room: 0], rate: rate), impulse(0.5, rate: rate)).left
            XCTAssertEqual(output[1..<Int(0.003 * rate)].map(abs).max(), 0)
            var wet = output
            wet[0] = 0
            XCTAssertEqual(loudness(wet, rate: rate), 0, accuracy: 1.5, "\(rate)")
        }
        let mono = render(makeKernel(), input).left
        XCTAssertLessThan(zip(whole, mono).map { abs($0 - $1) }.max()!, 1e-6)
    }

    func testSpeed() {
        let input = noise(10)
        let kernel = makeKernel([.type: 3])
        let start = Date()
        _ = render(kernel, input, input)
        print(String(format: "CPU %.2f %% of a core", Date().timeIntervalSince(start) * 10))
    }

    // MARK: Unit

    func testParameterStringsAndTapers() {
        for parameter in AmbientParameter.allCases {
            for fraction in stride(from: 0.0, through: 1.0, by: 0.1) {
                let value = AmbientTaper.value(parameter, fraction)
                let parsed = parameter.value(fromDisplayString: parameter.displayString(for: value))
                XCTAssertEqual(parsed!, value, accuracy: 0.51, "\(parameter)")
                let again = AmbientTaper.value(parameter, AmbientTaper.fraction(parameter, value))
                XCTAssertEqual(again, value, accuracy: 0.01)
            }
        }
        XCTAssertEqual(Set(AmbientParameter.allCases.map(\.identifier)).count, AmbientParameter.allCases.count)
    }

    func testUnitStateAndEditor() throws {
        let unit = try MyAmbientAudioUnit(componentDescription: MyAmbientAudioUnit.componentDescription)
        let tree = try XCTUnwrap(unit.parameterTree)
        XCTAssertEqual(tree.allParameters.map(\.identifier), AmbientParameter.allCases.map(\.identifier))
        XCTAssertEqual(unit.latency, 0)
        for parameter in AmbientParameter.allCases {
            tree.parameter(withAddress: parameter.address)?.value = AmbientTaper.value(parameter, 0.7)
        }
        let state = unit.fullState
        let restored = try MyAmbientAudioUnit(componentDescription: MyAmbientAudioUnit.componentDescription)
        restored.fullState = state
        for parameter in AmbientParameter.allCases {
            XCTAssertEqual(restored.parameterTree?.parameter(withAddress: parameter.address)?.value,
                           tree.parameter(withAddress: parameter.address)?.value)
        }
        XCTAssertEqual(unit.makeEditorViewController().view.frame.size, MyAmbientAudioUnit.editorSize)
    }
}
