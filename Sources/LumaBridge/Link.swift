import CoreGraphics
import Foundation

@MainActor final class Link {
    let candidate: Candidate
    let detection: Candidate.Detection
    var curve = CalibrationCurve.linear { didSet { curveSummary = "" } }
    private var curveSummary = ""
    let light: Backlight?
    let gamma: DisplayGamma
    private var echoes = Echoes()
    private var nativeLevel: Double?
    private(set) var warning = ""
    private var aligned = false

    var probe: ProbeResult { detection.probe }
    var id: UInt32 { candidate.display }
    var key: String { candidate.key }
    var backend: DisplayBackendKind { light?.effectiveBackend ?? probe.backend }

    init(_ candidate: Candidate, _ detection: Candidate.Detection, io: LuminanceIO<Port>, inheriting previous: Link? = nil) {
        self.candidate = candidate
        self.detection = detection
        nativeLevel = candidate.native
        gamma = previous?.gamma ?? DisplayGamma(displayID: candidate.display)
        if !detection.occupied, let bus = candidate.bus, candidate.native == nil, detection.probe.backend.supportsHardware {
            light = Backlight(port: bus, gamma: gamma, probe: detection.probe, io: io)
        } else {
            light = nil
        }
    }

    func carryDimming(from previous: Link?, baseline: Double?) {
        guard backend.supportsHardware else { gamma.handoff = nil; return }
        if previous?.backend == backend, previous?.key == key { return }
        if gamma.scale < 1 {
            let reading = backend == .nativeDisplayServices ? nil : probe.hardware ?? baseline
            gamma.handoff = DimmingHandoff(reference: reading, initialScale: gamma.scale)
        }
    }

    func restoreHeldScale(_ scale: Double, baseline: Double?) {
        guard !detection.occupied, (CalibrationCurve.minGamma..<1).contains(scale), scale < gamma.scale,
              candidate.isCurrent(), gamma.applyScale(Float(scale)) else { return }
        if backend.supportsHardware {
            gamma.handoff = DimmingHandoff(reference: currentProbe.hardware ?? baseline, initialScale: scale)
        }
    }

    var currentProbe: ProbeResult {
        let value = nativeLevel ?? light?.lastHardware ?? probe.hardware
        return ProbeResult(backend: probe.backend, hardware: value, maximum: probe.maximum)
    }

    func refreshNative(_ value: Double?) -> Bool {
        guard (value != nil) == (candidate.native != nil) else { return false }
        if let value, gamma.handoff?.reference == nil { gamma.handoff?.reference = value }
        nativeLevel = value
        return true
    }

    // A native slider can still move when the calibrated master has saturated.
    func followNativeDimming() {
        guard gamma.handoff != nil, let nativeLevel else { return }
        apply(curve.invert(targetY: nativeLevel), source: id)
    }

    func receiveNative(_ value: Double) -> Double? {
        if echoes.consume(value, now: ProcessInfo.processInfo.systemUptime) { return nil }
        guard nativeLevel.map({ abs($0 - value) > 0.00001 }) ?? true else { return nil }
        nativeLevel = value
        return curve.invert(targetY: value)
    }

    func restore(_ level: Double, handoff: DimmingHandoff?, increasing: Bool = false) {
        guard !detection.occupied else { return }
        let current = currentProbe
        // Keep night attenuation if the curve bottoms out above the live reading.
        if !increasing, current.wouldBrighten(to: curve.evaluate(at: level)) {
            aligned = false
            if let scale = handoff?.heldScale(at: current.hardware) {
                restoreHeldScale(scale, baseline: current.hardware)
            }
            return
        }
        let next = backend.supportsHardware && handoff?.valid == true ? handoff : nil
        if gamma.handoff != next {
            gamma.handoff = next
            light?.invalidateDimming()
        }
        apply(level)
    }

    func sampleForCalibration() async throws -> BrightnessOutput {
        let before = currentProbe.hardware
        let measured: Double?
        switch backend {
        case .ddcReadWrite: measured = await light?.sample()
        case .nativeDisplayServices:
            measured = DisplayServices.nativeLevel(id)
            if let measured { nativeLevel = measured }
        case .ddcWriteOnly, .gammaFallback:
            throw BridgeError("Display \(id) has no hardware readback.")
        }
        guard let measured, candidate.isCurrent() else {
            throw BridgeError("Could not read the starting brightness of display \(id). No preview applied.")
        }
        if before != measured { aligned = false }
        return BrightnessOutput(hardware: measured, gammaScale: gamma.scale)
    }

    func apply(_ level: Double, source: UInt32? = nil, increasing: Bool = true) {
        guard !detection.occupied else { return }
        let output = curve.output(for: level, supportsHardware: probe.backend.supportsHardware)
        // Never brighten a below-curve panel on Down. Once aligned, let reversals replace queued writes.
        if !aligned && !increasing && currentProbe.wouldBrighten(to: output.hardware) { return }
        aligned = true
        write(output, source: source)
    }

    @discardableResult
    func write(_ output: BrightnessOutput, source: UInt32? = nil, temporary: Bool = false) -> Bool {
        if let light {
            light.apply(output, temporary: temporary)
            return !light.gammaUnavailable
        }
        guard candidate.isCurrent() else { return false }
        warning = ""
        if let nativeLevel, source != id, abs(output.hardware - nativeLevel) > 0.00001 {
            if DisplayServices.set(id, output.hardware) {
                echoes.record(output.hardware, now: ProcessInfo.processInfo.systemUptime)
                self.nativeLevel = Double(Float(output.hardware))
            } else { warning = "macOS brightness write failed" }
        }
        let scale = Float(output.gammaScale)
        let applied = temporary ? gamma.applyScale(scale) : gamma.apply(scale, at: nativeLevel)
        if !applied {
            warning = candidate.mirrored ? "software dimming unavailable while mirrored" : "software dimming unavailable"
        }
        return warning.isEmpty
    }

    func releaseGamma() {
        if !gamma.restore() { log("\(key): could not restore software dimming on detached display") }
    }

    func status(at master: Double) -> String {
        let backend = self.backend
        let failure = light?.gammaUnavailable == true ? "software dimming unavailable" : warning
        var info = detection.detail
        if !failure.isEmpty { info += info.isEmpty ? failure : "; " + failure }
        if curveSummary.isEmpty {
            curveSummary = (0...4).map { number(curve.evaluate(at: Double($0) / 4) * 100) }.joined(separator: " ")
        }
        let output = curve.output(for: master, supportsHardware: backend.supportsHardware)
        let target: String
        if !aligned, let actual = currentProbe.hardware {
            target = "holding \(percent(actual)), "
        } else {
            target = backend.supportsHardware ? "target \(percent(output.hardware)), " : ""
        }
        let scale = gamma.handoff == nil ? output.gammaScale : gamma.scale
        return "\(id) \(candidate.name): \(backend.displayLabel)\(info.isEmpty ? "" : " (\(info))"), \(target)scale \(percent(scale)), curve \(curveSummary)"
    }
}

func percent(_ level: Double) -> String { number(level * 100, precise: true) + "%" }

// Use printf at half steps where multiplication may hide the direction of rounding.
func number(_ value: Double, precise: Bool = false) -> String {
    let scale = precise ? 100 : 10
    let scaled = abs(value) * Double(scale)
    let rounded = scaled.rounded()
    guard abs(scaled - rounded) != 0.5, rounded <= 100 * Double(scale) else {
        return String(format: precise ? "%.2f" : "%.1f", value)
    }
    return String(unsafeUninitializedCapacity: 7) { out in
        let digits = Int(rounded), whole = digits / scale
        var count = 0
        func push(_ byte: UInt8) { out[count] = byte; count += 1 }
        if value.sign == .minus { push(45) }
        if whole == 100 { push(49) }
        if whole >= 10 { push(UInt8(whole / 10 % 10) + 48) }
        push(UInt8(whole % 10) + 48)
        push(46)
        if precise { push(UInt8(digits / 10 % 10) + 48) }
        push(UInt8(digits % 10) + 48)
        return count
    }
}
