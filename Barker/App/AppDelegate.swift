import UIKit
import os
import UserNotifications

/// Registers with Apple for push notifications (JMAP PushSubscription ->
/// Barker push relay -> APNs). Both the visible notification for new mail and
/// the PushVerification confirmation are no longer built by the app itself, but by the
/// NotificationServiceExtension directly from the (equally reliable for both)
/// alert push. A pure UIKit AppDelegate side door for an app otherwise purely
/// driven by the SwiftUI lifecycle - @UIApplicationDelegateAdaptor in
/// BarkerApp.swift hooks it in.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(
                identifier: KeychainStore.mailPreviewCategory, actions: [], intentIdentifiers: []
            ),
            UNNotificationCategory(
                identifier: MessageReminderStore.categoryIdentifier, actions: [], intentIdentifiers: []
            ),
        ])
        // A unit-test host has no accounts to push for, and a permission prompt would
        // only sit on top of the test run.
        if !AppRuntime.isHostingTests, PushRelaySettings.load().url != nil {
            Self.requestPushRegistration()
        }
        return true
    }

    static func requestPushRegistration() {
        #if DEBUG
        // For automated simulator testing (see -autoOpenInbox etc.): the system permission
        // prompt would otherwise block, as a native UIAlertController, any further UI
        // interaction, which cannot be dismissed via simctl/debug args.
        guard !ProcessInfo.processInfo.arguments.contains("-skipPushPermission") else { return }
        #endif
        Task {
            let granted: Bool
            do {
                granted = try await UNUserNotificationCenter.current()
                    .requestAuthorization(options: [.alert, .sound, .badge])
            } catch {
                // Swallowed before, which hid that push never started on the Mac (#104).
                Logger.push.error("Mitteilungs-Berechtigung fehlgeschlagen: \(String(describing: error), privacy: .private)")
                return
            }
            guard granted else {
                Logger.push.notice("Mitteilungen nicht erlaubt - keine Push-Registrierung")
                return
            }
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await AppState.shared?.registerPush(deviceToken: token) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Logger.push.error("APNs-Registrierung fehlgeschlagen: \(String(describing: error), privacy: .private)")
    }

    #if targetEnvironment(macCatalyst)
    /// Set once the app has actually reached the foreground (`scenePhase == .active`
    /// in `BarkerApp`, which is guaranteed to run before any window the user could
    /// close exists) - guards `didDiscardSceneSessions` below against firing on a
    /// *launch-time* discard of a stale session from a previous run (Apple's docs:
    /// this delegate method also runs "shortly after your app finishes launching"
    /// for sessions that were not restored), where `connectedScenes` can still be
    /// momentarily empty before the new main scene finishes connecting. Without this
    /// guard that moment reads exactly like "the user closed the last window" and
    /// quits the app before its UI ever appears (#87 follow-up).
    static var hasBecomeActiveOnce = false

    /// Real Mac apps quit once their last window closes unless they opt out of it
    /// (like Mail/Safari do to stay reachable from the Dock) - Barker didn't opt
    /// out, but Catalyst doesn't do this on its own the way AppKit's
    /// `applicationShouldTerminateAfterLastWindowClosed` does (#87). Catalyst tears
    /// a window's scene session down immediately on close (no background
    /// multitasking to preserve, unlike iOS), so this fires right then; once no
    /// scene - main window or the settings window - is left connected, there is
    /// nothing left to come back to.
    ///
    /// `exit(0)` is an immediate, hard process kill rather than a graceful
    /// shutdown - there is no Catalyst equivalent of AppKit's
    /// `applicationShouldTerminateAfterLastWindowClosed` / `NSApp.terminate` to hook
    /// a clean async wind-down into here. An in-flight local-first write (a
    /// context-menu "Alle als gelesen markieren", say) can get cut off mid-flight
    /// as a result, same as the process dying for any other reason - every such
    /// write goes through the same SQLite-backed outbox the rest of the
    /// offline-first sync already relies on being crash-safe (see
    /// `MailStore.enqueue`/README's "outbox that replays changes once back
    /// online"), so that class of write tolerates it.
    ///
    /// The Mac-only mailbox rename/delete/subscribe actions (#87) do *not* go
    /// through that outbox, though - they call the JMAP client directly, so a kill
    /// mid-request drops the change with no local record and no retry. Narrowed,
    /// not solved: `connectedScenes` can go empty for an instant while a second
    /// scene (the settings window, say) is still mid-connect rather than because
    /// the user actually quit, so this re-checks after a beat instead of trusting
    /// the first empty reading - which also shrinks the window during which one of
    /// those three actions could be caught mid-flight, without actually closing it.
    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        guard Self.hasBecomeActiveOnce, application.connectedScenes.isEmpty else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard application.connectedScenes.isEmpty else { return }
            exit(0)
        }
    }
    #endif

    /// This method is called in addition to the NotificationServiceExtension when an
    /// alert push arrives while the app is already running in the foreground/background -
    /// there, only refresh mailboxes/badge, no longer generate a separate notification.
    /// PushVerification codes (RFC 8620 §7.2.2) have, since 2026-08-29, been caught
    /// exclusively by the extension (which is guaranteed to run for every alert push, even
    /// with the app terminated by the user - unlike the earlier silent path) and confirms
    /// them directly; a second attempt from here would only needlessly race it for the
    /// one-time code.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Logger.push.debug("Remote-Push empfangen: \(String(describing: userInfo), privacy: .private)")
        Task {
            await AppState.shared?.refreshOnRemoteWake()
            completionHandler(.newData)
        }
    }

    /// Only called while the app is in the foreground - exactly then everything is
    /// already visible live anyway (EventSource updates, see AppState.startLiveUpdates), an
    /// additional notification would just be noise. In the background/with the app closed
    /// this method does not run at all - there iOS shows the notification prepared by the
    /// NotificationServiceExtension completely normally.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        guard notification.request.content.categoryIdentifier == MessageReminderStore.categoryIdentifier else {
            completionHandler([])
            return
        }
        Task {
            await MessageReminderStore.shared.markDelivered(
                notificationId: notification.request.identifier
            )
        }
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let notification = response.notification
        let content = notification.request.content
        if content.categoryIdentifier == KeychainStore.mailPreviewCategory {
            // A link tapped in the preview, which can't open it itself.
            let keychain = KeychainStore(accessGroup: KeychainStore.sharedAccessGroup)
            if let url = keychain.takePreviewLink(notificationId: notification.request.identifier) {
                UIApplication.shared.open(url)
            }
            completionHandler()
            return
        }
        guard content.categoryIdentifier == MessageReminderStore.categoryIdentifier,
              let accountId = content.userInfo[MessageReminderStore.accountIdKey] as? String,
              let emailId = content.userInfo[MessageReminderStore.emailIdKey] as? String else {
            completionHandler()
            return
        }

        Task {
            let target = MessageReminderTarget(accountId: accountId, emailId: emailId)
            await MessageReminderStore.shared.markDelivered(notificationId: notification.request.identifier)
            await MessageReminderStore.shared.queueNavigation(to: target)
            await AppState.shared?.openPendingMessageReminder()
            completionHandler()
        }
    }
}
