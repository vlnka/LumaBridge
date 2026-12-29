import Darwin

@MainActor final class CalibrationTerminal {
    enum Key: Equatable { case up, down, left, right, character(Unicode.Scalar), cancel, resize }

    private static let signals = [SIGWINCH, SIGINT, SIGTSTP, SIGHUP, SIGTERM, SIGQUIT]
    private let queue: Int32
    private var events: [kevent] = Array(repeating: .init(), count: CalibrationTerminal.signals.count + 1)
    private var input = [UInt8](repeating: 0, count: 256)
    private var inputIndex = 0
    private var inputCount = 0
    private var decoder = Decoder()
    private var frame: [String]?
    private(set) var size: (columns: Int, rows: Int)

    private init(queue: Int32, size: (columns: Int, rows: Int)) {
        self.queue = queue
        self.size = size
    }

    static func run<T>(_ body: (CalibrationTerminal) throws -> T) throws -> T {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1,
              getenv("TERM").map({ String(cString: $0) }) != "dumb" else {
            throw BridgeError("Calibration requires an interactive terminal.")
        }
        let foreground = tcgetpgrp(STDIN_FILENO)
        guard foreground <= 0 || foreground == getpgrp() else {
            throw BridgeError("Calibration requires a foreground terminal.")
        }
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { throw failure("read terminal settings") }
        let queue = kqueue()
        guard queue >= 0 else { throw failure("open terminal event queue") }
        defer { close(queue) }

        var savedSignals: [(Int32, sigaction)] = []
        savedSignals.reserveCapacity(signals.count)
        defer {
            for (number, var previous) in savedSignals.reversed() { sigaction(number, &previous, nil) }
        }
        // Darwin queues EVFILT_SIGNAL even for ignored signals.
        try watch(UInt(STDIN_FILENO), filter: EVFILT_READ, on: queue)
        var ignore = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        for number in signals {
            try watch(UInt(number), filter: EVFILT_SIGNAL, on: queue)
            var previous = sigaction()
            guard sigaction(number, &ignore, &previous) == 0 else { throw failure("set terminal signal handling") }
            savedSignals.append((number, previous))
        }

        let terminal = CalibrationTerminal(queue: queue, size: try windowSize())
        var raw = original
        cfmakeraw(&raw)
        guard setMode(&raw) else { throw failure("enter raw terminal mode") }
        defer {
            try? writeOutput("\u{1B}[?2004l\u{1B}[0m\u{1B}[?1049l\u{1B}[?25h")
            tcflush(STDIN_FILENO, TCIFLUSH)
            _ = setMode(&original)
        }
        try writeOutput("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?2004h")
        return try body(terminal)
    }

    func bufferedKey() -> Key? {
        while inputIndex < inputCount {
            let byte = input[inputIndex]
            inputIndex += 1
            if let key = decoder.accept(byte) { return key }
        }
        return nil
    }

    func readKey() throws -> Key {
        while true {
            if let key = try bufferedKey() ?? refill() { return key }
        }
    }

    func draw(_ lines: [String]) throws {
        let old = frame ?? []
        let reset = "\u{1B}[m"
        var output = reset
        for (index, line) in lines.enumerated() {
            if index < old.count && old[index] == line { continue }
            // Erase before writing so a full-width line keeps its last character.
            output += "\u{1B}[\(index + 1)H\u{1B}[2K"
            output += line
        }
        if lines.count < size.rows && (frame == nil || lines.count < old.count) {
            output += "\u{1B}[\(lines.count + 1)H\u{1B}[J"
        }
        guard output != reset else { return }
        try Self.writeOutput(output)
        frame = lines
    }

    private func refill() throws -> Key? {
        // A truncated sequence (e.g. Option-]) must not swallow the next command.
        var delay = timespec(tv_sec: 0, tv_nsec: 40_000_000)
        let capacity = Int32(events.count)
        let count = withUnsafePointer(to: &delay) { timeout in
            kevent(queue, nil, 0, &events, capacity, decoder.needsTimeout ? timeout : nil)
        }
        if count == 0 { return decoder.timeout() }
        if count < 0 {
            if errno == EINTR { return nil }
            throw Self.failure("wait for terminal input")
        }
        var resized = false
        for event in events.prefix(Int(count)) {
            if event.flags & UInt16(EV_ERROR) != 0 { throw BridgeError("Terminal event monitoring failed.") }
            if event.filter == EVFILT_SIGNAL {
                if event.ident != UInt(SIGWINCH) { return .cancel }
                resized = true
            } else if event.flags & UInt16(EV_EOF) != 0 {
                return .cancel
            }
        }
        if resized {
            size = try Self.windowSize()
            frame = nil
            return .resize
        }
        let countRead = input.withUnsafeMutableBufferPointer {
            Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count)
        }
        if countRead == 0 { return .cancel }
        if countRead < 0 {
            if errno == EINTR || errno == EAGAIN { return nil }
            throw Self.failure("read terminal input")
        }
        inputIndex = 0
        inputCount = countRead
        return nil
    }

    struct Decoder {
        private enum State {
            case plain, escape, intermediate, control, string, paste
        }
        private var state = State.plain
        private var prefix = 0
        private static let pasteStart = Array("200~".utf8)
        private static let pasteEnd = Array("\u{1B}[201~".utf8)

        var needsTimeout: Bool { state != .plain && state != .paste }

        mutating func timeout() -> Key? {
            defer { state = .plain }
            return state == .escape ? .cancel : nil
        }

        mutating func accept(_ byte: UInt8) -> Key? {
            if byte == 3 || byte == 4 || byte == 26 { return .cancel }
            switch state {
            case .plain:
                if byte == 27 { state = .escape }
                if byte == 10 || byte == 13 || (32...126).contains(byte) {
                    return .character(Unicode.Scalar(byte))
                }
            case .escape:
                switch byte {
                case 27: return .cancel
                case 0x4F, 0x5B: state = .control; prefix = 0 // SS3, CSI
                case 0x50, 0x58, 0x5D...0x5F: state = .string; prefix = 0
                case 0x20...0x2F: state = .intermediate
                default: state = .plain
                }
            case .intermediate:
                if (0x30...0x7E).contains(byte) { state = .plain }
            case .control:
                if prefix >= 0, byte == Self.pasteStart[prefix] {
                    prefix += 1
                    if prefix == Self.pasteStart.count { state = .paste; prefix = 0 }
                } else if (0x40...0x7E).contains(byte) {
                    state = .plain
                    guard prefix == 0 else { return nil }
                    switch byte {
                    case 0x41: return .up
                    case 0x42: return .down
                    case 0x43: return .right
                    case 0x44: return .left
                    default: break
                    }
                } else { prefix = -1 }
            case .string:
                if byte == 7 || (prefix == 27 && byte == 0x5C) { state = .plain }
                prefix = Int(byte)
            case .paste:
                // Pasted text must never select, preview or save, even across reads.
                prefix = byte == Self.pasteEnd[prefix] ? prefix + 1 : (byte == 27 ? 1 : 0)
                if prefix == Self.pasteEnd.count { state = .plain }
            }
            return nil
        }
    }

    private static func watch(_ ident: UInt, filter: Int32, on queue: Int32) throws {
        var change = kevent(ident: ident, filter: Int16(filter), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { throw failure("register terminal events") }
    }

    private static func setMode(_ mode: inout termios) -> Bool {
        while tcsetattr(STDIN_FILENO, TCSANOW, &mode) != 0 {
            if errno != EINTR { return false }
        }
        return true
    }

    private static func windowSize() throws -> (columns: Int, rows: Int) {
        var window = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &window) == 0 else { throw failure("read terminal size") }
        return (window.ws_col == 0 ? 80 : Int(window.ws_col), window.ws_row == 0 ? 24 : Int(window.ws_row))
    }

    private static func writeOutput(_ output: String) throws {
        var output = output
        try output.withUTF8 { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(STDOUT_FILENO, start + offset, bytes.count - offset)
                if written > 0 { offset += written }
                else if written == 0 { throw BridgeError("Could not write terminal output.") }
                else if errno != EINTR { throw failure("write terminal output") }
            }
        }
    }

    private static func failure(_ operation: String) -> BridgeError {
        BridgeError("Could not \(operation): \(String(cString: strerror(errno))).")
    }
}
