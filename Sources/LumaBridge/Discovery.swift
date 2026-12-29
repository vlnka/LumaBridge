import AppKit
import ColorSync

struct Candidate: Sendable {
    let display: UInt32
    let identity: Identity
    let key: String
    let name: String
    let bus: Port?
    let native: Double?
    let mirrored: Bool
    var cgKey: String?

    func canInheritDimming(from old: Self) -> Bool {
        guard display == old.display, mirrored == old.mirrored, identity.matches(old.identity),
              cgKey == old.cgKey else { return false }
        return key == old.key || (cgKey != nil && (key == cgKey || old.key == cgKey))
    }

    func isCurrent() -> Bool {
        guard CGDisplayIsActive(display) != 0 ||
                (CGDisplayIsOnline(display) != 0 && CGDisplayIsAsleep(display) == 0) else { return false }
        return identity.stillMatches(Identity(display: display)) { Port.serialText(for: display, matching: identity) }
    }

    func prefersSoftware(_ curves: Curves) -> Bool {
        guard let software = curves.software else { return false }
        return software.contains(key) || cgKey.map(software.contains) == true
    }

    func clearSoftware(in curves: inout Curves) {
        curves.software?.remove(key)
        if let cgKey { curves.software?.remove(cgKey) }
    }

    func sameConnection(as other: Self) -> Bool {
        display == other.display && identity == other.identity && key == other.key && cgKey == other.cgKey &&
            bus?.id == other.bus?.id && bus?.monitor == other.bus?.monitor &&
            (native != nil) == (other.native != nil) && mirrored == other.mirrored
    }

    @MainActor static func scan(reserved: [UInt64: Port] = [:]) async throws -> (devices: [Self], connected: Int) {
        try Task.checkCancellation()
        let first = try Identity.screens()
        guard first.contains(where: { $0.mirrored != nil }) else { return ([], first.count) }
        let buses: [Port]
        do { buses = try await Port.connected(reserved: reserved) }
        catch is CancellationError { throw CancellationError() }
        catch { log(error.localizedDescription); buses = [] }
        try Task.checkCancellation()
        let screens = try Identity.screens()
        guard screens.contains(where: { $0.mirrored != nil }) else { return ([], screens.count) }
        // An asleep peer may still own a port and must participate in reverse matching.
        let identities = screens.map { Identity(display: $0.id) }
        let ports = buses.map(\.monitor.identity)
        let matches = DisplayMatch.refine(identities, ports: ports) { i in
            Port.serialText(for: screens[i].id, matching: identities[i])
        }
        var result: [Self] = []
        var keys = Set<String>(), duplicates = Set<String>()
        var appKitScreens: [NSScreen]?
        let screenNumber = NSDeviceDescriptionKey("NSScreenNumber")
        for (index, screen) in screens.enumerated() {
            guard let mirrored = screen.mirrored else { continue }
            let id = screen.id
            let identity = matches[index]
            let bus = DisplayMatch.unique(identity, among: matches, ports: ports).map { buses[$0] }
            let cgKey = CGDisplayCreateUUIDFromDisplayID(id).map { "cg-" + (CFUUIDCreateString(nil, $0.takeRetainedValue()) as String) }
            let key: String
            if let bus, !buses.contains(where: { $0.id != bus.id && $0.monitor.fingerprint == bus.monitor.fingerprint }) {
                key = bus.monitor.fingerprint
            } else if let cgKey {
                key = cgKey
            } else { continue }
            guard keys.insert(key).inserted else { duplicates.insert(key); continue }
            if bus == nil, appKitScreens == nil { appKitScreens = NSScreen.screens }
            let name = bus?.monitor.name ?? appKitScreens?.first {
                ($0.deviceDescription[screenNumber] as? NSNumber)?.uint32Value == id
            }?.localizedName ?? "Display \(id)"
            let native = DisplayServices.nativeLevel(id)
            result.append(Self(display: id, identity: identity, key: key, name: name, bus: bus,
                               native: native, mirrored: mirrored, cgKey: cgKey))
        }
        if !duplicates.isEmpty { result.removeAll { duplicates.contains($0.key) } }
        return (result, screens.count)
    }

    struct Detection: Sendable {
        let probe: ProbeResult
        let detail: String
        var retry = false
        var occupied = false

        static func software(_ reason: String, retry: Bool = false) -> Self {
            Self(probe: .gammaFallback, detail: reason, retry: retry)
        }

        static func waiting(native: Double? = nil, previous: ProbeResult? = nil) -> Self {
            // Keep the route until a fresh physical probe can reconcile a cancelled SET.
            let route = native.map { ProbeResult(backend: .nativeDisplayServices, hardware: $0, maximum: 100) }
            return Self(probe: route ?? previous ?? .gammaFallback, detail: "waiting for DDC", retry: true, occupied: true)
        }
    }

    @MainActor func detect(_ curves: Curves, using io: LuminanceIO<Port>,
                           ddcDisabled: Bool = false, previous: ProbeResult? = nil) async -> Detection {
        if let bus, io.reserved[bus.id] != nil { return .waiting(native: native, previous: previous) }
        if let native {
            return Detection(probe: .init(backend: .nativeDisplayServices, hardware: native, maximum: 100), detail: "")
        }
        guard !prefersSoftware(curves) else { return .software("selected") }
        if ddcDisabled { return .software("unstable bus; rescan to retry") }
        guard let bus else { return .software("no unique DDC bus", retry: true) }
        let confirmed = curves.writeOnly.contains(key)
        // Recovery has time for only one full-delay attempt per mode.
        let conservative = confirmed || previous?.backend == .gammaFallback
        return await io.probe(bus) { [display] limit in
            guard !limit.stopped, bus.matchesPhysical() else { return .software("physical identity unverified", retry: true) }
            let detected = bus.probeLuminance(until: limit, conservative: conservative)
            if detected.backend == .ddcWriteOnly && !confirmed {
                return .software("DDC acknowledged but unreadable; confirm with route \(display) write-only PERCENT", retry: true)
            }
            if detected.backend == .gammaFallback { return .software("DDC unavailable", retry: true) }
            return Detection(probe: detected, detail: "")
        }
    }
}

// A blocking IOAV call reserves only its own physical proxy.
@MainActor final class LuminanceIO<Bus: Identifiable & Sendable> {
    private(set) var reserved: [Bus.ID: Bus] = [:]
    private var waiting: [Bus.ID: () -> Void] = [:]

    // The quiet period outlives the logical link. Reap only on reads.
    private var quiet: [Bus.ID: DispatchTime] = [:]

    func didSet(_ bus: Bus, at end: DispatchTime) {
        quiet[bus.id] = end + BacklightWrites.interval
    }

    func begin<Value: Sendable>(_ bus: Bus, operation: @escaping @Sendable () -> Value,
                                completion: @escaping @MainActor (Value) -> Void) -> Bool {
        guard reserved[bus.id] == nil else { return false }
        reserved[bus.id] = bus
        DispatchQueue.global(qos: .userInitiated).async {
            let result = operation()
            DispatchQueue.main.async {
                self.reserved[bus.id] = nil
                let retry = self.waiting.removeValue(forKey: bus.id)
                completion(result)
                retry?()
            }
        }
        return true
    }

    func afterRelease(of bus: Bus, perform action: @escaping () -> Void) -> Bool {
        guard reserved[bus.id] != nil else { return false }
        waiting[bus.id] = action
        return true
    }

    func probe(_ bus: Bus, limit: Duration = .milliseconds(750), transfer: TransferLimit? = nil,
               read: @Sendable @escaping (TransferLimit) -> Candidate.Detection) async -> Candidate.Detection {
        let timeout = Candidate.Detection.software("DDC probe timed out", retry: true)
        guard !Task.isCancelled else { return timeout }
        let end = ContinuousClock.now.advanced(by: limit)
        let transfer = transfer ?? TransferLimit(deadline: end)
        let (replies, sender) = AsyncStream<Candidate.Detection>.makeStream()
        sender.onTermination = { _ in transfer.cancel() }
        let now = DispatchTime.now()
        for (id, deadline) in quiet where deadline <= now { quiet[id] = nil }
        let ready = quiet[bus.id]
        let started = begin(bus, operation: {
            if let ready, !transfer.wait(until: ready) { return timeout }
            return read(transfer)
        }) { result in
            if !transfer.stopped { sender.yield(result) }
            sender.finish()
        }
        guard started else { return .waiting() }
        let deadline = Task {
            try await Task.sleep(until: end, clock: .continuous)
            sender.finish()
        }
        defer { deadline.cancel() }
        var iterator = replies.makeAsyncIterator()
        return await iterator.next() ?? timeout
    }
}

struct Recovery {
    // No entry = untried; false = tried once; true = disabled.
    private var failures: [UInt32: Bool] = [:]

    mutating func needsProbe(_ id: UInt32) -> Bool {
        guard failures[id] == nil else { return false }
        failures[id] = false
        return true
    }
    mutating func failed(_ id: UInt32) { failures[id] = failures[id] != nil }
    func disabled(_ id: UInt32) -> Bool { failures[id] == true }
    mutating func reset(_ id: UInt32) { failures[id] = nil }
    mutating func retain(_ ids: some Collection<UInt32>) {
        guard !failures.isEmpty else { return }
        failures = ids.reduce(into: [:]) { $0[$1] = failures[$1] }
    }
}
