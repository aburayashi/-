import UIKit

/// iPhone 側シーンのデリゲート。リモコン UI (RemoteViewController) を表示するだけ。
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    func scene(_ scene: UIScene,
               willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = RemoteViewController()
        window.makeKeyAndVisible()
        self.window = window
    }
}
