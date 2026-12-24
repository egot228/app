import SwiftUI
import UIKit
import UserNotifications

@MainActor
final class PushManager: ObservableObject {
    static let shared = PushManager()
    @Published private(set) var message = "Уведомления можно включить на этом устройстве."
    private let api = DeviceAPI()
    var configured: Bool {
        guard let environment = Bundle.main.object(forInfoDictionaryKey: "TitanAPNsEnvironment") as? String else { return false }
        return ["development", "production"].contains(environment)
    }

    func requestPermission() async {
        guard configured else { return }
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            guard granted else { message = "Уведомления отключены в настройках iPhone."; return }
            message = "Подключаем уведомления…"
            UIApplication.shared.registerForRemoteNotifications()
        } catch { message = "Не удалось запросить разрешение на уведомления." }
    }

    func resumeIfAuthorized() async {
        guard configured else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func received(token: Data) async {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        guard let appID = Bundle.main.bundleIdentifier,
              let environment = Bundle.main.object(forInfoDictionaryKey: "TitanAPNsEnvironment") as? String else {
            message = "Не удалось настроить уведомления."; return
        }
        do {
            try await api.registerPushToken(hex, appID: appID, environment: environment)
            message = "Устройство зарегистрировано для уведомлений."
        } catch { message = "Не удалось подключить уведомления к серверу. Попробуйте позже." }
    }

    func registrationFailed() { message = "Не удалось зарегистрировать уведомления Apple. Проверьте подключение и настройки приложения." }
}

final class TitanAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in await PushManager.shared.received(token: deviceToken) }
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in PushManager.shared.registrationFailed() }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .badge])
    }
}

@main
struct TitanexVPNApp: App {
    @StateObject private var model = AppModel()
    @UIApplicationDelegateAdaptor(TitanAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.tunnel)
                .task {
                    do { try await model.tunnel.load() }
                    catch { model.connectionError = "Не удалось получить состояние VPN." }
                    await model.refresh()
                    await PushManager.shared.resumeIfAuthorized()
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active { Task { await model.refresh(); await PushManager.shared.resumeIfAuthorized() } }
                }
                .task(id: model.subscription?.expiresAt) {
                    guard let expiry = model.subscription?.expiresAt, let end = DeviceAPI.date(expiry) else { return }
                    while !Task.isCancelled {
                        let remaining = end.timeIntervalSinceNow
                        if remaining <= 0 {
                            await model.refresh()
                            model.expireIfNeeded()
                            return
                        }
                        try? await Task.sleep(nanoseconds: UInt64(min(remaining, 86400) * 1_000_000_000))
                    }
                }
        }
    }
}
