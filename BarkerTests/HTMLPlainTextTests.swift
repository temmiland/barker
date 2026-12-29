import XCTest
@testable import Barker

/// The text and attachments a reply or forwarded mail takes over from the original.
final class HTMLPlainTextTests: XCTestCase {
    func testParagraphsListsAndLinksSurvive() {
        let html = """
        <html><head><title>T</title><style>p { color: red }</style></head><body>
        <!-- note --><h1>Hallo  Anna</h1><p>Erste<br>zweite
        Zeile</p><ul><li>eins</li><li><p>zwei</p></li></ul>
        <p>Mehr <a href="https://example.com/a?b=1&amp;c=2">hier</a>,
        <a href='https://www.example.com/'>example.com</a></p>
        <table><tr><td>A</td><td>B</td></tr><tr><td>C</td></tr></table>
        </body></html>
        """
        XCTAssertEqual(HTMLPlainText.convert(html), """
        Hallo Anna

        Erste
        zweite Zeile

        - eins
        - zwei

        Mehr hier <https://example.com/a?b=1&c=2>, example.com

        A B
        C
        """)
    }

    func testQuotesPreformattedTextAndEntities() {
        XCTAssertEqual(
            HTMLPlainText.convert("<p>Gr&uuml;&szlig;e &#8364;&#x35;&nbsp;&amp;lt; a &unknown; b & c</p>"),
            "Grüße €5 &lt; a &unknown; b & c"
        )
        XCTAssertEqual(
            HTMLPlainText.convert("Ja<blockquote>Frage<blockquote>Alt</blockquote></blockquote>Ende"),
            "Ja\n\n> Frage\n>\n>> Alt\n\nEnde"
        )
        XCTAssertEqual(HTMLPlainText.convert("<pre>a\n  b</pre>"), "a\n  b")
    }

    func testBrokenMarkupLosesNoText() {
        XCTAssertEqual(HTMLPlainText.convert("1 < 2 und <b>fett"), "1 < 2 und fett")
        XCTAssertEqual(HTMLPlainText.convert("<style>x<p>Text</p>"), "x\n\nText")
        XCTAssertEqual(HTMLPlainText.convert("<p title=it's>Text</p>"), "Text")
        XCTAssertEqual(HTMLPlainText.convert("Ende <a"), "Ende <a")
        XCTAssertEqual(HTMLPlainText.convert(""), "")
    }

    /// Such a mail lists its HTML part in `textBody`; only the preview used to be forwarded.
    func testHTMLOnlyMailIsQuotedInFull() {
        var email = Email(id: "m")
        email.preview = "Kurz"
        let html = EmailBodyPart(partId: "1", type: "text/html")
        let footer = EmailBodyPart(partId: "2", type: "text/plain")
        email.textBody = [html, footer]
        email.htmlBody = [html, footer]
        email.bodyValues = [
            "1": EmailBodyValue(value: "<p>Der ganze Text</p>"), "2": EmailBodyValue(value: "Listenfuß"),
        ]
        XCTAssertEqual(email.quotableText, "Der ganze Text\nListenfuß")
    }

    func testTextVersionIsPreferredUnlessEmpty() {
        var email = Email(id: "m")
        email.preview = "Kurz"
        email.textBody = [EmailBodyPart(partId: "1", type: "text/plain")]
        email.htmlBody = [EmailBodyPart(partId: "2", type: "text/html")]
        email.bodyValues = ["1": EmailBodyValue(value: "Text"), "2": EmailBodyValue(value: "<p>HTML</p>")]
        XCTAssertEqual(email.quotableText, "Text")
        email.bodyValues?["1"] = EmailBodyValue(value: " \n")
        XCTAssertEqual(email.quotableText, "HTML")
        email.bodyValues = nil
        XCTAssertEqual(email.quotableText, "Kurz")
    }

    func testForwardingKeepsEmbeddedImages() {
        let text = EmailBodyPart(partId: "1", blobId: "b1", type: "text/plain")
        let photo = EmailBodyPart(partId: "2", blobId: "b2", type: "image/jpeg", disposition: "inline")
        let logo = EmailBodyPart(partId: "3", blobId: "b3", type: "image/png", disposition: "inline", cid: "logo")
        let file = EmailBodyPart(partId: "4", blobId: "b4", type: "text/plain", disposition: "attachment")
        let signature = EmailBodyPart(partId: "5", blobId: "b5", type: "application/pkcs7-signature")
        var email = Email(id: "m")
        email.textBody = [text, photo]
        email.htmlBody = [text, photo]
        email.attachments = [logo, file, signature]
        XCTAssertEqual(email.forwardedParts.map(\.blobId), ["b3", "b4", "b2"])
    }
}
