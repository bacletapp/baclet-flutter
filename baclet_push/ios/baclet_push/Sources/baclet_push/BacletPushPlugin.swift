import Flutter
import UIKit
import UserNotifications

public class BacletPushPlugin: NSObject, FlutterPlugin {
    /// The one that answers, when an app has several Flutter engines.
    private static weak var current: BacletPushPlugin?

    private let channel: FlutterMethodChannel
    private var listening = false
    private var waiting: [String: String]?
    private var askingToken: [FlutterResult] = []

    private init(channel: FlutterMethodChannel) {
        self.channel = channel
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "baclet_push", binaryMessenger: registrar.messenger())
        let plugin = BacletPushPlugin(channel: channel)
        if current == nil { current = plugin }
        registrar.addMethodCallDelegate(plugin, channel: channel)
        registrar.addApplicationDelegate(plugin)
        // Since Flutter 3.38, a tap that starts the app comes with the scene. Older versions do not have this.
        let addScene = NSSelectorFromString("addSceneDelegate:")
        if registrar.responds(to: addScene) { _ = registrar.perform(addScene, with: plugin) }
        // Flutter's app delegate hands notifications on to its plugins, once iOS knows about it.
        let center = UNUserNotificationCenter.current()
        if center.delegate == nil { center.delegate = UIApplication.shared.delegate as? UNUserNotificationCenterDelegate }
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "info":
            result(["package": Bundle.main.bundleIdentifier ?? "", "name": UIDevice.current.name])
        case "listen":
            Self.current = self
            listening = true
            result(waiting)
            waiting = nil
        case "permission":
            askPermission(result)
        case "token":
            askingToken.append(result)
            UIApplication.shared.registerForRemoteNotifications()
        case "deleteToken":
            UIApplication.shared.unregisterForRemoteNotifications()
            result(nil)
        case "openSettings":
            guard let settings = URL(string: UIApplication.openSettingsURLString) else { return result(false) }
            UIApplication.shared.open(settings, options: [:]) { opened in result(opened) }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func askPermission(_ result: @escaping FlutterResult) {
        // An iPhone asks once in the app's life.
        let answer = { (granted: Bool) in
            DispatchQueue.main.async { result(["granted": granted, "canAskAgain": false]) }
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in answer(granted) }
            case .denied:
                answer(false)
            default:
                answer(true)
            }
        }
    }

    // MARK: Token

    public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        let asking = askingToken
        askingToken = []
        for result in asking { result(token) }
        if asking.isEmpty && listening { channel.invokeMethod("onToken", arguments: token) }
    }

    public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        let asking = askingToken
        askingToken = []
        let why = "This iPhone gave no push token. In Xcode, add the Push Notifications capability to the app, and sign it with your Apple Developer account. \(error.localizedDescription)"
        for result in asking { result(FlutterError(code: "no_token", message: why, details: nil)) }
    }

    // MARK: Notifications

    /// Baclet's own message, or nil for one of another plugin or a local one.
    private func read(_ notification: UNNotification) -> [String: String]? {
        guard Self.current === self else { return nil }
        let request = notification.request
        guard request.trigger is UNPushNotificationTrigger, let data = request.content.userInfo["body"] as? [String: Any] else { return nil }
        let json = (try? JSONSerialization.data(withJSONObject: data)).flatMap { String(data: $0, encoding: .utf8) }
        return ["id": request.identifier, "title": request.content.title, "body": request.content.body, "data": json ?? "{}"]
    }

    private func tapped(_ message: [String: String]) {
        if listening { channel.invokeMethod("onTap", arguments: message) } else { waiting = message }
    }

    /// A tap that started the app, in an app with scenes.
    @available(iOS 13.0, *)
    @objc(scene:willConnectToSession:options:)
    public func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions?) -> Bool {
        guard let response = options?.notificationResponse, let message = read(response.notification) else { return false }
        tapped(message)
        return false
    }
}

extension BacletPushPlugin: UNUserNotificationCenterDelegate {
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        guard let message = read(notification) else { return }
        var show: UNNotificationPresentationOptions = [.alert, .sound]
        if #available(iOS 14.0, *) { show = [.banner, .list, .sound] }
        guard listening else { return completionHandler(show) }
        // An app that does not answer gets it shown.
        var done = false
        let finish = { (options: UNNotificationPresentationOptions) in
            if done { return }
            done = true
            completionHandler(options)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish(show) }
        channel.invokeMethod("shouldShow", arguments: message) { answer in
            finish((answer as? Bool) == false ? [] : show)
        }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard let message = read(response.notification) else { return }
        tapped(message)
        completionHandler()
    }
}
