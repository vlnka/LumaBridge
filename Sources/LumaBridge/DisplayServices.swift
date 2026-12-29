import CoreGraphics
import Foundation

@MainActor enum DisplayServices {
    private typealias CanChange = @convention(c) (UInt32) -> Bool
    private typealias Get = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetLevel = @convention(c) (UInt32, Float) -> Int32
    private typealias Register = @convention(c) (UInt32, UnsafeMutableRawPointer, CFString, CFNotificationCallback) -> Int32
    private typealias Unregister = @convention(c) (UInt32, UnsafeMutableRawPointer, CFString) -> Int32
    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static func resolve<T>(_ name: String, _ type: T.Type) -> T? {
        guard let handle, let symbol = dlsym(handle, "DisplayServices" + name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }
    private static let can = resolve("CanChangeBrightness", CanChange.self)
    private static let read = resolve("GetBrightness", Get.self)
    private static let write = resolve("SetBrightness", SetLevel.self)
    private static let register = resolve("RegisterForNotification", Register.self)
    private static let unregister = resolve("UnregisterForNotification", Unregister.self)

    // A USB brightness controller can change without a video hot-plug.
    enum Event {
        case availability, brightness
        var name: String { self == .availability ? "DisplayServicesUSBHotPlug" : "DisplayServicesBrightness" }
    }
    private static var nextToken: UInt = 0
    private static var observers: [(token: UInt, id: UInt32, event: Event, change: () -> Void)] = []

    static func nativeLevel(_ id: UInt32) -> Double? {
        write != nil && read != nil && can?(id) == true ? level(id) : nil
    }
    static func level(_ id: UInt32) -> Double? {
        var level: Float = 0
        guard read?(id, &level) == 0, (0...1).contains(level) else { return nil }
        return Double(level)
    }
    static func set(_ id: UInt32, _ level: Double) -> Bool { write?(id, Float(level)) == 0 }

    static func observe(_ id: UInt32, _ event: Event, change: @escaping () -> Void) -> Bool {
        if observing(id, event) { return true }
        // A queued callback from an old connection must not target a recycled CG display ID.
        nextToken += 1
        let token = UnsafeMutableRawPointer(bitPattern: nextToken)!
        guard let register, unregister != nil, register(id, token, event.name as CFString, displayChanged) == 0 else {
            log("Could not observe \(event.name) for display \(id).")
            return false
        }
        observers.append((nextToken, id, event, change))
        return true
    }

    static func observing(_ id: UInt32, _ event: Event) -> Bool {
        for i in observers.indices where observers[i].id == id && observers[i].event == event { return true }
        return false
    }
    fileprivate static func notify(_ token: UInt) {
        for i in observers.indices where observers[i].token == token { observers[i].change(); return }
    }

    static func removeObservers() {
        for observer in observers {
            let token = UnsafeMutableRawPointer(bitPattern: observer.token)!
            _ = unregister?(observer.id, token, observer.event.name as CFString)
        }
        observers.removeAll()
    }
}

private func displayChanged(_ center: CFNotificationCenter?, _ observer: UnsafeMutableRawPointer?,
                            _ name: CFNotificationName?, _ object: UnsafeRawPointer?, _ info: CFDictionary?) {
    guard let observer else { return }
    let token = UInt(bitPattern: observer)
    DispatchQueue.main.async { DisplayServices.notify(token) }
}

extension Identity {
    init(display: CGDirectDisplayID) {
        self.init(vendor: CGDisplayVendorNumber(display), model: CGDisplayModelNumber(display), serial: CGDisplaySerialNumber(display))
    }

    typealias Screen = (id: CGDirectDisplayID, mirrored: Bool?) // nil means connected but inactive

    static func screens() throws -> [Screen] {
        var capacity = 16
        while let size = UInt32(exactly: capacity) {
            let screens: [Screen]? = try withUnsafeTemporaryAllocation(of: CGDirectDisplayID.self, capacity: capacity) { ids in
                var count: UInt32 = 0
                guard CGGetOnlineDisplayList(size, ids.baseAddress, &count) == .success else {
                    throw BridgeError("Display enumeration failed.")
                }
                // A full buffer may be truncated: ambiguity checks require the whole list.
                guard count < ids.count else { return nil }
                return ids.prefix(Int(count)).compactMap { id in
                    guard CGDisplayIsBuiltin(id) == 0 else { return nil }
                    let mirrored = CGDisplayIsInMirrorSet(id) != 0
                    let active = CGDisplayIsActive(id) != 0 || (mirrored && CGDisplayIsAsleep(id) == 0)
                    return (id, active ? mirrored : nil)
                }
            }
            if let screens { return screens }
            capacity *= 2
        }
        throw BridgeError("Display list changed.")
    }
}
