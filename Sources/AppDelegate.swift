// AppDelegate.swift —— 应用生命周期、菜单栏状态与防偷窥交互总协调
//
// [INPUT]: 依赖 AppKit、OverlayController、AntiPeepCoordinator、VisionGuardAdapter、
//          StatusPanelController、AntiPeepHUD、FaceEnrollWindowController、VisionDebugMonitorController、
//          ControlServer、PhonePairing、KeepAwake、SettingsWindowController
// [OUTPUT]: 导出 RunMode、AppDelegate（菜单栏左右键入口、动态状态图标、防偷窥与遮罩命令路由）
// [POS]: 应用主入口代理层；所有用户动作在此统一触发即时 HUD 反馈、窗口调度与菜单栏图标更新
// [PROTOCOL]: Update this header on change, then check GEMINI.md
// 权限申请必须放在 didFinishLaunching 里：只有 NSApp.run() 起来之后，
// 系统才能把 TCC 弹窗投到我们的进程上。

import AppKit
import CoreGraphics
import ScreenCaptureKit

enum RunMode2 {
    case status, requestPermissions, capture, preview, normal
}

final class RunMode {
    static var shared: RunMode2 = .normal
}

enum Blob { static let nl = String(Character(UnicodeScalar(10))) }

let statusPath = AppPaths.isDebugBuild ? "/tmp/lockcurtain-debug-status.txt" : "/tmp/lockcurtain-status.txt"

func collectStatus(_ tag: String) -> String {
    """
    [\(tag)]
    bundleID        = \(Bundle.main.bundleIdentifier ?? "(nil)")
    screenRecording = \(CGPreflightScreenCaptureAccess())
    accessibility   = \(AXIsProcessTrusted())
    """
}
func writeStatus(_ s: String) { try? s.write(toFile: statusPath, atomically: true, encoding: .utf8) }

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private lazy var panel = StatusPanelController(actions: StatusPanelActions(
        enterAway: { [overlay] in overlay.enterAway() },
        preview: { [overlay] in overlay.togglePreview() },
        openPairing: { [weak self] in self?.pairingWindow.show() },
        openPhonePage: { [weak self] in self?.settings.show(.phone) },
        openSettings: { [weak self] in self?.settings.show() },
        toggleAntiPeep: { [weak self] wantOn in self?.setVisionGuardEnabled(wantOn) },
        enrollPrimary: { [weak self] in self?.openEnrollWindow(role: .primary) },
        enrollAlternate: { [weak self] in self?.openEnrollWindow(role: .alternate) },
        togglePauseAntiPeep: { [weak self] in self?.togglePauseAntiPeep() },
        toggleDebugMonitor: { [weak self] in self?.toggleDebugMonitor() },
        snapshotAntiPeep: { [weak self] in
            self?.makeAntiPeepPanelSnapshot() ?? AntiPeepPanelSnapshot(
                isGuardWanted: false, isCameraRunning: false, isSuspendedBySystem: false,
                isEnrolling: false, enrollingProgress: "", hasTemplates: false, templateCount: 0, learnedUpdateCount: 0,
                isPaused: false, pauseRemainingMinutes: 0, manualOverride: false,
                phase: .disabled, visionState: .idle, faceCount: 0, threatCount: 0,
                ownerPresent: false, bestOwnerScore: nil, ownerThreshold: 0.42,
                processingMs: nil, lastError: nil, isDebugWindowOpen: false
            )
        }), keepAwake: keepAwake, pairing: pairing)
    private let overlay = OverlayController()
    let antiPeep = AntiPeepCoordinator()
    let visionGuard = VisionGuardAdapter()
    private lazy var faceEnrollWindow = FaceEnrollWindowController(visionGuard: visionGuard) { [weak self] in
        self?.setVisionGuardEnabled(true)
    }
    private lazy var debugMonitor = VisionDebugMonitorController(
        visionGuard: visionGuard,
        antiPeep: antiPeep,
        onEnableGuard: { [weak self] in self?.setVisionGuardEnabled(true) },
        onEnrollOwner: { [weak self] in self?.openEnrollWindow(role: .primary) },
        onVisibilityChange: { [weak self] _ in self?.updateStatusIcon() }
    )
    private let pairing = PhonePairing()
    private lazy var pairingWindow = PairingWindowController(pairing: pairing)
    private let keepAwake = KeepAwake()
    private lazy var control = ControlServer { [weak self] cmd in await self?.handleCommand(cmd) ?? [:] }
    private var permissionTimer: Timer?
    private var prefObservers: [NSKeyValueObservation] = []
    private let rules = RuleStore()
    private lazy var ruleEngine = RuleEngine(store: rules) { [overlay] _ in overlay.enterAway() }
    private lazy var settings = SettingsWindowController(store: rules, actions: AppActions(
        enterAway: { [overlay] in overlay.enterAway() },
        grabWallpaper: { [overlay] done in overlay.grabWallpaperNow(done) },
        openPairing: { [weak self] in self?.pairingWindow.show() },
        openStartGuide: { [weak self] in self?.startGuide.show() },
        requestBluetooth: { [pairing] in pairing.prepare() },
        setAwayHotKey: { [hotKey] combo in
            Prefs.awayHotKey = combo
            return hotKey.register(combo)
        },
        suspendAwayHotKey: { [hotKey] paused in hotKey.register(paused ? nil : Prefs.awayHotKey) }),
        pairing: pairing, keepAwake: keepAwake)
    /// 盖上幕布的全局快捷键（设置里录，默认没有）
    private let hotKey = GlobalHotKey()
    private lazy var startGuide = StartGuideController(pairing: pairing) { [weak self] in self?.pairingWindow.show() }
    /// N2 的提示框正开着：手机连发几次 away 也只弹一个
    private var missingAXAlertShowing = false

    func applicationDidFinishLaunching(_ note: Notification) {
        NSLog("LockCurtain launched")
        // 记下启动时屏幕录制的授权状态（权限页「重新打开 LockCurtain」只在这次运行里刚授权时出现）
        _ = SystemPermissions.screenRecordingAtLaunch
        removeLegacyWallpaperDumps()
        LogFolder.removeLegacyTmpLog()

        switch RunMode.shared {
        case .status:
            writeStatus(collectStatus("status"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }

        case .requestPermissions:
            requestPermissions()

        case .capture:
            runCapture()

        case .preview:
            // 直接显示遮罩并常驻，不依赖菜单栏自动化（测试/脚本用）
            overlay.show(.preview)
            setupStatusItem()




        case .normal:
            Updater.shared.curtainShowing = { [overlay] in overlay.mode != nil }
            Updater.shared.start()
            setupMainMenu()
            setupStatusItem()
            // 菜单栏 app 启动后没有窗口，调试版双击后看起来像「没打开」：弹一句提示
            if AppPaths.isDebugBuild {
                AntiPeepHUD.shared.show(.info, title: "LockCurtain Debug 已启动",
                                        detail: "点击菜单栏图标操作", symbolName: "checkmark.circle")
            }
            overlay.onModeChange = { [weak self] mode in
                self?.updateStatusIcon()
                if mode == nil { Updater.shared.curtainHidden() }
                // 幕布开关状态同步给已连上的手机（防偷窥实时模糊不锁机，不作为离开幕布上报）
                self?.pairing.reportCurtainState(mode == nil || mode == .peeking ? "open" : "closed")
            }
            overlay.onPeekingCleared = { [antiPeep] in
                if antiPeep.manualOverride { antiPeep.setManualPeek(false) }
            }
            // VisionGuardEngine 内置 1.8s 慢放滞回，协调器保留 0.2s 短防抖即可实现 ~2.0s 顺滑退出
            antiPeep.policy.exitDebounce = 0.2
            antiPeep.overlaySink = overlay
            applyAntiPeepPrefs()
            overlay.onPeekClearKeyChange = { [antiPeep] held in antiPeep.setTemporaryClear(held) }
            overlay.onOwnerConfirmed = { [weak self] in self?.confirmOwnerAfterAuth() }
            // 主人离开镜头满设定时长：进入离开模式（已经盖着离开 / 锁屏幕布时不重复）
            antiPeep.onOwnerLeft = { [weak self] in
                guard let self, self.overlay.mode == nil || self.overlay.mode == .peeking else { return }
                NSLog("anti-peep: 主人离开镜头，进入离开模式")
                self.overlay.enterAway()
            }
            antiPeep.onPhaseChange = { [weak self] _ in
                self?.updateStatusIcon()
                self?.debugMonitor.refreshIfOpen()
            }
            antiPeep.attach(source: visionGuard)
            visionGuard.onStatusUpdate = { [weak self] in
                self?.updateStatusIcon()
                self?.debugMonitor.refreshIfOpen()
            }
            // 遮罩上的机械眼、魔瞳盯镜头前的人：只借用防偷窥已经开着的摄像头，不为它另开
            visionGuard.onFrame = { [weak self] diag in
                if FaceGaze.shared.update(faces: diag.faces.map(\.boundingBox)) { self?.overlay.wakeArt() }
            }
            visionGuard.watchSystemLifecycle()
            overlay.preparePeekingPool()
            // 已经配过对的手机要能随时找回来，所以这时就开始找它（第一次配对才弹蓝牙权限）
            if pairing.isPaired { pairing.prepare() }
            // N2：没辅助功能不让盖（盖上以后键鼠撤不下来）；手机那头收到 Ack 4
            overlay.onMissingAccessibility = { [weak self] in self?.showMissingAccessibility() }
            pairing.canCover = { OverlayController.canCover }
            // 保持唤醒：手机能开关，Mac 上不管谁改了都报给连着的手机（手机命令处理中不报，处理完统一报一次）
            pairing.onKeepAwake = { [keepAwake] cmd in keepAwake.apply(phoneCommand: cmd) }
            pairing.keepAwakeState = { [keepAwake] in keepAwake.wireState }
            keepAwake.onChange = { [weak self] in
                guard let self else { return }
                self.updateStatusIcon()
                if !self.pairing.handlingAwake { self.pairing.reportKeepAwake() }
            }
            keepAwake.restore()
            overlay.watchLockState()
            pairing.onCommand = { [weak self] cmd in _ = await self?.handleCommand(cmd) }
            // 手机撤下幕布：只撤 LockCurtain 的遮罩（离开模式里「验证」通过的效果），系统锁屏不动
            pairing.onLift = { [overlay] in
                Task { @MainActor in overlay.liftFromPhone() }
            }
            // 走网络默认关；用户在「设置 › 手机」里打开过才起监听
            pairing.setNetworkEnabled(Prefs.phoneOverNetwork)
            control.start()
            ruleEngine.start()
            // KVO 也能收到其他进程（defaults write）的修改，didChangeNotification 只管本进程
            prefObservers = [
                UserDefaults.standard.observe(\.showDockIcon) { [weak self] _, _ in
                    DispatchQueue.main.async { self?.applyAppearance() }
                },
                UserDefaults.standard.observe(\.showMenuBarIcon) { [weak self] _, _ in
                    DispatchQueue.main.async { self?.applyAppearance() }
                },
                // 换了背景就在后台先画好，下次盖幕布第 0 帧就有图
                UserDefaults.standard.observe(\.curtainBackground) { _, _ in
                    DispatchQueue.main.async { Self.prewarmCurtainBackground() }
                },
                UserDefaults.standard.observe(\.antiPeepResponse) { [weak self] _, _ in
                    DispatchQueue.main.async { self?.applyAntiPeepPrefs() }
                },
                UserDefaults.standard.observe(\.awayWhenOwnerLeft) { [weak self] _, _ in
                    DispatchQueue.main.async { self?.applyAntiPeepPrefs() }
                },
            ]
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                   object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Self.prewarmCurtainBackground() }
            }
            Self.prewarmCurtainBackground()
            hotKey.onPress = { [overlay] in overlay.enterAway() }
            hotKey.register(Prefs.awayHotKey)
            applyAppearance()
            writeStatus(collectStatus("normal"))
            startGuide.showIfNeeded()
        }
    }

    /// 菜单栏和 Dock 图标都隐藏时，在访达 / 启动台里再次打开 App 会走到这里（实测送到已运行的实例）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if RunMode.shared == .normal { settings.show() }
        return false
    }

    func applicationWillTerminate(_ note: Notification) {
        AntiPeepHUD.shared.hideImmediately()
        debugMonitor.close()
        faceEnrollWindow.close()
        visionGuard.shutdownForTermination()
    }

    private func handleCommand(_ cmd: String) async -> [String: Any] {
        switch cmd {
        case "settings":
            settings.show()
        case "pairing":
            pairingWindow.show()
        case "pairselftest":
            // 配对加密层自测：进程内跑，结果写到 /tmp/lockcurtain-pairtest.txt，不碰蓝牙、不退出
            PairingSelfTest.runAndWrite()
        case "guard-on":
            // 与菜单同一条路径：暂停中会一并恢复监控
            if let error = await enableVisionGuard() {
                return await failureReply(error)
            }
            return await statusWithAntiPeep()
        case "guard-off":
            disableVisionGuard()
            return await statusWithAntiPeep()
        case "enroll-owner":
            return await enrollReply(role: .primary)
        case "enroll-owner-alt":
            return await enrollReply(role: .alternate)
        case "dump-faces":
            // 仅调试版：存 12 秒对齐后的人脸小图，离线对比识别模型用
            guard AppPaths.isDebugBuild else { return ["ok": false, "error": "仅调试版可用"] }
            do {
                let dir = try visionGuard.startFaceDump(seconds: 12)
                var reply = await statusWithAntiPeep()
                reply["dumpDirectory"] = dir.path
                return reply
            } catch {
                return await failureReply(error)
            }
        case "reset-learned":
            if case .failure(let error) = visionGuard.resetLearnedTemplates() {
                return await failureReply(error)
            }
            return await statusWithAntiPeep()
        case "clear-owner":
            switch visionGuard.clearOwnerTemplates() {
            case .success:
                if !antiPeep.manualOverride { antiPeep.reset() }
                return await statusWithAntiPeep()
            case .failure(let error):
                return await failureReply(error)
            }
        case "peek-on":
            antiPeep.setManualPeek(true)
            return await statusWithAntiPeep()
        case "peek-sim-left", "peek-sim-right", "peek-sim-behind", "peek-sim-off":
            // 仅调试版：假装视觉引擎看到某个方向有人偷看（摄像头关着时用），看提示条、亮光和「这是我」
            guard AppPaths.isDebugBuild else { return ["ok": false, "error": "仅调试版可用"] }
            let dir = PeepDirection(rawValue: String(cmd.dropFirst("peek-sim-".count)))
            antiPeep.handleVisionState(dir.map { .peepingConfirmed(strangerCount: 1, direction: $0) } ?? .ownerClear)
            return await statusWithAntiPeep()
        case "peek-off":
            antiPeep.setManualPeek(false)
            return await statusWithAntiPeep()
        case "peek-pause":
            pauseAntiPeep15m()
            return await statusWithAntiPeep()
        case "peek-resume":
            resumeAntiPeep()
            return await statusWithAntiPeep()
        case "peek-clear-on":
            antiPeep.setTemporaryClear(true)
            return await statusWithAntiPeep()
        case "peek-clear-off":
            antiPeep.setTemporaryClear(false)
            return await statusWithAntiPeep()
        case "hide":
            antiPeep.setManualPeek(false)
            return await overlay.handleCommand(cmd)
        case "status":
            return await statusWithAntiPeep()
        default:
            return await overlay.handleCommand(cmd)
        }
        return ["ok": true, "running": true]
    }

    private func statusWithAntiPeep() async -> [String: Any] {
        var reply = await overlay.handleCommand("status")
        reply["pid"] = ProcessInfo.processInfo.processIdentifier
        reply["bundlePath"] = Bundle.main.bundlePath
        reply["socketPath"] = ControlSocket.path
        var combined = antiPeep.statusDictionary()
        for (k, v) in visionGuard.statusDictionary() {
            combined[k] = v
        }
        combined["debugWindowOpen"] = debugMonitor.isOpen
        reply["antiPeep"] = combined
        return reply
    }

    private func makeAntiPeepPanelSnapshot() -> AntiPeepPanelSnapshot {
        let diag = visionGuard.latestDiagnostics
        let pauseMins = antiPeep.isPaused
            ? max(1, Int((antiPeep.remainingPauseSeconds / 60).rounded(.up)))
            : 0
        return AntiPeepPanelSnapshot(
            isGuardWanted: visionGuard.isGuardWanted,
            isCameraRunning: visionGuard.isCameraRunning,
            isSuspendedBySystem: visionGuard.isSuspendedBySystem,
            isEnrolling: visionGuard.isEnrolling,
            enrollingProgress: visionGuard.enrollingProgress,
            hasTemplates: visionGuard.hasTemplates,
            templateCount: visionGuard.templateCount,
            learnedUpdateCount: visionGuard.learnedUpdateCount,
            isPaused: antiPeep.isPaused,
            pauseRemainingMinutes: pauseMins,
            manualOverride: antiPeep.manualOverride,
            phase: antiPeep.phase,
            visionState: visionGuard.state,
            faceCount: diag?.faces.count ?? 0,
            threatCount: diag?.activeThreatCount ?? 0,
            ownerPresent: diag?.ownerPresent ?? false,
            bestOwnerScore: diag?.bestOwnerScore,
            ownerThreshold: visionGuard.config.ownerMatchThreshold,
            processingMs: diag?.processingMilliseconds,
            lastError: visionGuard.lastError,
            isDebugWindowOpen: debugMonitor.isOpen
        )
    }

    // ---------- Dock / 菜单栏图标 ----------
    private static func prewarmCurtainBackground() {
        CurtainBackgroundCache.prewarm(background: Prefs.curtainBackground, screens: NSScreen.screens)
    }

    private func applyAppearance() {
        let policy: NSApplication.ActivationPolicy = Prefs.showDockIcon ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
            settings.bringToFrontIfVisible()
        }
        statusItem?.isVisible = Prefs.showMenuBarIcon
    }

    /// 菜单栏动态图标：防窥模糊中 > 其他遮罩 > 疑似旁人 > 防偷窥暂停 > 防偷窥监控中 > 休眠待机 > 保持唤醒 > 平时
    private func updateStatusIcon() {
        let (img, isTemplate, tooltip): (NSImage?, Bool, String)

        if overlay.mode == .peeking || antiPeep.phase == .shielding {
            let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            img = NSImage(systemSymbolName: "eye.slash.fill", accessibilityDescription: "防窥模糊中")?
                .withSymbolConfiguration(cfg)
            isTemplate = false
            tooltip = "LockCurtain · 防窥模糊中"
        } else if overlay.mode != nil {
            img = MenuBarGlyph.locked
            isTemplate = true
            tooltip = "LockCurtain · 幕布已盖上"
        } else if visionGuard.isGuardWanted && antiPeep.isPaused {
            img = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "防偷窥暂停中")
            isTemplate = true
            tooltip = "LockCurtain · 防偷窥暂停中"
        } else if visionGuard.isGuardWanted && visionGuard.isCameraRunning && visionGuard.state.isPeepingSuspected {
            let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
            let base = NSImage(systemSymbolName: "eye.trianglebadge.exclamationmark", accessibilityDescription: "疑似旁人注视")
                ?? NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "疑似旁人注视")
            img = base?.withSymbolConfiguration(cfg)
            isTemplate = false
            tooltip = "LockCurtain · 疑似旁人注视"
        } else if visionGuard.isGuardWanted && visionGuard.isCameraRunning {
            let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemGreen])
            img = NSImage(systemSymbolName: "eye.fill", accessibilityDescription: "视觉防偷窥监控中")?
                .withSymbolConfiguration(cfg)
            isTemplate = false
            tooltip = "LockCurtain · 视觉防偷窥监控中"
        } else if visionGuard.isGuardWanted && visionGuard.isSuspendedBySystem {
            img = NSImage(systemSymbolName: "eye", accessibilityDescription: "防偷窥休眠待机")
            isTemplate = true
            tooltip = "LockCurtain · 防偷窥休眠待机"
        } else if keepAwake.isOn {
            img = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "保持唤醒中")
            isTemplate = true
            tooltip = "LockCurtain · 保持唤醒中"
        } else {
            img = MenuBarGlyph.idle
            isTemplate = true
            tooltip = "LockCurtain"
        }

        img?.isTemplate = isTemplate
        statusItem?.button?.image = img
        statusItem?.button?.title = img == nil ? "🌙" : ""
        statusItem?.button?.toolTip = tooltip
    }

    /// Dock 图标显示时才看得到这个菜单栏；隐藏时 ⌘, ⌘Q 和输入框里的 ⌘C ⌘V 也靠它
    private func setupMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 LockCurtain", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        if Updater.shared.isAvailable {
            appMenu.addItem(withTitle: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        }
        appMenu.addItem(.separator())
        let s = appMenu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        s.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 LockCurtain", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 LockCurtain", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let winItem = NSMenuItem()
        let win = NSMenu(title: "窗口")
        win.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        win.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winItem.submenu = win
        main.addItem(winItem)
        NSApp.windowsMenu = win

        NSApp.mainMenu = main
    }

    @objc private func openSettings() { settings.show() }
    @objc private func openPairing() { pairingWindow.show() }

    /// 撤销配对（A1：按手机撤，别的手机不动）。菜单项的 representedObject 是那台手机的 ID
    @objc private func revokePairing(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        let alert = NSAlert()
        alert.messageText = "撤销这台手机的配对？"
        alert.informativeText = "撤销后，这台手机要重新输码才能再盖上幕布。其他手机的配对不受影响。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "撤销配对")
        NSApp.activate(ignoringOtherApps: true)
        // 撤销完不弹「已撤销」：那一行消失就是答案（Camo §16.1）
        if alert.runModal() == .alertSecondButtonReturn { pairing.unpair(id) }
    }

    /// N2：没辅助功能权限，不盖（Camo §16.8）
    private func showMissingAccessibility() {
        guard !missingAXAlertShowing else { return }
        missingAXAlertShowing = true
        defer { missingAXAlertShowing = false }
        let alert = NSAlert()
        alert.messageText = CoverRefusal.message
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "打开设置")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { SystemPermissions.requestAccessibility() }
    }
    @objc private func checkForUpdates() { Updater.shared.checkForUpdates() }

    // ---------- 权限申请 ----------
    private var permissionWindow: NSWindow?

    /// TCC 弹窗需要一个「有 UI 的」常驻进程。建一个可见窗口，
    /// 弹窗才有地方附着，进程也不会因为没窗口而退出。
    private func makePromptWindow() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
                         styleMask: [.titled, .closable],
                         backing: .buffered,
                         defer: false)
        w.title = "LockCurtain 权限申请"
        w.isReleasedWhenClosed = false
        let label = NSTextField(wrappingLabelWithString:
            "请在弹出的系统对话框中点击「允许」。\n\n如果没有看到对话框，请到\n系统设置 → 隐私与安全性 → 屏幕录制 / 辅助功能\n手动勾选 LockCurtain。")
        label.frame = NSRect(x: 20, y: 20, width: 380, height: 140)
        w.contentView?.addSubview(label)
        w.center()
        w.level = .floating
        w.makeKeyAndOrderFront(nil)
        permissionWindow = w
        NSApp.activate(ignoringOtherApps: true)
    }

    private func requestPermissions() {
        writeStatus(collectStatus("before"))
        makePromptWindow()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            let sr = CGRequestScreenCaptureAccess()
            NSLog("CGRequestScreenCaptureAccess -> %d", sr)
            writeStatus(collectStatus("sr-requested") + "\nCGRequestScreenCaptureAccess=\(sr)")

            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                let ax = AXIsProcessTrustedWithOptions(opts)
                NSLog("AXIsProcessTrustedWithOptions -> %d", ax)
                writeStatus(collectStatus("ax-requested") + "\nAXIsProcessTrustedWithOptions=\(ax)")

                self?.permissionTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { t in
                    let okSR = CGPreflightScreenCaptureAccess()
                    let okAX = AXIsProcessTrusted()
                    writeStatus(collectStatus("waiting"))
                    if okSR && okAX {
                        t.invalidate()
                        writeStatus(collectStatus("granted"))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self] in
                    self?.permissionTimer?.invalidate()
                    writeStatus(collectStatus("timeout"))
                    NSApp.terminate(nil)
                }
            }
        }
    }

    /// 老版本把抓到的壁纸存成 /tmp/lockcurtain-wallpaper*.png，现在不写了；
    /// 启动时把之前留下的删掉，别让旧文件继续躺在公共临时目录里。
    private func removeLegacyWallpaperDumps() {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: tmp.path) else { return }
        for name in names where name.hasPrefix("lockcurtain-wallpaper") {
            let url = tmp.appendingPathComponent(name)
            if (try? FileManager.default.removeItem(at: url)) != nil {
                NSLog("removed legacy wallpaper dump %@", url.path)
            }
        }
    }

    // ---------- 壁纸采集自测 ----------
    private func runCapture() {
        var log = collectStatus("capture-start") + Blob.nl
        let out = AppPaths.file("capture.txt").path
        func w(_ s: String) {
            log.append(s); log.append(Blob.nl)
            try? log.write(toFile: out, atomically: true, encoding: .utf8)
        }
        w(log)

        Task { @MainActor in
            w(await WallpaperCapture.diagnose())

            let screens = NSScreen.screens
            let images = await WallpaperCapture.prewarm(screens: screens)

            var saved = 0
            for (i, s) in screens.enumerated() {
                if let img = images[s.displayID] {
                    // 只报尺寸，不写盘：自测也不该把屏幕画面留在磁盘上
                    w("screen[\(i)] display=\(s.displayID) -> \(img.width)x\(img.height)")
                    saved += 1
                } else {
                    w("screen[\(i)] display=\(s.displayID) -> 失败（会退化成黑底）")
                }
            }
            w(saved == screens.count ? "全部 \(saved) 块屏成功" : "只有 \(saved)/\(screens.count) 成功")

            // 设置页那个「抓取当前壁纸」按钮走的也是这条：只刷新内存，不写盘
            var refreshed = 0
            for s in screens where await WallpaperCapture.refreshOne(screen: s) {
                refreshed += 1
            }
            w("refreshOne 成功 \(refreshed)/\(screens.count)（不写文件）")

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
        }
    }

    // ---------- 菜单栏 ----------
    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        updateStatusIcon()
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    /// 右键菜单（Colo A3 的顺序，Camo v14.3 §14.1 / §16.10 的字）。每次弹之前现搭：勾、置灰、手机状态都是当下的
    private func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector?, key: String = "", enabled: Bool = true, to m: NSMenu? = nil) -> NSMenuItem {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
            it.target = action == nil ? nil : self
            it.isEnabled = enabled && action != nil
            (m ?? menu).addItem(it)
            return it
        }

        _ = add("盖上幕布", #selector(enterAway))
        add("预览幕布", #selector(toggleOverlay)).state = overlay.mode == .preview ? .on : .off
        // 没盖时置灰（D1：盖着时幕布在菜单栏上面，这一项其实点不到；留着给预览之外的情形和一致性）
        _ = add("撤下幕布", #selector(forceHideOverlay), enabled: overlay.mode != nil)
        menu.addItem(.separator())

        let visionSummary: String
        if visionGuard.isEnrolling {
            visionSummary = "视觉防偷窥 · \(visionGuard.enrollingProgress)"
        } else if visionGuard.isGuardWanted && visionGuard.isSuspendedBySystem {
            visionSummary = "视觉防偷窥 · 锁屏/休眠已停机"
        } else if visionGuard.isGuardWanted {
            visionSummary = "视觉防偷窥 · 监测中（\(visionGuard.templateCount) 个模板）"
        } else if visionGuard.hasTemplates {
            visionSummary = "视觉防偷窥 · 已关闭（\(visionGuard.templateCount) 个模板）"
        } else {
            visionSummary = "视觉防偷窥 · 未录入面容"
        }
        _ = add(visionSummary, nil, enabled: false)

        let guardToggleTitle = visionGuard.isGuardWanted ? "关闭视觉防偷窥" : "开启视觉防偷窥"
        let guardItem = add(guardToggleTitle, #selector(toggleVisionGuard), enabled: !visionGuard.isEnrolling)
        guardItem.state = visionGuard.isGuardWanted ? .on : .off

        _ = add("录入主人面容（正面）", #selector(enrollOwnerPrimary), enabled: !visionGuard.isEnrolling)
        _ = add("追加面容模板（如戴眼镜）", #selector(enrollOwnerAlternate), enabled: !visionGuard.isEnrolling && visionGuard.hasTemplates)
        _ = add("重置自动学习的面容", #selector(resetLearnedFaces), enabled: visionGuard.learnedTemplateCount > 0)
        _ = add("清除已录入面容模板", #selector(clearOwnerTemplates), enabled: !visionGuard.isEnrolling && visionGuard.hasTemplates)
        let debugItem = add(debugMonitor.isOpen ? "关闭实时视觉调试窗" : "打开实时视觉调试窗", #selector(toggleDebugMonitor))
        debugItem.state = debugMonitor.isOpen ? .on : .off
        menu.addItem(.separator())

        add("测试防偷窥模糊", #selector(toggleManualPeek)).state = antiPeep.manualOverride ? .on : .off
        if antiPeep.isPaused {
            let mins = max(1, Int((antiPeep.remainingPauseSeconds / 60).rounded(.up)))
            _ = add("恢复防偷窥（剩余约 \(mins) 分钟）", #selector(resumeAntiPeep))
        } else {
            _ = add("暂停防偷窥 15 分钟", #selector(pauseAntiPeep15m))
        }
        menu.addItem(.separator())

        let awakeItem = NSMenuItem(title: "保持唤醒", action: nil, keyEquivalent: "")
        let awake = NSMenu()
        awake.autoenablesItems = false
        if let until = keepAwake.until {
            _ = add(KeepAwakeText.menuStatus(until, clockTime: keepAwake.clockTime), nil, enabled: false, to: awake)
            _ = add("停止", #selector(stopKeepAwake), to: awake)
        } else {
            add("一直", #selector(startKeepAwake(_:)), to: awake).tag = 0
            for h in [1, 2, 5] { add("\(h) 小时", #selector(startKeepAwake(_:)), to: awake).tag = h }
            _ = add("到指定时间…", #selector(pickKeepAwakeTime), to: awake)
            awake.addItem(.separator())
            let appsItem = NSMenuItem(title: "某个 app 开着时", action: nil, keyEquivalent: "")
            let apps = NSMenu()
            apps.autoenablesItems = false
            let running = KeepAwakeText.runningApps()
            if running.isEmpty { _ = add("现在没有", nil, enabled: false, to: apps) }
            for app in running {
                let it = add(app.localizedName ?? "pid \(app.processIdentifier)", #selector(keepAwakeWhileApp(_:)), to: apps)
                it.representedObject = app
            }
            appsItem.submenu = apps
            awake.addItem(appsItem)
        }
        awakeItem.submenu = awake
        menu.addItem(awakeItem)
        menu.addItem(.separator())

        let phones = pairing.phones
        let phoneState = phones.isEmpty ? "未配对" : pairing.anyPhoneConnected ? "已连上" : "没连上"
        _ = add("手机 · \(phoneState)", nil, enabled: false)
        _ = add("配对手机…", #selector(openPairing))
        if phones.count == 1 {
            add("撤销配对…", #selector(revokePairing(_:))).representedObject = phones[0].id
        } else if phones.count > 1 {
            // 多台时变子菜单，列出每台（A3）
            let revokeItem = NSMenuItem(title: "撤销配对", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.autoenablesItems = false
            for p in phones { add(p.name + "…", #selector(revokePairing(_:)), to: sub).representedObject = p.id }
            revokeItem.submenu = sub
            menu.addItem(revokeItem)
        }
        menu.addItem(.separator())

        _ = add("设置…", #selector(openSettings), key: ",")
        if Updater.shared.isAvailable { _ = add("检查更新…", #selector(checkForUpdates)) }
        _ = add("打开日志文件夹", #selector(openLogFolder))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 LockCurtain", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        return menu
    }

    /// 左键弹面板；右键或按住 ⌃ 点按弹菜单
    @objc private func statusItemClicked() {
        guard let item = statusItem, let button = item.button else { return }
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            item.menu = buildStatusMenu()   // 临时挂上弹出来，再摘掉，否则左键也会弹菜单
            button.performClick(nil)
            item.menu = nil
        } else {
            panel.toggle(from: button)
        }
    }

    @objc private func forceHideOverlay() { overlay.forceHide() }

    @objc private func toggleOverlay() { overlay.togglePreview() }
    @objc private func enterAway() { overlay.enterAway() }
    @objc private func toggleManualPeek() {
        let next = !antiPeep.manualOverride
        antiPeep.setManualPeek(next)
        if !next {
            AntiPeepHUD.shared.show(.info, title: "已关闭手动防偷窥模糊", symbolName: "eye")
        }
    }

    @objc private func pauseAntiPeep15m() {
        antiPeep.pause()
        AntiPeepHUD.shared.show(.info, title: "防偷窥已暂停 15 分钟", detail: "到期后自动恢复监控", symbolName: "pause.circle.fill")
    }

    @objc private func resumeAntiPeep() {
        antiPeep.resume()
        AntiPeepHUD.shared.show(.success, title: "防偷窥已恢复监控", symbolName: "eye.fill")
    }

    private func togglePauseAntiPeep() {
        if antiPeep.isPaused {
            resumeAntiPeep()
        } else {
            pauseAntiPeep15m()
        }
    }

    @objc private func toggleDebugMonitor() {
        let willOpen = !debugMonitor.isOpen
        debugMonitor.toggle()
        AntiPeepHUD.shared.show(
            .info,
            title: willOpen ? "已打开实时调试窗" : "已关闭实时调试窗",
            detail: willOpen ? "右下角悬浮窗可实时查看人脸框与分数" : "已停止调试渲染，零额外开销",
            symbolName: willOpen ? "video.fill" : "video.slash"
        )
    }

    @objc private func toggleVisionGuard() {
        setVisionGuardEnabled(!visionGuard.isGuardWanted)
    }

    private func setVisionGuardEnabled(_ enabled: Bool) {
        guard enabled else {
            disableVisionGuard()
            return
        }
        if !visionGuard.hasTemplates {
            AntiPeepHUD.shared.show(.warning, title: "请先录入主人面容", detail: "已为你打开可视化面容录入窗口")
            openEnrollWindow(role: .primary)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, let error = await self.enableVisionGuard() else { return }
            self.showVisionGuardAlert(title: "无法开启视觉防偷窥", error: error)
        }
    }

    /// 开启视觉防偷窥（菜单与 socket 共用）：成功时解除暂停并提示，失败时提示并返回错误
    private func enableVisionGuard() async -> Error? {
        if !visionGuard.isModelAvailable {
            let error = VisionGuardAdapterError.modelMissing(
                expectedPath: visionGuard.modelURL?.path ?? VisionGuardAdapter.userModelURL.path
            )
            AntiPeepHUD.shared.show(.error, title: "缺少人脸识别模型", detail: error.localizedDescription)
            return error
        }
        switch await visionGuard.enableGuard(requestPermission: true) {
        case .success:
            if antiPeep.isPaused { antiPeep.resume() }
            AntiPeepHUD.shared.show(
                .success,
                title: "视觉防偷窥已开启",
                detail: "本地实时监控中（共 \(visionGuard.templateCount) 条模板）",
                symbolName: "eye.fill"
            )
            return nil
        case .failure(let error):
            AntiPeepHUD.shared.show(.error, title: "无法开启视觉防偷窥", detail: error.localizedDescription)
            return error
        }
    }

    /// 关闭视觉防偷窥（菜单与 socket 共用）
    private func disableVisionGuard() {
        visionGuard.disableGuard()
        if !antiPeep.manualOverride { antiPeep.reset() }
        AntiPeepHUD.shared.show(.info, title: "视觉防偷窥已关闭", detail: "摄像头已停机", symbolName: "eye.slash")
    }

    private func enrollReply(role: FaceTemplateRole) async -> [String: Any] {
        switch await visionGuard.enrollOwner(role: role, label: role.defaultLabel) {
        case .success(let template):
            var reply = await statusWithAntiPeep()
            reply["enrolledTemplate"] = [
                "id": template.id.uuidString,
                "label": template.label,
                "role": template.role.rawValue,
            ]
            return reply
        case .failure(let error):
            return await failureReply(error)
        }
    }

    private func failureReply(_ error: Error) async -> [String: Any] {
        var reply = await statusWithAntiPeep()
        reply["ok"] = false
        reply["error"] = error.localizedDescription
        return reply
    }

    @objc private func enrollOwnerPrimary() {
        openEnrollWindow(role: .primary)
    }

    @objc private func enrollOwnerAlternate() {
        openEnrollWindow(role: .alternate)
    }

    private func openEnrollWindow(role: FaceTemplateRole) {
        faceEnrollWindow.show(role: role, label: role.defaultLabel)
    }

    /// 设置里的反应方式与离开检测写进协调器策略
    private func applyAntiPeepPrefs() {
        antiPeep.policy.responseStyle = Prefs.antiPeepResponse
        antiPeep.policy.awayWhenOwnerLeftAfter = Prefs.awayWhenOwnerLeft
    }

    /// 提示条上点了「这是我」且验证通过：先撤遮挡，再让引擎把画面里的人脸改认成主人
    private func confirmOwnerAfterAuth() {
        antiPeep.confirmOwner()
        Task { @MainActor in
            let result = await visionGuard.confirmCurrentFacesAsOwner()
            NSLog("anti-peep: 「这是我」改认 %d 张脸，学习=%d", result.confirmed, result.learned ? 1 : 0)
            AntiPeepHUD.shared.show(
                .success, title: "已确认是你",
                detail: result.learned ? "已记住这次的样子，下次更快认出你" : "离开画面前不再遮挡",
                symbolName: "person.crop.circle.badge.checkmark")
        }
    }

    @objc private func resetLearnedFaces() {
        switch visionGuard.resetLearnedTemplates() {
        case .success:
            AntiPeepHUD.shared.show(.info, title: "已重置自动学习的面容", detail: "之后只用录入的模板识别，并重新开始学习", symbolName: "arrow.counterclockwise")
        case .failure(let error):
            AntiPeepHUD.shared.show(.error, title: "重置失败", detail: error.localizedDescription)
        }
    }

    @objc private func clearOwnerTemplates() {
        let alert = NSAlert()
        alert.messageText = "清除已录入的主人面容模板？"
        alert.informativeText = "将删除本机保存的全部 \(visionGuard.templateCount) 个特征模板，并关闭视觉防偷窥。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "清除模板")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        switch visionGuard.clearOwnerTemplates() {
        case .success:
            if !antiPeep.manualOverride { antiPeep.reset() }
            AntiPeepHUD.shared.show(.info, title: "已清除主人面容模板", detail: "视觉防偷窥已同步关闭", symbolName: "trash")
        case .failure(let error):
            AntiPeepHUD.shared.show(.error, title: "清除面容模板失败", detail: error.localizedDescription)
            showVisionGuardAlert(title: "清除面容模板失败", error: error)
        }
    }

    private func showVisionGuardAlert(title: String, error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        let isCameraDenied: Bool
        if case VisionGuardAdapterError.cameraPermissionDenied = error {
            isCameraDenied = true
        } else if case VisionGuardEngineError.cameraPermissionDenied = error {
            isCameraDenied = true
        } else {
            isCameraDenied = false
        }
        alert.addButton(withTitle: "好")
        if isCameraDenied {
            alert.addButton(withTitle: "打开摄像头设置")
        }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn, isCameraDenied,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openLogFolder() { LogFolder.open() }

    @objc private func stopKeepAwake() { keepAwake.stop() }
    /// tag 0 = 一直；1 / 2 / 5 = 小时
    @objc private func startKeepAwake(_ sender: NSMenuItem) {
        keepAwake.start(sender.tag == 0 ? .forever : .date(Date().addingTimeInterval(Double(sender.tag) * 3600)))
    }
    @objc private func keepAwakeWhileApp(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? NSRunningApplication else { return }
        keepAwake.start(.appQuits(app.processIdentifier, name: app.localizedName ?? "pid \(app.processIdentifier)"))
    }
    /// 「到指定时间…」：打开 设置 › 保持唤醒，直接露出选钟点那一行
    @objc private func pickKeepAwakeTime() {
        settings.nav.pickTime = true
        settings.show(.keepAwake)
    }
}
