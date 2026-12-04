import UIKit

/// iPhone 側のリモコン UI。
/// URL 入力・モード選択に加え、再生/一時停止・シーク・速度・画質・
/// 音量・表示フィットを外部モニター側ステージへ送る。
/// 状態 (再生位置など) は 1 秒間隔で取得して表示に反映する。
final class RemoteViewController: UIViewController {

    private let urlField = UITextField()
    private let instanceField = UITextField()
    private let modeControl = UISegmentedControl(items: ["Invidious", "埋め込み", "通常ページ"])
    private let statusLabel = UILabel()

    private let playPauseButton = UIButton(type: .system)
    private let seekSlider = UISlider()
    private let timeLabel = UILabel()
    private let rateControl = UISegmentedControl(items: ["0.5", "0.75", "1", "1.25", "1.5", "2"])
    private let qualityControl = UISegmentedControl(items: ["自動", "高", "中", "低"])
    private let muteButton = UIButton(type: .system)
    private let fitButton = UIButton(type: .system)

    private var pollTimer: Timer?
    private var currentVolume: Double = 1.0
    private var fitCover = false
    private var isSeeking = false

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

        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.pollState()
        }
    }

    // MARK: - UI 構築

    private func sectionLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 13)
        label.textColor = .secondaryLabel
        return label
    }

    private func plainButton(_ title: String, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 16)
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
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

        // 再生コントロール
        playPauseButton.setTitle("再生 / 一時停止", for: .normal)
        playPauseButton.titleLabel?.font = .systemFont(ofSize: 16)
        playPauseButton.addTarget(self, action: #selector(togglePlayPause), for: .touchUpInside)
        let backButton = plainButton("-10秒", action: #selector(seekBack))
        let fwdButton = plainButton("+10秒", action: #selector(seekForward))
        let transportRow = UIStackView(arrangedSubviews: [backButton, playPauseButton, fwdButton])
        transportRow.axis = .horizontal
        transportRow.distribution = .fillEqually
        transportRow.spacing = 8

        seekSlider.minimumValue = 0
        seekSlider.maximumValue = 1
        seekSlider.addTarget(self, action: #selector(seekChanged), for: .valueChanged)
        seekSlider.addTarget(self, action: #selector(seekTouchBegan), for: .touchDown)
        seekSlider.addTarget(self, action: #selector(seekTouchEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        timeLabel.text = "0:00 / 0:00"
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        timeLabel.textColor = .secondaryLabel
        timeLabel.textAlignment = .center

        rateControl.selectedSegmentIndex = 2
        rateControl.addTarget(self, action: #selector(rateChanged), for: .valueChanged)

        qualityControl.selectedSegmentIndex = 0
        qualityControl.addTarget(self, action: #selector(qualityChanged), for: .valueChanged)

        let volDownButton = plainButton("音量 −", action: #selector(volumeDown))
        let volUpButton = plainButton("音量 ＋", action: #selector(volumeUp))
        muteButton.setTitle("ミュート", for: .normal)
        muteButton.titleLabel?.font = .systemFont(ofSize: 16)
        muteButton.addTarget(self, action: #selector(toggleMute), for: .touchUpInside)
        let volumeRow = UIStackView(arrangedSubviews: [volDownButton, muteButton, volUpButton])
        volumeRow.axis = .horizontal
        volumeRow.distribution = .fillEqually
        volumeRow.spacing = 8

        fitButton.setTitle("外枠なし: OFF", for: .normal)
        fitButton.titleLabel?.font = .systemFont(ofSize: 16)
        fitButton.addTarget(self, action: #selector(toggleFit), for: .touchUpInside)
        let refitButton = plainButton("広げ直す", action: #selector(refit))
        let reloadButton = plainButton("再読み込み", action: #selector(reloadPage))
        let displayRow = UIStackView(arrangedSubviews: [fitButton, refitButton, reloadButton])
        displayRow.axis = .horizontal
        displayRow.distribution = .fillEqually
        displayRow.spacing = 8

        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0

        let hintLabel = UILabel()
        hintLabel.text = "画質: Invidious は再読み込みで切替 (位置は復元) / 埋め込みは YouTube 側次第 / 通常ページは未対応。速度は全モード対応です。"
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabel
        hintLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [
            titleLabel,
            urlField,
            sectionLabel("Invidious インスタンス (Invidiousモード用)"),
            instanceField,
            modeControl,
            showButton,
            sectionLabel("再生"),
            transportRow,
            seekSlider,
            timeLabel,
            sectionLabel("再生速度"),
            rateControl,
            sectionLabel("画質"),
            qualityControl,
            sectionLabel("音量"),
            volumeRow,
            sectionLabel("表示"),
            displayRow,
            statusLabel,
            hintLabel
        ])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -40)
        ])
    }

    // MARK: - 状態ポーリング

    private func pollState() {
        let manager = ExternalDisplayManager.shared
        guard manager.isDisplayConnected else { return }
        manager.fetchState { [weak self] state in
            guard let self = self, let state = state else { return }
            self.currentVolume = state.volume
            if !self.isSeeking {
                if state.duration > 0 {
                    self.seekSlider.maximumValue = Float(state.duration)
                    self.seekSlider.value = Float(state.currentTime)
                }
                self.timeLabel.text = Self.formatTime(state.currentTime) + " / " + Self.formatTime(state.duration)
            }
            self.playPauseButton.setTitle(state.paused ? "再生" : "一時停止", for: .normal)
            self.muteButton.setTitle(state.muted ? "ミュート解除" : "ミュート", for: .normal)
        }
    }

    private static func formatTime(_ seconds: Double) -> String {
        if !seconds.isFinite || seconds < 0 { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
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

    @objc private func seekBack() {
        ExternalDisplayManager.shared.seekBy(-10)
    }

    @objc private func seekForward() {
        ExternalDisplayManager.shared.seekBy(10)
    }

    @objc private func seekTouchBegan() {
        isSeeking = true
    }

    @objc private func seekTouchEnded() {
        isSeeking = false
        ExternalDisplayManager.shared.seek(to: Double(seekSlider.value))
    }

    @objc private func seekChanged() {
        // ドラッグ中は時間表示だけ追随させる。
        timeLabel.text = Self.formatTime(Double(seekSlider.value)) + " / " + Self.formatTime(Double(seekSlider.maximumValue))
    }

    @objc private func rateChanged() {
        let rates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
        let index = rateControl.selectedSegmentIndex
        guard index >= 0 && index < rates.count else { return }
        ExternalDisplayManager.shared.setRate(rates[index])
    }

    @objc private func qualityChanged() {
        ExternalDisplayManager.shared.setQuality(index: qualityControl.selectedSegmentIndex)
    }

    @objc private func volumeDown() {
        currentVolume = max(0, currentVolume - 0.1)
        ExternalDisplayManager.shared.setVolume(currentVolume)
    }

    @objc private func volumeUp() {
        currentVolume = min(1, currentVolume + 0.1)
        ExternalDisplayManager.shared.setVolume(currentVolume)
    }

    @objc private func toggleMute() {
        ExternalDisplayManager.shared.toggleMute()
    }

    @objc private func toggleFit() {
        fitCover = !fitCover
        fitButton.setTitle(fitCover ? "外枠なし: ON" : "外枠なし: OFF", for: .normal)
        ExternalDisplayManager.shared.setFit(cover: fitCover)
    }

    @objc private func refit() {
        ExternalDisplayManager.shared.refit()
    }
}
