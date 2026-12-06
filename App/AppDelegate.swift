import UIKit
#if !targetEnvironment(macCatalyst)
import AppIntents

struct StartCarWithinOnWiFiIntent: AppIntent {
    static let title: LocalizedStringResource = "按当前 Wi-Fi 预设投屏"
    static let openAppWhenRun = true

    @Parameter(title: "当前 Wi-Fi 名称") var networkName: String

    @MainActor
    func perform() async throws -> some IntentResult {
        // Shortcuts can supply Get Network Details even when this app's signature lacks Wi-Fi Info.
        let ssid = Data(networkName.utf8)
        guard !ssid.isEmpty, ssid.count <= 32 else { return .result() }
        let initialIP = ReceiverConfiguration.wifiIPv4Address()
        // A cold launch may still be activating its scene or waiting for DHCP.
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let localIP = ReceiverConfiguration.wifiIPv4Address(),
               let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
               let delegate = scene.delegate as? SceneDelegate,
               let navigation = delegate.window?.rootViewController as? UINavigationController,
               let controller = navigation.viewControllers.first as? ReceiverViewController,
               controller.viewIfLoaded?.window != nil {
                if initialIP == nil || initialIP == localIP {
                    controller.startOnWiFiJoin(ssid: ssid, localIP: localIP)
                }
                break
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        return .result()
    }
}
#endif

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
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
        let navigation = UINavigationController(rootViewController: ReceiverViewController())
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
    }
}
