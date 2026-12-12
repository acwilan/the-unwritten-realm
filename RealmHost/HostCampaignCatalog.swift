import Darwin
import Foundation

/// The lock file is stable even when the corresponding definition file is replaced or deleted.
final class HostCampaignDefinitionLock: Sendable {
    private let descriptor: Int32

    init(file: URL, id: String, exclusive: Bool) throws {
        let fd = open(file.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw CoopRuntimeError("Expected a regular lock file at \(file.path).")
        }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK {
                let action = exclusive ? "Stop sessions using this campaign and retry after any other catalog operation finishes."
                                       : "A catalog operation is changing this campaign. Retry when it finishes."
                throw HostFailure.conflict("Campaign '\(id)' is locked. \(action)")
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        descriptor = fd
    }

    func unlock() { _ = flock(descriptor, LOCK_UN) }

    deinit { close(descriptor) }
}

struct HostCampaignCatalog {
    let directory: URL

    private var definitions: URL { directory.appending(path: "campaigns", directoryHint: .isDirectory) }

    func lockForHosting(_ id: String) throws -> HostCampaignDefinitionLock? {
        if id == CoopStarterCampaign.definitionID { return nil }
        return try lock(id, exclusive: false)
    }

    func load(_ id: String) throws -> CoopCampaignDefinition {
        if id == CoopStarterCampaign.definitionID { return try CoopStarterCampaign.bundledDefinition.get() }
        let file = try definitionFile(id)
        guard try exists(file, type: S_IFREG) else { throw unknown(id) }
        return try read(file, expectedID: id)
    }

    func list(onError: (String) -> Void) throws -> [CoopCampaignDefinition] {
        var result = [try CoopStarterCampaign.bundledDefinition.get()]
        guard try exists(definitions, type: S_IFDIR) else { return result }
        for file in try FileManager.default.contentsOfDirectory(at: definitions, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = file.deletingPathExtension().lastPathComponent
            do {
                try validateCustomID(id)
                guard try exists(file, type: S_IFREG) else { continue }
                result.append(try read(file, expectedID: id))
            } catch {
                onError("\(file.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return result.sorted { $0.id < $1.id }
    }

    @discardableResult
    func upsert(from source: URL) throws -> String {
        guard try exists(source, type: S_IFREG) else {
            throw CoopRuntimeError("Campaign file was not found at \(source.path).")
        }
        return try upsert(data: Data(contentsOf: source), source: source)
    }

    func upsert(data: Data, expectedID: String? = nil, source: URL = URL(fileURLWithPath: "campaign.json")) throws -> String {
        let definition: CoopCampaignDefinition
        do {
            definition = try CoopCampaignDefinition.read(source, data: data)
        } catch {
            guard expectedID != nil else { throw error }
            throw HostFailure.invalid("Invalid campaign definition.")
        }
        if let expectedID, expectedID != definition.id {
            throw HostFailure.invalid("The definition ID must match the URL.")
        }
        let lock = try lock(definition.id, exclusive: true)
        defer { withExtendedLifetime(lock) {} }
        let target = try definitionFile(definition.id, createDirectory: true)
        _ = try exists(target, type: S_IFREG)
        try data.write(to: target, options: .atomic)
        return definition.id
    }

    func delete(_ id: String) throws {
        let lock = try lock(id, exclusive: true)
        defer { withExtendedLifetime(lock) {} }
        let file = try definitionFile(id)
        guard try exists(file, type: S_IFREG) else { throw unknown(id) }
        try FileManager.default.removeItem(at: file)
    }

    private func read(_ file: URL, expectedID: String) throws -> CoopCampaignDefinition {
        let definition = try CoopCampaignDefinition.read(file)
        guard definition.id == expectedID else {
            throw CoopRuntimeError("\(file.path): id '\(definition.id)' must match filename '\(expectedID).json'.")
        }
        return definition
    }

    private func lock(_ id: String, exclusive: Bool) throws -> HostCampaignDefinitionLock {
        try validateCustomID(id)
        let locks = directory.appending(path: ".campaign-locks", directoryHint: .isDirectory)
        try ensureDirectory(locks)
        return try HostCampaignDefinitionLock(file: locks.appending(path: "\(id).lock"), id: id, exclusive: exclusive)
    }

    private func definitionFile(_ id: String, createDirectory: Bool = false) throws -> URL {
        try validateCustomID(id)
        if createDirectory {
            try ensureDirectory(definitions)
        } else {
            _ = try exists(definitions, type: S_IFDIR)
        }
        return definitions.appending(path: "\(id).json")
    }

    private func ensureDirectory(_ url: URL) throws {
        if try exists(url, type: S_IFDIR) { return }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        _ = try exists(url, type: S_IFDIR)
    }

    private func exists(_ url: URL, type: mode_t) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw CoopRuntimeError("Cannot inspect \(url.path): \(String(cString: strerror(errno))).")
        }
        guard info.st_mode & S_IFMT == type else {
            throw CoopRuntimeError("Unexpected file type at \(url.path). Symbolic links are unsupported.")
        }
        return true
    }

    private func validateCustomID(_ id: String) throws {
        guard CoopCampaignDefinition.isValidID(id) else { throw HostFailure.invalid("Invalid campaign ID '\(id)'.") }
        guard id != CoopStarterCampaign.definitionID else { throw HostFailure.conflict("The bundled campaign '\(id)' is protected.") }
    }

    private func unknown(_ id: String) -> HostFailure {
        HostFailure.missing("Unknown campaign '\(id)'. See realm-host campaigns list.")
    }
}
