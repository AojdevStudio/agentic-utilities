import SwiftUI

/// Local settings: live vault region, appearance, lock, and forget the saved token.
struct SettingsView: View {
    let model: AppModel
    @AppStorage(AppearanceKey.darkMode) private var darkMode = false
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingForget = false
    @State private var hasCopiedID = false

    private static let version: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let name = info["CFBundleShortVersionString"] as? String ?? "?"
        return "\(name) (\(info["CFBundleVersion"] as? String ?? "?"))"
    }()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let region = model.store.vaultIdentity?.region {
                        LabeledContent("Region") { Text(region.name).foregroundStyle(Color.hushSecondary) }
                            .accessibilityIdentifier("settings-region")
                    }
                    if let organization = model.store.vaultIdentity?.organizationID {
                        LabeledContent(hasCopiedID ? "Copied" : "Organization") {
                            Text(organization.uuidString.lowercased())
                                .font(.footnote.monospaced())
                                .foregroundStyle(Color.hushSecondary)
                                .accessibilityIdentifier("settings-organization")
                        }
                        .contextMenu {
                            Button { model.copyPlain(organization.uuidString.lowercased()); hasCopiedID = true } label: {
                                Label("Copy ID", systemImage: "doc.on.doc")
                            }
                        }
                    }
                    Toggle("Dark mode", isOn: $darkMode)
                        .accessibilityIdentifier("settings-dark-mode")
                } footer: {
                    Text("Copied values stay on this device and clear after 30 seconds.")
                        .foregroundStyle(Color.hushSecondary)
                }

                Section {
                    NavigationLink { NoticesView() } label: {
                        Text("Third-party notices")
                            .foregroundStyle(.primary)
                    }
                    .accessibilityIdentifier("settings-notices")
                    LabeledContent("Version") { Text(Self.version).foregroundStyle(Color.hushSecondary) }
                        .accessibilityIdentifier("settings-version")
                }

                Section {
                    Button("Lock now") { model.lock() }
                        .accessibilityIdentifier("settings-lock")
                    Button("Replace access token") { model.replaceToken() }
                        .accessibilityIdentifier("settings-replace-token")
                    Button("Forget saved token", role: .destructive) { confirmingForget = true }
                        .foregroundStyle(Color.hushDanger)
                        .accessibilityIdentifier("settings-forget")
                }
            }
            .hushListBackground()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: hasCopiedID) {
                guard hasCopiedID else { return }
                try? await Task.sleep(for: .seconds(2))
                hasCopiedID = false
            }
            .confirmationDialog("Forget the saved token?", isPresented: $confirmingForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { Task { await model.forget() } }
            } message: {
                Text("Hush locks and deletes the token from this device. Secrets in Bitwarden do not change.")
            }
        }
        // A sheet that is open does not follow the window behind it.
        .preferredColorScheme(darkMode ? .dark : .light)
    }
}
