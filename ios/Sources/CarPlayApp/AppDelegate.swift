import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // ESPCarKit: the app version as the first diagnostic log line (docs/IOS_ARCHITECTURE.md §9), then the interface
        // language, before any interface or text is made (§9c).
        DiagnosticLog.shared.append(.app, "ESPCarKit \(BundleVersion.display) launched")
        AppLanguageSettings.applyAtLaunch()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        // ESPCarKit: the receiver controller is the root itself (it hosts the tab bar controller, each tab with its
        // own navigation controller, and the full-screen picture over it); no navigation controller around it.
        window.rootViewController = ReceiverViewController()
        window.makeKeyAndVisible(); self.window = window
    }
}
