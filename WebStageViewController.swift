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

/// 外部モニター全面に WKWebView を表示するビューコントローラ。
final class WebStageViewController: UIViewController {

    private var webView: WKWebView?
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

    // MARK: - iPhone 側からの遠隔操作

    /// ページ内の <video> を直接叩いて再生/一時停止する。
    /// 埋め込みモード (iframe 内) には別オリジン制約で届かない。
    func togglePlayPause() {
        let js = """
        (function () {
          var v = document.querySelector('video');
          if (!v) { return 'no-video'; }
          if (v.paused) { v.play(); } else { v.pause(); }
          return v.paused ? 'paused' : 'playing';
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func reloadWebView() {
        webView?.reload()
    }
}
