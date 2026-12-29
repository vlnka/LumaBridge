import CoreFoundation
import Foundation

struct Identity: Equatable, Sendable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    var serialText: String?

    var hasSerial: Bool { serial != 0 && serial != 0x01010101 }
    static func text(_ serial: String?) -> String? {
        guard let value = serial?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    func stillMatches(_ current: Self, serial read: () -> String?) -> Bool {
        vendor == current.vendor && model == current.model && serial == current.serial &&
            (serialText == nil || serialText == Self.text(read()))
    }

    func matches(_ other: Self) -> Bool {
        vendor == other.vendor && model == other.model &&
            (serial == other.serial || !hasSerial || !other.hasSerial) &&
            (serialText == nil || other.serialText == nil || serialText == other.serialText)
    }
}

struct Monitor: Equatable, Sendable {
    let original: [UInt8]
    let identity: Identity
    let fingerprint: String
    let name: String
    private let verificationLength: Int

    init?(_ bytes: [UInt8]) {
        guard let value = bytes.withUnsafeBufferPointer({ Self($0, original: bytes) }) else { return nil }
        self = value
    }

    init?(_ data: CFData) {
        let count = CFDataGetLength(data)
        guard (128...(128 * 256)).contains(count), let start = CFDataGetBytePtr(data) else { return nil }
        self.init(UnsafeBufferPointer(start: start, count: count))
        withExtendedLifetime(data) {}
    }

    private init?(_ bytes: UnsafeBufferPointer<UInt8>, original: [UInt8]? = nil) {
        guard bytes.count >= 128, bytes.starts(with: [0,255,255,255,255,255,255,0]),
              bytes.count == (Int(bytes[126]) + 1) * 128 else { return nil }
        for start in stride(from: 0, to: bytes.count, by: 128) {
            guard bytes[start..<(start + 128)].reduce(0, &+) == 0 else { return nil }
        }
        self.original = original ?? Array(bytes)
        func descriptor(_ tag: UInt8) -> String? {
            for i in stride(from: 54, through: 108, by: 18)
            where bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 0 && bytes[i+3] == tag && bytes[i+4] == 0 {
                var start = i + 5, end = start
                while end <= i + 17 && (32..<127).contains(bytes[end]) { end += 1 }
                while start < end && bytes[start] == 32 { start += 1 }
                while end > start && bytes[end - 1] == 32 { end -= 1 }
                if start < end { return String(decoding: bytes[start..<end], as: UTF8.self) }
            }
            return nil
        }
        func hex(_ value: UInt32, width: Int) -> String {
            let digits = String(value, radix: 16)
            return String(repeating: "0", count: width - digits.utf8.count) + digits
        }
        let token: String
        let text = descriptor(0xff)
        identity = Identity(vendor: UInt32(bytes[8]) << 8 | UInt32(bytes[9]),
                            model: UInt32(bytes[11]) << 8 | UInt32(bytes[10]),
                            serial: bytes[12...15].reversed().reduce(0) { ($0 << 8) | UInt32($1) },
                            serialText: text)
        verificationLength = text != nil || identity.hasSerial ? 128 : min(bytes.count, 256)
        if let text {
            token = text.utf8.contains { $0 == 37 || $0 == 43 }
                ? text.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "+", with: "%2B") : text
        } else if identity.hasSerial {
            token = String(identity.serial, radix: 16)
        } else {
            let hash = bytes.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
            token = hex(UInt32(truncatingIfNeeded: hash), width: 8)
        }
        fingerprint = "\(hex(identity.vendor, width: 4))-\(hex(identity.model, width: 4))-\(token)"
        name = descriptor(0xfc) ?? fingerprint
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.original == rhs.original }

    // Serial fields fit in the base block. Never cross the 256-byte E-DDC segment.
    func verifyPhysical(read: (UnsafeMutableBufferPointer<UInt8>) -> Bool) -> Bool {
        original.withUnsafeBytes { bytes in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: verificationLength) { buffer in
                // Complement every byte so a short read fails even for an all-zero suffix.
                let raw = UnsafeMutableRawBufferPointer(buffer)
                for i in stride(from: 0, to: verificationLength, by: 16) {
                    let expected = bytes.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                    raw.storeBytes(of: ~expected, toByteOffset: i, as: SIMD16<UInt8>.self)
                }
                return read(buffer) && memcmp(buffer.baseAddress!, bytes.baseAddress!, verificationLength) == 0
            }
        }
    }
}

struct DisplayMatch {
    // Some panels share a placeholder serial; the framebuffer may disambiguate them.
    static func refine(_ displays: [Identity], ports: [Identity], serial: (Int) -> String?) -> [Identity] {
        var result = displays
        for (i, display) in displays.enumerated() {
            guard ports.contains(where: { $0.serialText != nil && display.matches($0) }) else { continue }
            // Uniqueness with a wildcard EDID number isn't corroboration by both sides.
            if display.hasSerial, let port = unique(display, among: displays, ports: ports),
               ports[port].hasSerial { continue }
            if let text = Identity.text(serial(i)), text != display.serialText {
                result[i].serialText = text
            }
        }
        return result
    }

    // Ambiguous matches in either direction permit only software dimming.
    static func unique(_ id: Identity, among displays: [Identity], ports: [Identity]) -> Int? {
        guard let i = ports.firstIndex(where: { id.matches($0) }),
              id.serialText == nil || id.serialText == ports[i].serialText,
              !ports[(i+1)...].contains(where: { id.matches($0) }) else { return nil }
        let port = ports[i]
        var found = false
        for candidate in displays where candidate.matches(port) {
            guard !found, candidate == id else { return nil }
            found = true
        }
        return found ? i : nil
    }
}

extension Array {
    // Stable in-place ordering for the handful of screens at a desk.
    mutating func sortDisplays(by precedes: (Element, Element) -> Bool) {
        for end in indices.dropFirst() {
            var i = end
            while i > 0 && precedes(self[i], self[i - 1]) {
                swapAt(i, i - 1)
                i -= 1
            }
        }
    }
}
