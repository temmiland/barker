import XCTest
@testable import Barker

enum TestFixtures {
    /// `Fixtures/smime-test.p12`: a throwaway, self-signed certificate for
    /// `demo@barker.app` (passphrase `barker-test`, legacy RC2 encryption as macOS's own
    /// `openssl` writes it). It signs test mail and nothing else.
    ///
    /// `smime-chain.p12`: same passphrase and address, but issued by "Barker Test
    /// Intermediate", which is in the file too and was issued by "Barker Test Root".
    static func smimeCertificate(_ name: String = "smime-test") throws -> SMIMECertRecord {
        let url = try XCTUnwrap(Bundle(for: BundleToken.self).url(forResource: name, withExtension: "p12"))
        let p12 = try Data(contentsOf: url)
        let info = try SMIMEOutgoingSigner.inspect(p12Data: p12, passphrase: "barker-test")
        return SMIMECertRecord(
            p12Data: p12, passphrase: "barker-test",
            commonName: info.commonName, email: info.email, notAfter: info.notAfter
        )
    }

    private final class BundleToken {}
}
