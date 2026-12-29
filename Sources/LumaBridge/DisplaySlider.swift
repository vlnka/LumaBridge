import AppKit
import SwiftUI

enum SliderButtons: Sendable {
    case track, leftToRight, rightToLeft
}

@MainActor final class DisplaySlider {
    private(set) var value: Double
    private var host: BannerView<Track>? { panel?.contentView as? BannerView<Track> }
    var editing = false {
        didSet {
            guard editing != oldValue else { return }
            if !hovering { updateThumb() }
            if !editing, let pending {
                self.pending = nil
                update(pending)
            }
            if !editing && deferredMove != nil {
                Task { [weak self] in
                    guard let self, let move = self.deferredMove else { return }
                    self.move(to: move.frame, buttons: move.buttons)
                }
            }
        }
    }
    private var pending: Double?
    private var deferredMove: (frame: CGRect, buttons: SliderButtons)?
    var hovering = false {
        didSet { if oldValue != hovering && !editing { updateThumb() } }
    }
    private let change: (DisplaySlider, Double) -> Void
    private var panel: TrackPanel?

    init(_ initial: Double, change: @escaping (DisplaySlider, Double) -> Void) {
        value = initial
        self.change = change
    }

    private func updateThumb() {
        if panel?.expanded == false { host?.rootView.active = hovering || editing }
    }

    private func render(_ level: Double, animated: Bool = false) {
        value = level
        host?.rootView.position = (level, animated)
    }

    func update(_ level: Double) {
        if editing { pending = level; return }
        if level != value { render(level, animated: true) }
    }

    func select(_ proposed: Double) {
        guard proposed.isFinite, let panel else { return }
        let level = min(1, max(0, proposed))
        pending = nil
        // A shared gesture can pull a split desk back into sync even at a limit.
        guard !panel.expanded || level != value else { return }
        // Wheel and accessibility updates can arrive without a mouse-down.
        if !panel.trackingClick { panel.validate?() }
        if value != level { render(level) }
        change(self, level)
    }

    func prepare(expanded: Bool) {
        let size = expanded ? CGSize(width: 235, height: 24) : CGSize(width: 264, height: 22)
        let buttons: SliderButtons = expanded ? .track :
            (NSApp.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        let panel = build(CGRect(origin: .zero, size: size), buttons: buttons, expanded: expanded)
        panel.display()
    }

    var windowNumber: Int? { panel?.isVisible == true ? panel?.windowNumber : nil }
    var reusable: Bool { !editing && panel?.trackingClick == false }

    func hide() {
        deferredMove = nil
        panel?.validate = nil
        if panel?.isVisible == true { panel?.orderOut(nil) }
        hovering = false
    }

    func dismiss() {
        hide()
        panel?.contentView = nil
        panel = nil
    }

    // Pressed glass extends beyond the rail. Expand the window, not the hit area.
    private static let margin: CGFloat = 8

    private static func canvas(_ frame: CGRect) -> CGRect {
        frame.insetBy(dx: -margin, dy: -margin)
    }

    private func build(_ frame: CGRect, buttons: SliderButtons, expanded: Bool) -> TrackPanel {
        let canvas = Self.canvas(frame)
        let panel = TrackPanel(contentRect: canvas, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.requestedFrame = frame
        panel.expanded = expanded
        panel.buttons = buttons
        panel.level = .init(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        panel.contentView = makeView(buttons: buttons, expanded: expanded, height: frame.height)
        if panel.frame != canvas { panel.setFrame(canvas, display: false) }
        self.panel = panel
        return panel
    }

    func present(_ frame: CGRect, level: Double, over window: Int, buttons: SliderButtons, expanded: Bool,
                 validate: @escaping () -> Void) {
        if value != level { render(level) }
        let panel = panel ?? build(frame, buttons: buttons, expanded: expanded)
        panel.anchor = window
        panel.validate = validate
        move(to: frame, buttons: buttons)
        panel.orderFrontRegardless()
    }

    func move(to frame: CGRect, buttons: SliderButtons) {
        guard let panel else { return }
        let previous = panel.requestedFrame
        // Changing the hit areas mid-drag can lose the active gesture.
        if editing && buttons != panel.buttons {
            deferredMove = (frame, buttons)
            return
        }
        deferredMove = nil
        let size = Self.controlSize(height: frame.height)
        if panel.buttons != buttons || size != Self.controlSize(height: previous.height) {
            guard let host else { return }
            panel.buttons = buttons
            host.rootView = Track(target: self, buttons: buttons, expanded: panel.expanded, size: size,
                                  position: (value, false), active: hovering || editing)
            let direction = Self.direction(buttons)
            if host.userInterfaceLayoutDirection != direction { host.userInterfaceLayoutDirection = direction }
        }
        guard frame != previous else { return }
        let resize = frame.size != previous.size
        panel.requestedFrame = frame
        let canvas = Self.canvas(frame)
        if resize { panel.setFrame(canvas, display: true) }
        else { panel.setFrameOrigin(canvas.origin) }
    }

    private static func direction(_ buttons: SliderButtons) -> NSUserInterfaceLayoutDirection {
        switch buttons {
        case .leftToRight: .leftToRight
        case .rightToLeft: .rightToLeft
        case .track: NSApp.userInterfaceLayoutDirection
        }
    }

    private static func controlSize(height: CGFloat) -> ControlSize {
        switch height - 8 {
        case ..<13: .mini
        case ..<15: .small
        case ..<18: .regular
        default: .large
        }
    }

    func makeView(buttons: SliderButtons, expanded: Bool, height: CGFloat) -> NSView {
        let size = Self.controlSize(height: height)
        let host = BannerView(rootView: Track(target: self, buttons: buttons, expanded: expanded,
                                              size: size, position: (value, false)))
        let margin = Self.margin
        host.additionalSafeAreaInsets = NSEdgeInsets(top: margin, left: margin, bottom: margin, right: margin)
        host.sizingOptions = []
        host.sceneBridgingOptions = []
        host.userInterfaceLayoutDirection = Self.direction(buttons)
        host.onScroll = { [weak self] step in
            guard let self else { return }
            self.select(self.value + step)
        }
        return host
    }
}

private struct Track: View {
    let target: DisplaySlider
    let buttons: SliderButtons
    let expanded: Bool
    let size: ControlSize
    var position: (level: Double, animated: Bool)
    var active = false

    private func sun(_ symbol: String) -> some View {
        // Compensate for the disabled symbol underneath so antialiased rays stay thin.
        let icon = Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
        let edge = icon.mask { icon.background(.white.opacity(1 / 3)) }
        return icon.mask { edge.background(.white.opacity(0.5)) }
    }

    var body: some View {
        let value = Binding(get: { target.value }, set: target.select)
        Slider(value: value, in: 0...1) {
            EmptyView()
        } currentValueLabel: {
            EmptyView()
        } minimumValueLabel: {
            if buttons != .track { sun("sun.min.fill") }
        } maximumValueLabel: {
            if buttons != .track { sun("sun.max.fill") }
        } onEditingChanged: { target.editing = $0 }
        .accessibilityLabel("Display brightness")
        .controlSize(size)
        .tint(Color(white: 249 / 255))
        .foregroundStyle(.clear)
        .environment(\.appearsActive, true)
        .sliderThumbVisibility(expanded || active ? .automatic : .hidden)
        .accessibilityValue(Text(position.level, format: .percent.precision(.fractionLength(0))))
        .animation(position.animated ? .spring(response: 0.2, dampingFraction: 0.85) : nil, value: position.level)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // One alpha step catches clicks on the unfilled rail without capturing the margins.
        .background { Color(white: 0.5, opacity: 1 / 255) }
        .onHover { if !expanded { target.hovering = $0 } }
    }
}

private final class TrackPanel: NSPanel {
    var anchor: Int = 0
    var requestedFrame = CGRect.zero
    var buttons = SliderButtons.track
    var expanded = false
    var validate: (() -> Void)?
    private(set) var trackingClick = false

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .scrollWheel {
            let point = event.type == .leftMouseDragged ? CGPoint(x: frame.midX, y: frame.midY)
                : convertPoint(toScreen: event.locationInWindow)
            guard event.type == .leftMouseDragged || requestedFrame.contains(point) else { return }
            guard NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: windowNumber) == anchor else {
                orderOut(nil)
                validate?()
                return
            }
            if event.type == .leftMouseDown { validate?() }
        } else if event.type == .mouseEntered {
            validate?()
        }
        trackingClick = event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .leftMouseUp
        defer { trackingClick = false }
        super.sendEvent(event)
    }
}
