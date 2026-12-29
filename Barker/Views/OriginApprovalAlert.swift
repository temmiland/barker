import SwiftUI

extension View {
    /// Asks whether an account's password may also go to `origins`, while there are any.
    /// Every way out of the alert is one of its buttons, so `onAnswer` always runs and is
    /// what has to clear `origins`.
    func originApprovalAlert(
        email: String, origins: [CredentialOrigin]?, onAnswer: @escaping (_ approved: Bool) -> Void
    ) -> some View {
        alert(
            String(localized: "Weitere Server freigeben?"),
            isPresented: Binding(get: { origins != nil }, set: { _ in }),
            presenting: origins
        ) { _ in
            Button(String(localized: "Freigeben")) { onAnswer(true) }
            Button(String(localized: "Nicht freigeben"), role: .cancel) { onAnswer(false) }
        } message: { origins in
            let list = origins.map(\.description).joined(separator: "\n")
            Text(String(localized: "Der Mailserver von \(email) verweist auf:\n\(list)\n\nBarker sendet dein Passwort nur mit deiner Zustimmung dorthin. Stimme nur zu, wenn die Adressen zu deinem Anbieter gehören."))
        }
    }
}
