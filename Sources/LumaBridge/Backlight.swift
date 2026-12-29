import Accelerate
import ColorSync
import CoreGraphics
import Foundation
import Synchronization

struct CalibrationRestore {
    let original: BrightnessOutput
    let preview: BrightnessOutput
    var possiblePreview: Double? = nil

    func matches(_ fresh: ProbeResult) -> Bool {
        guard fresh.backend == .ddcReadWrite, let actual = fresh.hardware else { return false }
        let value = fresh.ddcValue(actual)
        return value == fresh.ddcValue(original.hardware) || value == fresh.ddcValue(preview.hardware)
            || possiblePreview.map { value == fresh.ddcValue($0) } == true
    }
}

@MainActor
final class Backlight {
    private let port: Port
    private let limit = TransferLimit()
    private let gamma: DisplayGamma
    private let io: LuminanceIO<Port>
    // Reselect after EDID verification. Never hold the lock across I²C or callbacks.
    private nonisolated let writes: Mutex<BacklightWrites>
    private enum Wake { case idle, pacing, verify }
    private var scheduled = Wake.idle
    private lazy var timer: DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let wake = self.scheduled
            self.scheduled = .idle
            if wake == .pacing {
                self.advance(self.writes.withLock { $0.timerFired(now: Self.now) }, settling: true)
            } else if wake == .verify {
                self.verifySettledLevel()
            }
        }
        timer.activate()
        return timer
    }()
    private var reading: TransferLimit?
    private var drain: (waiter: CheckedContinuation<Void, Never>, timeout: Task<Void, Never>)?
    private(set) var gammaUnavailable = false
    private var pendingRestore: CalibrationRestore?
    var rollback: CalibrationRestore? {
        pendingRestore.map { request in writes.withLock { $0.interrupted(request) } }
    }
    var onFailure: (() -> Void)?

    var effectiveBackend: DisplayBackendKind { writes.withLock { $0.effectiveBackend } }
    var lastHardware: Double? { pendingRestore?.original.hardware ?? writes.withLock { $0.appliedLevel } }
    var hasPendingWrite: Bool { writes.withLock { $0.hasPendingWrite } }
    var isClosed: Bool { writes.withLock { $0.isClosed } }

    init(port: Port, gamma: DisplayGamma, probe: ProbeResult, io: LuminanceIO<Port>) {
        self.port = port
        self.gamma = gamma
        self.io = io
        writes = Mutex(BacklightWrites(probe: probe))
    }

    func apply(_ output: BrightnessOutput, temporary: Bool = false) {
        let action = writes.withLock { state -> BacklightWrites.Action? in
            guard state.accepts(temporary: temporary) else { return nil }
            return state.submit(output, now: Self.now, temporary: temporary)
        }
        guard let action else { return }
        if pendingRestore != nil {
            pendingRestore = nil
            finishDrain()
        }
        advance(action)
    }

    func sample() async -> Double? {
        guard !Task.isCancelled, writes.withLock({ $0.beginSample() }) else { return nil }
        let read = TransferLimit(deadline: .now.advanced(by: .milliseconds(750)))
        reading = read
        defer { reading = nil }
        let result = await io.probe(port, transfer: read) { [port] limit in
            guard !limit.stopped, port.matchesPhysical() else { return .software("Monitor changed", retry: true) }
            return .init(probe: port.probeLuminance(until: limit), detail: "")
        }
        guard !limit.stopped else { return nil }
        if result.retry || result.occupied {
            // A timed-out driver still owns the bus until it returns.
            close(physicalChanged: true)
            onFailure?()
            return nil
        }
        let (level, action) = writes.withLock { $0.finishSample(result.probe, now: Self.now) }
        advance(action)
        return level
    }

    // A late check must release newer input without displacing the hot-plug callback.
    private func verifySettledLevel() {
        guard writes.withLock({ $0.beginSample(checkingAt: Self.now) }) else { return }
        let port = self.port
        let read = TransferLimit(deadline: .now.advanced(by: .milliseconds(500)))
        reading = read
        let started = io.begin(port, operation: { () -> ProbeResult? in
            guard !read.stopped, port.matchesPhysical() else { return nil }
            return port.probeLuminance(until: read, single: true)
        }) { [weak self] value in
            guard let self, !self.limit.stopped else { return }
            self.reading = nil
            if value == nil && !read.stopped {
                self.close(physicalChanged: true)
                self.onFailure?()
                return
            }
            self.advance(self.writes.withLock { $0.finishSample(read.stopped ? nil : value, now: Self.now).1 })
        }
        if !started {
            reading = nil
            _ = writes.withLock { $0.finishSample(nil, now: Self.now) }
        }
    }

    func restore(_ previous: CalibrationRestore) {
        pendingRestore = previous
        advance(writes.withLock { $0.submit(previous.original, now: Self.now, temporary: true) })
    }

    func drainRestore(until deadline: ContinuousClock.Instant = .now.advanced(by: .milliseconds(750))) async {
        guard pendingRestore != nil, hasPendingWrite, drain == nil else { return }
        await withCheckedContinuation { waiter in
            drain = (waiter, Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                self?.finishDrain()
            })
        }
    }

    private func finishDrain() {
        guard let drain else { return }
        self.drain = nil
        drain.timeout.cancel()
        drain.waiter.resume()
    }

    func invalidateDimming() { writes.withLock { $0.invalidateDimming() } }

    func suspend() { close(physicalChanged: false) }

    private func close(physicalChanged: Bool) {
        limit.cancel()
        reading?.cancel()
        let holdDimming = writes.withLock { state in
            defer { state.cancel() }
            return !state.isClosed && !physicalChanged
        }
        if scheduled != .idle { timer.cancel(); scheduled = .idle }
        if holdDimming { holdInterruptedGamma() }
        finishDrain()
    }

    private func holdInterruptedGamma() {
        if let pendingRestore, pendingRestore.original.gammaScale < gamma.scale {
            _ = gamma.applyScale(Float(pendingRestore.original.gammaScale))
        }
    }

    private nonisolated static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) * 1e-9 }

    private func advance(_ action: BacklightWrites.Action, settling: Bool = false) {
        switch action {
        case .idle:
            // A queued reversal can collapse without a SET. Check when the slot drains.
            if settling, scheduled != .pacing, let deadline = writes.withLock({ $0.checkAt }) {
                scheduled = .verify
                timer.schedule(deadline: .now() + max(0, deadline - Self.now))
            }
            guard pendingRestore != nil else { return }
            let (busy, didRestore) = writes.withLock { ($0.hasPendingWrite, $0.didRestore) }
            guard !busy else { return }
            if didRestore { pendingRestore = nil }
            finishDrain()
        case .scheduleAfter(let delay):
            guard scheduled != .pacing else { return }
            scheduled = .pacing
            timer.schedule(deadline: .now() + delay)
        case .writeNow(let target):
            if writes.withLock({ $0.hardwareWrite(for: target) != nil }) { writeHardware(target) }
            else { finish(target, .unchanged) }
        }
    }

    private func writeHardware(_ initial: BacklightWrites.Target) {
        let port = self.port, limit = self.limit
        let started = io.begin(port, operation: { [weak self] in
            var target = initial
            let result = port.setLuminance(until: limit) {
                self?.writes.withLock {
                    guard !$0.isClosed, !limit.stopped else { return nil }
                    target = $0.afterVerification(initial)
                    return $0.hardwareWrite(for: target)
                }
            }
            return (target, result, DispatchTime.now())
        }) { [weak self, io] target, result, end in
            if result == .written || result == .failed { io.didSet(port, at: end) }
            self?.finish(target, result, completedAt: Double(end.uptimeNanoseconds) * 1e-9)
        }
        if !started {
            suspend()
            onFailure?()
        }
    }

    private func finish(_ target: BacklightWrites.Target, _ result: Port.WriteResult, completedAt: Double? = nil) {
        guard !limit.stopped else { return }
        let completion: BacklightWrites.Completion
        switch result {
        case .written, .unchanged:
            let (latest, level) = writes.withLock { ($0.isLatest(target), $0.hardwareLevel(for: target)) }
            completion = latest ? applyGamma(for: target, at: level) : .gammaNotApplied
        case .failed:
            log("DDC write failed for port \(port.id)")
            completion = .ddcFailed
        case .physicalChanged:
            log("Cannot verify the physical monitor on port \(port.id); dropping brightness writes")
            completion = .physicalChanged
        }
        let action = writes.withLock { $0.finished(target, result: completion, now: Self.now, completedAt: completedAt) }
        advance(action, settling: true)
        if completion == .ddcFailed || completion == .physicalChanged { onFailure?() }
        if completion == .ddcFailed, case .idle = action { holdInterruptedGamma() }
    }

    private func applyGamma(for target: BacklightWrites.Target, at level: Double?) -> BacklightWrites.Completion {
        let applied = target.temporary ? gamma.applyScale(target.gamma) : gamma.apply(target.gamma, at: level)
        if !applied, !gammaUnavailable { log("Software dimming unavailable for port \(port.id)") }
        gammaUnavailable = !applied
        return applied ? .applied : .gammaNotApplied
    }
}

struct BacklightWrites {
    struct Target: Equatable, Sendable {
        let hardware: UInt16?
        let gamma: Float
        var temporary = false
    }

    enum Completion: Equatable, Sendable {
        case applied
        case gammaNotApplied
        case ddcFailed
        case physicalChanged
    }

    static let interval = 0.050
    static let settling = 0.250
    typealias Action = WriteCoalescer<Target>.Action

    private let probe: ProbeResult
    private(set) var effectiveBackend: DisplayBackendKind
    private(set) var isClosed = false
    private var coalescer = WriteCoalescer<Target>()
    private var lastHardware: UInt16?
    // A monitor can ACK a burst but retain the preceding step. Never check a correction twice.
    private var lastSet = -Double.infinity
    private var priorStep: UInt16?
    var checkAt: Double? {
        guard priorStep != nil, !hasPendingWrite, coalescer.lastWritten?.temporary == false else { return nil }
        return lastSet + Self.settling
    }
    // A failed preview SET may have taken effect before the connection dropped.
    private var selectedPreview: UInt16?
    var appliedLevel: Double? { lastHardware.map { Double($0) / Double(probe.maximum) } }
    var hasPendingWrite: Bool { coalescer.hasWork }
    var didRestore: Bool { coalescer.lastWritten?.temporary == true }
    private var latestHardwareOutput: BrightnessOutput?

    init(probe: ProbeResult) {
        self.probe = probe
        effectiveBackend = probe.backend
        if probe.backend == .ddcReadWrite, let hardware = probe.hardware {
            lastHardware = probe.ddcValue(hardware)
        }
    }

    mutating func beginSample(checkingAt now: Double? = nil) -> Bool {
        guard !isClosed, effectiveBackend == .ddcReadWrite, !hasPendingWrite else { return false }
        if let now {
            guard checkAt != nil, (Self.interval ... 2 * Self.settling).contains(now - lastSet) else { return false }
        } else {
            priorStep = nil
        }
        coalescer.occupy()
        return true
    }

    mutating func finishSample(_ reading: ProbeResult?, now: @autoclosure () -> Double) -> (Double?, Action) {
        guard !isClosed else { return (nil, .idle) }
        let level = reading?.backend == .ddcReadWrite && reading?.maximum == probe.maximum ? reading?.hardware : nil
        lastHardware = level.map(probe.ddcValue)
        // Only the preceding raw step suggests a lost SET. A newer gesture wins.
        if let priorStep, lastHardware == priorStep, coalescer.pending == nil, let target = coalescer.lastWritten,
           now() - lastSet <= 0.750 {
            _ = coalescer.submit(target, now: now())
        }
        priorStep = nil
        lastSet = -.infinity
        coalescer.invalidateLastOutput()
        return (level, coalescer.release(now: now(), paced: pacing))
    }

    mutating func invalidateDimming() {
        coalescer.invalidateLastOutput()
    }

    func accepts(temporary: Bool) -> Bool {
        !isClosed && (!temporary || effectiveBackend == probe.backend)
    }

    mutating func submit(_ output: BrightnessOutput, now: @autoclosure () -> Double, temporary: Bool = false) -> Action {
        guard accepts(temporary: temporary) else { return .idle }
        let target: Target
        if effectiveBackend.supportsHardware {
            latestHardwareOutput = output
            target = Target(hardware: probe.ddcValue(output.hardware),
                            gamma: Self.gammaScale(output.gammaScale), temporary: temporary)
        } else {
            // The caller still supplies hardware-mode values after a fallback.
            let floor = CalibrationCurve.minGamma
            let scale = probe.backend.supportsHardware
                ? min(output.gammaScale, floor + (1 - floor) * Self.normalized(output.hardware))
                : output.gammaScale
            target = Target(hardware: nil, gamma: Self.gammaScale(scale), temporary: temporary)
        }
        return coalescer.submit(target, now: now(), paced: pacing)
    }

    mutating func afterVerification(_ initial: Target) -> Target {
        let target = coalescer.takePending() ?? initial
        selectedPreview = target.temporary ? hardwareWrite(for: target) : nil
        return target
    }

    func hardwareWrite(for target: Target) -> UInt16? {
        target.hardware == lastHardware ? nil : target.hardware
    }

    func hardwareLevel(for target: Target) -> Double? {
        target.hardware.map { Double($0) / Double(probe.maximum) }
    }

    func isLatest(_ target: Target) -> Bool {
        coalescer.pending.map { $0 == target } ?? true
    }

    mutating func timerFired(now: Double) -> Action {
        coalescer.takeReady(now: now, paced: pacing)
    }

    mutating func finished(_ target: Target, result: Completion, now: @autoclosure () -> Double,
                           completedAt: Double? = nil) -> Action {
        guard !isClosed else { return .idle }
        switch result {
        case .applied, .gammaNotApplied:
            let written = hardwareWrite(for: target)
            if let written {
                let end = completedAt ?? now()
                let ordinary = effectiveBackend == .ddcReadWrite && !target.temporary
                priorStep = ordinary && end - lastSet <= Self.settling ? lastHardware : nil
                lastSet = ordinary ? end : -.infinity
                lastHardware = written
                selectedPreview = nil
            }
            return coalescer.writeFinished(target, succeeded: result == .applied, now: now(),
                                           cooldown: written == nil ? 0 : Self.interval,
                                           completedAt: completedAt, paced: pacing)
        case .ddcFailed:
            // Preview failures must not make temporary attenuation permanent.
            if coalescer.pending?.temporary ?? target.temporary {
                cancel()
                return .idle
            }
            let output = latestHardwareOutput!
            latestHardwareOutput = nil
            coalescer = WriteCoalescer()
            effectiveBackend = .gammaFallback
            return submit(output, now: now())
        case .physicalChanged:
            cancel()
            return .idle
        }
    }

    func interrupted(_ request: CalibrationRestore) -> CalibrationRestore {
        let preview = BrightnessOutput(hardware: appliedLevel ?? request.original.hardware, gammaScale: request.preview.gammaScale)
        let possible = selectedPreview.map { Double($0) / Double(probe.maximum) }
        return .init(original: request.original, preview: preview, possiblePreview: possible)
    }

    private var pacing: (Target) -> Bool {
        let cached = lastHardware
        return { $0.hardware != nil && $0.hardware != cached }
    }

    mutating func cancel() {
        guard !isClosed else { return }
        isClosed = true
        latestHardwareOutput = nil
        coalescer = WriteCoalescer()
    }

    private static func normalized(_ value: Double) -> Double { max(0, min(1, value)) }

    private static func gammaScale(_ value: Double) -> Float { Float(max(CalibrationCurve.minGamma, min(1, value))) }
}

@MainActor
final class DisplayGamma {
    // Readback can be quantized. Unordered differences fail closed, including in the scalar tail.
    nonisolated static func matchesRamp(_ actual: [Float], _ expected: [Float]) -> Bool {
        guard actual.count == expected.count else { return false }
        let a = actual.span.bytes, b = expected.span.bytes
        let bound = SIMD16<Float>(repeating: 1.0 / 255.0)
        var matches = SIMDMask<SIMD16<Int32>>(repeating: true)
        var i = 0
        while i <= actual.count - 16 {
            let offset = i * MemoryLayout<Float>.stride
            let x = a.unsafeLoadUnaligned(fromByteOffset: offset, as: SIMD16<Float>.self)
            let y = b.unsafeLoadUnaligned(fromByteOffset: offset, as: SIMD16<Float>.self)
            let delta = x - y
            matches .&= (delta .<= bound) .& (delta .>= -bound)
            i += 16
        }
        return all(matches) && (i..<actual.count).allSatisfy { abs(actual[$0] - expected[$0]) <= 1.0 / 255.0 }
    }

    private struct Table: Equatable {
        private let entries: [Float]

        static func read(_ displayID: CGDirectDisplayID) -> Self? {
            let capacity = CGDisplayGammaTableCapacity(displayID)
            guard capacity > 0 else { return nil }
            let stride = Int(capacity)
            let entries = [Float](unsafeUninitializedCapacity: 3 * stride) { buffer, initialized in
                initialized = 0
                let red = buffer.baseAddress!, green = red + stride, blue = green + stride
                var count: UInt32 = 0
                guard CGGetDisplayTransferByTable(displayID, capacity, red, green, blue, &count) == .success,
                      count > 0, count <= capacity else { return }
                let used = Int(count)
                if used < stride {
                    let bytes = used * MemoryLayout<Float>.stride
                    memmove(red + used, green, bytes)
                    memmove(red + 2 * used, blue, bytes)
                }
                initialized = 3 * used
            }
            return entries.isEmpty ? nil : Self(entries: entries)
        }

        func write(_ displayID: CGDirectDisplayID) -> Bool {
            entries.withUnsafeBufferPointer {
                let red = $0.baseAddress!, count = $0.count / 3
                return CGSetDisplayTransferByTable(displayID, UInt32(count), red, red + count, red + 2 * count) == .success
            }
        }

        func scaled(_ scale: Float) -> Self { Self(entries: vDSP.multiply(scale, entries)) }

        func approximates(_ other: Self) -> Bool {
            DisplayGamma.matchesRamp(entries, other.entries)
        }
    }

    private let displayID: CGDirectDisplayID
    private let identity: CFUUID?
    private var owned: (baseline: Table, applied: Table)?
    private(set) var scale: Double = 1
    var handoff: DimmingHandoff?
    var onHandoffChange: (() -> Void)?

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        self.identity = CGDisplayIsOnline(displayID) != 0 && CGDisplayIsBuiltin(displayID) == 0
            ? CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue()
            : nil
    }

    private var isCurrent: Bool {
        guard let identity, CGDisplayIsOnline(displayID) != 0,
              let current = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return false }
        return CFEqual(identity, current)
    }

    func apply(_ scale: Float, at hardware: Double?) -> Bool {
        let before = handoff
        let requested = hardware == nil && handoff != nil ? min(scale, Float(self.scale)) : scale
        let applied = DimmingHandoff.commit(&handoff, at: hardware, requested: requested, write: applyScale)
        if handoff != before { onHandoffChange?() }
        return applied
    }

    func applyScale(_ scale: Float) -> Bool {
        guard scale < 1 else { return restore() }
        guard isCurrent, CGDisplayIsInMirrorSet(displayID) == 0, let current = Table.read(displayID) else { return false }
        let baseline: Table
        if let owned, current == owned.applied {
            if Double(scale) == self.scale { return true }
            baseline = owned.baseline
        } else {
            owned = nil
            baseline = current
        }
        let target = baseline.scaled(scale)
        if target == current { self.scale = Double(scale); return true }
        guard isCurrent, target.write(displayID) else { return false }
        // Keep the ramp the driver accepted, unless another owner already replaced it.
        owned = (baseline, target)
        guard isCurrent else { return false }
        if let actual = Table.read(displayID) {
            guard actual.approximates(target) else {
                owned = nil
                return false
            }
            owned = actual == baseline ? nil : (baseline, actual)
        }
        self.scale = Double(scale)
        return true
    }

    func restore() -> Bool {
        guard let owned else { scale = 1; return true }
        guard isCurrent, let current = Table.read(displayID) else { return false }
        if current == owned.applied {
            guard isCurrent, owned.baseline.write(displayID) else { return false }
        }
        self.owned = nil
        scale = 1
        return true
    }
}
