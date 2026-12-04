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

    /// 現在表示中の文脈 (画質変更で URL を組み直すために保持する)。
    private var currentMode: PlaybackMode?
    private var currentInstance: String = ""
    private var currentVideoID: String?

    /// ステータス文字列が変わったら iPhone 側 UI に通知する。
    var statusHandler: ((String) -> Void)?

    var isDisplayConnected: Bool { return stage != nil }

    // MARK: - ステージの接続 / 切断 (ExternalSceneDelegate から呼ばれる)

    func attach(_ stage: WebStageViewController) {
        self.stage = stage
        report("外部モニター: 接続中")
        if let pending = pending {
            stage.present(pending)
            self.pending = nil
            report("外部モニター: 接続中 (待機していたページを表示)")
        }
    }

    func detach() {
        stage = nil
        report("外部モニター: 未接続")
    }

    // MARK: - 表示

    /// 入力 (URL または動画ID) とモードから表示リクエストを作ってステージへ送る。
    func show(mode: PlaybackMode, input: String, instance: String) {
        let (request, error) = Self.buildRequest(mode: mode, input: input, instance: instance)
        guard let request = request else {
            report(error ?? "入力が不正です")
            return
        }
        currentMode = mode
        currentInstance = instance
        currentVideoID = Self.extractVideoID(from: input)
        if let stage = stage {
            stage.present(request)
            report("外部モニター: 表示中")
        } else {
            pending = request
            report("外部モニター: 未接続 (接続され次第表示します)")
        }
    }

    // MARK: - 遠隔操作の橋渡し

    private func requireStage() -> WebStageViewController? {
        if let stage = stage { return stage }
        report("外部モニター: 未接続")
        return nil
    }

    func togglePlayPause() {
        requireStage()?.togglePlayPause()
    }

    func reload() {
        requireStage()?.reloadWebView()
    }

    func seekBy(_ seconds: Double) {
        requireStage()?.seekBy(seconds)
    }

    func seek(to seconds: Double) {
        requireStage()?.seek(to: seconds)
    }

    func setRate(_ rate: Double) {
        requireStage()?.setRate(rate)
    }

    func setVolume(_ volume: Double) {
        requireStage()?.setVolume(volume)
    }

    func toggleMute() {
        requireStage()?.toggleMute()
    }

    func setFit(cover: Bool) {
        requireStage()?.setFit(cover: cover)
    }

    func refit() {
        requireStage()?.refit()
    }

    func fetchState(completion: @escaping (PlaybackState?) -> Void) {
        guard let stage = stage else {
            completion(nil)
            return
        }
        stage.fetchState(completion: completion)
    }

    // MARK: - 画質変更

    /// qualityIndex: 0=自動 1=高 2=中 3=低
    /// - Invidious: watch URL の quality パラメータを差し替えて再読み込みする。
    ///   再生位置は可能な範囲で復元する。
    /// - 埋め込み: IFrame API の setPlaybackQuality を送る (反映は YouTube 側次第)。
    /// - 通常ページ: プレーヤー側の操作が必要なため未対応。
    func setQuality(index: Int) {
        guard let stage = requireStage() else { return }
        guard let mode = currentMode else {
            report("まだ何も表示していません")
            return
        }
        switch mode {
        case .embed:
            let qualities = ["default", "hd1080", "hd720", "large"]
            let q = qualities[min(max(index, 0), 3)]
            stage.setEmbedQuality(q)
            report("画質リクエスト送信 (埋め込みは YouTube 側で反映されない場合があります)")
        case .normal:
            report("通常ページでは画質変更は未対応です (Invidious か埋め込みで開いてください)")
        case .invidious:
            let qualities = ["dash", "high", "medium", "low"]
            let q = qualities[min(max(index, 0), 3)]
            stage.fetchState { [weak self, weak stage] state in
                guard let self = self, let stage = stage else { return }
                guard let newURL = self.invidiousURLWithQuality(q, stage: stage) else {
                    self.report("画質変更用の URL が作れませんでした")
                    return
                }
                let resumeAt = state?.currentTime ?? 0
                let wasPlaying = !(state?.paused ?? true)
                stage.load(newURL)
                self.report("画質を変更しました")
                if resumeAt > 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                        stage.seek(to: resumeAt)
                        if wasPlaying { stage.play() }
                    }
                }
            }
        }
    }

    /// 現在の Invidious watch URL に quality パラメータを付け替えた URL を返す。
    private func invidiousURLWithQuality(_ quality: String, stage: WebStageViewController) -> URL? {
        if let current = stage.currentURL,
           current.absoluteString.contains("/watch"),
           var comps = URLComponents(url: current, resolvingAgainstBaseURL: false) {
            var items = (comps.queryItems ?? []).filter { $0.name != "quality" }
            items.append(URLQueryItem(name: "quality", value: quality))
            comps.queryItems = items
            return comps.url
        }
        // 現在 URL が取れない場合は保持している文脈から組み直す。
        var base = currentInstance.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.hasSuffix("/") { base = String(base.dropLast()) }
        if base.isEmpty { base = "https://invidious.tiekoetter.com" }
        if let id = currentVideoID {
            return URL(string: base + "/watch?v=" + id + "&quality=" + quality)
        }
        return nil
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
        if base.hasSuffix("/") { base = String(base.dropLast()) }
        if base.isEmpty { base = "https://invidious.tiekoetter.com" }

        switch mode {
        case .invidious:
            // すでに Invidious の watch URL が貼られた場合はそのまま使う。
            if text.contains("/watch?v="), let url = URL(string: text) {
                return (.url(url, fillVideo: true), nil)
            }
            if let id = extractVideoID(from: text),
               let url = URL(string: base + "/watch?v=" + id) {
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
               let url = URL(string: "https://www.youtube.com/watch?v=" + id) {
                return (.url(url, fillVideo: false), nil)
            }
            return (nil, "URLまたは動画IDを入力してください")
        }
    }

    /// YouTube の URL / 各種形式から 11 文字の動画 ID を取り出す。素の ID も可。
    static func extractVideoID(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let idPattern = "[A-Za-z0-9_-]{11}"
        if trimmed.range(of: "^" + idPattern + "$", options: .regularExpression) != nil {
            return trimmed
        }
        let patterns = [
            "[?&]v=(" + idPattern + ")",
            "youtu\\.be/(" + idPattern + ")",
            "/(?:shorts|embed|live|v)/(" + idPattern + ")"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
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
    /// IFrame API (enablejsapi=1) を有効化し、postMessage の listening /
    /// infoDelivery を自前スクリプトで受けて window.__mbYT に蓄える。
    /// これにより埋め込みでも再生/一時停止・シーク・速度・音量・画質を
    /// iPhone 側から操作できる (画質の反映だけは YouTube 側次第)。
    static func embedHTML(videoID: String) -> String {
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        html, body { margin: 0; padding: 0; height: 100%; background: #000; }
        iframe { position: fixed; inset: 0; width: 100%; height: 100%; border: 0; }
        </style>
        </head>
        <body>
        <iframe id="player" src="https://www.youtube-nocookie.com/embed/\(videoID)?autoplay=1&playsinline=1&rel=0&enablejsapi=1"
        allow="autoplay; encrypted-media; fullscreen; picture-in-picture"
        allowfullscreen></iframe>
        <script>
        window.__mbYT = { state: -1, t: 0, d: 0, rate: 1, vol: 100, muted: false };
        window.__mbCmd = function (func, args) {
          var p = document.getElementById('player');
          if (p && p.contentWindow) {
            p.contentWindow.postMessage(JSON.stringify({ event: 'command', func: func, args: args || [], id: 1 }), '*');
          }
        };
        function __mbListen() {
          var p = document.getElementById('player');
          if (p && p.contentWindow) {
            p.contentWindow.postMessage(JSON.stringify({ event: 'listening', id: 1, channel: 'widget' }), '*');
          }
        }
        window.addEventListener('message', function (e) {
          var d = null;
          try { d = JSON.parse(e.data); } catch (_) { return; }
          if (!d) { return; }
          if (d.event === 'onStateChange') { window.__mbYT.state = d.info; return; }
          if (d.event !== 'infoDelivery' || !d.info) { return; }
          var i = d.info;
          if (typeof i.currentTime === 'number') { window.__mbYT.t = i.currentTime; }
          if (typeof i.duration === 'number') { window.__mbYT.d = i.duration; }
          if (typeof i.playbackRate === 'number') { window.__mbYT.rate = i.playbackRate; }
          if (typeof i.volume === 'number') { window.__mbYT.vol = i.volume; }
          if (typeof i.muted === 'boolean') { window.__mbYT.muted = i.muted; }
          if (typeof i.playerState === 'number') { window.__mbYT.state = i.playerState; }
        });
        setInterval(__mbListen, 1000);
        </script>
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
        guard let windowScene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: windowScene)
        // 外部ディスプレイのシーンでは bounds = モニターのネイティブ解像度。
        window.frame = windowScene.screen.bounds
        let stage = WebStageViewController()
        window.rootViewController = stage
        self.window = window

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
