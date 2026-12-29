import Foundation

// Run as a standalone executable; never opens ports or starts UI or timers.
@main struct InvariantModel {
    static func verify(_ condition: Bool, line: Int = #line) {
        guard condition else {
            print("Invariant failed at line \(line)")
            exit(1)
        }
    }

    struct WriteModel {
        var inFlight: Int?
        var pending: Int?
        var acknowledged: Int?
        var readyAt = 0
        var time = 0

        typealias Action = WriteCoalescer<Int>.Action

        mutating func nextAction() -> Action {
            guard inFlight == nil, let pending else { return .idle }
            if pending == acknowledged {
                self.pending = nil
                return .idle
            }
            if time < readyAt { return .scheduleAfter(Double(readyAt - time)) }
            self.pending = nil
            inFlight = pending
            return .writeNow(pending)
        }
    }

    static func writes(_ state: WriteCoalescer<Int>, _ model: WriteModel, depth: Int) -> Int {
        guard depth > 0 else { return 1 }
        var checked = 1
        for command in 0...6 {
            var state = state, model = model
            let action: WriteModel.Action
            switch command {
            case 0...2:
                model.pending = command
                action = state.submit(command, now: Double(model.time))
            case 3:
                model.time += 1
                action = state.takeReady(now: Double(model.time))
            default:
                guard let target = model.inFlight else { continue }
                let succeeded = command != 5
                model.inFlight = nil
                model.acknowledged = succeeded ? target : nil
                model.readyAt = model.time + 2
                let completed = model.time
                if command == 6 { model.time += 3 } // Main actor resumes after the whole cooldown.
                action = state.writeFinished(target, succeeded: succeeded, now: Double(model.time),
                                             cooldown: 2, completedAt: Double(completed))
            }
            verify(action == model.nextAction())
            verify(state.pending == model.pending && state.lastWritten == model.acknowledged)
            verify(state.hasWork == (model.inFlight != nil || model.pending != nil))
            checked += writes(state, model, depth: depth - 1)
        }
        return checked
    }

    static func routing(_ desk: Desk, _ levels: [Double], main: Int, keys: [String], depth: Int) -> Int {
        verify(desk.master == levels[main])
        for (index, key) in keys.enumerated() { verify(desk.level(for: key) == levels[index]) }
        guard depth > 0 else { return 1 }
        var checked = 1
        for index in keys.indices {
            var changed = desk
            changed.prioritize(keys[index])
            checked += routing(changed, levels, main: index, keys: keys, depth: depth - 1)
            for level in [0.0, 0.5, 1.0] {
                var changed = desk, expected = levels
                verify(changed.select(level, for: keys[index]) == (level == levels[index] ? nil : levels[index]))
                expected[index] = level
                checked += routing(changed, expected, main: main, keys: keys, depth: depth - 1)
            }
        }
        for step in [-1.0 / 16, 0, 1.0 / 16] {
            var changed = desk
            _ = changed.select(desk.master + step)
            verify(!changed.isSplit)
            let expected = Array(repeating: min(1, max(0, levels[main] + step)), count: levels.count)
            checked += routing(changed, expected, main: main, keys: keys, depth: depth - 1)
        }
        return checked
    }

    static func curve(_ knots: [Double]) -> Int {
        let curve = CalibrationCurve(points: knots.enumerated().map { .init(x: Double($0.offset) / 4, y: $0.element) })
        var lastOutput = -Double.infinity, lastInverse = -Double.infinity
        for index in 0...512 {
            let x = Double(index) / 512, y = curve.evaluate(at: x)
            verify(y >= lastOutput && (-0.85...1).contains(y))
            verify(curve.evaluate(at: x.nextDown) <= y && y <= curve.evaluate(at: x.nextUp))
            let inverse = curve.invert(targetY: 1.85 * x - 0.85)
            verify(inverse >= lastInverse && (0...1).contains(inverse))
            lastOutput = y
            lastInverse = inverse
            let hardware = curve.output(for: x, supportsHardware: true)
            let software = curve.output(for: x, supportsHardware: false)
            verify((0...1).contains(hardware.hardware) && (0.15...1).contains(hardware.gammaScale))
            verify(hardware.gammaScale == 1 || hardware.hardware == 0)
            verify(software.hardware == 0 && (0.15...1).contains(software.gammaScale))
        }
        for (index, level) in knots.enumerated() { verify(curve.evaluate(at: Double(index) / 4) == level) }
        return 513
    }

    static func curves(_ prefix: [Double] = [], from start: Int = 0) -> Int {
        let values = [-0.85, -0.05, 0, 0.2, 0.5, 0.9, 1]
        if prefix.count == 5 { return curve(prefix) }
        return values.indices.dropFirst(start).reduce(0) { $0 + curves(prefix + [values[$1]], from: $1) }
    }

    static func caps() -> Int {
        func curve(_ points: [(Double, Double)]) -> CalibrationCurve {
            CalibrationCurve(points: points.map { .init(x: $0.0, y: $0.1) })
        }
        let cases: [CalibrationCurve] = [
            .linear, .defaultPerceptual,
            curve([(0, -0.85), (0.2, 0), (0.7, 0.5), (0.9, 0.5), (1, 1)]),
            curve([(0, 0.15), (0.05, 0.16), (0.5, 0.165), (0.9, 0.25), (1, 0.28)])
        ]
        let opening = ProbeResult(backend: .ddcReadWrite, hardware: 1, maximum: 100)
        let state = Desk(monitors: ["panel": opening], curves: Curves(), saved: ["panel": .init(level: 1)])
        var checked = 0
        for curve in cases {
            for maximum in [1, 2, 5, 7, 10, 31, 100, 255, 1000, 65535] {
                for raw in stride(from: 0, through: maximum, by: max(1, maximum / 1024)) {
                    for backend in [DisplayBackendKind.ddcReadWrite, .nativeDisplayServices] {
                        let reading = ProbeResult(backend: backend, hardware: Double(raw) / Double(maximum), maximum: maximum)
                        var restored = state
                        restored.limitRestore(to: reading, using: curve)
                        let x = restored.master
                        if reading.wouldBrighten(to: curve.evaluate(at: 0)) { verify(x == 1) }
                        else {
                            verify(!reading.wouldBrighten(to: curve.evaluate(at: x)))
                            verify(x > 1 - 0x1p-31 || reading.wouldBrighten(to: curve.evaluate(at: x + 0x1p-31)))
                        }
                        checked += 1
                    }
                }
            }
        }
        return checked
    }

    static func assignments() -> Int {
        let ids = [
            Identity(vendor: 1, model: 1, serial: 0), .init(vendor: 1, model: 1, serial: 1),
            .init(vendor: 1, model: 1, serial: 2, serialText: "test"),
            .init(vendor: 1, model: 1, serial: 3, serialText: "other"),
            .init(vendor: 1, model: 2, serial: 2), .init(vendor: 1, model: 1, serial: 2, serialText: "other")
        ]
        var triples: [[Identity]] = []
        for first in ids {
            for second in ids { triples.append(contentsOf: ids.map { [first, second, $0] }) }
        }
        for displays in triples {
            for ports in triples {
                var selected: Set<Int> = []
                for display in displays {
                    let choice = DisplayMatch.unique(display, among: displays, ports: ports)
                    let possible = ports.indices.filter { display.matches(ports[$0]) }
                    let expected: Int? = possible.first.flatMap { index in
                        possible.count == 1 && (display.serialText == nil || display.serialText == ports[index].serialText) &&
                        displays.filter { $0.matches(ports[index]) }.count == 1 ? index : nil
                    }
                    verify(choice == expected)
                    if let choice { verify(selected.insert(choice).inserted) }
                }
            }
        }
        return triples.count * triples.count * 3
    }

    static func orders() -> Int {
        var count = 0
        // Every key ordering up to seven displays, including ties. Use the
        // standard stable sort as an independent reference.
        for n in 0...7 {
            var cases = 1
            for _ in 0..<n { cases *= n }
            for code in 0..<cases {
                var value = code
                let keys = (0..<n).map { _ in
                    defer { value /= n }
                    return value % n
                }
                var ids = Array(keys.indices)
                ids.sortDisplays { keys[$0] < keys[$1] }
                verify(ids == keys.indices.sorted { keys[$0] < keys[$1] })
                count += 1
            }
        }
        return count
    }

    static func packets() -> Int {
        for raw in UInt16.min...UInt16.max {
            DDC.withSetLuminance(raw) { frame in
                verify(frame.count == 6 && frame[0] == 0x84 && frame[1] == 0x03 && frame[2] == 0x10)
                verify((UInt16(frame[3]) << 8 | UInt16(frame[4])) == raw)
                verify(frame.reduce(0x3f, ^) == 0 && DDC.isLuminanceRequest(UnsafeRawBufferPointer(frame)))
            }
        }
        return Int(UInt16.max) + 1
    }

    static func main() {
        print("coalescer trace prefixes", writes(WriteCoalescer<Int>(), WriteModel(), depth: 8))
        var traces = 0
        for count in 1...3 {
            let keys = (0..<count).map { "screen-\($0)" }
            let sample = ProbeResult(backend: .ddcReadWrite, hardware: 0.5, maximum: 100)
            var desk = Desk(monitors: Dictionary(uniqueKeysWithValues: keys.map { ($0, sample) }),
                            curves: Curves(), saved: [:], main: keys[0])
            _ = desk.select(0.5)
            traces += routing(desk, Array(repeating: 0.5, count: count), main: 0, keys: keys, depth: count == 3 ? 4 : 5)
        }
        print("routing trace prefixes", traces)
        print("curve samples", curves())
        print("verified restore bounds", caps())
        print("physical assignment decisions", assignments())
        print("stable display orders", orders())
        print("packet encodings", packets())
    }
}
