import UIKit

/// 再生モード。
/// - invidious: Invidious の watch ページ + 動画を画面いっぱいに広げるスクリプト
/// - embed: youtube-nocookie の埋め込みプレーヤーを全面表示するローカル HTML
/// - normal: youtube.com をそのまま表示
enum PlaybackMode: Int {
case invidious = 0
case embed = 1
case normal = 2
}

/// 外部ディスプレイ側ステージとの橋渡しをするシングルトン。
/// iPhone 側 UI (RemoteViewController) はこのクラス経由でのみステージを操作する。
/// モニター未接続時に表示リクエストが来たら pending に保持し、接続時に自動で流す。
final class ExternalDisplayManager {

static let shared = ExternalDisplayManager()
private init() {}

private weak var stage: WebStageViewController?
private var pending: StageRequest?

/// ステータス文字列が変わったら iPhone 側 UI に通知する。
var statusHandler: ((String) -> Void)?

var isDisplayConnected: Bool { stage != nil}

// MARK: - ステージの接続 / 切断 (ExternalSceneDelegate から呼ばれる)

func attach(_ stage: WebStageViewController) {
self.stage = stage
report("外部モニター: 接続中")
if let pending {
stage.present(pending)
self.pending = nil
report("外部モニター: 接続中 (待機していたページを表示)")
}
}

func detach() {
stage = nil
report("外部モニター: 未接続")
}

// MARK: - iPhone 側 UI からの操作

/// 入力 (URL または動画ID) とモードから表示リクエストを作ってステージへ送る。
func show(mode: PlaybackMode, input: String, instance: String) {
let (request, error) = Self.buildRequest(mode: mode, input: input, instance: instance)
guard let request else {
report(error ?? "入力が不正です")
return
}
if let stage {
stage.present(request)
report("外部モニター: 表示中")
} else {
pending = request
report("外部モニター: 未接続 (接続され次第表示します)")
}
}

func togglePlayPause() {
guard let stage else { report("外部モニター: 未接続"); return}
stage.togglePlayPause()
}

func reload() {
guard let stage else { report("外部モニター: 未接続"); return}
stage.reloadWebView()
}

private func report(_ text: String) {
DispatchQueue.main.async { [weak self] in
self?.statusHandler?(text)
}
}

// MARK: - リクエスト生成

static func buildRequest(mode: PlaybackMode, input: String, instance: String)
-> (request: StageRequest?, error: String?)
{
let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
var base = instance.trimmingCharacters(in: .whitespacesAndNewlines)
if base.hasSuffix("/") { base = String(base.dropLast())}
if base.isEmpty { base = "https://invidious.tiekoetter.com"}

switch mode {
case .invidious:
// すでに Invidious の watch URL が貼られた場合はそのまま使う。
if text.contains("/watch?v="), let url = URL(string: text) {
return (.url(url, fillVideo: true), nil)
}
if let id = extractVideoID(from: text),
let url = URL(string: "\(base)/watch?v=\(id)") {
return (.url(url, fillVideo: true), nil)
}
// それ以外の URL はそのまま開く (動画拡大スクリプトは効かせる)。
if let url = URL(string: text), url.scheme != nil {
return (.url(url, fillVideo: true), nil)
}
return (nil, "URLまたは動画IDを入力してください")

case .embed:
guard let id = extractVideoID(from: text) else {
return (nil, "動画IDが取得できませんでした (YouTubeのURLか動画IDを入れてください)")
}
return (.html(embedHTML(videoID: id)), nil)

case .normal:
if let url = URL(string: text), url.scheme != nil {
return (.url(url, fillVideo: false), nil)
}
if let id = extractVideoID(from: text),
let url = URL(string: "https://www.youtube.com/watch?v=\(id)") {
return (.url(url, fillVideo: false), nil)
}
return (nil, "URLまたは動画IDを入力してください")
}
}

/// YouTube の URL / 各種形式から 11 文字の動画 ID を取り出す。素の ID も可。
static func extractVideoID(from text: String) -> String? {
let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
let idPattern = "[A-Za-z0-9_-]{11}"
if trimmed.range(of: "^\(idPattern)$", options: .regularExpression) != nil {
return trimmed
}
let patterns = [
"[?&]v=(\(idPattern))",
"youtu\\.be/(\(idPattern))",
"/(?:shorts|embed|live|v)/(\(idPattern))"
]
for pattern in patterns {
guard let regex = try? NSRegularExpression(pattern: pattern) else { continue}
let range = NSRange(trimmed.startIndex..., in: trimmed)
if let match = regex.firstMatch(in: trimmed, range: range),
match.numberOfRanges > 1,
let idRange = Range(match.range(at: 1), in: trimmed) {
return String(trimmed[idRange])
}
}
return nil
}

/// youtube-nocookie 埋め込みを全面表示するローカル HTML。
/// 注意: 埋め込み内は別オリジンなので、iPhone 側からの再生/一時停止
/// (evaluateJavaScript) は届かない。再生操作はモニター側プレーヤーで行う。
static func embedHTML(videoID: String) -> String {
"""
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
html, body { margin: 0; padding: 0; height: 100%; background: #000;}
iframe { position: fixed; inset: 0; width: 100%; height: 100%; border: 0;}
</style>
</head>
<body>
<iframe src="https://www.youtube-nocookie.com/embed/\(videoID)?autoplay=1&playsinline=1&rel=0"
allow="autoplay; encrypted-media; fullscreen; picture-in-picture"
allowfullscreen></iframe>
</body>
</html>
"""
}
}

/// 外部ディスプレイ用シーンのデリゲート。
/// モニターが接続されるとシステムがこのシーンを作るので、
/// そのシーン上に専用ウィンドウを作り、ステージ (WKWebView) を全面表示する。
/// ミラーリングではないので、モニターのネイティブ解像度で描画され黒帯が出ない。
final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {

var window: UIWindow?

func scene(_ scene: UIScene,
willConnectTo session: UISceneSession,
options connectionOptions: UIScene.ConnectionOptions) {
guard let windowScene = scene as? UIWindowScene else { return}

let window = UIWindow(windowScene: windowScene)
// 外部ディスプレイのシーンでは bounds = モニターのネイティブ解像度。
window.frame = windowScene.screen.bounds
let stage = WebStageViewController()
window.rootViewController = stage
self.window = window

//
// 外部ウィンドウで makeKeyAndVisible() を呼ぶと iPhone 側の
// キーウィンドウを奪う場合がある。その場合は下行を
// `window.isHidden = false` に差し替えること。
window.makeKeyAndVisible()

ExternalDisplayManager.shared.attach(stage)
}

func sceneDidDisconnect(_ scene: UIScene) {
ExternalDisplayManager.shared.detach()
window = nil
}
}
