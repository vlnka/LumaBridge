import AppKit
import Darwin
import SwiftUI

final class BannerView<Content: View>: NSHostingView<Content> {
    var onScroll: ((Double) -> Void)?
    var hasAnimationMargins = false
    private var horizontal: Bool?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty else { return }
        if !event.phase.contains(.changed) { horizontal = nil }
        guard let onScroll else { return }
        let x = horizontal == false ? 0 : event.scrollingDeltaX
        let y = horizontal == true ? 0 : event.scrollingDeltaY
        let useX = horizontal ?? (abs(x) > abs(y))
        let delta = useX ? x : y
        guard delta != 0 else { return }
        // Only the HUD has animation margins outside the active control.
        if hasAnimationMargins {
            let point = convert(event.locationInWindow, from: nil)
            guard subviews.contains(where: { !$0.isHidden && $0.frame.contains(point) }) else { return }
        }
        horizontal = useX
        let reversed = useX ? userInterfaceLayoutDirection == .rightToLeft : event.isDirectionInvertedFromDevice
        // A full Control Center sweep is 180 points. A wheel notch is one key step.
        let step = (reversed ? -delta : delta) / (event.hasPreciseScrollingDeltas ? 180 : 16)
        let fine = event.modifierFlags.contains([.shift, .option])
        onScroll(fine ? step / 4 : step)
    }
}

struct BannerWire: Equatable, Sendable {
    let level: Double
    static let accepted = -1.0

    struct Queue {
        private var frames: [BannerWire] = []
        var first: BannerWire? { frames.first }

        mutating func offer(_ next: BannerWire) {
            if next.level >= 0, let last = frames.last, last.level != accepted {
                frames[frames.count - 1] = next
            } else {
                frames.append(next)
            }
        }

        mutating func pop() { frames.removeFirst() }
    }

    static func configure(_ fd: Int32, writing: Bool = false) -> Bool {
        fcntl(fd, F_SETFL, O_NONBLOCK) != -1 && (!writing || fcntl(fd, F_SETNOSIGPIPE, 1) != -1)
    }

    enum WriteResult { case sent, full, closed }

    func send(to fd: Int32) -> WriteResult {
        withUnsafeBytes(of: self) { bytes in
            while true {
                let size = Darwin.write(fd, bytes.baseAddress, bytes.count)
                if size == bytes.count { return .sent }
                guard size < 0 else { return .closed }
                if errno == EAGAIN { return .full }
                if errno != EINTR { return .closed }
            }
        }
    }

    enum ReadResult { case value(BannerWire), empty, closed }

    struct Reader {
        private var frame = BannerWire(level: 0)
        private var filled = 0

        mutating func next(from fd: Int32) -> ReadResult {
            while true {
                let offset = filled
                let size = withUnsafeMutableBytes(of: &frame) { bytes in
                    Darwin.read(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                }
                if size > 0 {
                    filled += size
                    if filled == MemoryLayout<BannerWire>.size {
                        filled = 0
                        return .value(frame)
                    }
                } else if size == 0 { return .closed }
                else if errno == EAGAIN { return .empty }
                else if errno != EINTR { return .closed }
            }
        }
    }
}
