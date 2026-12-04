import UIKit

/// iPhone 側のリモコン UI。
/// URL 入力・モード選択・再生/一時停止・再読み込みだけの最小構成。
/// 実際の表示は ExternalDisplayManager 経由で外部モニター側ステージに行く。
final class RemoteViewController: UIViewController {

    private let urlField = UITextField()
    private let instanceField = UITextField()
    private let modeControl = UISegmentedControl(items: ["Invidious", "埋め込み", "通常ページ"])
    private let statusLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        buildUI()

        statusLabel.text = ExternalDisplayManager.shared.isDisplayConnected
            ? "外部モニター: 接続中"
            : "外部モニター: 未接続"
        ExternalDisplayManager.shared.statusHandler = { [weak self] text in
            self?.statusLabel.text = text
        }
    }

    private func buildUI() {
        let titleLabel = UILabel()
        titleLabel.text = "MonitorBrowser リモコン"
        titleLabel.font = .boldSystemFont(ofSize: 22)

        urlField.placeholder = "YouTubeのURL または 動画ID"
        urlField.borderStyle = .roundedRect
        urlField.autocapitalizationType = .none
        urlField.autocorrectionType = .no
        urlField.keyboardType = .URL
        urlField.clearButtonMode = .whileEditing

        let instanceLabel = UILabel()
        instanceLabel.text = "Invidious インスタンス (Invidiousモード用)"
        instanceLabel.font = .systemFont(ofSize: 13)
        instanceLabel.textColor = .secondaryLabel

        instanceField.text = "https://invidious.tiekoetter.com"
        instanceField.borderStyle = .roundedRect
        instanceField.font = .systemFont(ofSize: 13)
        instanceField.autocapitalizationType = .none
        instanceField.autocorrectionType = .no
        instanceField.keyboardType = .URL
        instanceField.clearButtonMode = .whileEditing

        modeControl.selectedSegmentIndex = 0

        let showButton = UIButton(type: .system)
        showButton.setTitle("モニターに表示", for: .normal)
        showButton.titleLabel?.font = .boldSystemFont(ofSize: 18)
        showButton.addTarget(self, action: #selector(showOnMonitor), for: .touchUpInside)

        let playPauseButton = UIButton(type: .system)
        playPauseButton.setTitle("再生 / 一時停止", for: .normal)
        playPauseButton.addTarget(self, action: #selector(togglePlayPause), for: .touchUpInside)

        let reloadButton = UIButton(type: .system)
        reloadButton.setTitle("再読み込み", for: .normal)
        reloadButton.addTarget(self, action: #selector(reloadPage), for: .touchUpInside)

        let controlRow = UIStackView(arrangedSubviews: [playPauseButton, reloadButton])
        controlRow.axis = .horizontal
        controlRow.distribution = .fillEqually
        controlRow.spacing = 12

        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0

        let hintLabel = UILabel()
        hintLabel.text = "Invidious: 広告なしで見る本命モード / 埋め込み: 公式プレーヤーを全面表示 / 通常ページ: youtube.com をそのまま表示 (広告は残ります)"
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabel
        hintLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [
            titleLabel, urlField, instanceLabel, instanceField,
            modeControl, showButton, controlRow, statusLabel, hintLabel
        ])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20)
        ])
    }

    // MARK: - Actions

    @objc private func showOnMonitor() {
        view.endEditing(true)
        guard let mode = PlaybackMode(rawValue: modeControl.selectedSegmentIndex) else { return }
        ExternalDisplayManager.shared.show(
            mode: mode,
            input: urlField.text ?? "",
            instance: instanceField.text ?? ""
        )
    }

    @objc private func togglePlayPause() {
        ExternalDisplayManager.shared.togglePlayPause()
    }

    @objc private func reloadPage() {
        ExternalDisplayManager.shared.reload()
    }
}
