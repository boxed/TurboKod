import ActivityKit
import SwiftUI
import UIKit
import UserNotifications

/// The phone's push tokens, registered with every Mac it's connected to
/// (`register_push`), for the Mac app to tell it when Claude needs it
/// (`ClaudePush` in app/swift): the device token, for alerts; the token
/// that starts the Live Activity (`ClaudeAttributes`); and the running
/// activity's own, for its updates. The device token also gets the Mac's
/// silent pushes for the projects widget (`WidgetStore`).
@MainActor
final class PushRegistry {
    static let shared = PushRegistry()
    var deviceToken = ""
    var startToken = ""
    var activityToken = ""
    /// What each Mac (by host id) was last sent, so a change goes out once.
    private var sent: [UUID: [String]] = [:]

    /// The phone, as the Mac keeps its tokens.
    static let phone = UIDevice.current.identifierForVendor?.uuidString ?? "phone"
    #if DEBUG
    static let env = "sandbox"
    #else
    static let env = "production"
    #endif

    /// Ask to notify, get the tokens, and keep watching for new ones.
    func start(app: UIApplication) {
        // Whatever the answer: the widget's silent pushes don't need a yes.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            Task { @MainActor in app.registerForRemoteNotifications() }
        }
        if #available(iOS 17.2, *) {
            Task {
                for await data in Activity<ClaudeAttributes>.pushToStartTokenUpdates {
                    startToken = data.hex
                    sync()
                }
            }
        }
        Task {
            for activity in Activity<ClaudeAttributes>.activities { watch(activity) }
            for await activity in Activity<ClaudeAttributes>.activityUpdates { watch(activity) }
        }
    }

    /// A Live Activity (one the Mac started): its token, and when it ends.
    private func watch(_ a: Activity<ClaudeAttributes>) {
        Task {
            for await data in a.pushTokenUpdates {
                activityToken = data.hex
                sync()
            }
        }
        Task {
            for await state in a.activityStateUpdates where state == .ended || state == .dismissed {
                if activityToken == a.pushToken?.hex || a.pushToken == nil {
                    activityToken = ""
                    sync()
                }
            }
        }
    }

    /// Send the tokens to every Mac connected that hasn't got them.
    func sync() {
        for c in Connections.shared.live() { Task { await send(to: c) } }
    }

    func send(to c: Connection) async {
        let tokens = [deviceToken, startToken, activityToken]
        guard tokens.contains(where: { !$0.isEmpty }), sent[c.host.id] != tokens, let remote = c.remote else { return }
        sent[c.host.id] = tokens
        do {
            _ = try await remote.registerPush([
                "phone": Self.phone, "device": deviceToken, "start": startToken, "activity": activityToken,
                "env": Self.env, "topic": Bundle.main.bundleIdentifier ?? "",
            ])
        } catch {
            sent[c.host.id] = nil
        }
    }

    /// A new connection (or a reconnect) to `c`: send it the tokens again.
    func connected(_ c: Connection) {
        sent[c.host.id] = nil
        Task { await send(to: c) }
    }
}

/// The device token and notifications shown while the app is open.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ app: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Not under the tests: no prompt over the test host.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            MainActor.assumeIsolated { PushRegistry.shared.start(app: app) }
        }
        return true
    }

    func application(_ app: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        MainActor.assumeIsolated {
            PushRegistry.shared.deviceToken = token.hex
            PushRegistry.shared.sync()
        }
    }

    /// A Mac's projects and bells, for the widget: a silent push, or along
    /// with an alert.
    func application(_ app: UIApplication, didReceiveRemoteNotification info: [AnyHashable: Any],
                     fetchCompletionHandler done: @escaping (UIBackgroundFetchResult) -> Void) {
        done(WidgetStore.received(info) ? .newData : .noData)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// A notification tapped: the Mac's "keychain locked" opens its unlock.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if info["kind"] as? String == "keychain" {
            let host = info["host"] as? String ?? ""
            Task { @MainActor in NotificationRoute.shared.keychain = KeychainRequest(host: host) }
        }
        done()
    }
}

/// Where a tapped notification takes the app.
@MainActor
final class NotificationRoute: ObservableObject {
    static let shared = NotificationRoute()
    /// A Mac's keychain to unlock (`KeychainUnlockScreen`).
    @Published var keychain: KeychainRequest?

    /// The Mac's "keychain locked" alerts, once it's unlocked.
    static func clearKeychainAlerts() {
        Task {
            let center = UNUserNotificationCenter.current()
            let ids = await center.deliveredNotifications()
                .filter { $0.request.content.threadIdentifier == "keychain" }
                .map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
