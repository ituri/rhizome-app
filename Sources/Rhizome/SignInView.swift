import SwiftUI
import AuthenticationServices

/// Native sign-in: server URL + username/password → a Rhizome session, or single sign-on (e.g.
/// Pocket ID) when the server offers it.
struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("https://rhizome.syslinx.org", text: $model.serverURLString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                if let sso = model.ssoName {
                    Section {
                        Button(action: signInWithSSO) {
                            Label("Sign in with \(sso)", systemImage: "person.badge.key")
                        }
                        .disabled(model.busy)
                    } footer: {
                        Text("Or sign in with your Rhizome username and password below.")
                    }
                }
                Section("Sign in") {
                    TextField("Username", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.username)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                }
                if let error = model.errorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Button(action: submit) {
                    HStack {
                        if model.busy { ProgressView() }
                        Text("Sign in")
                    }
                }
                .disabled(model.busy || username.isEmpty || password.isEmpty)
            }
            .paperBackground()
            .navigationTitle("Rhizome")
            // ask the server what it offers, again whenever the address changes (debounced)
            .task(id: model.serverURLString) {
                guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
                await model.refreshSignInOptions()
            }
        }
    }

    private func submit() {
        Task { await model.signIn(username: username, password: password) }
    }

    private func signInWithSSO() {
        Task {
            await model.signInWithSSO { url in
                try await webAuthenticationSession.authenticate(
                    using: url, callbackURLScheme: "rhizome", preferredBrowserSession: .ephemeral)
            }
        }
    }
}
