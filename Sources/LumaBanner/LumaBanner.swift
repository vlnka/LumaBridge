import AppKit
import Darwin
import Dispatch

@main struct LumaBanner {
    @MainActor static func main() {
        // The agent's ignored SIGTERM survives exec; the helper must use its default.
        signal(SIGTERM, SIG_DFL)
        guard BannerWire.configure(STDIN_FILENO), BannerWire.configure(STDOUT_FILENO, writing: true) else { exit(1) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let arguments = CommandLine.arguments.dropFirst()
        let cards = arguments.first == "--compare"
            ? ComparisonCards(displayIDs: arguments.dropFirst().compactMap { UInt32($0) }) : nil
        let session = Session()
        let source = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { session.receive() } }
        source.activate()
        withExtendedLifetime((source, cards)) { app.run() }
    }

    @MainActor private final class Session {
        private lazy var hud = HUD { [weak self] value in self?.send(BannerWire(level: value)) }
        private var reader = BannerWire.Reader()
        private var pending = BannerWire.Queue()
        private var writable: DispatchSourceWrite?

        func receive() {
            switch reader.next(from: STDIN_FILENO) {
            case .value(let command):
                guard (0...1).contains(command.level) else { exit(1) }
                // Leave a declined show for the agent to replay after dismissal.
                if hud.show(command.level) { send(BannerWire(level: BannerWire.accepted)) }
            case .empty: break
            case .closed: exit(1)
            }
        }

        private func send(_ event: BannerWire) {
            if writable == nil {
                switch event.send(to: STDOUT_FILENO) {
                case .sent: return
                case .closed: exit(1)
                case .full: break
                }
                let source = DispatchSource.makeWriteSource(fileDescriptor: STDOUT_FILENO, queue: .main)
                source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.flush() } }
                writable = source
                source.activate()
            }
            pending.offer(event)
        }

        private func flush() {
            while let event = pending.first {
                switch event.send(to: STDOUT_FILENO) {
                case .sent: pending.pop()
                case .full: return
                case .closed: exit(1)
                }
            }
            writable?.cancel()
            writable = nil
        }
    }
}
