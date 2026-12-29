import ApplicationServices
import Foundation

// AX hides its children during disclosure. Moving groups predict geometry, never input targets.
struct DisplayTransition: Sendable {
    typealias Part = BrightnessSlot.Part
    typealias Row = (id: UInt32, frame: CGRect)

    struct Element: Hashable, @unchecked Sendable {
        let value: AXUIElement
    }

    private let guide: Element
    private let identifier: String
    let destination: CGRect
    private let rows: [Row]
    private let deadline: ContinuousClock.Instant
    private var spring = Spring()

    // WindowServer presents moves one refresh later. Predict at most half the remaining distance.
    struct Spring {
        private var previous: CGFloat?
        private var position: CGFloat?

        mutating func advance(offset: CGFloat, height: CGFloat) -> CGFloat? {
            if previous == offset { return position }
            let step = (previous ?? offset) - offset
            previous = offset
            let closing = step * offset > 0
            if abs(offset) > height * 4 || (position == nil && abs(offset) > height &&
                (!closing || abs(step) > height / 2 + 4)) {
                position = nil
            } else {
                let lead = closing ? min(abs(step), abs(offset) / 2) : 0
                position = offset + (offset < 0 ? lead : -lead)
            }
            return position
        }
    }

    static func identifiers(_ names: [UInt32: String]) -> [String: UInt32] {
        var result: [String: UInt32] = [:]
        for (id, name) in names {
            guard !name.isEmpty, result.updateValue(id, forKey: "controlcenter-display-" + name) == nil else { return [:] }
        }
        return result
    }

    static func bracketed(_ frame: CGRect, by disabled: [CGRect]) -> Bool {
        var left = false, right = false
        for button in disabled where abs(button.midY - frame.midY) <= 1 &&
            abs(button.width - button.height) < 0.5 && (12...32).contains(button.width) {
            if (0...6).contains(frame.minX - button.maxX) { left = true }
            if (0...6).contains(button.minX - frame.maxX) { right = true }
        }
        return left && right
    }

    static func order(_ rows: inout [Row]) -> Bool {
        rows.sortDisplays { $0.frame.minY < $1.frame.minY }
        for (i, row) in rows.enumerated() {
            guard row.frame.minX.isFinite, row.frame.minY.isFinite,
                  !rows[..<i].contains(where: { $0.id == row.id }) else { return false }
            if i == 0 { continue }
            let previous = rows[i - 1].frame
            guard row.frame.minY >= previous.maxY + 8, row.frame.minX == previous.minX,
                  row.frame.size == previous.size else { return false }
        }
        return true
    }

    init?(changes: Set<Element>, names: [String: UInt32]) {
        guard !names.isEmpty, changes.count > 3 * names.count else { return nil }
        var buttons: [CGRect] = []
        var stops: [Row] = []
        var moving: [(String, Element, CGRect)] = []
        var parent: AnyObject?
        for element in changes {
            if Task.isCancelled { return nil }
            guard let part = Part(element.value), let container = part.parent else { continue }
            let frame = part.frame
            if part.role == kAXButtonRole && part.enabled == false {
                buttons.append(frame)
            } else if let key = part.identifier, let id = names[key],
                      (80...480).contains(frame.width), (6...36).contains(frame.height) {
                if part.role == kAXUnknownRole { stops.append((id, frame)) }
                else if part.role == kAXGroupRole { moving.append((key, element, frame)) }
                else { continue }
            } else { continue }
            if let parent, !CFEqual(parent, container) { return nil }
            parent = container
        }
        stops.removeAll { !Self.bracketed($0.frame, by: buttons) }
        guard stops.count == names.count, Self.order(&stops), let first = stops.first,
              let (key, source, _) = moving.first(where: { names[$0.0] == first.id && Self.matches($0.2, first.frame) }) else { return nil }
        guide = source
        identifier = key
        destination = first.frame
        rows = stops
        deadline = .now.advanced(by: .milliseconds(500))
    }

    private static func matches(_ live: CGRect, _ target: CGRect) -> Bool {
        abs(live.height - target.height) < 0.5 && abs(live.width - target.width) <= 24 &&
            abs(live.midX - target.midX) <= 12 && live.minY.isFinite
    }

    // Individual sliders can appear one at a time; a conflicting ID invalidates the preview.
    static func awaitingPeers(_ layout: BrightnessSlot.Layout, rows: [Row]) -> Bool {
        guard layout.native.isEmpty, !layout.ambiguous, layout.slots.count < rows.count else { return false }
        return layout.slots.allSatisfy { slot in
            rows.contains { $0.id == slot.display && $0.frame == slot.track }
        }
    }

    func reconcile(_ layout: BrightnessSlot.Layout) -> BrightnessSlot.Layout {
        guard Self.awaitingPeers(layout, rows: rows) else { return layout }
        return sample() ?? layout
    }

    // Sample one guide so all rows follow the same frame of the spring.
    func sample() -> BrightnessSlot.Layout? {
        guard ContinuousClock.now < deadline, let group = Part(guide.value, role: kAXGroupRole),
              group.identifier == identifier, Self.matches(group.frame, destination) else { return nil }
        var next = self
        let offset = group.frame.midY - destination.midY
        guard let position = next.spring.advance(offset: offset, height: destination.height) else {
            return .init(transition: next)
        }
        // A fixed width avoids reflowing SwiftUI for subpixel changes.
        let slots = rows.map { row in
            BrightnessSlot(preview: row.id, frame: row.frame.offsetBy(dx: 0, dy: position), destination: row.frame)
        }
        return .init(slots: slots, transition: next)
    }
}
