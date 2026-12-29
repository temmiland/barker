import SwiftUI

/// Form for adding a JMAP account. Used both for the initial login
/// (no cancel possible) and for adding further accounts (as a sheet
/// with a cancel button).
struct AddAccountView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    /// true if the form sits in a sheet over already configured accounts.
    var allowsCancel = false
    var onAdded: () -> Void = {}

    @State private var email = ""
    @State private var password = ""
    @State private var server = ""
    @State private var isWorking = false
    @State private var signIn: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var approvedOrigins: Set<CredentialOrigin> = []
    @State private var unapprovedOrigins: [CredentialOrigin]?

    private var canSubmit: Bool {
        email.contains("@") && !password.isEmpty && !server.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    VStack(spacing: 14) {
                        appIcon
                        Text(allowsCancel ? String(localized: "Konto hinzufügen") : "Barker")
                            .font(.largeTitle.bold())
                        Text(String(localized: "Melde dich bei deinem JMAP‑Postfach an."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 48)

                    VStack(spacing: 0) {
                        field(String(localized: "E‑Mail"), text: $email, placeholder: "name@beispiel.de")
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                        Divider().padding(.leading, 16)
                        secureField(String(localized: "Passwort"), text: $password)
                        Divider().padding(.leading, 16)
                        field(String(localized: "Server"), text: $server, placeholder: "mail.beispiel.de")
                            .keyboardType(.URL)
                    }
                    // An approval of further servers applies to what was sent, so that must
                    // not change until the answer is there.
                    .disabled(isWorking)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 20)

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }

                    Button {
                        // An earlier approval may have been for another server or account.
                        approvedOrigins = []
                        submit()
                    } label: {
                        Group {
                            if isWorking {
                                ProgressView().tint(.white)
                            } else {
                                Text(String(localized: "Anmelden")).fontWeight(.semibold)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .disabled(!canSubmit || isWorking)
                    .padding(.horizontal, 20)

                    Text(String(localized: "Barker unterstützt ausschließlich JMAP (RFC 8620/8621)."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
            .background(Color(.systemGroupedBackground))
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                if allowsCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Abbrechen")) {
                            // Otherwise the account would still turn up afterwards.
                            signIn?.cancel()
                            dismiss()
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(isWorking)
        .originApprovalAlert(email: email, origins: unapprovedOrigins) { approved in
            guard let origins = unapprovedOrigins else { return }
            unapprovedOrigins = nil
            if approved {
                approvedOrigins.formUnion(origins)
                submit()
            } else {
                errorMessage = JMAPError.unapprovedOrigins(origins).localizedDescription
            }
        }
    }

    private var appIcon: some View {
        Image("AppIconPreview")
            .resizable()
            .scaledToFit()
            .frame(width: 80, height: 80)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        HStack {
            Text(label)
                .frame(width: 84, alignment: .leading)
                .accessibilityHidden(true)
            TextField(placeholder, text: text)
                .accessibilityLabel(label)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 46)
    }

    private func secureField(_ label: String, text: Binding<String>) -> some View {
        HStack {
            Text(label)
                .frame(width: 84, alignment: .leading)
                .accessibilityHidden(true)
            SecureField(String(localized: "Erforderlich"), text: text)
                .accessibilityLabel(label)
                .textContentType(.password)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 46)
    }

    private func submit() {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        signIn = Task {
            do {
                try await app.addAccount(
                    host: server, email: email, password: password, approvedOrigins: approvedOrigins
                )
                isWorking = false
                onAdded()
            } catch JMAPError.unapprovedOrigins(let origins) {
                unapprovedOrigins = origins
                isWorking = false
            } catch {
                errorMessage = error.localizedDescription
                isWorking = false
            }
        }
    }
}

/// Initial login without configured accounts: identical form, no cancel possible.
struct LoginView: View {
    var body: some View {
        AddAccountView(allowsCancel: false)
    }
}
