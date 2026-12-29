import AppKit
import Security

struct PublishError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

struct Signature {
    let code: SecStaticCode
    let requirement: SecRequirement
    let adHoc: Bool

    init(_ url: URL, identifier: String) throws {
        var item: SecStaticCode?
        var rule: SecRequirement?
        var info: CFDictionary?
        let checks = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &item) == errSecSuccess, let item,
              SecStaticCodeCheckValidity(item, checks, nil) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(item, [], &rule) == errSecSuccess, let rule,
              SecCodeCopySigningInformation(item, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any],
              fields[kSecCodeInfoIdentifier as String] as? String == identifier,
              let flags = fields[kSecCodeInfoFlags as String] as? UInt32 else {
            throw PublishError("Cannot verify the LumaBridge signature at \(url.path).")
        }
        code = item
        requirement = rule
        adHoc = SecCodeSignatureFlags(rawValue: flags).contains(.adhoc)
    }

    func accepts(_ other: Signature) -> Bool {
        SecStaticCodeCheckValidity(other.code, [], requirement) == errSecSuccess
    }
}

func publish(_ staged: URL, to destination: URL, identifier: String) throws {
    let files = FileManager.default
    let parent = destination.deletingLastPathComponent()
    try files.createDirectory(at: parent, withIntermediateDirectories: true)
    // Verify a private sibling on the destination volume, then swap atomically.
    let copy = parent.appendingPathComponent(".LumaBridge-\(UUID().uuidString).app")
    defer { if files.fileExists(atPath: copy.path) { try? files.removeItem(at: copy) } }
    try files.copyItem(at: staged, to: copy)
    let candidate = try Signature(copy, identifier: identifier)
    let replacing = files.fileExists(atPath: destination.path)
    if replacing {
        let previous = try Signature(destination, identifier: identifier)
        // Ad-hoc requirements change with every build. Never downgrade a stable identity.
        if !previous.adHoc && (candidate.adHoc || !previous.accepts(candidate) || !candidate.accepts(previous)) {
            throw PublishError("Signing identity changed. Keeping the previous app. Select the original CODE_SIGN_IDENTITY.")
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        if running.contains(where: { $0.bundleURL?.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path }) {
            throw PublishError("Quit the running copy of LumaBridge at \(destination.path) before replacing it.")
        }
    }
    let mode = replacing ? RENAME_SWAP : RENAME_EXCL
    guard renamex_np(copy.path, destination.path, UInt32(mode)) == 0 else {
        throw PublishError("Cannot publish app: \(String(cString: strerror(errno))).")
    }
}

do {
    let args = CommandLine.arguments
    guard args.count == 4 else { throw PublishError("Expected a staged app, destination and bundle identifier.") }
    try publish(URL(fileURLWithPath: args[1]), to: URL(fileURLWithPath: args[2]), identifier: args[3])
} catch {
    FileHandle.standardError.write(Data("LumaBridge: \(error)\n".utf8))
    exit(1)
}
