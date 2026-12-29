import AppKit
import Testing
@testable import LumaBridge

@Test func displayMenuBindsOnlyExactLiveDisplayIdentifiers() throws {
    let prefix = BrightnessSlot.identifier
    let frame = CGRect(x: -520, y: 120, width: 219, height: 14)
    func row(_ suffix: String, _ offset: CGFloat = 0) -> BrightnessSlot? {
        BrightnessSlot(identifier: prefix + suffix, enabled: false, frame: frame.offsetBy(dx: 0, dy: offset))
    }
    for suffix in ["-", "-0", "-03", "-+1", "--1", "-LCD", "-1 ", "-4294967296", "-3-other"] {
        #expect(row(suffix) == nil)
    }
    let compact = try #require(row(""))
    let main = try #require(row("-1", 45))
    let peer = try #require(row("-12345678"))
    let outgoing = BrightnessSlot.Layout(slots: [compact])
    #expect(BrightnessSlot.Layout().needsRediscovery(count: 2, replacing: false))
    #expect(!outgoing.needsRediscovery(count: 2, replacing: false))
    #expect(outgoing.needsRediscovery(count: 2, replacing: true))
    #expect(BrightnessSlot.Layout(slots: [peer]).needsRediscovery(count: 2, replacing: true))
    var transition = BrightnessSlot.Layout(slots: [main, compact, peer])
    transition.finish()
    #expect(transition.slots.map(\.display) == [12345678, 1])
    var conflict = BrightnessSlot.Layout(slots: [main, main, peer])
    conflict.finish()
    #expect(conflict.slots.isEmpty)
    var enabled = BrightnessSlot.Layout(slots: [main, peer], native: [1:main.track])
    enabled.finish()
    #expect(!enabled.needsRediscovery(count: 2, replacing: false))
    #expect(enabled.slots == [peer])
}

@Test @MainActor func displayMenuLeavesRoomForPressedGlassWithoutShrinkingTheRail() throws {
    let app = NSApplication.shared
    let existing = Set(app.windows.map(ObjectIdentifier.init))
    let slider = DisplaySlider(0) { _, _ in }
    defer { slider.dismiss() }
    slider.prepare(expanded: true)
    let panel = try #require(app.windows.first { $0 is NSPanel && !existing.contains(ObjectIdentifier($0)) })
    let host = try #require(panel.contentView)

    for hit in [CGRect(x: 100, y: 120, width: 235, height: 24), CGRect(x: 86, y: 150, width: 210, height: 28)] {
        slider.move(to: hit, buttons: .track)
        panel.display()
        #expect(panel.convertToScreen(host.convert(host.safeAreaRect, to: nil)) == hit)
        #expect(panel.frame.contains(hit.insetBy(dx: -4, dy: -2)))
    }
}

@Test func displayMenuRejectsOverlappingHitAreasEvenForDifferentIDs() throws {
    let prefix = BrightnessSlot.identifier
    let track = CGRect(x: 100, y: 210, width: 235, height: 16)
    let a = try #require(BrightnessSlot(identifier: prefix + "-1", enabled: false, frame: track))
    let other = track.offsetBy(dx: 0, dy: 20)
    let b = try #require(BrightnessSlot(identifier: prefix + "-3", enabled: false, frame: other))
    for var layout in [BrightnessSlot.Layout(slots: [b, a]), .init(slots: [a], native: [3:other])] {
        layout.finish()
        #expect(layout.ambiguous && layout.slots.isEmpty)
    }
}

@Test func compactMenuDistinguishesSpringNoiseFromRepeatedAndMovingFrames() throws {
    let track = CGRect(x: -270, y: 610, width: 219, height: 14)
    let base = try #require(BrightnessSlot(identifier: BrightnessSlot.identifier, enabled: false, frame: track))
    let end = try #require(BrightnessSlot(identifier: BrightnessSlot.identifier, enabled: false, frame: track.offsetBy(dx: 0.002, dy: -0.003)))
    let moving = try #require(BrightnessSlot(identifier: BrightnessSlot.identifier, enabled: false, frame: track.offsetBy(dx: 0.18, dy: -0.3)))
    #expect(end.settled(since: base))
    #expect(!moving.settled(since: base))
    #expect(!moving.settled(since: moving))
}

@Test func displayMenuKeepsDragsOnTheSameMovingMonitorOnly() throws {
    let id = BrightnessSlot.identifier
    let frame = CGRect(x: -492, y: 227, width: 235, height: 16)
    let slot = try #require(BrightnessSlot(identifier: id + "-3", enabled: false, frame: frame))
    let spring = try #require(BrightnessSlot(identifier: id + "-3", enabled: false,
        frame: frame.insetBy(dx: -1.03, dy: -0.07).offsetBy(dx: 0, dy: 1.4)))
    let swapped = try #require(BrightnessSlot(identifier: id + "-1", enabled: false, frame: frame))
    let moved = try #require(BrightnessSlot(identifier: id + "-3", enabled: false, frame: frame.offsetBy(dx: 0, dy: 54)))
    let common = try #require(BrightnessSlot(identifier: id, enabled: false, frame: frame))
    #expect(slot.tracks(spring))
    #expect(!slot.tracks(swapped))
    #expect(!slot.tracks(moved))
    #expect(!slot.tracks(common))
}

@Test func disclosureOrdersByGeometryButRejectsDuplicateIDsAndAmbiguousRows() {
    let a = CGRect(x: 100, y: 120, width: 210, height: 14)
    let b = a.offsetBy(dx: 0, dy: 28)
    let c = b.offsetBy(dx: 0, dy: 28)
    var valid: [DisplayTransition.Row] = [(3, c), (9, a), (1, b)]
    let accepted = DisplayTransition.order(&valid)
    #expect(accepted && valid.map(\.id) == [9, 1, 3])
    for (id, frame): DisplayTransition.Row in [(9, c), (3, b.offsetBy(dx: 0, dy: 21)),
                                              (3, c.offsetBy(dx: 1, dy: 0)), (3, c.insetBy(dx: 0, dy: 1))] {
        var invalid: [DisplayTransition.Row] = [(id, frame), (9, a), (1, b)]
        let accepted = DisplayTransition.order(&invalid)
        #expect(!accepted)
    }
}

@Test func displayMenuSpringAvoidsCrossingRowsAndKeepsTheThumbInsideItsHitArea() {
    // Two actual disclosure traces, measured in points relative to rest.
    for direction: CGFloat in [-1, 1] {
        for path: [CGFloat] in [[93, 69, 49, 39, 31, 23, 15, 11, 7, 5, 3, 1, 0],
                                [97, 86, 77, 69, 61, 53, 47, 41, 36, 31, 27, 23, 20, 17, 15, 13, 11, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0]] {
            var spring = DisplayTransition.Spring()
            var last: CGFloat?
            for distance in path {
                let offset = distance * direction
                if let last { #expect(abs(offset - last) < 12) }
                let next = spring.advance(offset: offset, height: 16)
                if distance > 64 { #expect(next == nil) }
                if distance <= 40 { #expect(next != nil) }
                #expect(spring.advance(offset: offset, height: 16) == next)
                if let next { #expect(abs(next) <= abs(offset)) }
                last = next
            }
            #expect(last == 0)
            #expect(spring.advance(offset: 100 * direction, height: 16) == nil)
        }
    }
}

@Test func displayMenuOnlyPromotesAPreviewAtItsConfirmedDisplayAndDestination() throws {
    let id = BrightnessSlot.identifier
    let end = CGRect(x: 2280, y: 79, width: 235, height: 16)
    let opening = BrightnessSlot(preview: 1, frame: end.offsetBy(dx: 6, dy: 175), destination: end)
    let later = BrightnessSlot(preview: 1, frame: end.offsetBy(dx: 1, dy: 22), destination: end)
    let confirmed = try #require(BrightnessSlot(identifier: id + "-1", enabled: false, frame: end))
    let reordered = try #require(BrightnessSlot(identifier: id + "-1", enabled: false, frame: end.offsetBy(dx: 0, dy: 54)))
    let peer = try #require(BrightnessSlot(identifier: id + "-3", enabled: false, frame: end))
    #expect(opening.tracks(later))
    #expect(later.tracks(confirmed))
    #expect(!later.tracks(reordered))
    #expect(!later.tracks(peer))
    #expect(!confirmed.tracks(opening))
}

@Test func displayMenuWaitsForMissingPeersButNotForAContradictoryRow() throws {
    let top = CGRect(x: 2280, y: 79, width: 235, height: 16)
    let other = top.offsetBy(dx: 0, dy: 54)
    let rows: [(id: UInt32, frame: CGRect)] = [(1, top), (3, other)]
    let id = BrightnessSlot.identifier
    let first = try #require(BrightnessSlot(identifier: id + "-1", enabled: false, frame: top))
    let second = try #require(BrightnessSlot(identifier: id + "-3", enabled: false, frame: other))
    let shifted = try #require(BrightnessSlot(identifier: id + "-1", enabled: false, frame: top.offsetBy(dx: 0, dy: 2)))
    let preview = BrightnessSlot(preview: 1, frame: top, destination: top)
    #expect(DisplayTransition.awaitingPeers(.init(slots: [second]), rows: rows))
    #expect(!DisplayTransition.awaitingPeers(.init(slots: [first, second]), rows: rows))
    #expect(!DisplayTransition.awaitingPeers(.init(slots: [first], native: [3: other]), rows: rows))
    #expect(!DisplayTransition.awaitingPeers(.init(slots: [shifted]), rows: rows))
    #expect(!preview.tracks(shifted))
    var duplicate = BrightnessSlot.Layout(slots: [first, first])
    duplicate.finish()
    #expect(!DisplayTransition.awaitingPeers(duplicate, rows: rows))
}

@Test func displayMenuRequiresUniqueNamesAndBothDisabledButtonsForEarlyDrawing() {
    let names = DisplayTransition.identifiers([1: "Panel", 3: "Other"])
    #expect(names["controlcenter-display-Other"] == 3)
    #expect(DisplayTransition.identifiers([1: "Panel", 3: "Panel"]).isEmpty)
    let track = CGRect(x: 2280, y: 79, width: 235, height: 16)
    let left = CGRect(x: 2257, y: 77, width: 20, height: 20)
    let right = CGRect(x: 2518, y: 76, width: 21, height: 21)
    #expect(DisplayTransition.bracketed(track, by: [right, left]))
    #expect(!DisplayTransition.bracketed(track, by: [left]))
    #expect(!DisplayTransition.bracketed(track, by: [left, right.offsetBy(dx: 0, dy: 54)]))
    #expect(!DisplayTransition.bracketed(track.offsetBy(dx: 16, dy: 0), by: [left, right]))
}

@Test func bannerHUDKeepsGestureOrderingAcrossAcknowledgments() {
    var queue = BannerWire.Queue()
    queue.offer(.init(level: 0.1))
    queue.offer(.init(level: BannerWire.accepted))
    for i in 0...200 { queue.offer(.init(level: Double(i) / 200)) }
    #expect(queue.first?.level == 0.1)
    queue.pop()
    #expect(queue.first?.level == BannerWire.accepted)
    queue.pop()
    #expect(queue.first?.level == 1)
    queue.pop()
    #expect(queue.first == nil)
}

@Test func bannerHUDRecoversCompleteGesturesAcrossFragmentedPipeReads() throws {
    let pipe = Pipe()
    let source = pipe.fileHandleForReading.fileDescriptor
    try #require(BannerWire.configure(source))
    let row = BannerWire(level: 0.51)
    let bytes = withUnsafeBytes(of: row) { Data($0) }
    var reader = BannerWire.Reader()
    try pipe.fileHandleForWriting.write(contentsOf: bytes.prefix(7))
    guard case .empty = reader.next(from: source) else { Issue.record("Acted on a partial gesture"); return }
    let next = BannerWire(level: 0.12)
    try pipe.fileHandleForWriting.write(contentsOf: bytes.dropFirst(7))
    try #require(next.send(to: pipe.fileHandleForWriting.fileDescriptor) == .sent)
    try pipe.fileHandleForWriting.close()
    guard case .value(let first) = reader.next(from: source), case .value(let second) = reader.next(from: source) else {
        Issue.record("The HUD lost a level")
        return
    }
    #expect(first == row && second == next)
    guard case .closed = reader.next(from: source) else { Issue.record("Expected the HUD pipe to close"); return }
}

@Test func bannerHUDKeepsItsNewestUnacceptedLevelOnHelperExit() throws {
    let pipe = Pipe()
    let source = pipe.fileHandleForReading.fileDescriptor
    let sink = pipe.fileHandleForWriting.fileDescriptor
    try #require(BannerWire.configure(source) && BannerWire.configure(sink, writing: true))
    var commands = BannerWire.Pipeline()
    var reader = BannerWire.Reader()
    let first = BannerWire(level: 0.2)
    let newest = BannerWire(level: 0.7)
    for frame in [first, .init(level: 0.5), newest] {
        let sent = commands.offer(frame, show: true, to: sink)
        try #require(sent)
    }
    let shown = readDisplayMenuCommands(from: source, using: &reader)
    #expect(shown == [first])
    commands.accept()
    let released = commands.flush(to: sink)
    try #require(released)
    let refreshed = readDisplayMenuCommands(from: source, using: &reader)
    #expect(refreshed == [newest])

    let racingDismissal = BannerWire(level: 0.8)
    let queued = commands.offer(racingDismissal, show: true, to: sink)
    try #require(queued)
    commands.accept()
    try pipe.fileHandleForReading.close()
    let finished = commands.flush(to: sink)
    #expect(!finished)
    #expect(commands.unaccepted == racingDismissal)
}

@Test func bannerHUDRefreshCannotReopenADismissedBanner() throws {
    let pipe = Pipe()
    let sink = pipe.fileHandleForWriting.fileDescriptor
    try #require(BannerWire.configure(sink, writing: true))
    var commands = BannerWire.Pipeline()
    let updated = BannerWire(level: 0.4)
    let first = commands.offer(.init(level: 0.2), show: true, to: sink)
    let refresh = commands.offer(updated, show: false, to: sink)
    try #require(first && refresh)
    #expect(commands.unaccepted == updated)
    commands.accept()
    #expect(commands.unaccepted == nil)
    let closed = commands.offer(.init(level: 0.5), show: false, to: nil)
    try #require(closed)
    #expect(commands.unaccepted == nil)
    let show = commands.offer(.init(level: 0.6), show: true, to: nil)
    let latest = commands.offer(updated, show: false, to: nil)
    try #require(show && latest)
    #expect(commands.unaccepted == updated)
}

private func readDisplayMenuCommands(from fd: Int32, using reader: inout BannerWire.Reader) -> [BannerWire] {
    var frames: [BannerWire] = []
    while true {
        switch reader.next(from: fd) {
        case .value(let frame): frames.append(frame)
        case .empty: return frames
        case .closed: Issue.record("The command pipe closed before its frames were read"); return frames
        }
    }
}
