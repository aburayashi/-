import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

func application(_ application: UIApplication,
didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
// 広告ブロック用コンテンツルールを起動直後にコンパイルしておく。
// 失敗してもアプリは続行する (ブロックなしになるだけ)。
ContentBlocker.compile()
return true
}

// シーン接続時に役割 (role) を見てデリゲートを振り分ける。
// - 通常シーン (iPhone 画面) -> SceneDelegate
// - 外部ディスプレイシーン -> ExternalSceneDelegate
//
//
// 外部ディスプレイのシーンがこの経路で届くには Info.plist の
// UIApplicationSupportsMultipleScenes = true が必要 (project.yml で設定済み)。
// もし実機でモニター接続時に何も起きない場合は、まずこの role で
// セッションが来ているかをログで確認すること。来ていない場合は
// UIScreen.didConnectNotification ベースの旧方式への切り替えが必要になる。
func application(_ application: UIApplication,
configurationForConnecting connectingSceneSession: UISceneSession,
options: UIScene.ConnectionOptions) -> UISceneConfiguration {
if connectingSceneSession.role == .windowExternalDisplay {
let config = UISceneConfiguration(name: "External", sessionRole: connectingSceneSession.role)
config.delegateClass = ExternalSceneDelegate.self
return config
}
let config = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
config.delegateClass = SceneDelegate.self
return config
}
}
