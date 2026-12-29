import Foundation

extension CalibrationSheet {
    func outputs(_ arguments: ArraySlice<String>) throws -> [BrightnessOutput] {
        guard arguments.count == rows.count else { throw BridgeError("Incomplete brightness preview.") }
        return try zip(rows, arguments).map { row, text in
            guard let value = Double(text), (row.minimum...100).contains(value) else {
                throw BridgeError("Invalid preview for display \(row.id).")
            }
            return CalibrationCurve.output(at: value / 100, supportsHardware: row.backend.supportsHardware)
        }
    }

    func changes(_ arguments: ArraySlice<String>) throws -> [Int: CalibrationCurve] {
        guard arguments.count == rows.count * 5 else { throw BridgeError("Incomplete desk calibration.") }
        var edits: [Int: CalibrationCurve] = [:]
        for (index, row) in rows.enumerated() {
            let values = arguments.dropFirst(index * 5).prefix(5)
            // Sampling an inherited curve must not turn it into a desk override.
            if zip(values, row.values).allSatisfy({ Double($0) == $1 }) { continue }
            let curve = try Curves.parse(values)
            guard curve.points[0].y >= row.minimum / 100 else {
                throw BridgeError("Display \(row.id) cannot dim below zero.")
            }
            edits[index] = curve
        }
        return edits
    }
}

// Preview bypasses desk state and persistence; only a successful commit updates them.
@MainActor final class CalibrationSession {
    let sheet: CalibrationSheet
    private let links: [Link]
    private var original: [BrightnessOutput]
    private let client: DispatchSourceProcess
    private let cards = Banner()
    // Attempted targets in link order; a failed first preview may touch only a prefix.
    private var preview: [BrightnessOutput] = []

    init(pid: pid_t, desk: Desk, links: [UInt32: Link], preferences: Curves,
         onExit: @escaping @MainActor (String) -> Void) throws {
        guard pid > 1, pid != getpid(), kill(pid, 0) == 0 else { throw BridgeError("Calibration client exited.") }
        guard !desk.partial, !links.isEmpty else { throw BridgeError("Wait for all displays before calibrating.") }
        let main = desk.primary
        var ordered = Array(links.values)
        ordered.sortDisplays { left, right in
            if (left.key == main) != (right.key == main) { return left.key == main }
            return left.id < right.id
        }
        self.links = ordered
        original = try ordered.map { link in
            let backend = link.backend
            if link.candidate.mirrored && !backend.supportsHardware {
                throw BridgeError("Display \(link.id) cannot dim in software while mirrored. Use extended mode to calibrate.")
            }
            guard !link.detection.occupied, backend == link.probe.backend, link.light?.hasPendingWrite != true else {
                throw BridgeError("Display \(link.id) is busy. Wait for brightness to settle, then retry.")
            }
            let raw = link.currentProbe.hardware ?? preferences.baselines?[link.key]
            guard backend != .ddcWriteOnly || raw != nil else {
                throw BridgeError("Display \(link.id) needs a known starting brightness before calibration.")
            }
            return BrightnessOutput(hardware: raw ?? 0, gammaScale: link.gamma.scale)
        }
        let token = UUID().uuidString
        sheet = CalibrationSheet(token: token, level: desk.master, rows: ordered.map {
            .init(id: $0.id, name: $0.candidate.name, main: $0.key == desk.primary, backend: $0.backend,
                  mirrored: $0.candidate.mirrored, curve: $0.curve)
        })
        client = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        client.setEventHandler { onExit(token) }
        cards.onFinish = { onExit(token) }
        client.activate()
    }

    isolated deinit { client.cancel() }

    func compare(_ arguments: ArraySlice<String>) async throws {
        let outputs = try sheet.outputs(arguments)
        if preview.isEmpty {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in links.indices { group.addImmediateTask { try await self.sample(index) } }
                // A failed read must not cancel an unrelated panel's GET.
                try await group.waitForAll()
            }
            try checkOpen()
            try cards.compare(links.map(\.id))
            preview.reserveCapacity(outputs.count)
        }
        for (index, output) in outputs.enumerated() {
            // A write can partially apply or end calibration synchronously.
            if index == preview.count { preview.append(output) }
            else if preview[index] == output { continue }
            else { preview[index] = output }
            let link = links[index]
            guard link.write(output, temporary: true) else {
                restore()
                throw BridgeError("Cannot preview brightness on display \(link.id).")
            }
            try checkOpen()
        }
    }

    private func sample(_ index: Int) async throws {
        let link = links[index]
        await link.light?.drainRestore()
        try checkOpen()
        if link.backend.isReadable { original[index] = try await link.sampleForCalibration() }
    }

    private func checkOpen() throws {
        guard !client.isCancelled else { throw BridgeError("Calibration was interrupted.") }
    }

    func close(source: UInt32?) {
        client.cancel()
        restore(source: source)
    }

    func restore(source: UInt32? = nil, excluding edits: [Int: CalibrationCurve] = [:]) {
        guard !preview.isEmpty else { return }
        let previous = preview
        preview = []
        cards.stop()
        for (index, output) in previous.enumerated() where edits[index] == nil {
            let link = links[index]
            if let light = link.light {
                light.restore(CalibrationRestore(original: original[index], preview: output))
            } else {
                link.write(original[index], source: source, temporary: true)
            }
        }
    }

    func commit(_ arguments: ArraySlice<String>, desk: Desk, preferences: Curves,
                save: (Curves) throws -> Void) throws -> String {
        guard links.allSatisfy({ $0.candidate.isCurrent() && (preview.isEmpty || $0.light?.gammaUnavailable != true) }) else {
            throw BridgeError("One of the displays is no longer available for calibration.")
        }
        let edits = try sheet.changes(arguments)
        if !edits.isEmpty {
            var next = preferences
            for (index, curve) in edits {
                let link = links[index]
                let key = Curves.calibrationKey(link.key, link.backend)
                next.desks[desk.id, default: [:]][key] = curve
            }
            try save(next)
        }
        client.cancel()
        restore(excluding: edits)
        for (index, curve) in edits {
            let link = links[index]
            link.curve = curve
            link.apply(desk.level(for: link.key))
        }
        return edits.count == 1 ? "Saved one display curve for this desk." : "Saved \(edits.count) display curves for this desk."
    }
}
