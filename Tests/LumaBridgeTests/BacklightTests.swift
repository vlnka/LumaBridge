import XCTest
@testable import LumaBridge

final class BacklightTests: XCTestCase {
    func testGammaReadbackRejectsAnyOutOfToleranceChannel() {
        let step: Float = 1.0 / 255.0
        let gradient = (0..<51).map { Float($0) / 50 }
        XCTAssertTrue(DisplayGamma.matchesRamp(gradient, gradient))
        var displaced = gradient
        displaced.swapAt(16, 49)
        XCTAssertFalse(DisplayGamma.matchesRamp(displaced, gradient))
        for count in [3, 15, 48, 51, 768] {
            let expected = [Float](repeating: 0, count: count)
            var actual = [Float](repeating: step, count: count)
            XCTAssertTrue(DisplayGamma.matchesRamp(actual, expected))
            XCTAssertFalse(DisplayGamma.matchesRamp(actual, expected + [0]))
            for i in actual.indices {
                for invalid in [step.nextUp, -step.nextUp, .nan, .infinity] {
                    actual[i] = invalid
                    XCTAssertFalse(DisplayGamma.matchesRamp(actual, expected), "missed sample \(i) of \(count)")
                }
                actual[i] = -step
            }
            XCTAssertTrue(DisplayGamma.matchesRamp(actual, expected))
        }
    }

    func testOnlyLuminanceGetAndSetRequestsAreAllowed() {
        DDC.withGetLuminance { packet in
            XCTAssertEqual(Array(packet), [0x82, 0x01, 0x10, 0xac])
            XCTAssertTrue(DDC.isLuminanceRequest(UnsafeRawBufferPointer(packet)))
        }
        DDC.withSetLuminance(300) { packet in
            XCTAssertEqual(Array(packet), [0x84, 0x03, 0x10, 0x01, 0x2c, 0x85])
            XCTAssertTrue(DDC.isLuminanceRequest(UnsafeRawBufferPointer(packet)))
            packet[2] = 0x12
            packet[5] ^= 0x02 // Preserve the checksum after changing the feature.
            XCTAssertFalse(DDC.isLuminanceRequest(UnsafeRawBufferPointer(packet)))
        }
    }

    func testDDCReadUsesReportedMaximumInBothDirections() {
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0, 0x10, 0, 0x01, 0x2C, 0, 0x78, 0xF1, 0]
        let probe = DDC.probe(allowWriteOnly: false) { _, _ in Self.parse(reply) }
        XCTAssertEqual(probe.backend, .ddcReadWrite)
        XCTAssertEqual(probe.maximum, 300)
        XCTAssertEqual(probe.hardware, 0.4)

        var writes = BacklightWrites(probe: probe)
        let target = BacklightWrites.Target(hardware: 151, gamma: 1)
        XCTAssertEqual(writes.submit(.init(hardware: 0.502, gammaScale: 1), now: 0), .writeNow(target))
        XCTAssertEqual(writes.hardwareWrite(for: target), 151)
        _ = writes.finished(target, result: .applied, now: 0.06)
        XCTAssertEqual(writes.submit(.init(hardware: 0.503, gammaScale: 1), now: 0.1), .idle)
    }

    func testStandaloneReadAndLegacyRegisterFallbackBothPreserveThePhysicalLevel() {
        let bytes: [UInt8] = [0x6e, 0x88, 2, 0, 0x10, 0, 0, 100, 0, 82, 0x92]
        for valid in [UInt32.max, 0, 0x51] {
            let probe = DDC.probe(allowWriteOnly: false) { offset, _ in
                offset == valid ? Self.parse(bytes) : .readFailed
            }
            XCTAssertEqual(probe.hardware, 0.82)
        }
    }

    func testFirstGestureAfterAProbeIsSentButGammaAloneDoesNotThrottleTheBus() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.01, maximum: 100))
        for i in 0..<4 {
            let now = i == 0 ? 0 : 0.1 + Double(i) / 1000
            let output = BrightnessOutput(hardware: 0, gammaScale: 1 - Double(i) / 10)
            guard case .writeNow(let target) = writes.submit(output, now: now) else {
                return XCTFail("No physical transfer to wait for")
            }
            XCTAssertEqual(writes.hardwareWrite(for: target), i == 0 ? 0 : nil)
            _ = writes.finished(target, result: .applied, now: now)
        }
        XCTAssertEqual(writes.submit(.init(hardware: 0.12, gammaScale: 1), now: 0.104),
                       .writeNow(.init(hardware: 12, gamma: 1)))
    }

    func testGammaCanOvertakeTheCooldownWithoutEndingIt() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.1, maximum: 100))
        let initial = BacklightWrites.Target(hardware: 0, gamma: 1)
        _ = writes.submit(.init(hardware: 0, gammaScale: 1), now: 0)
        _ = writes.finished(initial, result: .applied, now: 0.02)
        guard case .scheduleAfter = writes.submit(.init(hardware: 0.2, gammaScale: 1), now: 0.025) else {
            return XCTFail("Hardware reversal should pace")
        }
        let dim = BacklightWrites.Target(hardware: 0, gamma: 0.25)
        XCTAssertEqual(writes.submit(.init(hardware: 0, gammaScale: 0.25), now: 0.03), .writeNow(dim))
        XCTAssertNil(writes.hardwareWrite(for: dim))
        XCTAssertEqual(writes.finished(dim, result: .applied, now: 0.03), .idle)
        guard case .scheduleAfter = writes.submit(.init(hardware: 0.3, gammaScale: 1), now: 0.04) else {
            return XCTFail("Gamma must not reset the last SET's cooldown")
        }
        XCTAssertEqual(writes.timerFired(now: 0.071), .writeNow(.init(hardware: 30, gamma: 1)))
    }

    func testRepeatedSourceByteStillRequiresTheChecksum() {
        var bytes: [UInt8] = [0x6e, 0x6e, 2, 0, 0x10, 0, 0, 100, 0, 82, 0x92, 0]
        XCTAssertEqual(DDC.probe(allowWriteOnly: false) { _, _ in Self.parse(bytes) }.hardware, 0.82)
        bytes[9] = 81
        XCTAssertEqual(DDC.probe(allowWriteOnly: true) { _, _ in Self.parse(bytes) }.backend, .gammaFallback)
    }

    func testOnlyTheSelectedSubaddressCanReplaceTheLengthOfAChecksummedReply() {
        var reply: [UInt8] = [0x6e, 0x88, 2, 0, 0x10, 0, 0, 100, 0, 82, 0x92]
        for offset in [UInt32(0), DDC.dataAddress] {
            reply[1] = UInt8(offset)
            let valid = DDC.probe(allowWriteOnly: false) { actual, _ in
                actual == offset ? Self.parse(reply, offset: actual) : .readFailed
            }
            XCTAssertEqual(valid.hardware, 0.82)
            let unexpected = DDC.probe(allowWriteOnly: true) { _, _ in Self.parse(reply) }
            XCTAssertEqual(unexpected.backend, .gammaFallback)
        }
    }

    func testFreshAndLearnedSlowModesSurviveTwoSlowFailedAddresses() {
        for hint: DDC.ReadHint in [.init(), .init(offset: 0), .init(offset: DDC.dataAddress)] {
            for firstFailure: DDC.Reply in [.readFailed, .malformed] {
                var elapsed = 0
                let found = DDC.probe(allowWriteOnly: true, hint: hint) { address, attempt in
                    elapsed += attempt.pause + attempt.response
                    guard address == hint.offset else { elapsed += 200; return .readFailed }
                    return attempt.response >= 70 ? .value(current: 37, maximum: 100) : firstFailure
                }
                XCTAssertEqual(found.backend, .ddcReadWrite)
                XCTAssertEqual(found.hardware, 0.37)
                XCTAssertLessThan(elapsed, 750)
            }
        }
    }

    func testPartialReadsLeaveTimeToConfirmTheLastMode() {
        // A truncated 255-step reply can leave the valid checksum 01 in the buffer.
        let packet: [UInt8] = [0x6e, 0x88, 2, 0, 0x10, 0, 0, 255, 0, 90, 1]
        var elapsed = 0
        let reading = DDC.probe(allowWriteOnly: true) { offset, attempt in
            elapsed += attempt.pause + attempt.response
            var buffer = packet
            if offset != DDC.dataAddress { buffer[10] = attempt.sentinel }
            return buffer.withUnsafeBufferPointer {
                DDC.parseReply($0, offset: offset, unreadChecksum: attempt.sentinel)
            }
        }
        XCTAssertEqual(reading.maximum, 255)
        XCTAssertEqual(reading.hardware, 90.0 / 255)
        XCTAssertLessThan(elapsed, 750)
    }

    func testConfirmedWriteOnlyProbeFitsThreeSlowBusErrors() {
        var elapsed = 0
        let result = DDC.probe(allowWriteOnly: true, hint: .init(slow: true)) { _, attempt in
            elapsed += attempt.pause + attempt.response + 100
            return .readFailed
        }
        XCTAssertEqual(result.backend, .ddcWriteOnly)
        XCTAssertLessThan(elapsed, 750)
    }

    func testPreferredReadModeIsAHintNotAReadingOrAnArbitraryRegister() {
        let valid: [UInt8] = [0x6e, 0x88, 2, 0, 0x10, 0, 0, 100, 0, 82, 0x92]
        let modes: [UInt32] = [.max, 0, DDC.dataAddress]
        for preferred in modes + [0x42] {
            let first = modes.contains(preferred) ? preferred : UInt32.max
            for working in modes {
                var tried: [UInt32] = []
                let probe = DDC.probe(allowWriteOnly: false, hint: .init(offset: preferred)) { offset, attempt in
                    XCTAssertEqual(attempt.pause > 0, !tried.isEmpty)
                    tried.append(offset)
                    return offset == working ? Self.parse(valid, offset: offset) : .readFailed
                }
                XCTAssertEqual(probe.hardware, 0.82)
                XCTAssertEqual(tried.first, first)
                XCTAssertTrue(tried.allSatisfy(modes.contains))
                if working == first { XCTAssertEqual(tried, [first]) }
            }
        }
    }

    func testOutOfRangeReadbackIsRetriedInsteadOfAnchoringAnUnknownDeskAtMaximum() {
        let valid: [UInt8] = [0x6e, 0x88, 2, 0, 0x10, 0, 0, 100, 0, 82, 0x92]
        for (index, badByte) in [(9, UInt8(101)), (3, 0x02)] {
            var bad = valid
            bad[10] ^= bad[index] ^ badByte
            bad[index] = badByte
            let next = DDC.probe(allowWriteOnly: true) { _, attempt in Self.parse(attempt.pause == 0 ? bad : valid) }
            XCTAssertEqual(next.hardware, 0.82)
            let repeated = DDC.probe(allowWriteOnly: true) { _, _ in Self.parse(bad) }
            XCTAssertEqual(repeated.backend, .gammaFallback)
        }
    }

    func testInvalidLengthFeatureAndMaximumAreNotReadableOrWriteOnly() {
        let valid: [UInt8] = [0x6e, 0x88, 2, 0, 0x10, 0, 0, 100, 0, 82, 0x92, 0]
        let changes: [(Int, UInt8)] = [(1, 0x87), (4, 0x12), (7, 0)]
        for (index, value) in changes {
            var bytes = valid
            if index >= 2 { bytes[10] ^= bytes[index] ^ value }
            bytes[index] = value
            XCTAssertEqual(DDC.probe(allowWriteOnly: true) { _, _ in Self.parse(bytes) }.backend, .gammaFallback)
        }
        let truncated = Array(valid.prefix(10))
        XCTAssertEqual(DDC.probe(allowWriteOnly: true) { _, _ in Self.parse(truncated) }.backend, .gammaFallback)
    }

    func testAReplyDoesNotPermitWriteOnlyEvenIfLaterReadsFail() {
        let unsupported: [UInt8] = [0x6e, 0x88, 2, 1, 0x10, 0, 0, 100, 0, 82, 0x93, 0]
        for bytes in [unsupported, [0]] {
            let result = DDC.probe(allowWriteOnly: true) { _, attempt in
                attempt.pause == 0 ? Self.parse(bytes) : .readFailed
            }
            XCTAssertEqual(result.backend, .gammaFallback)
        }
    }

    func testWriteOnlyRequiresAnAcknowledgedGetWithNoReplyAndExplicitPermission() {
        XCTAssertEqual(DDC.probe(allowWriteOnly: false) { _, _ in .readFailed }.backend, .gammaFallback)
        XCTAssertEqual(DDC.probe(allowWriteOnly: true) { _, _ in .requestFailed }.backend, .gammaFallback)

        var offsets = Set<UInt32>()
        let permitted = DDC.probe(allowWriteOnly: true) { offset, _ in
            offsets.insert(offset)
            return .readFailed
        }
        XCTAssertEqual(offsets, [UInt32.max, 0, 0x51])
        XCTAssertEqual(permitted.backend, .ddcWriteOnly)
        XCTAssertNil(permitted.hardware)
        XCTAssertEqual(permitted.maximum, 100)
    }

    func testBurstRetainsOnlyTheLatestValueAcrossAWriteAndThePacingTimer() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.5, maximum: 100))
        let first = BacklightWrites.Target(hardware: 20, gamma: 1)
        XCTAssertEqual(writes.submit(.init(hardware: 0.2, gammaScale: 1), now: 0), .writeNow(first))
        XCTAssertEqual(writes.submit(.init(hardware: 0.3, gammaScale: 1), now: 0.01), .idle)
        XCTAssertEqual(writes.submit(.init(hardware: 0.4, gammaScale: 1), now: 0.02), .idle)
        guard case .scheduleAfter = writes.finished(first, result: .applied, now: 0.125) else {
            return XCTFail("Expected pending work to wait after the hardware transaction")
        }
        guard case .scheduleAfter = writes.submit(.init(hardware: 0.7, gammaScale: 1), now: 0.13) else {
            return XCTFail("Expected to replace the pending write without starting it early")
        }
        guard case .scheduleAfter = writes.timerFired(now: 0.174) else {
            return XCTFail("The interval must start at completion, not at submission")
        }
        XCTAssertEqual(writes.timerFired(now: 0.176), .writeNow(.init(hardware: 70, gamma: 1)))
    }

    func testDelayedMainThreadDoesNotRestartThePhysicalCooldown() {
        for delivered in [0.125, 0.15, 0.25] {
            var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.5, maximum: 100))
            let first = BacklightWrites.Target(hardware: 20, gamma: 1)
            let last = BacklightWrites.Target(hardware: 70, gamma: 1)
            _ = writes.submit(.init(hardware: 0.2, gammaScale: 1), now: 0)
            _ = writes.submit(.init(hardware: 0.7, gammaScale: 1), now: 0.1)
            let action = writes.finished(first, result: .applied, now: delivered, completedAt: 0.125)
            if delivered < 0.175 {
                guard case .scheduleAfter(let delay) = action else { return XCTFail("Early SET") }
                XCTAssertEqual(delivered + delay, 0.175, accuracy: 1e-12)
                XCTAssertEqual(writes.timerFired(now: 0.18), .writeNow(last))
            } else {
                XCTAssertEqual(action, .writeNow(last))
            }
            XCTAssertEqual(writes.timerFired(now: 0.3), .idle, "A stale wake cannot duplicate the active write")
        }
    }

    func testReversalDuringTheIdentityReadSkipsTheObsoleteBrightWrite() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.5, maximum: 100))
        let night = BrightnessOutput(hardware: 0, gammaScale: 0.25)
        guard case .writeNow(let dim) = writes.submit(night, now: 0) else { return XCTFail("Missing initial change") }
        _ = writes.finished(dim, result: .applied, now: 0.01)
        guard case .writeNow(let bright) = writes.submit(.init(hardware: 1, gammaScale: 1), now: 0.1) else {
            return XCTFail("Expected verification before full brightness")
        }
        _ = writes.submit(.init(hardware: 0.6, gammaScale: 1), now: 0.11)
        _ = writes.submit(night, now: 0.22)
        let latest = writes.afterVerification(bright)
        XCTAssertNil(writes.hardwareWrite(for: latest))
        XCTAssertEqual(latest.gamma, 0.25)
        XCTAssertEqual(writes.finished(latest, result: .applied, now: 0.23), .idle)
        XCTAssertEqual(writes.appliedLevel, 0)
    }

    func testGestureDuringTheActualSetIsPreservedAfterSelectingANewerLevel() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.5, maximum: 100))
        guard case .writeNow(let first) = writes.submit(.init(hardware: 0.2, gammaScale: 1), now: 0) else {
            return XCTFail("Missing first change")
        }
        _ = writes.submit(.init(hardware: 0.45, gammaScale: 1), now: 0.02)
        let sent = writes.afterVerification(first)
        XCTAssertEqual(writes.hardwareWrite(for: sent), 45)
        _ = writes.submit(.init(hardware: 0.6, gammaScale: 1), now: 0.03)
        XCTAssertFalse(writes.isLatest(sent))
        guard case .scheduleAfter = writes.finished(sent, result: .gammaNotApplied, now: 0.04) else {
            return XCTFail("Missing change delivered while busy")
        }
        XCTAssertEqual(writes.timerFired(now: 0.1), .writeNow(.init(hardware: 60, gamma: 1)))
    }

    func testCooldownDoesNotScheduleAWriteUntilThereIsNewWork() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.5, maximum: 100))
        let first = BacklightWrites.Target(hardware: 20, gamma: 1)
        _ = writes.submit(.init(hardware: 0.2, gammaScale: 1), now: 0)
        XCTAssertEqual(writes.finished(first, result: .applied, now: 0.2), .idle)
        XCTAssertEqual(writes.submit(.init(hardware: 0.2, gammaScale: 1), now: 0.21), .idle)
        guard case .scheduleAfter = writes.submit(.init(hardware: 0.3, gammaScale: 1), now: 0.22) else {
            return XCTFail("New work must respect the previous hardware write's cooldown")
        }
        XCTAssertEqual(writes.timerFired(now: 0.251), .writeNow(.init(hardware: 30, gamma: 1)))
    }

    func testBurstChecksOnlyTheFinalAcknowledgementAndRepairsASilentlyIgnoredSetOnce() {
        var writes = acknowledgedBurst()
        XCTAssertNotNil(writes.checkAt)
        XCTAssertTrue(writes.beginSample(checkingAt: 0.35))
        let prior = ProbeResult(backend: .ddcReadWrite, hardware: 0.21, maximum: 100)
        let retry = BacklightWrites.Target(hardware: 22, gamma: 1)
        XCTAssertEqual(writes.finishSample(prior, now: 0.45).1, .writeNow(retry))
        XCTAssertEqual(writes.hardwareWrite(for: retry), 22)
        XCTAssertEqual(writes.finished(retry, result: .applied, now: 0.48), .idle)
        XCTAssertNil(writes.checkAt)
        XCTAssertFalse(writes.beginSample(checkingAt: 0.73))
        XCTAssertEqual(writes.appliedLevel, 0.22)
    }

    func testBurstCheckCannotUndoANewerGestureOrAnUnrelatedMonitorAdjustment() {
        let prior = ProbeResult(backend: .ddcReadWrite, hardware: 0.21, maximum: 100)
        for reading: ProbeResult? in [nil, .gammaFallback,
                                    .init(backend: .ddcReadWrite, hardware: 0.22, maximum: 100),
                                    .init(backend: .ddcReadWrite, hardware: 0.08, maximum: 100),
                                    .init(backend: .ddcReadWrite, hardware: 0.21, maximum: 255)] {
            var writes = acknowledgedBurst()
            XCTAssertTrue(writes.beginSample(checkingAt: 0.35))
            XCTAssertEqual(writes.finishSample(reading, now: 0.44).1, .idle)
        }
        var writes = acknowledgedBurst()
        XCTAssertTrue(writes.beginSample(checkingAt: 0.35))
        _ = writes.submit(.init(hardware: 0.1, gammaScale: 1), now: 0.36)
        XCTAssertEqual(writes.finishSample(prior, now: 0.45).1, .writeNow(.init(hardware: 10, gamma: 1)))
        var sampling = acknowledgedBurst()
        XCTAssertTrue(sampling.beginSample())
        XCTAssertEqual(sampling.finishSample(prior, now: 0.35).1, .idle)
        var cancelled = acknowledgedBurst()
        XCTAssertTrue(cancelled.beginSample(checkingAt: 0.35))
        cancelled.cancel()
        XCTAssertEqual(cancelled.finishSample(prior, now: 0.4).1, .idle)
    }

    func testNoBackgroundReadForWriteOnlyPreviewIsolatedOrExpiredOperations() {
        for var state in [acknowledgedBurst(backend: .ddcWriteOnly), acknowledgedBurst(temporary: true),
                          acknowledgedBurst(end: 0.4)] {
            XCTAssertNil(state.checkAt)
            XCTAssertFalse(state.beginSample(checkingAt: 0.6))
        }
        var delayed = acknowledgedBurst()
        XCTAssertFalse(delayed.beginSample(checkingAt: 2))
    }

    func testReversalAndGammaOnlyChangesKeepTheLastActualSetDeadline() {
        var writes = acknowledgedBurst()
        let deadline = writes.checkAt
        XCTAssertNotNil(deadline)
        guard case .scheduleAfter = writes.submit(.init(hardware: 0.23, gammaScale: 1), now: 0.12) else {
            return XCTFail("Expected a paced reversal")
        }
        _ = writes.submit(.init(hardware: 0.22, gammaScale: 1), now: 0.13)
        XCTAssertEqual(writes.timerFired(now: 0.16), .idle)
        XCTAssertEqual(writes.checkAt, deadline)
        guard case .writeNow(let dim) = writes.submit(.init(hardware: 0.22, gammaScale: 0.8), now: 0.17) else {
            return XCTFail("Gamma-only input must still be applied")
        }
        XCTAssertNil(writes.hardwareWrite(for: dim))
        _ = writes.finished(dim, result: .applied, now: 0.18)
        XCTAssertEqual(writes.checkAt, deadline)
        XCTAssertTrue(writes.beginSample(checkingAt: 0.35))
        let previous = ProbeResult(backend: .ddcReadWrite, hardware: 0.21, maximum: 100)
        XCTAssertEqual(writes.finishSample(previous, now: 0.44).1, .writeNow(dim))
    }

    func testExpiredBurstReadingCannotReplayButReleasesANewerIncrease() {
        let stale = ProbeResult(backend: .ddcReadWrite, hardware: 0.21, maximum: 100)
        for newer in [false, true] {
            var writes = acknowledgedBurst()
            XCTAssertTrue(writes.beginSample(checkingAt: 0.35))
            if newer { _ = writes.submit(.init(hardware: 0.4, gammaScale: 1), now: 0.45) }
            let action = writes.finishSample(stale, now: 1.5).1
            XCTAssertEqual(action, newer ? .writeNow(.init(hardware: 40, gamma: 1)) : .idle)
        }
    }

    private func acknowledgedBurst(backend: DisplayBackendKind = .ddcReadWrite, temporary: Bool = false,
                                   end: Double = 0.1) -> BacklightWrites {
        var writes = BacklightWrites(probe: .init(backend: backend, hardware: nil, maximum: 100))
        for (now, value) in [(0.0, 0.21), (end, 0.22)] {
            guard case .writeNow(let target) = writes.submit(.init(hardware: value, gammaScale: 1), now: now, temporary: temporary) else {
                XCTFail("Expected separate hardware steps")
                return writes
            }
            _ = writes.finished(target, result: .applied, now: now)
            if now == 0 { XCTAssertNil(writes.checkAt) }
        }
        return writes
    }

    func testSampleKeepsOnlyTheLatestRequestAndItsTemporaryMode() {
        let probe = ProbeResult(backend: .ddcReadWrite, hardware: 0.5, maximum: 100)
        var writes = BacklightWrites(probe: probe)
        XCTAssertTrue(writes.beginSample())
        XCTAssertEqual(writes.submit(.init(hardware: 0.9, gammaScale: 1), now: 0.01), .idle)
        XCTAssertEqual(writes.submit(.init(hardware: 0.2, gammaScale: 0.4), now: 0.02, temporary: true), .idle)
        let sampled = writes.finishSample(.init(backend: .ddcReadWrite, hardware: 0.2, maximum: 100), now: 0.03)
        XCTAssertEqual(sampled.0, 0.2)
        let latest = BacklightWrites.Target(hardware: 20, gamma: 0.4, temporary: true)
        XCTAssertEqual(sampled.1, .writeNow(latest))
        XCTAssertNil(writes.hardwareWrite(for: latest), "The sampled level must replace the old cache before replay")
    }

    func testFailedSampleDoesNotDeduplicateAgainstTheUnverifiedLevel() {
        let probe = ProbeResult(backend: .ddcReadWrite, hardware: 0.5, maximum: 100)
        var writes = BacklightWrites(probe: probe)
        let output = BrightnessOutput(hardware: 0.5, gammaScale: 1)
        let target = BacklightWrites.Target(hardware: 50, gamma: 1)
        _ = writes.submit(output, now: 0)
        _ = writes.finished(target, result: .applied, now: 0)
        XCTAssertTrue(writes.beginSample())
        _ = writes.submit(output, now: 0.01)
        let sampled = writes.finishSample(nil, now: 0.02)
        XCTAssertNil(sampled.0)
        XCTAssertEqual(sampled.1, .writeNow(target))
        XCTAssertEqual(writes.hardwareWrite(for: target), 50)
    }

    func testRuntimeFailureUsesLatestHardwareModeOutputThenKeepsGammaOnly() {
        var writes = BacklightWrites(probe: .init(backend: .ddcWriteOnly, hardware: nil, maximum: 100))
        XCTAssertEqual(writes.effectiveBackend, .ddcWriteOnly)
        let first = BacklightWrites.Target(hardware: 25, gamma: 1)
        XCTAssertEqual(writes.submit(.init(hardware: 0.25, gammaScale: 1), now: 0), .writeNow(first))
        XCTAssertEqual(writes.submit(.init(hardware: 0.5, gammaScale: 1), now: 0.01), .idle)

        let fallback = BacklightWrites.Target(hardware: nil, gamma: 0.575)
        XCTAssertEqual(writes.finished(first, result: .ddcFailed, now: 0.02), .writeNow(fallback))
        XCTAssertEqual(writes.effectiveBackend, .gammaFallback)
        XCTAssertNil(writes.hardwareWrite(for: fallback))
        _ = writes.finished(fallback, result: .applied, now: 0.02)
        XCTAssertEqual(
            writes.submit(.init(hardware: 0, gammaScale: 0.8), now: 0.1),
            .writeNow(.init(hardware: nil, gamma: 0.15))
        )
    }

    func testTemporaryRestoreAfterFallbackNeverChangesSoftwareDimming() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.5, maximum: 100))
        guard case .writeNow(let first) = writes.submit(.init(hardware: 0.2, gammaScale: 1), now: 0),
              case .writeNow(let fallback) = writes.finished(first, result: .ddcFailed, now: 0.01) else {
            return XCTFail("Expected normal DDC failure to enter software fallback")
        }
        _ = writes.finished(fallback, result: .applied, now: 0.01)
        XCTAssertEqual(writes.submit(.init(hardware: 0.5, gammaScale: 1), now: 0.02, temporary: true), .idle)
        XCTAssertEqual(writes.submit(.init(hardware: 0, gammaScale: 1), now: 0.03), .writeNow(.init(hardware: nil, gamma: 0.15)))
    }

    func testFailureDuringAHandoffNeverReleasesNightDimming() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.8, maximum: 100))
        let output = BrightnessOutput(hardware: 0.79, gammaScale: 0.32)
        guard case .writeNow(let target) = writes.submit(output, now: 0) else { return XCTFail("Missing brightness change") }
        XCTAssertEqual(writes.finished(target, result: .ddcFailed, now: 0.01), .writeNow(.init(hardware: nil, gamma: 0.32)))
    }

    func testCoalescedReversalAndFailedGammaCannotReleaseDimming() {
        let probe = ProbeResult(backend: .ddcReadWrite, hardware: 0.79, maximum: 100)
        var writes = BacklightWrites(probe: probe)
        var ramp: DimmingHandoff? = .init(reference: 0.8, initialScale: 0.32)
        let first = BacklightWrites.Target(hardware: 80, gamma: 1)
        _ = writes.submit(.init(hardware: 0.8, gammaScale: 1), now: 0.01)
        _ = writes.submit(.init(hardware: 1, gammaScale: 1), now: 0.02)
        _ = writes.submit(.init(hardware: 0.7, gammaScale: 1), now: 0.03)
        _ = writes.finished(first, result: .gammaNotApplied, now: 0.04)
        guard case .writeNow(let survived) = writes.timerFired(now: 0.1) else { return XCTFail("Missing reversal") }
        XCTAssertTrue(DimmingHandoff.commit(&ramp, at: writes.hardwareLevel(for: survived), requested: survived.gamma) { $0 == 0.32 })
        XCTAssertFalse(DimmingHandoff.commit(&ramp, at: 1, requested: 1) { _ in false })
        XCTAssertEqual(ramp?.reference, 0.7)
        XCTAssertTrue(DimmingHandoff.commit(&ramp, at: 1, requested: 1) { $0 == 1 })
        XCTAssertNil(ramp)
    }

    func testReadbackSuppressesOnlyUnchangedHardwareEvenAfterAColdRestart() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 32.0 / 255, maximum: 255))
        let same = BrightnessOutput(hardware: 32.4 / 255, gammaScale: 1)
        guard case .writeNow(let initial) = writes.submit(same, now: 0) else { return XCTFail("Missing initial scale") }
        XCTAssertNil(writes.hardwareWrite(for: initial))
        _ = writes.finished(initial, result: .applied, now: 0)
        XCTAssertEqual(writes.submit(same, now: 0.001), .idle)
        writes.invalidateDimming()
        XCTAssertEqual(writes.submit(same, now: 0.002), .writeNow(initial))
        XCTAssertNil(writes.hardwareWrite(for: initial))
        _ = writes.finished(initial, result: .applied, now: 0.002)
        let next = BrightnessOutput(hardware: 32.6 / 255, gammaScale: 1)
        guard case .writeNow(let changed) = writes.submit(next, now: 0.003) else { return XCTFail("False cooldown") }
        XCTAssertEqual(writes.hardwareWrite(for: changed), 33)

        var blind = BacklightWrites(probe: .init(backend: .ddcWriteOnly, hardware: nil, maximum: 100))
        guard case .writeNow(let dark) = blind.submit(.init(hardware: 0, gammaScale: 1), now: 0) else {
            return XCTFail("Unknown hardware must still receive the first command")
        }
        XCTAssertEqual(blind.hardwareWrite(for: dark), 0)
    }

    func testIdentityGuardFailureDropsPendingWorkWithoutDimmingAnotherDisplay() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.5, maximum: 100))
        let first = BacklightWrites.Target(hardware: 30, gamma: 1)
        XCTAssertEqual(writes.submit(.init(hardware: 0.3, gammaScale: 1), now: 0), .writeNow(first))
        _ = writes.submit(.init(hardware: 0.6, gammaScale: 1), now: 0.01)
        XCTAssertEqual(writes.finished(first, result: .physicalChanged, now: 0.02), .idle)
        XCTAssertEqual(writes.timerFired(now: 0.1), .idle)
        XCTAssertEqual(writes.submit(.init(hardware: 0.8, gammaScale: 1), now: 0.2), .idle)
    }

    func testReturningToPreviousLevelAfterPartialWriteIsNotSuppressed() {
        var writes = BacklightWrites(probe: .init(backend: .ddcReadWrite, hardware: 0.5, maximum: 100))
        let light = BacklightWrites.Target(hardware: 60, gamma: 1)
        let dim = BacklightWrites.Target(hardware: 0, gamma: 0.5)
        _ = writes.submit(.init(hardware: 0.6, gammaScale: 1), now: 0)
        _ = writes.finished(light, result: .applied, now: 0.04)
        XCTAssertEqual(writes.submit(.init(hardware: 0, gammaScale: 0.5), now: 0.1), .writeNow(dim))
        _ = writes.finished(dim, result: .gammaNotApplied, now: 0.14)
        XCTAssertEqual(writes.submit(.init(hardware: 0.6, gammaScale: 1), now: 0.2), .writeNow(light))
        XCTAssertEqual(writes.hardwareWrite(for: light), 60)
    }

    func testInterruptedRestoreOnlyMatchesAcknowledgedOrSelectedPreview() {
        let original = BrightnessOutput(hardware: 0.2, gammaScale: 1)
        let first = BrightnessOutput(hardware: 0.4, gammaScale: 1)
        let second = BrightnessOutput(hardware: 0.6, gammaScale: 1)
        let unsent = BrightnessOutput(hardware: 0.8, gammaScale: 1)
        func reading(_ level: Double) -> ProbeResult {
            .init(backend: .ddcReadWrite, hardware: level, maximum: 100)
        }
        var writes = BacklightWrites(probe: reading(original.hardware))
        guard case .writeNow(let confirmed) = writes.submit(first, now: 0, temporary: true) else {
            return XCTFail("Missing initial preview")
        }
        _ = writes.finished(confirmed, result: .applied, now: 0.01)
        guard case .writeNow(let possible) = writes.submit(second, now: 0.1, temporary: true) else {
            return XCTFail("Missing next preview")
        }
        _ = writes.afterVerification(possible)
        _ = writes.submit(unsent, now: 0.2, temporary: true)
        writes.cancel()
        let restore = writes.interrupted(.init(original: original, preview: unsent))
        XCTAssertTrue(restore.matches(reading(original.hardware)))
        XCTAssertTrue(restore.matches(reading(first.hardware)))
        XCTAssertTrue(restore.matches(reading(second.hardware)))
        XCTAssertFalse(restore.matches(reading(unsent.hardware)))
        XCTAssertFalse(restore.matches(reading(0.7)))
    }

    func testInitialSoftwareBackendUsesTheProvidedGammaScale() {
        var writes = BacklightWrites(probe: .init(backend: .gammaFallback, hardware: nil, maximum: 100))
        XCTAssertEqual(
            writes.submit(.init(hardware: 0, gammaScale: 0.42), now: 0),
            .writeNow(.init(hardware: nil, gamma: 0.42))
        )
    }

    private static func parse(_ bytes: [UInt8], offset: UInt32 = .max) -> DDC.Reply {
        bytes.withUnsafeBufferPointer { DDC.parseReply($0, offset: offset) }
    }
}
