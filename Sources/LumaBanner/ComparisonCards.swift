import AppKit

@MainActor final class ComparisonCards {
    private var panels: [NSPanel] = []

    init(displayIDs: [UInt32]) {
        let groups = Dictionary(grouping: displayIDs) { id in
            let source = CGDisplayMirrorsDisplay(id)
            return source == kCGNullDirectDisplay ? id : source
        }
        for screen in NSScreen.screens {
            guard let id = (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  let group = groups[id], let display = group.first else { continue }
            let caption: String
            if group.count > 1 || id != display {
                let ids = group.map(String.init).joined(separator: ", ")
                caption = ids.utf8.count <= 23 ? "Mirrored · \(ids)" : "Mirrored displays"
            } else {
                caption = id == displayIDs.first ? "Display \(id) · Main / Reference" : "Display \(id)"
            }

            let visible = screen.visibleFrame
            let frame = NSRect(x: (visible.midX - 125).rounded(), y: visible.minY + 24,
                               width: 250, height: 80)
            let panel = NSPanel(contentRect: NSRect(origin: .zero, size: frame.size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                                defer: true, screen: screen)
            panel.isReleasedWhenClosed = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary, .ignoresCycle]
            panel.animationBehavior = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.contentView = Strip(caption: caption)
            panel.setFrame(frame, display: false)
            panel.orderFrontRegardless()
            panels.append(panel)
        }
    }

    private final class Strip: NSView {
        private static let background = grey(0.13)
        private static let swatches = [grey(0.24), grey(0.48), grey(0.76)]
        private let caption: NSAttributedString
        private lazy var captionWidth = caption.size().width

        init(caption: String) {
            self.caption = NSAttributedString(string: caption, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                .foregroundColor: Self.grey(0.88)
            ])
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func draw(_ dirtyRect: NSRect) {
            Self.background.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()

            caption.draw(at: NSPoint(x: (bounds.width - captionWidth) / 2, y: 7))
            for (index, color) in Self.swatches.enumerated() {
                color.setFill()
                NSRect(x: 8 + CGFloat(index) * 80, y: 26, width: 74, height: 46).fill()
            }
        }

        private static func grey(_ value: CGFloat) -> NSColor {
            NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
        }
    }
}
