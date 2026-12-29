enum DisplayBackendKind: String, Codable, Equatable, Sendable {
    case nativeDisplayServices
    case ddcReadWrite
    case ddcWriteOnly
    case gammaFallback

    var supportsHardware: Bool { self != .gammaFallback }

    var isReadable: Bool { self == .nativeDisplayServices || self == .ddcReadWrite }

    var displayLabel: String {
        switch self {
        case .nativeDisplayServices: "Native"
        case .ddcReadWrite: "DDC"
        case .ddcWriteOnly: "DDC write-only"
        case .gammaFallback: "Gamma"
        }
    }
}

struct ProbeResult: Sendable {
    let backend: DisplayBackendKind
    let hardware: Double?
    let maximum: Int

    static let gammaFallback = Self(backend: .gammaFallback, hardware: nil, maximum: 100)

    func ddcValue(_ level: Double) -> UInt16 {
        UInt16((max(0, min(1, level)) * Double(maximum)).rounded())
    }

    func wouldBrighten(to level: Double) -> Bool {
        guard let hardware else { return false }
        switch backend {
        case .nativeDisplayServices: return level > hardware + 0.00001
        case .ddcReadWrite: return ddcValue(level) > ddcValue(hardware)
        case .gammaFallback, .ddcWriteOnly: return false
        }
    }
}

enum DDC {
    static let chipAddress: UInt32 = 0x37
    static let dataAddress: UInt32 = 0x51
    static let replySize = 11
    private static let source: UInt8 = 0x6e
    private static let luminance: UInt8 = 0x10
    private static let writeSeed = source ^ UInt8(dataAddress)

    enum Reply {
        case requestFailed, readFailed, malformed, unsupported, unconfirmed
        case value(current: UInt16, maximum: UInt16)
    }

    static func withGetLuminance<T>(_ body: (UnsafeMutableRawBufferPointer) -> T) -> T {
        var packet: (UInt8, UInt8, UInt8, UInt8) = (0x82, 0x01, luminance, 0)
        packet.3 = writeSeed ^ packet.0 ^ packet.1 ^ packet.2
        return withUnsafeMutableBytes(of: &packet, body)
    }

    static func withSetLuminance<T>(_ value: UInt16, _ body: (UnsafeMutableRawBufferPointer) -> T) -> T {
        let hi = UInt8(value >> 8)
        let lo = UInt8(truncatingIfNeeded: value)
        var packet: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0x84, 0x03, luminance, hi, lo, 0)
        packet.5 = writeSeed ^ packet.0 ^ packet.1 ^ packet.2 ^ hi ^ lo
        return withUnsafeMutableBytes(of: &packet, body)
    }

    static func isLuminanceRequest(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard (bytes.count == 4 && bytes[0] == 0x82 && bytes[1] == 0x01)
                || (bytes.count == 6 && bytes[0] == 0x84 && bytes[1] == 0x03) else { return false }
        guard bytes[2] == luminance else { return false }
        return bytes.reduce(writeSeed, ^) == 0
    }

    static func parseReply(_ bytes: UnsafeBufferPointer<UInt8>, offset: UInt32, unreadChecksum: UInt8? = nil) -> Reply {
        // Bridges may echo the source or register-select byte; the VCP length must still match.
        let length: UInt8 = 0x88
        guard bytes.count >= replySize, bytes[0] == source,
              bytes[1] == length || bytes[1] == source || UInt32(bytes[1]) == offset,
              bytes[2] == 0x02, bytes[4] == luminance else { return .malformed }

        var checksum = 0x50 ^ source ^ length
        for i in 2..<10 { checksum ^= bytes[i] }
        guard checksum == bytes[10] else { return .malformed }
        if bytes[3] == 1 { return checksum == unreadChecksum ? .unconfirmed : .unsupported }
        guard bytes[3] == 0 else { return .malformed }

        let maximum = (UInt16(bytes[6]) << 8) | UInt16(bytes[7])
        let current = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
        guard maximum > 0, current <= maximum else { return .malformed }
        return checksum == unreadChecksum ? .unconfirmed : .value(current: current, maximum: maximum)
    }

    // DDC/CI 1.1: allow 40 ms for a GET and between retries.
    struct ReadHint: Sendable {
        var offset: UInt32 = .max
        var slow = false
        // Neither sentinel is a valid checksum for a normal 0…100 reply.
        var sentinel: UInt8 = 1
    }

    struct ReadAttempt {
        enum Phase { case fast, conservative, retry, confirm }
        var phase: Phase
        var sentinel: UInt8
        var pause: Int { phase == .retry || phase == .confirm ? 40 : 0 }
        var response: Int { phase == .fast ? 40 : 70 }
    }

    static func probe(allowWriteOnly: Bool, hint: ReadHint = .init(),
                      query: (_ offset: UInt32, _ attempt: ReadAttempt) -> Reply) -> ProbeResult {
        var sawReply = false
        // DCP uses -1 to omit register selection. Retry a slow reply before switching modes.
        let first = hint.offset == 0 || hint.offset == dataAddress ? hint.offset : UInt32.max
        let offsets: InlineArray<3, UInt32> = [first, first == .max ? 0 : .max,
                                               first == dataAddress ? 0 : dataAddress]
        var attempt = ReadAttempt(phase: hint.slow ? .conservative : .fast, sentinel: hint.sentinel)
        for i in offsets.indices {
            let offset = offsets[i]
            if i > 0 { attempt.phase = .retry }
            while true {
                switch query(offset, attempt) {
                case .value(let current, let maximum):
                    return ProbeResult(backend: .ddcReadWrite,
                                       hardware: Double(current) / Double(maximum),
                                       maximum: Int(maximum))
                case .requestFailed, .unsupported:
                    return .gammaFallback
                case .readFailed: break
                case .unconfirmed:
                    // Checksum confirmation already includes the full retry delay.
                    sawReply = true
                    if attempt.phase != .confirm {
                        attempt.sentinel ^= 1
                        attempt.phase = .confirm
                        continue
                    }
                case .malformed:
                    sawReply = true
                }
                guard attempt.phase == .fast else { break }
                attempt.phase = .retry
            }
        }
        guard allowWriteOnly && !sawReply else { return .gammaFallback }
        return ProbeResult(backend: .ddcWriteOnly, hardware: nil, maximum: 100)
    }
}
