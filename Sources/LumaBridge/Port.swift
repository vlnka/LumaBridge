import Darwin
import Foundation
import IOKit
import Synchronization

private enum AV {
    typealias Open = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    typealias Copy = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    typealias DisplayInfo = @convention(c) (UInt32) -> Unmanaged<CFDictionary>?
    static let open = systemSymbol("IOAVServiceCreateWithService", Open.self)
    static let copy = systemSymbol("IOAVServiceCopyEDID", Copy.self)
    static let read = systemSymbol("IOAVServiceReadI2C", Transfer.self)
    static let write = systemSymbol("IOAVServiceWriteI2C", Transfer.self)
    static let info = systemSymbol("CoreDisplay_DisplayCreateInfoDictionary", DisplayInfo.self)
}

// In-flight IOAV calls cannot be interrupted. Cancellation prevents the next transfer.
final class TransferLimit: Sendable {
    private let cancelled = Atomic(false)
    private let deadline: ContinuousClock.Instant?
    private let interrupted = DispatchSemaphore(value: 0)

    init(deadline: ContinuousClock.Instant? = nil) { self.deadline = deadline }

    func cancel() {
        if !cancelled.exchange(true, ordering: .relaxed) { interrupted.signal() }
    }

    // Exactly one worker can be waiting on a transfer. Wake it on cancellation.
    func wait(until end: DispatchTime) -> Bool {
        !stopped && interrupted.wait(timeout: end) == .timedOut && !stopped
    }

    var stopped: Bool {
        cancelled.load(ordering: .relaxed) || deadline.map { .now >= $0 } == true
    }
}

final class Port: Identifiable, @unchecked Sendable {
    enum WriteResult: Sendable { case written, unchanged, failed, physicalChanged }

    private let raw: CFTypeRef
    private let readMode = Mutex(DDC.ReadHint())
    let id: UInt64
    let monitor: Monitor

    private init?(raw: CFTypeRef, id: UInt64) {
        var result: Unmanaged<CFData>?
        guard AV.copy?(raw, &result) == 0, let data = result?.takeRetainedValue(),
              let monitor = Monitor(data) else { return nil }
        self.raw = raw
        self.id = id
        self.monitor = monitor
    }

    static func serialText(for display: UInt32, matching identity: Identity) -> String? {
        guard let info = AV.info?(display)?.takeRetainedValue() as NSDictionary?,
              let path = info["IODisplayLocation"] as? String else { return nil }
        let frame = IORegistryEntryCopyFromPath(kIOMainPortDefault, path as CFString)
        guard frame != 0 else { return nil }
        defer { IOObjectRelease(frame) }
        guard let attributes = IORegistryEntryCreateCFProperty(frame, "DisplayAttributes" as CFString, nil, 0)?
                .takeRetainedValue() as? NSDictionary,
              let product = attributes["ProductAttributes"] as? NSDictionary,
              product["LegacyManufacturerID"] as? UInt32 == identity.vendor,
              product["ProductID"] as? UInt32 == identity.model else { return nil }
        return product["AlphanumericSerialNumber"] as? String
    }

    @concurrent static func connected(reserved: [UInt64: Port]) async throws -> [Port] {
        try Task.checkCancellation()
        guard let open = AV.open, AV.copy != nil, AV.read != nil else {
            throw BridgeError("The macOS DCP display interfaces are unavailable on this build.")
        }
        var iterator: io_iterator_t = 0
        let external = [kIOProviderClassKey: "DCPAVServiceProxy", kIOPropertyMatchKey: ["Location": "External"]] as CFDictionary
        guard IOServiceGetMatchingServices(kIOMainPortDefault, external, &iterator) == 0 else {
            throw BridgeError("Could not enumerate DCP display ports.")
        }
        defer { IOObjectRelease(iterator) }
        var ports: [Port] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            try Task.checkCancellation()
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == 0 else { continue }
            let port = reserved[id] ?? open(nil, service).flatMap { Port(raw: $0.takeRetainedValue(), id: id) }
            if let port { ports.append(port) }
        }
        guard IOIteratorIsValid(iterator) != 0 else { throw BridgeError("Display port list changed.") }
        return ports
    }

    func matchesPhysical() -> Bool {
        guard let read = AV.read else { return false }
        return monitor.verifyPhysical { buf in
            read(raw, 0x50, 0, buf.baseAddress!, UInt32(buf.count)) == kIOReturnSuccess
        }
    }

    func probeLuminance(until limit: TransferLimit, conservative: Bool = false, single: Bool = false) -> ProbeResult {
        guard let read = AV.read, let write = AV.write else { return .gammaFallback }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: DDC.replySize) { buffer in
            var hint = readMode.withLock { $0 }
            if conservative { hint.slow = true }
            return DDC.probe(allowWriteOnly: true, hint: hint) { offset, attempt in
                if attempt.pause > 0, single || !limit.wait(until: .now() + .milliseconds(attempt.pause)) {
                    return .requestFailed
                }
                guard !limit.stopped, DDC.withGetLuminance({ sendLuminance($0, with: write) }),
                      limit.wait(until: .now() + .milliseconds(attempt.response)) else { return .requestFailed }
                buffer.initialize(repeating: attempt.sentinel)
                guard read(raw, DDC.chipAddress, offset, buffer.baseAddress!, UInt32(buffer.count))
                        == kIOReturnSuccess else { return .readFailed }
                let reply = DDC.parseReply(UnsafeBufferPointer(buffer), offset: offset, unreadChecksum: attempt.sentinel)
                if case .value = reply {
                    let slow = offset == hint.offset && (hint.slow || attempt.phase == .retry)
                    readMode.withLock { $0 = .init(offset: offset, slow: slow, sentinel: attempt.sentinel) }
                }
                return reply
            }
        }
    }

    func setLuminance(until limit: TransferLimit, select: () -> UInt16?) -> WriteResult {
        guard let write = AV.write else { return .failed }
        guard !limit.stopped, matchesPhysical() else { return .physicalChanged }
        guard let value = select() else { return .unchanged }
        guard !limit.stopped else { return .physicalChanged }
        return DDC.withSetLuminance(value) { sendLuminance($0, with: write) } ? .written : .failed
    }

    private func sendLuminance(_ bytes: UnsafeMutableRawBufferPointer, with write: AV.Transfer) -> Bool {
        guard DDC.isLuminanceRequest(UnsafeRawBufferPointer(bytes)) else { return false }
        return write(raw, DDC.chipAddress, DDC.dataAddress, bytes.baseAddress!, UInt32(bytes.count)) == kIOReturnSuccess
    }
}
