import SwiftUI

struct ServerSetupView: View {
    enum Mode: Equatable {
        case firstAccount
        case addAccount
        case signIn(Account)
    }

    var mode: Mode = .firstAccount
    var onSignedIn: ((Account) -> Void)?

    @Environment(AppSession.self) private var session
    @Environment(MusicService.self) private var musicService
    @Environment(\.appAccentColor) private var appAccent
    @Environment(\.dismiss) private var dismiss
    @State private var sourceType: SourceType = .jellyfin
    @State private var serverUrl: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var isLoggingIn: Bool = false
    @State private var errorMessage: LocalizedStringKey?
    @FocusState private var focusedField: Field?

    enum Field {
        case serverUrl
        case username
        case password
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 10) {
                    Image("AppIconImage")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 100, height: 100)

                    Text("general.app_name")
                        .font(.largeTitle)
                        .fontWeight(.bold)
                }
                .padding(.top, 80)
                .padding(.bottom, 40)

                if availableSourceTypes.count > 1 {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("setup.source.label")
                            .font(.headline)
                            .foregroundStyle(.secondary)

                        Picker("setup.source.label", selection: $sourceType) {
                            ForEach(availableSourceTypes, id: \.self) { type in
                                Text(verbatim: displayName(of: type)).tag(type)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(isLoggingIn || isSigningInToExistingAccount)
                    }
                    .padding(.horizontal, 40)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("setup.server_url.label")
                        .font(.headline)
                        .foregroundStyle(.secondary)

                    TextField("setup.server_url.label", text: $serverUrl, prompt: Text("setup.server_url.placeholder").foregroundStyle(Color(uiColor: .placeholderText)))
                        .accessibilityIdentifier("setup.serverURL")
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .disabled(isLoggingIn)
                        .focused($focusedField, equals: .serverUrl)
                        .submitLabel(.next)
                        .onSubmit {
                            focusedField = .username
                        }
                }
                .padding(.horizontal, 40)

                VStack(alignment: .leading, spacing: 8) {
                    Text("setup.username.label")
                        .font(.headline)
                        .foregroundStyle(.secondary)

                    TextField("setup.username.label", text: $username)
                        .accessibilityIdentifier("setup.username")
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.username)
                        .disabled(isLoggingIn)
                        .focused($focusedField, equals: .username)
                        .submitLabel(.next)
                        .onSubmit {
                            focusedField = .password
                        }

                    if allowsAPIKeySignIn {
                        Text("setup.username.api_key_hint")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 40)

                VStack(alignment: .leading, spacing: 8) {
                    Text("setup.password.label")
                        .font(.headline)
                        .foregroundStyle(.secondary)

                    SecureField("setup.password.label", text: $password)
                        .accessibilityIdentifier("setup.password")
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textContentType(.password)
                        .disabled(isLoggingIn)
                        .focused($focusedField, equals: .password)
                        .submitLabel(.go)
                        .onSubmit {
                            login()
                        }
                }
                .padding(.horizontal, 40)

                if let errorMessage = errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }

                Button(action: login) {
                    HStack {
                        if isLoggingIn {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(.white)
                        } else {
                            Text("setup.sign_in.button")
                                .fontWeight(.semibold)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(canSubmit ? appAccent : Color.gray)
                    .foregroundStyle(.white)
                    .clipShape(.rect(cornerRadius: 10))
                }
                .disabled(!canSubmit || isLoggingIn)
                .accessibilityIdentifier("setup.signIn")
                .padding(.horizontal, 40)
            }
            .padding(.bottom, 20)
        }
        .onAppear {
            if case .signIn(let account) = mode, serverUrl.isEmpty {
                sourceType = account.sourceType
                serverUrl = account.serverURL
                username = account.username
                focusedField = .password
            }
        }
    }

    private var availableSourceTypes: [SourceType] {
        SourceType.allCases.filter { musicService.source(for: $0) != nil }
    }

    private func displayName(of type: SourceType) -> String {
        musicService.source(for: type)?.displayName ?? type.rawValue
    }

    private var isSigningInToExistingAccount: Bool {
        if case .signIn = mode { return true }
        return false
    }

    private var allowsAPIKeySignIn: Bool {
        musicService.source(for: sourceType)?.capabilities.supportsAPIKeySignIn ?? false
    }

    private var canSubmit: Bool {
        guard !serverUrl.isEmpty else { return false }
        if allowsAPIKeySignIn, username.isEmpty { return !password.isEmpty }
        return !username.isEmpty
    }

    private func login() {
        guard canSubmit else { return }
        guard ServerAddress.normalize(serverUrl) != nil else {
            errorMessage = "setup.error.invalid_url"
            return
        }

        isLoggingIn = true
        errorMessage = nil

        Task {
            do {
                let account = try await session.signIn(
                    sourceType: sourceType,
                    serverAddress: serverUrl,
                    username: username,
                    password: password,
                    activation: mode == .firstAccount ? .activate : .doNotActivate
                )
                isLoggingIn = false
                if mode != .firstAccount {
                    if shouldActivateAfterDismiss {
                        onSignedIn?(account)
                    }
                    dismiss()
                }
            } catch {
                isLoggingIn = false
                errorMessage = Self.message(for: error)
            }
        }
    }

    /// Activate sheet-hosted sign-ins after dismissal so the root reset doesn't interrupt it.
    private var shouldActivateAfterDismiss: Bool {
        switch mode {
        case .firstAccount:
            return false
        case .signIn:
            return true
        case .addAccount:
            return musicService.activeAccount == nil
        }
    }

    static func message(for error: Error) -> LocalizedStringKey {
        switch error as? SourceError {
        case .invalidURL:
            return "setup.error.invalid_url"
        case .invalidCredentials:
            return "setup.error.invalid_credentials"
        case .serverUnreachable:
            return "setup.error.server_unreachable"
        case .serverError, .unexpectedResponse, .notSignedIn, .unsupported, .none:
            return "setup.error.server_error"
        }
    }
}
