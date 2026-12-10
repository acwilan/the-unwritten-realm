import Foundation

public struct CoopJournalRecord: Codable, Equatable, Sendable {
    public let event: CommittedCoopEvent
    public init(event: CommittedCoopEvent) { self.event = event }
}

public struct CoopSnapshotEnvelope: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let savedAt: Date
    public let state: CoopCampaignState
    public init(state: CoopCampaignState, savedAt: Date = Date()) { schemaVersion = CoopCampaignState.currentSchemaVersion; self.savedAt = savedAt; self.state = state }
}

public protocol CoopCampaignJournalStore: Sendable {
    func load() throws -> (state: CoopCampaignState, events: [CommittedCoopEvent])?
    func saveSnapshot(_ state: CoopCampaignState) throws
    func append(_ events: [CommittedCoopEvent]) throws
}

/// Snapshot and journal files are separate so replay and migration remain
/// explicit. The append operation replaces the journal atomically per batch and snapshots
/// are replaced atomically.
public struct JSONCoopCampaignJournalStore: CoopCampaignJournalStore {
    public let snapshotURL: URL
    public let journalURL: URL

    public init(directory: URL) {
        snapshotURL = directory.appendingPathComponent("campaign-snapshot-v1.json")
        journalURL = directory.appendingPathComponent("campaign-events-v1.jsonl")
    }

    public func load() throws -> (state: CoopCampaignState, events: [CommittedCoopEvent])? {
        guard let saved = try readSave() else { return nil }
        return (saved.state, saved.events.filter { $0.sequence > saved.state.revision })
    }

    public func restore() throws -> (state: CoopCampaignState, events: [CommittedCoopEvent])? {
        guard let saved = try readSave() else { return nil }
        return (try CoopReplay.apply(saved.events, to: saved.state), saved.events)
    }

    private func readSave() throws -> (state: CoopCampaignState, events: [CommittedCoopEvent])? {
        guard FileManager.default.fileExists(atPath: snapshotURL.path) else { return nil }
        let envelope = try JSONDecoder.coop.decode(CoopSnapshotEnvelope.self, from: Data(contentsOf: snapshotURL))
        guard envelope.schemaVersion <= CoopCampaignState.currentSchemaVersion else { throw CoopStoreError.unsupportedSchema }
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return (envelope.state, []) }
        let records = try readJournal()
        return (envelope.state, records)
    }

    public func saveSnapshot(_ state: CoopCampaignState) throws {
        let directory = snapshotURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder.coop.encode(CoopSnapshotEnvelope(state: state)).write(to: snapshotURL, options: .atomic)
    }

    public func append(_ events: [CommittedCoopEvent]) throws {
        guard !events.isEmpty else { return }
        let directory = journalURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = FileManager.default.fileExists(atPath: journalURL.path) ? try Data(contentsOf: journalURL) : Data()
        guard previous.isEmpty || previous.last == 10 else { throw CoopStoreError.invalidReplay }
        if let last = previous.split(separator: 10).last {
            let prior = try JSONDecoder.coop.decode(CoopJournalRecord.self, from: Data(last)).event.sequence
            guard let first = events.first, first.sequence > prior, first.sequence - prior == 1 else {
                throw CoopStoreError.invalidReplay
            }
        }
        guard zip(events, events.dropFirst()).allSatisfy({ $1.sequence > $0.sequence && $1.sequence - $0.sequence == 1 }) else {
            throw CoopStoreError.invalidReplay
        }
        var updated = previous
        for event in events {
            updated.append(try JSONEncoder.coop.encode(CoopJournalRecord(event: event)))
            updated.append(10)
        }
        try updated.write(to: journalURL, options: .atomic)
    }

    private func readJournal() throws -> [CommittedCoopEvent] {
        let data = try Data(contentsOf: journalURL)
        guard data.isEmpty || data.last == 10 else { throw CoopStoreError.invalidReplay }
        let records = try data.split(separator: 10).map {
            try JSONDecoder.coop.decode(CoopJournalRecord.self, from: Data($0)).event
        }
        guard zip(records, records.dropFirst()).allSatisfy({ $1.sequence > $0.sequence && $1.sequence - $0.sequence == 1 }) else {
            throw CoopStoreError.invalidReplay
        }
        return records
    }
}

public enum CoopStoreError: LocalizedError, Equatable, Sendable {
    case unsupportedSchema
    case invalidReplay

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema: return "This campaign save uses a newer format."
        case .invalidReplay: return "The campaign journal is incomplete or out of sequence."
        }
    }
}

public enum CoopReplay {
    public static func apply(_ events: [CommittedCoopEvent], to initial: CoopCampaignState) throws -> CoopCampaignState {
        var state = initial
        for event in events where event.sequence > initial.revision {
            guard event.sequence > state.revision, event.sequence - state.revision == 1 else { throw CoopStoreError.invalidReplay }
            state = try state.reduced(by: event.payload)
        }
        return state
    }
}

private extension JSONEncoder {
    static let coop: JSONEncoder = {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; encoder.dateEncodingStrategy = .iso8601; return encoder
    }()
}

private extension JSONDecoder {
    static let coop: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()
}
