import Foundation
import Synchronization

struct Control {
    static var name: CFString { "\(AgentID.base).control.\(getuid())" as CFString }

    struct Reply: Codable {
        let success: Bool
        let text: String
    }

    private let port: CFMessagePort

    init() throws {
        guard let port = CFMessagePortCreateRemote(nil, Self.name) else {
            throw BridgeError("LumaBridge is not running. Start it with make start or LumaBridge run.")
        }
        self.port = port
    }

    func send(_ args: [String]) throws -> String {
        let data = try JSONEncoder().encode(args)
        var response: Unmanaged<CFData>?
        let rc = CFMessagePortSendRequest(port, 1, data as CFData, 1, 2, CFRunLoopMode.defaultMode.rawValue, &response)
        guard rc == kCFMessagePortSuccess, let bytes = response?.takeRetainedValue() else {
            throw BridgeError("No response from LumaBridge (\(rc)).")
        }
        let reply = try JSONDecoder().decode(Reply.self, from: bytes as Data)
        guard reply.success else { throw BridgeError(reply.text) }
        return reply.text
    }
}

@MainActor final class CommandPort {
    private var port: CFMessagePort?
    private let handle: @MainActor ([String]) async throws -> String

    init(handle: @escaping @MainActor ([String]) async throws -> String) throws {
        self.handle = handle
        var context = CFMessagePortContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        guard let port = CFMessagePortCreateLocal(nil, Control.name, dispatchCommand, &context, nil) else {
            throw BridgeError("Cannot bind LumaBridge's control port. Is another copy running?")
        }
        self.port = port
        // CFMessagePort requires synchronous replies. Only the serial IPC queue may wait.
        CFMessagePortSetDispatchQueue(port, DispatchQueue(label: "LumaBridge.commands"))
    }

    func stop() {
        if let port { CFMessagePortInvalidate(port) }
        port = nil
    }

    fileprivate func perform(_ args: [String]) async -> Control.Reply {
        do { return try await .init(success: true, text: handle(args)) }
        catch { return .init(success: false, text: error.localizedDescription) }
    }
}

private func dispatchCommand(_ port: CFMessagePort?, _ id: Int32, _ data: CFData?,
                             _ info: UnsafeMutableRawPointer?) -> Unmanaged<CFData>? {
    guard id == 1, let info, let data, CFDataGetLength(data) <= 4096 else { return nil }
    let server = Unmanaged<CommandPort>.fromOpaque(info).takeUnretainedValue()
    let reply: Control.Reply
    do {
        let args = try JSONDecoder().decode([String].self, from: data as Data)
        let done = DispatchSemaphore(value: 0)
        let result = Mutex<Control.Reply?>(nil)
        Task { @MainActor in
            let response = await server.perform(args)
            result.withLock { $0 = response }
            done.signal()
        }
        done.wait()
        reply = result.withLock { $0! }
    } catch { reply = .init(success: false, text: error.localizedDescription) }
    guard let bytes = try? JSONEncoder().encode(reply) else { return nil }
    return .passRetained(bytes as CFData)
}
