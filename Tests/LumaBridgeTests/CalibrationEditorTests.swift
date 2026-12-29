import Foundation
import Testing
@testable import LumaBridge

private func calibrationSheet(peer: DisplayBackendKind = .ddcReadWrite) -> CalibrationSheet {
    let curve = CalibrationCurve(points: [
        .init(x: 0, y: 0), .init(x: 0.41, y: 0.38), .init(x: 1, y: 1)
    ])
    return CalibrationSheet(token: "session", level: 0.26, rows: [
        .init(id: 9, name: "LCD", main: true, backend: .ddcReadWrite, mirrored: false, curve: curve),
        .init(id: 1, name: "LCD", main: false, backend: peer, mirrored: false, curve: .linear)
    ])
}

@Test func calibrationEditorTargetsThePeerWithoutResamplingTheReference() throws {
    let sheet = calibrationSheet()
    let wire = try JSONEncoder().encode(sheet)
    var editor = CalibrationEditor(try JSONDecoder().decode(CalibrationSheet.self, from: wire))
    #expect(editor.handle(.character("-")) == .draw)
    #expect(editor.values(in: 1) == [0, 24, 50, 75, 100])
    #expect(editor.handle(.character(" ")) == .preview)
    #expect(editor.handle(.up) == .draw)
    #expect(editor.handle(.right) == .preview)
    #expect(editor.handle(.character("[")) == .preview)
    #expect(editor.handle(.character("r")) == .preview)
    #expect(editor.handle(.character(" ")) == .pause)
    #expect(editor.handle(.character("s")) == .save)
    let edits = try sheet.changes(sheet.rows.indices.flatMap { editor.values(in: $0).map { String($0) } }[...])
    #expect(edits[0] == nil)
    #expect(edits[1]?.evaluate(at: 0.25) == 0.24)
    #expect(editor.handle(.character("q")) == .cancel)
}

@Test func bufferedEditsPreviewOnlyTheFinalPointAndStopBeforeTheNextSessionAction() {
    typealias Key = CalibrationTerminal.Key
    var editor = CalibrationEditor(calibrationSheet())
    var keys: ArraySlice<Key> = [.right, .character("-"), .up, .up]
    _ = editor.handle(.character(" "))
    let preview = editor.edit(.character("+")) { keys.popFirst() }
    #expect(preview == .preview && keys.isEmpty && editor.live)
    #expect(editor.column == 2 && editor.row == 0 && editor.values(in: 1) == [0, 26, 49, 75, 100])
    keys = [.character(" "), .character("s"), .character("+")]
    let pause = editor.edit(.down) { keys.popFirst() }
    #expect(pause == .pause && !editor.live && keys.count == 2)
    let save = editor.edit(.character("+")) { keys.popFirst() }
    #expect(save == .save && editor.values(in: 1)[2] == 50 && keys.count == 1)
    let cancel = editor.edit(.cancel) { keys.popFirst() }
    #expect(cancel == .cancel && keys.count == 1)
}

@Test func groupedSaveCannotSkipTheInitialReadOrTheLastLiveEdit() {
    typealias Key = CalibrationTerminal.Key
    var editor = CalibrationEditor(calibrationSheet())
    var keys: ArraySlice<Key> = [.character(" "), .character("s")]
    let activate = editor.edit(.character("+")) { keys.popFirst() }
    #expect(activate == .preview && editor.live && keys == [.character("s")])
    let commit = editor.edit(.character("+")) { keys.popFirst() }
    #expect(commit == .previewThenSave && editor.values(in: 1)[1] == 27 && keys.isEmpty)
}

@Test func bufferedReversalsRespectEachMonotonicClampRatherThanSummingSteps() {
    var editor = CalibrationEditor(calibrationSheet())
    _ = editor.handle(.character(" "))
    var keys: ArraySlice<CalibrationTerminal.Key> = [.character("]"), .character("]"), .character("]"),
                                                   .character("]"), .character("]"), .character("-")]
    let result = editor.edit(.character("]")) { keys.popFirst() }
    #expect(result == .preview && editor.values(in: 1) == [0, 49, 50, 75, 100])
}

@Test func calibrationEditorLimitsAndReversesOnlyTheSelectedPoint() {
    var editor = CalibrationEditor(calibrationSheet())
    for _ in 0..<6 { _ = editor.handle(.character("]")) }
    #expect(editor.values(in: 1) == [0, 50, 50, 75, 100])
    #expect(!editor.notice.isEmpty)
    _ = editor.handle(.left)
    for _ in 0..<20 { _ = editor.handle(.character("[")) }
    #expect(editor.values(in: 1) == [-85, 50, 50, 75, 100])
    _ = editor.handle(.character("r"))
    #expect(!editor.dirty)
    _ = editor.handle(.up)
    _ = editor.handle(.right)
    _ = editor.handle(.character("+"))
    _ = editor.handle(.character("-"))
    #expect(!editor.dirty)
    #expect(editor.handle(.character("s")) == .cancel)
}

@Test func calibrationPreviewUsesTheSameNightAndSoftwareLimitsAsPlayback() throws {
    let sheet = calibrationSheet(peer: .gammaFallback)
    let outputs = try sheet.outputs(["-60", "25"])
    #expect(outputs[0].hardware == 0 && abs(outputs[0].gammaScale - 0.4) < 1e-10)
    #expect(outputs[1] == CalibrationCurve.linear.output(for: 0.25, supportsHardware: false))
    var editor = CalibrationEditor(sheet)
    _ = editor.handle(.left)
    _ = editor.handle(.character("-"))
    #expect(!editor.dirty)
    for invalid in [["21"], ["-90", "21"], ["20", "-1"], ["20", "nan"], ["20", "101"]] {
        #expect(throws: BridgeError.self) { try sheet.outputs(invalid[...]) }
    }
}

@Test func calibrationRejectsIncompleteOrCrossedRowsBeforeCommit() throws {
    let sheet = calibrationSheet(peer: .gammaFallback)
    let first = ["-20", "10", "30", "60", "80"]
    for last in [["0", "25"], ["-1", "20", "30", "40", "100"], ["0", "50", "30", "40", "100"]] {
        #expect(throws: BridgeError.self) { try sheet.changes((first + last)[...]) }
    }
    let saved = try sheet.changes((first + ["10", "10", "10", "80", "80"])[...])
    #expect(saved[0]?.output(for: 0, supportsHardware: true).gammaScale == 0.8)
    #expect(saved[1]?.evaluate(at: 0.4) == 0.1)
}

@Test func calibrationNarrowScreenKeepsMainAndSelectionAndEscapesDisplayNames() {
    var rows = calibrationSheet().rows
    for id in 10...16 {
        rows.append(.init(id: UInt32(id), name: "Screen\u{1B}[2J\n\r", main: false,
                          backend: .ddcWriteOnly, mirrored: false, curve: .linear))
    }
    rows.append(.init(id: .max, name: "Screen\u{1B}[2J", main: false,
                      backend: .ddcWriteOnly, mirrored: false, curve: .linear))
    var editor = CalibrationEditor(.init(token: "session", level: 1, rows: rows))
    for _ in rows { _ = editor.handle(.down) }
    _ = editor.handle(.character("-"))
    for (width, height) in [(56, 14), (64, 17), (80, 24)] {
        let lines = editor.lines(columns: width, rows: height)
        #expect(lines.count <= height)
        #expect(lines.contains { $0.contains("9 LCD") && $0.contains("Main") })
        #expect(lines.contains { $0.contains("4294967295") && $0.contains("DDC write-only") })
        for line in lines {
            let plain = line.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            #expect(plain.count < width)
            #expect(plain.rangeOfCharacter(from: .controlCharacters) == nil)
        }
    }
}

@Test func percentageTextMatchesDecimalRoundingAtBoundsAndEitherSideOfATie() {
    for precise in [false, true] {
        let format = precise ? "%.2f" : "%.1f"
        for midpoint in [-100.0, -85.0, -9.95, -0.005, -0.0, 0.125, 9.995, 99.95, 100, 123.45] {
            for value in [midpoint.nextDown, midpoint, midpoint.nextUp] {
                #expect(number(value, precise: precise) == String(format: format, value))
            }
        }
    }
}

@Test func calibrationEditorRedrawsWhenAnOtherwiseIgnoredKeyClearsANotice() {
    var editor = CalibrationEditor(calibrationSheet(peer: .gammaFallback))
    _ = editor.handle(.left)
    _ = editor.handle(.character("-"))
    #expect(editor.lines(columns: 64, rows: 14).contains { $0.contains("End of range.") })
    #expect(editor.handle(.character("x")) == .draw)
    #expect(!editor.lines(columns: 64, rows: 14).contains { $0.contains("End of range.") })
}

@Test func calibrationTerminalIgnoresPastesAndRecoversFromTruncatedEscapes() {
    var decoder = CalibrationTerminal.Decoder()
    let paste = "\u{1B}[200~- s\r\u{1B}[Aq\u{1B}[201~"
    #expect((paste + "\u{1B}OD").utf8.compactMap { decoder.accept($0) } == [.left])
    for byte in "\u{1B}]".utf8 { _ = decoder.accept(byte) }
    #expect(decoder.needsTimeout)
    #expect(decoder.timeout() == nil)
    #expect(decoder.accept(0x71) == .character("q"))
}

@Test func calibrationRefreshesTheHardwareCacheAndKeepsTemporaryGammaOutOfPlayback() {
    let panel = ProbeResult(backend: .ddcReadWrite, hardware: 0.8, maximum: 100)
    var writes = BacklightWrites(probe: panel)
    let level = BrightnessOutput(hardware: 0.8, gammaScale: 1)
    guard case .writeNow(let normal) = writes.submit(level, now: 0) else {
        Issue.record("Missing normal output")
        return
    }
    _ = writes.finished(normal, result: .applied, now: 0)
    func sample(_ probe: ProbeResult) -> Double? {
        let started = writes.beginSample()
        #expect(started)
        return writes.finishSample(probe, now: 0.1).0
    }
    #expect(sample(.gammaFallback) == nil)
    #expect(sample(.init(backend: .ddcReadWrite, hardware: 0.1, maximum: 255)) == nil)
    #expect(sample(.init(backend: .ddcReadWrite, hardware: 0.1, maximum: 100)) == 0.1)
    guard case .writeNow(let preview) = writes.submit(level, now: 1, temporary: true) else {
        Issue.record("Stale cached level suppressed a real adjustment")
        return
    }
    #expect(writes.hardwareWrite(for: preview) == 80)
    _ = writes.finished(preview, result: .applied, now: 1)
    #expect(writes.submit(level, now: 2) == .writeNow(normal))
    #expect(writes.hardwareWrite(for: normal) == nil)
}

@Test func calibrationFailureCannotDimTheDeskOrOverwriteNewerPhysicalChanges() {
    let original = BrightnessOutput(hardware: 0.2, gammaScale: 1)
    let temporary = BrightnessOutput(hardware: 0.6, gammaScale: 1)
    let probe = ProbeResult(backend: .ddcReadWrite, hardware: 0.6, maximum: 100)
    var writes = BacklightWrites(probe: probe)
    guard case .writeNow(let restore) = writes.submit(original, now: 0, temporary: true) else {
        Issue.record("Missing rollback")
        return
    }
    #expect(writes.finished(restore, result: .ddcFailed, now: 0.1) == .idle)
    #expect(writes.isClosed && !writes.hasPendingWrite)
    let rollback = CalibrationRestore(original: original, preview: temporary)
    #expect(rollback.matches(probe))
    #expect(!rollback.matches(.init(backend: .ddcReadWrite, hardware: 0.05, maximum: 100)))
    #expect(!rollback.matches(.gammaFallback))
}

@Test @MainActor func calibrationNativeFloatReadbackIsNotAnExternalGesture() {
    let panel = Candidate(display: 0, identity: .init(vendor: 1, model: 2, serial: 3),
                          key: "apple", name: "Panel", bus: nil, native: 0.26, mirrored: false)
    let probe = ProbeResult(backend: .nativeDisplayServices, hardware: 0.26, maximum: 100)
    let link = Link(panel, .init(probe: probe, detail: ""), io: LuminanceIO())
    #expect(link.receiveNative(Double(Float(0.26))) == nil)
    #expect(link.receiveNative(0.28) == 0.28)
}
