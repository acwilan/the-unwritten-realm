import SwiftUI

@main
struct RealmHostApp: App {
    @State private var model = HostModel()

    var body: some Scene {
        WindowGroup { HostRootView(model: model) }
    }
}

private struct HostRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    let model: HostModel

    var body: some View {
        @Bindable var model = model
        Group {
            if !model.connected {
                NavigationStack { ConnectionView(model: model) }
            } else if sizeClass == .compact {
                TabView(selection: $model.page) {
                    ForEach(HostModel.Page.allCases) { page in
                        NavigationStack { destination(page) }
                            .tabItem { Label(page.rawValue, systemImage: page.icon) }
                            .tag(Optional(page))
                    }
                }
            } else {
                NavigationSplitView {
                    List(selection: $model.page) {
                        ForEach(HostModel.Page.allCases) { page in
                            Label(page.rawValue, systemImage: page.icon).tag(page)
                        }
                    }
                    .navigationTitle("Realm Host")
                } detail: {
                    destination(model.page ?? .session)
                }
            }
        }
        .task(id: pollKey) {
            guard scenePhase == .active, model.connected else { return }
            if model.page == .campaigns { await model.refresh(.catalog) }
            while !Task.isCancelled {
                await model.refresh(model.page == .players ? .players : .status)
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
            }
        }
        .alert("Realm Host", isPresented: Binding(get: { model.message != nil && !model.launchPresented }, set: {
            if !$0 { model.message = nil }
        })) {
            Button("OK") { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
    }

    private var pollKey: String { "\(scenePhase)-\(model.connected)-\(model.page?.rawValue ?? "")" }

    @ViewBuilder private func destination(_ page: HostModel.Page) -> some View {
        switch page {
        case .session: SessionView(model: model)
        case .players: PlayersView(model: model)
        case .campaigns: CampaignsView(model: model)
        case .connection: ConnectionView(model: model)
        }
    }
}

private struct ConnectionView: View {
    @Bindable var model: HostModel
    @State private var confirmForget = false

    var body: some View {
        Form {
            Section {
                TextField("https://realm.example.com", text: $model.endpoint)
                    .accessibilityLabel("Host base URL")
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Bearer token", text: $model.token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Connect") { Task { await model.connect() } }
                    .disabled(!model.canConfigure || model.endpoint.isEmpty || model.token.isEmpty)
            } header: {
                Text("Management connection")
            } footer: {
                Text("Use the private HTTPS proxy base URL and the token from the host’s token file.")
            }
            if model.hasSavedHost {
                Button("Forget Host", role: .destructive) { confirmForget = true }
                    .disabled(!model.canConfigure)
            }
        }
        .navigationTitle("Connection")
        .confirmationDialog("Forget this host on this device?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget Host", role: .destructive) { model.forget() }
        }
    }
}
