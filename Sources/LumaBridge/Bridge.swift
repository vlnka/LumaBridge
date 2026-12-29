import AppKit

@MainActor final class Bridge {
    var onSettledLevel: ((Double?) -> Void)?

    private let storage: Storage
    private let keys = Keys()
    private let banner = Banner()
    private let row = DisplayRow()
    private let io = LuminanceIO<Port>()
    private var levels: [String: DeskState]
    private var preferences: Curves
    private var desk: Desk?
    private var calibration: CalibrationSession?
    private var interruptedPreviews: [String: CalibrationRestore] = [:]
    private var master: Double { desk?.master ?? 0.5 }
    private var links: [UInt32: Link] = [:]
    private lazy var saveTimer: DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in
            guard let self, self.accepting, let deadline = self.settleAt else { return }
            if deadline > .now() {
                self.saveTimer.schedule(deadline: deadline, leeway: .milliseconds(100))
                return
            }
            self.persist()
            self.onSettledLevel?(self.master)
        }
        timer.activate()
        return timer
    }()
    private var settleAt: DispatchTime?
    private var unsavedLevels = false
    private var scanTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var nextScan: (observed: ContinuousClock.Instant, immediate: Bool)?
    private var invalid: Set<UInt32> = []
    private var recovery = Recovery()
    private var retriedMissing = false
    private var waking: WakeGroup?
    private var adjustedDuringWake = false
    private var waitingAdjustments: [UInt32: Bool] = [:]
    private var transitioning = false
    private var nativeRetry = false
    private var sleeping = false
    private var stopping = false
    private var reconciling = false
    private var pendingBanner = false
    private var accepting: Bool { !stopping && !sleeping && !transitioning && !reconciling && desk != nil }

    init(storage: Storage) throws {
        self.storage = storage
        preferences = try storage.load("curves.json", default: Curves())
        levels = try storage.load("levels.json", default: [:])
        keys.onStep = { [weak self] delta in
            guard let self, self.accepting else { return }
            self.adjust(self.master + delta, show: true)
        }
        banner.onChange = { [weak self] value in
            guard let self, self.accepting else { return }
            self.adjust(value, drag: .banner)
        }
        row.readLevel = { [weak self] display in
            guard let self, let desk = self.desk else { return nil }
            guard let display else { return desk.master }
            guard let link = self.links[display], !link.detection.occupied else { return nil }
            return desk.level(for: link.key)
        }
        row.onChange = { [weak self] display, value in
            guard let self, self.accepting else { return }
            if let display, let link = self.links[display] {
                self.adjustOne(link, to: value, fromRow: true)
            } else if display == nil {
                self.adjust(value, drag: .row)
            }
        }
    }

    func schedule(wake: Bool = false, immediate: Bool = false) {
        guard !stopping else { return }
        endCalibration()
        if wake {
            if sleeping, let desk, !desk.partial, links.count > 1 {
                let routes = Dictionary(uniqueKeysWithValues: links.values.map { ($0.key, $0.backend) })
                waking = WakeGroup(desk: desk, routes: routes, deadline: .now.advanced(by: .seconds(6)),
                                   provisional: Set(links.values.compactMap(\.candidate.cgKey)))
            }
            transitioning = true
            nativeRetry = false
            sleeping = false
            invalid.formUnion(links.keys)
            recovery = Recovery()
            retriedMissing = false
        }
        guard !sleeping else { return }
        retryTask?.cancel()
        retryTask = nil
        if nextScan == nil { scanTask?.cancel() }
        nextScan = (.now, immediate)
        if scanTask == nil { startScan() }
    }

    private func startScan() {
        scanTask = Task { [self] in
            defer {
                scanTask = nil
                if nextScan != nil && !stopping { startScan() }
            }
            while let pending = nextScan, !pending.immediate {
                do { try await Task.sleep(until: pending.observed.advanced(by: .milliseconds(550)), clock: .continuous) }
                catch { return }
                if nextScan?.observed == pending.observed { break }
            }
            guard current, let observedAt = nextScan?.observed else { return }
            nextScan = nil
            do { try await reconcile(observedAt: observedAt) }
            catch {
                guard current else { return }
                log("Display discovery: \(error.localizedDescription)")
                retryMissing()
            }
            guard current else { return }
            // A wake deadline must not cancel an in-progress probe of a returning peer.
            if retryTask == nil, let deadline = waking?.deadline, observedAt < deadline {
                retry(at: deadline)
            }
        }
    }

    private var current: Bool { !Task.isCancelled && !stopping && !sleeping }

    func showControls() {
        if accepting { banner.show(master) }
        else if !sleeping && !stopping { pendingBanner = true }
    }

    func sleep() {
        endCalibration()
        sleeping = true
        pendingBanner = false
        nextScan = nil
        scanTask?.cancel()
        retryTask?.cancel()
        waking = nil
        adjustedDuringWake = false
        waitingAdjustments.removeAll()
        for link in links.values { link.light?.suspend() }
        DisplayServices.removeObservers()
        keys.stop()
        banner.stop()
        row.stop()
        persist()
    }

    func stop() async {
        stopping = true
        endCalibration()
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        for link in links.values { await link.light?.drainRestore(until: deadline) }
        sleep()
        onSettledLevel?(nil)
        await scanTask?.value
        for link in links.values { link.releaseGamma() }
        links.removeAll()
    }

    private func reconcile(observedAt: ContinuousClock.Instant) async throws {
        let reserved = io.reserved
        let (devices, reported) = try await Candidate.scan(reserved: reserved)
        guard current else { return }
        // A cached CG ID is provisional until the bus is released and rechecked.
        for bus in reserved.values {
            guard io.afterRelease(of: bus, perform: { [weak self] in self?.busReleased(bus.id) }) else {
                schedule()
                return
            }
        }
        guard let connected = beginReconfiguration(devices, reported: reported, at: observedAt) else { return }
        defer { reconciling = false }
        let replacements = await probe(devices)
        if current { install(replacements, devices: devices, connected: connected) }
    }

    private func beginReconfiguration(_ devices: [Candidate], reported: Int, at observedAt: ContinuousClock.Instant) -> Int? {
        let leavingGroup = waking?.covers(devices.lazy.map(\.key), reported: reported, now: observedAt) == false
        if leavingGroup { waking = nil }
        // A provisional CG UUID is reason to wait, not to recall a solo scene.
        let provisional = devices.contains { waking?.isProvisional($0.key) == true }
        if provisional { waking?.invalidateScene() }
        let connected = max(waking?.routes.count ?? reported, provisional ? devices.count + 1 : 0)
        let topologyChanged = leavingGroup || devices.count != links.count
            || devices.contains { device in
                guard let link = links[device.display] else { return true }
                return !device.sameConnection(as: link.candidate)
            }
            || (desk.map { $0.partial != (devices.count < connected) } ?? false)
        // A surviving panel’s physical controls may have changed while its peer was away.
        if topologyChanged {
            waitingAdjustments.removeAll()
            invalid.formUnion(links.keys)
        }
        if adjustedDuringWake, waking == nil, !links.values.contains(where: { link in devices.contains { $0.key == link.key } }) {
            adjustedDuringWake = false
        }
        if !topologyChanged && invalid.isEmpty && desk != nil {
            let previous = master
            desk?.prioritize(links[CGMainDisplayID()]?.key)
            if previous != master {
                row.refresh()
                banner.refresh(master)
                onSettledLevel?(master)
            }
            if nativeRetry { nativeRetry = !subscribe() }
            transitioning = false
            return nil
        }
        reconciling = true
        persist()
        DisplayServices.removeObservers()
        desk = nil
        banner.stop()
        // Queued events must not reach a new desk, even if macOS reuses its display IDs.
        row.stop(reuse: !topologyChanged)
        for id in invalid {
            guard let link = links[id] else { continue }
            if waking != nil, link.light?.hasPendingWrite == true { waking?.interrupted(link.key) }
            link.light?.suspend()
            if let rollback = link.light?.rollback { interruptedPreviews[link.key] = rollback }
        }
        recovery.retain(devices.lazy.map(\.display))
        return connected
    }

    private func probe(_ devices: [Candidate]) async -> [UInt32: Link] {
        var replacements: [UInt32: Link] = [:]
        let preferences = self.preferences
        await withDiscardingTaskGroup { group in
            for device in devices where links[device.display] == nil || invalid.contains(device.display) {
                let old = links[device.display]
                let same = old.map { device.sameConnection(as: $0.candidate) } == true
                if !same { recovery.reset(device.display) }
                let previous = same ? old?.currentProbe : nil
                let disabled = recovery.disabled(device.display)
                group.addImmediateTask { @MainActor [self] in
                    let detection = await device.detect(preferences, using: io, ddcDisabled: disabled, previous: previous)
                    guard current else { return }
                    let inherited = old.flatMap { device.canInheritDimming(from: $0.candidate) ? $0 : nil }
                    let link = Link(device, detection, io: io, inheriting: inherited)
                    link.light?.onFailure = { [weak self, id = device.display] in self?.recover(id) }
                    replacements[link.id] = link
                    log("\(device.name) → \(link.backend.displayLabel) \(detection.detail)")
                }
            }
        }
        return replacements
    }

    private func install(_ probed: consuming [UInt32: Link], devices: [Candidate], connected: Int) {
        var replacements = probed
        var rejected = false
        for device in devices where !device.isCurrent() {
            let id = device.display
            rejected = true
            replacements[id] = nil
            if let old = links.removeValue(forKey: id), !invalid.contains(id) { old.light?.suspend() }
        }
        var preserveDimming = false
        for link in replacements.values {
            let old = links[link.id]
            if link.gamma.scale < 1, old?.key != link.key || old?.backend != link.backend { preserveDimming = true }
            link.carryDimming(from: old, baseline: preferences.baselines?[link.key])
            if !link.detection.occupied, let light = link.light,
               let rollback = interruptedPreviews.removeValue(forKey: link.key), rollback.matches(link.probe) {
                light.restore(rollback)
            }
            link.gamma.onHandoffChange = { [weak self] in
                if let self, self.accepting { self.markDirty() }
            }
        }
        for id in invalid {
            if let old = links.removeValue(forKey: id), replacements[id]?.gamma !== old.gamma { old.releaseGamma() }
        }
        invalid.removeAll(keepingCapacity: true)
        for (id, link) in replacements { links[id] = link }
        transitioning = false
        guard !links.isEmpty else {
            row.stop()
            keys.stop()
            onSettledLevel?(nil)
            retryMissing()
            return
        }
        if links.count == devices.count { retriedMissing = false }
        var monitors: [String: ProbeResult] = [:]
        var scales: [String: Double] = [:]
        var occupied = Set<String>()
        var movedDuringProbe = false
        let observeFailed = !subscribe()
        for device in devices {
            let id = device.display
            guard let link = links[id] else { continue }
            // Subscribe before reading: a native slider may move during a slow peer probe.
            let current = DisplayServices.nativeLevel(id)
            guard link.refreshNative(current) else {
                availabilityChanged(id)
                return
            }
            if current != device.native { movedDuringProbe = true }
            monitors[link.key] = link.currentProbe
            if waking != nil, link.detection.occupied { occupied.insert(link.key) }
            if link.backend == .gammaFallback { scales[link.key] = link.gamma.scale }
        }
        let stable = !movedDuringProbe && !preserveDimming && !rejected
        if movedDuringProbe || preserveDimming { waking?.invalidateScene() }
        let resumed = stable ? waking?.resume(monitors, occupied: occupied) : nil
        let main: String? = links[CGMainDisplayID()]?.key
        var setup = resumed ?? Desk(monitors: monitors, curves: preferences, saved: levels, softwareScales: scales,
            connected: connected, main: main, recall: stable && !adjustedDuringWake)
        if resumed != nil { setup.prioritize(main) }
        let joined = resumed != nil && !setup.partial ? waking : nil
        if !setup.restored || setup.partial || joined != nil { waitingAdjustments.removeAll() }
        let waiting = waitingAdjustments
        func recall(_ link: Link) -> Desk.Recall {
            if let joined { return joined.catchUp(link.key, limitedTo: setup.level(for: link.key)) }
            let fresh = link.backend != .ddcReadWrite || replacements[link.id] != nil
            return setup.recall(for: link.id, occupied: link.detection.occupied, fresh: fresh, waiting: waiting)
        }
        for link in links.values {
            link.curve = setup.curve(for: link.key, probe: link.probe, preferences: preferences)
            if recall(link).limitsMaster {
                setup.limitRestore(to: link.currentProbe, using: link.curve, for: link.key)
            }
        }
        desk = setup
        if !setup.partial {
            adjustedDuringWake = false
            waking = nil
        }
        for link in links.values {
            switch recall(link) {
            case .gesture(let increasing):
                waitingAdjustments[link.id] = nil
                let handoff = link.gamma.handoff ?? levels[setup.id]?.dimming?[link.key]
                link.restore(setup.level(for: link.key), handoff: handoff, increasing: increasing)
            case .saved:
                link.restore(setup.level(for: link.key), handoff: levels[setup.id]?.dimming?[link.key])
            case .hold, .limitOnly:
                if let scale = setup.heldScales[link.key] {
                    link.restoreHeldScale(scale, baseline: preferences.baselines?[link.key])
                } else if movedDuringProbe { link.followNativeDimming() }
            }
        }
        if joined != nil { markDirty() }
        if preserveDimming, let id = setup.persistentID {
            var held = setup.heldScales
            for link in links.values where link.gamma.scale < 1 { held[link.key] = link.gamma.scale }
            saveState(setup.carrying(held), for: id)
        }
        configureKeys()
        onSettledLevel?(master)
        if pendingBanner { pendingBanner = false; banner.show(master) }
        for link in links.values where link.detection.retry {
            guard link.detection.occupied || recovery.needsProbe(link.id) else { continue }
            if let bus = link.candidate.bus,
               io.afterRelease(of: bus, perform: { [weak self] in self?.busReleased(bus.id) }) { continue }
            invalid.insert(link.id)
        }
        let retryNative = observeFailed && !nativeRetry
        nativeRetry = observeFailed
        if links.count != devices.count || !invalid.isEmpty || retryNative { retryMissing() }
    }

    private func busReleased(_ id: UInt64) {
        guard !sleeping, !stopping else { return }
        for link in links.values where link.detection.retry && link.candidate.bus?.id == id {
            invalid.insert(link.id)
        }
        schedule()
    }

    private func subscribe() -> Bool {
        var complete = true
        for link in links.values {
            let id = link.id
            let watching = DisplayServices.observe(id, .availability) { [weak self, weak link] in
                guard let link else { return }
                if (DisplayServices.nativeLevel(id) != nil) != (link.candidate.native != nil) {
                    self?.availabilityChanged(id)
                } else {
                    // Some providers notify before the property update is visible.
                    self?.schedule()
                }
            }
            if !watching { complete = false }
            if link.candidate.native != nil,
               !DisplayServices.observe(id, .brightness, change: { [weak self] in self?.nativeChanged(id) }) {
                complete = false
            }
        }
        return complete
    }

    private func availabilityChanged(_ id: UInt32) {
        guard !sleeping, !stopping, let link = links[id] else { return }
        // Stop immediately or a newly attached native receiver can handle the same key twice.
        transitioning = true
        row.stop(reuse: true)
        link.light?.suspend()
        invalid.insert(id)
        schedule()
    }

    private func configureKeys() {
        // On native desks the system owns both keys and HUD. Its notification is the gesture.
        guard !links.isEmpty else { return }
        let media = !links.values.contains { $0.candidate.native != nil }
        row.start(links: links, shared: media)
        keys.start(shortcuts: preferences.shortcuts != false, media: media)
    }

    private func retryMissing() {
        guard !retriedMissing else { return }
        retriedMissing = true
        let retryAt = ContinuousClock.now.advanced(by: .seconds(2))
        retry(at: min(retryAt, waking?.deadline ?? retryAt))
    }

    private func retry(at deadline: ContinuousClock.Instant) {
        retryTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            if !Task.isCancelled { self?.schedule() }
        }
    }

    private func recover(_ id: UInt32) {
        guard !stopping, !sleeping, !recovery.disabled(id) else { return }
        recovery.failed(id)
        invalid.insert(id)
        schedule()
    }

    private func nativeChanged(_ id: UInt32) {
        guard accepting, let value = DisplayServices.level(id), let link = links[id],
              let level = link.receiveNative(value) else { return }
        if row.isNativeAdjustment(id) { adjustOne(link, to: level, native: true) }
        else { adjust(level, source: id) }
    }

    private enum Drag { case banner, row }

    private func adjustOne(_ link: Link, to level: Double, fromRow: Bool = false, native: Bool = false) {
        endCalibration(source: native ? link.id : nil)
        guard !link.detection.occupied, let previous = desk?.select(level, for: link.key) else {
            if native { link.followNativeDimming() }
            return
        }
        send(level, to: link, source: native ? link.id : nil, increasing: level > previous)
        if desk?.partial == true {
            adjustedDuringWake = true
            if desk?.restored == true { waking?.select(level, for: link.key, from: previous) }
            else { waking?.invalidateScene() }
        }
        if desk?.primary == link.key { banner.refresh(level) }
        if !fromRow { row.refresh(changed: link.id) }
        markDirty()
    }

    private func adjust(_ value: Double, source: UInt32? = nil, show: Bool = false, drag: Drag? = nil) {
        guard value.isFinite else { return }
        endCalibration(source: source)
        let previous = master
        let split = desk?.isSplit == true ? desk : nil
        guard let changed = desk?.select(value) else { return }
        let level = master
        // Start DDC before launching a cold HUD. Repeats at a limit still refresh the HUD.
        defer {
            if show { banner.show(level) }
            else if drag != .banner { banner.refresh(level) }
            if drag != .row { row.refresh() }
        }
        guard changed else {
            if let source { links[source]?.followNativeDimming() }
            return
        }
        if desk?.partial == true {
            adjustedDuringWake = true
            if desk?.restored == true { waking?.select(level, from: previous) }
            else { waking?.invalidateScene() }
        }
        for link in links.values {
            // Down from a raised main panel can still bring a lower peer up.
            let increasing = value > (split?.level(for: link.key) ?? previous)
            if send(level, to: link, source: source, increasing: increasing) { waking?.sent(to: link.key) }
        }
        markDirty()
    }

    @discardableResult
    private func send(_ level: Double, to link: Link, source: UInt32?, increasing: Bool) -> Bool {
        if link.detection.occupied || (invalid.contains(link.id) && link.light?.isClosed == true) {
            waitingAdjustments[link.id] = increasing
            return false
        }
        link.apply(level, source: source, increasing: increasing)
        return true
    }

    private func markDirty() {
        let deadline = DispatchTime.now() + .milliseconds(500)
        if settleAt == nil { saveTimer.schedule(deadline: deadline, leeway: .milliseconds(100)) }
        settleAt = deadline
    }

    private func persist() {
        let pending = settleAt != nil
        settleAt = nil
        guard pending, let desk, let id = desk.persistentID else {
            if unsavedLevels { flushLevels() }
            return
        }
        var dimming: [String: DimmingHandoff] = [:]
        for link in links.values { dimming[link.key] = link.gamma.handoff }
        saveState(desk.state(at: master, dimming: dimming), for: id)
    }

    private func saveState(_ state: DeskState, for id: String) {
        guard unsavedLevels || levels[id] != state else { return }
        levels[id] = state
        flushLevels()
    }

    private func flushLevels() {
        do {
            try storage.save(levels, as: "levels.json")
            unsavedLevels = false
        } catch {
            // A sleeping write-only display cannot cap a stale saved level.
            unsavedLevels = true
            log(error.localizedDescription)
        }
    }

    private func endCalibration(source: UInt32? = nil) {
        guard let calibration else { return }
        self.calibration = nil
        calibration.close(source: source)
    }

    private func calibrate(_ args: [String], desk: Desk) async throws -> String {
        if args.count == 3, args[1] == "open", let pid = pid_t(args[2]) {
            guard calibration == nil else { throw BridgeError("Another calibration is open.") }
            guard scanTask == nil, invalid.isEmpty else { throw BridgeError("Wait for display discovery to finish.") }
            let session = try CalibrationSession(pid: pid, desk: desk, links: links, preferences: preferences) { [weak self] token in
                if self?.calibration?.sheet.token == token { self?.endCalibration() }
            }
            let reply = try JSONEncoder().encode(session.sheet)
            calibration = session
            return String(decoding: reply, as: UTF8.self)
        }
        guard args.count >= 3, let session = calibration, session.sheet.token == args[1] else {
            throw BridgeError("Calibration ended because the desk or brightness changed. Reopen to try again.")
        }
        switch args[2] {
        case "preview": try await session.compare(args.dropFirst(3))
        case "pause": session.restore()
        case "cancel": endCalibration()
        case "save":
            let message = try session.commit(args.dropFirst(3), desk: desk, preferences: preferences, save: save)
            calibration = nil
            return message
        default: throw BridgeError("Unknown calibration action.")
        }
        return ""
    }

    func command(_ args: [String]) async throws -> String {
        if args == ["hud"] && (accepting || scanTask != nil) && !sleeping {
            showControls()
            return accepting ? percent(master) : "Opening after discovery"
        }
        if args == ["status"] {
            guard accepting, let desk else {
                return sleeping ? "Suspended" : (scanTask != nil ? "Discovering displays" : "No active external display")
            }
            var backend = keys.status
            for link in links.values {
                if link.candidate.native != nil && !DisplayServices.observing(link.id, .brightness) {
                    backend += "; display \(link.id) native changes not synchronized"
                }
                if !DisplayServices.observing(link.id, .availability) {
                    backend += "; display \(link.id) needs rescan on USB controller changes"
                }
            }
            let note = desk.partial ? " (other displays not ready; desk recall and saving paused)" : ""
            let split = desk.isSplit ? " · individual" : ""
            var status = "Master \(percent(master))\(split) · keys: \(backend)\nDesk \(desk.id)\(note)"
            var ordered = Array(links.values)
            ordered.sortDisplays { $0.id < $1.id }
            for link in ordered {
                let level = desk.level(for: link.key)
                status += "\n\(link.status(at: level)) · \(percent(level))"
                if link.key == desk.primary { status += " · main" }
            }
            return status
        }
        if args == ["rescan"] && !sleeping { schedule(wake: true); return "Rescanning" }
        guard accepting, let desk else { throw BridgeError("No ready external display. Check status.") }
        if args.first == "calibration" { return try await calibrate(args, desk: desk) }
        switch args {
        case ["inline"], ["inline", "status"]:
            return row.status(instructions: args.count == 1)
        case ["access"]:
            let granted = Keys.requestAccess()
            configureKeys()
            return granted ? keys.status : "Enable LumaBridge in Privacy & Security → Input Monitoring, then restart it."
        case _ where args.count == 3 && args[0] == "set":
            guard let id = UInt32(args[1]), let link = links[id], !link.detection.occupied else {
                throw BridgeError("Display not ready. Check status for the current display numbers.")
            }
            let value = try Self.amount(args[2], signed: false)
            adjustOne(link, to: value)
            return percent(value)
        case _ where args.count == 2 && (args[0] == "set" || args[0] == "step"):
            let absolute = args[0] == "set"
            let amount = try Self.amount(args[1], signed: !absolute)
            adjust(absolute ? amount : master + amount, show: !absolute)
        case ["shortcuts", "on"], ["shortcuts", "off"]:
            var next = preferences
            next.shortcuts = args[1] == "on"
            try save(next)
            configureKeys()
            return keys.status
        default:
            guard args.count >= 3, let id = UInt32(args[1]), let link = links[id] else { throw BridgeError(Application.usage) }
            guard calibration == nil else { throw BridgeError("Finish calibration before changing display settings.") }
            var next = preferences
            switch args[0] {
            case "curve":
                let values = args.dropFirst(3)
                let curve = values.elementsEqual(["reset"]) ? nil : try Curves.parse(values)
                let calibration = Curves.calibrationKey(link.key, link.probe.backend)
                switch args[2] {
                case "desk":
                    guard let id = desk.persistentID else { throw BridgeError("Wait for all displays or calibrate this monitor instead.") }
                    next.desks[id, default: [:]][calibration] = curve
                case "monitor": next.displays[calibration] = curve
                default: throw BridgeError(Application.usage)
                }
                try save(next)
                link.curve = desk.curve(for: link.key, probe: link.probe, preferences: next)
                let level = desk.level(for: link.key)
                link.apply(level)
                return link.status(at: level)
            case "route":
                guard link.candidate.native == nil else { throw BridgeError("This display already has macOS brightness.") }
                next.writeOnly.remove(link.key)
                next.baselines?[link.key] = nil
                link.candidate.clearSoftware(in: &next)
                switch (args[2], args.count) {
                case ("auto", 3): break
                case ("software", 3):
                    if next.software == nil { next.software = [] }
                    next.software?.insert(link.key)
                case ("write-only", 4):
                    guard link.candidate.bus != nil else { throw BridgeError("No unique DDC bus for this display.") }
                    let baseline = try Self.amount(args[3], signed: false)
                    next.writeOnly.insert(link.key)
                    if next.baselines == nil { next.baselines = [:] }
                    next.baselines?[link.key] = baseline
                default: throw BridgeError(Application.usage)
                }
                // Keep the pending control update if either save fails.
                let updated = Desk.excluding(link.key, from: levels)
                try storage.save(updated, as: "levels.json")
                levels = updated
                unsavedLevels = false
                waking?.invalidateScene()
                try save(next)
                settleAt = nil
                transitioning = true
                link.light?.suspend()
                invalid.insert(id)
                recovery.reset(id)
                schedule()
                return "Reprobing \(link.candidate.name)"
            default: throw BridgeError(Application.usage)
            }
        }
        return percent(master)
    }

    private func save(_ next: Curves) throws {
        try storage.save(next, as: "curves.json")
        preferences = next
    }

    static func amount(_ input: String, signed: Bool) throws -> Double {
        guard let value = Double(input), ((signed ? -100.0 : 0.0)...100).contains(value) else {
            throw BridgeError("Expected a percentage in \(signed ? "-100" : "0")...100.")
        }
        return value / 100
    }
}
