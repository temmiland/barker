# Barker – Architecture

How the app is put together, which part owns what, and the rules the code follows.

## Targets

| Target | What it is | Composition root |
| --- | --- | --- |
| `Barker` | The app: SwiftUI on iPhone, iPad and Mac Catalyst ("Optimize for Mac") | `BarkerApp` (`Barker/App/BarkerApp.swift`) |
| `NotificationServiceExtension` | Turns the relay's placeholder push into a real notification, or suppresses it | `NotificationService` |
| `NotificationContentExtension` | Long-press preview of a mail notification | `NotificationViewController` |
| `BarkerTests` | XCTest bundle hosted by the app | – |

Code the extensions need lives in `Shared/`, a folder that belongs to the app and both
extensions; everything in `Barker/` is app-only. Which code runs where is therefore
visible in the folder structure rather than in target membership settings.

The only external dependency is OpenSSL (`krzyzanowskim/OpenSSL-Package`, app target
only), used for S/MIME, which iOS has no public high-level API for.

## Folders

```
Shared/                  app + both extensions; Foundation, Security, UserNotifications only
  JMAP/                  JMAPClient (transport, session, methods), +Sync, +PushSubscription, models,
                         CredentialOrigin (which servers may get the password)
  Accounts/              StoredAccount, KeychainStore (account formats and their migration)
  Push/                  PushProcessing (what a push means), DeliveredNotifications
  Mail/                  CIDImageResolver (embedded images and their size limits),
                         RemoteContentPolicy (blocks remote content in mail)
Barker/                  app only
  App/ State/ Store/ Networking/ Security/ Push/ Util/ Views/
NotificationServiceExtension/, NotificationContentExtension/   composition roots
BarkerTests/             XCTest, hosted by the app
MockServer/              Python JMAP mock for local runs and integration tests
```

## Layers

```
Views  ──▶  State  ──▶  Store  ──▶  JMAP client / Keychain
(SwiftUI)   (AppState,    (MailStore,    (JMAPClient, models,
             MessageList-   SyncEngine,    KeychainStore)
             Model, …)      outbox)
```

| Folder | Responsibility | Depends on |
| --- | --- | --- |
| `Barker/Views` | Presentation and all platform adaptation (column layout on iPad/Mac, Mac settings window, context menus) | State, models |
| `Barker/State` | UI-facing state and orchestration: accounts and their sessions, refresh, push bookkeeping, undo, message lists | Store, Networking, Security, Push |
| `Barker/Store` | SQLite cache (mailboxes, envelopes with FTS5, bodies, attachments), delta sync, outbox, cache budget | Networking (JMAP client), Foundation |
| `Shared/JMAP`, `Shared/Accounts` | JMAP over HTTP (RFC 8620/8621), Keychain account storage | Foundation, Security |
| `Shared/Push` | Push evaluation shared by the extensions and the app | `Shared/JMAP`, `Shared/Accounts`, UserNotifications |
| `Shared/Mail` | Rendering rules shared by the app and the notification preview | Foundation, `Shared/JMAP` |
| `Barker/Networking` | App-only additions: raw MIME for the signed path, attachment limits | `Shared/JMAP` |
| `Barker/Security` | S/MIME signing and verification | OpenSSL |
| `Barker/Push` | APNs registration, push relay client, message reminders | – |
| `Barker/App` | Composition root (`BarkerApp`), `AppDelegate` (APNs, Mac window lifecycle), `PlatformLayout` (columns vs. stack), `AppRuntime` | everything in `Barker/` |

Rules:

- Views don't talk to the mail server for new features; they go through `AppState` or a
  model (some older views still call a `JMAPClient` directly - tolerated, not extended).
- `Shared/` never imports SwiftUI or UIKit and never depends on `Barker/`; the extensions
  compile it on its own. Store code doesn't import SwiftUI either.
- `#if targetEnvironment(macCatalyst)` and idiom checks belong in views and the app
  delegate. Everything below the views is platform-neutral.

## Data flow

**Offline first.** Lists always read from the local SQLite cache (`MailStore`). The
network sync writes into that cache and posts `mailStoreDidChange`; open lists re-read.
Mail content (bodies, attachments) sits under a least-recently-used budget
(`CachePolicy`); envelopes are never evicted.

**Removing an account.** `MailStore.beginRemoval` refuses further writes for the account
and leaves a marker in `MailCache/PendingRemovals/`, before anything else happens.
`finishRemoval` then deletes the data and, last, the marker. While a marker exists, every
launch and every housekeeping run tries again. Adding the account again deletes the old
data first (`readmit`), so a late attempt never hits the new data. An attachment's row
only goes once its file is gone; files without a row are swept up by housekeeping.
An account missing from the synced list at every launch for 14 days, and at three launches
or more, is removed the same way (`markAbandonedAccounts`); an empty list never counts.

**Sync.** `SyncEngine` keeps a JMAP `state` per type and account: `Mailbox/changes` and
`Email/changes` deltas, with a full re-read when the server can no longer compute a delta.
Opening a mailbox back-fills its envelopes page by page and resumes where it stopped.
A delta and its state are committed together; a back-fill page overtaken by one is
requested again. Changes still in the outbox are applied on top of whatever the server sends.

**Changes.** Marking, flagging, moving and deleting are applied to the cache first, queued
in the outbox, and played to the server immediately when online. The outbox replays in
order: a transient failure (network, 5xx, `serverUnavailable`, …) stops the round and keeps everything queued;
a change the server refuses for good is dropped, and the mails it touched are re-read so
the cache shows what the server really has (`JMAPError.isPermanent`). Moving across
accounts is copy-then-delete: a marker saved before the import makes a retry look for the
copy in the target mailbox first, instead of importing it a second time.

**Sending** needs a connection. Unsigned mail goes through `Email/set` + `EmailSubmission`.
Signed mail is built as a raw MIME message (`RFC5322MessageBuilder`), signed with OpenSSL,
imported with `Email/import` and submitted with an explicit envelope (so Bcc recipients are
reached without appearing in the headers). Either way the mail is stored as a draft first
and then submitted by its id (`OutgoingSend`). If the answer to a submission is lost, a
retry asks the server what became of it before submitting anything; `ifInState` keeps an
attempt that is still on its way from landing next to the new one. A copy whose storing
wasn't confirmed is found again by its Message-ID, which Barker chooses beforehand.

**Mails being written** are saved in the cache database half a second after the last change
and whenever the app leaves the foreground (`ComposeAutosave`), together with the state of
any attempt to send or save them (`OutgoingSend.Record`, written before the request goes
out). At the next launch `AppState.loadRestorableDrafts` asks the server about such an
attempt and opens only what is really unfinished. The saved content belongs to the account
the window was opened in and to the sender's: removing either one deletes it.

**Links in the notification preview** never load there. The preview has iOS open them; if
that is refused, it leaves the link in the shared Keychain group and opens the app, which
then opens the link (`PreviewLink`).

**Push.** The app registers a JMAP PushSubscription whose URL points at the self-hosted
relay; the relay forwards a content-free placeholder through APNs. The service extension
then asks the mail server itself which mail is new (`Email/changes` since the last push it
processed) and personalizes or suppresses the notification. The relay and Apple never see
mail content. Whenever the app becomes active, `AppState.ensurePushSubscriptions()` checks
that each subscription still leads to this device (APNs token, relay registration) and
replaces it otherwise: the mail server alone can't tell a dead one from a working one.

## Persistence and compatibility

| Where | What | Notes |
| --- | --- | --- |
| Keychain, service `land.temmi.barker.account`, key `accounts` | Account credentials and small preferences | iCloud-synchronizable; shared access group with the extensions |
| Keychain, key `accounts-local` | Per-device push bookkeeping and cached ids | never synced |
| Keychain, key `smime-cert-<account>` | Imported S/MIME certificate (PKCS#12 + passphrase) | app's private access group, not readable by the extensions |
| Keychain, key `preview-link` | Link tapped in the notification preview, on its way to the app | shared access group; valid for a minute, deleted when read |
| Keychain, key `push-relay` | Push relay URL and registration token | app's private access group, not readable by the extensions |
| `Application Support/Barker/MailCache/mail.sqlite` (+ `Blobs/`) | Mail cache, outbox and mails being written | `PRAGMA user_version` migrations; new schema = new migration step |
| `Application Support/Barker/Push/registrations.json` | Random `deviceClientId` per account and the APNs token it was registered with | excluded from backups, so no two devices share an id |
| `UserDefaults` suite `group.land.temmi.barker` | Reading preferences | name kept for existing data |

The app alone writes the account list. `NotificationServiceExtension` only changes the push
fields of single accounts in `accounts-local`: it waits for the mail server in between, and
writing back its copy of the list could undo a removal or a new password on every device.
The app merges its own changes into what is stored (`AccountListMerge`), so that a change
from another device survives.

Legacy formats (single-account item, the unsplit pre-#1 list, items without access group)
are migrated on read in `KeychainStore.loadAccounts()`. None of these formats may change
without a read fallback for the old one. Certificates and relay settings that earlier
versions stored in the shared access group are moved by `KeychainStore.isolateSecrets()`.

## Concurrency

- `AppState`, `MessageListModel` and the views run on the main actor. After every `await`
  an account is looked up again by its id - never by a position taken before the
  suspension, since removing or reordering accounts can run in between.
- `MailStore` and `SyncEngine` are actors; every SQLite access goes through `MailStore`.
- `JMAPClient` is shared by everything talking to one account; its session state sits
  behind a lock, and concurrent first requests share one session discovery.
- Completion handlers the system hands over (notification service) are called exactly
  once, guarded by a lock.
- Refresh and push registration are single-flight: a second trigger joins the running
  one. One that knows of a change the running one may have missed is followed by a single
  further run, shared by everyone waiting.

## Security boundaries

- Mail HTML is rendered with content JavaScript disabled and cannot navigate the reading
  pane; tapped links open outside the app.
- Remote content in mail (images, styles, fonts, media) is blocked by a Content Security
  Policy (`RemoteContentPolicy`) in the reader, previews, print and PDF export. "Bilder
  laden" allows it for the open mail only.
- An S/MIME signature is only shown as trusted when the certificate belongs to the
  sender's address. No revocation checks (OCSP/CRL), first signer only.
- The push relay's URL and registration token are entered by the user and stored in the local
  Keychain. Like S/MIME certificates, they never leave the device they were entered on.
- `http://` is only used for exactly `localhost`, `127.x` or `[::1]` (the mock server);
  everything else goes over HTTPS. Credentials only go to the account's own origin
  (scheme, host and port) and to origins the user approved for that account
  (`CredentialPolicy`). That covers the addresses a JMAP session names and redirects
  alike. The app asks once; the extensions can't, so for them an unapproved origin is
  unreachable. Approvals sync with the account and can be withdrawn in its settings.
- Logging goes through `os.Logger` (subsystem `land.temmi.barker`); addresses, ids,
  payloads and server errors are logged as private, i.e. redacted by default.

## Testing

`scripts/test.sh` runs everything: Python checks of the string catalogs and SQL migration,
the XCTest bundle on an iOS simulator, and a Mac Catalyst build. Integration tests run
against the bundled mock JMAP server (`MockServer/`). An unreachable configured mock
fails the integration tests. While hosting tests the app skips bootstrap, Keychain writes
and push registration. See the [README](README.md) for the signed device workflow.
