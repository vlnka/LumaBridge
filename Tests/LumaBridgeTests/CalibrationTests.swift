import Foundation
import XCTest
@testable import LumaBridge

final class CalibrationTests: XCTestCase {
    func testLegacyCurveRoundTripsAsPointsOnly() throws {
        let legacy = Data(#"{"points":[{"x":0,"y":-0.85},{"x":0.125,"y":0.2},{"x":1,"y":1}]}"#.utf8)
        let decoder = JSONDecoder()
        let curve = try decoder.decode(CalibrationCurve.self, from: legacy)
        XCTAssertEqual(curve.evaluate(at: 0.125), 0.2)

        let data = try JSONEncoder().encode(curve)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [[String: Double]]])
        XCTAssertEqual(object, ["points": [["x": 0, "y": -0.85], ["x": 0.125, "y": 0.2], ["x": 1, "y": 1]]])
        let restored = try decoder.decode(CalibrationCurve.self, from: data)
        XCTAssertEqual(restored.evaluate(at: 0.4), curve.evaluate(at: 0.4))
    }

    func testDecoderRejectsInvalidKnotsInsteadOfRepairingThem() {
        let invalid = [
            "[]",
            #"[{"x":0,"y":0}]"#,
            #"[{"x":0.1,"y":0},{"x":1,"y":1}]"#,
            #"[{"x":0,"y":0},{"x":0.9,"y":1}]"#,
            #"[{"x":0,"y":0},{"x":0,"y":0.5},{"x":1,"y":1}]"#,
            #"[{"x":0,"y":0},{"x":0.75,"y":0.2},{"x":0.5,"y":0.3},{"x":1,"y":1}]"#,
            #"[{"x":0,"y":0.6},{"x":1,"y":0.5}]"#,
            #"[{"x":0,"y":-0.86},{"x":1,"y":1}]"#,
            #"[{"x":0,"y":0},{"x":1,"y":1.01}]"#,
            #"[{"x":0,"y":0},{"x":"nan","y":0.5},{"x":1,"y":1}]"#,
            #"[{"x":0,"y":"nan"},{"x":1,"y":1}]"#
        ]
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        for knots in invalid {
            let data = Data("{\"points\":\(knots)}".utf8)
            XCTAssertThrowsError(try decoder.decode(CalibrationCurve.self, from: data), knots) { error in
                guard case DecodingError.dataCorrupted = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testCubicInterpolationAndPlateauInversion() {
        let curve = CalibrationCurve(points: [
            .init(x: 0, y: 0), .init(x: 0.25, y: 0), .init(x: 0.5, y: 0.8),
            .init(x: 0.75, y: 0.8), .init(x: 1, y: 1)
        ])
        XCTAssertEqual(curve.evaluate(at: 0.3125), 0.125, accuracy: 1e-12)
        XCTAssertEqual(curve.evaluate(at: 0.625), 0.8)
        XCTAssertEqual(curve.invert(targetY: 0.8), 0.5)
        XCTAssertEqual(curve.invert(targetY: 0.125), 0.3125, accuracy: 1e-8)
        XCTAssertEqual(curve.invert(targetY: -1), 0)
        XCTAssertEqual(curve.invert(targetY: 2), 1)

        var previous = 0.0
        for i in 1...128 {
            let output = curve.evaluate(at: Double(i) / 128)
            XCTAssertGreaterThanOrEqual(output, previous)
            previous = output
        }
    }

    func testEvaluationDoesNotDipBeforeAPlateau() {
        let curve = CalibrationCurve(points: [
            .init(x: 0, y: 0), .init(x: 0.5, y: 0.5), .init(x: 1, y: 0.5)
        ])
        let x = 0.4999999999
        XCTAssertLessThanOrEqual(curve.evaluate(at: x), curve.evaluate(at: x.nextUp))
        XCTAssertEqual(curve.invert(targetY: 0.5), 1)
    }

    func testInversionResolvesTinyTargetsAtAFlatEndpoint() {
        let curve = CalibrationCurve(points: [
            .init(x: 0, y: 0), .init(x: 0.5, y: 0.25), .init(x: 1, y: 1)
        ])
        let x = 5e-21
        let t = 2 * x
        XCTAssertEqual(curve.invert(targetY: t * t * (0.375 - 0.125 * t)) / x, 1, accuracy: 2e-15)
        let smallest = Double.leastNonzeroMagnitude
        let expected = 0.5 * smallest.squareRoot() / (0.375 as Double).squareRoot()
        XCTAssertEqual(curve.invert(targetY: smallest) / expected, 1, accuracy: 2e-15)
    }

    func testInversionPreservesSmallTangentDeficitsNearTheMidpoint() {
        let smallest = Double.leastNonzeroMagnitude
        // Independent high-precision PCHIP roots; a tangent differs from 3 by about 3e-16.
        for (lower, upper, target, expected) in [
            (0.0, 0x1p-60, (0x1p-61 as Double).nextUp, 0.50000258866768443),
            (smallest, 5 * smallest, 3 * smallest, 0.49999781663403253)
        ] {
            let curve = CalibrationCurve(points: [
                .init(x: 0, y: -0.5), .init(x: smallest, y: lower),
                .init(x: 1.0.nextDown, y: upper), .init(x: 1, y: 1)
            ])
            XCTAssertEqual(curve.invert(targetY: target), expected, accuracy: 3e-15)
        }
    }

    func testProgrammaticNormalizationAndConstantEndpoints() {
        let curve = CalibrationCurve(points: [
            .init(x: 0.75, y: -0.2), .init(x: -.infinity, y: -.infinity),
            .init(x: 0.5, y: 0.8), .init(x: .nan, y: .nan),
            .init(x: 0.5, y: 0.2), .init(x: .infinity, y: .infinity)
        ])
        XCTAssertEqual(curve.points, [
            .init(x: 0, y: -0.85), .init(x: 0.5, y: 0.2), .init(x: 0.75, y: 0.2), .init(x: 1, y: 1)
        ])
        XCTAssertEqual(curve.invert(targetY: 0.2), 0.5)
        XCTAssertEqual(CalibrationCurve(points: []).evaluate(at: 0.25), 0.25)
        let constant = CalibrationCurve(points: [.init(x: 0.5, y: 0.2)])
        XCTAssertEqual(constant.evaluate(at: .nan), 0.2)
        XCTAssertEqual(constant.evaluate(at: .infinity), 0.2)
        XCTAssertEqual(constant.invert(targetY: 0.2), 0)
        XCTAssertEqual(constant.invert(targetY: 0.2.nextUp), 1)
        let signedZero = CalibrationCurve(points: [.init(x: 0, y: 0.0), .init(x: 1, y: -0.0)])
        XCTAssertEqual(signedZero.invert(targetY: 0.01), 1)
    }

    func testDecoderAcceptsDistinctKnotsEvenWhenTheRawSecantWouldOverflow() throws {
        let x = Double.leastNonzeroMagnitude * 32
        let data = Data("{\"points\":[{\"x\":0,\"y\":0},{\"x\":\(x),\"y\":0.25},{\"x\":0.5,\"y\":0.5},{\"x\":1,\"y\":1}]}".utf8)
        let curve = try JSONDecoder().decode(CalibrationCurve.self, from: data)
        XCTAssertEqual(curve.evaluate(at: x / 2), 0.15625, accuracy: 1e-12)
        XCTAssertEqual(curve.invert(targetY: 0.15625), x / 2)
    }

    func testOutputSplitsNightDimFromHardwareAndBoundsSoftwareGamma() {
        let curve = CalibrationCurve(points: [
            .init(x: 0, y: -0.85), .init(x: 0.25, y: -0.3), .init(x: 0.5, y: 0),
            .init(x: 0.75, y: 0.2), .init(x: 1, y: 1)
        ])
        let night = curve.output(for: 0.25, supportsHardware: true)
        XCTAssertEqual(night.hardware, 0)
        XCTAssertEqual(night.gammaScale, 0.7, accuracy: 1e-12)
        XCTAssertEqual(curve.output(for: 0.5, supportsHardware: true), .init(hardware: 0, gammaScale: 1))
        XCTAssertEqual(curve.output(for: 0.75, supportsHardware: true), .init(hardware: 0.2, gammaScale: 1))

        let software = curve.output(for: 0.75, supportsHardware: false)
        XCTAssertEqual(software.hardware, 0)
        XCTAssertEqual(software.gammaScale, 0.32, accuracy: 1e-12)
        XCTAssertEqual(curve.output(for: .nan, supportsHardware: false), .init(hardware: 0, gammaScale: 0.15))
        XCTAssertEqual(curve.output(for: .infinity, supportsHardware: false), .init(hardware: 0, gammaScale: 1))
        XCTAssertEqual(CalibrationCurve.output(at: .infinity, supportsHardware: true), .init(hardware: 1, gammaScale: 1))
    }
}

final class WriteCoalescerTests: XCTestCase {
    func testBusySlotAndPacingKeepOnlyTheMostRecentTarget() {
        var writes = WriteCoalescer<Int>()
        XCTAssertEqual(writes.submit(10, now: 0), .writeNow(10))
        XCTAssertEqual(writes.submit(20, now: 0.125), .idle)
        XCTAssertEqual(writes.submit(30, now: 0.25), .idle)
        XCTAssertEqual(writes.takeReady(now: 0.25), .idle)
        XCTAssertEqual(writes.writeFinished(10, succeeded: true, now: 0.5, cooldown: 1), .scheduleAfter(1))
        XCTAssertEqual(writes.submit(40, now: 0.75), .scheduleAfter(0.75))
        XCTAssertEqual(writes.takeReady(now: 1.375), .scheduleAfter(0.125))
        XCTAssertEqual(writes.takeReady(now: 1.5), .writeNow(40))
        XCTAssertEqual(writes.writeFinished(40, succeeded: true, now: 1.75, cooldown: 1), .idle)
        XCTAssertEqual(writes.takeReady(now: 3), .idle)
    }

    func testReversalWhileBusyRestoresThePreviousCompletedTarget() {
        var writes = WriteCoalescer<Int>()
        XCTAssertEqual(writes.submit(10, now: 0), .writeNow(10))
        XCTAssertEqual(writes.writeFinished(10, succeeded: true, now: 0.25, cooldown: 0.5), .idle)
        XCTAssertEqual(writes.submit(20, now: 1), .writeNow(20))
        XCTAssertEqual(writes.submit(30, now: 1.125), .idle)
        XCTAssertEqual(writes.submit(10, now: 1.25), .idle)
        XCTAssertEqual(writes.writeFinished(20, succeeded: true, now: 1.5, cooldown: 1), .scheduleAfter(1))
        XCTAssertEqual(writes.takeReady(now: 2.5), .writeNow(10))
    }

    func testReversalToInFlightTargetRetriesOnFailureButNotOnSuccess() {
        var writes = WriteCoalescer<Int>()
        XCTAssertEqual(writes.submit(10, now: 0), .writeNow(10))
        XCTAssertEqual(writes.submit(20, now: 0.125), .idle)
        XCTAssertEqual(writes.submit(10, now: 0.25), .idle)
        XCTAssertEqual(writes.writeFinished(10, succeeded: false, now: 0.5, cooldown: 0.5), .scheduleAfter(0.5))
        XCTAssertEqual(writes.takeReady(now: 1), .writeNow(10))
        XCTAssertEqual(writes.submit(20, now: 1.125), .idle)
        XCTAssertEqual(writes.submit(10, now: 1.25), .idle)
        XCTAssertEqual(writes.writeFinished(10, succeeded: true, now: 1.5, cooldown: 1), .idle)
        XCTAssertEqual(writes.takeReady(now: 2.5), .idle)
    }

    func testReversalBeforeWriteStartsCancelsThePendingTarget() {
        var writes = WriteCoalescer<Int>()
        XCTAssertEqual(writes.submit(10, now: 0), .writeNow(10))
        XCTAssertEqual(writes.writeFinished(10, succeeded: true, now: 0.25, cooldown: 1), .idle)
        XCTAssertEqual(writes.submit(20, now: 0.5), .scheduleAfter(0.75))
        XCTAssertEqual(writes.submit(10, now: 0.75), .idle)
        XCTAssertEqual(writes.takeReady(now: 1.25), .idle)
    }
}
