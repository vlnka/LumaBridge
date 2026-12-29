import Foundation

struct BridgeError: LocalizedError, CustomStringConvertible, Sendable {
    let description: String
    init(_ message: String) { description = message }
    var errorDescription: String? { description }
}

extension String {
    var utf8Data: Data {
        var text = self
        return text.withUTF8 { Data(buffer: $0) }
    }
}

func log(_ message: String) {
    FileHandle.standardError.write("LumaBridge: \(message)\n".utf8Data)
}

func systemSymbol<T>(_ name: String, _ type: T.Type) -> T? {
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
}

struct Storage: Sendable {
    let directory: URL
    static let local = Storage(directory: URL.applicationSupportDirectory.appending(path: "LumaBridge"))

    func load<T: Decodable>(_ name: String, default fallback: T) throws -> T {
        let url = directory.appending(path: name)
        do { return try JSONDecoder().decode(T.self, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return fallback }
    }

    func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    func save<T: Encodable>(_ value: T, as name: String) throws {
        try prepare()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: directory.appending(path: name), options: .atomic)
    }

    func lock() throws -> Int32 {
        try prepare()
        let fd = open(directory.appending(path: "session.lock").path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BridgeError("Could not open session lock.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw BridgeError("LumaBridge is already active. Use status to inspect it.")
        }
        return fd
    }
}

struct Curves: Codable, Sendable {
    var writeOnly: Set<String> = []
    var displays: [String: CalibrationCurve] = [:]
    var desks: [String: [String: CalibrationCurve]] = [:]
    var baselines: [String: Double]?
    var software: Set<String>?
    var shortcuts: Bool?

    static func calibrationKey(_ fingerprint: String, _ backend: DisplayBackendKind) -> String {
        backend.supportsHardware ? fingerprint : "software:" + fingerprint
    }

    func curve(for fingerprint: String, setup: String?) -> CalibrationCurve? {
        setup.flatMap { desks[$0]?[fingerprint] } ?? displays[fingerprint]
    }

    static func parse(_ values: some Collection<String>) throws -> CalibrationCurve {
        let invalid = BridgeError("Expected five nondecreasing output percentages in -85...100 for master 0,25,50,75,100.")
        guard values.count == 5 else { throw invalid }
        var points: [CurvePoint] = []
        points.reserveCapacity(5)
        var previous = -85.0
        for text in values {
            guard let value = Double(text), previous <= value, value <= 100 else { throw invalid }
            points.append(CurvePoint(x: Double(points.count) / 4, y: value / 100))
            previous = value
        }
        return CalibrationCurve(points: points)
    }
}
