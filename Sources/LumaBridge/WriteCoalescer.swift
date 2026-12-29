struct WriteCoalescer<Target: Equatable & Sendable>: Sendable {
    enum Action: Equatable, Sendable {
        case idle
        case writeNow(Target)
        case scheduleAfter(Double)
    }

    private var busy = false
    private var readyAt: Double = -.infinity
    private(set) var lastWritten: Target?
    private(set) var pending: Target?
    var hasWork: Bool { busy || pending != nil }

    mutating func invalidateLastOutput() { lastWritten = nil }

    mutating func submit(_ target: Target, now: @autoclosure () -> Double, paced: (Target) -> Bool = { _ in true }) -> Action {
        pending = target
        return takeReady(now: now(), paced: paced)
    }

    mutating func takePending() -> Target? {
        defer { pending = nil }
        return pending
    }

    mutating func occupy() { busy = true }

    mutating func release(now: @autoclosure () -> Double, paced: (Target) -> Bool) -> Action {
        busy = false
        return takeReady(now: now(), paced: paced)
    }

    mutating func writeFinished(_ written: Target, succeeded: Bool, now: @autoclosure () -> Double, cooldown: Double,
                                completedAt: Double? = nil, paced: (Target) -> Bool = { _ in true }) -> Action {
        lastWritten = succeeded ? written : nil
        if cooldown > 0 { readyAt = (completedAt ?? now()) + cooldown }
        return release(now: now(), paced: paced)
    }

    mutating func takeReady(now: @autoclosure () -> Double, paced: (Target) -> Bool = { _ in true }) -> Action {
        guard !busy, let target = pending else { return .idle }
        if target == lastWritten {
            pending = nil
            return .idle
        }
        if readyAt != -.infinity, paced(target) {
            let delay = readyAt - now()
            if delay > 0 { return .scheduleAfter(delay) }
        }
        pending = nil
        busy = true
        return .writeNow(target)
    }
}
