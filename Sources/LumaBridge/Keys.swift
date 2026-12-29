import AppKit
import Carbon.HIToolbox
import CoreGraphics

private let systemDefined = UInt32(NSEvent.EventType.systemDefined.rawValue)

enum BrightnessKey: UInt32 {
    case up = 2
    case down = 3

    static func step(subtype: Int16, data1: Int, flags: CGEventFlags) -> Double? {
        guard subtype == 8 else { return nil } // NX_SUBTYPE_AUX_CONTROL_BUTTONS
        let payload = UInt32(truncatingIfNeeded: data1)
        // Both the initial press and system autorepeats carry state 0x0A.
        guard ((payload >> 8) & 0xFF) == 0x0A, let key = Self(rawValue: payload >> 16) else { return nil }
        let fine: CGEventFlags = [.maskShift, .maskAlternate]
        let modifiers = flags.intersection(fine)
        // Option alone belongs to macOS (open Display settings).
        guard modifiers != .maskAlternate else { return nil }
        return key.step(fine: modifiers == fine)
    }

    func step(fine: Bool = false) -> Double {
        let amount = fine ? 1.0 / 64 : 1.0 / 16
        return self == .up ? amount : -amount
    }
}

// System brightness actions, not per-device key codes.
enum BrightnessShortcut: UInt32, CaseIterable {
    case up = 104, down = 106, fineUp = 152, fineDown = 153
    case alternativeUp = 54, alternativeDown = 53, alternativeFineUp = 155, alternativeFineDown = 154
    case arrowUp = 0, arrowDown = 1

    // The defined action IDs have distinct low five bits.
    fileprivate var bit: UInt32 { 1 << (rawValue & 31) }

    var step: Double {
        switch self {
        case .up, .alternativeUp, .arrowUp: BrightnessKey.up.step()
        case .down, .alternativeDown, .arrowDown: BrightnessKey.down.step()
        case .fineUp, .alternativeFineUp: BrightnessKey.up.step(fine: true)
        case .fineDown, .alternativeFineDown: BrightnessKey.down.step(fine: true)
        }
    }

    private typealias MainConnection = @convention(c) () -> UInt32
    private typealias Subscribe = @convention(c) (UInt32, Int, UInt32) -> Int32
    private typealias Custom = @convention(c) (UInt32, Int, UInt32, UInt32, UInt32, UInt32) -> Int32
    private typealias Remove = @convention(c) (UInt32, Int) -> Int32
    private static let connection = systemSymbol("SLSMainConnectionID", MainConnection.self)?()
    private static let subscribe = systemSymbol("SLSSetSymbolicHotKey", Subscribe.self)
    private static let custom = systemSymbol("SLSSetHotKeyWithExclusion", Custom.self)
    private static let remove = systemSymbol("SLSRemoveHotKey", Remove.self)

    fileprivate func register(_ eventID: Int) -> Bool {
        guard let connection = Self.connection, connection != 0, Self.remove != nil else { return false }
        switch self {
        case .arrowUp, .arrowDown:
            let code = UInt32(self == .arrowUp ? kVK_UpArrow : kVK_DownArrow)
            return Self.custom?(connection, eventID, 0xffff, code, UInt32(CGEventFlags.maskAlternate.rawValue), 1) == 0
        default:
            return Self.subscribe?(connection, eventID, rawValue) == 0
        }
    }

    fileprivate static func unregister(_ eventID: Int) {
        if let connection = Self.connection { _ = Self.remove?(connection, eventID) }
    }
}

// WindowServer echoes the client ID. Reject a key-down left over from another desk.
struct ShortcutScope {
    private var prefix = 0x4C75_0000

    mutating func advance() { prefix = prefix == 0x7fff_ff00 ? 0x100 : prefix + 0x100 }
    func id(_ key: BrightnessShortcut) -> Int { prefix | Int(key.rawValue) }
    func action(_ id: Int) -> BrightnessShortcut? {
        guard id & ~0xff == prefix else { return nil }
        return BrightnessShortcut(rawValue: UInt32(id & 0xff))
    }
}

struct BrightnessShortcutHold {
    private var held: UInt32 = 0
    private var active: (key: BrightnessShortcut, step: Double)?
    private var remaining = 0
    var hasRepeats: Bool { remaining > 0 }

    mutating func press(_ key: BrightnessShortcut) -> Double? {
        guard held & key.bit == 0 else { return nil }
        held |= key.bit
        let step = key.step
        active = (key, step)
        // Bound synthesized repeats to one full sweep if a release is lost.
        remaining = Int(1 / abs(step)) - 1
        return step
    }

    mutating func release(_ key: BrightnessShortcut) -> Bool {
        held &= ~key.bit
        guard active?.key == key else { return false }
        active = nil
        remaining = 0
        return true
    }

    mutating func repeatStep() -> Double? {
        guard remaining > 0 else { return nil }
        remaining -= 1
        return active?.step
    }
}

// A callback may run before an off-main last release finishes isolated deinit.
private final class KeyContext {
    weak var owner: Keys?
    init(_ owner: Keys) { self.owner = owner }
}

private func keyReceiver(_ context: UnsafeMutableRawPointer?) -> Keys? {
    guard let context else { return nil }
    return Unmanaged<KeyContext>.fromOpaque(context).takeUnretainedValue().owner
}

private func receiveBrightness(
    _: CGEventTapProxy, type: CGEventType, event: CGEvent, context: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // The tap runs on the main run loop. Filter before loading the weak owner.
    if type == .tapDisabledByTimeout {
        if let keys = keyReceiver(context) { MainActor.assumeIsolated { keys.resumeTap() } }
    } else if type.rawValue == systemDefined, let aux = NSEvent(cgEvent: event), aux.type == .systemDefined,
              let step = BrightnessKey.step(subtype: aux.subtype.rawValue, data1: aux.data1, flags: event.flags),
              let keys = keyReceiver(context) {
        MainActor.assumeIsolated { keys.onStep?(step) }
    }
    return Unmanaged.passUnretained(event)
}

@MainActor final class Keys {
    var onStep: ((Double) -> Void)?

    private lazy var context = KeyContext(self)
    private var tap: CFMachPort?
    private var tapStatus = "Brightness keys stopped"
    private var shortcutsRequested = false
    private var monitor: Any?
    private var scope = ShortcutScope()
    private var registrations: UInt32 = 0
    private var hold = BrightnessShortcutHold()
    private var repeatTimer: Timer? {
        willSet { repeatTimer?.invalidate() }
    }

    isolated deinit { stop() }

    static func requestAccess() -> Bool { CGRequestListenEventAccess() }

    var status: String {
        let brightness = tap.map {
            CGEvent.tapIsEnabled(tap: $0) ? "Brightness keys listening" : "Brightness key listener disabled"
        } ?? tapStatus
        guard shortcutsRequested else { return brightness }
        let arrows = registrations & BrightnessShortcut.arrowUp.bit != 0
        return brightness + (arrows ? "; Option+Up/Down active" : "; Option+Up/Down unavailable")
    }

    func start(shortcuts: Bool = false, media: Bool = true) {
        stop()
        scope.advance()
        if media { installTap() } else { tapStatus = "macOS" }
        shortcutsRequested = shortcuts
        guard media || shortcuts else { return }
        // The session tap receives auxiliary buttons, not symbolic shortcuts.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .systemDefined) { [weak self] event in
            let subtype = event.subtype.rawValue
            guard (subtype == 6 || subtype == 9), let self, let key = self.scope.action(event.data1),
                  self.registrations & key.bit != 0 else { return event }
            self.handleShortcut(key, pressed: subtype == 6)
            return nil
        }
        guard let monitor else { return }
        if media {
            let standard = register(.down, .up)
            let alternative = register(.alternativeDown, .alternativeUp)
            if standard { register(.fineDown, .fineUp) }
            if alternative { register(.alternativeFineDown, .alternativeFineUp) }
            if tap == nil, standard || alternative {
                tapStatus = "macOS brightness shortcuts registered; USB media keys may need Input Monitoring"
            }
        }
        if shortcuts { register(.arrowDown, .arrowUp) }
        if registrations == 0 {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    func stop() {
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        tapStatus = "Brightness keys stopped"
        repeatTimer = nil
        hold = BrightnessShortcutHold()
        for key in BrightnessShortcut.allCases where registrations & key.bit != 0 {
            BrightnessShortcut.unregister(scope.id(key))
        }
        registrations = 0
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        shortcutsRequested = false
    }

    private func installTap() {
        guard CGPreflightListenEventAccess() else {
            tapStatus = "Brightness keys need Input Monitoring"
            return
        }
        tapStatus = "Brightness key listener unavailable"
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: 1 << systemDefined, callback: receiveBrightness,
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ) else { return }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }
        self.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    fileprivate func resumeTap() {
        if let tap, CGPreflightListenEventAccess() { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    @discardableResult
    private func register(_ down: BrightnessShortcut, _ up: BrightnessShortcut) -> Bool {
        let first = scope.id(down)
        guard down.register(first) else { return false }
        guard up.register(scope.id(up)) else { BrightnessShortcut.unregister(first); return false }
        registrations |= down.bit | up.bit
        return true
    }

    private func handleShortcut(_ key: BrightnessShortcut, pressed: Bool) {
        if pressed {
            guard let step = hold.press(key) else { return }
            startRepeating()
            onStep?(step)
        } else if hold.release(key) {
            repeatTimer = nil
        }
    }

    private func startRepeating() {
        repeatTimer = nil
        let delay = NSEvent.keyRepeatDelay
        let interval = NSEvent.keyRepeatInterval
        guard delay.isFinite, delay > 0, interval.isFinite, interval > 0 else { return }
        let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: max(0.025, interval), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.repeatShortcut() }
        }
        repeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func repeatShortcut() {
        let step = hold.repeatStep()
        if !hold.hasRepeats { repeatTimer = nil }
        if let step { onStep?(step) }
    }
}
