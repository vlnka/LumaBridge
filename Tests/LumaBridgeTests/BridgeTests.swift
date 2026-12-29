import Foundation
import Testing
@testable import LumaBridge

private func fixture(serial: UInt8 = 27) -> [UInt8] {
    var bytes: [UInt8] = [0, 255, 255, 255, 255, 255, 255, 0, 0x12, 0x34, 0x78, 0x56, serial]
    bytes += [UInt8](repeating: 0, count: 256 - bytes.count)
    bytes[126] = 1
    bytes[127] = 0 &- bytes.prefix(127).reduce(0, &+)
    bytes[128] = 2
    bytes[129] = 3
    bytes[130] = 4
    bytes[255] = 247
    return bytes
}

@Test func stableEDIDFingerprintUsesPanelSerialAndKeepsTheWholeIdentity() throws {
    let original = fixture()
    let panel = try #require(Monitor(original))
    #expect(panel.original == original)
    #expect(panel.fingerprint == "1234-5678-1b")
    #expect(panel.fingerprint != Monitor(fixture(serial: 28))?.fingerprint)
    var text = fixture(serial: 0)
    text.replaceSubrange(54...65, with: [0, 0, 0, 255, 0] + Array("ABC123\n".utf8))
    text[127] = 0 &- text.prefix(127).reduce(0, &+)
    #expect(Monitor(text)?.fingerprint == "1234-5678-ABC123")
}

@Test func corruptOrTruncatedEDIDIsNeverUsedForDDC() {
    let edid = fixture()
    #expect(Monitor(Array(edid.prefix(128))) == nil)
    #expect(Monitor([]) == nil)
    for i in [3, 20, 127, 128, 255] {
        var corrupt = edid
        corrupt[i] ^= 1
        #expect(Monitor(corrupt) == nil)
    }
}

@Test func extendedEDIDVerifiesThePhysicalPanelWithoutCrossingAnEDDCSegment() throws {
    var edid = fixture()
    edid[126] = 2
    edid[127] &-= 1
    edid += [0x70, 0x12] + [UInt8](repeating: 0, count: 125) + [0x7e]
    let panel = try #require(Monitor(edid))
    func verify(_ bytes: ArraySlice<UInt8>) -> Bool {
        panel.verifyPhysical { buffer in
            guard buffer.count == 128 else { return false }
            _ = buffer.initialize(from: bytes)
            return true
        }
    }
    #expect(verify(edid.prefix(128)))
    #expect(!verify(edid.prefix(127)))
    var swapped = edid
    swapped[12] &+= 1
    swapped[127] &-= 1
    #expect(!verify(swapped.prefix(128)))
    edid[383] ^= 1
    #expect(Monitor(edid) == nil)
}

@Test func seriallessSwapWithAnIdenticalBaseBlockCancelsTheWrite() throws {
    let original = fixture(serial: 0)
    let panel = try #require(Monitor(original))
    var changed = original
    changed[131] = 1
    changed[255] &-= 1
    let replacement = try #require(Monitor(changed))
    #expect(panel.fingerprint != replacement.fingerprint)
    let matched = panel.verifyPhysical { buffer in
        _ = buffer.initialize(from: changed.prefix(buffer.count))
        return true
    }
    #expect(!matched)
}

@Test func ambiguityOnEitherSideDisablesOnlyThatHardwarePath() {
    let a = Identity(vendor: 1, model: 42, serial: 1)
    let b = Identity(vendor: 1, model: 42, serial: 2)
    let blank = Identity(vendor: 1, model: 42, serial: 0x01010101)
    let other = Identity(vendor: 2, model: 42, serial: 1)
    #expect(DisplayMatch.unique(a, among: [a,b], ports: [b,a]) == 1)
    #expect(DisplayMatch.unique(a, among: [a], ports: [b]) == nil)
    #expect(DisplayMatch.unique(blank, among: [blank], ports: [a,b]) == nil)
    #expect(DisplayMatch.unique(a, among: [a,b], ports: [blank]) == nil)
    #expect(DisplayMatch.unique(other, among: [a,b,other], ports: [other,blank]) == 0)
}

@Test func twoMatchingModelsUseThePhysicalTextSerialNotEnumerationOrder() {
    let panel = Identity(vendor: 1, model: 42, serial: 0x01010101)
    var left = panel, right = panel
    left.serialText = "LEFT"
    right.serialText = "RIGHT"
    let ports = [right, left]
    let displays = DisplayMatch.refine([panel, panel], ports: ports) { ["LEFT", "RIGHT"][$0] }
    #expect(DisplayMatch.unique(displays[0], among: displays, ports: ports) == 1)
    #expect(DisplayMatch.unique(displays[1], among: displays, ports: ports) == 0)
    let missing = DisplayMatch.refine([panel, panel], ports: ports) { $0 == 0 ? nil : "RIGHT" }
    #expect(DisplayMatch.unique(missing[0], among: missing, ports: ports) == nil)
    #expect(DisplayMatch.unique(missing[1], among: missing, ports: ports) == nil)
    let swapped = DisplayMatch.refine([panel], ports: [left]) { _ in "RIGHT" }
    #expect(DisplayMatch.unique(swapped[0], among: swapped, ports: [left]) == nil)
    #expect(DisplayMatch.unique(swapped[0], among: swapped, ports: [left,panel]) == nil)
    let blank = DisplayMatch.refine([panel, panel], ports: ports) { $0 == 0 ? "  \n " : "RIGHT" }
    #expect(DisplayMatch.unique(blank[1], among: blank, ports: ports) == nil)
    #expect(!displays[0].stillMatches(panel) { "RIGHT" })
    #expect(!displays[0].stillMatches(panel) { nil })
    #expect(displays[0].stillMatches(panel) { "LEFT\n" })
}

@Test func refiningTheSameScreenKeepsSoftwareOnlyRoutingAndItsDimming() {
    let panel = Identity(vendor: 1, model: 42, serial: 0x01010101)
    let old = Candidate(display: 7, identity: panel, key: "cg-abc", name: "Panel", bus: nil, native: nil,
                        mirrored: false, cgKey: "cg-abc")
    let screen = Candidate(display: 7, identity: panel, key: "edid-2", name: "Panel", bus: nil, native: nil,
                           mirrored: false, cgKey: "cg-abc")
    var curves = Curves()
    curves.software = [old.key, "other"]
    #expect(screen.prefersSoftware(curves))
    #expect(screen.canInheritDimming(from: old))
    var replaced = screen
    replaced.cgKey = "cg-replaced"
    #expect(!replaced.canInheritDimming(from: old))
    #expect(!replaced.sameConnection(as: screen))
    screen.clearSoftware(in: &curves)
    #expect(!screen.prefersSoftware(curves))
    #expect(curves.software == ["other"])
}

private let readable = ProbeResult(backend: .ddcReadWrite, hardware: 0.82, maximum: 100)
private let writeOnly = ProbeResult(backend: .ddcWriteOnly, hardware: nil, maximum: 100)

@Test func unfamiliarDeskAnchorsBothMonitorsThenRestoresIndependentlyOfOrder() throws {
    var curves = Curves()
    curves.baselines = ["a": 0.25]
    let desk = Desk(monitors: ["b": readable, "a": writeOnly], curves: curves, saved: ["remote": .init(level: 1)])
    #expect(!desk.restored)
    let state = try JSONEncoder().encode([desk.id: desk.state(at: 0.46)])
    let saved = try JSONDecoder().decode([String: DeskState].self, from: state)
    let reconnected = Desk(monitors: ["a": writeOnly, "b": readable], curves: curves, saved: saved)
    #expect(reconnected.restored && reconnected.initial == 0.46)
    for (key, probe, raw) in [("b", readable, 0.82), ("a", writeOnly, 0.25)] {
        let curve = desk.curve(for: key, probe: probe, preferences: curves)
        #expect(abs(curve.evaluate(at: desk.initial) - raw) < 0.0001)
        #expect(curve.evaluate(at: desk.initial - 0.01) < raw)
        #expect(curve.evaluate(at: desk.initial + 0.01) > raw)
        #expect(curve == reconnected.curve(for: key, probe: probe, preferences: curves))
    }
    let single = Desk(monitors: ["b": readable], curves: curves, saved: saved)
    #expect(!single.restored)
    #expect(abs(single.curve(for: "b", probe: readable, preferences: curves).evaluate(at: single.initial) - 0.82) < 0.0001)
}

@Test func separateBrightnessUsesTheMainMonitorForTheNextSharedKey() throws {
    let pair = ["primary": readable, "extended": readable]
    var curves = Curves()
    curves.displays = ["primary": .defaultPerceptual, "extended": .linear]
    let saved = ["extended+primary": DeskState(level: 0.5, routes: "DD")]
    var desk = Desk(monitors: pair, curves: curves, saved: saved, main: "primary")
    let peer = desk.select(0.13, for: "extended")
    #expect(peer == 0.5 && desk.master == 0.5 && desk.level(for: "primary") == 0.5)
    let main = desk.select(0.72, for: "primary")
    #expect(main == 0.5 && desk.master == 0.72 && desk.level(for: "extended") == 0.13)
    let data = try JSONEncoder().encode([desk.id:desk.state(at: desk.master)])
    let levels = try JSONDecoder().decode([String: DeskState].self, from: data)
    var restored = Desk(monitors: pair, curves: curves, saved: levels, main: "primary")
    #expect(restored.master == 0.72 && restored.level(for: "extended") == 0.13)
    for action in [BrightnessShortcut.arrowDown, .down, .up, .arrowUp, .fineDown] {
        var updated = restored
        let handled = updated.select(updated.master + action.step)
        #expect(handled && !updated.isSplit && updated.master == 0.72 + action.step)
        let a = updated.level(for: "primary"), b = updated.level(for: "extended")
        #expect(a == b)
        #expect(updated.curve(for: "primary", probe: readable, preferences: curves).evaluate(at: a) < b)
        #expect(updated.curve(for: "extended", probe: readable, preferences: curves).evaluate(at: b) == b)
        #expect(updated.state(at: updated.master).individual == nil)
    }
    restored.prioritize("extended")
    #expect(restored.master == 0.13 && restored.level(for: "primary") == 0.72)
    let samePosition = restored.select(restored.master)
    #expect(samePosition && !restored.isSplit && restored.level(for: "primary") == 0.13)
}

@Test func separateBrightnessRejoinsAtBothEndpointsButNeverRewritesHeldKeys() {
    for endpoint in [0.0, 1] {
        var desk = Desk(monitors: ["a": readable, "b": readable, "c": readable], curves: Curves(), saved: [:], main: "b")
        _ = desk.select(endpoint)
        _ = desk.select(0.31, for: "a")
        _ = desk.select(0.57, for: "c")
        #expect(desk.level(for: "a") == 0.31 && desk.master == endpoint && desk.level(for: "c") == 0.57)
        let delta = endpoint == 0 ? BrightnessShortcut.arrowDown.step : BrightnessShortcut.arrowUp.step
        let sync = desk.select(desk.master + delta)
        let held = desk.select(desk.master + delta)
        #expect(sync && !held && !desk.isSplit && desk.level(for: "c") == endpoint)
    }
}

@Test func separateBrightnessOnASingleMonitorHasOnlyOneReference() {
    var desk = Desk(monitors: ["solo": readable], curves: Curves(), saved: [:], main: "solo")
    let previous = desk.master
    let rejected = desk.select(1, for: "old")
    let invalid = desk.select(.nan, for: "solo")
    let changed = desk.select(0.24, for: "solo")
    #expect(rejected == nil && invalid == nil && changed == previous && !desk.isSplit && desk.master == 0.24)
    _ = desk.select(desk.master + BrightnessShortcut.arrowUp.step)
    #expect(desk.level(for: "solo") == 0.24 + 1.0 / 16)
}

@Test func separateBrightnessIsLimitedPerMonitorOnRestoreAndDoesNotLeakAcrossDesks() {
    let pair = ["primary": readable, "peer": readable]
    var desk = Desk(monitors: pair, curves: Curves(), saved: [:], main: "primary")
    _ = desk.select(0.38, for: "primary")
    _ = desk.select(0.67, for: "peer")
    let saved = [desk.id:desk.state(at: desk.master)]
    let dim = ProbeResult(backend: .ddcReadWrite, hardware: 0.04, maximum: 100)
    var restored = Desk(monitors: pair, curves: Curves(), saved: saved, main: "primary")
    restored.limitRestore(to: dim, using: .linear, for: "peer")
    #expect(restored.master == 0.38 && dim.ddcValue(restored.level(for: "peer")) == 4)
    let solo = Desk(monitors: ["peer": readable], curves: Curves(), saved: saved)
    let switched = Desk(monitors: ["primary": .gammaFallback, "peer": readable], curves: Curves(), saved: saved)
    #expect(!solo.isSplit && !solo.restored && !switched.restored && !switched.isSplit)
    var group = WakeGroup(desk: restored, routes: pair.mapValues(\.backend), deadline: .now.advanced(by: .seconds(6)))
    var early = group.resume(["primary": readable])!
    _ = early.select(0.2, for: "primary")
    group.select(0.2, for: "primary", from: restored.master)
    let joined = group.resume(pair)
    #expect(early.persistentID == nil && joined?.master == 0.2)
    #expect(joined?.level(for: "peer") == restored.level(for: "peer"))
    group.select(0.4, from: 0.2)
    let shared = group.resume(pair)
    #expect(shared?.isSplit == false && shared?.master == 0.4)
}

@Test func separateBrightnessDuringWakeNeverExportsAnEarlyCeilingOrLosesInterruptedDrags() throws {
    let pair = ["primary": readable, "peer": readable]
    let desk = Desk(monitors: pair, curves: Curves(), saved: ["peer+primary": .init(level: 0.8)], main: "primary")
    let night = ProbeResult(backend: .ddcReadWrite, hardware: 0.2, maximum: 100)
    var group = WakeGroup(desk: desk, routes: pair.mapValues(\.backend), deadline: .now.advanced(by: .seconds(6)))
    let first = group.resume(["primary": night])
    var early = try #require(first)
    early.limitRestore(to: night, using: .linear, for: "primary")
    #expect(early.master < 0.21)
    group.select(0.46, for: "primary", from: early.master)
    group.select(0.41, for: "primary", from: 0.46)
    #expect(group.catchUp("primary") == .limitOnly)
    group.interrupted("primary")
    let pairAgain = group.resume(pair)
    let joined = try #require(pairAgain)
    #expect(joined.master == 0.41 && joined.level(for: "peer") == 0.8)
    #expect(group.catchUp("primary") == .gesture(increasing: true))
    #expect(group.catchUp("peer") == .saved)
    group.select(0.5, from: 0.41)
    group.select(0.26, for: "primary", from: 0.5)
    let pending = group.resume(pair)
    #expect(pending?.level(for: "peer") == 0.5 && pending?.master == 0.26)
}

@Test func separateBrightnessMainDownCanStillRaiseTheUntouchedPeer() {
    let pair = ["primary": readable, "peer": writeOnly]
    var desk = Desk(monitors: pair, curves: Curves(), saved: [:], main: "primary")
    _ = desk.select(0.8, for: "primary")
    var group = WakeGroup(desk: desk, routes: pair.mapValues(\.backend), deadline: .now.advanced(by: .seconds(6)))
    let next = desk.master + BrightnessShortcut.down.step
    group.select(next, from: desk.master)
    #expect(group.catchUp("peer") == .gesture(increasing: true))
    #expect(group.catchUp("primary") == .gesture(increasing: false))
    let resumed = group.resume(pair)
    #expect(resumed?.level(for: "peer") == next && resumed?.master == next)
}

@Test func sharedWakeAfterIndependentMainEditUsesTheUntouchedPeersStartingLevel() throws {
    let pair = ["primary": readable, "peer": readable]
    let desk = Desk(monitors: pair, curves: Curves(), saved: ["peer+primary": .init(level: 0.2)], main: "primary")
    var group = WakeGroup(desk: desk, routes: pair.mapValues(\.backend), deadline: .now.advanced(by: .seconds(6)))
    group.select(0.8, for: "primary", from: 0.2)
    group.select(0.5, from: 0.8)
    #expect(group.catchUp("peer") == .gesture(increasing: true))
    #expect(group.catchUp("primary") == .gesture(increasing: false))
    let joined = group.resume(pair)
    #expect(joined?.master == 0.5 && joined?.isSplit == false)
}

@Test func interruptedSharedWakeUsesThePhysicalReferenceOfEachPanel() throws {
    let pair = ["primary": readable, "peer": readable]
    let desk = Desk(monitors: pair, curves: Curves(), saved: ["peer+primary": .init(level: 0.8)], main: "primary")
    var group = WakeGroup(desk: desk, routes: pair.mapValues(\.backend), deadline: .now.advanced(by: .seconds(6)))
    group.select(0.1, for: "primary", from: 0.8)
    group.select(0.1625, from: 0.1)
    group.sent(to: "primary")
    group.interrupted("primary")
    #expect(group.catchUp("primary") == .gesture(increasing: true))
    #expect(group.catchUp("peer") == .gesture(increasing: false))
    #expect(group.catchUp("primary", limitedTo: 0.08) == .gesture(increasing: false))
}

@Test func wakeGuardOutlivesAProvisionalCGKeyWithoutAuthorizingASoloWrite() {
    let probes = ["a": readable, "b": readable]
    let saved = DeskState(level: 0.1, routes: "DD")
    let pair = Desk(monitors: probes, curves: Curves(), saved: ["a+b": saved])
    let now = ContinuousClock.now
    var group = WakeGroup(desk: pair, routes: probes.mapValues(\.backend), deadline: now.advanced(by: .seconds(6)),
                          provisional: ["cg-a", "cg-b"])
    #expect(group.covers(["cg-a"], reported: 2, now: now))
    #expect(group.isProvisional("cg-a") && !group.isProvisional("a"))
    group.invalidateScene()
    #expect(group.covers(["a"], reported: 1, now: now))
    #expect(!group.covers(["cg-other"], reported: 1, now: now))
    #expect(group.resume(["a": readable]) == nil)
    let solo = Desk(monitors: ["a": readable], curves: Curves(), saved: ["a": .init(level: 1)], connected: group.routes.count)
    #expect(solo.partial && !solo.restored)
    let held = pair.carrying(["a":0.25, "b":0.25])
    let joined = Desk(monitors: probes, curves: Curves(), saved: [pair.id:held], recall: false)
    #expect(!joined.restored && joined.heldScales["b"] == 0.25)
}

@Test func splitDeskRejectsNonfiniteSharedInputWithoutResynchronizing() {
    var desk = Desk(monitors: ["a": readable, "b": readable], curves: Curves(), saved: [:], main: "a")
    _ = desk.select(0.36, for: "b")
    let previous = desk.state(at: desk.master)
    for bad in [Double.nan, .infinity, -.infinity] {
        let accepted = desk.select(bad)
        #expect(!accepted && desk.state(at: desk.master) == previous)
    }
}

@Test func splitAfterSharedAtLimitForgetsPriorPeerLevelsWithoutMutatingTheWakeSnapshot() {
    var desk = Desk(monitors: ["a": readable, "b": readable, "c": readable], curves: Curves(), saved: [:], main: "a")
    _ = desk.select(1)
    _ = desk.select(0.25, for: "b")
    let snapshot = desk
    let rejoined = desk.select(1)
    #expect(rejoined && !desk.isSplit && desk.state(at: 1).individual == nil)
    _ = desk.select(0.6, for: "c")
    #expect(desk.level(for: "b") == 1 && desk.master == 1 && desk.level(for: "c") == 0.6)
    #expect(snapshot.level(for: "b") == 0.25 && snapshot.level(for: "c") == 1)
}

@Test func separateBrightnessStartsFromCalibratedReadingsInsteadOfTheDimmestPeer() {
    let dim = ProbeResult(backend: .ddcReadWrite, hardware: 0.04, maximum: 100)
    var prefs = Curves()
    prefs.displays = ["b": .linear, "a": .linear]
    var desk = Desk(monitors: ["b": dim, "a": readable], curves: prefs, saved: [:], main: "a")
    #expect(desk.master == 0.82 && desk.level(for: "b") == 0.04)
    _ = desk.select(0.45)
    #expect(desk.level(for: "b") == 0.45 && desk.level(for: "a") == 0.45)
}

@Test func uncalibratedMainJoinsAtTheDimmestKnownReferenceWithoutOverwritingPeers() {
    var curves = Curves()
    curves.displays = ["a": .linear, "z": .linear]
    let night = ProbeResult(backend: .ddcReadWrite, hardware: 0.08, maximum: 100)
    let desk = Desk(monitors: ["z": night, "new": readable, "a": readable], curves: curves, saved: [:], main: "new")
    #expect(desk.isSplit && desk.master == 0.08 && desk.level(for: "z") == 0.08)
    #expect(desk.level(for: "a") == 0.82)
    let anchored = desk.curve(for: "new", probe: readable, preferences: curves)
    #expect(anchored.evaluate(at: desk.master) == 0.82)
}

@Test func staleDeskCannotRaiseHardwareAfterAnExternalNightAdjustment() {
    let setup = "a+b"
    let stale = DeskState(level: 0.5, anchors: ["a":0.38, "b":0.82], pivot: 0.5, routes: "DD")
    let night = ["a": ProbeResult(backend: .ddcReadWrite, hardware: 0.01, maximum: 100),
                 "b": ProbeResult(backend: .ddcReadWrite, hardware: 0.03, maximum: 100)]
    let preferences = Curves()
    func reconnect(_ state: DeskState, order: [String]) -> Desk {
        var desk = Desk(monitors: night, curves: preferences, saved: [setup:state])
        for key in order {
            let probe = night[key]!
            desk.limitRestore(to: probe, using: desk.curve(for: key, probe: probe, preferences: preferences))
        }
        return desk
    }
    var capped = reconnect(stale, order: ["a", "b"])
    #expect(capped.master == reconnect(stale, order: ["b", "a"]).master)
    #expect((0.0475...0.06).contains(capped.master))
    for (key, probe) in night {
        let value = capped.curve(for: key, probe: probe, preferences: preferences).evaluate(at: capped.master)
        #expect(probe.ddcValue(value) == (key == "a" ? 1 : 3))
    }
    let adjusted = capped.select(0.5)
    #expect(adjusted)
    #expect(capped.state(at: capped.master) == stale)
    let recent = capped.state(at: 0.047512755102040886)
    #expect(reconnect(recent, order: ["a","b"]).master == recent.level)
    let darker = capped.state(at: 0.01)
    #expect(reconnect(darker, order: ["a","b"]).master == darker.level)
}

@Test func softwareAnchorNeverRaisesADimmerLiveScaleOnRejoin() {
    let panel = ProbeResult.gammaFallback
    let known = Desk(monitors: ["a": panel], curves: Curves(), saved: [:])
    let desk = Desk(monitors: ["a": panel], curves: Curves(), saved: ["a": known.carrying(["a":0.8])],
                    softwareScales: ["a":0.2], recall: false)
    let curve = desk.curve(for: "a", probe: panel, preferences: Curves())
    #expect(curve.output(for: desk.master - 0.01, supportsHardware: false).gammaScale < 0.2)
}

@Test func extremelySteepRestoreRetainsTheCurrentDeviceStep() {
    let panel = ProbeResult(backend: .ddcReadWrite, hardware: 0.5, maximum: 100)
    let curve = CalibrationCurve(points: [.init(x: 0, y: 0), .init(x: 1e-11, y: 1), .init(x: 1, y: 1)])
    var desk = Desk(monitors: ["a": panel], curves: Curves(), saved: ["a": .init(level: 1e-11)])
    desk.limitRestore(to: panel, using: curve)
    #expect(panel.ddcValue(curve.evaluate(at: desk.master)) == 50)
}

@Test func aPlateauOrAnUnreachableFloorCannotBlackOutAPeer() throws {
    let panel = ProbeResult(backend: .ddcReadWrite, hardware: 0, maximum: 100)
    let peer = ProbeResult(backend: .ddcReadWrite, hardware: 0.7, maximum: 100)
    let state = DeskState(level: 0.7, routes: "DD")
    let original = Desk(monitors: ["a": panel, "b": peer], curves: Curves(), saved: ["a+b": state])
    var desk = original
    desk.limitRestore(to: panel, using: try Curves.parse(["0","0","0","50","100"]))
    #expect((0.5...0.55).contains(desk.master))
    desk = original
    desk.limitRestore(to: panel, using: try Curves.parse(["30","40","50","70","90"]))
    #expect(desk.master == 0.7)
    let saved = DimmingHandoff(reference: 0.3, initialScale: 0.2)
    #expect(saved.heldScale(at: panel.hardware) == 0.2)
    #expect(DimmingHandoff(reference: nil, initialScale: 0.01).heldScale(at: 0) == nil)
}

@Test @MainActor func nativeDeskHonorsLiveBrightnessEvenBelowTheCalibratedMinimum() throws {
    let current = ProbeResult(backend: .nativeDisplayServices, hardware: 0.06, maximum: 100)
    let saved = DeskState(level: 0.9, routes: "N")
    var desk = Desk(monitors: ["apple": current], curves: Curves(), saved: ["apple": saved])
    var linear = desk
    linear.limitRestore(to: current, using: .linear)
    #expect(abs(linear.master - 0.06) < 0.00001)
    let panel = Candidate(display: 0, identity: .init(vendor: 1, model: 2, serial: 3),
                          key: "apple", name: "Panel", bus: nil, native: current.hardware, mirrored: false)
    let link = Link(panel, .init(probe:current, detail:""), io:LuminanceIO())
    let night = DimmingHandoff(reference: 0.06, initialScale: 0.5)
    link.gamma.handoff = night
    link.curve = try Curves.parse(["30","40","50","70","90"])
    desk.limitRestore(to: current, using: link.curve)
    #expect(desk.master == 0.9)
    link.restore(desk.master, handoff: nil)
    link.apply(desk.master - 1.0 / 16, increasing: false)
    link.apply(0, increasing: false)
    #expect(link.status(at: 0).contains("holding 6.00%"))
    #expect(link.gamma.handoff == night)
    #expect(link.currentProbe.hardware == 0.06)
}

@Test func holdingPastTheEndDoesNotRewriteTheSameBrightnessAfterSaving() {
    var desk = Desk(monitors: ["b": readable], curves: Curves(), saved: [:])
    let first = desk.select(desk.initial)
    #expect(first)
    for (delta, endpoint) in [(0.0625, 1.0), (-0.015625, 0.0)] {
        for _ in 0..<64 { _ = desk.select(desk.master + delta) }
        #expect(desk.master == endpoint)
        let saved = [desk.id:desk.state(at: desk.master)]
        let repeated = desk.select(desk.master + delta)
        #expect(!repeated)
        var known = Desk(monitors: ["b": readable], curves: Curves(), saved: saved)
        let held = known.select(known.master + delta)
        #expect(!held)
        let reversed = known.select(known.master - delta)
        #expect(reversed && known.master == endpoint - delta)
    }
}

@Test func staggeredWakeDoesNotFlashASavedBrightSoloDesk() {
    let night = ProbeResult(backend: .ddcReadWrite, hardware: 0.08, maximum: 100)
    let prefs = Curves()
    let solo = Desk(monitors: ["b": night], curves: prefs, saved: [:])
    let pair = Desk(monitors: ["b": night, "a": writeOnly], curves: prefs, saved: [:])
    let saved = [solo.id:solo.state(at: 1), pair.id:pair.state(at: 0.12)]
    let early = Desk(monitors: ["b": night], curves: prefs, saved: saved, connected: 2)
    #expect(early.partial && !early.restored)
    let curve = early.curve(for: "b", probe: night, preferences: prefs)
    #expect((curve.evaluate(at: early.initial) * Double(night.maximum)).rounded() == 8)
    let awake = Desk(monitors: ["a": writeOnly, "b": night], curves: prefs, saved: saved, connected: 2)
    #expect(!awake.partial && awake.restored && awake.initial == 0.12)
    let unplugged = Desk(monitors: ["b": night], curves: prefs, saved: saved, connected: 1)
    #expect(!unplugged.partial && unplugged.restored && unplugged.initial == 1)
}

@Test func wakeGroupKeepsThePairWhenMacOSReportsOnlyOneConnectedDisplay() throws {
    let now = ContinuousClock.now
    let night = ProbeResult(backend: .ddcReadWrite, hardware: 0.01, maximum: 100)
    let pair = ["a": night, "b": readable]
    var curves = Curves()
    curves.desks["a"] = ["a": .defaultPerceptual]
    curves.desks["a+b"] = ["a": .linear]
    let saved = ["a": DeskState(level: 1), "a+b": DeskState(level: 0.01, routes: "DD")]
    let desk = Desk(monitors: pair, curves: curves, saved: saved)
    var group = WakeGroup(desk: desk, routes: pair.mapValues(\.backend), deadline: now.advanced(by: .seconds(6)))
    #expect(group.covers([], reported: 0, now: now))
    #expect(group.covers(["a"], reported: 1, now: now.advanced(by: .seconds(3))))
    let firstScreen = group.resume(["a": night])
    let early = try #require(firstScreen)
    #expect(early.persistentID == nil && early.master == 0.01)
    #expect(early.curve(for: "a", probe: night, preferences: curves) == .linear)
    #expect(early.recall(for: 1, occupied: false, fresh: true, waiting: [:]) == .limitOnly)
    #expect(group.resume(pair) == nil)
    group.select(0.35, from: early.master)
    group.sent(to: "a")
    group.select(0.17, from: 0.35)
    group.sent(to: "a")
    #expect(group.covers(["b", "a"], reported: 2, now: now.advanced(by: .seconds(4))))
    let reconnected = group.resume(pair)
    let joined = try #require(reconnected)
    #expect(joined.persistentID == desk.id && joined.master == 0.17)
    #expect(group.catchUp("b") == .gesture(increasing: true))
    #expect(group.catchUp("a") == .limitOnly)
    var occupied = group
    let waiting = occupied.resume(["a": night, "b": .gammaFallback], occupied: ["b"])
    let provisional = try #require(waiting)
    #expect(provisional.partial && provisional.persistentID == nil && provisional.master == 0.17)
    #expect(occupied.resume(pair)?.master == 0.17)
    group.interrupted("a")
    #expect(group.catchUp("a") == .gesture(increasing: true))
    var reconfigured = group
    reconfigured.invalidateScene()
    #expect(reconfigured.covers(["a"], reported: 1, now: now))
    #expect(reconfigured.resume(pair) == nil)
    var swapped = group
    #expect(swapped.resume(["a": night, "new": readable]) == nil)
    #expect(group.resume(["a": night, "b": .gammaFallback]) == nil)
    #expect(group.resume(pair) == nil)
}

@Test func wakeGroupPreservesAFirstExplicitSetAndLimitsNewerPhysicalReadings() throws {
    let start = ProbeResult(backend: .ddcReadWrite, hardware: 0.1, maximum: 100)
    let pair = ["a": readable, "b": start]
    var curves = Curves()
    curves.displays = ["a": .linear, "b": .linear]
    let desk = Desk(monitors: pair, curves: curves, saved: [:])
    var group = WakeGroup(desk: desk, routes: pair.mapValues(\.backend), deadline: .now.advanced(by: .seconds(6)))
    let firstScreen = group.resume(["a": readable])
    var early = try #require(firstScreen)
    let first = early.select(0.1)
    let repeatSet = early.select(0.1)
    #expect(first && !repeatSet)
    group.select(0.5, from: 0.1)
    group.sent(to: "a")
    let reconnected = group.resume(["a": start, "b": start])
    var joined = try #require(reconnected)
    if group.catchUp("a").limitsMaster { joined.limitRestore(to: start, using: .linear) }
    #expect(start.ddcValue(joined.master) == 10)
    group.select(0.03, from: 0.5)
    #expect(group.catchUp("b") == .gesture(increasing: false))
}

@Test func wakeGroupRetriesOnlyInterruptedBrightnessWrites() {
    var writes = BacklightWrites(probe: readable)
    guard case .writeNow(let target) = writes.submit(.init(hardware: 0.4, gammaScale: 1), now: 0) else {
        Issue.record("Expected a brightness transfer")
        return
    }
    #expect(writes.hasPendingWrite)
    _ = writes.finished(target, result: .applied, now: 0.01)
    #expect(!writes.hasPendingWrite)
    _ = writes.submit(.init(hardware: 0.2, gammaScale: 1), now: 0.02)
    #expect(writes.hasPendingWrite)
    writes.cancel()
    #expect(!writes.hasPendingWrite)
}

@Test func wakeGroupExpiresOnASoloMoveAndRejectsAnUnfamiliarDeskImmediately() {
    let now = ContinuousClock.now
    let pair = ["a": writeOnly, "b": readable]
    let desk = Desk(monitors: pair, curves: Curves(), saved: [:])
    let limit = now.advanced(by: .seconds(6))
    let group = WakeGroup(desk: desk, routes: pair.mapValues(\.backend), deadline: limit)
    #expect(!group.covers(["b"], reported: 1, now: limit))
    #expect(!group.covers(["solo"], reported: 1, now: now))
    #expect(!group.covers(["b", "new"], reported: 2, now: now))
    #expect(!group.covers(["b"], reported: 3, now: now))
    let solo = Desk(monitors: ["b": readable], curves: Curves(), saved: ["b": .init(level: 0.32)])
    #expect(solo.persistentID == "b" && solo.master == 0.32)
}

@Test func anAwakeSubsetCanUseMonitorCalibrationButCannotSeeOrReplaceASoloScene() {
    var settings = Curves()
    settings.displays["b"] = .linear
    settings.desks["b"] = ["b": .defaultPerceptual]
    let early = Desk(monitors: ["b": readable], curves: settings, saved: [:], connected: 2)
    #expect(early.persistentID == nil)
    #expect(abs(early.initial - 0.82) < 1e-8)
    #expect(early.curve(for: "b", probe: readable, preferences: settings) == .linear)
    let solo = Desk(monitors: ["b": readable], curves: settings, saved: [:], connected: 1)
    #expect(solo.persistentID == "b")
    #expect(solo.curve(for: "b", probe: readable, preferences: settings) == .defaultPerceptual)
}

@Test func softwareFallbackMustNotRestoreFullBacklightAfterSwitchingCable() {
    let soft = Desk(monitors: ["b": .gammaFallback], curves: Curves(), saved: [:])
    let hardware = Desk(monitors: ["b": readable], curves: Curves(), saved: [soft.id: soft.state(at: 1)])
    #expect(!hardware.restored)
    #expect(hardware.initial < 1)
}

@Test func nativeReferenceAnchorsTheOtherPanelAtItsActualLevel() {
    let native = ProbeResult(backend: .nativeDisplayServices, hardware: 0.32, maximum: 100)
    let desk = Desk(monitors: ["apple": native, "b": readable], curves: Curves(), saved: [:])
    #expect(desk.initial == 0.32)
    #expect(desk.curve(for: "b", probe: readable, preferences: Curves()).evaluate(at: desk.initial) == 0.82)
}

@Test func deskResolutionAndNightCurve() throws {
    var curves = Curves()
    let curve = try Curves.parse(["-60", "0", "25", "60", "95"])
    curves.displays["b"] = .defaultPerceptual
    curves.desks["a+b"] = ["b": curve]
    let legacy = try JSONDecoder().decode([String: DeskState].self, from: Data(#"{"a+b":0.31}"#.utf8))
    let desk = Desk(monitors: ["a": writeOnly, "b": readable], curves: curves, saved: legacy)
    #expect(desk.initial == 0.31)
    let night = desk.curve(for: "b", probe: readable, preferences: curves).output(for: 0, supportsHardware: true)
    #expect(night.hardware == 0 && abs(night.gammaScale - 0.4) < 0.0001)
    #expect(curves.curve(for: "b", setup: "b")?.evaluate(at: 0) == 0)
    #expect(throws: BridgeError.self) { try Curves.parse(["1","3","2","4","5"]) }
    #expect(throws: BridgeError.self) { try Curves.parse(["-90","0","1","2","3"]) }
    #expect(throws: BridgeError.self) { try Curves.parse(["0","1","nan","75","100"]) }
}

@Test func delayedPeerEchoDoesNotReverseANewerGesture() {
    var echo = Echoes()
    echo.record(0.3, now: 0)
    echo.record(0.5, now: 0.1)
    let events = [(0.4999, 0.15), (0.3001, 0.25), (0.3, 0.3)]
    let suppressed = events.map { echo.consume($0.0, now: $0.1) }
    #expect(suppressed == [true, true, false])
    echo.record(0.6, now: 1)
    let expired = echo.consume(0.6, now: 2)
    #expect(!expired)
}

@Test @MainActor func malformedCommandsCannotDriveTheDisplays() throws {
    #expect(try Bridge.amount("-6.25", signed: true) == -0.0625)
    for invalid in ["-1", "101", "nan", "inf", "-inf", ""] {
        #expect(throws: BridgeError.self) { try Bridge.amount(invalid, signed: false) }
    }
}

@Test func unstableBusCannotStartAContinuousProbeLoopOrDisableAnotherScreen() {
    var recovery = Recovery()
    recovery.failed(1)
    #expect(!recovery.disabled(1))
    recovery.failed(1)
    #expect(recovery.disabled(1))
    #expect(!recovery.disabled(2))
    let attempts = [recovery.needsProbe(2), recovery.needsProbe(2)]
    #expect(attempts == [true, false])
    recovery.retain([2])
    #expect(!recovery.disabled(1))
    let reconnected = recovery.needsProbe(1)
    #expect(reconnected)
}

@Test @MainActor func nativeControlCanArriveAndLeaveWithoutAVideoReconnect() async {
    func candidate(_ level: Double?) -> Candidate {
        Candidate(display: 7, identity: .init(vendor: 1, model: 2, serial: 3), key: "panel",
                  name: "Panel", bus: nil, native: level, mirrored: false)
    }
    let offline = candidate(nil), online = candidate(0.35)
    #expect(!offline.sameConnection(as: online))
    #expect(online.sameConnection(as: candidate(0.8)))
    let probes = LuminanceIO<LumaBridge.Port>()
    let fallback = await offline.detect(Curves(), using: probes, ddcDisabled: true)
    #expect(fallback.probe.backend == .gammaFallback)
    let native = await online.detect(Curves(), using: probes, ddcDisabled: true).probe
    #expect(native.backend == .nativeDisplayServices && native.hardware == 0.35)
    let saved = Desk(monitors: ["panel": .gammaFallback], curves: Curves(), saved: [:]).state(at: 1)
    let desk = Desk(monitors: ["panel": native], curves: Curves(), saved: ["panel": saved])
    #expect(!desk.restored && desk.initial == 0.35)
    let legacy = Desk(monitors: ["panel": native], curves: Curves(), saved: ["panel": DeskState(level: 1)])
    #expect(!legacy.restored && legacy.initial == 0.35)
}

@Test @MainActor func aStalledProbeCannotHoldUpAnotherMonitorOrStartCompetingReads() async throws {
    struct Bus: Identifiable, Sendable { let id: Int }
    let probes = LuminanceIO<Bus>()
    let stalled = Bus(id: 1)
    let release = DispatchSemaphore(value: 0)
    let (events, signal) = AsyncStream<Bool>.makeStream()
    let slow = await probes.probe(stalled, limit: .milliseconds(10)) { transfer in
        _ = release.wait(timeout: .now() + 2)
        signal.yield(transfer.stopped)
        return .init(probe: readable, detail: "")
    }
    #expect(slow.probe.backend == .gammaFallback && slow.retry)
    let samePort = await probes.probe(stalled) { _ in .init(probe: writeOnly, detail: "") }
    let independent = await probes.probe(Bus(id: 2)) { _ in .init(probe: readable, detail: "") }
    #expect(samePort.occupied)
    let waiting = probes.afterRelease(of: stalled) { signal.finish() }
    try #require(waiting)
    release.signal()
    var stopped: [Bool] = []
    for await flag in events { stopped.append(flag) }
    #expect(stopped == [true])
    let recovered = await probes.probe(stalled) { _ in .init(probe: readable, detail: "") }
    #expect(recovered.probe.hardware == 0.82)
    #expect(samePort.probe.backend == .gammaFallback)
    #expect(independent.probe.hardware == 0.82)
}

@Test @MainActor func aNewHandleToTheSamePortRespectsTheLastBrightnessWrite() async {
    struct Bus: Identifiable, Sendable { let id: Int; let handle: Int }
    let io = LuminanceIO<Bus>()
    let end = DispatchTime.now()
    io.didSet(Bus(id: 1, handle: 10), at: end)
    let result = await io.probe(Bus(id: 1, handle: 11)) { _ in
        #expect(DispatchTime.now() >= end + BacklightWrites.interval)
        return .init(probe: readable, detail: "")
    }
    #expect(result.probe.hardware == readable.hardware)
    #expect(io.reserved.isEmpty)
}

@Test @MainActor func aWriteOnThePreviousDeskDoesNotStallOrOverlapTheNextDesk() async throws {
    struct Bus: Identifiable, Sendable { let id: Int; let name: String }
    let io = LuminanceIO<Bus>()
    let old = Bus(id: 1, name: "old")
    let replacement = Bus(id: 1, name: "new")
    let other = Bus(id: 2, name: "peer")
    let release = DispatchSemaphore(value: 0)
    let limit = TransferLimit()
    let (events, signal) = AsyncStream<String>.makeStream()
    let started = io.begin(old, operation: {
        signal.yield("checking panel")
        _ = release.wait(timeout: .now() + 2)
        return limit.stopped ? "cancelled" : "wrote"
    }) { signal.yield($0) }
    try #require(started)
    var steps = events.makeAsyncIterator()
    #expect(await steps.next() == "checking panel")
    limit.cancel()
    let peer = await io.probe(other) { _ in .init(probe: readable, detail: "") }
    #expect(peer.probe.hardware == 0.82)
    let pending = await io.probe(replacement) { _ in .init(probe: writeOnly, detail: "") }
    #expect(pending.occupied && pending.probe.backend == .gammaFallback)
    #expect(io.reserved[1]?.name == "old")
    let queued = io.afterRelease(of: replacement) {
        signal.yield("retry")
        signal.finish()
    }
    try #require(queued)
    release.signal()
    #expect(await steps.next() == "cancelled")
    #expect(await steps.next() == "retry")
    let attached = await io.probe(replacement) { _ in .init(probe: writeOnly, detail: "") }
    #expect(attached.probe.backend == .ddcWriteOnly)
    #expect(io.reserved.isEmpty)
}

@Test func waitingForAnOldWriteDoesNotReplaceThePendingNightDeskWithASoftwareScene() throws {
    let dim = ProbeResult(backend: .ddcReadWrite, hardware: 0, maximum: 100)
    let old = Desk(monitors: ["night": dim, "peer": writeOnly], curves: Curves(), saved: [:])
    let full = old.state(at: 1)
    let waiting = Candidate.Detection.waiting(previous: dim)
    let interim = Desk(monitors: ["night": waiting.probe, "peer": writeOnly], curves: Curves(), saved: [old.id:full])
    #expect(interim.restored && interim.initial == 1)
    let later = interim.state(at: 0.8)
    let ready = Desk(monitors: ["night": dim, "peer": writeOnly], curves: Curves(), saved: [old.id:later])
    #expect(ready.restored && ready.initial == 0.8)
}

@Test func explicitWakeAdjustmentOverridesOnlyTheVerifiedWaitingPanel() {
    let dim = ProbeResult(backend: .ddcReadWrite, hardware: 0.1, maximum: 100)
    let awake = ProbeResult(backend: .ddcReadWrite, hardware: 0.6, maximum: 100)
    let saved = ["a+b": DeskState(level: 0.6, routes: "DD")]
    var desk = Desk(monitors: ["a": dim, "b": awake], curves: Curves(), saved: saved)
    let gesture: [UInt32: Bool] = [1:true]
    #expect(desk.recall(for: 1, occupied: true, fresh: true, waiting: gesture) == .hold)
    #expect(desk.recall(for: 1, occupied: false, fresh: false, waiting: gesture) == .hold)
    #expect(desk.recall(for: 1, occupied: false, fresh: true, waiting: gesture) == .gesture(increasing: true))
    #expect(desk.recall(for: 1, occupied: false, fresh: true, waiting: [1:false]) == .gesture(increasing: false))
    #expect(desk.recall(for: 2, occupied: false, fresh: true, waiting: gesture) == .hold)
    #expect(desk.master == 0.6)
    #expect(desk.recall(for: 1, occupied: false, fresh: false, waiting: [:]) == .limitOnly)
    #expect(desk.recall(for: 1, occupied: false, fresh: true, waiting: [:]) == .saved)
    desk.limitRestore(to: dim, using: .linear)
    #expect(dim.ddcValue(desk.master) == 10)
    let other = Desk(monitors: ["a": dim], curves: Curves(), saved: saved)
    #expect(other.recall(for: 1, occupied: false, fresh: true, waiting: gesture) == .hold)
}

@Test func completingAWakeCannotForgetTheFirstPanelsNightLevel() {
    let dim = ProbeResult(backend: .ddcReadWrite, hardware: 0.1, maximum: 100)
    let bright = ProbeResult(backend: .ddcReadWrite, hardware: 0.8, maximum: 100)
    let saved = ["a+b": DeskState(level: 0.8, routes: "DD")]
    func wake(secondReady: Bool) -> Desk {
        var desk = Desk(monitors: ["a": dim, "b": bright], curves: Curves(), saved: saved)
        for (id, probe) in [(UInt32(1), dim), (UInt32(2), bright)] {
            let action = desk.recall(for: id, occupied: id == 2 && !secondReady,
                                     fresh: id == 2 || !secondReady, waiting: [:])
            if action.limitsMaster { desk.limitRestore(to: probe, using: .linear) }
        }
        return desk
    }
    let first = wake(secondReady: false)
    let complete = wake(secondReady: true)
    #expect(first.master == complete.master)
    #expect(dim.ddcValue(complete.master) == 10)
    #expect(dim.ddcValue(complete.master - 1.0 / 16) < 10)
}

@Test @MainActor func aLateNativeControllerWaitsForDDCBeforeReleasingNightDimming() {
    let panel = Candidate(display: 0, identity: .init(vendor: 1, model: 2, serial: 3),
                          key: "night", name: "Panel", bus: nil, native: 0.5, mirrored: false)
    let waiting = Candidate.Detection.waiting(native: panel.native, previous: readable)
    let link = Link(panel, waiting, io: LuminanceIO())
    let night = DimmingHandoff(reference: 0.4, initialScale: 0.22)
    link.gamma.handoff = night
    link.restore(1, handoff: nil)
    #expect(link.gamma.handoff == night)
    #expect(link.backend == .nativeDisplayServices && link.currentProbe.hardware == 0.5)
    #expect(link.refreshNative(0.35))
    #expect(link.currentProbe.hardware == 0.35)
}

@Test @MainActor func sleepCancelsRemainingTransactionsOnAnInFlightProbe() async {
    struct Bus: Identifiable, Sendable { let id: Int }
    let probes = LuminanceIO<Bus>()
    let release = DispatchSemaphore(value: 0)
    let (events, signal) = AsyncStream<Bool>.makeStream()
    let probe = Task {
        await probes.probe(Bus(id: 1), limit: .seconds(5)) { transfer in
            signal.yield(transfer.stopped)
            _ = release.wait(timeout: .now() + 2)
            signal.yield(transfer.stopped)
            signal.finish()
            return .init(probe: readable, detail: "")
        }
    }
    var steps = events.makeAsyncIterator()
    let onStart = await steps.next()
    #expect(onStart == false)
    probe.cancel()
    let discarded = await probe.value
    release.signal()
    let afterSleep = await steps.next()
    #expect(afterSleep == true)
    #expect(discarded.probe.backend == .gammaFallback)
}

@Test func handingNightDimmingToHardwareNeverBrightensOnADownStep() {
    for level in [0.0, 0.6, 1.0] {
        var ramp = DimmingHandoff(reference: level, initialScale: 0.25)
        #expect(ramp.scale(at: level) == 0.25)
        let lower = max(0, level - 0.1)
        #expect(ramp.scale(at: lower) == 0.25)
        #expect(abs(ramp.scale(at: (1 + lower) / 2) - 0.625) < 0.0001)
        #expect(ramp.scale(at: 1) == 1)
    }
}

@Test func aReconnectedDeskKeepsAttenuationFromALateHardwareProbe() throws {
    let desk = Desk(monitors: ["b": readable], curves: Curves(), saved: [:])
    let inherited = DimmingHandoff(reference: 0.8, initialScale: 0.32)
    let state = desk.state(at: 0.8, dimming: ["b": inherited])
    let restored = try JSONDecoder().decode(DeskState.self, from: JSONEncoder().encode(state))
    var ramp = try #require(restored.dimming?["b"])
    #expect(ramp.scale(at: 0.7999) == 0.32)
    #expect(ramp.scale(at: 0.85) > 0.32)
    #expect(ramp.scale(at: 1) == 1)
}

@Test func restartingAfterLateDDCRestoresOnlyAttenuationNotTheOldHardwareTarget() throws {
    let desk = Desk(monitors: ["b": readable], curves: Curves(), saved: [:])
    let carried = desk.carrying(["b":0.22])
    let saved = try JSONDecoder().decode(DeskState.self, from: JSONEncoder().encode(carried))
    let dim = ProbeResult(backend: .ddcReadWrite, hardware: 0.13, maximum: 100)
    let restart = Desk(monitors: ["b": dim], curves: Curves(), saved: ["b": saved])
    #expect(!restart.restored && restart.heldScales["b"] == 0.22)
    #expect(abs(restart.initial - CalibrationCurve.defaultPerceptual.invert(targetY: 0.13)) < 0.001)
    let gesture = restart.state(at: 0.25)
    #expect(Desk(monitors: ["b": dim], curves: Curves(), saved: ["b": gesture]).restored)
    #expect(Desk(monitors: ["b": .gammaFallback], curves: Curves(), saved: ["b": saved]).heldScales.isEmpty)
}

@Test @MainActor func theDestinationDeskOverridesASurvivingPanelsDimming() {
    let display = Candidate(display: 0, identity: .init(vendor: 1, model: 2, serial: 3),
                            key: "panel", name: "Panel", bus: nil, native: 0.8, mirrored: false)
    let probe = ProbeResult(backend: .nativeDisplayServices, hardware: 0.8, maximum: 100)
    let link = Link(display, .init(probe: probe, detail: ""), io: LuminanceIO())
    link.gamma.handoff = .init(reference: 0.8, initialScale: 0.8)
    let destination = DimmingHandoff(reference: 0.8, initialScale: 0.2)
    link.restore(0.8, handoff: destination)
    #expect(link.gamma.handoff == destination)
    link.restore(0.8, handoff: nil)
    #expect(link.gamma.handoff == nil)
}

@Test @MainActor func nativeHandoffUsesThePostProbeReadingBeforeSyncingTheDesk() async {
    let display = Candidate(display: 0, identity: .init(vendor: 1, model: 2, serial: 3),
                            key: "panel", name: "Panel", bus: nil, native: 0.8, mirrored: false)
    let io = LuminanceIO<LumaBridge.Port>()
    let link = await Link(display, display.detect(Curves(), using: io), io: io)
    #expect(link.refreshNative(0.25))
    #expect(link.currentProbe.hardware == 0.25)
    #expect(link.receiveNative(0.8) == 0.8)
    #expect(!link.refreshNative(nil))
}

@Test func referencesAtEitherEndpointMustNotDiscardADimPeersAnchor() {
    let dim = ProbeResult(backend: .ddcReadWrite, hardware: 0.1, maximum: 100)
    for level in [0.0, 1.0] {
        let native = ProbeResult(backend: .nativeDisplayServices, hardware: level, maximum: 100)
        let desk = Desk(monitors: ["apple": native, "peer": dim], curves: Curves(), saved: [:])
        let curve = desk.curve(for: "peer", probe: dim, preferences: Curves())
        #expect(curve.evaluate(at: level) == 0.1)
        #expect(curve.evaluate(at: level == 0 ? 0.0625 : 0.9375) < 0.17)
    }
}

@Test func gammaScaleSurvivesAFailedBusAndSoftwareCurvesCannotDriveDDC() throws {
    var config = Curves()
    let soft = Curves.calibrationKey("b", .gammaFallback)
    let previous = Desk(monitors: ["b": readable], curves: config, saved: [:])
    let fallback = Desk(monitors: ["b": .gammaFallback], curves: config,
                        saved: ["b": previous.state(at: 0.3)], softwareScales: ["b": 0.36])
    let output = fallback.curve(for: "b", probe: .gammaFallback, preferences: config)
        .output(for: fallback.initial, supportsHardware: false)
    #expect(abs(output.gammaScale - 0.36) < 0.0001)
    config.displays[soft] = try Curves.parse(["85", "90", "96", "98", "100"])
    let restored = previous.curve(for: "b", probe: readable, preferences: config)
    #expect(abs(restored.evaluate(at: previous.initial) - 0.82) < 0.0001)
}

@Test func confirmingAWriteOnlyPanelInvalidatesOldFullBrightnessOnlyOnItsDesks() {
    var prefs = Curves()
    prefs.baselines = ["a":0.2]
    let full = DeskState(level: 1)
    let levels = Desk.excluding("a", from: ["a": full, "a+b": full, "a2+b": full])
    #expect(levels == ["a2+b": full])
    let desk = Desk(monitors: ["a": writeOnly], curves: prefs, saved: levels)
    #expect(!desk.restored)
    #expect(abs(desk.curve(for: "a", probe: writeOnly, preferences: prefs).evaluate(at: desk.initial) - 0.2) < 0.0001)
}

@Test func hotplugUsesLastAcknowledgedLevelNotThePowerOnReading() {
    var writes = BacklightWrites(probe: readable)
    guard case .writeNow(let target) = writes.submit(.init(hardware: 0.11, gammaScale: 1), now: 0) else {
        Issue.record("Expected first DDC adjustment")
        return
    }
    _ = writes.finished(target, result: .applied, now: 0.05)
    let current = ProbeResult(backend: readable.backend, hardware: writes.appliedLevel, maximum: readable.maximum)
    let desk = Desk(monitors: ["b": current, "new": writeOnly], curves: Curves(), saved: [:])
    let curve = desk.curve(for: "b", probe: current, preferences: Curves())
    #expect(curve.evaluate(at: desk.initial - 0.0625) < 0.11)
}

@Test func displayBrightnessSlotFollowsTheLiveSliderAcrossScreens() throws {
    let id = "controlcenter-display-brightness-slider"
    let secondaryRow = try #require(BrightnessSlot(identifier: id, enabled: false,
        frame: CGRect(x: -270, y: 610, width: 219, height: 14)))
    #expect(secondaryRow.panelFrame(primaryHeight: 1440) == CGRect(x: -270, y: 812, width: 219, height: 22))
    let above = try #require(BrightnessSlot(identifier: id, enabled: false,
        frame: CGRect(x: 880.5, y: -263, width: 212.5, height: 14)))
    #expect(above.panelFrame(primaryHeight: 900) == CGRect(x: 880.5, y: 1145, width: 212.5, height: 22))
}

@Test func displayBrightnessSlotTracksTheOpeningSpringUntilItReachesEitherPixelGrid() throws {
    let id = BrightnessSlot.identifier
    let moving = CGRect(x: -270.3655493141654, y: 610.3223480315821, width: 219.72777545274744, height: 14.046524458166516)
    let resting = CGRect(x: -270, y: 610, width: 219, height: 14)
    let retina = CGRect(x: 880.5, y: -263, width: 217.5, height: 14)
    for (frame, aligned) in [(moving, false), (resting, true), (retina, true), (resting.offsetBy(dx: 0.01, dy: 0), false)] {
        let slot = try #require(BrightnessSlot(identifier: id, enabled: false, frame: frame))
        #expect(slot.aligned == aligned)
    }
}

@Test func displayBrightnessSlotExtendsOnlyToItsPairedStepButtons() throws {
    let track = CGRect(x: -270, y: 610, width: 219, height: 14)
    let slot = try #require(BrightnessSlot(identifier: BrightnessSlot.identifier, enabled: false, frame: track))
    let left = CGRect(x: -291, y: 609, width: 16, height: 16)
    let right = CGRect(x: -46, y: 609, width: 17, height: 17)
    let row = slot.includingButtons(left: left, right: right)
    #expect(row.buttons == .leftToRight)
    #expect(row.track == track)
    #expect(row.panelFrame(primaryHeight: 1440) == CGRect(x: -292, y: 812, width: 264, height: 22))
    let spring = CGAffineTransform(scaleX: 1.00332, y: 1.00332)
    let opening = try #require(BrightnessSlot(identifier: BrightnessSlot.identifier, enabled: false, frame: track.applying(spring)))
    let pair = opening.includingButtons(left: left.applying(spring), right: right.applying(spring))
    #expect(pair.buttons == row.buttons)
    #expect(abs(pair.panelFrame(primaryHeight: 1440).width - 264 * spring.a) < 0.001)
    #expect(slot.includingButtons(left: right, right: left) == slot)
    #expect(slot.includingButtons(left: left, right: right.offsetBy(dx: 0, dy: 28)) == slot)
    #expect(slot.includingButtons(left: left.offsetBy(dx: -10, dy: 0), right: right) == slot)
    #expect(slot.includingButtons(left: left.insetBy(dx: -14, dy: -14), right: right) == slot)
    let unrelated = CGRect(x: -297, y: 606, width: 22, height: 22)
    #expect(slot.includingButtons(left: unrelated, right: right) == slot)
}

@Test func displayBrightnessSlotPreservesMirroredAndRetinaButtonPositions() throws {
    for (small, inset, width) in [(16.0, 1.0, 219.0), (15.5, 1.5, 217.5)] {
        let track = CGRect(x: inset == 1 ? 23 : 24, y: 4, width: width, height: 14)
        let slot = try #require(BrightnessSlot(identifier: BrightnessSlot.identifier, enabled: false, frame: track))
        let left = CGRect(x: inset, y: 3, width: 17, height: 17)
        let right = CGRect(x: 247, y: 3.5, width: small, height: small)
        let row = slot.includingButtons(left: left, right: right)
        #expect(row.buttons == .rightToLeft)
        #expect(row.panelFrame(primaryHeight: 100) == CGRect(x: 0, y: 78, width: 264, height: 22))
    }
}

@Test func displayBrightnessSlotLeavesWorkingAndUnrelatedControlsAlone() {
    let id = "controlcenter-display-brightness-slider"
    let rect = CGRect(x: 258, y: 350, width: 216, height: 14)
    let expanded = BrightnessSlot(identifier: id + "-123", enabled: false, frame: rect)
    #expect(expanded?.display == 123)
    #expect(BrightnessSlot(identifier: id + "-123", enabled: true, frame: rect) == nil)
    for other in ["controlcenter-sound-volume-slider", "controlcenter-keyboard-brightness-slider"] {
        #expect(BrightnessSlot(identifier: other, enabled: false, frame: rect) == nil)
    }
    #expect(BrightnessSlot(identifier: id, enabled: true, frame: rect) == nil)
    #expect(BrightnessSlot(identifier: id, enabled: nil, frame: rect) == nil)
    #expect(BrightnessSlot(identifier: id, enabled: false, frame: .zero) == nil)
    #expect(BrightnessSlot(identifier: id, enabled: false, frame: CGRect(x: 0, y: 0, width: 292, height: 64)) == nil)
}
