import Foundation
import SwiftUI
import OpenSSL

/// Certificate sender of an S/MIME signature (display name), independent of the trust result.
struct SMIMESigner: Equatable {
    var commonName: String?
    var email: String?
    /// Every address the certificate vouches for (subject `emailAddress` and
    /// subjectAltName), lowercased - what `SMIMEStatus.bound(toSender:)` matches against.
    var emails: [String] = []

    var displayName: String { commonName ?? email ?? String(localized: "Unbekannt") }
}

/// Result of an S/MIME signature check (RFC 8551), analogous to the seal icon in Apple Mail.
/// Explicitly out of scope: decryption, OCSP/CRL revocation checking, multiple signers.
enum SMIMEStatus: Equatable {
    case verifying
    case trusted(signer: SMIMESigner)
    case untrusted(signer: SMIMESigner, reason: String)
    case invalid(reason: String)

    var symbolName: String {
        switch self {
        case .verifying: return "ellipsis.circle"
        case .trusted: return "checkmark.seal.fill"
        case .untrusted: return "exclamationmark.seal.fill"
        case .invalid: return "xmark.seal.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .verifying: return .secondary
        case .trusted: return .blue
        case .untrusted: return .primary
        case .invalid: return .red
        }
    }

    var shortLabel: String {
        switch self {
        case .verifying: return String(localized: "Signatur wird geprüft…")
        case .trusted(let signer): return String(localized: "Signiert von \(signer.displayName)")
        case .untrusted(let signer, _): return String(localized: "Signiert von \(signer.displayName) (nicht vertrauenswürdig)")
        case .invalid: return String(localized: "Ungültige Signatur")
        }
    }

    var detailText: String {
        let disclaimer = String(localized: "Hinweis: Es findet keine Sperrlistenprüfung (OCSP/CRL) statt.")
        switch self {
        case .verifying:
            return String(localized: "Die Signatur wird gerade geprüft.")
        case .trusted(let signer):
            return String(localized: "Diese Nachricht ist digital signiert von \(signer.displayName)")
                + (signer.email.map { " (\($0))" } ?? "")
                + String(localized: ". Das Zertifikat ist gültig und vertrauenswürdig.\n\n\(disclaimer)")
        case .untrusted(let signer, let reason):
            return String(localized: "Diese Nachricht ist digital signiert von \(signer.displayName)")
                + (signer.email.map { " (\($0))" } ?? "")
                + String(localized: ", aber das Zertifikat ist nicht vertrauenswürdig: \(reason)\n\n\(disclaimer)")
        case .invalid(let reason):
            return String(localized: "Die Signatur dieser Nachricht ist ungültig: \(reason). Der Inhalt könnte nachträglich verändert worden sein.")
        }
    }
}

extension SMIMEStatus {
    /// A valid signature proves who signed - not that the signer is who the mail claims to
    /// be from. Anyone holding a trusted certificate for their own address could otherwise
    /// sign a mail with someone else's `From` and get the trusted seal (RFC 8550 §3,
    /// RFC 8551 §3.1). So `trusted` only stands when the certificate names the sender's
    /// address; otherwise it becomes `untrusted` with the reason shown to the user.
    func bound(toSender sender: String?) -> SMIMEStatus {
        guard case .trusted(let signer) = self else { return self }
        let from = sender?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !from.isEmpty, signer.emails.contains(from) { return self }
        let reason: String
        if signer.emails.isEmpty {
            reason = String(localized: "Das Zertifikat nennt keine E-Mail-Adresse.")
        } else if from.isEmpty {
            reason = String(localized: "Die Nachricht nennt keinen Absender.")
        } else {
            reason = String(localized: "Das Zertifikat gehört zu \(signer.emails.joined(separator: ", ")), die Nachricht kommt aber von \(from).")
        }
        return .untrusted(signer: signer, reason: reason)
    }
}

/// Verifies detached S/MIME signatures (`multipart/signed`) against the bundled CA bundle
/// (`SMIMETrustStore`), via OpenSSL's PKCS7/CMS functions - iOS offers no public
/// high-level API for this like macOS' CMSDecoder.
enum SMIMEVerifier {
    /// `verify` carries no actor isolation, so it does not run on the main actor even though
    /// it is called via `await` from a SwiftUI `.task` (same behavior as JMAPClient's
    /// async methods) - this way the synchronous OpenSSL work does not block the UI.
    ///
    /// `sender` is the mail's `From` address; a signature is only reported as trusted when
    /// the certificate belongs to it (see `SMIMEStatus.bound(toSender:)`).
    static func verify(rawMessage: Data, sender: String?) async -> SMIMEStatus {
        verifySignature(rawMessage: rawMessage).bound(toSender: sender)
    }

    private static func verifySignature(rawMessage: Data) -> SMIMEStatus {
        guard !rawMessage.isEmpty else {
            return .invalid(reason: String(localized: "Leere Nachricht"))
        }
        guard let message = SMIMESignedMessage.unambiguous(rawMessage) else {
            return .invalid(reason: String(localized: "Konnte Signatur nicht lesen"))
        }
        return message.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> SMIMEStatus in
            guard let baseAddress = rawBuffer.baseAddress,
                  let bio = BIO_new_mem_buf(baseAddress, Int32(rawBuffer.count)) else {
                return .invalid(reason: String(localized: "Konnte Nachricht nicht lesen"))
            }
            defer { BIO_free(bio) }

            var bcont: OpaquePointer?
            guard let p7 = SMIME_read_PKCS7(bio, &bcont) else {
                return .invalid(reason: String(localized: "Konnte Signatur nicht lesen"))
            }
            defer {
                PKCS7_free(p7)
                if let bcont { BIO_free(bcont) }
            }

            let signer = extractSigner(from: p7)

            let store = SMIMETrustStore.shared.native
            if store == nil {
                return .untrusted(signer: signer, reason: String(localized: "Vertrauensspeicher nicht verfügbar"))
            }

            if PKCS7_verify(p7, nil, store, bcont, nil, 0) == 1 {
                return .trusted(signer: signer)
            }
            if PKCS7_verify(p7, nil, store, bcont, nil, Int32(PKCS7_NOVERIFY)) == 1 {
                return .untrusted(signer: signer, reason: String(localized: "Zertifikat ist nicht vertrauenswürdig oder abgelaufen"))
            }
            return .invalid(reason: String(localized: "Signatur stimmt nicht mit dem Inhalt überein"))
        }
    }

    /// Only the first signer counts (multiple signers explicitly out of scope).
    ///
    /// `STACK_OF(X509)`/`STACK_OF(OPENSSL_STRING)` have no generated
    /// `sk_X509_*`/`sk_OPENSSL_STRING_*` helper functions in this OpenSSL build (partly
    /// pure preprocessor macros, partly not generated at all - `DEFINE_STACK_OF(X509)` is
    /// never called) and are therefore not callable from Swift. So go directly through the
    /// generic `OPENSSL_sk_*` functions on `OPENSSL_STACK`/`void*` instead.
    private static func extractSigner(from p7: UnsafeMutablePointer<PKCS7>) -> SMIMESigner {
        guard let signers = PKCS7_get0_signers(p7, nil, 0) else {
            return SMIMESigner(commonName: nil, email: nil)
        }
        defer { OPENSSL_sk_free(signers) }
        guard OPENSSL_sk_num(signers) > 0,
              let certRaw = OPENSSL_sk_value(signers, 0) else {
            return SMIMESigner(commonName: nil, email: nil)
        }
        let cert = OpaquePointer(certRaw)

        var commonName: String?
        if let name = X509_get_subject_name(cert) {
            var buffer = [CChar](repeating: 0, count: 256)
            if X509_NAME_get_text_by_NID(name, NID_commonName, &buffer, Int32(buffer.count)) > 0 {
                commonName = String(cString: buffer)
            }
        }

        var addresses: [String] = []
        if let emails = X509_get1_email(cert) {
            for index in 0..<OPENSSL_sk_num(emails) {
                guard let raw = OPENSSL_sk_value(emails, index) else { continue }
                addresses.append(String(cString: raw.assumingMemoryBound(to: CChar.self)))
            }
            X509_email_free(emails)
        }

        var seen = Set<String>()
        return SMIMESigner(
            commonName: commonName,
            email: addresses.first,
            emails: addresses.map { $0.lowercased() }.filter { seen.insert($0).inserted }
        )
    }
}
