# Third-party notices

- **OpenSSL** is fetched at build time through [OpenSSL-Package](https://github.com/krzyzanowskim/OpenSSL-Package) by Marcin Krzyzanowski. OpenSSL is distributed under the [Apache License 2.0](https://github.com/openssl/openssl/blob/master/LICENSE.txt).
- **CA certificates** in [cacert.pem](Barker/Security/cacert.pem) come from [Mozilla NSS](https://github.com/mozilla-firefox/firefox/blob/release/security/nss/lib/ckfw/builtins/certdata.txt) via the [curl CA Extract bundle](https://curl.se/docs/caextract.html). See the [Mozilla Public License 2.0](https://www.mozilla.org/MPL/2.0/).
- **S/MIME test fixture** in BarkerTests uses a self-signed certificate for the built-in mock account. It is included to run the signing tests.
