import AppKit
import ApplicationServices

// Only disabled brightness rows qualify. A nil display is the common row.
struct BrightnessSlot: Equatable, Sendable {
    static let identifier = "controlcenter-display-brightness-slider"
    private static let prefix = Array((identifier + "-").utf8)
    nonisolated(unsafe) private static let treeAttributes = [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute] as CFArray
    let track: CGRect  // global, top-left origin (Accessibility and WindowServer)
    private var span: ClosedRange<CGFloat>?
    private(set) var buttons: SliderButtons = .track
    let display: UInt32?
    private(set) var destination: CGRect?
    private var guide: DisplayTransition.Element?

    init(preview: UInt32, frame: CGRect, destination: CGRect) {
        display = preview
        track = frame
        self.destination = destination
    }

    static func displayID(_ identifier: String) -> UInt32? {
        // Use the numeric DisplayDevice ID, never a localized or duplicate name.
        var id = identifier
        return id.withUTF8 { bytes in
            let start = prefix.count
            guard (1...10).contains(bytes.count - start), bytes[start] != 48,
                  prefix.withUnsafeBytes({ memcmp(bytes.baseAddress!, $0.baseAddress!, start) == 0 }) else { return nil }
            var value = 0
            for byte in bytes[start...] {
                let digit = byte &- 48
                guard digit < 10 else { return nil }
                value = value * 10 + Int(digit)
            }
            return UInt32(exactly: value)
        }
    }

    init?(identifier: String?, enabled: Bool?, frame: CGRect) {
        guard let identifier, enabled == false,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              (80...480).contains(frame.size.width), (6...36).contains(frame.size.height) else { return nil }
        if identifier == Self.identifier { display = nil }
        else if let id = Self.displayID(identifier) { display = id }
        else { return nil }
        track = frame
    }

    var aligned: Bool {
        func onPixel(_ n: CGFloat) -> Bool { (n * 2).rounded() == n * 2 }
        return onPixel(track.minX) && onPixel(track.minY) && onPixel(track.width) && onPixel(track.height)
    }

    // A spring tick can move a row between the click and the AX reply.
    func tracks(_ other: Self) -> Bool {
        guard display == other.display else { return false }
        if let destination { return destination == (other.destination ?? other.track) }
        return other.destination == nil && track.contains(other.track.center) && other.track.contains(track.center)
    }

    func includingButtons(left: CGRect, right: CGRect) -> Self {
        let scale = max(left.width, right.width) / 17
        guard (0.9...1.1).contains(scale) else { return self }
        let small = min(left.width, right.width) / scale
        let retina = small < 15.75
        let gap: CGFloat = (retina ? 5.5 : 5) * scale
        guard abs(small - (retina ? 15.5 : 16)) < 0.1,
              abs(left.width - left.height) < 0.1, abs(right.width - right.height) < 0.1,
              abs(left.midY - track.midY) <= 0.6, abs(right.midY - track.midY) <= 0.6,
              abs(track.minX - left.maxX - gap) < 0.2, abs(right.minX - track.maxX - gap) < 0.2 else { return self }
        var result = self
        let padding: CGFloat = (retina ? 1.5 : 1) * scale
        result.buttons = left.width < right.width ? .leftToRight : .rightToLeft
        result.span = (left.minX - padding)...(right.maxX + padding)
        return result
    }

    func panelFrame(primaryHeight: CGFloat) -> CGRect {
        let left = span?.lowerBound ?? track.minX
        let right = span?.upperBound ?? track.maxX
        return CGRect(x: left, y: primaryHeight - track.maxY, width: right - left, height: track.height)
            .insetBy(dx: 0, dy: -4)
    }

    func settled(since last: Self) -> Bool {
        guard display == last.display else { return false }
        let delta = max(abs(track.minX - last.track.minX), abs(track.minY - last.track.minY),
                        abs(track.width - last.track.width), abs(track.height - last.track.height))
        return delta > 0 && delta < 0.02
    }

    struct Layout: Sendable {
        var slots: [BrightnessSlot] = []
        var native: [UInt32: CGRect] = [:]
        var transition: DisplayTransition?
        var motion = false
        var ambiguous = false

        func needsRediscovery(count: Int, replacing: Bool) -> Bool {
            if slots.first?.display == nil && !slots.isEmpty { return replacing }
            return slots.count + native.count < count
        }

        mutating func finish() {
            // Outgoing and incoming panes can coexist. Never infer a monitor by row order.
            if !native.isEmpty || slots.contains(where: { $0.display != nil }) {
                slots.removeAll { $0.display.map { native[$0] != nil } ?? true }
            }
            guard slots.count > 1 || !native.isEmpty else { return }
            slots.sortDisplays { $0.track.midY < $1.track.midY }
            for (index, slot) in slots.enumerated() {
                let covered = slot.track.insetBy(dx: 0, dy: -8)
                if slots[..<index].contains(where: { $0.display == slot.display || covered.intersects($0.track) }) ||
                    native.values.contains(where: covered.intersects) {
                    ambiguous = true
                    slots.removeAll()
                    return
                }
            }
        }
    }

    @inline(never) static func locate(in application: AXUIElement, displays: Set<UInt32>, shared: Bool) -> Layout {
        var layout = Layout()
        var windows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows) == .success,
              var pending = windows as? [AXUIElement] else { return layout }
        while !Task.isCancelled, let element = pending.popLast() {
            AXUIElementSetMessagingTimeout(element, 0.1)
            var result: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, treeAttributes, [], &result) == .success,
                  let result, CFArrayGetCount(result) == 3 else { continue }
            let values = result as NSArray
            if CFEqual(values[0] as AnyObject, kAXSliderRole as CFString) {
                guard let name = values[1] as? String else { continue }
                let id = name == identifier ? nil : displayID(name)
                guard name == identifier ? shared : id.map(displays.contains) == true,
                      let part = Part(element, role: kAXSliderRole), part.identifier == name,
                      let direct = part.hit(in: application) else { continue }
                if part.enabled == true {
                    if let id { layout.native[id] = part.frame }
                } else if let slot = slot(for: part, in: application, direct: direct) {
                    layout.slots.append(slot)
                }
                continue
            }
            if let name = values[1] as? String, name.hasPrefix("module-"), name != "module-Display" { continue }
            if let children = values[2] as? [AXUIElement] {
                for child in children.reversed() { pending.append(child) }
            }
        }
        layout.finish()
        return layout
    }

    // Project motion for drawing only. Input still needs a live pane.
    func motionSample() -> Self? {
        guard let guide, display == nil, let span,
              let part = Part(guide.value, role: kAXSliderRole),
              var next = Self(identifier: part.identifier, enabled: part.enabled, frame: part.frame),
              tracks(next) else { return nil }
        let ratio = next.track.width / track.width
        next.guide = guide
        let left = next.track.minX - (track.minX - span.lowerBound) * ratio
        let right = next.track.maxX + (span.upperBound - track.maxX) * ratio
        next.span = left...right
        next.buttons = buttons
        return next
    }

    private static func hit(in app: AXUIElement, at point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success else { return nil }
        return element
    }

    private static func slot(for slider: Part, in app: AXUIElement, direct: Bool = true) -> Self? {
        guard var slot = Self(identifier: slider.identifier, enabled: slider.enabled, frame: slider.frame) else { return nil }
        slot.guide = .init(value: slider.element)
        guard direct else { return slot }
        func button(at x: CGFloat) -> CGRect? {
            guard let parent = slider.parent,
                  let hit = hit(in: app, at: CGPoint(x: x, y: slider.frame.midY)),
                  let button = Part(hit, role: kAXButtonRole), button.enabled == false,
                  let group = button.parent, CFEqual(parent, group) else { return nil }
            return button.frame
        }
        guard let left = button(at: slider.frame.minX - 12),
              let right = button(at: slider.frame.maxX + 12) else { return slot }
        return slot.includingButtons(left: left, right: right)
    }

    struct Part {
        nonisolated(unsafe) private static let attributes = [
            kAXRoleAttribute, kAXIdentifierAttribute, kAXEnabledAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXParentAttribute
        ] as CFArray
        let element: AXUIElement
        let role: String
        let frame: CGRect
        let identifier: String?
        let enabled: Bool?
        let parent: AXUIElement?

        init?(_ element: AXUIElement, role: String? = nil) {
            AXUIElementSetMessagingTimeout(element, 0.1)
            var result: CFArray?
            var origin = CGPoint.zero, size = CGSize.zero
            guard AXUIElementCopyMultipleAttributeValues(element, Self.attributes, [], &result) == .success,
                  let result, CFArrayGetCount(result) == 6 else { return nil }
            let values = result as NSArray
            let position = values[3] as AnyObject, dimensions = values[4] as AnyObject
            guard let kind = values[0] as? String, role == nil || kind == role,
                  CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID(),
                  AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
            self.element = element
            self.role = kind
            frame = CGRect(origin: origin, size: size)
            identifier = values[1] as? String
            enabled = values[2] as? Bool
            let owner = values[5] as AnyObject
            parent = CFGetTypeID(owner) == AXUIElementGetTypeID() ? (owner as! AXUIElement) : nil
        }

        func hit(in app: AXUIElement) -> Bool? {
            guard let hit = BrightnessSlot.hit(in: app, at: frame.center) else { return nil }
            if CFEqual(hit, element) { return true }
            // During disclosure the card-wide back button can cover all slider rows.
            guard identifier != BrightnessSlot.identifier, let back = Part(hit, role: kAXButtonRole),
                  back.identifier == nil, back.frame.contains(frame),
                  let parent, let row = Part(parent, role: kAXGroupRole),
                  row.identifier?.hasPrefix("controlcenter-display") == true,
                  let card = row.parent, let owner = back.parent, CFEqual(card, owner) else { return nil }
            return false
        }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

@MainActor final class DisplayRow: NSObject {
    nonisolated private static let bundleID = "com.apple.controlcenter"
    private static let begin = Notification.Name("com.apple.HIToolbox.beginMenuTrackingNotification")
    private static let end = Notification.Name("com.apple.HIToolbox.endMenuTrackingNotification")
    private var pid: pid_t?
    private var observer: AXObserver?
    private var subscription: Task<Void, Never>?
    private var rescan = false
    private var scan: Task<Void, Never>?
    private var retry: Task<Void, Never>?

    private struct Placement: Sendable {
        var slot: BrightnessSlot
        let anchor: Int
        let slider: DisplaySlider
        var pending: Double?
    }

    private var placements: [Placement] = []
    private var prepared: [UInt32?: DisplaySlider] = [:]
    private var names: [String: UInt32] = [:]
    private var changes: Set<DisplayTransition.Element>?
    private var transition: DisplayTransition?
    private var pulse: CADisplayLink?
    private var targets = Set<UInt32>()
    private var native: [UInt32: CGRect] = [:]
    private var shared = false
    private var enabled = false
    var readLevel: ((UInt32?) -> Double?)?
    var onChange: ((UInt32?, Double) -> Void)?

    override init() {
        super.init()
        let center = DistributedNotificationCenter.default()
        for name in [Self.begin, Self.end] { center.addObserver(self, selector: #selector(menu(_:)), name: name, object: nil) }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(terminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
    }

    isolated deinit { detach() }

    // A per-app AX grant can report success yet deny dispatch to Control Center.
    nonisolated private static var canInspectSystemUI: Bool {
        return AXIsProcessTrustedWithOptions([
            kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications
        ] as CFDictionary)
    }

    func status(instructions: Bool) -> String {
        guard enabled else { return "macOS owns display brightness on this desk." }
        guard Self.canInspectSystemUI else {
            detach()
            let reason = "Inline slider off. macOS rejects “Choose Apps” for Control Center. This does not affect shortcuts or the HUD."
            guard instructions else { return reason }
            return """
                \(reason)
                Optional: System Settings → Privacy & Security → System & App Protection Override
                → LumaBridge → Control Your Entire Mac and All Apps.
                This grants system-wide access, not just access to Control Center.
                \(Bundle.main.bundleURL.path)
                """
        }
        if !placements.isEmpty {
            let description = placements.map { row in
                let label = row.slot.display.map { "display \($0)" } ?? "shared"
                let ends = row.slot.buttons == .track ? "" : " with both sun buttons"
                return "\(label) \(row.slot.track)\(ends)"
            }
            return "Attached to Display: " + description.joined(separator: "; ")
        }
        if pid != nil {
            if scan != nil || transition != nil { return "Locating Display brightness controls." }
            if observer == nil { return "No active observer. Close and reopen Control Center to check access." }
            return "No visible disabled Display sliders for the connected displays."
        }
        return "All-app access detected. Open Control Center to check the Display slider."
    }

    func start(links: [UInt32:Link], shared: Bool) {
        let current = Set(links.keys)
        let identifiers = shared ? DisplayTransition.identifiers(links.mapValues { $0.candidate.name }) : [:]
        if targets != current || self.shared != shared || names != identifiers { detach() }
        enabled = shared || current.count > 1
        self.shared = shared
        targets = current
        names = identifiers
        if !enabled { detach() }
        else if pid != nil, observer == nil, subscription == nil { watch() }
        else if pid != nil { schedule() }
    }

    func isNativeAdjustment(_ display: UInt32) -> Bool {
        // An enabled native slider can also change in response to a system key.
        guard let rect = native[display], let screen = NSScreen.screens.first else { return false }
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: screen.frame.maxY - mouse.y)
        guard rect.insetBy(dx: -23, dy: -4).contains(point) else { return false }
        if NSEvent.pressedMouseButtons & 1 != 0 { return true }
        let state = CGEventSourceStateID.combinedSessionState
        let last = min(CGEventSource.secondsSinceLastEventType(state, eventType: .leftMouseUp),
                       CGEventSource.secondsSinceLastEventType(state, eventType: .scrollWheel))
        return last < 0.15 && last < CGEventSource.secondsSinceLastEventType(state, eventType: .keyDown)
    }

    func refresh(changed: UInt32? = nil) {
        for index in placements.indices {
            let row = placements[index]
            if let changed, let display = row.slot.display, changed != display { continue }
            placements[index].pending = nil
            if let level = readLevel?(row.slot.display) { row.slider.update(level) }
        }
    }

    func stop(reuse: Bool = false) {
        enabled = false
        if !reuse {
            shared = false
            targets.removeAll()
            names.removeAll()
        }
        detach(reuse: reuse)
    }

    private func commit(_ level: Double, to row: Placement) {
        guard enabled, row.slot.destination == nil, readLevel?(row.slot.display) != nil else { return }
        onChange?(row.slot.display, level)
    }

    private func retire(_ row: Placement, reuse: Bool) {
        if reuse && row.slider.reusable && row.pending == nil {
            row.slider.hide()
            prepared[row.slot.display] = row.slider
        } else {
            row.slider.dismiss()
        }
    }

    private func retire(reuse: Bool) {
        for row in placements { retire(row, reuse: reuse) }
        placements.removeAll(keepingCapacity: true)
        if !reuse {
            for slider in prepared.values { slider.dismiss() }
            prepared.removeAll()
        }
    }

    private func detach(reuse: Bool = false) {
        subscription?.cancel()
        subscription = nil
        retry?.cancel()
        retry = nil
        scan?.cancel()
        scan = nil
        rescan = false
        endTransition()
        changes = nil
        retire(reuse: reuse)
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            self.observer = nil
        }
        native.removeAll(keepingCapacity: true)
    }

    @objc private func terminated(_ note: Notification) {
        guard let pid, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier == pid else { return }
        self.pid = nil
        detach()
    }

    @objc private func menu(_ note: Notification) {
        guard let sender = note.userInfo?["ToolboxMessageEventData"] as? pid_t else { return }
        if note.name == Self.end {
            if sender == pid { pid = nil; detach(reuse: true) }
            return
        }
        guard NSRunningApplication(processIdentifier: sender)?.bundleIdentifier == Self.bundleID else { return }
        detach(reuse: true)
        pid = sender
        if enabled { watch() }
    }

    private func watch() {
        guard let pid, Self.canInspectSystemUI else { return }
        // The first observer registration can block while the menu opens.
        schedule()
        subscription = Task.immediate { [weak self] in
            guard let self else { return }
            let handle = await Self.observe(pid, owner: self)
            guard !Task.isCancelled, self.pid == pid else { return }
            self.subscription = nil
            guard let handle else { self.detach(); return }
            self.observer = handle
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(handle), .commonModes)
        }
        guard prepared.count < targets.count + (shared ? 1 : 0) else { return }
        Task { [weak self] in
            guard let self, self.pid == pid, self.scan != nil else { return }
            if self.shared { self.prepare(nil) }
            for display in self.targets {
                await Task.yield()
                guard self.pid == pid, self.scan != nil || self.placements.contains(where: { $0.slot.display == nil }) else { return }
                guard self.targets.contains(display) else { continue }
                self.prepare(display)
            }
        }
    }

    private func prepare(_ display: UInt32?) {
        guard prepared[display] == nil, !placements.contains(where: { $0.slot.display == display }),
              let level = readLevel?(display) else { return }
        let slider = makeSlider(level)
        slider.prepare(expanded: display != nil)
        prepared[display] = slider
    }

    private func makeSlider(_ level: Double) -> DisplaySlider {
        DisplaySlider(level) { [weak self] slider, value in
            guard let self, let index = self.placements.firstIndex(where: { $0.slider === slider }) else { return }
            if self.scan != nil || self.transition != nil { self.placements[index].pending = value }
            else { self.commit(value, to: self.placements[index]) }
        }
    }

    @concurrent private static func observe(_ sender: pid_t, owner: DisplayRow) async -> sending AXObserver? {
        var handle: AXObserver?
        let result = AXObserverCreateWithInfoCallback(sender, { _, _, _, info, context in
            guard let context else { return }
            let row = Unmanaged<DisplayRow>.fromOpaque(context).takeUnretainedValue()
            let interested = MainActor.assumeIsolated { row.changes != nil }
            let nodes = interested ? (info as NSDictionary)[kAXUIElementsKey] as? [AXUIElement] : nil
            let elements = nodes?.map { DisplayTransition.Element(value: $0) }
            MainActor.assumeIsolated {
                if let elements { row.changes?.formUnion(elements) }
                row.schedule()
            }
        }, &handle)
        guard result == .success, let handle else { return nil }
        let app = AXUIElementCreateApplication(sender)
        AXUIElementSetMessagingTimeout(app, 0.35)
        let context = Unmanaged.passUnretained(owner).toOpaque()
        guard AXObserverAddNotification(handle, app, kAXLayoutChangedNotification as CFString, context) == .success else { return nil }
        for name in [kAXWindowMovedNotification, kAXWindowResizedNotification,
                     kAXWindowCreatedNotification, kAXUIElementDestroyedNotification,
                     kAXFocusedUIElementChangedNotification, kAXCreatedNotification] {
            guard !Task.isCancelled else { return nil }
            _ = AXObserverAddNotification(handle, app, name as CFString, context)
        }
        return handle
    }

    private func validate(_ slider: DisplaySlider) {
        guard let row = placements.first(where: { $0.slider === slider }) else { return }
        guard row.pending == nil || slider.windowNumber == nil else { return }
        // A provisional gesture needs an AX read started after that input.
        schedule()
    }

    private func endTransition() {
        pulse?.invalidate()
        pulse = nil
        transition = nil
    }

    @objc private func advance() {
        guard scan == nil, transition != nil else { return }
        schedule(tick: 1)
    }

    private func animate(_ opening: DisplayTransition, slots: [BrightnessSlot], pid: pid_t) {
        guard let top = NSScreen.screens.first?.frame.maxY else { return }
        if pulse == nil {
            let center = CGPoint(x: opening.destination.midX, y: top - opening.destination.midY)
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) else { return }
            let link = screen.displayLink(target: self, selector: #selector(advance))
            link.add(to: .main, forMode: .common)
            pulse = link
        }
        guard !slots.isEmpty else {
            if !placements.isEmpty { retire(reuse: true) }
            return
        }
        if !move(slots, top: top) { _ = present(slots, pid: pid) }
    }

    private func move(_ slots: [BrightnessSlot], top: CGFloat) -> Bool {
        guard placements.count == slots.count else { return false }
        for i in slots.indices {
            guard placements[i].slot.tracks(slots[i]), placements[i].slider.windowNumber != nil else { return false }
        }
        for index in slots.indices where placements[index].slot != slots[index] {
            let slot = slots[index]
            placements[index].slider.move(to: frame(for: slot, top: top), buttons: slot.buttons)
            placements[index].slot = slot
        }
        return true
    }

    // Coalesce notifications without cancelling the scan that can satisfy them.
    private func schedule(attempt: Int = 0, tick: Int = 0, follow: BrightnessSlot? = nil) {
        guard let pid, enabled else { return }
        retry?.cancel()
        retry = nil
        if scan != nil { rescan = true; return }
        let targets = self.targets, shared = self.shared
        let changes = self.changes, names = self.names, transition = self.transition
        let replacing = attempt == 0 && tick == 0 && !placements.isEmpty
        scan = Task.immediate { [weak self] in
            let result = await Self.find(pid, displays: targets, shared: shared, follow: follow,
                                         names: names, changes: changes, transition: transition, tick: tick)
            guard !Task.isCancelled, let self, self.pid == pid else { return }
            self.scan = nil
            let again = self.rescan
            self.rescan = false
            if again && result.transition == nil && self.transition != nil {
                self.schedule()
                return
            }
            self.native = result.native
            if let opening = result.transition {
                self.changes = nil
                self.transition = opening
                self.animate(opening, slots: result.slots, pid: pid)
                if again { self.schedule() }
                return
            }
            if self.transition != nil { self.endTransition() }
            if !result.native.isEmpty || result.slots.first?.display != nil { self.changes = nil }
            else if !result.slots.isEmpty && !names.isEmpty && (!again || self.changes == nil) { self.changes = [] }
            // A settled pane can still have fractional coordinates.
            let last = self.placements.first?.slot
            let placed: Bool
            if result.motion {
                guard !again, self.placements.first?.pending == nil,
                      let top = NSScreen.screens.first?.frame.maxY, self.move(result.slots, top: top) else {
                    self.schedule()
                    return
                }
                placed = true
            } else {
                placed = self.present(result.slots, pid: pid)
                if again { self.schedule(); return }
                for index in self.placements.indices {
                    guard let level = self.placements[index].pending else { continue }
                    self.placements[index].pending = nil
                    self.commit(level, to: self.placements[index])
                }
            }
            if tick > 0, follow == nil, placed, result.slots.count == 1, let last, last.display == nil,
               let current = result.slots.first, current.display == nil,
               current.track == last.track || current.settled(since: last) { return }
            let moving = placed && result.slots.contains { !$0.aligned }
            let settling = follow.map { result.slots.first?.settled(since: $0) == true } ?? false
            let track = moving && !settling && tick < 24
            let settle = tick <= 24 && !track && (moving || follow != nil)
            let delays = [0, 16, 96, 320]
            guard track || settle || (attempt < delays.count &&
                (!placed || result.needsRediscovery(count: targets.count, replacing: replacing))) else { return }
            let delay = track ? 8 : settle ? 96 : delays[attempt]
            let common = track && result.slots.first?.display == nil ? result.slots.first : nil
            self.retry = Task { [weak self] in
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled else { return }
                self?.schedule(attempt: attempt + (track || settle ? 0 : 1), tick: tick + 1, follow: common)
            }
        }
    }

    private func frame(for slot: BrightnessSlot, top: CGFloat) -> CGRect {
        let frame = slot.panelFrame(primaryHeight: top)
        guard !slot.aligned, let screen = NSScreen.screens.first(where: { $0.frame.contains(frame.center) }) else { return frame }
        return screen.backingAlignedRect(frame, options: [.alignMinXNearest, .alignMinYNearest,
                                                          .alignWidthNearest, .alignHeightNearest])
    }

    private func present(_ slots: [BrightnessSlot], pid: pid_t) -> Bool {
        guard !slots.isEmpty, let screen = NSScreen.screens.first else {
            retire(reuse: true)
            return true
        }
        let top = screen.frame.maxY
        var card: Int?
        if slots.first?.destination != nil {
            // Wait for every preview track to fit inside the same popup.
            for slot in slots {
                guard let owner = anchor(for: slot, top: top, pid: pid, confirmed: card),
                      card == nil || card == owner, readLevel?(slot.display) != nil else { return false }
                card = owner
            }
        }
        var next: [Placement] = []
        next.reserveCapacity(slots.count)
        for slot in slots {
            guard let anchor = card ?? anchor(for: slot, top: top, pid: pid, confirmed: next.last?.anchor) else { continue }
            if var old = placements.first(where: { $0.anchor == anchor && $0.slot.tracks(slot) && $0.slider.windowNumber != nil }) {
                if old.slot != slot { old.slider.move(to: frame(for: slot, top: top), buttons: slot.buttons) }
                old.slot = slot
                next.append(old)
                continue
            }
            guard let level = readLevel?(slot.display) else { continue }
            let frame = frame(for: slot, top: top)
            let slider = prepared.removeValue(forKey: slot.display) ?? makeSlider(level)
            next.append(Placement(slot: slot, anchor: anchor, slider: slider))
            slider.present(frame, level: level, over: anchor, buttons: slot.buttons, expanded: slot.display != nil) { [weak self, weak slider] in
                if let slider { self?.validate(slider) }
            }
        }
        for old in placements where !next.contains(where: { $0.slider === old.slider }) {
            retire(old, reuse: !next.contains { $0.slot.display == old.slot.display })
        }
        placements = next
        return placements.count == slots.count
    }

    private func anchor(for slot: BrightnessSlot, top: CGFloat, pid: pid_t, confirmed: Int?) -> Int? {
        func underlying(_ point: CGPoint) -> Int {
            var front = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
            while front > 0 && placements.contains(where: { $0.slider.windowNumber == front }) {
                front = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: front)
            }
            return front
        }
        let center = CGPoint(x: slot.track.midX, y: top - slot.track.midY)
        let owner = underlying(center)
        if owner != confirmed {
            guard let id = CGWindowID(exactly: owner), id != 0,
                  let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [NSDictionary],
                  let window = info.first, window[kCGWindowOwnerPID] as? pid_t == pid,
                  window[kCGWindowLayer] as? Int == NSWindow.Level.popUpMenu.rawValue else { return nil }
        }
        if slot.buttons != .track {
            let frame = slot.panelFrame(primaryHeight: top)
            for x in [frame.minX + 10, frame.maxX - 10] {
                guard underlying(CGPoint(x: x, y: frame.midY)) == owner else { return nil }
            }
        }
        return owner
    }

    @concurrent private static func find(_ pid: pid_t, displays: Set<UInt32>, shared: Bool,
                                         follow: BrightnessSlot?, names: [String: UInt32],
                                         changes: Set<DisplayTransition.Element>?, transition: DisplayTransition?,
                                         tick: Int) async -> BrightnessSlot.Layout {
        if tick > 0, let transition, let frame = transition.sample() { return frame }
        if let slot = follow?.motionSample() { return .init(slots: [slot], motion: true) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        let layout = BrightnessSlot.locate(in: app, displays: displays, shared: shared)
        if let transition { return transition.reconcile(layout) }
        guard layout.slots.isEmpty, layout.native.isEmpty, !layout.ambiguous else { return layout }
        if let changes, !changes.isEmpty, let opening = DisplayTransition(changes: changes, names: names) {
            return opening.sample() ?? layout
        }
        return layout
    }
}
