import CoreGraphics
import Testing
@testable import LumaBridge

@Test func brightnessPressAndSystemRepeatUseCurrentModifiers() {
    #expect(BrightnessKey.step(subtype: 8, data1: 0x0002_0A00, flags: []) == 1.0 / 16)
    #expect(BrightnessKey.step(subtype: 8, data1: 0x0003_0A00, flags: [.maskShift]) == -1.0 / 16)
    #expect(BrightnessKey.step(subtype: 8, data1: 0x0002_0A01, flags: []) == 1.0 / 16)
    #expect(BrightnessKey.step(subtype: 8, data1: 0x0002_0A00, flags: [.maskAlternate]) == nil)
    #expect(BrightnessKey.step(subtype: 8, data1: 0x0002_0A01, flags: [.maskShift, .maskAlternate]) == 1.0 / 64)
    #expect(BrightnessKey.step(subtype: 8, data1: 0x0003_0A01, flags: [.maskShift, .maskAlternate]) == -1.0 / 64)
}

@Test func brightnessDecoderIgnoresReleasesAndOtherSystemEvents() {
    for payload in [0x0002_0B00, 0x0003_0B01, 0x0002_0000, 0x0000_0A00, 0x0015_0A00, 0x0102_0A00] {
        #expect(BrightnessKey.step(subtype: 8, data1: payload, flags: []) == nil)
    }
    #expect(BrightnessKey.step(subtype: 7, data1: 0x0002_0A00, flags: []) == nil)
}

@Test func shortcutsRejectUnrelatedSystemActionsAndForeignClientIDs() {
    var scope = ShortcutScope()
    let up = scope.id(.up)
    #expect(scope.action(up)?.step == 1.0 / 16)
    #expect(scope.action(scope.id(.alternativeFineDown))?.step == -1.0 / 64)
    #expect(scope.action(Int(BrightnessShortcut.up.rawValue)) == nil)
    #expect(scope.action(up + 1) == nil) // Display Settings
    #expect(scope.action(-1) == nil)
    scope.advance()
    #expect(scope.action(up) == nil)
    #expect(scope.action(scope.id(.up)) == .up)
}

@Test func shortcutHoldIgnoresDuplicatePressesAndReleasesOfTheOtherKey() {
    var hold = BrightnessShortcutHold()
    #expect(hold.repeatStep() == nil)
    #expect(hold.press(.up) == 1.0 / 16)
    #expect(hold.press(.up) == nil)
    #expect(hold.repeatStep() == 1.0 / 16)
    #expect(hold.press(.down) == -1.0 / 16)
    #expect(hold.press(.up) == nil)
    #expect(hold.release(.up) == false)
    #expect(hold.repeatStep() == -1.0 / 16)
    #expect(hold.release(.down) == true)
    #expect(hold.repeatStep() == nil)
    #expect(hold.press(.down) == -1.0 / 16)
}

@Test func shortcutsCanAllBeHeldIndependently() {
    var hold = BrightnessShortcutHold()
    for key in BrightnessShortcut.allCases {
        #expect(hold.press(key) == key.step)
    }
    for key in BrightnessShortcut.allCases {
        #expect(hold.press(key) == nil)
    }
}

@Test func shortcutHoldStopsAtAFullSweepEvenWithoutARelease() {
    var hold = BrightnessShortcutHold()
    var change = hold.press(.up) ?? 0
    for _ in 0..<32 { change += hold.repeatStep() ?? 0 }
    #expect(change == 1)
    #expect(hold.repeatStep() == nil)
    #expect(hold.press(.up) == nil)
    #expect(hold.release(.up) == true)
    #expect(hold.press(.up) == 1.0 / 16)
    #expect(hold.repeatStep() == 1.0 / 16)
}

@Test func nativeFineRepeatsStopAtOneSweepWithoutHijackingDisplayPreferences() {
    var hold = BrightnessShortcutHold()
    #expect(hold.press(.fineDown) == -1.0 / 64)
    #expect(hold.release(.alternativeDown) == false)
    for _ in 1..<63 { #expect(hold.repeatStep() == -1.0 / 64) }
    #expect(hold.hasRepeats)
    #expect(hold.repeatStep() == -1.0 / 64)
    #expect(!hold.hasRepeats)
    #expect(hold.repeatStep() == nil)
    #expect(hold.release(.fineDown) == true)
    #expect(hold.press(.alternativeUp) == 1.0 / 16)
    #expect(hold.press(.arrowDown) == -1.0 / 16)
    #expect(hold.release(.alternativeUp) == false)
    #expect(hold.repeatStep() == -1.0 / 16)
    #expect(hold.release(.arrowDown) == true)
}
