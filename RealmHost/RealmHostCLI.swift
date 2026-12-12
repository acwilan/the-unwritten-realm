import Darwin
import Foundation

enum HostProvider: String {
    case foundationModels = "foundation-models"
    case deterministic

    static func select(_ requested: Self, fallback: Bool, availability: FoundationModelAvailability) throws -> Self {
        if requested == .deterministic { return .deterministic }
        switch availability {
        case .available: return .foundationModels
        case .unavailable(let reason):
            if fallback { return .deterministic }
            throw CoopRuntimeError("Foundation Models unavailable: \(reason) Use --provider deterministic or --fallback deterministic to opt in to deterministic hosting.")
        }
    }
}

private struct HostOptions {
    let command: String
    let campaignAction: String?
    var values: [String: String] = [:]
    var flags: Set<String> = []

    init(_ arguments: [String]) throws {
        var input = arguments[...]
        command = input.popFirst() ?? "--help"
        campaignAction = command == "campaigns" ? input.popFirst() : nil
        if command == "campaigns", !["list", "upsert", "delete"].contains(campaignAction ?? "") {
            throw CoopRuntimeError("Expected campaigns list, upsert, or delete.")
        }
        let common = Set(["--data-dir"])
        let hosting = Set(["--provider", "--fallback", "--verbosity", "--jsonl"])
        let switches = Set(["--auto-approve", "--non-interactive", "--log-content"])
        let allowed: Set<String>
        switch command {
        case "start":
            allowed = common.union(hosting).union(["--campaign", "--name", "--language", "--difficulty", "--max-players"])
        case "resume": allowed = common.union(hosting).union(["--save"])
        case "campaigns":
            switch campaignAction {
            case "upsert": allowed = common.union(["--file"])
            case "delete": allowed = common.union(["--campaign"])
            default: allowed = common
            }
        case "doctor": allowed = common
        case "help", "--help", "-h": allowed = []
        default: throw CoopRuntimeError("Unknown command \(command). See realm-host --help.")
        }
        while let option = input.popFirst() {
            if switches.contains(option), command == "start" || command == "resume" {
                guard flags.insert(option).inserted else { throw CoopRuntimeError("Repeated option \(option).") }
            } else {
                guard allowed.contains(option), values[option] == nil, let value = input.popFirst(), !value.hasPrefix("--") else {
                    throw CoopRuntimeError("Unknown, repeated, or incomplete option \(option).")
                }
                values[option] = value
            }
        }
        if flags.contains("--non-interactive"), !flags.contains("--auto-approve") {
            throw CoopRuntimeError("--non-interactive requires --auto-approve for player admission.")
        }
    }

    var directory: URL {
        if let path = values["--data-dir"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "The Unwritten Realm/Dedicated Host", directoryHint: .isDirectory)
    }

    func provider() throws -> HostProvider {
        guard let provider = HostProvider(rawValue: values["--provider"] ?? "foundation-models") else {
            throw CoopRuntimeError("Use --provider foundation-models or --provider deterministic.")
        }
        let fallback = values["--fallback"]
        guard fallback == nil || fallback == "deterministic" else {
            throw CoopRuntimeError("The supported fallback is --fallback deterministic.")
        }
        return try HostProvider.select(provider, fallback: fallback != nil, availability: provider == .deterministic ? .available : FoundationModelStatus.current)
    }
}

private struct HostSaveSettings: Codable {
    let name: String
    let maxPlayers: Int
    let definitionID: String?
}

private final class SaveLock {
    private let descriptor: Int32

    init(directory: URL) throws {
        let fd = open(directory.appending(path: ".host-lock").path, O_WRONLY | O_CREAT, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw CoopRuntimeError("Unable to lock this campaign. Check whether another host is using the save.")
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}

private final class HostLog: @unchecked Sendable {
    enum Verbosity: String { case quiet, normal, verbose }
    private let lock = NSLock()
    private let verbosity: Verbosity
    private let file: FileHandle?
    private let content: Bool

    init(options: HostOptions) throws {
        guard let verbosity = Verbosity(rawValue: options.values["--verbosity"] ?? "normal") else {
            throw CoopRuntimeError("Use --verbosity quiet, normal, or verbose.")
        }
        self.verbosity = verbosity
        content = options.flags.contains("--log-content")
        if let path = options.values["--jsonl"] {
            let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else { file = nil }
    }

    func emit(_ kind: String, _ message: String? = nil, campaign: UUID, session: UUID, turn: UUID? = nil, duration: Double? = nil, detail: Bool = false) {
        lock.withLock {
            let allowed = !detail || content
            let clean = allowed ? message.map { text in
                String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            } : nil
            var row: [String: Any] = ["timestamp": Date().ISO8601Format(), "event": kind, "campaign": campaign.uuidString, "session": session.uuidString]
            row["turn"] = turn?.uuidString
            row["durationSeconds"] = duration
            row["message"] = clean
            if let file, var bytes = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) {
                bytes.append(10)
                do { try file.write(contentsOf: bytes) }
                catch { writeError("JSONL logging failed: \(error.localizedDescription)") }
            }
            if (verbosity != .quiet || kind == "ERROR") && (verbosity == .verbose || turn == nil || kind == "committed" || kind.hasSuffix("Failed")) && allowed {
                let line = "[\(kind)] \(clean ?? turn?.uuidString ?? "")\n"
                try? FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
            }
        }
    }
}

private func writeError(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
}

private enum HostInput: Sendable { case command(String), stop, failed(String) }

#if !REALM_HOST_TESTS
@main
#endif
struct RealmHostCLI {
    static func main() async {
        do {
            let options = try HostOptions(Array(CommandLine.arguments.dropFirst()))
            switch options.command {
            case "doctor": try await doctor(options)
            case "campaigns": try manageCampaigns(options)
            case "start", "resume": try await host(options)
            default: print(usage)
            }
        } catch {
            writeError("realm-host: \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func doctor(_ options: HostOptions) async throws {
        print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        switch FoundationModelStatus.current {
        case .available: print("Foundation Models: available")
        case .unavailable(let reason): print("Foundation Models: unavailable. \(reason)")
        }
        let transport = MultipeerGameTransport(displayName: "Realm Host Doctor")
        print("Transport: Multipeer Connectivity initialized")
        let errorReader = Task<String?, Never> {
            for await event in transport.events {
                if case .failed(let message) = event { return message }
            }
            return nil as String?
        }
        try await transport.startHosting()
        try await Task.sleep(for: .milliseconds(350))
        await transport.disconnect()
        if let error = await errorReader.value { print("Advertising probe: failed. \(error)") }
        else { print("Advertising probe: no startup error observed. Verify discovery from a physical client.") }
        do {
            try FileManager.default.createDirectory(at: options.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let probe = options.directory.appending(path: ".doctor-\(UUID())")
            try Data().write(to: probe, options: .withoutOverwriting)
            try FileManager.default.removeItem(at: probe)
            print("Persistence: writable at \(options.directory.path)")
        } catch {
            print("Persistence: unavailable at \(options.directory.path). \(error.localizedDescription)")
        }
        try printDefinitions(HostCampaignCatalog(directory: options.directory))
    }

    private static func printDefinitions(_ catalog: HostCampaignCatalog) throws {
        print("Campaign definitions")
        for definition in try catalog.list(onError: { writeError("realm-host: \($0)") }) {
            print("  \(definition.id)  \(definition.title)")
        }
    }

    private static func manageCampaigns(_ options: HostOptions) throws {
        let catalog = HostCampaignCatalog(directory: options.directory)
        switch options.campaignAction {
        case "upsert":
            guard let path = options.values["--file"] else {
                throw CoopRuntimeError("Specify a campaign JSON file with --file.")
            }
            let id = try catalog.upsert(from: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
            print("Installed campaign \(id).")
        case "delete":
            guard let id = options.values["--campaign"] else {
                throw CoopRuntimeError("Specify a definition ID with --campaign.")
            }
            try catalog.delete(id)
            print("Deleted campaign \(id).")
        default:
            try list(options.directory, catalog: catalog)
        }
    }

    private static func list(_ directory: URL, catalog: HostCampaignCatalog) throws {
        try printDefinitions(catalog)
        print("Saved campaigns")
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let saves = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for save in saves.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard UUID(uuidString: save.lastPathComponent) != nil,
                  FileManager.default.fileExists(atPath: JSONCoopCampaignJournalStore(directory: save).snapshotURL.path) else { continue }
            let settings = try? JSONDecoder().decode(HostSaveSettings.self, from: Data(contentsOf: save.appending(path: "host.json")))
            print("  \(save.lastPathComponent)  \(settings?.name ?? CoopStarterCampaign.title)")
        }
    }

    private static func host(_ options: HostOptions) async throws {
        let provider = try options.provider()
        let log = try HostLog(options: options)
        let campaign: CoopCampaignState
        let store: JSONCoopCampaignJournalStore
        let settings: HostSaveSettings
        let history: [CommittedCoopEvent]
        let saveLock: SaveLock
        let definitionLock: HostCampaignDefinitionLock?
        let catalog = HostCampaignCatalog(directory: options.directory)
        if options.command == "resume" {
            guard let save = options.values["--save"].flatMap(UUID.init(uuidString:)) else {
                throw CoopRuntimeError("Specify a saved campaign UUID with --save.")
            }
            let directory = options.directory.appending(path: save.uuidString, directoryHint: .isDirectory)
            store = JSONCoopCampaignJournalStore(directory: directory)
            guard FileManager.default.fileExists(atPath: store.snapshotURL.path) else { throw CoopRuntimeError("Save \(save) was not found in \(options.directory.path).") }
            saveLock = try SaveLock(directory: directory)
            let settingsURL = directory.appending(path: "host.json")
            let savedSettings: HostSaveSettings?
            if FileManager.default.fileExists(atPath: settingsURL.path) {
                savedSettings = try JSONDecoder().decode(HostSaveSettings.self, from: Data(contentsOf: settingsURL))
            } else {
                savedSettings = nil
            }
            definitionLock = try catalog.lockForHosting(savedSettings?.definitionID ?? CoopStarterCampaign.definitionID)
            guard let loaded = try CoopHostCampaign.restore(from: store) else { throw CoopRuntimeError("The campaign save is missing.") }
            guard loaded.state.campaignID == save else { throw CoopRuntimeError("Save ID does not match its campaign.") }
            campaign = loaded.state
            history = loaded.events
            settings = savedSettings ?? HostSaveSettings(
                name: CoopStarterCampaign.title, maxPlayers: campaign.party.characters.count, definitionID: nil)
        } else {
            let id = options.values["--campaign"] ?? CoopStarterCampaign.definitionID
            definitionLock = try catalog.lockForHosting(id)
            let definition = try catalog.load(id)
            let rosterSize = definition.characters.count
            guard let difficulty = CampaignDifficulty(rawValue: options.values["--difficulty"] ?? "easy"),
                  let language = AppLanguage(rawValue: options.values["--language"] ?? "en") else {
                throw CoopRuntimeError("Use difficulty easy or difficult and language en/es/pt/fr/de/it.")
            }
            guard let capacity = Int(options.values["--max-players"] ?? String(rosterSize)),
                  (1...rosterSize).contains(capacity) else {
                throw CoopRuntimeError("Use --max-players between 1 and \(rosterSize) for campaign '\(id)'.")
            }
            let name = options.values["--name"] ?? definition.title(in: language)
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw CoopRuntimeError("Enter a nonempty campaign name without control characters.")
            }
            settings = HostSaveSettings(name: name, maxPlayers: capacity, definitionID: id)
            let created = CoopHostCampaign(state: definition.make(difficulty: difficulty, language: language),
                                           events: [definition.openingEvent(in: language)])
            campaign = created.state
            let directory = options.directory.appending(path: campaign.campaignID.uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: options.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            saveLock = try SaveLock(directory: directory)
            store = JSONCoopCampaignJournalStore(directory: directory)
            history = created.events
            try JSONEncoder().encode(settings).write(to: directory.appending(path: "host.json"), options: .withoutOverwriting)
            try created.initialize(store: store)
        }
        defer { withExtendedLifetime((saveLock, definitionLock)) {} }

        let session = UUID()
        let interpreter: any CoopIntentInterpreting
        let narrator: any CoopOutcomeNarrating
        switch provider {
        case .foundationModels:
            let ai = FoundationModelsAIProvider()
            let primary = AIProviderCoopInterpreter(provider: ai)
            if options.values["--fallback"] != nil {
                interpreter = FallbackCoopInterpreter(primary: primary, fallback: DeterministicCoopInterpreter()) { turn in
                    log.emit("primaryInterpretationFailed", "Using the deterministic interpreter", campaign: campaign.campaignID, session: session, turn: turn)
                }
            } else {
                interpreter = primary
            }
            narrator = AIProviderCoopNarrator(provider: ai)
        case .deterministic:
            interpreter = DeterministicCoopInterpreter()
            narrator = TemplateCoopNarrator()
        }

        let runtime = HostGameRuntime(state: campaign, interpreter: interpreter, narrator: narrator, initialEvents: history, store: store) { turn, kind, duration, message in
            log.emit(kind, message, campaign: campaign.campaignID, session: session, turn: turn, duration: duration,
                     detail: ["playerCommand", "interpreted", "narrated"].contains(kind))
        }
        var displayName = ""
        for character in settings.name {
            guard displayName.utf8.count + String(character).utf8.count <= 58 else { break }
            displayName.append(character)
        }
        displayName += " " + session.uuidString.prefix(4)
        let service = CoopHostService(sessionID: session, runtime: runtime, transport: MultipeerGameTransport(displayName: displayName),
                                      capacity: settings.maxPlayers, autoApprove: options.flags.contains("--auto-approve"))
        let (inputs, input) = AsyncStream<HostInput>.makeStream()
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { input.yield(.stop) }
            source.resume()
            return source
        }
        defer {
            signals.forEach { $0.cancel() }
            input.finish()
        }

        if !options.flags.contains("--non-interactive") {
            DispatchQueue.global(qos: .userInitiated).async {
                while let line = readLine() { input.yield(.command(line)) }
                input.yield(.stop)
            }
        }

        log.emit("INFO", "Campaign \(settings.name) [\(campaign.campaignID)] · \(campaign.language.displayName) · \(provider.rawValue)", campaign: campaign.campaignID, session: session)
        let events = Task {
            for await event in service.activities {
                switch event {
                case .changed(let message):
                    log.emit("HOST", message, campaign: campaign.campaignID, session: session)
                case .failed(let message):
                    log.emit("ERROR", message, campaign: campaign.campaignID, session: session)
                case .unavailable(let message):
                    input.yield(.failed(message))
                case .stopped:
                    log.emit("HOST", "Session stopped", campaign: campaign.campaignID, session: session)
                }
            }
        }
        do {
            try await service.startDiscovery()
            commands: for await item in inputs {
                switch item {
                case .stop: break commands
                case .failed(let reason): throw CoopRuntimeError(reason)
                case .command(let line):
                    do {
                        if try await administer(line, service: service) { break commands }
                    } catch { writeError(error.localizedDescription) }
                }
            }
            try await service.stop()
        } catch {
            try? await service.stop()
            await events.value
            throw error
        }
        await events.value
    }

    private static func administer(_ line: String, service: CoopHostService) async throws -> Bool {
        let words = line.split(whereSeparator: \.isWhitespace)
        guard let verb = words.first else { return false }
        switch (verb, words.count) {
        case ("stop", 1): return true
        case ("help", 1): print("help | status | players | approve <player-id> | reject <player-id> | kick <player-id> | save | stop")
        case ("status", 1):
            let status = await service.status()
            print("\(status.campaign.campaignID) revision \(status.campaign.revision) · \(status.connectedPlayers.count) connected · \(status.pending.count) pending · advertising \(status.advertising)")
        case ("players", 1):
            let status = await service.status()
            for request in status.pending { print("pending \(request.id)  \(request.name)") }
            for player in status.campaign.party.players.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
                print("\(status.connectedPlayers.contains(player.id) ? "connected" : "offline") \(player.id)  \(player.displayName)  \(player.characterID.flatMap { status.campaign.party.characters[$0]?.name } ?? "unassigned")")
            }
        case ("save", 1): try await service.save()
        case ("approve", 2), ("reject", 2), ("kick", 2):
            guard let id = UUID(uuidString: String(words[1])) else { throw CoopRuntimeError("Enter a player UUID from players.") }
            switch verb {
            case "approve": try await service.approve(id)
            case "reject": try await service.reject(id)
            default: try await service.kick(id)
            }
        default: throw CoopRuntimeError("Unknown administration command. Enter help.")
        }
        return false
    }

    private static let usage = """
    realm-host --help
    realm-host doctor [--data-dir PATH]
    realm-host campaigns list [--data-dir PATH]
    realm-host campaigns upsert --file PATH [--data-dir PATH]
    realm-host campaigns delete --campaign ID [--data-dir PATH]
    realm-host start [--campaign ID] [--name NAME]
                     [--language en|es|pt|fr|de|it] [--difficulty easy|difficult]
                     [--max-players COUNT] [HOST OPTIONS]
    realm-host resume --save CAMPAIGN-UUID [HOST OPTIONS]

    Host options:
      --provider foundation-models|deterministic   Default: foundation-models
      --fallback deterministic
      --auto-approve                                For trusted local networks
      --non-interactive                             Requires --auto-approve
      --data-dir PATH
      --verbosity quiet|normal|verbose
      --jsonl PATH
      --log-content                                 Include player text and model output
    """
}
