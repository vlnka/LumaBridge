import Foundation

struct DeskState: Codable, Equatable {
    let level: Double
    let anchors: [String: Double]
    let pivot: Double?
    let routes: String?
    var dimming: [String: DimmingHandoff]?
    var heldScales: [String: Double]?
    var individual: [String: Double]?

    init(level: Double, anchors: [String: Double] = [:], pivot: Double? = nil, routes: String? = nil) {
        self.level = level
        self.anchors = anchors
        self.pivot = pivot
        self.routes = routes
    }

    init(from decoder: Decoder) throws {
        if let values = try? decoder.container(keyedBy: CodingKeys.self) {
            self.init(level: try values.decode(Double.self, forKey: .level),
                      anchors: try values.decode([String: Double].self, forKey: .anchors),
                      pivot: try values.decodeIfPresent(Double.self, forKey: .pivot),
                      routes: try values.decodeIfPresent(String.self, forKey: .routes))
            dimming = try values.decodeIfPresent([String: DimmingHandoff].self, forKey: .dimming)
            heldScales = try values.decodeIfPresent([String: Double].self, forKey: .heldScales)
            individual = try values.decodeIfPresent([String: Double].self, forKey: .individual)
        } else {
            self.init(level: try decoder.singleValueContainer().decode(Double.self))
        }
    }
}

// After wake even the connected list can temporarily omit a peer.
struct WakeGroup {
    private var desk: Desk?
    let routes: [String: DisplayBackendKind]
    let deadline: ContinuousClock.Instant
    private let provisional: Set<String>
    private var selection: Double?
    private var starts: [String: Double] = [:]
    private var individual: [String: Double] = [:]
    private var delivered: [String: Double] = [:]

    init(desk: Desk, routes: [String: DisplayBackendKind], deadline: ContinuousClock.Instant,
         provisional: Set<String> = []) {
        self.provisional = provisional
        self.desk = desk
        self.routes = routes
        self.deadline = deadline
    }

    mutating func invalidateScene() {
        desk = nil
        selection = nil
    }

    mutating func select(_ level: Double, from previous: Double) {
        if selection == nil {
            let base = individual.isEmpty ? previous : desk?.master ?? previous
            for key in routes.keys { starts[key] = desk?.independentLevel(for: key) ?? base }
        }
        for (key, value) in individual { starts[key] = value }
        individual.removeAll()
        selection = level
    }

    // A provisional desk’s ceiling must not change an absent, unedited member.
    mutating func select(_ level: Double, for key: String, from previous: Double) {
        if individual.updateValue(level, forKey: key) == nil { starts[key] = previous }
        delivered[key] = level
    }

    mutating func sent(to key: String) { delivered[key] = selection }
    mutating func interrupted(_ key: String) { delivered[key] = nil }

    func catchUp(_ key: String, limitedTo level: Double? = nil) -> Desk.Recall {
        guard let target = individual[key] ?? selection, let start = starts[key] else { return .saved }
        if delivered[key] == target { return .limitOnly }
        return .gesture(increasing: (level ?? target) > (delivered[key] ?? start))
    }

    func isProvisional(_ key: String) -> Bool {
        routes[key] == nil && provisional.contains(key)
    }

    func covers(_ keys: some Collection<String>, reported: Int, now: ContinuousClock.Instant) -> Bool {
        now < deadline && reported <= routes.count && keys.allSatisfy { routes[$0] != nil || provisional.contains($0) }
    }

    mutating func resume(_ monitors: [String: ProbeResult], occupied: Set<String> = []) -> Desk? {
        guard let desk else { return nil }
        // A reserved bus can temporarily look like a software-only connection.
        guard monitors.allSatisfy({ occupied.contains($0.key) || routes[$0.key] == $0.value.backend }) else {
            invalidateScene()
            return nil
        }
        let partial = monitors.count < routes.count || !occupied.isEmpty
        guard partial || selection != nil || !individual.isEmpty else { return nil }
        var result = Desk(resuming: desk, selection: selection, partial: partial)
        for (key, level) in individual { _ = result.select(level, for: key) }
        return result
    }
}

struct Desk {
    static func excluding(_ key: String, from levels: [String: DeskState]) -> [String: DeskState] {
        guard !key.isEmpty else { return levels }
        func contains(_ id: String) -> Bool {
            var remaining = id[...]
            while let separator = remaining.firstIndex(of: "+") {
                if remaining[..<separator] == key { return true }
                remaining = remaining[remaining.index(after: separator)...]
            }
            return remaining == key
        }
        var result = levels
        for id in levels.keys where contains(id) { result[id] = nil }
        return result
    }

    let id: String
    private(set) var initial: Double
    private(set) var restored: Bool
    private(set) var partial: Bool
    var persistentID: String? { partial ? nil : id }
    let anchors: [String: Double]
    let pivot: Double
    private let routes: String
    private(set) var heldScales: [String: Double]
    private let members: [String]
    private var mainIndex = 0
    // The split buffer follows member order. Allocate only on the first independent edit.
    private var separate: [Double] = []
    private var selected: Double?
    private enum Mode { case initial, shared, individual }
    private var mode = Mode.initial

    var primary: String? { members.isEmpty ? nil : members[mainIndex] }
    var isSplit: Bool { mode == .individual }
    var master: Double { isSplit ? separate[mainIndex] : selected ?? initial }

    fileprivate func independentLevel(for key: String) -> Double? {
        guard isSplit, let index = members.firstIndex(of: key) else { return nil }
        return separate[index]
    }

    func level(for key: String) -> Double { independentLevel(for: key) ?? master }

    mutating func prioritize(_ key: String?) {
        mainIndex = key.flatMap { members.firstIndex(of: $0) } ?? 0
    }

    mutating func select(_ value: Double, for key: String) -> Double? {
        guard (0...1).contains(value), let index = members.firstIndex(of: key) else { return nil }
        let current = isSplit ? separate[index] : master
        if members.count == 1 { return select(value) ? current : nil }
        guard abs(current - value) > 0.000001 else { return nil }
        if !isSplit {
            // Refill only on split: shared gestures can retain the old array to compute direction.
            if separate.isEmpty { separate = Array(repeating: current, count: members.count) }
            else { separate.withUnsafeMutableBufferPointer { $0.update(repeating: current) } }
            mode = .individual
        }
        separate[index] = value
        return current
    }

    // Discovery only observes. The first gesture on a new desk may still need to synchronize.
    mutating func select(_ value: Double) -> Bool {
        guard value.isFinite else { return false }
        let level = min(1, max(0, value))
        guard mode != .shared || abs(level - master) > 0.000001 else { return false }
        mode = .shared
        selected = level
        return true
    }

    // Use the upper safe edge, not the middle of a DDC step or the start of a plateau.
    // A display below its calibrated minimum must not constrain its peers.
    mutating func limitRestore(to probe: ProbeResult, using curve: CalibrationCurve, for key: String? = nil) {
        let index = isSplit ? key.flatMap { members.firstIndex(of: $0) } : nil
        let target = index.map { separate[$0] } ?? initial
        func exceeds(_ x: Double) -> Bool { probe.wouldBrighten(to: curve.evaluate(at: x)) }
        guard restored, let hardware = probe.hardware, exceeds(target), !exceeds(0) else { return }
        // Certify the first forbidden value in raw device units despite rounding and plateaus.
        let threshold = probe.backend == .ddcReadWrite
            ? (Double(probe.ddcValue(hardware)) + 0.5) / Double(probe.maximum)
            : (hardware + 0.00001).nextUp
        let estimate = min(target, curve.invert(targetY: threshold))
        let radius = max(estimate * 0x1p-34, estimate.ulp)
        var low = max(0, estimate - radius), high = min(target, estimate + radius)
        if exceeds(low) { low = 0 }
        if !exceeds(high) { high = target }
        while high - low > max(high * 0x1p-32, high.ulp) {
            let mid = (low + high) * 0.5
            if exceeds(mid) { high = mid } else { low = mid }
        }
        if let index { separate[index] = low }
        else { selected = min(master, low) }
    }

    // Only the blocked panel needs to catch up with input received during wake.
    enum Recall: Equatable {
        case hold, limitOnly, saved, gesture(increasing: Bool)
        var limitsMaster: Bool { self == .saved || self == .limitOnly }
    }

    func recall(for id: UInt32, occupied: Bool, fresh: Bool, waiting: [UInt32: Bool]) -> Recall {
        guard restored, !occupied else { return .hold }
        if partial { return .limitOnly }
        if waiting.isEmpty {
            // Retained readings cap recall but do not authorize a new write.
            return fresh ? .saved : .limitOnly
        }
        guard fresh, let increasing = waiting[id] else { return .hold }
        return .gesture(increasing: increasing)
    }

    fileprivate init(resuming previous: Desk, selection: Double?, partial: Bool) {
        self = previous
        if let selection { _ = select(selection) }
        initial = master
        selected = nil
        restored = true
        self.partial = partial
        heldScales = [:]
    }

    init(monitors: [String: ProbeResult], curves: Curves, saved: [String: DeskState],
         softwareScales: [String: Double] = [:], connected: Int? = nil, main: String? = nil, recall: Bool = true) {
        var keys = Array(monitors.keys)
        keys.sortDisplays(by: <)
        members = keys
        mainIndex = main.flatMap { keys.firstIndex(of: $0) } ?? 0
        let setup = keys.joined(separator: "+")
        // A software ceiling of 1 must never become a write of 100% on a new bus.
        routes = keys.reduce(into: "") { result, key in
            switch monitors[key]!.backend {
            case .nativeDisplayServices: result += "N"
            case .ddcReadWrite: result += "D"
            case .ddcWriteOnly: result += "W"
            case .gammaFallback: result += "S"
            }
        }
        id = setup
        partial = (connected ?? keys.count) > keys.count
        let known = partial ? nil : saved[setup]
        heldScales = known?.routes == routes ? known?.heldScales ?? [:] : [:]
        let previous = recall ? known : nil
        let split: [Double] = previous?.individual.map { saved in keys.map { saved[$0] ?? -1 } } ?? []
        let validSplit = previous?.individual == nil || (keys.count > 1 && previous?.individual?.count == keys.count &&
            split.allSatisfy { (0...1).contains($0) })
        if let state = previous, state.heldScales == nil, (0...1).contains(state.level),
           state.routes == routes || (state.routes == nil && !routes.contains("N")),
           validSplit,
           (0...1).contains(state.pivot ?? 0.5), state.anchors.values.allSatisfy({ (0...1).contains($0) }) {
            initial = state.level
            separate = split
            anchors = state.anchors
            pivot = state.pivot ?? 0.5
            restored = true
            mode = split.isEmpty ? .shared : .individual
            return
        }
        // Anchor unfamiliar panels at their existing levels. Persist only after a gesture.
        restored = false
        var anchors: [String: Double] = [:]
        // Missing values sort last and cannot supply a fallback level.
        var calibrated: [Double] = []
        for (index, key) in keys.enumerated() {
            let probe = monitors[key]!
            let current: Double?
            if let value = probe.hardware { current = value }
            else if probe.backend == .ddcWriteOnly { current = curves.baselines?[key] }
            else {
                let floor = CalibrationCurve.minGamma
                let held = heldScales[key].flatMap { (floor...1).contains($0) ? $0 : nil } ?? 1
                current = max(0, (min(held, softwareScales[key] ?? 1) - floor) / (1 - floor))
            }
            let calibration = Curves.calibrationKey(key, probe.backend)
            let curve = curves.curve(for: calibration, setup: partial ? nil : setup)
            if curve != nil || probe.backend == .nativeDisplayServices {
                guard let current else { continue }
                if calibrated.isEmpty { calibrated = .init(repeating: .infinity, count: keys.count) }
                calibrated[index] = curve?.invert(targetY: current) ?? current
            } else if let current, (0...1).contains(current) {
                anchors[key] = current
            } else if probe.backend == .gammaFallback {
                anchors[key] = 1
            }
        }
        if !calibrated.isEmpty {
            let reference = calibrated[mainIndex].isFinite ? calibrated[mainIndex] : calibrated.min()!
            initial = reference
            if calibrated.contains(where: { $0.isFinite && abs($0 - reference) > 0.000001 }) {
                for i in calibrated.indices where !calibrated[i].isFinite { calibrated[i] = reference }
                separate = calibrated
                mode = .individual
            }
        } else if monitors.values.allSatisfy({ !$0.backend.supportsHardware }) {
            initial = anchors.values.min() ?? 1
            if monitors.count == 1 { anchors.removeAll() }
        } else if monitors.count == 1, let raw = anchors.values.first {
            initial = CalibrationCurve.defaultPerceptual.invert(targetY: raw)
            anchors.removeAll()
        } else {
            initial = 0.5
        }
        self.anchors = anchors
        pivot = initial
    }

    func curve(for key: String, probe: ProbeResult, preferences: Curves) -> CalibrationCurve {
        let calibration = Curves.calibrationKey(key, probe.backend)
        if let custom = preferences.curve(for: calibration, setup: restored ? id : persistentID) { return custom }
        if probe.backend == .nativeDisplayServices { return .linear }
        let fallback: CalibrationCurve = probe.backend == .gammaFallback ? .linear : .defaultPerceptual
        guard let raw = anchors[key] else { return fallback }
        if pivot == 1 {
            return CalibrationCurve(points: [.init(x: 0, y: 0), .init(x: 1, y: raw)])
        }
        if pivot == 0 {
            return CalibrationCurve(points: [.init(x: 0, y: raw), .init(x: 1, y: 1)])
        }
        return CalibrationCurve(points: [
            .init(x: 0, y: 0), .init(x: pivot / 2, y: raw * 0.32), .init(x: pivot, y: raw),
            .init(x: (pivot + 1) / 2, y: raw + (1 - raw) * 0.43), .init(x: 1, y: 1)
        ])
    }

    // Restore only attenuation that was actually applied while the bus was unavailable.
    func carrying(_ scales: [String: Double]) -> DeskState {
        var result = DeskState(level: initial, routes: routes)
        result.heldScales = scales
        return result
    }

    func state(at level: Double, dimming: [String: DimmingHandoff] = [:]) -> DeskState {
        var result = DeskState(level: level, anchors: anchors, pivot: pivot, routes: routes)
        if !dimming.isEmpty { result.dimming = dimming }
        if isSplit {
            var individual = [String: Double](minimumCapacity: members.count)
            for i in members.indices { individual[members[i]] = separate[i] }
            result.individual = individual
        }
        return result
    }
}

extension CalibrationCurve {
    static let linear = CalibrationCurve(points: [.init(x: 0, y: 0), .init(x: 1, y: 1)])
}

// After hardware recovers, unwind attenuation only as brightness increases.
struct DimmingHandoff: Codable, Equatable {
    var reference: Double?
    let initialScale: Double

    var valid: Bool {
        (CalibrationCurve.minGamma...1).contains(initialScale) && (0...1).contains(reference ?? 0)
    }

    func heldScale(at hardware: Double?) -> Double? {
        guard valid else { return nil }
        var copy = self
        return hardware.map { copy.scale(at: $0) } ?? initialScale
    }

    static func commit(_ state: inout Self?, at hardware: Double?, requested: Float,
                       write: (Float) -> Bool) -> Bool {
        guard var next = state else { return write(requested) }
        let cap = hardware.map { next.scale(at: $0) } ?? next.initialScale
        guard write(min(requested, Float(cap))) else { return false }
        state = cap == 1 ? nil : next
        return true
    }

    mutating func scale(at level: Double) -> Double {
        let start = min(reference ?? level, level)
        reference = start
        guard level > start else { return initialScale }
        if level == 1 { return 1 }
        return initialScale + (1 - initialScale) * (level - start) / (1 - start)
    }
}

struct Echoes {
    private var sent: [(level: Double, time: TimeInterval)] = []

    mutating func record(_ level: Double, now: TimeInterval) {
        sent.removeAll { now - $0.time > 0.4 }
        if sent.count == 32 { sent.removeFirst() }
        sent.append((level, now))
    }

    mutating func consume(_ value: Double, now: TimeInterval) -> Bool {
        guard let index = sent.firstIndex(where: { abs($0.level - value) < 0.001 && now - $0.time <= 0.4 }) else { return false }
        sent.remove(at: index)
        return true
    }
}
