import UIKit
import WebKit

/// ステージへの表示リクエスト。
enum StageRequest {
    /// URL を開く。fillVideo = true のとき動画要素を画面いっぱいに広げる
    /// ユーザースクリプト (userscripts.js) を注入する。
    case url(URL, fillVideo: Bool)
    /// ローカル HTML 文字列を表示する (埋め込みモード用)。
    case html(String)

    var fillVideo: Bool {
        if case .url(_, let fill) = self { return fill }
        return false
    }

    var isEmbed: Bool {
        if case .html = self { return true }
        return false
    }
}

/// WKContentRuleList による広告・トラッカーブロック。
///
/// 正直な制限: これは「一般的な広告/計測ドメインへのリクエスト」を止める仕組み。
/// YouTube の動画内広告は動画本体と同じ googlevideo.com から配信されるため、
/// 素の WKWebView では完全には止められない。それが Invidious モードを用意した理由。
enum ContentBlocker {

    private(set) static var ruleList: WKContentRuleList?

    /// Resources/blocklist.json を読み込んでコンパイルする。AppDelegate から起動時に呼ぶ。
    /// 失敗した場合は ruleList が nil のままになり、ブロックなしで動作を続ける (フォールバック)。
    static func compile() {
        guard let url = Bundle.main.url(forResource: "blocklist", withExtension: "json"),
              let json = try? String(contentsOf: url, encoding: .utf8) else {
            return
        }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "monitorbrowser-blocklist",
            encodedContentRuleList: json
        ) { list, _ in
            ruleList = list
        }
    }
}

/// 再生状態 (リモコン側の表示更新用)。
struct PlaybackState {
    var paused: Bool
    var currentTime: Double
    var duration: Double
    var rate: Double
    var volume: Double
    var muted: Bool
}

/// 外部モニター全面に WKWebView を表示するビューコントローラ。
final class WebStageViewController: UIViewController {

    private var webView: WKWebView?
    private var isEmbedPage = false
    private let placeholderLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        placeholderLabel.text = "iPhone側でURLを入力して「モニターに表示」を押してください"
        placeholderLabel.textColor = .white
        placeholderLabel.font = .systemFont(ofSize: 28)
        placeholderLabel.numberOfLines = 0
        placeholderLabel.textAlignment = .center
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            placeholderLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            placeholderLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 40),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -40)
        ])
    }

    // MARK: - 表示

    /// リクエストに応じて WKWebView を作り直して表示する。
    /// モードごとに必要な設定 (ルールリスト / 拡大スクリプト) が違うため、
    /// 表示のたびに構成を作り直すのが一番素直で確実。
    func present(_ request: StageRequest) {
        placeholderLabel.isHidden = true
        webView?.removeFromSuperview()
        isEmbedPage = request.isEmbed

        let webView = makeWebView(fillVideo: request.fillVideo)
        view.addSubview(webView)
        self.webView = webView

        switch request {
        case .url(let url, _):
            webView.load(URLRequest(url: url))
        case .html(let html):
            // baseURL を nocookie ドメインにしておくと埋め込みの動作が安定する。
            webView.loadHTMLString(html, baseURL: URL(string: "https://www.youtube-nocookie.com"))
        }
    }

    private func makeWebView(fillVideo: Bool) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        // iPhone 側の「再生」操作なしでも自動再生できるようにする。
        config.mediaTypesRequiringUserActionForPlayback = []

        let ucc = config.userContentController
        if let rules = ContentBlocker.ruleList {
            ucc.add(rules)
        }
        if fillVideo,
           let jsURL = Bundle.main.url(forResource: "userscripts", withExtension: "js"),
           let js = try? String(contentsOf: jsURL, encoding: .utf8) {
            ucc.addUserScript(WKUserScript(source: js,
                                           injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: true))
        }

        let webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.isOpaque = false
        return webView
    }

    // MARK: - JS 実行ヘルパー

    private func eval(_ js: String, completion: ((Any?) -> Void)? = nil) {
        webView?.evaluateJavaScript(js) { result, _ in
            completion?(result)
        }
    }

    /// 埋め込みモード用: 自作ページ内の window.__mbCmd 経由で
    /// YouTube IFrame API にコマンド (postMessage) を送る。
    private func embedCommand(_ function: String, argsJSON: String = "[]") {
        let js = "if (window.__mbCmd) { window.__mbCmd('" + function + "', " + argsJSON + "); }"
        eval(js)
    }

    // MARK: - iPhone 側からの遠隔操作

    func togglePlayPause() {
        if isEmbedPage {
            fetchState { [weak self] state in
                guard let self, let state else { return }
                self.embedCommand(state.paused ? "playVideo" : "pauseVideo")
            }
            return
        }
        let js = """
        (function () {
          var v = document.querySelector('video');
          if (!v) { return 'no-video'; }
          if (v.paused) { v.play(); } else { v.pause(); }
          return v.paused ? 'paused' : 'playing';
        })();
        """
        eval(js)
    }

    /// 明示的に再生する (画質変更で再読み込みした後の再開用)。
    func play() {
        if isEmbedPage {
            embedCommand("playVideo")
            return
        }
        eval("(function () { var v = document.querySelector('video'); if (v) { v.play(); } })();")
    }

    func seekBy(_ seconds: Double) {
        if isEmbedPage {
            fetchState { [weak self] state in
                guard let self, let state else { return }
                let target = max(0, state.currentTime + seconds)
                self.embedCommand("seekTo", argsJSON: "[" + String(target) + ", true]")
            }
            return
        }
        let js = "(function () { var v = document.querySelector('video'); if (v) { v.currentTime = Math.max(0, v.currentTime + (" + String(seconds) + ")); } })();"
        eval(js)
    }

    func seek(to seconds: Double) {
        if isEmbedPage {
            embedCommand("seekTo", argsJSON: "[" + String(seconds) + ", true]")
            return
        }
        let js = "(function () { var v = document.querySelector('video'); if (v) { v.currentTime = " + String(seconds) + "; } })();"
        eval(js)
    }

    func setRate(_ rate: Double) {
        if isEmbedPage {
            embedCommand("setPlaybackRate", argsJSON: "[" + String(rate) + "]")
            return
        }
        let js = "(function () { var v = document.querySelector('video'); if (v) { v.playbackRate = " + String(rate) + "; v.defaultPlaybackRate = " + String(rate) + "; } })();"
        eval(js)
    }

    func setVolume(_ volume: Double) {
        let clamped = min(1.0, max(0.0, volume))
        if isEmbedPage {
            embedCommand("setVolume", argsJSON: "[" + String(Int(clamped * 100)) + "]")
            return
        }
        let js = "(function () { var v = document.querySelector('video'); if (v) { v.volume = " + String(clamped) + "; if (v.volume > 0) { v.muted = false; } } })();"
        eval(js)
    }

    func toggleMute() {
        if isEmbedPage {
            fetchState { [weak self] state in
                guard let self, let state else { return }
                self.embedCommand(state.muted ? "unMute" : "mute")
            }
            return
        }
        let js = "(function () { var v = document.querySelector('video'); if (v) { v.muted = !v.muted; } })();"
        eval(js)
    }

    /// 埋め込みモードの画質指定 (YouTube 側の都合で必ずしも反映されない)。
    func setEmbedQuality(_ quality: String) {
        embedCommand("setPlaybackQuality", argsJSON: "['" + quality + "']")
    }

    /// 外枠の出方を切り替える。cover = 外枠なし (わずかに切り取る)、
    /// contain = 動画の比率そのまま (外枠が出る場合がある)。
    func setFit(cover: Bool) {
        let js = "window.__mbFit = '" + (cover ? "cover" : "contain") + "'; if (window.__mbApplyFit) { window.__mbApplyFit(); }"
        eval(js)
    }

    /// 拡大スクリプトを再適用する (プレーヤーが差し替わったとき用)。
    func refit() {
        eval("if (window.__mbApplyFit) { window.__mbApplyFit(); }")
    }

    /// 現在の URL (Invidious の画質変更で URL を組み直すために使う)。
    var currentURL: URL? {
        return webView?.url
    }

    func load(_ url: URL) {
        webView?.load(URLRequest(url: url))
    }

    func reloadWebView() {
        webView?.reload()
    }

    // MARK: - 状態取得

    /// <video> 直読み、または埋め込みモードでは自作ページが蓄えた
    /// window.__mbYT (IFrame API の infoDelivery 由来) から状態を返す。
    func fetchState(completion: @escaping (PlaybackState?) -> Void) {
        let js = """
        (function () {
          var v = document.querySelector('video');
          if (v) {
            return JSON.stringify({
              paused: v.paused,
              t: v.currentTime || 0,
              d: isFinite(v.duration) ? v.duration : 0,
              rate: v.playbackRate || 1,
              vol: v.volume,
              muted: v.muted
            });
          }
          if (window.__mbYT) {
            var y = window.__mbYT;
            return JSON.stringify({
              paused: y.state !== 1,
              t: y.t || 0,
              d: y.d || 0,
              rate: y.rate || 1,
              vol: (y.vol || 0) / 100,
              muted: !!y.muted
            });
          }
          return 'null';
        })();
        """
        eval(js) { result in
            guard let text = result as? String,
                  let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data),
                  let dict = obj as? [String: Any] else {
                completion(nil)
                return
            }
            let state = PlaybackState(
                paused: dict["paused"] as? Bool ?? true,
                currentTime: dict["t"] as? Double ?? 0,
                duration: dict["d"] as? Double ?? 0,
                rate: dict["rate"] as? Double ?? 1,
                volume: dict["vol"] as? Double ?? 1,
                muted: dict["muted"] as? Bool ?? false
            )
            completion(state)
        }
    }
}
