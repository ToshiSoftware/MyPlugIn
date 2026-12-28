import AVFoundation
import XCTest
@testable import MyExpander
import MyPlugInCore

final class MyExpanderTests: XCTestCase {
    private let block = 512

    private func makeKernel(_ settings: [ExpanderParameter: Float] = [:], rate: Double = 48_000) -> ExpanderKernel {
        let kernel = ExpanderKernel()
        for (parameter, value) in settings { kernel.setTarget(parameter, value) }
        kernel.prepare(sampleRate: rate, maximumFrames: block)
        return kernel
    }

    private func render(_ kernel: ExpanderKernel, _ left: [Float], _ right: [Float]? = nil) -> ([Float], [Float]) {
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

    private func level(_ decibels: Double) -> Float { Float(pow(10, decibels / 20)) }

    private func sine(_ frequency: Double, _ decibels: Double, seconds: Double, rate: Double = 48_000) -> [Float] {
        (0..<Int(seconds * rate)).map { level(decibels) * Float(sin(2 * .pi * frequency * Double($0) / rate)) }
    }

    private func decibels(_ gain: Float) -> Double { 20 * log10(Double(max(abs(gain), 1e-9))) }

    private func largestStep(_ samples: [Float]) -> Float {
        zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    }

    // MARK: Curve

    /// The settings of the Studio One picture the design started from.
    func testCurve() {
        let curve = ExpanderCurve(threshold: -18, ratio: 5, range: -29.76)
        XCTAssertEqual(curve.output(at: -10), -10)
        XCTAssertEqual(curve.output(at: -18), -18)
        XCTAssertEqual(curve.output(at: -20), -28, accuracy: 1e-9)
        XCTAssertEqual(curve.floorLevel!, -25.44, accuracy: 1e-9)
        XCTAssertEqual(curve.output(at: -25.44), -55.2, accuracy: 1e-9)
        XCTAssertEqual(curve.output(at: -40), -69.76, accuracy: 1e-9)
        XCTAssertNil(ExpanderCurve(threshold: -18, ratio: 1, range: -30).floorLevel)
        let settings = ExpanderCurve.settings(cornerAt: -25.44, output: -55.2, threshold: -18)
        XCTAssertEqual(settings.ratio, 5, accuracy: 1e-9)
        XCTAssertEqual(settings.range, -29.76, accuracy: 1e-9)
    }

    func testKernelFollowsTheCurve() {
        let settings: [ExpanderParameter: Float] = [.threshold: -18, .ratio: 5, .range: -29.76, .hold: 0, .release: 20]
        let curve = ExpanderCurve(threshold: -18, ratio: 5, range: -29.76)
        for input in [-10.0, -20, -23, -30, -50] {
            let kernel = makeKernel(settings)
            _ = render(kernel, sine(1_000, input, seconds: 0.4))
            XCTAssertEqual(Double(kernel.takeReadings().reduction), curve.gain(at: input), accuracy: 0.05, "\(input)")
        }
    }

    // MARK: Times

    /// A step up from silence, then down again.
    func testAttackHoldAndRelease() {
        let settings: [ExpanderParameter: Float] = [.threshold: -40, .ratio: 20, .range: -40, .attack: 5, .hold: 100,
                                                    .release: 50, .lookAhead: 0]
        let quiet = level(-70)
        let loud = level(-6)
        let edge = 12_000
        let input = [Float](repeating: quiet, count: edge) + [Float](repeating: loud, count: 24_000)
            + [Float](repeating: quiet, count: 24_000)
        let output = render(makeKernel(settings), input).0
        let delay = 96
        func gain(_ time: Double, after start: Int) -> Double {
            let frame = start + delay + Int(time * 48_000)
            return decibels(output[frame] / input[frame - delay])
        }
        XCTAssertEqual(gain(-0.001, after: edge), -40, accuracy: 0.05)
        XCTAssertEqual(gain(0.005, after: edge), -40 * exp(-1), accuracy: 0.6)
        XCTAssertEqual(gain(0.1, after: edge), 0)
        // The detector holds the loud peak 10 ms, then HOLD 100 ms.
        let down = edge + 24_000
        XCTAssertEqual(gain(0.108, after: down), 0)
        XCTAssertEqual(gain(0.11 + 0.05, after: down), -40 * (1 - exp(-1)), accuracy: 1)
        XCTAssertEqual(gain(0.45, after: down), -40, accuracy: 0.1)
    }

    func testLookAheadOpensBeforeTheNote() {
        for (lookAhead, lowest, highest) in [(Float(1), -1.0, 0.0), (Float(0), -30.0, -20.0)] {
            let input = [Float](repeating: 0, count: 4_800) + [Float](repeating: 0.5, count: 4_800)
            let output = render(makeKernel([.lookAhead: lookAhead]), input).0
            XCTAssertEqual(output[4_895], 0)
            let head = decibels(output[4_896] / 0.5)
            XCTAssertGreaterThanOrEqual(head, lowest)
            XCTAssertLessThanOrEqual(head, highest)
        }
    }

    /// Bursts around THRESH: with HOLD the gate opens once and stays open.
    func testHoldStopsChatter() {
        var input = [Float]()
        for _ in 0..<20 { input += sine(1_000, -40, seconds: 0.02) + sine(1_000, -60, seconds: 0.03) }
        func lowestAfterOpening(hold: Float) -> Double {
            let output = render(makeKernel([.hold: hold, .release: 5, .range: -40, .ratio: 20]), input).0
            // Late in each quiet part, before LOOK AHEAD opens for the next burst.
            let quiet = (5..<19).map { burst -> Float in
                let start = burst * 2_400 + 96 + 2_100
                return output[start..<(start + 90)].map(abs).max()!
            }
            return decibels(quiet.min()!)
        }
        XCTAssertEqual(lowestAfterOpening(hold: 100), -60, accuracy: 0.5)
        XCTAssertLessThan(lowestAfterOpening(hold: 0), -75)
    }

    func testLowNotesDoNotRippleTheGain() {
        let kernel = makeKernel([.threshold: -20, .ratio: 3, .hold: 0, .release: 5, .attack: 0.1])
        _ = render(kernel, sine(50, -25, seconds: 0.5))
        var gains = [Float]()
        for frame in stride(from: 0, to: 4_800, by: 48) {
            let part = (frame..<(frame + 48)).map { level(-25) * Float(sin(2 * .pi * 50 * Double($0) / 48_000)) }
            _ = render(kernel, part)
            gains.append(kernel.takeReadings().reduction)
        }
        XCTAssertLessThan(gains.max()! - gains.min()!, 0.1)
    }

    // MARK: Channels, latency, switching

    func testBothChannelsGetTheLoudersGain() {
        let loud = sine(1_000, -6, seconds: 0.2)
        let quiet = sine(700, -60, seconds: 0.2)
        let (_, right) = render(makeKernel(), loud, quiet)
        XCTAssertTrue(Array(right[2_000...]) == Array(quiet[(2_000 - 96)..<(quiet.count - 96)]))
    }

    func testLatencyIsTheSameInEveryState() {
        for rate in [44_100.0, 48_000, 96_000] {
            let delay = Int((0.002 * rate).rounded())
            for (lookAhead, bypassed) in [(Float(1), false), (0, false), (1, true)] {
                let kernel = makeKernel([.lookAhead: lookAhead, .range: 0], rate: rate)
                kernel.isBypassed = bypassed
                kernel.reset()
                XCTAssertEqual(kernel.latencySamples, delay)
                var input = [Float](repeating: 0, count: 1_000)
                input[10] = 1
                let output = render(kernel, input).0
                XCTAssertEqual(output.firstIndex { $0 != 0 }, 10 + delay)
                XCTAssertEqual(output[10 + delay], 1)
            }
        }
    }

    func testChangesDoNotClick() {
        let input = sine(200, -30, seconds: 0.3)
        let limit = largestStep(input) * 1.6
        let kernel = makeKernel([.threshold: -20, .attack: 5])
        _ = render(kernel, input)
        for change in 0..<6 {
            switch change {
            case 0: kernel.setTarget(.threshold, -60)
            case 1: kernel.setTarget(.lookAhead, 0)
            case 2: kernel.setTarget(.threshold, -10)
            case 3: kernel.setTarget(.range, -80)
            case 4: kernel.isBypassed = true
            default: kernel.isBypassed = false
            }
            XCTAssertLessThan(largestStep(render(kernel, input).0), limit, "\(change)")
        }
    }

    // MARK: Parameters and unit

    func testParameters() {
        let parameters = ExpanderParameter.allCases
        XCTAssertEqual(parameters.map(\.rawValue), [0, 1, 2, 10, 11, 12, 20])
        XCTAssertEqual(parameters.map(\.identifier),
                       ["threshold", "ratio", "range", "attack", "hold", "release", "look_ahead"])
        for parameter in parameters {
            let value = parameter.defaultValue
            XCTAssertEqual(parameter.clamped(value), value)
            XCTAssertEqual(parameter.value(fromDisplayString: parameter.displayString(for: value)), value)
            XCTAssertEqual(ExpanderTaper.value(parameter, ExpanderTaper.fraction(parameter, value)), value, accuracy: 0.01)
        }
        XCTAssertEqual(ExpanderParameter.ratio.value(fromDisplayString: "8"), 8)
        XCTAssertEqual(ExpanderParameter.ratio.value(fromDisplayString: "1:8"), 8)
    }

    /// Whatever the settings, the lower corner is inside the graph.
    func testLowerCornerCanBeGrabbed() {
        for threshold in [-80.0, -45, 0] {
            for ratio in [1.0, 1.2, 5, 20] {
                for range in [-80.0, -30, 0] {
                    let corner = ExpanderGraph.floorCorner(ExpanderCurve(threshold: threshold, ratio: ratio, range: range))
                    XCTAssertTrue((ExpanderGraph.lowest...0).contains(corner.level), "\(threshold) \(ratio) \(range)")
                    XCTAssertTrue((ExpanderGraph.lowest...0).contains(corner.output), "\(threshold) \(ratio) \(range)")
                }
            }
        }
    }

    func testUnitStateLatencyAndEditor() throws {
        let unit = try MyExpanderAudioUnit(componentDescription: MyExpanderAudioUnit.componentDescription)
        XCTAssertEqual(unit.parameterTree?.allParameters.map(\.identifier), ExpanderParameter.allCases.map(\.identifier))
        unit.parameterTree?.parameter(withAddress: ExpanderParameter.range.address)?.value = -60
        let restored = try MyExpanderAudioUnit(componentDescription: MyExpanderAudioUnit.componentDescription)
        restored.fullState = unit.fullState
        XCTAssertEqual(restored.expanderKernel.target(.range), -60)
        try unit.allocateRenderResources()
        XCTAssertEqual(unit.latency, 0.002, accuracy: 1e-9)
        unit.deallocateRenderResources()
        XCTAssertEqual(unit.makeEditorViewController().view.frame.size, MyExpanderAudioUnit.editorSize)
    }
}
