# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-29

- Fixed a crash on the Mac when opening a new message or a reply. Sheets now receive the app's
  state explicitly, including those for moving mail, mailboxes and accounts.
- Mac Catalyst now uses a native window toolbar and resizable mailbox, message and reading panes.
- The Mac settings window has compact pages for general preferences, mailboxes, appearance,
  signatures, accounts and offline storage. General preferences include a live message preview.

- Configure a self-hosted push relay under Manage Accounts. The relay URL and registration
  token are stored in the local Keychain. Clearing the URL switches push off.
- Save offline message changes and their outbox entries in the same SQLite transaction.
- Offline changes stay queued when the server is temporarily unavailable or limits the rate.
  They used to be dropped as if the server had refused them for good
- Moving a mail to another account no longer leaves a second copy there when the import's
  outcome could not be saved or the server's answer got lost

- Push recovers on its own after the device gets a new APNs token or the push relay loses
  its data. Barker only registered accounts without a subscription, so existing ones kept
  pointing at a registration that no longer reached the device. Needs a relay with
  `/status` to notice lost relay data; a new token is noticed with any relay.
- A push subscription confirmed while Barker is in memory no longer counts as unconfirmed
  and is no longer replaced every time Barker is opened after ten minutes.

### Security

- A link tapped in the notification preview opens in the browser. It used to load the web
  page inside the preview. Holding a link down there no longer loads its page either
- A signed mail can no longer show someone else's text under a genuine signature. Mail that
  can be read in more than one way is reported as invalid
- A mail made for it could freeze Barker for minutes when opened
- Printing and PDF export no longer follow a redirect in a mail, and never run its scripts
- The password only goes to the server entered for the account - same scheme, host and
  port. A session or a redirect naming another server used to be enough to have it sent
  there. Providers that spread their service over several servers still work: Barker shows
  the addresses and asks before it sends the password to them, and each approval can be
  withdrawn in the account's settings
- S/MIME certificates and the push relay token are now stored where only the app can read
  them. They were meant to be, but ended up in the Keychain group shared with the two
  notification extensions. Existing entries are moved at the next launch
- An account with notifications switched off no longer shows mail previews when a push for
  it still arrives, for example because unsubscribing had failed
- Mail servers no longer get the device's `identifierForVendor`. Push subscriptions carry a
  random id per account instead (RFC 8620 §7.2.1). Existing subscriptions are replaced
- Updated OpenSSL from 3.6.2 to 3.6.5. 3.6.2 has a use-after-free in `PKCS7_verify()`
  (CVE-2026-45447), which checks the signature of every signed mail that is opened, so a
  crafted mail could crash the app or worse
- The password only goes to HTTPS addresses, also when the server's session names a plain
  HTTP address for its API, uploads, downloads or event stream
- S/MIME certificates and push relay settings no longer move to another device through an
  encrypted backup. After setting up a new device, import and enter them again
- Credentials only travel over plain HTTP to this machine itself (`localhost`, `127.x`,
  `[::1]`, as the bundled mock server uses). Any host *starting* with "localhost" or
  "127." used to qualify. They also no longer follow a redirect from HTTPS down to HTTP
- Diagnostics no longer write mail addresses, push ids, server errors or push payloads
  out in full: logging goes through the system log with those values redacted by default
- Removing an account also removes its S/MIME certificate from the device. The private key
  and its passphrase used to stay in the Keychain, and came back into use when the same
  account was added again
- A signed mail only gets the trusted seal when the certificate belongs to its sender.
  Signature and certificate chain were checked, but not whose address the certificate
  vouches for, so anyone with a valid certificate for their own address could sign a mail
  in someone else's name and show the blue seal. Such mail is now marked as signed but
  not trusted, naming both addresses
- Checking a signature and exporting a display problem always use the source of the mail on
  screen. When moving on to the next mail while the previous one was still downloading, the
  export could contain the previous mail and the signature check could judge it instead
- Embedded images are limited to 10 MB each and 20 MB per mail, in the notification preview
  to 1 MB and 2 MB. They used to be loaded without any limit, so a mail with huge images could
  end the app or the preview. Larger ones are listed with the attachments
- Signed mail no longer lets header values start headers of their own. Subject, display
  names, addresses and the message ids of the mail being replied to went into the raw
  message unfiltered as long as they were plain ASCII, so a line break in any of them -
  say, in the subject of a mail being answered - could add a header such as `Bcc:`.
  Display names with commas or quotes are now quoted, so "Doe, John" stays one recipient
- The reading pane no longer runs JavaScript from mails. Every other script in a mail's
  HTML - inline `<script>`, event handlers like `onerror` - used to run as in a browser,
  while the notification preview already had it switched off. Barker's own layout
  measurement keeps working. The pane also no longer lets a mail navigate away from
  itself: a meta refresh, a submitted form or a frame pointing at a web page used to
  replace the mail with a page of the sender's choosing inside the reading pane; tapped
  links still open in Safari
- Remote images in mails are blocked by default, along with remote styles, fonts and media.
  They used to load on opening, which told the sender when a mail was read and from which
  IP address. "Load Images" above the mail loads them for that mail while it is open. The
  long-press and notification previews and the PDF export never load them

### Changed

- `scripts/test.sh` always tests against its own mock server and reports XCTest as blocked
  when port 8099 is in use. It used to reuse a running mock, even from an older checkout. It
  also shuts down the simulator it started
- Mail of an account removed on another device is deleted here once the account has been
  missing for 14 days
- Improved VoiceOver labels and support for larger text sizes
- Reworked mailbox search to match Apple Mail's layout and behavior: an adaptive
  bottom search bar, mailbox scope picker, highlighted top hits, typed suggestions,
  and a stable final result list after submitting (#17, #18)
- Renamed the project from "Midway" to "Barker" (bundle identifier, Keychain/App Group,
  push-relay domain and APNs topic, mock-server demo domain)
- Split the mock JMAP server from a single script into a package
  (`MockServer/mock_jmap_server/`)
- Removed the pre-filled default login server

### Added

- A mail being written survives the end of the app: its window opens again at the next
  launch, with text, recipients and attachments. If the app ended while sending or saving,
  Barker first asks the server, so a mail that did go out doesn't come back and no second
  draft appears. The saved content is deleted once the mail is sent, saved or discarded,
  and together with its account
- Compose can attach files: the paperclip adds photos and videos from the library or
  any file from Files, each listed above the body with its size and removable again.
  HEIC photos are converted to JPEG so every recipient can open them. Forwarding keeps
  the original's attachments without downloading them first - unless the sender is
  switched to another account, whose server can't see the original's blobs. Signed
  mail carries its attachments inside the signed `multipart/mixed`, and drafts save
  them too (#101)
- Sharing a selection of messages now asks what to share: their attachments, or the
  messages themselves as printed PDFs - one file per message, laid out exactly like
  the print action, inline images included. Bodies that aren't cached yet are fetched
  first, the selection may span accounts, and messages that could not be loaded are
  reported instead of silently missing (#84, #86)
- The sender avatar shows a brand mark instead of initials when the sender's domain
  belongs to a known provider: the brand's own colour on the circle and an SF Symbol
  as the glyph, for 61 brands across 86 domains. The mapping ships with the app rather
  than being fetched, so no favicon request tells a sender when their mail was read.
  Domains match on label boundaries only, so a lookalike domain cannot borrow a mark,
  and consumer mailbox providers stay unbranded, because mail from those comes from a
  person rather than from the provider. Every other sender keeps the grey initials
  avatar unchanged (#81)
- A combined "Alle Posteingänge" mailbox merges every account's inbox into one
  chronological list, including search, filters, selection, message actions, undo,
  pagination, and unread counts without treating same-valued JMAP ids from different
  accounts as the same message (#73)
- Nested mailboxes can be folded away: a chevron next to every mailbox that has
  children hides its whole subtree, not just the level below it, and each mailbox
  keeps its own folded state - re-opening a parent leaves a child that was folded
  folded. The state is remembered per account, alongside the collapsed state of the
  account section itself (#4)
- Shake to undo: a shake takes back the last action on a mail - marked read or
  unread, flagged or unflagged, deleted (moved to the trash), or moved to another
  mailbox - after asking first. Multi-select actions restore each mail's own previous
  state, and each mail's own original mailbox, rather than one value for all of them -
  which matters for a search across all mailboxes, whose results come from several. A permanent delete, of a mail already
  in the trash, cannot be taken back and clears the pending action instead of leaving
  the one before it to be undone by mistake (#70)
- Message reminders with quick presets or a custom date and time, persistent local
  notifications, and direct navigation back to the matching account and message (#56)
- Recipient suggestions in the compose To, Cc, and Bcc fields, ranked from previous
  correspondence and searchable by name or address (#8)
- `.gitignore` covering Xcode/Swift Package Manager build artifacts, per-user Xcode
  state, Python bytecode, and common macOS/Windows/Linux junk files
- A "Darstellungsproblem exportieren" action on the message detail view: describe what
  looks wrong about a mail's rendering and export it as a JSON file (raw message source
  plus the description), e.g. for later analysis (#33)
- A native print action for messages, including sender, recipients, date, subject and a
  light, width-fitted HTML or plain-text body (#57)
- Account credentials now sync across the devices on the same Apple ID via the iCloud
  Keychain: an account added on one device appears on the others without logging in
  again. Only credentials and a few small display preferences sync - push subscription
  bookkeeping and cached ids stay per-device, so two devices can't overwrite each other's
  push registration - and S/MIME certificates deliberately never leave the device they
  were imported on. Two consequences worth knowing: removing an account on one device
  removes it everywhere (that's simply how a synced Keychain item behaves), and after
  this migration an older build of Barker no longer finds the accounts, since it only
  looks in the non-synced Keychain namespace (#1)

### Fixed

- Deleting a mail found by searching from the trash moves it to the trash instead of
  destroying it when it is still in another mailbox
- Replying to or forwarding an HTML mail includes its whole text instead of a short preview,
  and forwarding keeps embedded images as attachments. Both wait for the complete mail and
  report an error if it can't be loaded
- Address fields accept pasted entries such as `Anna <anna@example.com>`. Signed mail could
  go to a wrong address made up of the name and the address
- Reply all shows everyone it goes to and leaves out duplicates and your own aliases.
  Replying to a mail you sent goes to its recipients
- Text in an open Compose window is no longer lost when a reminder is tapped, the mail behind
  it is moved, or a Mac toolbar button is pressed
- A draft is no longer saved without an attachment that failed to load
- Photos, audio and video placed between the text of a mail are now listed as attachments,
  as are embedded images the text doesn't refer to. Barker used to leave them out entirely
- Large attachments no longer fail after two minutes on a slow connection, and the live
  connection to the mail server no longer drops every two minutes
- Mails are no longer missing from a mailbox when others were deleted while it was first
  being read in, or when the server hands out smaller pages
- Deleted mails no longer reappear after a sync, and mails moved on another device leave
  their old list
- Changing several hundred mails at once works. Servers refused such a change as too large,
  and it was undone
- Changes still waiting to be sent no longer flip back in the list, and a change made while
  another is being sent goes out right away
- Moving a mail to another account no longer blocks all later changes if the mail was deleted
  elsewhere in the meantime
- Mailbox changes are no longer lost when the server only answers part of the request or
  reports them in several steps
- Changes to accounts made on another device are no longer overwritten, and removing an
  account no longer drops one that was just added elsewhere
- Migrating accounts from older versions keeps them if the Keychain refuses the write, and
  joins the lists of two devices instead of replacing one
- One unresponsive account no longer costs a notification its badge and preview
- Push stays registered through network failures, is renewed in time when the server grants
  less than a week, and comes back when notifications are switched off and on again quickly
- Changes made during a refresh or while the connection was down appear without waiting for
  the next one
- Tapping a reminder opens its mail right after launch instead of after the full sync
- Undo is available immediately, and a new selection survives an action still in progress
- Search results follow changes, and filters look through older mail as well
- An open mail shows changes to its flag and read state, and reports loading errors
- Cancelling sign-in no longer adds the account
- Signed mail includes the intermediate certificates from the .p12 file, so recipients can
  verify it. Long subjects and names with umlauts arrive intact, many recipients or a long
  thread no longer produce overlong header lines, and attached mails can be opened
- Barker says so when a certificate can't be saved
- Pictures in coloured areas no longer appear as negatives in dark mode, and embedded images
  show up even if the sender didn't mark them as inline
- Confirming a push subscription can no longer bring back a removed account or an old
  password. The notification extension wrote back the whole account list it had read
  before asking the mail server, and iCloud Keychain passed that on to other devices. It
  now only updates the push state of the account concerned
- Notifications name their account unambiguously. Two accounts on different servers can
  have the same JMAP ids, so the long-press preview could show the other account's mail,
  and reading a mail could remove the other account's notification
- A lost connection while sending no longer leads to the same mail going out twice, signed
  or not. Barker now asks the server whether the first attempt was accepted before it
  submits again, and says so when that can't be found out yet
- Forwarding attachments from another account stops with an explanation when that account
  has been removed. Its attachment ids used to go to the sending account's server, which
  could fail or attach a different file
- Compose says so when the sending account has been removed. Sending did nothing, and
  saving a draft closed the window without saving
- Removing an account while it is still syncing no longer leaves some of its mails behind
  in the offline cache
- Removing an account deletes its offline mails even if the app is closed right away or the
  deletion fails: it is tried again until it succeeds, at the latest at the next launch.
  Errors used to be ignored and the mails stayed on the device. A cached attachment also
  no longer drops out of the records while its file is still there
- Removing an account now says what it does: the account list syncs through iCloud
  Keychain, so the account is removed on the user's other devices too - the dialog used
  to say "from this device" only
- The long-press preview of a mail notification shows the mail the notification is about.
  It used to look up the newest unread mail instead, so with a newer mail in between, an
  older notification opened someone else's message. If the mail can no longer be loaded,
  the preview shows the notification's own subject and preview text
- An account's connection can be used from several places at once without a data race.
  The JMAP client's session and account id were written and read by concurrent requests
  without any synchronization (Thread Sanitizer confirmed it); they now sit behind a lock,
  concurrent first requests share one session discovery, and a failed discovery no longer
  leaves an anonymous session behind that later requests would use with an empty account id
- Push bookkeeping no longer writes to the wrong account. Switching notifications off,
  renewing or retrying a push subscription remembered the account's position in the list
  while waiting for the mail server; removing or reordering an account in that moment made
  the result land on a different account (wiping its push subscription) or crash
- Offline changes no longer get stuck behind one the server refuses. Marking read, moving
  or deleting a mail that another device had deleted in the meantime was retried forever,
  and every change queued after it for that account waited behind it - the status line
  kept saying "N Änderungen werden gesendet". A refused change is now dropped, and the
  mails it touched are re-read so the list shows what the server really has (a mail moved
  offline into a folder that no longer exists goes back where it is). A cross-account move
  whose source was already deleted elsewhere now counts as done instead of staying
  "temporarily duplicated" forever. Network failures still keep every change queued, in
  order
- Signed mail reaches its Bcc recipients. The signed path uploads a raw message without
  a Bcc header and let the server work out the recipients from the headers, so blind
  copies were silently never sent; the submission now names every recipient in its
  envelope. Replies sent signed also carry their `In-Reply-To`/`References` ids in angle
  brackets again, so the recipient's mail client threads them
- Push notifications on the Mac: both notification extensions now run in the App
  Sandbox there, which macOS requires of every app extension. Without it the system
  refused to launch them ("Security policy issue"), so incoming pushes - including
  the servers' PushVerification - were never handled and the Mac never got a working
  push subscription (#104)
- The Mac app reads its APNs environment from `Contents/embedded.provisionprofile`;
  it only looked for the iOS `embedded.mobileprovision`, so every Mac build guessed
  from the build configuration - wrong for a developer-signed Release build. A failed
  notification permission request is now logged instead of silently skipping push
  registration (#104)
- Compose checks attachments against the server's announced limits (`maxSizeUpload`,
  `maxSizeAttachmentsPerEmail`) when adding them and again before sending or saving,
  and says which file or limit is the problem - instead of a bare HTTP error once the
  upload had already started. Signed mail counts as one upload of the whole message.
  Sending and saving a draft now show the upload progress, and saving a draft waits
  for files still being read instead of leaving them out (#104)
- S/MIME certificates exported with the older RC2 encryption (macOS's own `openssl`,
  Keychain Access, older Windows exports) now import; they were rejected as a wrong
  passphrase. A wrong passphrase and an unsupported file now get separate messages (#104)
- The DEBUG automatic login (`-jmapHost …`) no longer writes to the Keychain. It
  started from an empty account list and saved it with only the test account, which
  replaced the real, iCloud-synced accounts on every device - also when the count
  stayed the same, which the shrink guard can't see (#104)
- Hardened the Keychain write that stores the accounts. It deleted the existing item
  before adding the new one and checked neither result, so a failed write left nothing
  behind at all - the next launch would have shown the login screen, with no error
  anywhere saying why. The new item is now created first and the stale one removed only
  afterwards, and a failure is logged instead of passing unnoticed. If iCloud Keychain
  is unavailable (switched off, or never enabled), the accounts are stored on the device
  only rather than not at all - they stop syncing across devices, they don't disappear
- Attachments now open under their own name in the preview. The offline cache wrote
  each one under an opaque cache id with no file extension, so QuickLook titled the
  preview with that id and, having nothing to infer the type from, treated every
  attachment as generic data. The cache id now names a directory of its own and the
  attachment keeps its real name inside it, and attachments the server sends without
  a usable name get one derived from their media type. Attachments already in the
  offline cache are moved over on their next open, so they don't have to be
  downloaded again (#71)
- Tapping the search field no longer freezes the app until iOS kills it. The bottom
  bar built its search field in two different branches of an `if`, so activating the
  search gave the field a new identity, tore the focused text field out of the
  responder chain and dropped the focus again - which deactivated the search, rebuilt
  the bar, and started over. The field now keeps one stable position in the bar across
  all of its states (#68)
- The search no longer shows a column of suggestions with no query behind them
  ("Absender:in enthält:", "Betreff enthält:", …) before anything is typed - the
  mailbox stays visible until there is something to suggest on, like in Apple
  Mail (#68)
- Deleting or moving a mail from the message view now moves on to the neighboring mail
  instead of dropping back to the list - the newer one while any exists, the older one
  otherwise. This applies at either edge of the list too (deleting the first or last
  loaded mail still jumps to whichever neighbor remains); only deleting the one
  remaining mail in an otherwise empty mailbox returns to the list. Applies to the
  trash button, "Bewegen", and the Junk/Archive actions alike (#15)
- A mail notification is now removed from the Notification Center once it no longer
  applies - deleted, marked read, or moved out of the inbox, whether done in Barker
  itself or in another session (e.g. on the Mac); previously it stuck around until the
  app was opened (#24)
- A status-change push from another session (e.g. an unread mail moved to trash on the
  Mac) no longer fires a spurious notification for an older, still-unread mail that
  happens to resurface as the newest inbox entry: "new mail" is now taken from the
  server's own `Email/changes` delta, so only mail actually created since the last
  push counts, and marking read/unread, deleting or moving can't be mistaken for an
  arrival (#2)
- Spam the server files straight into Junk no longer produces a bare "Barker"/"Neue
  Mail" notification - it never appears as newly created in the inbox, so the push is
  suppressed like any other non-arrival (#6)
- A push that carries no new mail - a status change from another session, or spam
  filed into Junk - no longer surfaces at all: it produces no banner, no sound and no
  screen wake, and is taken out of the notification list again. Previously any such
  push showed the relay's raw "Barker"/"Neue Mail" placeholder, because content handed
  back with an empty title makes iOS display the unmodified original (#6)
- The notification extension no longer runs out of its time budget on accounts it has
  to look at more than once: the badge count, the new-mail lookup and the
  notification-center cleanup now share one connection per account instead of opening
  three, which on timing out was another way the "Neue Mail" placeholder appeared
  (#6, #24)
- The app icon badge no longer gets stuck on a stale unread count after reading or
  deleting mail on another device: the app's own badge refresh, which runs alongside
  the notification extension's for the same push, now skips updating the badge
  entirely on any round where at least one account's live sync failed, instead of
  computing it from a mix of fresh and stale per-account counts and potentially
  overwriting an already-correct value (#27)
- The notification extension no longer occasionally falls back to the generic
  "Barker"/"Neue Mail" placeholder under real network conditions - the query added by
  #2's fix now only pays its extra cost on the rare push that actually needs it,
  instead of unconditionally on every push
- HTML mails with their own `@media (prefers-color-scheme: dark)` styling no longer
  render with broken/inverted colors in dark mode - the message WebView now always
  renders as light, so only Barker's own invert-based dark mode simulation applies (#39)
- HTML mails carrying their own `<meta viewport>` tag no longer occasionally cause the
  whole message to scale/zoom out instead of laying out at the device's width (#39)
- HTML mails whose own CSS sets `html`/`body { height: 100% }` no longer get stuck
  rendering in a tiny, separately-scrolling area instead of expanding to fit their
  content (#39)
- A message list row for a mail with no server-provided preview text no longer
  collapses to a noticeably shorter row than its neighbors (#39)
- Opening a mail under the "Ungelesen" filter no longer drops it out of the list the
  instant it's marked read - it now stays in place, like in Apple Mail, until the
  detail view is left again (#62)

[Unreleased]: https://github.com/temmiland/barker/compare/0.1.0...HEAD
[0.1.0]: https://github.com/temmiland/barker/releases/tag/0.1.0
