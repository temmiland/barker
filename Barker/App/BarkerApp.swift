import SwiftUI
import UserNotifications

@main
struct BarkerApp: App {
    @StateObject private var app = AppState()
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        #if targetEnvironment(macCatalyst)
        workspaceScene.commands { MacMailMenu() }
        WindowGroup(String(localized: "Einstellungen"), id: "settings") {
            SettingsWindowView()
                .environmentObject(app)
        }
        .defaultSize(width: SettingsWindowView.size.width, height: SettingsWindowView.size.height)
        .windowResizability(.contentSize)
        #else
        workspaceScene
        #endif
    }

    private var workspaceScene: some Scene {
        WindowGroup {
            if AppRuntime.isHostingTests {
                // Only a host for BarkerTests: no bootstrap, no accounts, no sync.
                Text(verbatim: "BarkerTests")
            } else {
                RootView()
                    .environmentObject(app)
                    .tint(.primary)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard !AppRuntime.isHostingTests else { return }
            switch newPhase {
            case .active:
                app.startLiveUpdates()
                app.renewPushSubscriptionsIfNeeded()
                Task { await app.refreshMailboxes() }
                // Safety net for the blank placeholders the notification extension
                // couldn't take away itself (#58) - see removeSuppressedNotifications.
                Task { await UNUserNotificationCenter.current().removeSuppressedNotifications() }
                #if targetEnvironment(macCatalyst)
                // Arms the quit-on-last-window-close guard in AppDelegate (#87) -
                // see its doc comment for why this can't just check
                // `connectedScenes` on its own.
                AppDelegate.hasBecomeActiveOnce = true
                #endif
            case .background:
                app.stopLiveUpdates()
                // A shake tomorrow morning shouldn't undo a deletion from today.
                app.discardUndoable()
                // Clean up on leaving: evicts bodies and attachments over budget.
                Task.detached(priority: .utility) { await SyncEngine.shared.housekeeping() }
            case .inactive:
                break
            @unknown default:
                break
            }
        }

    }
}

struct RootView: View {
    @EnvironmentObject private var app: AppState
    @State private var restoredCompose: RestoredCompose?

    var body: some View {
        Group {
            switch app.phase {
            case .loading:
                ProgressView()
            case .loggedOut:
                LoginView()
            case .loggedIn:
                if PlatformLayout.usesColumns {
                    MailWorkspaceView()
                } else {
                    MailboxListView()
                }
            }
        }
        .originApprovalAlert(
            email: app.originApprovalRequest.flatMap { app.account(id: $0.accountId)?.email } ?? "",
            origins: app.originApprovalRequest?.origins
        ) { approved in
            if let request = app.originApprovalRequest { app.answerOriginApproval(request, approved: approved) }
        }
        .onChange(of: app.canRestoreDraft, initial: true) { _, canRestore in
            if canRestore, restoredCompose == nil { restoredCompose = app.takeRestorableDraft() }
        }
        .sheet(item: $restoredCompose) { compose in
            ComposeView(restoring: compose, clients: app.clientsById)
                .environmentObject(app)
        }
        .task {
            ShakeDetector.start()
            await app.bootstrap()
            await app.openPendingMessageReminder()
            #if DEBUG && !targetEnvironment(macCatalyst)
            if ProcessInfo.processInfo.arguments.contains("-layoutLandscape") {
                for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
                }
            }
            #endif
        }
    }
}
