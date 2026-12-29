<!--
  Barker
  Copyright (c) 2026 temmiland

  Licensed under the GNU Affero General Public License (AGPL) Version 3.0;
  you may not use this file except in compliance with the License.
  You may obtain a copy of the License at:
    - https://www.gnu.org/licenses/agpl-3.0.html
-->

# 📣 Barker

[![License](https://img.shields.io/badge/license-AGPL--3.0-blue)](./LICENSE)
[![Swift](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)](https://swift.org)
[![Platform](https://img.shields.io/badge/platform-iOS%20%7C%20iPadOS%20%7C%20Mac%20Catalyst-lightgrey?logo=apple&logoColor=white)](https://developer.apple.com/ios/)

> A mail client for iPhone, iPad and Mac (Catalyst), built in SwiftUI, that speaks only **JMAP** (RFC 8620 Core + RFC 8621 Mail + Submission) — no IMAP, no vendor SDKs.

Barker is a learning project: a complete, working mail client of manageable size, with
its design decisions written down. See [ARCHITECTURE.md](ARCHITECTURE.md) for the design and [SECURITY.md](SECURITY.md) for private vulnerability reporting.

## ✨ Features

- 📥 **Multiple accounts** — any number of JMAP accounts, credentials in the Keychain, single-account installs migrate automatically
- 🗂️ **Mailbox overview** — combined inbox and every account's own inbox listed up top, one section per account below with role mapping to friendly names, unread counts, parallel refresh
- 📝 **Edit mailboxes** — use “Postfächer bearbeiten” in the overview menu to hide/show folders and edit custom folder names or parents; deletion requires confirmation, protects role folders and rejects folders with children. Changes require a connection; hidden folders remain available as move targets.
- 📋 **Message list** — Mail-style unread dot/flags/paperclip, pull-to-refresh, paging, local + server-side search, filter sheet
- 👉 **Swipe gestures** — read/unread, trash, flag
- 📖 **Message detail** — HTML in a WKWebView without the mail's own JavaScript, remote images blocked until you load them, attachments with QuickLook, auto-mark-as-read, move between mailboxes
- 📴 **Offline-first** — full local message index (SQLite + FTS5), budgeted body/attachment cache, an outbox that replays changes once back online
- 🔄 **Delta sync** — pulls only what changed since the last known state, falls back to a full reload if the server can't compute a delta
- 🔔 **Push notifications** — an optional self-hosted relay bridges JMAP push to APNs; the real subject/sender is fetched on-device afterwards, never sent through Apple's push servers as plaintext
- 🔏 **S/MIME verification** — real PKCS7 signature + certificate chain checks, with a seal icon instead of a raw `.p7s` attachment
- ✍️ **Compose / Reply / Reply All / Forward** — quoting, subject prefixes, per-message sender account, draft discard/save flow, attachments from Photos or Files (forwarding keeps the original's attachments; also in signed mail)
- ⚙️ **In-app settings** — message previews (0–5 lines), signature for all accounts, HTML dark-mode colors and sender exceptions, account management and offline storage; open Settings from the Mac toolbar or the mailbox overview’s overflow menu on iPhone and iPad
- 🌐 **German and English** — follows the app language configured in iOS, including notification extensions, errors, print headers and compose quotes; dates use the device’s regional formats

## 🚀 Getting Started

### 1. Clone the repository

```bash
git clone https://github.com/temmiland/barker.git
cd barker
```

### 2. Build & run

Open `Barker.xcodeproj` in Xcode 26 or later (this snapshot is tested with Xcode 27.3), pick the
`Barker` scheme, run on Simulator or device (pick a signing team for a real device). The
only dependency, [`krzyzanowskim/OpenSSL-Package`](https://github.com/krzyzanowskim/OpenSSL-Package)
for S/MIME, is resolved by Xcode automatically.

```bash
xcodebuild -project Barker.xcodeproj -scheme Barker -sdk iphonesimulator -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

### Signing for a device or your own fork

In Xcode's Signing & Capabilities, select your Apple Developer team and use bundle
identifiers you control for Barker and both extensions. Enable Push Notifications
for the app if you plan to use a relay. Keep the shared Keychain group consistent
across all three targets. Its prefix follows the signing team. If your account has
a legacy App Identifier Prefix, use the matching prefix in the three
`KeychainAccessGroup` Info.plist entries and in the app's `KeychainPrivateAccessGroup` too.

The simulator workflow below uses mock credentials. Test account persistence,
iCloud Keychain, APNs and signed sending against a real JMAP server on a signed
device build.

### Optional push notifications

In Barker, open **Settings → Manage Accounts → Push relay**. On Mac, use **Settings → Accounts → Push relay** or press **Command+,** to open Settings. Enter the HTTPS base URL and your relay's
registration token (`REGISTRATION_TOKEN` for the Barker relay). These values are
stored together in the local Keychain. Clear the URL to turn push off.

The client expects bearer-authenticated `POST /subscribe` with a JSON body containing
`deviceToken` and `apnsEnvironment` (`sandbox` or `production`). The relay returns
`subscriptionId` and a public HTTPS `url` for JMAP web push. Barker also calls
`POST /unsubscribe/{subscriptionId}` and, optionally, `POST /status` with
`subscriptionId` and `deviceToken`, answered by `{"registered": true}` or `false`. With
it, Barker registers again when the relay has lost the device. Configure the relay's APNs topic for your
app's bundle identifier. Keep the APNs signing key on the relay.

## 🧪 Local mock server

No real JMAP server needed — a bundled mock serves a seeded mailbox:

```bash
cd MockServer && python3 -m mock_jmap_server
```

With the mock running, launch Barker on the iPhone simulator from Xcode and sign in
with server `127.0.0.1:8099`, email `demo@barker.app` and password `demo`. Set
`MOCK_FAIL_WRITES=1` to make every write fail, for testing the offline outbox.
`MOCK_MAX_UPLOAD` and `MOCK_MAX_ATTACHMENTS` (octets) lower the announced attachment
limits, for testing Compose's size checks.
`NSAllowsLocalNetworking` in `Config/Info.plist` allows the `http://localhost`
connection; real servers always run over HTTPS.

## ✅ Tests

One command runs every automated check and reports each separately:

```bash
scripts/test.sh              # Python checks, XCTest on an iOS simulator, Mac Catalyst build
scripts/test.sh --tsan       # the same with Thread Sanitizer
```

GitHub Actions runs the same checks unsigned with Xcode 26.3, plus Release builds, for every
pull request and every push to `main`
([`.github/workflows/ci.yml`](.github/workflows/ci.yml)); the logs are attached to each run.
A run that passes also offers `Barker-iOS-unsigned.zip` (an `.ipa`) and
`Barker-macOS-unsigned.zip` under **Artifacts** for 90 days (GitHub login required). They are
unsigned: the `.ipa` has to be signed with your own certificate before a device installs it.

- `BarkerTests/` is an XCTest target hosted by the app (`xcodebuild test -scheme Barker`).
  While hosting tests the app skips bootstrap, Keychain and push registration entirely.
- Integration tests talk to the mock server above; `scripts/test.sh` starts its own and
  passes its address as `TEST_RUNNER_BARKER_MOCK_JMAP`. Stop a mock you started yourself
  first: it may run older code, so with port 8099 in use the script reports XCTest as
  **blocked**. Without the address those tests are reported as **skipped**, never as passed.
- `Tests/*.py` check the string catalogs, the shipped SQL migration and the mock server.
- Set `BARKER_SIMULATOR_ID` to pick a simulator; by default the first iPhone simulator that
  isn't running is used (the test host replaces an installed Barker on it) and shut down
  again afterwards.

## 🌐 Localization

To check English, add `-AppleLanguages (en) -AppleLocale en_US` to the Xcode scheme's launch arguments. For German, use `-AppleLanguages (de) -AppleLocale de_DE`. Relaunch the app after changing the language. When launching with `simctl`, quote the language list, for example `-AppleLanguages '(en)'`.

Translations live in each target's `Localizable.xcstrings`. After adding shared JMAP error/model strings, update the app and both extension catalogs. `Tests/test_localization.py` validates translation coverage within the catalogs, format arguments, plural rules and shared extension messages; `BarkerTests/LocalizationTests.swift` checks real bundle lookups against the catalog compiled into the app. Both run as part of `scripts/test.sh` (see above).

## 🎛️ Debug launch arguments (DEBUG builds only)

| Argument | Effect |
| --- | --- |
| `-jmapHost <host> -jmapEmail <mail> -jmapPass <pw>` | Automatic login on launch; these accounts stay in memory and never touch the Keychain |
| `-jmapHost2/-jmapEmail2/-jmapPass2` | Adds a second account directly |
| `-autoOpenInbox` | Opens the first account's inbox |
| `-autoOpenUnifiedInbox` | Opens the combined inbox for all accounts |
| `-autoSearch <query>` / `-autoSubmitSearch <query>` | Opens the inbox search in suggestion/final-result mode |
| `-autoOpenEmail [subject substring]` | Opens the first matching message |
| `-autoSelectMessages` | Opens message selection and selects the first two messages |
| `-autoExportAttachments` | Selects every message with attachments and shares them |
| `-autoExportSelectionAsPDF` | Selects the first three messages and shares them as printed PDFs |
| `-autoSelectAcrossAccounts` | Selects one message per account in the combined inbox |
| `-autoCrossAccountMove` | Moves the first message into another account's Archive |
| `-autoMessagePreview [subject substring]` | Presents the first matching message's long-press preview |
| `-autoReply` / `-autoMessageActions` / `-autoPrint` | Replies to the opened message / opens its action sheet / opens the print dialog |
| `-autoReminder` / `-autoScheduleReminder` | Opens the reminder sheet / schedules a reminder for the opened message |
| `-autoCompose` / `-autoComposeExpanded` / `-autoComposeFilled` / `-autoComposeDiscardDialog` / `-autoComposeCancelEmpty` | Compose sheet in various states |
| `-autoComposeAttachments` | Opens compose with two attachments already added |
| `-autoComposeSend` / `-autoComposeSaveDraft` | Sends / saves as draft shortly after compose opens, through Compose's own checks |
| `-autoComposeSuggestions` | Opens compose with a focused recipient query and visible suggestions |
| `-autoFilter` / `-autoFilterSheet` | Enables/opens the filter sheet |
| `-autoCollapseMailboxes` | Folds away the children of every mailbox that has any |
| `-autoEditMailboxes` | Opens mailbox editing with all account sections and folders expanded |
| `-autoShake` | Stands in for the shake gesture: waits for an undoable action, then raises the undo alert |
| `-autoManageAccounts` / `-autoStorageSettings` | Opens the respective settings screen |
| `-autoSettings` | Opens the central settings screen |
| `-autoSendTest` | Sends a test mail with a small text attachment after login |
| `-autoSendSignedTest -p12Path <file> -p12Pass <pw>` | Sends a signed test mail with this certificate after login |
| `-apnsEnvironment sandbox\|production` | Overrides the auto-detected APNs environment |

## 🖥️ iPad and Mac layout

On iPad, Barker uses a three-column `NavigationSplitView`: mailboxes, message list,
then the reading pane. Narrow iPad windows collapse to the selected column with
system back/sidebar navigation. iPhone retains its navigation stack. Mailbox and
message selections include the account identity; the list and reading pane share
one model, including for the combined inbox. Changing mailboxes clears the message
selection. Reminder links open their mailbox and message in the corresponding columns.

Search and message actions sit above the content in the column layout. Without a
selected message, reply/move/delete are disabled; composing remains available.
Command-N composes a message; Command-Option-Up/Down navigates between messages.

Choose **My Mac (Mac Catalyst)** with the Barker scheme to build the Mac app.
The app enables Apple's [Optimize Interface for Mac mode](https://developer.apple.com/documentation/uikit/choosing-a-user-interface-idiom-for-your-mac-app),
using Mac control sizing and appearance. This is a Catalyst app, sharing the UIKit
mail renderer and notification extensions with iPad.

The column navigation is covered by `BarkerTests/MailWorkspaceTests.swift`.

For simulator layout checks, combine the existing mock-login arguments with
`-autoOpenInbox`, optionally `-autoOpenEmail`, and `-layoutLandscape` (Debug/iPad).
Check an empty reading pane, a selected message, account/mailbox switching,
combined inboxes, searching, moving/deleting the selected row, and a narrow window.
For an ad-hoc Mac smoke test, set `BARKER_TEST_STORAGE_DIRECTORY` to a temporary
absolute directory (Debug only) and use the mock-login arguments. This isolates
mail storage from real accounts; an ad-hoc signature does not validate shared
Keychain access, push delivery, or persistence with distribution signing.

## ⚠️ Stalwart quirks (already handled)

- Drops the `Authorization` header on the `/.well-known/jmap` → `/jmap/session` redirect → re-attached by `AuthRedirectDelegate`
- Wrong credentials return an anonymous 200 session instead of a 401 → detected as a failed sign-in
- Rejects the legal JSON escape `\/` with `400 notRequest` → requests serialize with `.withoutEscapingSlashes`

## 🐛 Known Limitations (v1)

- No thread collapsing, Basic Auth only
- Composing/sending requires a connection (the outbox only covers changes to existing messages)
- Sent as `text/plain` (attachments go alongside it in a `multipart/mixed`)
- Envelopes capped at 20,000 per mailbox; larger mailboxes miss their oldest messages offline
- S/MIME: no decryption of encrypted mail, no OCSP/CRL checks, first signer only, static CA bundle

## 📋 Changelog

See [CHANGELOG.md](CHANGELOG.md).

## 📝 License

Copyright (c) 2026 Temmi Pietsch (temmiland). Barker is licensed under the **GNU Affero General Public License v3.0**. See [LICENSE](./LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
