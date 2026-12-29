import Darwin
import Dispatch
import Foundation

@MainActor final class Banner {
    private static let executable = AgentID.executable?.deletingLastPathComponent()
        .appending(component: "LumaBanner", directoryHint: .notDirectory)

    var onChange: ((Double) -> Void)?
    var onFinish: (() -> Void)?
    private var child: Child?

    func compare(_ displays: [UInt32]) throws {
        stop()
        child = Child(banner: self, arguments: ["--compare"] + displays.map(String.init))
        if child == nil { throw BridgeError("Could not open the brightness comparison cards.") }
    }

    func show(_ level: Double) {
        guard (0...1).contains(level) else { return }
        if child == nil { child = Child(banner: self) }
        child?.offer(BannerWire(level: level), show: true)
    }

    func refresh(_ level: Double) {
        child?.offer(BannerWire(level: level), show: false)
    }

    func stop() {
        let stopped = child
        child = nil
        stopped?.stop()
    }

    @MainActor private final class Child {
        private weak var banner: Banner?
        private let process = Process()
        private var input: FileHandle?
        private var output: DispatchSourceRead?
        private var reader = BannerWire.Reader()
        private var pipeline = BannerWire.Pipeline()

        init?(banner: Banner, arguments: [String]? = nil) {
            guard let executable = Banner.executable else { return nil }
            let commands = Pipe()
            let changes = Pipe()
            let writer = commands.fileHandleForWriting
            let updates = changes.fileHandleForReading
            let writeFD = writer.fileDescriptor
            let readFD = updates.fileDescriptor
            guard BannerWire.configure(writeFD, writing: true), BannerWire.configure(readFD),
                  fcntl(writeFD, F_SETFD, FD_CLOEXEC) != -1,
                  fcntl(readFD, F_SETFD, FD_CLOEXEC) != -1 else { return nil }

            self.banner = banner
            input = writer
            process.executableURL = executable
            if let arguments { process.arguments = arguments }
            process.standardInput = commands
            process.standardOutput = changes
            process.terminationHandler = { [weak self] process in
                guard self != nil else { return }
                let expired = process.terminationReason == .exit && process.terminationStatus == 0
                DispatchQueue.main.async { [weak self] in self?.finished(expired: expired) }
            }
            do { try process.run() } catch { log("Cannot launch the brightness banner: \(error.localizedDescription)"); return nil }

            let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.receive() }
            }
            source.setCancelHandler { try? updates.close() }
            output = source
            source.activate()
        }

        isolated deinit { closePipes() }

        func offer(_ command: BannerWire, show: Bool) {
            if !pipeline.offer(command, show: show, to: input?.fileDescriptor) { closeInput() }
        }

        func stop() {
            closePipes()
            // EOF also stops a helper if this races its inherited SIG_IGN at startup.
            if process.isRunning { process.terminate() }
        }

        private func closePipes() {
            output?.cancel()
            output = nil
            closeInput()
        }

        private func closeInput() {
            try? input?.close()
            input = nil
        }

        func receive() {
            guard let output else { return }
            let fd = Int32(output.handle)
            var change: Double?
            var accepted = false
            drain: while true {
                switch reader.next(from: fd) {
                case .value(let event) where event.level == BannerWire.accepted:
                    pipeline.accept()
                    accepted = true
                case .value(let event):
                    if (0...1).contains(event.level) { change = event.level }
                case .empty: break drain
                case .closed:
                    closePipes()
                    break drain
                }
            }
            if let change, let banner, banner.child === self { banner.onChange?(change) }
            if accepted, let input, !pipeline.flush(to: input.fileDescriptor) { closeInput() }
        }

        private func finished(expired: Bool) {
            guard let banner, banner.child === self else { return }
            receive()
            guard banner.child === self else { return }
            banner.child = nil
            banner.onFinish?()
            // Recover only an unaccepted show racing normal dismissal, not a crash.
            if expired, banner.child == nil, let request = pipeline.unaccepted {
                banner.show(request.level)
            }
        }
    }
}

extension BannerWire {
    struct Pipeline {
        private struct Request {
            let frame: BannerWire
            let show: Bool
        }
        private var sent: Request?
        private var pending: Request?
        var unaccepted: BannerWire? {
            guard sent?.show == true || pending?.show == true else { return nil }
            return (pending ?? sent)?.frame
        }

        mutating func offer(_ command: BannerWire, show: Bool, to fd: Int32?) -> Bool {
            pending = Request(frame: command, show: show || pending?.show == true)
            guard let fd else { return true }
            return flush(to: fd)
        }

        mutating func accept() { sent = nil }

        mutating func flush(to fd: Int32) -> Bool {
            guard sent == nil, let pending else { return true }
            // The helper acknowledges after reading; the pipe holds at most one command.
            guard pending.frame.send(to: fd) == .sent else { return false }
            sent = pending
            self.pending = nil
            return true
        }
    }
}
