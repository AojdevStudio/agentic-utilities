import SwiftUI

/// First run, and replacing a saved token. Takes a machine account access token and a region.
struct ConnectView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Bindable var model: AppModel
    @AppStorage(AppearanceKey.region) private var savedRegion: Region = .us
    @State private var region: Region = .us
    @FocusState private var tokenFocused: Bool

    private var canConnect: Bool {
        !model.isConnecting && !model.tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if model.isReplacingToken {
                    // The person knows the steps. The field and its buttons fit above the keyboard this way.
                    tokenSection
                    connectSection
                    problems
                    stepsSection
                } else {
                    wordmark
                    stepsSection
                    tokenSection
                    connectSection
                    problems
                }
            }
            .hushListBackground()
            .navigationTitle(model.isReplacingToken ? "Replace access token" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.isReplacingToken {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { model.cancelReplacingToken() }
                            .disabled(model.isConnecting)
                    }
                }
            }
        }
        // No keyboard by itself. Most people paste, and it would cover the steps.
        .onAppear { region = savedRegion }
    }

    /// The first thing a new person sees.
    @ViewBuilder private var wordmark: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HushWordmark()
                Text("Connect to Bitwarden Secrets Manager.")
                    .foregroundStyle(Color.hushSecondary)
            }
            .listRowBackground(Color.clear)
            // The section clips its rows to a rounded shape. The side insets keep the text clear of it.
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        }
    }

    /// Where a token comes from.
    @ViewBuilder private var stepsSection: some View {
        Section {
            step(1, "In Bitwarden Secrets Manager, open Machine accounts and pick one, or make a new one.")
            step(2, "Give it access to your projects. Can read, write lets Hush add and change secrets.")
            step(3, "Under Access tokens, create one and copy it.")
            Link(destination: region.webVault) { Label("Open Bitwarden", systemImage: "arrow.up.right.square") }
                .accessibilityIdentifier("open-bitwarden")
        } header: {
            Text("Where to get the token").foregroundStyle(Color.hushSecondary)
        }
    }

    /// The token and its region.
    @ViewBuilder private var tokenSection: some View {
        Section {
            SecureField("Access token", text: $model.tokenDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.none)
                .font(.body.monospaced())
                .focused($tokenFocused)
                .submitLabel(.go)
                .onSubmit(connect)
                .disabled(model.isConnecting)
                .accessibilityIdentifier("token-field")
            // The system button pastes without the "Allow Paste" question.
            PasteButton(payloadType: String.self) { copied in
                // The text can arrive after Connect took the token before it.
                guard !model.isConnecting, model.route == .connect, let first = copied.first else { return }
                model.tokenDraft = first.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .buttonBorderShape(.capsule)
            .tint(.hushFill)
            .disabled(model.isConnecting)
            .accessibilityIdentifier("token-paste")
            if typeSize.isAccessibilitySize {
                // Side by side, the name of the region is cut off at the largest sizes.
                VStack(alignment: .leading, spacing: 4) {
                    Text("Region").accessibilityHidden(true)
                    regionPicker.labelsHidden().accessibilityLabel("Region").accessibilityValue(region.name)
                }
            } else {
                regionPicker
            }
        } footer: {
            Text("Not your password or a personal API key. Hush keeps the token in this device's Keychain behind Face ID or your passcode.")
                .foregroundStyle(Color.hushSecondary)
        }
    }

    /// The one button.
    @ViewBuilder private var connectSection: some View {
        Section {
            Button(action: connect) {
                Text(model.isConnecting ? "Connecting" : "Connect")
                    .frame(maxWidth: .infinity)
            }
            .hushFilledButton()
            .disabled(!canConnect)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            .accessibilityIdentifier("connect-button")
        }
    }

    /// What went wrong, and an add that is still unknown.
    @ViewBuilder private var problems: some View {
        if let failure = model.connectFailure {
            Section { FailureMessage(failure: failure, context: .connect) }
        }

        if let attempt = model.store.pendingCreate {
            Section { PendingCreateNotice(attempt: attempt) }
        }
    }

    private var regionPicker: some View {
        Picker("Region", selection: $region) {
            ForEach(Region.allCases, id: \.self) { region in
                Text(region.name).tag(region)
            }
        }
        .disabled(model.isConnecting)
        .accessibilityIdentifier("region-picker")
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number).").foregroundStyle(Color.hushSecondary).monospacedDigit()
            Text(text)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    private func connect() {
        guard canConnect else { return }
        let chosen = region
        Task {
            if await model.connect(region: chosen) { savedRegion = chosen }
        }
    }
}
