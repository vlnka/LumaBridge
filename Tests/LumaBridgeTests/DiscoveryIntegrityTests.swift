import CoreFoundation
import Testing
@testable import LumaBridge

@Test func aUniqueProxyCannotContradictTheFramebufferSerial() {
    let display = Identity(vendor: 1, model: 42, serial: 173)
    let port = Identity(vendor: 1, model: 42, serial: 0x01010101, serialText: "PHYSICAL")
    let mismatched = DisplayMatch.refine([display], ports: [port]) { _ in "OTHER" }
    #expect(DisplayMatch.unique(mismatched[0], among: mismatched, ports: [port]) == nil)

    let matched = DisplayMatch.refine([display], ports: [port]) { _ in " PHYSICAL\n" }
    #expect(DisplayMatch.unique(matched[0], among: matched, ports: [port]) == 0)
}

@Test func anUnlistedDisplayCannotClaimTheOnlyCompatibleProxy() {
    let display = Identity(vendor: 1, model: 42, serial: 173)
    let other = Identity(vendor: 1, model: 42, serial: 174)
    let wildcard = Identity(vendor: 1, model: 42, serial: 0)
    #expect(DisplayMatch.unique(display, among: [other], ports: [wildcard]) == nil)
    #expect(DisplayMatch.unique(display, among: [display], ports: [wildcard]) == 0)
}

@Test func everyUnreadEDIDByteDisqualifiesTheConnection() throws {
    for length in [128, 256] {
        var edid = [UInt8](repeating: 0, count: length)
        edid[1...6] = [255, 255, 255, 255, 255, 255]
        edid[126] = UInt8(length / 128 - 1)
        edid[127] = 0 &- edid.prefix(127).reduce(0, &+)
        let monitor = try #require(Monitor(edid))
        for missing in 0...length {
            let accepted = monitor.verifyPhysical { buffer in
                for i in buffer.indices where i != missing { buffer[i] = edid[i] }
                return true
            }
            #expect(accepted == (missing == length))
        }
    }
}

@Test func aReplyWithAnUnchangedChecksumMustBeConfirmedInTheSameReadMode() {
    // The true checksum is zero; an initial ten-byte transfer looks identical.
    let reply: [UInt8] = [0x6e, 0x88, 2, 0, 0x10, 0, 0, 0xa4, 0, 0, 0]
    func probe(received: Int) -> ProbeResult {
        var unreadChecksum: UInt8 = .max
        return DDC.probe(allowWriteOnly: true) { offset, _ in
            unreadChecksum = ~unreadChecksum
            guard offset == DDC.dataAddress else { return .readFailed }
            var bytes = [UInt8](repeating: 0, count: reply.count)
            bytes[bytes.count - 1] = unreadChecksum
            bytes.replaceSubrange(..<received, with: reply.prefix(received))
            return bytes.withUnsafeBufferPointer {
                DDC.parseReply($0, offset: offset, unreadChecksum: unreadChecksum)
            }
        }
    }

    let full = probe(received: 11)
    #expect(full.backend == .ddcReadWrite && full.maximum == 164 && full.hardware == 0)
    #expect(probe(received: 10).backend == .gammaFallback)
}

@Test func cfDataEDIDPreservesEscapedPersistedIdentifiers() throws {
    var edid: [UInt8] = [0, 255, 255, 255, 255, 255, 255, 0, 0x12, 0x34, 0x78, 0x56]
    edid += repeatElement(0, count: 128 - edid.count)
    let descriptor: [UInt8] = [0, 0, 0, 0xff, 0] + Array("  A%+b   \n ".utf8)
    edid.replaceSubrange(54..<(54 + descriptor.count), with: descriptor)
    edid[127] = 0 &- edid.prefix(127).reduce(0, &+)

    func panel(from bytes: [UInt8]) throws -> Monitor? {
        let data = try #require(bytes.withUnsafeBufferPointer { CFDataCreate(nil, $0.baseAddress, $0.count) })
        return Monitor(data)
    }
    let parsed = try panel(from: edid)
    let monitor = try #require(parsed)
    #expect(monitor.fingerprint == "1234-5678-A%25%2Bb")
    #expect(monitor.original == edid)
    edid[110] ^= 1
    let corrupt = try panel(from: edid)
    #expect(corrupt == nil)
}
