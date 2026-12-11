import CryptoKit
import Darwin
import Foundation
import Security

private struct PlayerOptions {
    let command: String
    var host: String?
    var name: String?
    var profile: String?
    var timeout: Duration
    var jsonl = false

    init(_ arguments: [String]) throws {
        command = arguments.first ?? "--help"
        timeout = command == "discover" ? .seconds(5) : .seconds(60)
        var args = arguments.dropFirst().makeIterator()
        var seen = Set<String>()
        while let option = args.next() {
            guard seen.insert(option).inserted else { throw CoopRuntimeError("Duplicate option \(option).") }
            if option == "--jsonl", command == "join" {
                jsonl = true
                continue
            }
            guard let value = args.next(), !value.isEmpty else { throw CoopRuntimeError("Missing value for \(option).") }
            switch (command, option) {
            case ("join", "--host"): host = value
            case ("join", "--name"): name = value
            case ("join", "--profile"): profile = value
            case ("join", "--timeout"), ("discover", "--timeout"):
                guard let seconds = Double(value), seconds.isFinite, (0.1...3600).contains(seconds) else {
                    throw CoopRuntimeError("Timeout must be between 0.1 and 3,600 seconds.")
                }
                timeout = .seconds(seconds)
            default: throw CoopRuntimeError("Unknown option \(option).")
            }
        }
    }
}

private final class PlayerIdentity {
    let id: UUID
    private let lease: Int32

    init(profile: String) throws {
        let digest = SHA256.hash(data: Data(profile.utf8)).map { String(format: "%02x", $0) }.joined()
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appending(path: "The Unwritten Realm/Player Profiles")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let path = directory.appending(path: digest + ".lock").path(percentEncoded: false)
        let handle = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard handle >= 0 else { throw CoopRuntimeError("Could not open the player profile lock.") }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            throw CoopRuntimeError("That profile is already in use or could not be locked. Use a different --profile.")
        }
        do {
            id = try CoopInstallationIdentity(service: "com.acwilan.TheUnwrittenRealm.realm-player." + digest).installationID
            lease = handle
        } catch {
            close(handle)
            throw CoopRuntimeError("Could not access the player identity in Keychain (\(error)). Unlock the login Keychain and try the same profile in interactive mode.")
        }
    }

    deinit { close(lease) }
}

@main
struct RealmPlayerCLI {
    @MainActor
    static func main() async {
        // Treat a closed stdout pipe as an I/O failure so normal shutdown can run.
        signal(SIGPIPE, SIG_IGN)
        do {
            let options = try PlayerOptions(Array(CommandLine.arguments.dropFirst()))
            switch options.command {
            case "doctor": try await doctor()
            case "discover":
                for name in try await discover(for: options.timeout) { print(name) }
            case "join":
                guard let host = options.host, let name = options.name else {
                    throw CoopRuntimeError("join requires --host NAME and --name NAME.")
                }
                // Unsandboxed command-line builds use the macOS login keychain.
                // Disable its authorization dialogs for subprocess clients.
                if options.jsonl, SecKeychainSetUserInteractionAllowed(false) != errSecSuccess {
                    throw CoopRuntimeError("Could not configure non-interactive Keychain access.")
                }
                let identity = try PlayerIdentity(profile: options.profile ?? name)
                let code = await play(host: host, name: name, identity: identity, options: options)
                exit(code)
            case "--help", "-h", "help": print(usage)
            default: throw CoopRuntimeError("Unknown command \(options.command). Run realm-player --help.")
            }
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("realm-player: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func doctor() async throws {
        print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        _ = try PlayerIdentity(profile: "realm-player-doctor")
        print("Player identity: Keychain available")
        _ = try await discover(for: .milliseconds(750))
        print("Multipeer Connectivity browser: no startup error observed")
    }

    @MainActor
    private static func discover(for duration: Duration) async throws -> [String] {
        let session = CoopRemoteSession(transport: makeTransport(), playerID: UUID(), displayName: "Realm Player")
        let probe = Task<String?, Never> {
            for await event in session.events {
                if case .failure(let reason) = event { return reason }
            }
            return nil
        }
        do {
            try await session.browse()
            try await Task.sleep(for: duration)
        } catch {
            await session.stop()
            throw error
        }
        let names = session.peers.values.sorted()
        await session.stop()
        if let reason = await probe.value { throw CoopRuntimeError(reason) }
        return names
    }

    @MainActor
    private static func play(host: String, name: String, identity: PlayerIdentity, options: PlayerOptions) async -> Int32 {
        let (input, inputWriter) = AsyncStream<String>.makeStream()
        let session = PlayerSession(host: host, name: name, playerID: identity.id, timeout: options.timeout,
                                    jsonl: options.jsonl, makeTransport: makeTransport) { data in
            do { try FileHandle.standardOutput.write(contentsOf: data) }
            catch { inputWriter.finish() }
        }
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                Task { await session.stop(reason: number == SIGINT ? "sigint" : "sigterm") }
            }
            source.resume()
            return source
        }
        DispatchQueue.global(qos: .userInitiated).async {
            while let line = readLine() {
                if case .terminated = inputWriter.yield(line) { break }
            }
            inputWriter.finish()
        }
        let reader = Task {
            for await line in input {
                guard !Task.isCancelled else { return }
                await session.input(line)
            }
            if !Task.isCancelled { await session.stop(reason: "eof") }
        }
        await session.connect()
        for await _ in session.finished {}
        reader.cancel()
        inputWriter.finish()
        signals.forEach { $0.cancel() }
        withExtendedLifetime(identity) {}
        return session.exitCode
    }

    private static func makeTransport() -> any CoopGameTransport {
        MultipeerGameTransport(displayName: "Realm Player \(UUID().uuidString.prefix(8))")
    }

    private static let usage = """
    realm-player doctor
    realm-player discover [--timeout SECONDS]
    realm-player join --host NAME --name NAME [--profile PROFILE] [--timeout SECONDS] [--jsonl]
    """
}
