import SwiftUI
import UniformTypeIdentifiers

struct PlayersView: View {
    let model: HostModel
    @State private var kickTarget: KickTarget?

    private struct KickTarget {
        let session: UUID
        let player: HostPlayers.Admitted
    }

    var body: some View {
        Group {
            if let session = model.running, let players = model.players {
                List {
                    Section("Pending requests") {
                        if players.pending.isEmpty { Text("No pending requests").foregroundStyle(.secondary) }
                        ForEach(players.pending) { player in
                            VStack(alignment: .leading) {
                                Text(player.name)
                                HStack {
                                    Button("Approve") { act(.approve, session: session.id, player: player.id) }
                                    Button("Reject", role: .destructive) {
                                        act(.reject, session: session.id, player: player.id)
                                    }
                                }
                                .buttonStyle(.borderless)
                                .disabled(!model.canChange)
                            }
                        }
                    }
                    Section("Admitted players") {
                        if players.admitted.isEmpty { Text("No admitted players").foregroundStyle(.secondary) }
                        ForEach(players.admitted) { player in
                            VStack(alignment: .leading) {
                                Text(player.name)
                                Text(player.connected ? "Connected" : "Disconnected").foregroundStyle(.secondary)
                                if let character = player.characterName {
                                    LabeledContent("Character", value: character)
                                }
                                if player.connected {
                                    Button("Kick", role: .destructive) {
                                        kickTarget = KickTarget(session: session.id, player: player)
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(!model.canChange)
                                }
                            }
                        }
                    }
                }
                .refreshable { await model.refresh(.players) }
            } else if model.status != nil, model.running == nil {
                ContentUnavailableView("No Running Session", systemImage: "person.2")
            } else {
                ContentUnavailableView("Roster Unavailable", systemImage: "person.2",
                                       description: Text("Refresh to load the current roster."))
            }
        }
        .navigationTitle("Players")
        .toolbar { RefreshButton(model: model, scope: .players) }
        .confirmationDialog("Kick player?", isPresented: Binding(
            get: { kickTarget != nil }, set: { if !$0 { kickTarget = nil } }
        ), titleVisibility: .visible, presenting: kickTarget) { target in
            Button("Kick \(target.player.name)", role: .destructive) {
                act(.kick, session: target.session, player: target.player.id)
            }
        }
    }

    private func act(_ action: HostPlayerAction, session: UUID, player: UUID) {
        guard model.running?.id == session, let players = model.players else { return }
        let available = action == .kick
            ? players.admitted.contains { $0.id == player && $0.connected }
            : players.pending.contains { $0.id == player }
        guard available else { return }
        Task { _ = await model.apply(.players) { try await $0.playerAction(action, session: session, player: player) } }
    }
}

struct CampaignsView: View {
    let model: HostModel
    @State private var pickingFile = false
    @State private var confirmation: Confirmation?

    private enum Confirmation {
        case replace(HostImport)
        case delete(HostCatalog.Definition)

        var title: String {
            switch self {
            case .replace(let file): "Replace campaign \(file.id)?"
            case .delete(let definition): "Delete \(definition.title)?"
            }
        }

        var action: String {
            switch self {
            case .replace: "Replace Definition"
            case .delete: "Delete Definition"
            }
        }
    }

    var body: some View {
        Group {
            if let catalog = model.catalog {
                List {
                    Section("Definitions") {
                        ForEach(catalog.definitions) { item in
                            VStack(alignment: .leading) {
                                Text(item.title)
                                Text(item.bundled ? "Bundled · \(item.id)" : item.id)
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            .swipeActions {
                                if !item.bundled {
                                    Button("Delete", role: .destructive) { confirmation = .delete(item) }
                                        .disabled(!model.canChange)
                                }
                            }
                            .contextMenu {
                                if !item.bundled {
                                    Button("Delete Definition", systemImage: "trash", role: .destructive) {
                                        confirmation = .delete(item)
                                    }
                                    .disabled(!model.canChange)
                                }
                            }
                        }
                    }
                    Section("Saves") {
                        if catalog.saves.isEmpty { Text("No saved campaigns").foregroundStyle(.secondary) }
                        ForEach(catalog.saves) { save in
                            VStack(alignment: .leading) {
                                Text(save.name)
                                if let definition = save.definitionID {
                                    Text(definition).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .refreshable { await model.refresh(.catalog) }
            } else {
                ContentUnavailableView("Catalog Unavailable", systemImage: "books.vertical",
                                       description: Text("Refresh to load definitions and saves."))
            }
        }
        .navigationTitle("Campaigns")
        .toolbar {
            RefreshButton(model: model, scope: .catalog)
            Button("Import JSON", systemImage: "square.and.arrow.down") { pickingFile = true }
                .disabled(!model.canChange || model.catalog == nil)
        }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.json]) { result in
            do {
                let file = try HostImport(url: result.get())
                guard let catalog = model.catalog else { return }
                if let existing = catalog.definitions.first(where: { $0.id == file.id }) {
                    if existing.bundled { throw HostAPIError.input("The bundled campaign is protected.") }
                    confirmation = .replace(file)
                } else {
                    upload(file)
                }
            } catch { model.message = error.localizedDescription }
        }
        .confirmationDialog(confirmation?.title ?? "Confirm", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { choice in
            Button(choice.action, role: .destructive) {
                guard model.catalog != nil else { return }
                switch choice {
                case .replace(let file): upload(file)
                case .delete(let item):
                    Task { _ = await model.apply(.catalog) { try await $0.deleteDefinition(item.id) } }
                }
            }
        }
    }

    private func upload(_ file: HostImport) {
        Task { _ = await model.apply(.catalog) { try await $0.putDefinition(file.id, bytes: file.bytes) } }
    }
}
