import SwiftUI

struct SessionView: View {
    @Bindable var model: HostModel
    @State private var stopID: UUID?

    var body: some View {
        List {
            Section("Host") {
                LabeledContent("State", value: model.status?.state.rawValue.capitalized ?? "Unavailable")
                if let session = model.running {
                    LabeledContent("Campaign", value: session.name)
                    LabeledContent("Provider", value: session.provider == "foundation-models" ? "Foundation Models" : session.provider.capitalized)
                    LabeledContent("Revision", value: session.revision.formatted())
                    LabeledContent("Discovery", value: session.advertising ? "Advertising" : "Inactive")
                    LabeledContent("Connected players", value: session.connectedPlayers.formatted())
                    LabeledContent("Pending requests", value: session.pendingPlayers.formatted())
                }
            }
            if let session = model.running {
                Section {
                    Button("Save Checkpoint", systemImage: "square.and.arrow.down") {
                        Task { _ = await model.apply(.status) { try await $0.checkpoint(session.id) } }
                    }
                    Button("Save and Stop", systemImage: "stop.circle", role: .destructive) { stopID = session.id }
                }
                .disabled(!model.canChange)
            } else if model.status?.state == .idle {
                Button("Start or Resume Campaign", systemImage: "play.circle") { model.launchPresented = true }
                    .disabled(!model.canChange)
            }
        }
        .navigationTitle("Session")
        .refreshable { await model.refresh(.status) }
        .toolbar { RefreshButton(model: model, scope: .status) }
        .sheet(isPresented: $model.launchPresented) {
            NavigationStack { LaunchView(model: model) }
        }
        .confirmationDialog("Save and stop this session?", isPresented: Binding(
            get: { stopID != nil }, set: { if !$0 { stopID = nil } }
        ), titleVisibility: .visible, presenting: stopID) { id in
            Button("Save and Stop", role: .destructive) {
                guard model.running?.id == id else { return }
                Task { _ = await model.apply(.status) { try await $0.stop(id) } }
            }
        }
    }
}

struct RefreshButton: View {
    let model: HostModel
    let scope: HostModel.Scope

    var body: some View {
        Button("Refresh", systemImage: "arrow.clockwise") {
            Task { await model.refresh(scope) }
        }
        .disabled(!model.canChange)
    }
}

private struct LaunchView: View {
    @Environment(\.dismiss) private var dismiss
    let model: HostModel
    @State private var resume = false
    @State private var saveID: UUID?
    @State private var definition = ""
    @State private var name = ""
    @State private var language = ""
    @State private var difficulty = ""
    @State private var capacity = ""
    @State private var provider = ""
    @State private var fallback = false

    private let languages = [
        ("en", "English"), ("es", "Spanish"), ("pt", "Portuguese"),
        ("fr", "French"), ("de", "German"), ("it", "Italian")
    ]

    var body: some View {
        Form {
            if let message = model.message {
                Section {
                    Text(message).foregroundStyle(.red)
                    Button("Dismiss Error") { model.message = nil }
                }
            }
            Picker("Launch", selection: $resume) {
                Text("New Campaign").tag(false)
                Text("Resume Save").tag(true)
            }
            .pickerStyle(.segmented)
            if resume {
                Picker("Save", selection: $saveID) {
                    Text("Choose a save").tag(nil as UUID?)
                    ForEach(model.catalog?.saves ?? []) { save in
                        Text(save.name).tag(Optional(save.id))
                    }
                }
                if model.catalog?.saves.isEmpty == true { Text("No saved campaigns").foregroundStyle(.secondary) }
            } else {
                Picker("Definition", selection: $definition) {
                    Text("Server Default").tag("")
                    ForEach(model.catalog?.definitions ?? []) { item in
                        Text(item.title).tag(item.id)
                    }
                }
                TextField("Campaign name (optional)", text: $name)
                Picker("Language", selection: $language) {
                    Text("Server Default").tag("")
                    ForEach(languages, id: \.0) { code, label in Text(label).tag(code) }
                }
                Picker("Difficulty", selection: $difficulty) {
                    Text("Server Default").tag("")
                    Text("Easy").tag("easy")
                    Text("Difficult").tag("difficult")
                }
                TextField("Max players (optional)", text: $capacity).keyboardType(.numberPad)
            }
            Section("Provider") {
                Picker("Provider", selection: $provider) {
                    Text("Server Default").tag("")
                    Text("Foundation Models").tag("foundation-models")
                    Text("Deterministic").tag("deterministic")
                }
                Toggle("Deterministic fallback", isOn: $fallback)
            }
            Button(resume ? "Resume Campaign" : "Start Campaign", action: launch)
                .disabled(!ready)
        }
        .navigationTitle(resume ? "Resume Campaign" : "New Campaign")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(model.changing) }
            ToolbarItem { RefreshButton(model: model, scope: .catalog) }
        }
        .task { await model.refresh(.catalog) }
        .interactiveDismissDisabled(model.changing)
    }

    private var ready: Bool {
        guard model.canChange, model.status?.state == .idle, let catalog = model.catalog else { return false }
        if resume { return catalog.saves.contains { $0.id == saveID } }
        return (definition.isEmpty || catalog.definitions.contains { $0.id == definition })
            && (capacity.isEmpty || (Int(capacity) ?? 0) > 0)
    }

    private func launch() {
        guard ready else { return }
        Task {
            let succeeded: Bool
            let fallbackProvider = fallback ? "deterministic" : nil
            if resume, let saveID {
                let input = HostResume(saveID: saveID, provider: optional(provider), fallback: fallbackProvider)
                succeeded = await model.apply(.status) { _ = try await $0.resume(input) }
            } else {
                let input = HostStart(definitionID: optional(definition), name: optional(name),
                                      language: optional(language), difficulty: optional(difficulty),
                                      maxPlayers: Int(capacity), provider: optional(provider), fallback: fallbackProvider)
                succeeded = await model.apply(.status) { _ = try await $0.start(input) }
            }
            if succeeded { dismiss() }
        }
    }

    private func optional(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
