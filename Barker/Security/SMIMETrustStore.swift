import Foundation
import OpenSSL
import os

/// Loads the bundled Mozilla CA bundle (`cacert.pem`) once into an OpenSSL
/// `X509_STORE`, against which `SMIMEVerifier` checks signature certificates.
/// Deliberately no reference to the iOS system trust store - OpenSSL's PKCS7
/// verification needs its own store, independent of `Security.framework`.
final class SMIMETrustStore: @unchecked Sendable {
    static let shared = SMIMETrustStore()

    /// `X509_STORE*` - `nil` if the bundle is missing or could not be loaded.
    /// `SMIMEVerifier` treats this as "trust cannot be determined", not a crash.
    private(set) var native: OpaquePointer?

    private init() {
        guard let path = Bundle.main.path(forResource: "cacert", ofType: "pem") else {
            Logger.smime.fault("SMIMETrustStore: cacert.pem nicht im Bundle gefunden")
            return
        }
        guard let store = X509_STORE_new() else {
            Logger.smime.fault("SMIMETrustStore: X509_STORE_new fehlgeschlagen")
            return
        }
        let result = path.withCString { cPath in
            X509_STORE_load_locations(store, cPath, nil)
        }
        guard result == 1 else {
            Logger.smime.fault("SMIMETrustStore: cacert.pem konnte nicht geladen werden")
            X509_STORE_free(store)
            return
        }
        native = store
    }

    deinit {
        if let native {
            X509_STORE_free(native)
        }
    }
}
