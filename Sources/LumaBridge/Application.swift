import AppKit
import Foundation

@MainActor enum Access {
    private static let controllers = ["pro.betterdisplay.BetterDisplay", "me.guillaumeb.MonitorControl", "fyi.lunar.Lunar"]

    static func conflict(launched: NSRunningApplication? = nil) -> String? {
        func matches(_ app: NSRunningApplication) -> Bool { controllers.contains(app.bundleIdentifier ?? "") }
        let match = if let launched { matches(launched) ? launched : nil }
                    else { NSWorkspace.shared.runningApplications.first(where: matches) }
        guard let app = match else { return nil }
        return app.localizedName ?? "another display controller"
    }

    static func requireReady() throws {
        if let other = conflict() { throw BridgeError("Quit \(other) before starting LumaBridge.") }
    }
}

@MainActor private final class Agent: NSObject, NSApplicationDelegate {
    let bridge: Bridge
    private var commands: CommandPort?
    private var signals: [DispatchSourceSignal] = []
    private var terminating = false

    init(bridge: Bridge) { self.bridge = bridge }

    func start() throws {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(checkConflict(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        try Access.requireReady()
        commands = try CommandPort(handle: bridge.command)
        if let level = ControlLevel() { bridge.onSettledLevel = level.publish }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(show), name: AgentID.show, object: nil)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(sleeping), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(wake), name: name, object: nil)
        }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                if sig == SIGHUP { self?.wake() } else { self?.shutdown() }
            }
            source.resume()
            signals.append(source)
        }
        bridge.schedule(immediate: true)
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) { bridge.schedule() }
    @objc private func show() { bridge.showControls() }
    @objc private func sleeping() { bridge.sleep() }
    @objc private func wake() { bridge.schedule(wake: true) }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        bridge.showControls()
        return false
    }
    @objc private func checkConflict(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let other = Access.conflict(launched: app) { log("\(other) started; releasing displays"); shutdown() }
    }

    // AppKit’s termination loop would block asynchronous cleanup from a signal callback.
    private func shutdown(_ sender: NSApplication? = nil) {
        guard !terminating else { return }
        terminating = true
        commands?.stop()
        Task {
            await bridge.stop()
            if let sender { sender.reply(toApplicationShouldTerminate: true) }
            else { exit(0) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        shutdown(sender)
        return .terminateLater
    }
}

@main struct Application {
    static let usage = """
    LumaBridge doctor                         inspect displays without changing brightness
    LumaBridge run | stop                     start or stop this copy of the agent
    LumaBridge status | rescan | hud          inspect, rediscover, or open the Apple brightness banner
    LumaBridge inline [status]                explain or check optional Control Center slider access
    LumaBridge set PERCENT | step DELTA       synchronized absolute or relative adjustment
    LumaBridge set DISPLAY PERCENT            adjust just this monitor until the next shared adjustment
    LumaBridge calibrate                      match displays by eye and save curves for this desk
    LumaBridge access                         request Input Monitoring for additional media keys
    LumaBridge shortcuts on|off               Option+Up/Down (on by default), no permission required
    LumaBridge route DISPLAY auto|software
    LumaBridge route DISPLAY write-only PERCENT   confirm write-only DDC and its current raw brightness
    LumaBridge curve DISPLAY monitor|desk Y0 Y25 Y50 Y75 Y100
    LumaBridge curve DISPLAY monitor|desk reset
    DISPLAY is the number from status. Five nondecreasing outputs (-85...100) correspond to
    master 0,25,50,75,100. Negative outputs dim below hardware minimum. Desk overrides monitor.
    """

    @MainActor static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            switch args {
            case ["help"], ["--help"], ["-h"]: print(usage)
            case ["calibrate"]: print(try CalibrationEditor.run())
            case ["stop"]: try stopThisCopy()
            case ["doctor"]:
                Task {
                    do { try await doctor(); exit(0) }
                    catch { log(error.localizedDescription); exit(1) }
                }
                CFRunLoopRun()
            case [], ["run"]:
                if args.isEmpty, let reply = try? Control().send(["hud"]) { print(reply); return }
                try run(show: args.isEmpty)
            default: print(try Control().send(args))
            }
        } catch { log(error.localizedDescription); exit(1) }
    }

    @MainActor private static func run(show: Bool) throws {
        let fd = try Storage.local.lock()
        defer { close(fd) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let agent = try Agent(bridge: Bridge(storage: .local))
        app.delegate = agent
        try agent.start()
        if show { agent.bridge.showControls() }
        withExtendedLifetime(agent) { app.run() }
    }

    private static func stopThisCopy() throws {
        guard let current = AgentID.executable else { throw BridgeError("Cannot locate this copy of LumaBridge.") }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: AgentID.base)
        where app.processIdentifier != getpid() && app.executableURL?.resolvingSymlinksInPath() == current {
            let exited = DispatchSemaphore(value: 0)
            let source = DispatchSource.makeProcessSource(identifier: app.processIdentifier, eventMask: .exit, queue: .global())
            source.setEventHandler { exited.signal() }
            source.activate()
            defer { source.cancel() }
            if kill(app.processIdentifier, SIGTERM) == -1 && errno == ESRCH { continue }
            guard exited.wait(timeout: .now() + 10) == .success else {
                throw BridgeError("Timed out waiting for brightness cleanup; leaving this copy installed.")
            }
        }
    }

    @MainActor private static func doctor() async throws {
        if let reply = try? Control().send(["status"]) { print(reply); return }
        try Access.requireReady()
        let fd = try Storage.local.lock()
        defer { close(fd) }
        let prefs = try Storage.local.load("curves.json", default: Curves())
        let devices = try await Candidate.scan().devices
        if devices.isEmpty { print("No active external display."); return }
        let io = LuminanceIO<Port>()
        let probes = devices.map { device in Task { await device.detect(prefs, using: io) } }
        for (device, probe) in zip(devices, probes) {
            let result = await probe.value
            let readback = result.probe.hardware.map { " " + percent($0) } ?? ""
            print("\(device.display) \(device.name): \(result.probe.backend.displayLabel)\(readback), native slider \(device.native != nil), \(device.key) \(result.detail)")
        }
    }
}
