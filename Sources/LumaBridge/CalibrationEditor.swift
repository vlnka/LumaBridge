import Foundation

struct CalibrationSheet: Codable {
    struct Row: Codable {
        let id: UInt32
        let name: String
        let main: Bool
        let backend: DisplayBackendKind
        let minimum: Double
        let values: [Double]

        init(id: UInt32, name: String, main: Bool, backend: DisplayBackendKind, mirrored: Bool, curve: CalibrationCurve) {
            self.id = id
            self.name = name
            self.main = main
            self.backend = backend
            let floor = backend.supportsHardware && !mirrored ? -85.0 : 0.0
            minimum = floor
            values = (0...4).map { max(floor, curve.evaluate(at: Double($0) / 4) * 100) }
        }
    }

    let token: String
    let level: Double
    let rows: [Row]
}

struct CalibrationEditor {
    let sheet: CalibrationSheet
    private var draft: [[Double]]
    private(set) var row: Int
    private(set) var column: Int
    private(set) var live = false
    private(set) var notice = ""

    init(_ sheet: CalibrationSheet) {
        self.sheet = sheet
        draft = sheet.rows.map(\.values)
        row = sheet.rows.count > 1 && sheet.rows[0].main ? 1 : 0
        column = Int((sheet.level * 4).rounded())
    }

    var dirty: Bool { draft.indices.contains(where: changed) }
    func changed(_ index: Int) -> Bool { draft[index] != sheet.rows[index].values }
    func values(in index: Int) -> [Double] { draft[index] }

    var selection: (value: Double, bounds: ClosedRange<Double>) {
        let values = values(in: row)
        let lower = column == 0 ? sheet.rows[row].minimum : values[column - 1]
        let upper = column == 4 ? 100 : values[column + 1]
        return (values[column], lower...upper)
    }

    enum Action: Equatable { case ignore, draw, preview, pause, save, previewThenSave, cancel }

    mutating func handle(_ key: CalibrationTerminal.Key) -> Action {
        let before = (row, column, notice)
        notice = ""
        switch key {
        case .cancel, .character("q"), .character("Q"): return .cancel
        case .character("s"), .character("S"): return dirty ? .save : .cancel
        case .character(" "), .character("\r"), .character("\n"):
            live.toggle()
            return live ? .preview : .pause
        case .up: row = max(0, row - 1)
        case .down: row = min(sheet.rows.count - 1, row + 1)
        case .left, .right:
            column = min(4, max(0, column + (key == .left ? -1 : 1)))
            if live && column != before.1 { return .preview }
        case .character("r"), .character("R"):
            let previous = draft[row][column]
            draft[row] = sheet.rows[row].values
            notice = "Row restored to its opening values."
            if live && previous != draft[row][column] { return .preview }
        case .character(let character):
            let delta: Double
            switch character {
            case "-", "_": delta = -1
            case "+", "=": delta = 1
            case "[": delta = -5
            case "]": delta = 5
            default: return before.2.isEmpty ? .ignore : .draw
            }
            let (previous, range) = selection
            let next = min(range.upperBound, max(range.lowerBound, previous + delta))
            guard next != previous else {
                let other = column + (delta < 0 ? -1 : 1)
                notice = (0...4).contains(other) ? "At limit. Adjust the \(other * 25)% point first." : "End of range."
                break
            }
            let start = sheet.rows[row].values[column]
            let value = abs(next - start) < 1e-10 && range.contains(start) ? start : next
            guard value != previous else { break }
            draft[row][column] = value
            return live ? .preview : .draw
        case .resize: return .draw
        }
        return (row, column, notice) == before ? .ignore : .draw
    }

    // Save must not skip the readback and comparison checks of a pending preview.
    @inline(never) mutating func edit(_ first: CalibrationTerminal.Key, buffered: () -> CalibrationTerminal.Key?) -> Action {
        let startedLive = live
        var action = handle(first)
        while live == startedLive && action != .save && action != .cancel, let key = buffered() {
            let next = handle(key)
            if next == .save && action == .preview { return .previewThenSave }
            if next != .ignore && !(action == .preview && next == .draw) { action = next }
        }
        return action
    }

    @MainActor static func run() throws -> String {
        try CalibrationTerminal.run { terminal in
            let control = try Control()
            let reply = try control.send(["calibration", "open", String(getpid())])
            let sheet = try JSONDecoder().decode(CalibrationSheet.self, from: reply.utf8Data)
            func send(_ verb: String) throws -> String {
                try control.send(["calibration", sheet.token, verb])
            }
            var editor = CalibrationEditor(sheet)
            var action = Action.draw
            do {
                while true {
                    switch action {
                    case .ignore, .draw: break
                    case .pause: _ = try send("pause")
                    case .preview, .previewThenSave, .save:
                        let point = action == .save ? nil : editor.column
                        var args = ["calibration", sheet.token, point == nil ? "save" : "preview"]
                        args.reserveCapacity(3 + sheet.rows.count * (point == nil ? 5 : 1))
                        for values in editor.draft {
                            if let point { args.append(String(values[point])) }
                            else { for value in values { args.append(String(value)) } }
                        }
                        let result = try control.send(args)
                        if point == nil { return result }
                        if action == .previewThenSave { action = .save; continue }
                    case .cancel:
                        _ = try send("cancel")
                        return "No calibration changes saved."
                    }
                    let size = terminal.size
                    let fits = Self.fits(size.columns, size.rows)
                    if action != .ignore {
                        if editor.live && !fits {
                            _ = try send("pause")
                            editor.live = false
                        }
                        try terminal.draw(editor.lines(columns: size.columns, rows: size.rows))
                    }
                    let key = try terminal.readKey()
                    if fits {
                        action = editor.edit(key, buffered: terminal.bufferedKey)
                    } else if key == .cancel || key == .character("q") || key == .character("Q") {
                        action = .cancel
                    } else {
                        action = key == .resize ? .draw : .ignore
                    }
                }
            } catch {
                _ = try? send("cancel")
                throw error
            }
        }
    }
}
