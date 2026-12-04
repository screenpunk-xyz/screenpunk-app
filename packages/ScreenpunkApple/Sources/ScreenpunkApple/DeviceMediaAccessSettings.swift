#if os(iOS)
import SwiftUI
import ScreenpunkCore

public struct DeviceMediaAccessSettings: View {
    let owner: String
    let screen: String
    let sources: [MediaDeclaration.Source]
    @State private var change = UUID()
    private let grants = MediaGrantStore()

    public init(owner: String, screen: String, sources: [MediaDeclaration.Source]) {
        self.owner = owner
        self.screen = screen
        self.sources = sources
    }

    public var body: some View {
        let providers = sources.filter { $0.provider != .homeAssistant }
        if !providers.isEmpty {
            Section("Recording Sources") {
                ForEach(providers, id: \.alias) { source in
                    NavigationLink {
                        MediaConnectionForm(owner: owner, screen: screen, source: source, grants: grants) {
                            change = UUID()
                        }
                    } label: {
                        LabeledContent(source.alias, value: grants.approved(owner: owner, screen: screen, source: source).isEmpty
                                       ? "Setup required" : "Connected")
                    }
                    .id(change)
                }
            }
        }
    }
}

private struct MediaConnectionForm: View {
    let owner: String
    let screen: String
    let source: MediaDeclaration.Source
    let grants: MediaGrantStore
    let onChange: () -> Void

    @State private var endpoint = ""
    @State private var resource = ""
    @State private var user = ""
    @State private var secret = ""
    @State private var fingerprint = ""
    @State private var zone = TimeZone.current.identifier
    @State private var operations: Set<MediaOperation> = []
    @State private var approval: Set<MediaOperation> = []
    @State private var save: Task<Void, Never>?
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                TextField("HTTPS endpoint", text: $endpoint)
                    .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField(source.provider == .synology ? "Camera ID" : "Resource ID", text: $resource)
                    .keyboardType(source.provider == .synology ? .numberPad : .default)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                if source.provider == .synology {
                    TextField("Username", text: $user)
                        .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                SecureField(source.provider == .synology ? "Password" : "Access token", text: $secret)
                TextField("SHA-256 certificate fingerprint (optional)", text: $fingerprint)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Recording time zone", text: $zone)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: {
                Text(source.provider == .synology ? "Synology Surveillance Station" : "Recording Service")
            } footer: {
                Text("Use a read-only account and the recording source’s time zone, such as America/Detroit. For a local certificate, enter the fingerprint you verified on the server.")
            }
            Section("Screen Access") {
                ForEach(source.operations, id: \.self) { operation in
                    Toggle(label(operation), isOn: Binding(
                        get: { operations.contains(operation) },
                        set: { enabled in
                            if enabled { operations.insert(operation) } else { operations.remove(operation) }
                        }
                    ))
                }
            }
            .disabled(save != nil)
            Section {
                Button(save == nil ? "Connect and Allow" : "Checking Connection…", action: connect)
                    .disabled(save != nil || endpoint.isEmpty || resource.isEmpty || secret.isEmpty || operations.isEmpty)
                if !approval.isEmpty {
                    Button("Revoke Access", role: .destructive, action: revoke).disabled(save != nil)
                }
                if let message { Text(message).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle(source.alias)
        .onAppear {
            approval = grants.approved(owner: owner, screen: screen, source: source)
            operations = approval
        }
        .onDisappear {
            save?.cancel()
            secret = ""
        }
    }

    private func label(_ operation: MediaOperation) -> String {
        switch operation {
        case .live: "View live"
        case .coverage: "See recording coverage"
        case .recordings: "List recordings"
        case .playback: "Play recordings"
        }
    }

    private func connect() {
        message = nil
        save = Task { @MainActor in
            defer { save = nil }
            do {
                try await grants.connect(owner: owner, screen: screen, source: source,
                                         endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                                         resource: resource.trimmingCharacters(in: .whitespacesAndNewlines),
                                         user: user, secret: secret, fingerprint: fingerprint,
                                         timeZone: zone.trimmingCharacters(in: .whitespacesAndNewlines),
                                         operations: operations)
                secret = ""
                approval = operations
                message = "Recording source connected."
                onChange()
            } catch is CancellationError {
                return
            } catch let error as MediaHistoryError where error == .permissionRequired {
                message = "The recording source declined access. Check the credentials and camera permissions."
            } catch {
                message = "Couldn’t verify the recording source. Check the HTTPS endpoint, certificate, camera ID, and time zone."
            }
        }
    }

    private func revoke() {
        do {
            try grants.revoke(owner: owner, screen: screen, alias: source.alias)
            approval = []
            operations = []
            message = "Access revoked."
            onChange()
        } catch {
            message = "Couldn’t revoke access."
        }
    }
}
#endif
