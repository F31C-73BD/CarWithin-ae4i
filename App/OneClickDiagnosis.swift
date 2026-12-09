import UIKit
import Foundation

/// 从 ReceiverViewController.swift 拆出（1.5.64 纯搬家，未改逻辑）。
/// 一键诊断面板：30+ 步流程、快速启停、汇总上传。
final class OneClickDiagnosisViewController: UIViewController, UIScrollViewDelegate {
    private enum RunPhase { case idle, running, finished }

    private weak var owner: ReceiverViewController?
    private let dim = UIView()
    private let card = UIView()
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let guideButton = UIButton(type: .system)
    private let primaryButton = UIButton(type: .system)
    private let secondaryButton = UIButton(type: .system)
    private let progressBar = ShimmerBarView()
    private let hintLabel = UILabel()
    private var modelButton: UIButton?
    private var rowLabels: [String: UILabel] = [:]
    private var rowTitles: [String: UILabel] = [:]
    private var rowContainers: [String: UIView] = [:]
    /// 1.5.88：双行步骤的说明标签与行动条。
    private var rowDetails: [String: UILabel] = [:]
    /// 1.5.90：每步行动条统一「流动高光」，不再预估时长。
    private var rowBars: [String: ShimmerBarView] = [:]
    private var barTimer: Timer?
    private var barTimerId: String?
    private let scrollIndicator = UIView()
    private weak var scrollIndicatorHost: UIView?
    private var steps: [DiagnosisRunStep] = DiagnosisCatalog.steps().map { DiagnosisRunStep(def: $0) }
    private var runPhase: RunPhase = .idle
    private var generation = UUID()
    private var startedAt: Date?
    private var didStartCasting = false
    private var uploadPending = false
    private var environmentFailed = false
    private var lastReport: String?
    private enum PageSource { case off, steps, comboBoard }
    private var pageSource: PageSource = .off
    private var lastFocusStepID: String?
    /// 1.5.79：故障诊断模式——车型可选，逐组重握手试投屏，成败自动上传完整抓包。
    private var ae8Mode = false
    /// 1.5.85：故障排查必须显式选车型（默认未选择）。
    private var faultSelectedModel: String?
    /// 1.6.1：第 22 步降档后的尺寸（写进报告）。
    private var downgradeSize: String?
    /// 1.6.3：稳定性检测面板的「5 分钟稳定性测试」勾选（默认不勾、不记忆）。
    private let includeStabilityButton = UIButton(type: .system)
    private var includeStability = false
    /// 200：本轮实测帧率（推荐设置用；0 表示没测到）。
    private var measuredTestFPS: Double = 0
    private var measuredRealFPS: Double = 0
    private var measuredRestoreFPS: Double = 0
    /// 200：推荐设置小窗（同一轮只弹一次，关掉后不再出现）。
    private var recommendationOverlay: UIView?
    private var recommendationSettings: DiagnosisRecommendedSettings?

    init(owner: ReceiverViewController, ae8Mode: Bool = false) {
        self.owner = owner
        self.ae8Mode = ae8Mode
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        dim.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(dim)
        card.backgroundColor = .systemBackground
        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        // header：一键诊断（左）+ 排查指南（中）+ ×（右）
        let title = UILabel()
        title.text = ae8Mode ? CWL("故障诊断") : CWL("稳定性检测")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false
        guideButton.setTitle(CWL("排查指南"), for: .normal)
        guideButton.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        guideButton.backgroundColor = .tertiarySystemFill
        guideButton.layer.cornerRadius = 15
        guideButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        guideButton.translatesAutoresizingMaskIntoConstraints = false
        guideButton.addTarget(self, action: #selector(showGuide), for: .touchUpInside)
        let close = UIButton(type: .system)
        close.setTitle("×", for: .normal)
        close.titleLabel?.font = .systemFont(ofSize: 24, weight: .medium)
        close.translatesAutoresizingMaskIntoConstraints = false
        close.addTarget(self, action: #selector(closePanel), for: .touchUpInside)
        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        // 1.6.6：标题双行——大字标题 + 小字释义（固定高度 56）。
        let subtitle = UILabel()
        subtitle.text = ae8Mode ? CWL("针对无法投屏时获取必要的数据诊断")
                               : CWL("根据测试结果自动/手动选择最佳设置")
        subtitle.font = .systemFont(ofSize: 10)
        subtitle.textColor = .secondaryLabel
        subtitle.numberOfLines = 2
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(title)
        header.addSubview(subtitle)
        header.addSubview(guideButton)
        header.addSubview(close)
        NSLayoutConstraint.activate([
            header.heightAnchor.constraint(equalToConstant: 56),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            title.topAnchor.constraint(equalTo: header.topAnchor, constant: 10),
            title.trailingAnchor.constraint(lessThanOrEqualTo: guideButton.leadingAnchor, constant: -8),
            subtitle.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: guideButton.leadingAnchor, constant: -8),
            guideButton.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            guideButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            guideButton.heightAnchor.constraint(equalToConstant: 30),
            close.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            close.centerYAnchor.constraint(equalTo: header.centerYAnchor)
        ])

        let model = UIButton(type: .system)
        model.contentHorizontalAlignment = .leading
        if ae8Mode {
            model.setTitle(CWL("车型：未选择") + "  ▾", for: .normal)
        } else {
            model.setTitle(CWL("车型：") + (owner?.diagnosticModelName ?? CWL("未选择")) + "  ▾", for: .normal)
        }
        model.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
        modelButton = model
        installModelMenu()

        // 1.5.77：车型行居右新增「AE8 专用诊断」入口（AE8 模式内不显示）。
        let modelRow = UIStackView()
        modelRow.axis = .horizontal
        modelRow.spacing = 8
        modelRow.translatesAutoresizingMaskIntoConstraints = false
        modelRow.addArrangedSubview(model)
        if !ae8Mode {
            let ae8Button = UIButton(type: .system)
            ae8Button.setTitle(CWL("故障诊断"), for: .normal)
            ae8Button.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
            ae8Button.backgroundColor = .systemOrange
            ae8Button.setTitleColor(.white, for: .normal)
            ae8Button.layer.cornerRadius = 12
            ae8Button.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
            ae8Button.setContentHuggingPriority(.required, for: .horizontal)
            ae8Button.setContentCompressionResistancePriority(.required, for: .horizontal)
            ae8Button.addTarget(self, action: #selector(presentAE8Diagnosis), for: .touchUpInside)
            modelRow.addArrangedSubview(ae8Button)
        }

        // 1.5.79：故障诊断不再强制车型，保留用户当前选择。

        stack.axis = .vertical
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        scrollView.showsVerticalScrollIndicator = true

        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.sweepDuration = 1.6
        progressBar.heightAnchor.constraint(equalToConstant: 4).isActive = true
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabel
        hintLabel.numberOfLines = 2

        primaryButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        primaryButton.setTitleColor(.white, for: .normal)
        primaryButton.layer.cornerRadius = 10
        primaryButton.addTarget(self, action: #selector(primaryTapped), for: .touchUpInside)
        secondaryButton.setTitle(CWL("关闭"), for: .normal)
        secondaryButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        secondaryButton.layer.borderWidth = 1
        secondaryButton.layer.borderColor = UIColor.systemGray4.cgColor
        secondaryButton.layer.cornerRadius = 10
        secondaryButton.addTarget(self, action: #selector(secondaryTapped), for: .touchUpInside)
        let buttons = UIStackView(arrangedSubviews: [secondaryButton, primaryButton])
        buttons.axis = .horizontal
        buttons.spacing = 12
        buttons.distribution = .fillEqually

        // 1.5.82：内容区用淡一档的背景色与顶部/底部区分（无圆角，深浅模式自适应）。
        let contentHost = UIView()
        contentHost.backgroundColor = .secondarySystemBackground
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(scrollView)
        var bodyViews: [UIView] = [paddedHorizontal(header), paddedHorizontal(modelRow)]
        if ae8Mode {
            let banner = UILabel()
            banner.text = CWL("诊断约 6–12 分钟，中途会反复丢失投屏画面，请保持 App 在前台。")
            banner.font = .systemFont(ofSize: 12)
            banner.textColor = .systemOrange
            banner.numberOfLines = 0
            bodyViews.append(paddedHorizontal(banner))
        } else {
            // 1.6.3：勾选「5 分钟稳定性」——放车型行下面，不滚动就能看到。
            includeStabilityButton.contentHorizontalAlignment = .leading
            includeStabilityButton.tintColor = .systemBlue
            includeStabilityButton.titleLabel?.font = .systemFont(ofSize: 12)
            includeStabilityButton.setTitleColor(.secondaryLabel, for: .normal)
            includeStabilityButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            includeStabilityButton.addTarget(self, action: #selector(toggleStabilityInclude), for: .touchUpInside)
            includeStabilityButton.heightAnchor.constraint(equalToConstant: 24).isActive = true
            bodyViews.append(paddedHorizontal(includeStabilityButton))
        }
        // 1.6.4：内容区通栏（左右到卡片边），其它元素保持 16pt 边距。
        bodyViews += [contentHost, paddedHorizontal(progressBar), paddedHorizontal(hintLabel), paddedHorizontal(buttons)]
        let body = UIStackView(arrangedSubviews: bodyViews)
        body.axis = .vertical
        body.spacing = 8
        body.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(body)
        scrollView.delegate = self
        scrollIndicatorHost = body
        scrollIndicator.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.55)
        scrollIndicator.layer.cornerRadius = 2
        scrollIndicator.isHidden = true
        body.addSubview(scrollIndicator)

        NSLayoutConstraint.activate([
            dim.topAnchor.constraint(equalTo: view.topAnchor),
            dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 340),
            card.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.60),
            body.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            model.heightAnchor.constraint(equalToConstant: 30),
            scrollView.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 6),
            scrollView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -6),
            scrollView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: -6),
            contentHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 100),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -18),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -18)
        ])
        resetButtons()
        // 1.5.81 修复：故障诊断面板初始化也要换成 8 组组合步骤，而不是完整稳定性检测目录。
        if ae8Mode { steps = Self.faultStepDefs.map { DiagnosisRunStep(def: $0) } }
        buildRows()
        progressBar.reset()
        if ae8Mode {
            hintLabel.text = CWL("点「开始诊断」后逐组干净重握手试投屏，成功即停。")
        } else {
            refreshStabilityToggle()
        }
    }

    /// 1.6.3：切换「5 分钟稳定性测试」，并把预计时长写进提示。
    @objc private func toggleStabilityInclude() {
        includeStability.toggle()
        refreshStabilityToggle()
    }

    private func refreshStabilityToggle() {
        includeStabilityButton.setImage(
            UIImage(systemName: includeStability ? "checkmark.square.fill" : "square"), for: .normal)
        includeStabilityButton.setTitle("  " + CWL("5 分钟稳定性测试") + CWL("（耗时较长）"), for: .normal)
        guard runPhase == .idle else { return }
        hintLabel.text = includeStability
            ? CWL("诊断约 8–11 分钟（含 5 分钟稳定性测试），中途会短暂丢失投屏画面。点开始诊断后会停止当前投屏，请将车辆停到安全处再做测试。")
            : CWL("诊断约 3–6 分钟，中途会短暂丢失投屏画面。点开始诊断后会停止当前投屏，请将车辆停到安全处再做测试。")
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateScrollIndicator()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateScrollIndicator()
    }

    /// 可视滑动条：贴在滚动区最右（离右缘 6pt、宽 4pt），行尾对勾已留边，不会盖住。
    private func updateScrollIndicator() {
        guard let host = scrollIndicatorHost else { return }
        let content = scrollView.contentSize.height - scrollView.bounds.height
        guard content > 0 else {
            scrollIndicator.isHidden = true
            return
        }
        let track = scrollView.bounds.height
        let thumb = max(28, track * (scrollView.bounds.height / scrollView.contentSize.height))
        let y = scrollView.contentOffset.y / content * (track - thumb)
        let frameInHost = scrollView.convert(scrollView.bounds, to: host)
        scrollIndicator.frame = CGRect(x: frameInHost.maxX - 6, y: frameInHost.minY + y, width: 3, height: thumb)
        scrollIndicator.isHidden = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard presentingViewController == nil, presentedViewController == nil else { return }
        if runPhase == .running { resetToIdle() }
    }

    // MARK: - 按钮与状态

    private func resetButtons() {
        switch runPhase {
        case .idle:
            primaryButton.setTitle(ae8Mode ? CWL("故障排查") : CWL("开始诊断"), for: .normal)
            primaryButton.backgroundColor = .systemBlue
            primaryButton.isEnabled = true
            secondaryButton.setTitle(CWL("关闭"), for: .normal)
            secondaryButton.isEnabled = true
        case .running:
            primaryButton.setTitle(CWL("停止诊断"), for: .normal)
            primaryButton.backgroundColor = .systemRed
            primaryButton.isEnabled = true
            secondaryButton.setTitle(CWL("关闭"), for: .normal)
            secondaryButton.isEnabled = true
        case .finished:
            // 1.5.85：故障排查结束停留结果页，可「再排查一次」，不自动关。
            primaryButton.setTitle(ae8Mode ? CWL("关闭") : (uploadPending ? CWL("确定并上传") : CWL("确定")), for: .normal)
            primaryButton.backgroundColor = .systemBlue
            primaryButton.isEnabled = true
            secondaryButton.setTitle(ae8Mode ? CWL("再排查一次") : CWL("再试一次"), for: .normal)
            secondaryButton.isEnabled = true
        }
        modelButton?.isEnabled = runPhase != .running
        guideButton.isEnabled = true
    }

    @objc private func primaryTapped() {
        switch runPhase {
        case .idle:
            // 1.5.85：故障排查必须先选车型；稳定性检测沿用原流程。
            if ae8Mode {
                guard faultSelectedModel != nil else {
                    promptSelectModel()
                    return
                }
                startRun()
            } else {
                confirmSafety()
            }
        case .running:
            resetToIdle()
        case .finished:
            if uploadPending, let report = lastReport { owner?.diagnosticUpload(report) }
            dismiss(animated: true)
        }
    }

    @objc private func secondaryTapped() {
        switch runPhase {
        case .idle:
            dismiss(animated: true)
        case .running:
            resetToIdle()
        case .finished:
            // 1.5.85：故障排查「再排查一次」直接重跑，不再弹安全确认。
            resetToIdle()
            if ae8Mode {
                if faultSelectedModel != nil { startRun() } else { promptSelectModel() }
            } else {
                confirmSafety()
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if runPhase == .idle {
            scrollView.setContentOffset(.zero, animated: false)
        }
    }

    @objc private func closePanel() {
        stopAllBars()
        if runPhase == .running { resetToIdle() }
        // 1.5.79：关面板时恢复上传标签，避免影响稳定性检测包命名。
        owner?.diagnosticUploadLabel = CWL("稳定性检测")
        owner?.diagnosticForceLegacyStack = false
        dismiss(animated: true)
    }

    private func resetToIdle() {
        stopAllBars()
        generation = UUID()
        pageSource = .off
        lastFocusStepID = nil
        owner?.diagnosticComboPageProvider = nil
        owner?.diagnosticHoldAutoStart(false)
        owner?.diagnosticCancelComboSweep()
        if didStartCasting {
            didStartCasting = false
            owner?.diagnosticStopCasting()
        }
        // 1.6.1：降过档就还原，下次正常投屏仍按原画质。
        owner?.diagnosticRestoreSourceSize()
        // 1.6.2：中断/关面板也要清掉探测状态、还原实验开关（诊断只取数，不动用户设置）。
        owner?.diagnosticClearProbe()
        if ae8Mode { restoreFaultDefaults() }
        owner?.diagnosticUpdatePage(nil)
        owner?.diagnosticPreviewPage(nil)
        runPhase = .idle
        // 1.5.78 修复：AE8 故障诊断面板初始化时也只显示 8 组组合，而不是整条稳定性检测链。
        steps = ae8Mode ? Self.faultStepDefs.map { DiagnosisRunStep(def: $0) }
                        : DiagnosisCatalog.steps().map { DiagnosisRunStep(def: $0) }
        startedAt = nil
        uploadPending = false
        environmentFailed = false
        lastReport = nil
        measuredTestFPS = 0
        measuredRealFPS = 0
        measuredRestoreFPS = 0
        closeRecommendationCard()
        buildRows()
        progressBar.reset()
        if ae8Mode {
            hintLabel.text = CWL("点「开始诊断」后逐组干净重握手试投屏，成功即停。")
        } else {
            refreshStabilityToggle()
        }
        scrollView.isScrollEnabled = true
        DispatchQueue.main.async { [weak self] in
            self?.scrollView.setContentOffset(.zero, animated: false)
        }
        resetButtons()
    }

    private func confirmSafety() {
        let alert = UIAlertController(title: CWL("开始诊断前"),
                                      message: CWL("诊断会中断当前投屏，请停车操作。确认后先停止现有投屏。\n中途会短暂丢失投屏画面。故障诊断约 6–12 分钟，稳定性检测约 3–6 分钟。"),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("开始"), style: .default) { [weak self] _ in
            self?.startRun()
        })
        present(alert, animated: true)
    }

    private func startRun() {
        guard runPhase == .idle, owner != nil else { return }
        runPhase = .running
        generation = UUID()
        startedAt = Date()
        pageSource = .off
        lastFocusStepID = nil
        owner?.diagnosticComboPageProvider = nil
        owner?.diagnosticHoldAutoStart(true)
        owner?.diagnosticStatsLines.removeAll()
        uploadPending = false
        environmentFailed = false
        lastReport = nil
        steps = ae8Mode ? Self.faultStepDefs.map { DiagnosisRunStep(def: $0) }
                        : DiagnosisCatalog.steps().map { DiagnosisRunStep(def: $0) }
        buildRows()
        progressBar.setProgress(0)
        resetButtons()
        scrollView.isScrollEnabled = false
        scrollView.setContentOffset(.zero, animated: false)
        updateScrollIndicator()
        if ae8Mode {
            beginFaultRun()
            return
        }
        beginStep("0")
        // 1.5.89：等投屏真正停完再进下一步，端口探测才准。
        owner?.diagnosticStopCastingAndWait { [weak self] in
            guard let self else { return }
            self.completeStep("0", .ok, detail: CWL("已确认（投屏已完全停止）")) { me in me.runEnvIsolation() }
        }
    }

    // MARK: - AE8 故障诊断（1.5.78：组合尝试，不测帧率码率）

    private struct FaultCombo {
        let name: String
        let fallback: Bool
        let phoneScreen: Bool
        let noSupport: Bool
        /// 1.5.87：旧协议（6.2 老实现），内部临时切换，无需用户开关。
        var legacy: Bool = false
    }

    private static let faultCombos: [FaultCombo] = [
        .init(name: "正常·仪表·可扩展", fallback: false, phoneScreen: false, noSupport: false),
        .init(name: "正常·手机·可扩展", fallback: false, phoneScreen: true, noSupport: false),
        .init(name: "正常·仪表·不扩展", fallback: false, phoneScreen: false, noSupport: true),
        .init(name: "正常·手机·不扩展", fallback: false, phoneScreen: true, noSupport: true),
        .init(name: "备用·仪表·可扩展", fallback: true, phoneScreen: false, noSupport: false),
        .init(name: "备用·手机·可扩展", fallback: true, phoneScreen: true, noSupport: false),
        .init(name: "备用·仪表·不扩展", fallback: true, phoneScreen: false, noSupport: true),
        .init(name: "备用·手机·不扩展", fallback: true, phoneScreen: true, noSupport: true),
        .init(name: "旧协议·仪表·可扩展", fallback: false, phoneScreen: false, noSupport: false, legacy: true),
        .init(name: "旧协议·手机·可扩展", fallback: false, phoneScreen: true, noSupport: false, legacy: true)
    ]

    private static var faultStepDefs: [DiagnosisStepDef] {
        let cpCheck = DiagnosisStepDef("fault-cp", CWL("CarPlay 前置检查"),
                                       phase: "组合尝试",
                                       action: "先确认 CarPlay 能出画（7000 控制 + 首帧）",
                                       screen: "本机预览",
                                       failure: "未出画 → 后续组合可能全失败，问题先在 CarPlay",
                                       fix: "重启 CarPlay/手机；确认 iOS 版本与车机兼容",
                                       upload: false)
        let combos = faultCombos.enumerated().map { index, combo in
            DiagnosisStepDef("fault-\(index + 1)", combo.name,
                             phase: "组合尝试",
                             action: "干净重握手 → 等首帧（≤28 秒）+ 稳定性采样",
                             screen: "仪表",
                             failure: "记录断点与轨迹，继续下一组",
                             fix: "成功即保持投屏；全部失败会汇总并上传",
                             upload: false)
        }
        return [cpCheck] + combos
    }

    /// 1.5.85：未选车型时的提示。
    private func promptSelectModel() {
        let alert = UIAlertController(
            title: CWL("请选择车型"),
            message: CWL("故障排查需要先选车型才能精准上报。不知道具体型号可点「手动输入车型」，或先跑「稳定性检测」看仪表名字。"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("知道了"), style: .default))
        present(alert, animated: true)
    }

    private var savedFaultDefaults: [String: Any] = [:]
    /// 1.6.2：一组组合的完整结果——基线数据 + 阶段 B 探测记录。
    private struct FaultGroupResult {
        enum Outcome { case ok, downgraded, failed }
        var index: Int
        var name: String
        var outcome: Outcome
        var stage: String = ""
        var firstFrameSeconds: Double?
        var fps: Double?
        var bitrateMbps: Double?
        var size: String = "-"
        var probes: [String] = []
    }
    private var faultResults: [FaultGroupResult] = []
    /// 1.5.84：失败组的断点轨迹（每 2 秒采一次）。
    private var faultStageTrail: [String] = []
    /// 1.5.86：CarPlay 前置检查结果——未出画时 8 组失败要归因到 CarPlay，而不是仪表。
    private var faultCarPlayOK = true
    /// 201：前置检查最多试 2 次，每次 10 秒，中间停 8 秒；两次都不出画就停手，不再跑 10 组。
    private static let faultCarPlayAttempts = 2
    private static let faultCarPlayWindow: TimeInterval = 10
    /// 201：诊断里「停投屏 → 再请求」的最小间隔，给 iPhone 收上一次会话的时间。
    private static let restartPause: TimeInterval = 8
    private var faultCarPlayTried = 0

    /// 1.6.2：阶段 B 定向探测（只对「握手通了、就差画面」的组，一命中即停）。
    private enum FaultProbe: Int, CaseIterable {
        case frame30, sizeThreeQuarters, jpeg, frame25, sizeHalf, legacyNoSupport
        var title: String {
            switch self {
            case .frame30: return CWL("帧率 30")
            case .sizeThreeQuarters: return CWL("缩到 3/4")
            case .jpeg: return CWL("改 JPEG")
            case .frame25: return CWL("帧率 25")
            case .sizeHalf: return CWL("缩到 1/2")
            case .legacyNoSupport: return CWL("旧协议不带能力")
            }
        }
    }
    private var faultProbeIndex = 0
    private var faultProbeGroups = 0
    private var faultProbeDeadline: Date?
    private var faultProbeBaseSize: InstrumentFrameSize?
    private var faultPending: FaultGroupResult?
    private static let faultProbeGroupLimit = 3
    private static let faultProbeWindow: TimeInterval = 20
    private static let faultStageBBudget: TimeInterval = 360

    /// 1.5.84：当前断点（等级越高越接近出画）。
    private func faultStageNow() -> (rank: Int, text: String) {
        if owner?.diagnosticFirstFrameSentAt != nil { return (5, CWL("首帧")) }
        if owner?.diagnosticMeterSizeTextNow != nil { return (4, CWL("媒体配置")) }
        if owner?.diagnosticConfigSeen == true { return (3, CWL("配置通知")) }
        if owner?.diagnosticCapabilitySeen == true { return (2, CWL("能力回执")) }
        if owner?.diagnosticMeterNameNow != nil { return (1, CWL("HUName")) }
        return (0, CWL("10930/握手"))
    }

    private func beginFaultRun() {
        owner?.diagnosticForceLegacyStack = false
        guard let model = faultSelectedModel else {
            promptSelectModel()
            return
        }
        owner?.diagnosticSetModel(model)
        savedFaultDefaults = [
            "ae8FallbackChannel": UserDefaults.standard.object(forKey: "ae8FallbackChannel") as Any,
            "zeehoExpPhoneScreenDisplay": UserDefaults.standard.object(forKey: "zeehoExpPhoneScreenDisplay") as Any,
            "zeehoExpNoSupportFunctionEx": UserDefaults.standard.object(forKey: "zeehoExpNoSupportFunctionEx") as Any
        ]
        // 1.6.2：把原始开关值另存一份——万一诊断中途崩溃/被杀，下次启动也能还原，绝不留下改动。
        var snapshot: [String] = []
        for key in ["ae8FallbackChannel", "zeehoExpPhoneScreenDisplay", "zeehoExpNoSupportFunctionEx"] {
            if let value = UserDefaults.standard.object(forKey: key) as? Bool {
                snapshot.append(key + "=" + (value ? "1" : "0"))
            }
        }
        UserDefaults.standard.set(snapshot.joined(separator: ";"), forKey: Self.faultSwitchBackupKey)
        faultResults.removeAll()
        faultProbeGroups = 0
        faultProbeDeadline = nil
        faultProbeBaseSize = nil
        faultPending = nil
        // 1.6.3：故障诊断从空条开始，之后每完成一组推进一格。
        progressBar.setProgress(0)
        owner?.diagnosticStopCasting()
        hintLabel.text = CWL("先做 CarPlay 前置检查，再逐组测试 10 个组合")
        runFaultCarPlayCheck()
    }

    /// 1.5.86：先确认 CarPlay 本身能出画——否则仪表再对也投不上，先归因到 CarPlay。
    /// 201：最多试 2 次（每次 10 秒、中间停 8 秒）；两次都不出画就停手，不再跑 10 组。
    private func runFaultCarPlayCheck() {
        beginStep("fault-cp")
        faultCarPlayTried = 0
        runFaultCarPlayAttempt()
    }

    private func runFaultCarPlayAttempt() {
        guard runPhase == .running else { return }
        faultCarPlayTried += 1
        owner?.diagnosticStopCasting()
        hintLabel.text = CWL("CarPlay 前置检查：第 {1}/{2} 次，{3} 秒后启动…", [
            String(faultCarPlayTried), String(Self.faultCarPlayAttempts), String(Int(Self.restartPause))
        ])
        pushPage()
        schedule(Self.restartPause) { me in
            guard me.runPhase == .running else { return }
            me.owner?.diagnosticRestartCasting(keepPage: false)
            let began = Date()
            me.poll(until: began.addingTimeInterval(Self.faultCarPlayWindow),
                    { $0.owner?.diagnosticCarPlayFirstAt.map { $0 >= began } == true },
                    then: { m in
                        m.faultCarPlayOK = true
                        m.completeStep("fault-cp", .ok, detail: CWL("CarPlay 已出画")) { mm in
                            mm.runFaultCombo(0)
                        }
                    },
                    onTimeout: { m in
                        m.faultCarPlayOK = false
                        if m.faultCarPlayTried < Self.faultCarPlayAttempts {
                            m.runFaultCarPlayAttempt()
                        } else {
                            m.faultCarPlayGaveUp()
                        }
                    })
        }
    }

    /// 201：两次前置检查都没出画——手机端 CarPlay 起不来，10 组不用跑了。
    private func faultCarPlayGaveUp() {
        faultCarPlayOK = false
        let text = carPlayStageText(times: Self.faultCarPlayAttempts)
        hintLabel.text = CWL("CarPlay 没出画，已停手：先修手机端，再跑组合。")
        completeStep("fault-cp", .warn, detail: text) { me in
            me.finishRun(outcome: .failed, reason: text, upload: true)
        }
    }

    /// 201：把这次 CarPlay 走到哪一步写成一句人话（0 没连上 / 1 控制连接 / 2 配对通过 / 3 开始播放）。
    private func carPlayStageText(times: Int) -> String {
        switch owner?.diagnosticCarPlayStage ?? 0 {
        case 0:
            return CWL("CarPlay 没来连（试了 {1} 次），先重启手机再试", [String(times)])
        case 1:
            return CWL("CarPlay 连上了，但配对校验没通过（试了 {1} 次），先重启手机", [String(times)])
        case 2:
            return CWL("配对校验通过，但没收到「开始播放」（试了 {1} 次）", [String(times)])
        default:
            return CWL("已开始播放，但没有画面（试了 {1} 次）", [String(times)])
        }
    }

    /// 201：CarPlay 没起来时附在结论后面的三步排查。
    private func carPlayTroubleshootingHint() -> String {
        return CWL("先试：① 重启手机 ② 关蓝牙再启动 ③ 设置→通用→CarPlay 里删掉 CarWithin 重新配对")
    }

    private func applyFaultCombo(_ combo: FaultCombo) {
        UserDefaults.standard.set(combo.fallback, forKey: "ae8FallbackChannel")
        UserDefaults.standard.set(combo.phoneScreen, forKey: "zeehoExpPhoneScreenDisplay")
        UserDefaults.standard.set(combo.noSupport, forKey: "zeehoExpNoSupportFunctionEx")
    }

    private func restoreFaultDefaults() {
        if let v = savedFaultDefaults["ae8FallbackChannel"] {
            UserDefaults.standard.set(v, forKey: "ae8FallbackChannel")
        }
        if let v = savedFaultDefaults["zeehoExpPhoneScreenDisplay"] {
            UserDefaults.standard.set(v, forKey: "zeehoExpPhoneScreenDisplay")
        }
        if let v = savedFaultDefaults["zeehoExpNoSupportFunctionEx"] {
            UserDefaults.standard.set(v, forKey: "zeehoExpNoSupportFunctionEx")
        }
        // 1.6.2：还原完成就撤掉崩溃兜底标记。
        UserDefaults.standard.removeObject(forKey: Self.faultSwitchBackupKey)
    }

    /// 1.6.2：故障诊断改动过的那三个实验开关——崩溃后下次启动据此还原。
    static let faultSwitchBackupKey = "faultDiagnosisSwitchBackup"

    private func runFaultCombo(_ index: Int) {
        guard runPhase == .running else { return }
        guard index < Self.faultCombos.count else {
            faultSweepFinished()
            return
        }
        let combo = Self.faultCombos[index]
        let id = "fault-\(index + 1)"
        beginStep(id)
        owner?.diagnosticClearProbe()
        applyFaultCombo(combo)
        owner?.diagnosticForceLegacyStack = combo.legacy
        faultStageTrail.removeAll()
        var bestRank = 0
        var bestText = CWL("10930/握手")
        var stageTimer: Timer?
        owner?.diagnosticStopCasting()
        schedule(Self.restartPause) { me in
            guard me.runPhase == .running else { return }
            me.owner?.diagnosticRestartCasting(keepPage: false)
            let began = Date()
            // 1.5.84：失败组每 2 秒记录一次断点轨迹（取走到的最远阶段）。
            stageTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak me] _ in
                guard let me else { return }
                let stage = me.faultStageNow()
                if stage.rank > bestRank { bestRank = stage.rank; bestText = stage.text }
                if me.faultStageTrail.last != stage.text { me.faultStageTrail.append(stage.text) }
            }
            me.poll(until: began.addingTimeInterval(28),
                    { $0.owner?.diagnosticFirstFrameSentAt.map { $0 >= began } == true },
                    then: { m in
                        stageTimer?.invalidate()
                        // 1.5.90：出画后照样采样 10 秒；行动条只流动高光，不按这 10 秒推进。
                        m.startBar(id)
                        m.hintLabel.text = combo.name + CWL("：出画，采样 10 秒稳定性…")
                        let firstFrame = Date().timeIntervalSince(began)
                        m.schedule(10.0) { mm in
                            let fps = mm.owner?.diagnosticFPS ?? 0
                            let stable = mm.owner?.diagnosticHasVideo == true && fps > 0.5
                            var result = FaultGroupResult(index: index, name: combo.name,
                                                          outcome: stable ? .ok : .failed)
                            result.firstFrameSeconds = firstFrame
                            result.fps = fps
                            result.bitrateMbps = mm.owner?.diagnosticBitrateMbps
                            result.size = mm.owner?.diagnosticMeterSizeTextNow ?? "-"
                            if !stable { result.stage = CWL("出画后掉线") }
                            mm.finishFaultGroup(result)
                        }
                    },
                    onTimeout: { m in
                        stageTimer?.invalidate()
                        let stageText = bestRank > 0 ? bestText : CWL("10930/握手")
                        let trail = m.faultStageTrail.suffix(4).joined(separator: "→")
                        var result = FaultGroupResult(index: index, name: combo.name, outcome: .failed)
                        result.stage = stageText + (m.faultStageTrail.count > 1 ? "（轨迹 \(trail)）" : "")
                        // 1.6.2：握手通了、只差画面 → 进阶段 B 定向探测，而不是直接判死。
                        if bestRank >= 2, m.faultProbeGroups < Self.faultProbeGroupLimit {
                            m.startFaultProbes(result, combo: combo)
                        } else {
                            if !m.faultCarPlayOK { result.stage += CWL("（CarPlay 未出画）") }
                            m.finishFaultGroup(result)
                        }
                    })
        }
    }

    /// 1.6.2：阶段 B——对「握手通了、就差画面」的组逐档探测，一命中即停。
    private func startFaultProbes(_ result: FaultGroupResult, combo: FaultCombo) {
        guard runPhase == .running else { return }
        faultProbeGroups += 1
        faultProbeIndex = 0
        faultProbeDeadline = Date().addingTimeInterval(Self.faultStageBBudget)
        faultProbeBaseSize = owner?.diagnosticCurrentSourceSize
        faultPending = result
        hintLabel.text = combo.name + CWL("：未出画，开始逐档探测…")
        runNextFaultProbe(combo: combo)
    }

    private func runNextFaultProbe(combo: FaultCombo) {
        guard runPhase == .running, let pending = faultPending else { return }
        guard faultProbeIndex < FaultProbe.allCases.count,
              Date() < (faultProbeDeadline ?? .distantPast) else {
            var ended = pending
            if Date() >= (faultProbeDeadline ?? .distantPast) {
                ended.probes.append(CWL("（阶段 B 超时，剩余档未试）"))
            }
            finishFaultGroup(ended)
            return
        }
        let probe = FaultProbe.allCases[faultProbeIndex]
        faultProbeIndex += 1
        applyFaultCombo(combo)
        owner?.diagnosticForceLegacyStack = combo.legacy
        applyFaultProbe(probe)
        owner?.diagnosticStopCasting()
        schedule(Self.restartPause) { me in
            guard me.runPhase == .running else { return }
            me.owner?.diagnosticRestartCasting(keepPage: false)
            let began = Date()
            me.hintLabel.text = combo.name + CWL("：探测 ") + probe.title + CWL("…")
            me.poll(until: began.addingTimeInterval(Self.faultProbeWindow),
                    { $0.owner?.diagnosticFirstFrameSentAt.map { $0 >= began } == true },
                    then: { m in
                        let seconds = Date().timeIntervalSince(began)
                        let fps = m.owner?.diagnosticFPS ?? 0
                        var result = m.faultPending ?? pending
                        result.outcome = .downgraded
                        result.firstFrameSeconds = seconds
                        result.fps = fps
                        result.bitrateMbps = m.owner?.diagnosticBitrateMbps
                        result.size = m.owner?.diagnosticMeterSizeTextNow ?? "-"
                        result.probes.append(String(format: CWL("%@ → 出画 %.1f 秒 / %.1f FPS"), probe.title, seconds, fps))
                        m.faultPending = result
                        m.finishFaultGroup(result)
                    },
                    onTimeout: { m in
                        var result = m.faultPending ?? pending
                        result.probes.append(probe.title + CWL(" → 20 秒无画面"))
                        m.faultPending = result
                        m.runNextFaultProbe(combo: combo)
                    })
        }
    }

    /// 应用一档探测（只改本次会话，不写用户设置）。
    private func applyFaultProbe(_ probe: FaultProbe) {
        owner?.diagnosticClearProbe()
        switch probe {
        case .frame30:
            owner?.diagnosticProbeFrameRate = .fps30
        case .frame25:
            owner?.diagnosticProbeFrameRate = .fps25
        case .jpeg:
            owner?.diagnosticProbeJPEG = true
        case .sizeThreeQuarters:
            if let base = faultProbeBaseSize, let next = base.lowered() {
                owner?.diagnosticSetProbeSize(next, base: base)
            }
        case .sizeHalf:
            if let base = faultProbeBaseSize, let next = base.lowered(factor: 0.5) {
                owner?.diagnosticSetProbeSize(next, base: base)
            }
        case .legacyNoSupport:
            UserDefaults.standard.set(true, forKey: "zeehoExpNoSupportFunctionEx")
            owner?.diagnosticForceLegacyStack = true
        }
    }

    /// 收尾一组：写步骤行、清探测状态、进下一组。
    private func finishFaultGroup(_ result: FaultGroupResult) {
        faultResults.append(result)
        faultPending = nil
        owner?.diagnosticClearProbe()
        owner?.diagnosticForceLegacyStack = false
        if let base = faultProbeBaseSize { owner?.diagnosticSetProbeSize(nil, base: base) }
        faultProbeBaseSize = nil
        let id = "fault-\(result.index + 1)"
        let detail: String
        let state: DiagnosisStepState
        switch result.outcome {
        case .ok:
            detail = String(format: CWL("%@ → 稳定 %.1f FPS"), result.name, result.fps ?? 0)
            state = .ok
        case .downgraded:
            detail = result.name + CWL(" → 需降档 ") + result.size + String(format: " 才出画 · %.1f FPS", result.fps ?? 0)
            state = .warn
        case .failed:
            detail = result.name + " → " + CWL("断在 ") + result.stage +
                (result.probes.isEmpty ? "" : CWL("（已试 ") + "\(result.probes.count)" + CWL(" 档）"))
            state = .warn
        }
        completeStep(id, state, detail: detail) { m in m.runFaultCombo(result.index + 1) }
    }

    /// 1.6.2：10 组跑完——汇总；有「直接可用」的组合才重连保持投屏。
    private func faultSweepFinished() {
        owner?.diagnosticForceLegacyStack = false
        owner?.diagnosticClearProbe()
        let successes = faultResults.filter { $0.outcome == .ok }
        let downgraded = faultResults.filter { $0.outcome == .downgraded }
        guard !successes.isEmpty else {
            let reason: String
            if !downgraded.isEmpty {
                reason = String(format: CWL("没有直接可用的组合；%d 组需降档才能出画（已记录，可据此改默认值）。"), downgraded.count)
            } else if !faultCarPlayOK {
                reason = CWL("全部组合失败，且 CarPlay 未出画：问题在 CarPlay 侧（iOS/CarPlay 会话），不是仪表协议。")
            } else {
                reason = CWL("10 组组合全部无法投屏，各组断点与探测记录已保存。")
            }
            finishRun(outcome: downgraded.isEmpty ? .failed : .warning, reason: reason, upload: true)
            return
        }
        let best = successes[0]
        let combo = Self.faultCombos[best.index]
        hintLabel.text = String(format: CWL("全部测完：可用 %d/10 组。正在用推荐组合重连…"), successes.count)
        applyFaultCombo(combo)
        owner?.diagnosticStopCasting()
        schedule(Self.restartPause) { me in
            guard me.runPhase == .running else { return }
            me.owner?.diagnosticRestartCasting(keepPage: false)
            let began = Date()
            let extra = downgraded.isEmpty ? "" : String(format: CWL("；%d 组需降档"), downgraded.count)
            me.poll(until: began.addingTimeInterval(18),
                    { $0.owner?.diagnosticFirstFrameSentAt.map { $0 >= began } == true },
                    then: { m in
                        m.didStartCasting = false
                        m.finishRun(outcome: .pass,
                                    reason: String(format: CWL("可用组合 %d/10，推荐："), successes.count) + combo.name + extra + CWL("（已保持投屏）"),
                                    upload: true)
                    },
                    onTimeout: { m in
                        m.finishRun(outcome: .warning,
                                    reason: String(format: CWL("可用组合 %d/10，推荐："), successes.count) + combo.name + extra + CWL("（重连未保持，可手动启动）"),
                                    upload: true)
                    })
        }
    }

    /// 1.6.2：报告里的【10 组结果】固定段（成功的、降档的、失败的都记）。
    private func faultSummaryText() -> String {
        guard ae8Mode, !faultResults.isEmpty else { return "" }
        var lines: [String] = []
        for r in faultResults.sorted(by: { $0.index < $1.index }) {
            let outcome: String
            switch r.outcome {
            case .ok: outcome = "通过"
            case .downgraded: outcome = "需降档"
            case .failed: outcome = "失败"
            }
            var line = "\(r.index + 1) \(r.name) \(outcome)"
            if let s = r.firstFrameSeconds { line += String(format: " 首帧 %.1fs", s) }
            if let f = r.fps { line += String(format: " · %.1f FPS", f) }
            if let b = r.bitrateMbps { line += String(format: " · %.1f Mbit/s", b) }
            line += " · " + r.size
            if !r.stage.isEmpty { line += " · 断在 " + r.stage }
            lines.append(line)
            for probe in r.probes { lines.append("    " + probe) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 步骤

    private func buildRows() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        rowLabels.removeAll()
        rowTitles.removeAll()
        rowContainers.removeAll()
        rowDetails.removeAll()
        rowBars.removeAll()
        // 1.6.5：故障诊断的「说明」放进可滚动区顶部，每条一行，不固定占高。
        if ae8Mode {
            let legend = makeFaultLegendLabel()
            stack.addArrangedSubview(legend)
            stack.setCustomSpacing(10, after: legend)
        }
        var currentPhase = ""
        for (index, step) in steps.enumerated() {
            if step.def.phase != currentPhase {
                currentPhase = step.def.phase
                addPhase(currentPhase)
            }
            // 1.5.88：双行步骤——第一行序号+名称+状态，第二行灰色说明；行底细分割线 + 行动条。
            let container = UIView()
            container.translatesAutoresizingMaskIntoConstraints = false

            let number = UILabel()
            number.text = "\(index + 1)"
            number.font = .systemFont(ofSize: 10)
            number.textColor = .tertiaryLabel
            number.textAlignment = .right
            number.setContentHuggingPriority(.required, for: .horizontal)
            let name = UILabel()
            name.text = step.def.title
            name.font = .systemFont(ofSize: 12.5, weight: .semibold)
            name.numberOfLines = 0
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let state = UILabel()
            state.font = .systemFont(ofSize: 10.5, weight: .semibold)
            state.textAlignment = .right
            state.numberOfLines = 0
            state.setContentHuggingPriority(.required, for: .horizontal)
            state.setContentCompressionResistancePriority(.required, for: .horizontal)
            let line1 = UIStackView(arrangedSubviews: [number, name, state])
            line1.axis = .horizontal
            line1.spacing = 6
            line1.alignment = .firstBaseline
            line1.translatesAutoresizingMaskIntoConstraints = false
            number.widthAnchor.constraint(equalToConstant: 16).isActive = true

            let detailLabel = UILabel()
            detailLabel.font = .systemFont(ofSize: 11)
            detailLabel.textColor = .secondaryLabel
            detailLabel.numberOfLines = 0
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            detailLabel.text = step.detail

            let bar = ShimmerBarView()
            bar.translatesAutoresizingMaskIntoConstraints = false

            container.addSubview(line1)
            container.addSubview(detailLabel)
            container.addSubview(bar)
            NSLayoutConstraint.activate([
                line1.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
                line1.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                line1.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                detailLabel.topAnchor.constraint(equalTo: line1.bottomAnchor, constant: 2),
                detailLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 22),
                detailLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                bar.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 4),
                bar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 22),
                bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                bar.heightAnchor.constraint(equalToConstant: 2.5),
                // 1.6.4：去掉每步下面的分割线（用户要求），行距由行动条自身收尾。
                bar.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4)
            ])
            stack.addArrangedSubview(container)
            rowLabels[step.def.id] = state
            rowTitles[step.def.id] = name
            rowContainers[step.def.id] = container
            rowDetails[step.def.id] = detailLabel
            rowBars[step.def.id] = bar
        }
    }

    /// 1.6.3：阶段标题改成圆角小标签（只占文字宽度、左对齐）。
    /// 1.6.5：故障诊断顶部「说明」——每条一行。
    private func makeFaultLegendLabel() -> UILabel {
        let lines = [
            CWL("说明："),
            CWL("正常＝走常规链路"),
            CWL("备用＝给 10711 不回话的车用"),
            CWL("仪表＝握手时向仪表报仪表尺寸"),
            CWL("手机＝握手时向仪表报手机尺寸"),
            CWL("可扩展＝连接时声明支持扩展能力"),
            CWL("不扩展＝不声明支持扩展能力"),
            CWL("旧协议＝一代屏老协议")
        ]
        let label = UILabel()
        label.text = lines.joined(separator: "\n")
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        return label
    }

    private func addPhase(_ text: String) {
        let pill = makePhasePill(text)
        let row = UIView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            pill.topAnchor.constraint(equalTo: row.topAnchor),
            pill.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            // 1.6.6：阶段标题改成通栏横条（左右与步骤行对齐）。
            pill.trailingAnchor.constraint(equalTo: row.trailingAnchor)
        ])
        stack.addArrangedSubview(row)
        stack.setCustomSpacing(7, after: row)
    }

    private func render(_ id: String) {
        guard let index = stepIndex(id), let state = rowLabels[id], let title = rowTitles[id] else { return }
        let step = steps[index]
        let color: UIColor
        switch step.state {
        case .ok: color = .systemGreen
        case .warn: color = .systemOrange
        case .fail: color = .systemRed
        case .running: color = .systemBlue
        case .info: color = .secondaryLabel
        case .skipped: color = .tertiaryLabel
        case .pending: color = .label
        }
        title.textColor = step.state == .pending ? .label : color
        // 1.5.88：第一行只放状态词，具体信息放到第二行。
        let stateText: String
        switch step.state {
        case .ok: stateText = CWL("✓ 通过")
        case .warn: stateText = CWL("⚠ 警告")
        case .fail: stateText = CWL("✗ 失败")
        case .running: stateText = CWL("● 检查中")
        case .info: stateText = CWL("已记录")
        case .skipped: stateText = CWL("– 已跳过")
        case .pending: stateText = CWL("待检")
        }
        state.text = stateText
        state.textColor = step.state == .pending ? .tertiaryLabel : color
        rowDetails[id]?.text = step.detail
        if step.state != .running {
            finishBar(id, state: step.state)
        }
    }

    // MARK: - 1.5.90 行动条动画

    /// 1.5.90：行动条只流动高光，不按预估/实测时长推进；读秒保留，只表示这一步已经跑了多久。
    private func startBar(_ id: String) {
        guard let bar = rowBars[id] else { return }
        stopAllBars(except: id)
        bar.beginFlow()
        barTimerId = id
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.barTimerId == id,
                  let index = self.stepIndex(id), let started = self.steps[index].startedAt else { return }
            self.rowLabels[id]?.text = CWL("● 检查中 ") + "\(Int(Date().timeIntervalSince(started)))s"
        }
        barTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// 1.5.90：结束态按状态色铺满；跳过/待检保持空条。
    private func finishBar(_ id: String, state: DiagnosisStepState) {
        if barTimerId == id {
            barTimer?.invalidate(); barTimer = nil; barTimerId = nil
        }
        guard let bar = rowBars[id] else { return }
        switch state {
        case .ok: bar.endFlow(color: .systemGreen, filled: true)
        case .warn: bar.endFlow(color: .systemOrange, filled: true)
        case .fail: bar.endFlow(color: .systemRed, filled: true)
        case .info: bar.endFlow(color: .secondaryLabel, filled: true)
        case .skipped, .pending: bar.endFlow(color: .systemGray4, filled: false)
        case .running: return
        }
    }

    private func stopAllBars(except: String? = nil) {
        if let id = barTimerId, id != except {
            barTimer?.invalidate(); barTimer = nil; barTimerId = nil
        }
        for (id, bar) in rowBars where id != except {
            bar.haltFlow()
        }
    }

    private func statusMark(_ state: DiagnosisStepState) -> String {
        switch state {
        case .ok: return "✓"
        case .warn: return "!"
        case .fail: return "✗"
        case .info: return "i"
        case .skipped: return "–"
        case .running: return "…"
        case .pending: return ""
        }
    }

    private func stepIndex(_ id: String) -> Int? {
        steps.firstIndex { $0.def.id == id }
    }

    private func beginStep(_ id: String) {
        guard let index = stepIndex(id) else { return }
        lastFocusStepID = id
        steps[index].state = .running
        steps[index].startedAt = Date()
        steps[index].detail = ""
        render(id)
        startBar(id)
        hintLabel.text = CWL("正在检查 {1}…", [steps[index].def.title])
        pushPage()
        scrollToCurrent(id)
    }

    private func scrollToCurrent(_ id: String) {
        guard let container = rowContainers[id] else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.view.layoutIfNeeded()
            let rect = container.convert(container.bounds, to: self.scrollView)
            self.scrollView.scrollRectToVisible(rect.insetBy(dx: 0, dy: -6), animated: true)
        }
    }

    private func finishStep(_ id: String, _ state: DiagnosisStepState, detail: String = "") {
        guard let index = stepIndex(id) else { return }
        if let started = steps[index].startedAt {
            steps[index].duration = Date().timeIntervalSince(started)
        }
        steps[index].state = state
        steps[index].detail = detail
        render(id)
        progressBar.setProgress(progressValue)
    }
    /// 每步至少停留 1.2 秒，但不显示读秒。
    private func completeStep(_ id: String, _ state: DiagnosisStepState, detail: String = "",
                              then: @escaping (OneClickDiagnosisViewController) -> Void) {
        guard let index = stepIndex(id) else { return }
        let elapsed = steps[index].startedAt.map { Date().timeIntervalSince($0) } ?? 1.2
        schedule(max(0, 1.2 - elapsed)) { me in
            me.finishStep(id, state, detail: detail)
            then(me)
        }
    }

    private func failStep(_ id: String, _ detail: String, reason: String, upload: Bool) {
        completeStep(id, .fail, detail: detail) { me in
            me.finishRun(outcome: .failed, reason: reason, upload: upload)
        }
    }

    /// 已跑完的步数占比（跳过/记录也算跑完）。
    private var progressValue: CGFloat {
        let done = steps.filter {
            $0.state == .ok || $0.state == .warn || $0.state == .fail || $0.state == .info || $0.state == .skipped
        }.count
        return CGFloat(done) / CGFloat(max(1, steps.count))
    }

    private func pushPage() {
        guard runPhase == .running, pageSource != .off, let owner else { return }
        let page = buildPage()
        owner.diagnosticUpdatePage(page)
        // 1.5.75：手机预览框同步显示诊断页，和仪表一致。
        owner.diagnosticPreviewPage(page)
    }

    private func buildPage() -> ZeehoDiagnosticPage {
        let leftDefs = steps.filter { $0.def.phase == "一、前置阶段" || $0.def.phase == "二、网络与 PXC 链路" }
        let rightDefs = steps.filter { $0.def.phase == "三、编码与测试图" || $0.def.phase == "四、CarPlay" || $0.def.phase == "五、恢复与汇总" }
        let current = steps.first(where: { $0.state == .running })
            ?? steps.first(where: { $0.def.id == lastFocusStepID })
        func phases(_ list: [DiagnosisRunStep]) -> [ZeehoDiagnosticPhaseView] {
            var result: [ZeehoDiagnosticPhaseView] = []
            for step in list {
                let level: ZeehoDiagnosticLine.Level
                switch step.state {
                case .ok: level = .ok
                case .warn: level = .warn
                case .fail: level = .fail
                case .running: level = .running
                case .info: level = .info
                case .pending, .skipped: level = .pending
                }
                let view = ZeehoDiagnosticStepView(id: step.def.id, text: step.def.title,
                                                   detail: step.detail, level: level,
                                                   number: (steps.firstIndex { $0.def.id == step.def.id } ?? 0) + 1)
                if let last = result.last, last.title == step.def.phase {
                    result[result.count - 1].steps.append(view)
                } else {
                    result.append(ZeehoDiagnosticPhaseView(title: step.def.phase, steps: [view]))
                }
            }
            return result
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        let done = steps.filter {
            $0.state == .ok || $0.state == .warn || $0.state == .fail || $0.state == .info || $0.state == .skipped
        }.count
        let stepNumber = current.flatMap { c in steps.firstIndex { $0.def.id == c.def.id } }.map { $0 + 1 } ?? 0
        return ZeehoDiagnosticPage(
            title: CWL("CarWithin 一键诊断"),
            subtitle: CWL("{1} · v{2} · 第 {3}/{4} 步", [owner?.diagnosticModelName ?? "-", "\(version)（\(build)）", String(stepNumber), String(steps.count)]),
            left: phases(leftDefs),
            right: phases(rightDefs),
            currentStepID: current?.def.id,
            currentHint: hintLabel.text ?? "",
            progressText: "\(done)/\(steps.count)",
            progress: Double(done) / Double(max(1, steps.count)),
            comboBoard: pageSource == .comboBoard ? makeComboBoard() : nil)
    }

    private func makeComboBoard() -> ZeehoComboBoard {
        let results = owner?.diagnosticComboResults ?? []
        let group = owner?.diagnosticComboGroupIndex
        let round = owner?.diagnosticComboRoundIndex ?? 0
        var cells: [ZeehoComboCell] = []
        var currentIndex = -1
        for r in 0..<3 {
            for g in 0..<3 {
                let isCurrent = group == g && round == r
                if isCurrent { currentIndex = cells.count }
                let title = results.indices.contains(g) ? results[g].combo.title : "组 \(g + 1)"
                if results.indices.contains(g), results[g].attempts.indices.contains(r) {
                    let attempt = results[g].attempts[r]
                    let ok = attempt.isSuccess
                    let fps = attempt.fps ?? 0
                    // 1.5.84：没测到帧率时显示「已出画」，不再显示 0.0 FPS。
                    let resultText: String
                    if ok {
                        resultText = fps > 0.5 ? String(format: "✓ %.1f FPS", fps) : CWL("✓ 已出画")
                    } else {
                        resultText = CWL("✗ 失败")
                    }
                    cells.append(ZeehoComboCell(
                        title: title,
                        size: attempt.sizeText ?? "-",
                        result: resultText,
                        level: ok ? .ok : .fail))
                } else {
                    let runningText = isCurrent
                        ? String(format: CWL("进行中 %.0f FPS"), owner?.diagnosticFPS ?? 0)
                        : CWL("待测")
                    cells.append(ZeehoComboCell(
                        title: title, size: "-",
                        result: runningText,
                        level: isCurrent ? .running : .pending))
                }
            }
        }
        return ZeehoComboBoard(cells: cells, currentIndex: currentIndex)
    }

    // MARK: - 计时

    private func schedule(_ delay: Double, _ work: @escaping (OneClickDiagnosisViewController) -> Void) {
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.runPhase == .running, self.generation == token else { return }
            work(self)
        }
    }

    private func poll(until deadline: Date,
                      _ condition: @escaping (OneClickDiagnosisViewController) -> Bool,
                      then: @escaping (OneClickDiagnosisViewController) -> Void,
                      onTimeout: @escaping (OneClickDiagnosisViewController) -> Void) {
        schedule(0.25) { me in
            if condition(me) {
                then(me)
            } else if Date() > deadline {
                onTimeout(me)
            } else {
                me.poll(until: deadline, condition, then: then, onTimeout: onTimeout)
            }
        }
    }

    // MARK: - 30 步流程

    private func runEnvIsolation() {
        beginStep("1")
        let foreground = UIApplication.shared.applicationState == .active
        let detail = foreground ? CWL("前台；记录设置（本版不改系统开关）") : CWL("非前台")
        completeStep("1", foreground ? .info : .warn, detail: detail) { me in me.runPortRelease() }
    }

    private func runPortRelease() {
        beginStep("2")
        // 1.5.89：端口探测改为重试 + 只警告不中断——旧会话是异步关闭的，
        // 1.2 秒就判死会把「能正常投屏」误判成端口被占。
        schedule(1.2) { me in
            me.probePorts(attempt: 1, deadline: Date().addingTimeInterval(6))
        }
    }

    private func probePorts(attempt: Int, deadline: Date) {
        let ports: [UInt16] = [7000, 10922, 10711, 10710]
        // 1.5.89：优先在「本机 Wi-Fi 地址」上探测——这是我们真正要监听的地址，
        // 避开 0.0.0.0 与本机自己还在关闭的 socket 互相占用造成的误判。
        let localIP = ReceiverConfiguration.wifiIPv4Address()
        let busy = ports.filter { !PortProbe.isFree($0, on: localIP) }
        if busy.isEmpty {
            let detail = attempt > 1 ? CWL("空闲（第 \(attempt) 次探测）") : CWL("空闲")
            completeStep("2", .ok, detail: detail) { me in me.runVersion() }
            return
        }
        if Date() < deadline, attempt < 7 {
            schedule(1.0) { me in me.probePorts(attempt: attempt + 1, deadline: deadline) }
            return
        }
        // 仍占用：多为 TIME_WAIT 或本机旧会话残留，实测能投屏时可忽略；不中断诊断。
        completeStep("2", .warn,
                     detail: CWL("被占用：") + busy.map { String($0) }.joined(separator: ",")
                        + CWL("（多为 TIME_WAIT/本机旧会话，能投屏可忽略）")) { me in
            me.runVersion()
        }
    }

    private func runVersion() {
        beginStep("3")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        let os = UIDevice.current.systemVersion
        let model = owner?.diagnosticModelName ?? "-"
        completeStep("3", .ok, detail: "\(version)(\(build)) · iOS \(os) · \(model)") { me in
            me.runMFi()
        }
    }

    private func runMFi() {
        beginStep("4")
        if owner?.diagnosticHasMFi == true {
            completeStep("4", .ok, detail: CWL("已加载")) { me in me.runResources() }
        } else {
            environmentFailed = true
            failStep("4", CWL("缺失"), reason: CWL("MFi 身份缺失：重新导入身份或重装 App。"), upload: false)
        }
    }

    private func runResources() {
        beginStep("5")
        let mem = Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
        let thermal = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let serious = thermal == .serious || thermal == .critical
        let detail = "\(mem) MB" + (lowPower ? CWL(" · 低电量") : "") + (serious ? CWL(" · 热严重") : "")
        completeStep("5", (lowPower || serious) ? .warn : .ok, detail: detail) { me in
            me.runNetwork()
        }
    }

    private func runNetwork() {
        beginStep("6")
        guard let local = ReceiverConfiguration.wifiIPv4Address() else {
            environmentFailed = true
            failStep("6", CWL("无 Wi-Fi IPv4"), reason: CWL("没有 Wi-Fi IPv4：连仪表 Wi-Fi，关 VPN。"), upload: false)
            return
        }
        completeStep("6", .ok, detail: local) { me in me.runGateway(local) }
    }

    private func runGateway(_ local: String) {
        beginStep("7")
        let gateway = PxcConnection.gateway(for: local) ?? "-"
        let prefix = { (s: String) in s.split(separator: ".").prefix(3).joined(separator: ".") }
        if gateway != "-", prefix(gateway) == prefix(local) {
            let target = owner?.diagnosticTargetText ?? ""
            let detail = target.isEmpty ? gateway : gateway + " · " + target
            completeStep("7", .ok, detail: detail) { me in me.runPort10930(local: local, gateway: gateway) }
        } else {
            environmentFailed = true
            failStep("7", gateway, reason: CWL("IP 与网关不同网段，重连热点。"), upload: false)
        }
    }

    private func runPort10930(local: String, gateway: String) {
        beginStep("8")
        let token = generation
        DispatchQueue.global(qos: .userInitiated).async {
            var ok = false
            var cost = 0.0
            for _ in 0..<3 {
                let began = Date()
                ok = PxcAutoStartProbe.verify(localIP: local, targetIP: gateway, phoneType: .iOS)
                if !ok { ok = PxcAutoStartProbe.verify(localIP: local, targetIP: gateway, phoneType: .android) }
                cost = Date().timeIntervalSince(began)
                if ok { break }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.runPhase == .running, self.generation == token else { return }
                if ok {
                    self.completeStep("8", .ok, detail: "\(Int(cost * 1000)) ms") { me in me.runPortBinding() }
                } else {
                    // 1.5.69：10930 无应答不再中止；PXC 可能仍能握手（AE8 MY25 实测能通）。
                    self.completeStep("8", .warn, detail: CWL("无应答，继续试 PXC")) { me in me.runPortBinding() }
                }
            }
        }
    }

    private func runPortBinding() {
        beginStep("9")
        let localIP = ReceiverConfiguration.wifiIPv4Address()
        let busy = [10922, 10711, 10710].filter { !PortProbe.isFree(UInt16($0), on: localIP) }
        if busy.isEmpty {
            completeStep("9", .ok, detail: CWL("空闲")) { me in me.runSelfTest() }
        } else {
            // 1.5.89：只警告继续，避免 TIME_WAIT 误判中断诊断。
            completeStep("9", .warn,
                         detail: CWL("仍显示占用：") + busy.map { String($0) }.joined(separator: ",")
                            + CWL("（能投屏可忽略）")) { me in me.runSelfTest() }
        }
    }

    private func runPXC() {
        beginStep("10")
        didStartCasting = true
        pageSource = .steps
        owner?.diagnosticStartCasting()
        pushPage()
        let began = Date()
        poll(until: began.addingTimeInterval(25),
             { $0.owner?.diagnosticMeterNameNow != nil },
             then: { me in
                 let name = me.owner?.diagnosticMeterNameNow ?? "-"
                 let cost = String(format: "%.1fs", Date().timeIntervalSince(began))
                 _ = name
                 me.completeStep("10", .ok, detail: cost) { me in me.runIdentity() }
             },
             onTimeout: { me in
                 me.failStep("10", CWL("25 秒无 HUName"), reason: CWL("PXC 握手失败：仪表重启，确认车型。"), upload: true)
             })
    }

    private func runIdentity() {
        beginStep("11")
        let name = owner?.diagnosticMeterNameNow ?? "-"
        let size = owner?.diagnosticMeterSizeTextNow
        if let size {
            completeStep("11", .ok, detail: size) { me in me.runCapability() }
        } else {
            completeStep("11", .warn, detail: CWL("未上报尺寸，按车型预设")) { me in me.runCapability() }
        }
    }

    private func runCapability() {
        beginStep("12")
        if owner?.diagnosticCapabilitySeen == true {
            completeStep("12", .ok, detail: CWL("0x10020 能力已应答")) { me in me.runMediaEcho() }
        } else if owner?.diagnosticMeterNameNow != nil {
            completeStep("12", .info, detail: CWL("HUName 已应答（0x10020 未见到）")) { me in me.runMediaEcho() }
        } else {
            completeStep("12", .warn, detail: CWL("未见能力回执")) { me in me.runMediaEcho() }
        }
    }

    private func runMediaEcho() {
        beginStep("13")
        if let size = owner?.diagnosticMeterSizeTextNow {
            completeStep("13", .ok, detail: size) { me in me.run10711() }
        } else {
            completeStep("13", .warn, detail: CWL("无尺寸回显")) { me in me.run10711() }
        }
    }

    private func run10711() {
        beginStep("14")
        if owner?.diagnosticFirstFrameSentAt != nil || owner?.diagnosticHasVideo == true {
            completeStep("14", .ok, detail: CWL("已回连，首帧已发")) { me in me.runStartCasting() }
        } else if owner?.diagnosticConfigSeen == true || owner?.diagnosticMeterSizeTextNow != nil {
            completeStep("14", .ok, detail: CWL("配置通知/媒体配置已收")) { me in me.runStartCasting() }
        } else {
            completeStep("14", .warn, detail: CWL("未见回连/配置通知")) { me in me.runStartCasting() }
        }
    }

    private func runStartCasting() {
        beginStep("15")
        let began = Date()
        poll(until: began.addingTimeInterval(15),
             { $0.owner?.diagnosticFirstFrameSentAt != nil || $0.owner?.diagnosticHasVideo == true },
             then: { me in
                 me.completeStep("15", .ok, detail: CWL("已启动")) { me in me.runEncoder() }
             },
             onTimeout: { me in
                 me.failStep("15", CWL("15 秒无首帧"), reason: CWL("启动投屏失败：结束官方 App/旧会话再试。"), upload: true)
             })
    }

    private func runEncoder() {
        beginStep("16")
        schedule(1.5) { me in
            if me.owner?.diagnosticCodecError == true {
                let count = me.owner?.diagnosticCodecErrorCount ?? 1
                me.completeStep("16", .warn, detail: CWL("出现 -12903/-12905 ×{1}，已重建", [String(count)])) { me in me.runTestPattern() }
            } else {
                me.completeStep("16", .ok, detail: CWL("编码器正常")) { me in me.runTestPattern() }
            }
        }
    }

    private func runTestPattern() {
        beginStep("17")
        pageSource = .off
        owner?.diagnosticUpdatePage(nil)
        owner?.diagnosticPreviewPage(nil)
        guard let owner else { return }
        // 测试图方法内部先置模式再 stop/start，自动启动抢跑也只会起测试图。
        guard owner.diagnosticStartTestPattern() else {
            failStep("17", CWL("测试图启动失败"),
                     reason: CWL("测试图会话没起来：前一会话未退干净，重试。"), upload: true)
            return
        }
        let began = Date()
        poll(until: began.addingTimeInterval(15),
             { $0.owner?.diagnosticFirstFrameSentAt != nil },
             then: { me in
                 me.schedule(8.0) { me in
                     let fps = me.owner?.diagnosticFPS ?? 0
                     me.measuredTestFPS = fps
                     let detail = String(format: "测试图 %.1f FPS", fps)
                     me.completeStep("17", fps >= 15 ? .ok : .warn, detail: detail) {
                         me in me.runTestPatternSend()
                     }
                 }
             },
             onTimeout: { me in
                 me.failStep("17", CWL("测试图无首帧"),
                             reason: CWL("测试图投屏失败：重启仪表/App 再试。"), upload: true)
             })
    }

    private func runTestPatternSend() {
        beginStep("18")
        let sent = owner?.diagnosticFirstFrameSentAt != nil
        pageSource = .steps
        pushPage()
        owner?.diagnosticRestartCasting(keepPage: true)
        pushPage()
        let began = Date()
        poll(until: began.addingTimeInterval(10),
             { $0.owner?.diagnosticFirstFrameSentAt != nil },
             then: { me in
                 me.completeStep("18", sent ? .ok : .warn,
                                 detail: sent ? CWL("已送达") : CWL("未确认")) { me in
                     me.runCarPlayPort()
                 }
             },
             onTimeout: { me in
                 me.completeStep("18", .warn, detail: CWL("未确认")) { me in
                     me.runCarPlayPort()
                 }
             })
    }

    private func runCarPlayPort() {
        beginStep("19")
        schedule(1.5) { me in
            let busy = !PortProbe.isFree(7000)
            let hasMFi = me.owner?.diagnosticHasMFi == true
            if busy, hasMFi {
                me.completeStep("19", .ok, detail: CWL("MFi、7000 已监听")) { me in me.runControlConnection() }
            } else if !hasMFi {
                me.failStep("19", CWL("MFi 缺失"), reason: CWL("MFi 缺失：不上传，重新导入身份。"), upload: false)
            } else {
                me.completeStep("19", .warn, detail: CWL("7000 未监听")) { me in me.runControlConnection() }
            }
        }
    }

    private func runControlConnection() {
        beginStep("20")
        if owner?.diagnosticCarPlayControlConnected == true {
            completeStep("20", .ok, detail: CWL("已连接")) { me in me.runSessionNegotiation() }
        } else {
            completeStep("20", .info, detail: CWL("记录：等待控制连接")) { me in me.runSessionNegotiation() }
        }
    }

    private func runSessionNegotiation() {
        beginStep("21")
        // 1.6.7：等最多 10 秒，按 CarPlay 实际走到哪一步下结论（0 没连 / 1 控制口 / 2 配对 / 3 开始播放）。
        let began = Date()
        poll(until: began.addingTimeInterval(10),
             { ($0.owner?.diagnosticCarPlayStage ?? 0) >= 3 },
             then: { me in
                 me.completeStep("21", .ok, detail: CWL("配对通过，已开始播放")) { m in m.runFirstFrame() }
             },
             onTimeout: { me in
                 let stage = me.owner?.diagnosticCarPlayStage ?? 0
                 let detail: String
                 if stage >= 2 {
                     detail = CWL("配对通过，没收到「开始播放」")
                 } else if stage >= 1 {
                     detail = CWL("控制口连上了，配对没过")
                 } else {
                     detail = CWL("10 秒内 CarPlay 没来连")
                 }
                 me.completeStep("21", .warn, detail: detail) { m in m.runFirstFrame() }
             })
    }

    private func runFirstFrame() {
        pageSource = .off
        beginStep("22")
        downgradeSize = nil
        // 第 22 步起切回真实 CarPlay 画面。
        owner?.diagnosticUpdatePage(nil)
        owner?.diagnosticPreviewPage(nil)
        // 1.5.74：先补一次关键帧请求。
        owner?.diagnosticRequestKeyframe()
        waitFirstFrame(attempt: 1)
    }

    /// 1.6.1：首帧阶梯——20 秒 → 补关键帧 15 秒 → 缩画布重连 20 秒 → 判失败（最多 55 秒）。
    private func waitFirstFrame(attempt: Int) {
        let window: TimeInterval = attempt == 1 ? 20 : (attempt == 2 ? 15 : 20)
        poll(until: Date().addingTimeInterval(window),
             { me in
                 guard me.owner?.diagnosticHasVideo == true else { return false }
                 // 降档后必须等到「重连之后的新画面」，旧首帧不算成功。
                 if attempt == 3, let owner = me.owner, let began = owner.diagnosticDowngradeAt {
                     let streaming = owner.diagnosticStreamingAt ?? .distantPast
                     let firstFrame = owner.diagnosticFirstFrameSentAt ?? .distantPast
                     return max(streaming, firstFrame) >= began
                 }
                 return true
             },
             then: { me in
                 me.completeStep("22", .ok, detail: me.firstFrameDetail()) { m in m.runRealContent() }
             },
             onTimeout: { me in
                 switch attempt {
                 case 1:
                     me.hintLabel.text = CWL("仍未出画：补发关键帧并重试一次…")
                     me.owner?.diagnosticRequestKeyframe()
                     me.waitFirstFrame(attempt: 2)
                 case 2:
                     me.hintLabel.text = CWL("仍未出画：缩小画布并重连一次，再等 20 秒…")
                     guard let owner = me.owner else {
                         me.failStep("22", CWL("35 秒无画面（无宿主）"),
                                     reason: CWL("CarPlay 无首帧：重启 CarPlay/手机。"), upload: true)
                         return
                     }
                     owner.diagnosticDowngradeSource { size in
                         guard let size else {
                             me.failStep("22", CWL("35 秒无画面（降档重试未成功）"),
                                         reason: CWL("CarPlay 无首帧：重启 CarPlay/手机。"), upload: true)
                             return
                         }
                         me.downgradeSize = size.description
                         me.hintLabel.text = CWL("已缩到 ") + size.description + CWL("，等待出画…")
                         me.waitFirstFrame(attempt: 3)
                     }
                 default:
                     me.failStep("22", me.firstFrameFailureDetail(),
                                 reason: CWL("CarPlay 无首帧：重启 CarPlay/手机。"), upload: true)
                 }
             })
    }

    /// 第 22 步成功时写进报告的说明（含降档实测数据）。
    private func firstFrameDetail() -> String {
        guard let size = downgradeSize else { return CWL("已出画") }
        let extra = owner?.diagnosticDowngradeSummary ?? ""
        return CWL("已出画（缩小画布到 ") + size + "）" + (extra.isEmpty ? "" : " · " + extra)
    }

    /// 第 22 步失败时写进报告的说明。
    private func firstFrameFailureDetail() -> String {
        guard let size = downgradeSize else { return CWL("三种办法都试过（未降档）") }
        let extra = owner?.diagnosticDowngradeSummary ?? ""
        return CWL("三种办法都试过（最后一次缩到 ") + size + "）" + (extra.isEmpty ? "" : " · " + extra)
    }

    private func runSelfTest() {
        beginStep("selftest")
        guard let owner else {
            failStep("selftest", CWL("无宿主"), reason: CWL("诊断会话异常。"), upload: true)
            return
        }
        let result = owner.diagnosticSameDeviceSelfTest()
        if result.ok {
            completeStep("selftest", .ok, detail: result.detail) { me in me.runPXC() }
        } else {
            failStep("selftest", CWL("不可用"), reason: result.detail, upload: true)
        }
    }

    private func runInputCheck() {
        beginStep("input")
        if owner?.diagnosticInjectTouch() == true {
            completeStep("input", .ok, detail: CWL("已注入（仪表反应需目视确认）")) { me in me.runKeyListen() }
        } else {
            completeStep("input", .warn, detail: CWL("未在投屏，跳过")) { me in me.runKeyListen() }
        }
    }

    /// 1.5.75：按键监听——提示用户依次按键，记录 12 秒内收到的 0x10350/0x20 原始帧。
    private func runKeyListen() {
        beginStep("keylisten")
        owner?.diagnosticStartKeyListen()
        hintLabel.text = CWL("请依次按：上、下、SET、BACK、* 各一次（12 秒）")
        pushPage()
        schedule(12.0) { me in
            let samples = me.owner?.diagnosticStopKeyListen() ?? []
            if samples.isEmpty {
                // 1.6.7：12 秒没收到任何按键帧，多半是没按，不再判失败。
                me.completeStep("keylisten", .warn, detail: CWL("未测按键（没收到按键帧，不影响投屏）")) { m in m.runSourceObserve() }
            } else {
                me.completeStep("keylisten", .ok,
                                detail: CWL("收到 {1} 条按键帧", [String(samples.count)])) { m in m.runSourceObserve() }
            }
        }
    }

    private func runRealContent() {
        beginStep("23")
        // 1.5.69：先跳过 1 秒启动爬坡，再测 3 秒，避免 7.9 FPS 这类瞬时低值误报。
        schedule(1.0) { me in
            me.schedule(3.0) { me in
                let fps = me.owner?.diagnosticFPS ?? 0
                me.measuredRealFPS = fps
                let audio = me.owner?.diagnosticAudioRouteText ?? "-"
                if fps >= 15 {
                    me.completeStep("23", .ok, detail: String(format: "%.1f FPS · %@", fps, audio)) { me in me.runInputCheck() }
                } else {
                    me.completeStep("23", .warn, detail: String(format: "%.1f FPS · %@", fps, audio)) { me in me.runInputCheck() }
                }
            }
        }
    }

    private func runSourceObserve() {
        beginStep("24")
        let size = owner?.diagnosticMeterSizeTextNow ?? "-"
        schedule(2.0) { me in
            let later = me.owner?.diagnosticMeterSizeTextNow ?? "-"
            if later != size {
                me.completeStep("24", .warn, detail: CWL("尺寸变化：{1} → {2}", [size, later])) { me in me.runSwitchPage() }
            } else {
                me.completeStep("24", .ok, detail: CWL("稳定 ") + size) { me in me.runSwitchPage() }
            }
        }
    }

    private func runSwitchPage() {
        beginStep("25")
        pageSource = .steps
        pushPage()
        poll(until: Date().addingTimeInterval(6),
             { $0.owner?.diagnosticInstrumentShowsPage == true },
             then: { me in
                 me.completeStep("25", .ok, detail: CWL("已切到")) { me in me.runKeyframeACK() }
             },
             onTimeout: { me in
                 me.completeStep("25", .warn, detail: CWL("未显示，继续用 CarPlay")) { me in me.runKeyframeACK() }
             })
    }

    private func runKeyframeACK() {
        beginStep("26")
        let framesBefore = owner?.diagnosticFrameCount ?? 0
        let blackBefore = owner?.diagnosticBlackFrames ?? 0
        let began = Date()
        // 1.6.7：真发一次关键帧请求，量「请求 → 下一帧到达」的耗时（最多 6 秒）。
        owner?.diagnosticRequestKeyframe()
        poll(until: began.addingTimeInterval(6),
             { ($0.owner?.diagnosticFrameCount ?? 0) > framesBefore },
             then: { me in
                 let cost = Date().timeIntervalSince(began)
                 let black = (me.owner?.diagnosticBlackFrames ?? 0) - blackBefore
                 let detail = String(format: CWL("关键帧 %.1f 秒到达"), cost)
                     + (black > 0 ? CWL(" · 有黑帧") : CWL("，无黑帧"))
                 me.completeStep("26", .ok, detail: detail) { m in m.runRestore() }
             },
             onTimeout: { me in
                 if me.owner?.diagnosticHasVideo == true {
                     me.completeStep("26", .warn, detail: CWL("6 秒没等到新画面")) { m in m.runRestore() }
                 } else {
                     me.completeStep("26", .warn, detail: CWL("无画面")) { m in m.runRestore() }
                 }
             })
    }

    private func runRestore() {
        pageSource = .steps
        beginStep("27")
        completeStep("27", .ok, detail: CWL("黑底保持")) { me in me.runRestoreVerify() }
    }

    private func runRestoreVerify() {
        beginStep("28")
        schedule(3.0) { me in
            let fps = me.owner?.diagnosticFPS ?? 0
            me.measuredRestoreFPS = fps
            if me.owner?.diagnosticHasVideo == true {
                me.completeStep("28", .ok, detail: fps > 0 ? String(format: "%.1f FPS", fps) : CWL("已恢复")) {
                    me in me.runAE8()
                }
            } else {
                me.completeStep("28", .warn, detail: CWL("未恢复画面")) { me in me.runAE8() }
            }
        }
    }

    private func runAE8() {
        beginStep("ae8")
        if owner?.diagnosticIsAE8 == true {
            completeStep("ae8", .ok, detail: CWL("强制新协议")) { me in me.runCombos() }
        } else {
            completeStep("ae8", .skipped, detail: CWL("非 AE8")) { me in me.runCombos() }
        }
    }

    private func runCombos() {
        beginStep("combos")
        guard owner?.diagnosticComboAvailable == true else {
            completeStep("combos", .skipped, detail: CWL("仅全系自适应")) { me in me.runRapid() }
            return
        }
        let alert = UIAlertController(title: CWL("组合检测"),
                                      message: CWL("约 4 分钟，期间会投测试图；可跳过。"),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("跳过"), style: .cancel) { [weak self] _ in
            self?.completeStep("combos", .skipped, detail: CWL("已跳过")) { me in me.runRapid() }
        })
        alert.addAction(UIAlertAction(title: CWL("开始检测"), style: .default) { [weak self] _ in
            self?.beginComboSweep()
        })
        present(alert, animated: true)
    }

    private func beginComboSweep() {
        guard let owner else { return }
        pageSource = .comboBoard
        didStartCasting = false
        owner.diagnosticComboPageProvider = { [weak self] in self?.buildPage() }
        owner.diagnosticHoldAutoStart(true)
        owner.diagnosticSilentStop(true)
        owner.diagnosticStopCasting()
        hintLabel.text = CWL("组合检测准备中…")
        pushPage()
        schedule(1.5) { me in
            guard let owner = me.owner else { return }
            owner.onDiagnosticComboProgress = { [weak self] text in
                guard let self, self.runPhase == .running else { return }
                self.hintLabel.text = text
                self.pushPage()
            }
            owner.onDiagnosticComboFinished = { [weak self, weak owner] results, recommendation in
                guard let self, self.runPhase == .running, let owner else { return }
                owner.onDiagnosticComboFinished = nil
                owner.onDiagnosticComboFailed = nil
                owner.onDiagnosticComboProgress = nil
                self.pageSource = .comboBoard
                self.pushPage()
                if let recommendation {
                    self.completeStep("combos", .ok, detail: CWL("推荐 ") + recommendation.combo.title) {
                        $0.runRapid()
                    }
                } else {
                    let okCount = results.filter { $0.successCount > 0 }.count
                    self.completeStep("combos", .warn, detail: "\(okCount)/\(results.count)") {
                        $0.runRapid()
                    }
                }
            }
            owner.onDiagnosticComboFailed = { [weak self, weak owner] message in
                guard let self, self.runPhase == .running, let owner else { return }
                owner.onDiagnosticComboFinished = nil
                owner.onDiagnosticComboFailed = nil
                owner.onDiagnosticComboProgress = nil
                self.pageSource = .comboBoard
                self.pushPage()
                self.completeStep("combos", .warn, detail: message) { $0.runRapid() }
            }
            owner.diagnosticStartComboSweep()
            owner.diagnosticHoldAutoStart(false)
            owner.diagnosticSilentStop(false)
        }
    }

    // MARK: - 快速启停（连续 3 次停止→启动，验证端口释放与重连）

    private var rapidCyclesLeft = 0
    private var rapidFailures = 0

    private func runRapid() {
        beginStep("rapid")
        rapidCyclesLeft = 3
        rapidFailures = 0
        runRapidCycle()
    }

    // MARK: - 5 分钟稳定性

    private var stabilitySamples: [Double] = []

    private func runStability() {
        beginStep("stability")
        // 1.5.75：稳定性阶段切回诊断页（不再显示组合时的 9 宫格快照），提示里实时刷新 FPS。
        pageSource = .steps
        hintLabel.text = CWL("5 分钟稳定性：正在采样…")
        pushPage()
        stabilitySamples = []
        stabilityTick()
    }

    private func stabilityTick() {
        guard runPhase == .running else { return }
        guard stabilitySamples.count < 60 else {
            let avg = stabilitySamples.isEmpty ? 0 : stabilitySamples.reduce(0, +) / Double(stabilitySamples.count)
            let min = stabilitySamples.min() ?? 0
            let max = stabilitySamples.max() ?? 0
            let detail = String(format: "平均 %.0f FPS（%.0f–%.0f）", avg, min, max)
            completeStep("stability", avg >= 15 ? .ok : .warn, detail: detail) { me in
                me.runUploadSummary()
            }
            return
        }
        if let fps = owner?.diagnosticFPS, fps > 0 { stabilitySamples.append(fps) }
        let elapsed = stabilitySamples.count <= 1 ? 0 : (stabilitySamples.count - 1) * 5
        let avg = stabilitySamples.isEmpty ? 0 : stabilitySamples.reduce(0, +) / Double(stabilitySamples.count)
        hintLabel.text = String(format: "稳定性 %d/5 分钟 · 当前 %.0f FPS · 平均 %.0f FPS",
                                elapsed / 60, owner?.diagnosticFPS ?? 0, avg)
        pushPage()
        schedule(5.0) { me in me.stabilityTick() }
    }

    private func runRapidCycle() {
        guard rapidCyclesLeft > 0 else {
            let detail = rapidFailures == 0
                ? CWL("3/3 首帧正常")
                : CWL("{1}/3 首帧失败", [String(rapidFailures)])
            completeStep("rapid", rapidFailures == 0 ? .ok : .warn, detail: detail) { me in
                // 1.6.3：没勾选就跳过 5 分钟稳定性，直接进汇总。
                if me.includeStability {
                    me.runStability()
                } else {
                    me.completeStep("stability", .skipped, detail: CWL("未勾选，已跳过")) { m in
                        m.runUploadSummary()
                    }
                }
            }
            return
        }
        let cycle = 4 - rapidCyclesLeft
        owner?.diagnosticRestartCasting(keepPage: true)
        let began = Date()
        poll(until: began.addingTimeInterval(8),
             { $0.owner?.diagnosticFirstFrameSentAt != nil },
             then: { me in
                 me.rapidCyclesLeft -= 1
                 me.runRapidCycle()
             },
             onTimeout: { me in
                 me.rapidFailures += 1
                 me.rapidCyclesLeft -= 1
                 me.runRapidCycle()
             })
    }

    private func runUploadSummary() {
        beginStep("29")
        let url = URL(string: "http://106.13.205.116:8787/version.json")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let ok = error == nil && ((response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false)
            DispatchQueue.main.async {
                guard let self, self.runPhase == .running else { return }
                self.completeStep("29", ok ? .ok : .warn,
                                  detail: ok ? CWL("可达") : CWL("本地保存")) { me in
                    me.finishAfterSummary()
                }
            }
        }.resume()
    }

    private func finishAfterSummary() {
        let hasFail = steps.contains { $0.state == .fail }
        let hasWarn = steps.contains { $0.state == .warn }
        let outcome: DiagnosisOutcome = hasFail ? .failed : (hasWarn ? .warning : .pass)
        finishRun(outcome: outcome, reason: outcomeReason(outcome), upload: !environmentFailed)
    }

    private func outcomeReason(_ outcome: DiagnosisOutcome) -> String {
        if let failed = steps.last(where: { $0.state == .fail }) {
            return failed.def.title + (failed.detail.isEmpty ? "" : "：" + failed.detail)
        }
        if outcome == .warning, let warned = steps.last(where: { $0.state == .warn }) {
            return warned.def.title + (warned.detail.isEmpty ? "" : "：" + warned.detail)
        }
        return CWL("诊断完成：CarPlay 已恢复")
    }

    private func finishRun(outcome: DiagnosisOutcome, reason: String, upload: Bool) {
        guard runPhase == .running else { return }
        stopAllBars()
        runPhase = .finished
        pageSource = .off
        owner?.diagnosticForceLegacyStack = false
        // 1.6.2：故障诊断只当提示和参考——不管成败都恢复用户原实验开关，绝不留下修改。
        if ae8Mode { restoreFaultDefaults() }
        owner?.diagnosticComboPageProvider = nil
        owner?.diagnosticHoldAutoStart(false)
        owner?.diagnosticCancelComboSweep()
        scrollView.isScrollEnabled = true
        updateScrollIndicator()
        for index in steps.indices where steps[index].state == .pending {
            steps[index].state = .skipped
        }
        if didStartCasting || owner?.diagnosticRunning == true {
            didStartCasting = false
            owner?.diagnosticStopCasting()
        }
        // 1.6.1：降过档就还原，下次正常投屏仍按原画质。
        owner?.diagnosticRestoreSourceSize()
        owner?.diagnosticUpdatePage(nil)
        owner?.diagnosticPreviewPage(nil)
        // 200：收尾还原做完再取推荐要用的实测尺寸/帧率（降档已还原，拿到的是正常画布）。
        let recommendation = makeRecommendation(outcome: outcome)
        // 1.6.6：只有「按键监听没收到按键」这一种失败时，结论写成「未通过（无响应）」。
        let onlyKeyListenFailed = steps.contains { $0.def.id == "keylisten" && $0.state == .fail }
            && steps.allSatisfy { $0.state != .fail || $0.def.id == "keylisten" }
        let title: String
        let color: UIColor
        switch outcome {
        case .pass: title = CWL("结论：通过"); color = .systemGreen
        case .warning: title = CWL("结论：通过（有警告）"); color = .systemOrange
        case .failed:
            if onlyKeyListenFailed {
                title = CWL("结论：未通过（无响应）"); color = .systemOrange
            } else {
                title = CWL("结论：失败"); color = .systemRed
            }
        case .aborted: title = CWL("结论：已中止"); color = .secondaryLabel
        }
        // 1.6.7：只有失败点确实在 CarPlay（或故障诊断的前置检查）才附三步排查，别把仪表侧问题也当成 CarPlay。
        let failedStep = steps.last(where: { $0.state == .fail })
        let failedInCarPlay = failedStep.map { $0.def.phase == "四、CarPlay" || $0.def.id == "fault-cp" } ?? false
        let carPlayStuck = failedInCarPlay && (owner?.diagnosticCarPlayStage ?? 3) < 3
        let fullReason = (outcome == .failed && carPlayStuck)
            ? reason + "\n" + carPlayTroubleshootingHint()
            : reason
        let result = UILabel()
        result.text = title
        result.font = .preferredFont(forTextStyle: .subheadline)
        result.textColor = color
        result.numberOfLines = 0
        stack.addArrangedSubview(result)
        // 200：结论下面单独一行计数，灰色小字。
        let counts = conclusionCounts()
        if !counts.isEmpty {
            let countsLabel = UILabel()
            countsLabel.text = counts
            countsLabel.font = .preferredFont(forTextStyle: .footnote)
            countsLabel.textColor = .secondaryLabel
            countsLabel.numberOfLines = 0
            stack.addArrangedSubview(countsLabel)
        }
        let reasonLabel = UILabel()
        reasonLabel.text = fullReason
        reasonLabel.font = .preferredFont(forTextStyle: .subheadline)
        reasonLabel.textColor = color
        reasonLabel.numberOfLines = 0
        stack.addArrangedSubview(reasonLabel)
        uploadPending = true
        hintLabel.text = reason

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
        let report = DiagnosisReport(
            version: version, build: build,
            model: owner?.diagnosticModelName ?? "-",
            huName: owner?.diagnosticMeterNameNow,
            sizeText: owner?.diagnosticMeterSizeTextNow,
            target: owner?.diagnosticTargetText ?? "-",
            steps: steps, outcome: outcome, reason: fullReason,
            startedAt: startedAt ?? Date(), finishedAt: Date(),
            faultSummary: faultSummaryText(),
            sizeSource: owner?.diagnosticMeterSizeTextNow == nil ? "fallback" : "reported")
        lastReport = report.text()
        // 1.5.79：故障诊断成败都自动上传完整抓包（FD 包），不等用户点按钮。
        if ae8Mode, let lastReport {
            owner?.diagnosticUploadLabel = CWL("故障诊断")
            owner?.diagnosticUpload(lastReport)
            uploadPending = false
        }
        resetButtons()
        progressBar.finishProgress()
        // 200：稳定性检测没整轮失败、也没中止时，跑完立刻给推荐设置。
        if let recommendation, !recommendation.isEmpty {
            presentRecommendationCard(recommendation)
        }
    }

    // MARK: - 指南 / 车型

    /// 1.5.77：AE8 专用诊断入口（复用诊断面板，AE8 模式锁定车型）。
    @objc private func presentAE8Diagnosis() {
        // 1.5.89 修复：稳定性检测结束后（finished）也要能打开故障诊断，只有进行中才拦截。
        guard runPhase != .running, let owner else { return }
        let panel = OneClickDiagnosisViewController(owner: owner, ae8Mode: true)
        present(panel, animated: true)
    }

    @objc private func showGuide() {
        present(DiagnosisGuideViewController(steps: DiagnosisCatalog.steps()), animated: true)
    }

    @objc private func changeModel() {
        guard runPhase == .idle else { return }
        installModelMenu()
    }

    /// 1.5.75：车型选择改为和主页一致的下拉菜单（系列 → 款式二级菜单）+ 其他车型 + 手动输入。
    private func installModelMenu() {
        guard let modelButton else { return }
        let seriesMenus: [UIMenu] = ZeehoModelCatalog.series.map { series in
            UIMenu(title: series.title, children: series.variants.map { variant in
                // 1.5.81：标注固化状态——固定尺寸表里有就是「已固化」，否则走自适应。
                let mark = owner?.zeehoVariantFixedSize(variant) == true ? CWL("（已固化）") : CWL("（自适应）")
                return UIAction(title: variant + " " + mark, state: .off) { [weak self] _ in self?.applyModel(variant) }
            })
        }
        let other = UIAction(title: CWL("其他极核车型（自适应）")) { [weak self] _ in self?.applyModel("") }
        let manual = UIAction(title: CWL("手动输入车型…")) { [weak self] _ in self?.promptCustomModel() }
        modelButton.menu = UIMenu(title: CWL("选择车型"), children: seriesMenus + [other, manual])
        modelButton.showsMenuAsPrimaryAction = true
    }

    private func promptCustomModel() {
        let alert = UIAlertController(title: CWL("其他极核车型"),
                                      message: CWL("请输入具体车型，例如 AE4 SE+ / AE5i Pro"),
                                      preferredStyle: .alert)
        alert.addTextField { $0.placeholder = CWL("请输入具体车型") }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("确定"), style: .default) { _ in
            let text = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            self.applyModel(text)
        })
        present(alert, animated: true)
    }

    private func applyModel(_ name: String) {
        if ae8Mode {
            let variant = name.isEmpty ? nil : name
            faultSelectedModel = variant
            modelButton?.setTitle(CWL("车型：") + (variant ?? CWL("未选择")) + "  ▾", for: .normal)
            if let variant { owner?.diagnosticSetModel(variant) }
            return
        }
        owner?.diagnosticSetModel(name)
        modelButton?.setTitle(CWL("车型：") + name + "  ▾", for: .normal)
    }

    // MARK: - 200 推荐设置小窗

    /// 结论计数：只列本轮出现过的失败/警告/跳过。
    private func conclusionCounts() -> String {
        let fails = steps.filter { $0.state == .fail }.count
        let warns = steps.filter { $0.state == .warn }.count
        let skips = steps.filter { $0.state == .skipped }.count
        var parts: [String] = []
        if fails > 0 { parts.append(CWL("{1} 处失败", [String(fails)])) }
        if warns > 0 { parts.append(CWL("{1} 处警告", [String(warns)])) }
        if skips > 0 { parts.append(CWL("{1} 步已跳过", [String(skips)])) }
        return parts.joined(separator: " · ")
    }

    /// 整轮没失败、也没中止时，把实测结果整理成推荐设置；否则不弹（返回 nil）。
    private func makeRecommendation(outcome: DiagnosisOutcome) -> DiagnosisRecommendedSettings? {
        guard !ae8Mode, outcome == .pass || outcome == .warning, let owner else { return nil }
        var states: [String: DiagnosisStepState] = [:]
        for step in steps { states[step.def.id] = step.state }
        // 三次实测取最小值：推荐按最差的那一段走，宁可稳一点。
        let measured = [measuredTestFPS, measuredRealFPS, measuredRestoreFPS].filter { $0 > 0 }.min() ?? 0
        return owner.diagnosticRecommendedSettings(
            meterSizeText: owner.diagnosticMeterSizeTextNow,
            appliedSize: owner.diagnosticCurrentSourceSize,
            measuredFPS: measured,
            stepStates: states)
    }

    /// 小卡片：五行 + 一键采用（样式见 200 的预览稿）。
    private func presentRecommendationCard(_ settings: DiagnosisRecommendedSettings) {
        guard recommendationOverlay == nil else { return }
        recommendationSettings = settings

        let overlay = UIView()
        overlay.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        overlay.alpha = 0
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlay)
        recommendationOverlay = overlay
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        let card = UIView()
        card.backgroundColor = .systemBackground
        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(card)

        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        let title = UILabel()
        title.text = CWL("推荐设置")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false
        let close = UIButton(type: .system)
        close.setTitle("×", for: .normal)
        close.titleLabel?.font = .systemFont(ofSize: 18, weight: .medium)
        close.tintColor = .secondaryLabel
        close.translatesAutoresizingMaskIntoConstraints = false
        close.addTarget(self, action: #selector(closeRecommendationCard), for: .touchUpInside)
        header.addSubview(title)
        header.addSubview(close)

        let headerLine = UIView()
        headerLine.backgroundColor = .separator
        headerLine.translatesAutoresizingMaskIntoConstraints = false

        let body = UIStackView()
        body.axis = .vertical
        body.translatesAutoresizingMaskIntoConstraints = false

        var rows: [(String, String)] = [(CWL("车型"), settings.model)]
        if let sizeText = settings.sizeText { rows.append((CWL("画面尺寸"), sizeText)) }
        if let connection = settings.connection { rows.append((CWL("连接方式"), connection.text)) }
        if let frameRate = settings.frameRate {
            let value = settings.bitrate.map { frameRate.title + " / " + $0.title } ?? frameRate.title
            rows.append((CWL("帧率 / 码率"), value))
        }
        if let keys = settings.keysText { rows.append((CWL("按键"), keys)) }
        for (index, row) in rows.enumerated() {
            body.addArrangedSubview(makeRecommendationRow(row.0, row.1, last: index == rows.count - 1))
        }

        let footer = UIView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        let hint = UILabel()
        hint.text = CWL("采用后会自动套用这些设置，随时可在「设置」里改回。")
        hint.font = .systemFont(ofSize: 10.5)
        hint.textColor = .secondaryLabel
        hint.numberOfLines = 0
        hint.translatesAutoresizingMaskIntoConstraints = false
        let apply = UIButton(type: .system)
        apply.setTitle(CWL("一键采用"), for: .normal)
        apply.titleLabel?.font = .systemFont(ofSize: 13.5, weight: .semibold)
        apply.setTitleColor(.white, for: .normal)
        apply.backgroundColor = .systemBlue
        apply.layer.cornerRadius = 10
        apply.layer.cornerCurve = .continuous
        apply.translatesAutoresizingMaskIntoConstraints = false
        apply.addTarget(self, action: #selector(applyRecommendationTapped), for: .touchUpInside)
        footer.addSubview(hint)
        footer.addSubview(apply)

        card.addSubview(header)
        card.addSubview(headerLine)
        card.addSubview(body)
        card.addSubview(footer)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 300),

            header.topAnchor.constraint(equalTo: card.topAnchor),
            header.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 48),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            close.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 32),
            close.heightAnchor.constraint(equalToConstant: 32),

            headerLine.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerLine.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            headerLine.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            headerLine.heightAnchor.constraint(equalToConstant: 1),

            body.topAnchor.constraint(equalTo: headerLine.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor),

            footer.topAnchor.constraint(equalTo: body.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: card.bottomAnchor),

            hint.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            hint.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            hint.topAnchor.constraint(equalTo: footer.topAnchor, constant: 12),
            apply.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 8),
            apply.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            apply.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            apply.heightAnchor.constraint(equalToConstant: 36),
            apply.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -14)
        ])
        UIView.animate(withDuration: 0.18) { overlay.alpha = 1 }
    }

    private func makeRecommendationRow(_ key: String, _ value: String, last: Bool) -> UIView {
        let row = UIView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let keyLabel = UILabel()
        keyLabel.text = key
        keyLabel.font = .systemFont(ofSize: 11.5)
        keyLabel.textColor = .secondaryLabel
        keyLabel.translatesAutoresizingMaskIntoConstraints = false
        keyLabel.setContentHuggingPriority(.required, for: .horizontal)
        keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let valueLabel = UILabel()
        valueLabel.text = value
        valueLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        valueLabel.numberOfLines = 2
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(keyLabel)
        row.addSubview(valueLabel)
        var constraints: [NSLayoutConstraint] = [
            keyLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
            keyLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 9),
            keyLabel.widthAnchor.constraint(equalToConstant: 76),
            valueLabel.leadingAnchor.constraint(equalTo: keyLabel.trailingAnchor, constant: 8),
            valueLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
            valueLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 9)
        ]
        if last {
            constraints.append(valueLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -9))
        } else {
            let line = UIView()
            line.backgroundColor = .separator
            line.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(line)
            constraints += [
                line.topAnchor.constraint(equalTo: valueLabel.bottomAnchor, constant: 9),
                line.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
                line.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
                line.heightAnchor.constraint(equalToConstant: 1),
                line.bottomAnchor.constraint(equalTo: row.bottomAnchor)
            ]
        }
        NSLayoutConstraint.activate(constraints)
        return row
    }

    @objc private func closeRecommendationCard() {
        recommendationSettings = nil
        guard let overlay = recommendationOverlay else { return }
        recommendationOverlay = nil
        UIView.animate(withDuration: 0.18, animations: {
            overlay.alpha = 0
        }, completion: { _ in
            overlay.removeFromSuperview()
        })
    }

    @objc private func applyRecommendationTapped() {
        guard let settings = recommendationSettings else { return }
        let summary = owner?.diagnosticApplyRecommendedSettings(settings) ?? ""
        closeRecommendationCard()
        let applied = UILabel()
        applied.text = summary.isEmpty ? CWL("已应用推荐设置") : CWL("已应用推荐设置：") + summary
        applied.font = .preferredFont(forTextStyle: .footnote)
        applied.textColor = .systemGreen
        applied.numberOfLines = 0
        stack.addArrangedSubview(applied)
        hintLabel.text = CWL("已应用推荐设置，随时可在「设置」里改回。")
    }
}

/// 1.6.0：统一的细进度条。
/// - 步骤条：`beginFlow()` 整条扫光（不预估时长），`endFlow(color:filled:)` 结束按状态色铺满或清空；
/// - 总进度条：`setProgress(_:)` 按步数比例填充（单一颜色），光只在已完成那段里循环；`finishProgress()` 停光并保持满格。
final class ShimmerBarView: UIView {
    private let fill = UIView()
    private let glow = UIView()
    /// 0…1 的填充比例。
    private var fraction: CGFloat = 0
    private var flowing = false
    private var lastSweepWidth: CGFloat = -1
    /// 扫光一圈的时长：步骤条 0.95 秒，总进度条 1.6 秒（错开，避免整屏同频抽动）。
    var sweepDuration: TimeInterval = 0.95

    init() {
        super.init(frame: .zero)
        backgroundColor = .quaternaryLabel
        clipsToBounds = true
        fill.clipsToBounds = true
        fill.backgroundColor = .clear
        glow.isHidden = true
        glow.backgroundColor = UIColor.white.withAlphaComponent(0.7)
        addSubview(fill)
        fill.addSubview(glow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 步骤条

    /// 运行中：整条只流动一道高光。
    func beginFlow() {
        fraction = 1
        fill.backgroundColor = .clear
        glow.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.9)
        flowing = true
        glow.isHidden = false
        lastSweepWidth = -1
        animateFrames()
    }

    /// 结束：按状态色铺满，或清空（跳过/待检）。
    func endFlow(color: UIColor, filled: Bool) {
        haltFlow()
        fill.backgroundColor = filled ? color : .clear
        fraction = filled ? 1 : 0
        animateFrames()
    }

    // MARK: - 总进度条

    /// 顶部总进度：按比例填充（单一蓝色），光只在已完成那段里循环。
    func setProgress(_ value: CGFloat) {
        fraction = min(1, max(0, value))
        fill.backgroundColor = .systemBlue
        glow.backgroundColor = UIColor.white.withAlphaComponent(0.7)
        flowing = true
        glow.isHidden = false
        animateFrames()
    }

    /// 跑完：停光，保持满格蓝色。
    func finishProgress() {
        haltFlow()
        fraction = 1
        fill.backgroundColor = .systemBlue
        animateFrames()
    }

    /// 面板刚打开/重置：空条、无动效。
    func reset() {
        haltFlow()
        fraction = 0
        fill.backgroundColor = .clear
        animateFrames()
    }

    /// 只停扫光，保留填充状态（换步/收尾时用）。
    func haltFlow() {
        flowing = false
        glow.isHidden = true
        glow.layer.removeAllAnimations()
        lastSweepWidth = -1
    }

    private func animateFrames() {
        // 1.6.3 修复：比例是自己画的，必须显式标记「需要重排」，否则顶部总进度条永远不刷新。
        setNeedsLayout()
        UIView.animate(withDuration: 0.3) { self.layoutIfNeeded() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        let width = bounds.width
        let fillWidth = width * fraction
        fill.frame = CGRect(x: 0, y: 0, width: fillWidth, height: bounds.height)
        let sweepWidth = max(6, fillWidth * 0.3)
        glow.frame = CGRect(x: 0, y: 0, width: sweepWidth, height: bounds.height)
        guard flowing, fillWidth > 1 else { return }
        guard lastSweepWidth != fillWidth || glow.layer.animation(forKey: "flow") == nil else { return }
        lastSweepWidth = fillWidth
        glow.layer.removeAnimation(forKey: "flow")
        let sweep = CABasicAnimation(keyPath: "transform.translation.x")
        sweep.fromValue = -sweepWidth
        sweep.toValue = fillWidth
        sweep.duration = sweepDuration
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .linear)
        glow.layer.add(sweep, forKey: "flow")
    }
}

/// 1.6.6：常驻细滚动条——贴在滚动区右侧，内容超出才显示，滚动时跟着走。
/// 用 KVO 监听 contentOffset，不占用 scrollView.delegate。
final class ScrollThumbView: UIView {
    private weak var scrollView: UIScrollView?
    private var observation: NSKeyValueObservation?

    init(scrollView: UIScrollView, inset: CGFloat = 8) {
        self.scrollView = scrollView
        super.init(frame: .zero)
        backgroundColor = UIColor.systemBlue.withAlphaComponent(0.55)
        layer.cornerRadius = 1.5
        isUserInteractionEnabled = false
        isHidden = true
        scrollView.superview?.addSubview(self)
        observation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
            self?.refresh()
        }
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        guard let scrollView, let host = scrollView.superview else { return }
        let visible = scrollView.bounds.height
        let total = scrollView.contentSize.height
        guard total > visible + 1, visible > 1 else {
            isHidden = true
            return
        }
        let trackHeight = max(24, visible - 16)
        let thumbHeight = max(24, trackHeight * visible / total)
        let maxOffset = max(1, total - visible)
        let ratio = min(1, max(0, scrollView.contentOffset.y / maxOffset))
        frame = CGRect(x: host.bounds.width - 7,
                       y: 8 + (trackHeight - thumbHeight) * ratio,
                       width: 3, height: thumbHeight)
        isHidden = false
    }
}

/// 1.6.6：统一弹窗骨架。
/// 结构：上（标题大字 + 小字释义，固定 56）/ 中上（固定内容，可选多段）/ 中（滚动区，左右通栏）/ 下（提示 + 按钮，固定）。
/// 所有弹窗共用同一高度（屏幕 60%），内容超出只滚中间那块。
@discardableResult
func buildDialogCard(in host: UIView,
                     titleView: UILabel? = nil,
                     title: String,
                     subtitleView: UILabel? = nil,
                     headerAccessory: UIView? = nil,
                     fixedViews: [UIView] = [],
                     contentHost: UIView,
                     footerViews: [UIView],
                     heightRatio: CGFloat = 0.60,
                     closeAction: Selector,
                     closeTarget: Any) -> UIView {
    let card = UIView()
    card.backgroundColor = .systemBackground
    card.layer.cornerRadius = 22
    card.layer.cornerCurve = .continuous
    card.clipsToBounds = true
    card.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(card)

    let hasSubtitle = !(subtitleView?.text ?? "").isEmpty
    let headerHeight: CGFloat = hasSubtitle ? 56 : 44

    let header = UIView()
    header.translatesAutoresizingMaskIntoConstraints = false

    let titleLabel: UILabel = {
        if let titleView { return titleView }
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.numberOfLines = 1
        return label
    }()
    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    header.addSubview(titleLabel)

    var subtitleLabel: UILabel?
    if hasSubtitle, let provided = subtitleView {
        provided.translatesAutoresizingMaskIntoConstraints = false
        provided.numberOfLines = 2
        provided.lineBreakMode = .byWordWrapping
        provided.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        header.addSubview(provided)
        subtitleLabel = provided
    }

    let close = UIButton(type: .system)
    close.setTitle("×", for: .normal)
    close.titleLabel?.font = .systemFont(ofSize: 20, weight: .medium)
    close.tintColor = .secondaryLabel
    close.translatesAutoresizingMaskIntoConstraints = false
    close.addTarget(closeTarget, action: closeAction, for: .touchUpInside)
    header.addSubview(close)

    NSLayoutConstraint.activate([
        header.heightAnchor.constraint(equalToConstant: headerHeight),
        titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
        titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -8),
        close.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
        close.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        close.widthAnchor.constraint(equalToConstant: 32),
        close.heightAnchor.constraint(equalToConstant: 32)
    ])
    if let subtitleLabel {
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: header.topAnchor, constant: 10),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subtitleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -8)
        ])
    } else {
        titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor).isActive = true
    }
    if let headerAccessory {
        headerAccessory.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(headerAccessory)
        NSLayoutConstraint.activate([
            headerAccessory.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            headerAccessory.centerYAnchor.constraint(equalTo: header.centerYAnchor)
        ])
    }

    let headerSeparator = UIView()
    headerSeparator.backgroundColor = .separator
    headerSeparator.translatesAutoresizingMaskIntoConstraints = false

    let fixedStack = UIStackView()
    fixedStack.axis = .vertical
    fixedStack.spacing = 8
    fixedStack.translatesAutoresizingMaskIntoConstraints = false
    for view in fixedViews { fixedStack.addArrangedSubview(paddedHorizontal(view)) }

    let footerStack = UIStackView()
    footerStack.axis = .vertical
    footerStack.spacing = 10
    footerStack.translatesAutoresizingMaskIntoConstraints = false
    for view in footerViews { footerStack.addArrangedSubview(paddedHorizontal(view)) }

    contentHost.translatesAutoresizingMaskIntoConstraints = false

    card.addSubview(header)
    card.addSubview(headerSeparator)
    // 1.6.6 修复：没有固定内容时不要放空 UIStackView——空栈没有固有高度，
    // 会让 contentHost 的高度无法确定（内容区塌成 0，正文整片消失）。
    if !fixedViews.isEmpty { card.addSubview(fixedStack) }
    card.addSubview(contentHost)
    card.addSubview(footerStack)

    var constraints: [NSLayoutConstraint] = [
        card.centerXAnchor.constraint(equalTo: host.centerXAnchor),
        card.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        card.widthAnchor.constraint(equalToConstant: 340),
        card.heightAnchor.constraint(equalTo: host.heightAnchor, multiplier: heightRatio),

        header.topAnchor.constraint(equalTo: card.topAnchor),
        header.leadingAnchor.constraint(equalTo: card.leadingAnchor),
        header.trailingAnchor.constraint(equalTo: card.trailingAnchor),

        headerSeparator.topAnchor.constraint(equalTo: header.bottomAnchor),
        headerSeparator.leadingAnchor.constraint(equalTo: card.leadingAnchor),
        headerSeparator.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        headerSeparator.heightAnchor.constraint(equalToConstant: 0.5),

        contentHost.leadingAnchor.constraint(equalTo: card.leadingAnchor),
        contentHost.trailingAnchor.constraint(equalTo: card.trailingAnchor),

        footerStack.topAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: 10),
        footerStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
        footerStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        footerStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
    ]
    if fixedViews.isEmpty {
        constraints.append(contentHost.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor))
    } else {
        constraints += [
            fixedStack.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor, constant: 8),
            fixedStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            fixedStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            contentHost.topAnchor.constraint(equalTo: fixedStack.bottomAnchor, constant: 8)
        ]
    }
    NSLayoutConstraint.activate(constraints)
    return card
}

/// 1.6.4：给界面元素套一层左右内边距容器——让内容区能通栏到卡片边，其它元素保持 16pt 边距。
func paddedHorizontal(_ view: UIView, _ inset: CGFloat = 16) -> UIView {
    let host = UIView()
    host.translatesAutoresizingMaskIntoConstraints = false
    view.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(view)
    NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: inset),
        view.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -inset),
        view.topAnchor.constraint(equalTo: host.topAnchor),
        view.bottomAnchor.constraint(equalTo: host.bottomAnchor)
    ])
    return host
}

/// 1.6.4：阶段标题圆角小标签——诊断面板与排查指南共用。
func makePhasePill(_ text: String) -> UIView {
    let pill = UIView()
    pill.translatesAutoresizingMaskIntoConstraints = false
    // 1.6.6：灰底内容区上用白底，避免"灰压灰"看不出来。
    pill.backgroundColor = .systemBackground
    pill.layer.cornerRadius = 7
    pill.layer.cornerCurve = .continuous

    let label = UILabel()
    label.text = text
    label.font = .systemFont(ofSize: 11.5, weight: .bold)
    label.textColor = .secondaryLabel
    label.numberOfLines = 1
    label.translatesAutoresizingMaskIntoConstraints = false
    pill.addSubview(label)
    NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
        label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
        label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 3),
        label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -3)
    ])
    return pill
}

