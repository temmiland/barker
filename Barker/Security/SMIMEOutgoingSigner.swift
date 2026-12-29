import Foundation
import OpenSSL

enum SMIMESigningError: LocalizedError {
    case invalidP12
    case wrongPassphrase
    case unsupportedEncryption
    case signingFailed

    var errorDescription: String? {
        switch self {
        case .invalidP12: return String(localized: "Die Datei ist kein gültiges S/MIME-Zertifikat (.p12/.pfx).")
        case .wrongPassphrase: return String(localized: "Das Passwort für das Zertifikat ist falsch.")
        case .unsupportedEncryption:
            return String(localized: "Die Verschlüsselung dieser Zertifikatsdatei wird nicht unterstützt.")
        case .signingFailed: return String(localized: "Die Nachricht konnte nicht signiert werden.")
        }
    }
}

/// Display info of an own certificate imported for signing - counterpart to
/// `SMIMESigner` in SMIMEVerifier.swift (there: info about the signer of an incoming mail).
struct SMIMECertInfo: Equatable {
    var commonName: String?
    var email: String?
    var notAfter: Date?

    var displayName: String { commonName ?? email ?? String(localized: "Unbekannt") }
}

/// Produces outgoing S/MIME signatures (RFC 8551, `multipart/signed`) with a locally
/// imported certificate+key (.p12/.pfx), via OpenSSL's PKCS12/PKCS7 functions -
/// counterpart to SMIMEVerifier (there: verify others' signatures; here: produce one's own).
/// iOS offers no public high-level API for this.
enum SMIMEOutgoingSigner {
    /// Parses a .p12/.pfx and returns display info for confirmation before saving -
    /// throws on wrong password or invalid file.
    static func inspect(p12Data: Data, passphrase: String) throws -> SMIMECertInfo {
        let identity = try parse(p12Data: p12Data, passphrase: passphrase)
        defer { identity.free() }
        return info(for: identity.cert)
    }

    /// Signs a finished MIME entity (see `RFC5322MessageBuilder.bodyEntity`) and
    /// returns the `multipart/signed` MIME block (RFC 1847/8551) including its own
    /// Content-Type header - the outer envelope headers (From/To/Subject/...) are added
    /// separately by RFC5322MessageBuilder. The entity sets its own Content-Type and
    /// Content-Transfer-Encoding instead of letting PKCS7_TEXT set them - this way what
    /// gets signed is exactly defined, independent of OpenSSL defaults.
    static func signedBodyPart(entity contentData: Data, p12Data: Data, passphrase: String) throws -> Data {
        let identity = try parse(p12Data: p12Data, passphrase: passphrase)
        defer { identity.free() }

        return try contentData.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Data in
            guard let base = buffer.baseAddress,
                  let contentBio = BIO_new_mem_buf(base, Int32(buffer.count)) else {
                throw SMIMESigningError.signingFailed
            }
            defer { BIO_free(contentBio) }

            // The chain goes along: recipients only have the root certificates, and without
            // the intermediate in between they can't tell that the signature is trusted.
            guard let p7 = PKCS7_sign(
                identity.cert, identity.pkey, identity.chain, contentBio, Int32(PKCS7_DETACHED)
            ) else {
                throw SMIMESigningError.signingFailed
            }
            defer { PKCS7_free(p7) }

            // The content BIO is read again for the plaintext part of the multipart/signed
            // output - back to the start, PKCS7_sign has already consumed it once.
            // BIO_reset is a function-like macro (a BIO_ctrl wrapper) and therefore not
            // directly callable from Swift - use BIO_ctrl itself with BIO_CTRL_RESET (1)
            // instead.
            guard BIO_ctrl(contentBio, 1, 0, nil) >= 0 else { throw SMIMESigningError.signingFailed }

            guard let outBio = BIO_new(BIO_s_mem()) else { throw SMIMESigningError.signingFailed }
            defer { BIO_free(outBio) }

            guard SMIME_write_PKCS7(outBio, p7, contentBio, Int32(PKCS7_DETACHED)) == 1 else {
                throw SMIMESigningError.signingFailed
            }

            var dataPtr: UnsafeMutablePointer<CChar>?
            let length = withUnsafeMutablePointer(to: &dataPtr) { ptr in
                BIO_ctrl(outBio, BIO_CTRL_INFO, 0, ptr)
            }
            guard length > 0, let dataPtr else { throw SMIMESigningError.signingFailed }
            return withCRLF(UnsafeRawBufferPointer(start: dataPtr, count: Int(length)))
        }
    }

    /// OpenSSL ends the lines it writes itself (part headers, boundaries, signature) in a
    /// bare LF, which mail may not contain (RFC 5322 §2.3) and some servers refuse. The
    /// signed content already has CRLF throughout, so the signature isn't affected.
    private static func withCRLF(_ bytes: UnsafeRawBufferPointer) -> Data {
        var result = Data(capacity: bytes.count + bytes.count / 32)
        var start = 0
        while let lineFeed = bytes[start...].firstIndex(of: 0x0A) {
            let hasCR = lineFeed > 0 && bytes[lineFeed - 1] == 0x0D
            result.append(contentsOf: bytes[start..<(hasCR ? lineFeed - 1 : lineFeed)])
            result.append(contentsOf: [0x0D, 0x0A])
            start = lineFeed + 1
        }
        result.append(contentsOf: bytes[start...])
        return result
    }

    // MARK: - PKCS12

    /// Older exports - macOS's own `openssl` (LibreSSL), Keychain Access, older Windows -
    /// encrypt the certificate bag with 40-bit RC2, which OpenSSL 3 only offers through
    /// its legacy provider. The package builds that provider in, but nothing loads it.
    /// `retain_fallbacks` keeps the default provider available next to it (#104).
    private static let legacyProviderLoaded: Bool = OSSL_PROVIDER_try_load(nil, "legacy", 1) != nil

    private struct SigningIdentity {
        let cert: OpaquePointer
        let pkey: OpaquePointer
        /// `STACK_OF(X509)` with the file's other certificates, nil if it has none.
        let chain: OpaquePointer?

        func free() {
            X509_free(cert)
            EVP_PKEY_free(pkey)
            SMIMEOutgoingSigner.freeCertificates(chain)
        }
    }

    /// `sk_X509_pop_free` is a macro and not callable from Swift.
    private static func freeCertificates(_ stack: OpaquePointer?) {
        guard let stack else { return }
        while let cert = OPENSSL_sk_pop(stack) { X509_free(OpaquePointer(cert)) }
        OPENSSL_sk_free(stack)
    }

    private static func parse(p12Data: Data, passphrase: String) throws -> SigningIdentity {
        _ = legacyProviderLoaded
        return try p12Data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> SigningIdentity in
            guard let base = buffer.baseAddress,
                  let bio = BIO_new_mem_buf(base, Int32(buffer.count)) else {
                throw SMIMESigningError.invalidP12
            }
            defer { BIO_free(bio) }
            guard let p12 = d2i_PKCS12_bio(bio, nil) else {
                throw SMIMESigningError.invalidP12
            }
            defer { PKCS12_free(p12) }

            // Checked on its own first: PKCS12_parse fails the same way for a wrong
            // passphrase and for a cipher it can't decrypt, and the two need different
            // advice.
            if PKCS12_mac_present(p12) == 1 {
                var macValid = passphrase.withCString { cPass in
                    PKCS12_verify_mac(p12, cPass, -1)
                }
                // "No password" exists in two encodings; PKCS12_parse tries both as well.
                if macValid != 1, passphrase.isEmpty { macValid = PKCS12_verify_mac(p12, nil, 0) }
                guard macValid == 1 else { throw SMIMESigningError.wrongPassphrase }
            }

            var pkey: OpaquePointer?
            var cert: OpaquePointer?
            var chain: OpaquePointer?
            let result = passphrase.withCString { cPass in
                PKCS12_parse(p12, cPass, &pkey, &cert, &chain)
            }
            guard result == 1 else { throw SMIMESigningError.unsupportedEncryption }
            // Readable, but without the private key or its certificate.
            guard let pkey, let cert else {
                X509_free(cert)
                EVP_PKEY_free(pkey)
                freeCertificates(chain)
                throw SMIMESigningError.invalidP12
            }
            return SigningIdentity(cert: cert, pkey: pkey, chain: chain)
        }
    }

    private static func info(for cert: OpaquePointer) -> SMIMECertInfo {
        var commonName: String?
        if let name = X509_get_subject_name(cert) {
            var buffer = [CChar](repeating: 0, count: 256)
            if X509_NAME_get_text_by_NID(name, NID_commonName, &buffer, Int32(buffer.count)) > 0 {
                commonName = String(cString: buffer)
            }
        }

        var email: String?
        if let emails = X509_get1_email(cert) {
            if OPENSSL_sk_num(emails) > 0, let firstRaw = OPENSSL_sk_value(emails, 0) {
                email = String(cString: firstRaw.assumingMemoryBound(to: CChar.self))
            }
            X509_email_free(emails)
        }

        var notAfter: Date?
        if let na = X509_get0_notAfter(cert), let generalized = ASN1_TIME_to_generalizedtime(na, nil) {
            let length = Int(generalized.pointee.length)
            if length > 0, let dataPtr = generalized.pointee.data {
                let raw = dataPtr.withMemoryRebound(to: UInt8.self, capacity: length) { ptr in
                    Data(bytes: ptr, count: length)
                }
                if let str = String(data: raw, encoding: .ascii) {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyyMMddHHmmss'Z'"
                    formatter.timeZone = TimeZone(identifier: "UTC")
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    notAfter = formatter.date(from: str)
                }
            }
            ASN1_STRING_free(generalized)
        }

        return SMIMECertInfo(commonName: commonName, email: email, notAfter: notAfter)
    }
}
