import Darwin
import Foundation
import notify
import WidgetKit

enum AgentID {
    #if LUMA_WIDGET
    static let base = String(Bundle.main.bundleIdentifier!.dropLast(".Control".count))
    #else
    static let executable = Bundle.main.executableURL?.resolvingSymlinksInPath()

    static let base: String = {
        if let id = Bundle.main.bundleIdentifier { return id }
        // Through the CLI symlink, Bundle.main describes the link's directory.
        let root = executable?.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.flatMap { Bundle(url: $0) }?.bundleIdentifier ?? "org.lumabridge.app"
    }()
    #endif

    static let show = Notification.Name(base + ".show")
}

// The sandboxed widget reads 1…101 as 0…100%. Zero means unavailable.
final class ControlLevel {
    static let kind = AgentID.base + ".brightness"
    private static let key = "user.uid.\(getuid()).\(kind)"
    private let token: Int32
    private var last: UInt64?

    init?() {
        var handle: Int32 = 0
        guard notify_register_check(Self.key, &handle) == NOTIFY_STATUS_OK else { return nil }
        token = handle
    }

    deinit { notify_cancel(token) }

    func read() -> Int? {
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == NOTIFY_STATUS_OK, (1...101).contains(state) else { return nil }
        return Int(state) - 1
    }

    func publish(_ level: Double?) {
        let state = level.map { UInt64(($0 * 100).rounded()) + 1 } ?? 0
        guard state != last, notify_set_state(token, state) == NOTIFY_STATUS_OK else { return }
        last = state
        ControlCenter.shared.reloadControls(ofKind: Self.kind)
    }
}
