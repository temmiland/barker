"""Seed data: mailboxes, blobs, and demo mails."""

import struct
import zlib
from datetime import timedelta

from .config import NOW, USER


def iso(dt):
    return dt.replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def make_png(width, height, rgb):
    def chunk(tag, data):
        return (
            struct.pack(">I", len(data))
            + tag
            + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        )

    row = bytes([0]) + bytes(rgb) * width
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(row * height))
        + chunk(b"IEND", b"")
    )


MAILBOXES = [
    {"id": "mb-inbox", "name": "Inbox", "role": "inbox", "sortOrder": 0, "parentId": None},
    {"id": "mb-drafts", "name": "Drafts", "role": "drafts", "sortOrder": 1, "parentId": None},
    {"id": "mb-sent", "name": "Sent", "role": "sent", "sortOrder": 2, "parentId": None},
    {"id": "mb-junk", "name": "Junk", "role": "junk", "sortOrder": 3, "parentId": None},
    {"id": "mb-trash", "name": "Trash", "role": "trash", "sortOrder": 4, "parentId": None},
    {"id": "mb-archive", "name": "Archive", "role": "archive", "sortOrder": 5, "parentId": None},
    {"id": "mb-invoice", "name": "Invoices", "role": None, "sortOrder": 10, "parentId": None},
    # Subfolder - tests the tree display (indentation) in MailboxListView.
    {"id": "mb-invoice-2026", "name": "2026", "role": None, "sortOrder": 0, "parentId": "mb-invoice"},
    # Third level: collapsing a mailbox has to fold away everything below it, not just
    # the level directly underneath (#4).
    {"id": "mb-invoice-2026-q1", "name": "Q1", "role": None, "sortOrder": 0, "parentId": "mb-invoice-2026"},
]

BLOBS = {
    "blob-mockup": ("image/png", make_png(320, 200, (52, 120, 246))),
    "blob-notes": (
        "text/plain",
        "Barker Project\n==============\n\n- Finish JMAP client\n- Polish message list UI\n- Prepare TestFlight build\n".encode(),
    ),
    "blob-inline-logo": ("image/png", make_png(40, 40, (220, 50, 50))),
}
# Raw bytes uploaded via /upload/{accountId} (see JMAPClient.uploadBlob), e.g. an
# already-signed raw RFC 5322 message for Email/import (S/MIME send path). Kept
# separate from BLOBS, but both get searched together on download/import.
UPLOADED_BLOBS = {}

WELCOME_HTML = """
<div style="max-width:560px">
  <h2 style="color:#1c69d4">Welcome to your new mailbox!</h2>
  <p>Hi Demo User,</p>
  <p>your JMAP account is ready to go. A few things you can try right away:</p>
  <ul>
    <li><b>Read, reply to, and forward</b> emails</li>
    <li>Swipe messages into the <b>Trash</b></li>
    <li>Mark important ones with a <span style="color:#e8883a"><b>flag</b></span></li>
  </ul>
  <p style="background:#f2f6ff;padding:12px;border-radius:8px">
    Tip: use the filter icon in the bottom left to see only unread messages.
  </p>
  <p>Have fun!<br>Your Team</p>
</div>
"""

NEWSLETTER_HTML = """
<div style="max-width:560px">
  <h2 style="color:#c04b18">Cooking World Sunday Edition 🍳</h2>
  <p>This week: <b>no-cook summer cuisine</b> – five recipes for hot days.</p>
  <ol>
    <li>Gazpacho with roasted almonds</li>
    <li>Lemon couscous with mint</li>
    <li>Melon salad with feta</li>
    <li>Cold cucumber soup with dill</li>
    <li>Tomato bread salad</li>
  </ol>
  <p><a href="https://example.org/recipes">Read all recipes online</a></p>
  <p style="color:#888;font-size:12px">You're receiving this newsletter because you subscribed.</p>
</div>
"""

WIDE_TABLE_HTML = """
<div>
  <p>Order overview (deliberately too-wide table - tests wrap protection):</p>
  <table style="width:900px;border-collapse:collapse">
    <tr>
      <th style="border:1px solid #ccc;padding:6px">Item</th>
      <th style="border:1px solid #ccc;padding:6px">Qty</th>
      <th style="border:1px solid #ccc;padding:6px">Price</th>
      <th style="border:1px solid #ccc;padding:6px">Delivery Date</th>
      <th style="border:1px solid #ccc;padding:6px">Status</th>
    </tr>
    <tr>
      <td style="border:1px solid #ccc;padding:6px">Desk Lamp Model XL-2000</td>
      <td style="border:1px solid #ccc;padding:6px">2</td>
      <td style="border:1px solid #ccc;padding:6px">$49.90</td>
      <td style="border:1px solid #ccc;padding:6px">08/02/2026</td>
      <td style="border:1px solid #ccc;padding:6px">Shipped</td>
    </tr>
  </table>
  <div style="width:900px;background:#eee;padding:8px;margin-top:12px">
    This fixed 900px-wide block should not extend past the screen edge.
  </div>
</div>
"""

INLINE_IMAGE_HTML = """
<div>
  <p>Best regards,</p>
  <img src="cid:logo1@mock" alt="Logo" style="width:40px;height:40px">
  <p>Your Support Team</p>
</div>
"""

EMAILS = {}


def add_email(eid, mailbox, sender_name, sender_mail, subject, text, when,
              html=None, seen=True, flagged=False, draft=False,
              to=None, attachments=None, thread=None):
    keywords = {}
    if seen:
        keywords["$seen"] = True
    if flagged:
        keywords["$flagged"] = True
    if draft:
        keywords["$draft"] = True
    EMAILS[eid] = {
        "id": eid,
        "blobId": f"raw-{eid}",
        "threadId": thread or f"th-{eid}",
        "mailboxIds": {mailbox: True},
        "keywords": keywords,
        "hasAttachment": bool(attachments),
        "from": [{"name": sender_name, "email": sender_mail}],
        "to": to or [{"name": "Demo User", "email": USER}],
        "cc": [],
        "bcc": [],
        "replyTo": [],
        "subject": subject,
        "receivedAt": iso(when),
        "sentAt": iso(when),
        "messageId": [f"<{eid}@mock.barker.app>"],
        "text": text,
        "html": html,
        "attachments": attachments or [],
    }


add_email(
    "m1", "mb-inbox", "Anna Miller", "anna.miller@example.com",
    "Weekend BBQ Planning",
    "Hey!\n\nHow does Saturday look for you? We wanted to fire up the grill around 5pm. "
    "Bring your famous pasta salad if you can - it was gone in minutes last time.\n\n"
    "Let me know if you're coming.\n\nBest,\nAnna",
    NOW - timedelta(hours=2), seen=False,
)
add_email(
    "m2", "mb-inbox", "City Library", "loans@example-library.org",
    "Your Loan Period Is Ending Soon",
    "Hello,\n\nthe loan period for 2 items ends on 07/27/2026:\n\n"
    "- \"Swift for Professionals\" (non-fiction)\n- \"The Goldfinch\" (novel)\n\n"
    "You can renew the items online or at the library.\n\n"
    "Best regards,\nYour City Library",
    NOW - timedelta(hours=4), seen=False,
)
add_email(
    "m3", "mb-inbox", "Lisa Bowman", "lisa.bowman@example.com",
    "Photos from the Hike",
    "Hi,\n\nfinally getting around to writing you. The photos from the weekend turned out really great! "
    "I'll upload them to our shared album tonight.\n\n"
    "The view from the summit was spectacular. Next time we're definitely taking the cable car down though. :)\n\nBest,\nLisa",
    NOW - timedelta(hours=7), seen=False, flagged=True,
)
add_email(
    "m4", "mb-inbox", "Team Barker", "hallo@barker.app",
    "Welcome to Your New Mailbox",
    "Welcome! Your JMAP account is ready to go.",
    NOW - timedelta(days=1, hours=3), html=WELCOME_HTML,
)
add_email(
    "m5", "mb-inbox", "Max Weber", "max.weber@example-agency.com",
    "Re: Barker Project Status",
    "Hi,\n\nattached is the current draft for the home screen and my notes from the last call. "
    "The message list already looks a lot like the original - nice work!\n\n"
    "Let's hop on a quick call Thursday.\n\nBest,\nMax",
    NOW - timedelta(days=1, hours=6),
    attachments=[
        {"partId": None, "blobId": "blob-mockup", "size": len(BLOBS["blob-mockup"][1]),
         "name": "Mockup.png", "type": "image/png", "disposition": "attachment", "cid": None},
        {"partId": None, "blobId": "blob-notes", "size": len(BLOBS["blob-notes"][1]),
         "name": "Notes.txt", "type": "text/plain", "disposition": "attachment", "cid": None},
    ],
)
add_email(
    "m6", "mb-inbox", "Cooking World Newsletter", "newsletter@example-cooking.com",
    "No-Cook Summer Cuisine – 5 Recipes",
    "This week: no-cook summer cuisine.",
    NOW - timedelta(days=3, hours=2), html=NEWSLETTER_HTML,
)
add_email(
    "m7", "mb-inbox", "Dr. Feld Dental Practice", "practice@example-dental.com",
    "Appointment Reminder: Cleaning",
    "Dear Patient,\n\nthis is a reminder of your appointment for a professional teeth cleaning "
    "on Tuesday, 07/28/2026 at 2:30pm.\n\nPlease cancel at least 24 hours in advance "
    "if you're unable to make it.\n\nBest regards,\nDr. Feld's Practice Team",
    NOW - timedelta(days=5, hours=1),
)
add_email(
    "m8", "mb-inbox", "Example City Registration Office", "appointments@example-city.gov",
    "Your Appointment on July 30",
    "Hello,\n\nyour ID renewal appointment is confirmed: 07/30/2026, 9:15am, Counter 4.\n\n"
    "Please bring a biometric passport photo.\n\nYour Registration Office",
    NOW - timedelta(days=12),
)
add_email(
    "s1", "mb-sent", "Demo User", USER,
    "Re: Weekend BBQ Planning",
    "Hi Anna,\n\nSaturday sounds great, I'm in! I'll bring the pasta salad.\n\nSee you then,\nDemo",
    NOW - timedelta(hours=1),
    to=[{"name": "Anna Miller", "email": "anna.miller@example.com"}],
    thread="th-m1",
)
add_email(
    "d1", "mb-drafts", "Demo User", USER,
    "Vacation Ideas",
    "Notes:\n- Baltic Sea or Alps?\n- 2 weeks in September\n- vacation rental with a view",
    NOW - timedelta(days=2), draft=True,
    to=[{"name": "Lisa Bowman", "email": "lisa.bowman@example.com"}],
)
add_email(
    "j1", "mb-junk", "Prize Center", "info@example-prizes.example",
    "YOU'VE WON!!!",
    "Click NOW to claim your prize!!!",
    NOW - timedelta(days=1), seen=False,
)
add_email(
    "t1", "mb-trash", "Cooking World Newsletter", "newsletter@example-cooking.com",
    "BBQ Special in June",
    "Our BBQ special: marinades, sides, and more.",
    NOW - timedelta(days=20),
)
add_email(
    "r1", "mb-invoice", "Example City Utilities", "billing@example-utilities.com",
    "Your July 2026 Installment Bill",
    "Dear Customer,\n\nyour installment bill for July 2026 is $89.00. "
    "The amount will be debited on 08/01/2026.\n\nBest regards,\nYour Utilities Provider",
    NOW - timedelta(days=6),
)
add_email(
    "m9", "mb-inbox", "Kessler Law Office", "office@example-law.com",
    "Signed Contract Documents",
    "Dear Sir or Madam,\n\nplease find attached the digitally signed documents as discussed.\n\n"
    "Best regards,\nDr. Kessler",
    NOW - timedelta(days=1, hours=1), seen=False,
    # S/MIME signature part (RFC 1847 multipart/signed) - no real blob stored: triggers
    # verification in the client, which then lands on .invalid for lack of a raw-m9
    # blob (see the README test-fixture note on the MessageDetailView verification plan).
    attachments=[
        {"partId": None, "blobId": "blob-smime-sig", "size": 0,
         "name": "smime.p7s", "type": "application/pkcs7-signature", "disposition": "attachment", "cid": None},
    ],
)
add_email(
    "m10", "mb-inbox", "Example Online Shop", "orders@example-shop.example",
    "Your Order Has Shipped",
    "Tests wrap protection for overly wide HTML mail (see HTML body).",
    NOW - timedelta(days=1, hours=8), html=WIDE_TABLE_HTML,
)
add_email(
    "m11", "mb-inbox", "Demo User", USER,
    "Re: Weekend BBQ Planning",
    "Sounds good, I'm in!\n\n"
    "On 08/04/2026, Anna Miller <anna.miller@example.com> wrote:\n\n"
    "> How does Saturday look for you? We wanted to fire up the grill around 5pm.\n"
    "> Bring your famous pasta salad if you can - it was gone in minutes last time.\n"
    ">\n"
    "> > Original message from Max:\n"
    "> > Should we offer vegetarian options this year too?\n",
    NOW - timedelta(days=1, hours=9),
)
add_email(
    "m12", "mb-inbox", "Example Support Inc.", "support@example-support.example",
    "Your Inquiry #4711",
    "Tests embedded inline images (see HTML body) instead of showing them as an attachment.",
    NOW - timedelta(days=1, hours=10), html=INLINE_IMAGE_HTML,
    attachments=[
        {"partId": None, "blobId": "blob-inline-logo", "size": len(BLOBS["blob-inline-logo"][1]),
         "name": "logo1.png", "type": "image/png", "disposition": "inline", "cid": "logo1@mock"},
    ],
)


def _synthesize_raw_message(msg):
    """A minimal but valid RFC 5322 message for `msg`, so `/download/.../{blobId}`
    (JMAPClient.downloadBlob) has something real to serve for it - needed for the
    cross-account move (#11), which downloads a mail's own raw form to re-upload and
    `Email/import` it into the target account. Every seeded mail gets one except `m9`,
    whose whole point is a *missing* raw-m9 blob (see the S/MIME note above)."""
    from_addr = (msg["from"][0]["email"] if msg["from"] else None) or "unknown@example.com"
    to_addrs = ", ".join(a["email"] for a in (msg.get("to") or []) if a.get("email")) or USER
    lines = [
        f"From: {from_addr}",
        f"To: {to_addrs}",
        f"Subject: {msg['subject']}",
        f"Date: {msg['receivedAt']}",
        f"Message-Id: {msg['messageId'][0]}",
        "MIME-Version: 1.0",
        "Content-Type: text/plain; charset=utf-8",
        "",
        msg.get("text") or "",
    ]
    return ("message/rfc822", "\r\n".join(lines).encode("utf-8"))


for _eid, _msg in EMAILS.items():
    if _eid != "m9":
        BLOBS[f"raw-{_eid}"] = _synthesize_raw_message(_msg)
