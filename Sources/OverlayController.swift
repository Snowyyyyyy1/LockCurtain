// OverlayController.swift —— 遮罩、锁屏感知、退出路径
//
// [INPUT]: 依赖 CurtainArt、CurtainBackground、Preferences、PowerGuard、CurtainInputFilter、UnlockPanel、SkyLightSpace、
//          LiveBlurCurtainView、CurtainCapture、ScreenChangeCoalescer
// [OUTPUT]: 导出 OverlayController（show / hide / 防偷窥遮挡 / 解锁面板）、OverlayWindow、CoverRefusal、sessionLocked()
// [POS]: 遮罩的唯一所有者：建窗、层级、退出路径都在这里；AppDelegate、手机、规则、防偷窥都经它盖上和撤下
// [PROTOCOL]: Update this header on change, then check CLAUDE.md
//
// 设计约束：
//  1. 遮罩窗口放进层级 400 的私有空间（SkyLightSpace），盖住一切；
//     私有 API 失效时退回 level = CGShieldingWindowLevel()+1（2147483629）+ guardLevel。
//     一旦它卡住，用户按什么都没用，只能 kill -9。所以必须有三条退出路径：
//       a) 全局按键监听 → 任意键撤下（离开模式下先锁屏或先验证，见幕布上那行提示）
//       b) 全局鼠标监听 → 任意点击撤下（同上）
//       c) 看门狗 → a/b 不可用连续超过 N 秒就先锁屏再撤（防止监听失效时锁死）
//     a/b 靠辅助功能权限（CGEvent tap）。没有这个权限时离开模式和预览都不盖（N2）：
//     幕布盖住菜单栏、点击穿透到下层，人只能等看门狗的 120 秒。系统锁屏时盖的那层不受影响（输密码解锁就撤）。
//  2. 绝不在主线程上同步等待截图结果。SCScreenshotManager 的完成回调
//     需要主线程派发，主线程被阻塞就是永久死锁。全部 async/await。

import AppKit
import ApplicationServices
import CoreGraphics
import LocalAuthentication
import SwiftUI

/// CGSSessionScreenIsLocked 不在公开头文件里，只在锁屏时出现
func sessionLocked() -> Bool {
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
}

/// 位于 shielding level 之上的窗口。不允许成为 key/main，避免抢走焦点。
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func orderFrontRegardless() { super.orderFrontRegardless() }
}

@MainActor
final class OverlayController: AntiPeepOverlaySink {
    private var windows: [NSWindow] = []
    private var wallpaperLayers: [CGDirectDisplayID: CALayer] = [:]
    /// 防偷窥模式的每屏常驻窗口池（空闲时隐藏零开销，触发时零新建抖动）
    private lazy var peekingPool = PeekingWindowPool(stealthEnabled: stealthEnabled, space: space)
    /// 防偷窥常驻窗口池专用的多屏变更合并器，空闲与激活态均持续同步屏幕变化
    private let peekingScreenCoalescer = ScreenChangeCoalescer()
    /// 当前显示模式，nil = 没显示
    private(set) var mode: CurtainMode? {
        didSet { if mode != oldValue { onModeChange?(mode) } }
    }
    /// 菜单栏图标跟着切换「锁上 / 打开」
    var onModeChange: ((CurtainMode?) -> Void)?
    /// 没有辅助功能权限、拒绝盖上时（N2）：AppDelegate 弹提示
    var onMissingAccessibility: (() -> Void)?
    /// 防偷窥模式被外部 hide() 或高优先级遮罩接管时回调，便于 AntiPeepCoordinator 同步状态
    var onPeekingCleared: (() -> Void)?

    /// 离开模式 / 预览要辅助功能：没有它，按键和点击撤不下来
    static var canCover: Bool { AXIsProcessTrusted() }
    /// 刚显示的 1 秒内不认真人输入（点菜单那一下的余波、触控板惯性滚动），但照样吞掉
    private var armedAt = Date.distantPast
    private let power = PowerGuard()
    private let screenCoalescer = ScreenChangeCoalescer()
    private var locking = false
    /// 锁屏状态靠 com.apple.screenIsLocked / screenIsUnlocked 通知；这个低频轮询只兜底通知丢了的情况
    private var pollTimer: Timer?
    private var lastState = false
    private static let lockPollInterval: TimeInterval = 10

    // 退出路径：只认真人输入
    private let inputFilter = CurtainInputFilter()
    /// 遮罩期间的活跃信号：鼠标一动即唤醒已停帧（0 FPS）的图案
    private let artActivity = CurtainActivity()
    /// 合成输入每个来源进程上次写日志的时间（systemUptime）：鼠标移动每秒上百次，逐条写会刷屏
    private var syntheticLoggedAt: [pid_t: TimeInterval] = [:]
    private static let syntheticLogInterval: TimeInterval = 30
    private var watchdog: Task<Void, Never>?
    /// 前台 app 切换时复查一次层级（配合 SkyLightSpace 省去每秒调 CGWindowListCopyWindowInfo）
    private var activateObserver: NSObjectProtocol?

    /// stealth：对任何抓屏工具隐形（sharingType = .none，见 buildWindow）
    private let stealthEnabled = !CommandLine.arguments.contains("--no-stealth")

    /// 遮罩层级（--level N 可覆盖）
    private var overlayLevel: NSWindow.Level {
        let o = CommandLine.arguments.firstIndex(of: "--level")
            .flatMap { $0 + 1 < CommandLine.arguments.count ? Int(CommandLine.arguments[$0 + 1]) : nil }
        return NSWindow.Level(rawValue: o ?? (Int(CGShieldingWindowLevel()) + 1))
    }
    /// 实际使用的层级。每次 show() 从 overlayLevel 开始，别的工具压上来时由 guardLevel() 抬高
    private var currentLevel = 0
    /// 层级 400 的私有空间，遮罩放进去后普通窗口和锁屏界面都盖不过它。
    /// nil = --no-space 或私有 API 失效，只靠窗口层级 + guardLevel
    private var space = CommandLine.arguments.contains("--no-space") ? nil : SkyLightSpace.shared

    /// 按键 / 点击退出路径不可用时，遮罩最多再保留多久（秒）。超时强制关闭，防止锁死。
    private let maxUnguardedTime: TimeInterval = 120
    /// 看门狗刚锁的屏：这次锁屏不再把遮罩盖回去（退出路径还是坏的），解锁后复位
    private var suppressLockShow = false
    /// 系统锁屏界面（时钟、密码框）已经显示：lockThenHide 锁屏前清零，收到 com.apple.screenLockUIIsShown 置位
    private var lockUIShown = false
    /// 离开模式这次用哪种方式撤，show 时读设置
    private var awayUnlock = AwayUnlock.lockScreen
    /// 解锁面板（离开模式「回来时：验证」，以及防偷窥提示条上的「这是我」），盖在同一私有空间里；nil = 没开着
    private var unlockPanel: UnlockPanel?
    /// 面板这次验证通过后做什么
    private enum UnlockPurpose { case away, confirmOwner }
    private var unlockPurpose = UnlockPurpose.away
    /// 「这是我」验证通过：由 AppDelegate 把画面里的人脸改认成主人并撤下遮挡
    var onOwnerConfirmed: (() -> Void)?
    /// 遮挡期间按住 / 松开 ⌃⌥
    var onPeekClearKeyChange: ((Bool) -> Void)? {
        get { peekingPool.onClearKeyChange }
        set { peekingPool.onClearKeyChange = newValue }
    }
    /// 面板的触控 ID 用的 context；没开触控 ID、面板收起或触控 ID 失效后置 nil
    private var unlockAuth: LAContext?
    private var unlockFailures = 0
    /// 面板最后一次有真人操作的时间点，过了就收起面板
    private var unlockIdleUntil = Date.distantPast
    private var unlockIdle: Task<Void, Never>?
    /// 密码连错几次就改成先锁屏再撤，免得面板变成密码爆破入口
    private static let unlockMaxFailures = 3
    private static let unlockIdleSeconds: TimeInterval = 60

    init() {
        // 接拔显示器、改分辨率、外接屏休眠都会改变屏幕布局，遮罩与防偷窥常驻窗口池都要跟着同步
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rebuildIfShowing()
                self?.syncPeekingPoolScreens()
            }
        }
    }

    /// 启动时预热防偷窥每屏常驻窗口池（保持隐藏，零 GPU 采样开销），触发时无新建窗口抖动
    func preparePeekingPool() {
        peekingPool.onConfirmOwner = { [weak self] in self?.showUnlock(for: .confirmOwner) }
        peekingPool.prepare(screens: NSScreen.screens)
        peekingScreenCoalescer.seed(Self.currentLayout())
        NSLog("peeking pool prewarmed: %d windows (engine=%@)", peekingPool.windowCount, peekingPool.engineName)
    }

    /// 响应多屏变化，合并突发通知后原地更新或增删防偷窥窗口池
    private func syncPeekingPoolScreens() {
        peekingScreenCoalescer.notify(
            layoutProvider: { Self.currentLayout() },
            perform: { [weak self] change in
                guard let self else { return }
                let kind: String
                if case .moved = change { kind = "moved" } else { kind = "rebuilt" }
                NSLog("peeking pool screen layout %@ (%@)", kind, self.peekingScreenCoalescer.stats)
                self.peekingPool.syncScreens(NSScreen.screens, change: change)
                if self.mode == .peeking {
                    self.publishPeekingWindowIDs()
                }
            })
    }

    /// 系统会连发好几次通知：合并成一次，布局没变就跳过（仅针对不透明遮罩窗口）
    private func rebuildIfShowing() {
        guard let mode, mode != .peeking else { return }
        screenCoalescer.notify(
            layoutProvider: { Self.currentLayout() },
            perform: { [weak self] change in
                guard let self, let mode = self.mode, mode != .peeking else { return }
                let kind: String
                if case .moved = change { kind = "moved" } else { kind = "rebuilt" }
                NSLog("screen layout %@, rebuild windows (%@)", kind, self.screenCoalescer.stats)
                self.rebuildWindows()
            })
    }

    private static func currentLayout() -> ScreenLayout {
        ScreenLayout(displays: NSScreen.screens.map {
            ScreenLayout.Display(id: $0.displayID,
                                 x: $0.frame.origin.x, y: $0.frame.origin.y,
                                 width: $0.frame.width, height: $0.frame.height)
        })
    }

    /// 先建新窗口、再撤旧窗口，中间不留空档：离开模式下不会露出桌面。
    /// 不经过 hide()，防休眠、亮度、事件监听、看门狗都保持原样
    private func rebuildWindows() {
        let old = windows
        windows.removeAll()
        wallpaperLayers.removeAll()
        buildWindows()
        for w in old { w.orderOut(nil) }
        publishWindowIDs()
    }

    // MARK: - 锁屏监听
    func watchLockState() {
        let nc = DistributedNotificationCenter.default()
        nc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                NSLog("screenIsLocked")
                self?.lastState = true      // 轮询不再重复触发
                self?.onLocked()
            }
        }
        nc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                NSLog("screenIsUnlocked")
                // 不同步的话，最多 10 秒后轮询会再撤一次，把用户刚盖上的离开模式撤掉
                self?.lastState = false
                self?.onUnlocked()
            }
        }
        nc.addObserver(forName: .init("com.apple.screenLockUIIsShown"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                NSLog("screenLockUIIsShown")
                self?.lockUIShown = true
            }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.lockPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        lastState = sessionLocked()
        NSLog("watching, initial locked=%d", lastState ? 1 : 0)
    }

    private func poll() {
        let cur = sessionLocked()
        guard cur != lastState else { return }
        lastState = cur
        cur ? onLocked() : onUnlocked()
    }

    private func onLocked() {
        // 锁屏后 1.2s 再显示（等锁屏 UI 稳定）
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard Prefs.curtainOnLock, sessionLocked(), !self.suppressLockShow else { return }
            self.show(.lock)    // 离开模式下被锁屏时已经在显示，show 不会改模式
        }
    }

    private func onUnlocked() { suppressLockShow = false; hide() }

    // MARK: - 预览 / 离开模式
    func togglePreview() {
        if mode == .preview { hide() } else { show(.preview) }
    }

    func enterAway() { show(.away) }

    // MARK: - 显示
    /// 返回 false = 没盖（缺辅助功能权限）。已经盖着高优先级遮罩时不降级，算盖着
    @discardableResult
    func show(_ mode: CurtainMode) -> Bool {
        if !mode.canEnter(accessibilityTrusted: Self.canCover) {
            NSLog("refused to cover (%@): accessibility permission missing", "\(mode)")
            onMissingAccessibility?()
            return false
        }
        guard mode.canSupersede(self.mode) else {
            return true
        }
        // 高优先级不透明遮罩（.away / .lock / .preview）接管时，立即收起防偷窥实时模糊层
        if mode != .peeking {
            let wasPeeking = self.mode == .peeking || peekingPool.isVisible
            if unlockPurpose == .confirmOwner { dismissUnlock("更高优先级的遮罩接管") }
            peekingPool.hideImmediately()
            if wasPeeking {
                self.mode = nil
                onPeekingCleared?()
            }
        }
        if mode == .peeking {
            let defaultPresentation = AntiPeepPresentation(
                isActive: true,
                isBlurred: true,
                isTemporarilyCleared: false,
                blurRadius: AntiPeepPolicy.default.targetBlurRadius,
                statusText: "检测到旁人注视",
                hintText: AntiPeepPolicy.default.defaultHintText
            )
            applyPeekingPresentation(defaultPresentation, policy: .default)
            return true
        }

        guard windows.isEmpty else { return true }
        self.mode = mode
        armedAt = Date().addingTimeInterval(1)
        if mode == .away {
            power.engage()
            awayUnlock = Prefs.awayUnlock
            if awayUnlock == .systemAuth { UnlockPanel.prefetchUserPicture() }
        }
        currentLevel = overlayLevel.rawValue
        buildWindows(fadeIn: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        NSLog("overlay shown (%@)", "\(mode)")
        if mode.usesInputFilter {
            installExitMonitors()
            startWatchdog()
        }
        return true
    }

    // MARK: - 防偷窥实时模糊（AntiPeepOverlaySink）

    /// 应用防偷窥协调器下发的实时模糊状态：
    /// 不抢焦点、不锁屏、不启动 CurtainInputFilter、不校验辅助功能权限
    func applyPeekingPresentation(_ presentation: AntiPeepPresentation, policy: AntiPeepPolicy) {
        if presentation.isActive {
            // 已有不透明遮罩（.away / .lock / .preview）盖住屏幕时不降级覆盖
            if let current = mode, current != .peeking { return }
            let entering = mode != .peeking
            mode = .peeking
            peekingPool.apply(presentation: presentation, policy: policy, screens: NSScreen.screens)
            publishPeekingWindowIDs()
            if entering {
                NSLog("overlay shown (peeking, engine=%@, windows=%d, space=%d)",
                      peekingPool.engineName, peekingPool.windowCount, peekingPool.isHeldInSpace ? 1 : 0)
            }
        } else {
            guard mode == .peeking || peekingPool.isVisible else { return }
            if unlockPurpose == .confirmOwner { dismissUnlock("遮挡已撤下") }
            if mode == .peeking { mode = nil }
            peekingPool.apply(presentation: presentation, policy: policy, screens: NSScreen.screens) { [weak self] in
                guard let self, self.mode == nil else { return }
                CurtainInfoFile.clear()
                NSLog("overlay hide (peeking completed)")
            }
        }
    }

    private func publishPeekingWindowIDs() {
        let ids = peekingPool.activeWindowIDs
        CurtainInfoFile.write(pid: getpid(), windowIDs: ids)
    }

    /// 给当前每块屏建窗、上屏，背景缓存里有就第 0 帧贴上，没有的异步补上；建完把当前布局记为基线。
    /// fadeIn：从透明淡入（刚盖上时）；重建窗口时不淡入，不能露出桌面
    private func buildWindows(fadeIn: Bool = false) {
        let screens = NSScreen.screens
        let bg = Prefs.curtainBackground
        let list = screens.map(CurtainBackgroundCache.Screen.init)

        // 1) 立刻建窗、上屏。窗体本身第 0 帧即不透明（绝不露出未锁桌面），
        //    fadeIn 时只淡入中间图案和文字，避免 150ms 内透出下层桌面。
        var missing: [CurtainBackgroundCache.Screen] = []
        var foregrounds: [NSView] = []
        for (screen, info) in zip(screens, list) {
            let (win, layer, fg) = buildWindow(for: screen)
            layer.contents = CurtainBackgroundCache.shared.immediate(bg, for: info)
            if layer.contents == nil { missing.append(info) }
            if fadeIn {
                for v in fg { v.alphaValue = 0 }
                foregrounds.append(contentsOf: fg)
            }
            win.orderFrontRegardless()
            windows.append(win)
            wallpaperLayers[screen.displayID] = layer
        }

        // 放进私有空间。失效时本次运行不再用，重建成普通窗口：
        // 移出了原空间却没进新空间的窗口可能根本不显示，不能留着
        if let space, !space.adopt(windows) {
            NSLog("SkyLightSpace 不可用，退回窗口层级")
            self.space = nil
            rebuildWindows()
            return
        }
        if fadeIn, !foregrounds.isEmpty {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Self.fadeInDuration
                for v in foregrounds { v.animator().alphaValue = 1 }
            }
        }
        screenCoalescer.seed(Self.currentLayout())
        NSLog("overlay windows built, %d windows (screens=%d, space=%d)", windows.count, screens.count, space == nil ? 0 : 1)

        // 2) 背景异步补上，都没有就保持黑底，不影响退出。
        //    壁纸类先用上次抓的，再换成新抓的（模糊壁纸直接按 1/4 分辨率抓取，减少 16 倍像素传输与 IOSurface）；
        //    程序画的图缺哪块屏就在后台补画，几块屏一起画
        Task { @MainActor [missing] in
            if bg.usesWallpaper {
                let quarter = bg == .blurred
                for s in list {
                    if let img = await WallpaperStore.shared.cached(s.displayID) {
                        await self.applyBackground(img, bg, to: s.displayID, downscale: true)
                    }
                }
                let images = await WallpaperCapture.prewarm(screens: screens,
                                                            scaleMultiplier: quarter ? 0.25 : 1,
                                                            storeInCache: !quarter)
                for (id, img) in images {
                    await self.applyBackground(img, bg, to: id, downscale: !quarter)
                }
                NSLog("wallpaper applied %d/%d (%@)", images.count, screens.count, bg.rawValue)
            } else {
                await withTaskGroup(of: (CGDirectDisplayID, CGImage?).self) { group in
                    for s in missing {
                        group.addTask { (s.displayID, CurtainBackgroundCache.shared.render(bg, for: s)) }
                    }
                    for await (id, img) in group {
                        if let img { self.applyWallpaper(img, to: id) }
                    }
                }
                NSLog("background %@ applied (%d/%d from cache)", bg.rawValue, list.count - missing.count, list.count)
            }
        }
    }

    /// 抓到的壁纸按背景处理（模糊）再贴，处理放在后台线程；同一张原图只模糊一次
    private func applyBackground(_ img: CGImage, _ bg: CurtainBackground, to id: CGDirectDisplayID,
                                 downscale: Bool = true) async {
        applyWallpaper(await Task.detached { CurtainBackgroundCache.shared.prepare(bg, img, for: id, downscale: downscale) }.value, to: id)
    }

    /// 遮罩已经撤掉时 wallpaperLayers 是空的，什么也不做
    private func applyWallpaper(_ img: CGImage, to id: CGDirectDisplayID) {
        wallpaperLayers[id]?.contents = img
    }

    // MARK: - 隐藏
    func hide() {
        NSLog("overlay hide")
        let wasPeeking = mode == .peeking || peekingPool.isVisible
        peekingPool.hideImmediately()
        dismissUnlock("幕布已撤下")
        removeExitMonitors()
        watchdog?.cancel(); watchdog = nil
        if let obs = activateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            activateObserver = nil
        }
        power.release()
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
        wallpaperLayers.removeAll()
        mode = nil
        if wasPeeking { onPeekingCleared?() }
        screenCoalescer.reset()     // 清基线，也让排着的回调失效
        // 非原图壁纸背景时释放原始全分辨率 IOSurface，并清掉模糊缓存里的原图强引用
        if Prefs.curtainBackground != .wallpaper {
            CurtainBackgroundCache.shared.dropPreparedSources()
            Task { await WallpaperStore.shared.invalidate() }
        }
    }

    // MARK: - 退出路径
    private func handlePhysicalInput() {
        guard let mode, mode.usesInputFilter, Date() >= armedAt else { return }
        if mode == .away, awayUnlock == .systemAuth { showUnlock(for: .away); return }
        NSLog("真人输入 -> 撤遮罩 (%@)", "\(mode)")
        Task { await safeHide() }
    }

    /// 撤遮罩，但绝不露出已解锁的桌面：离开模式下先锁屏再撤；防偷窥模式直接撤且绝不锁屏
    func safeHide() async {
        if mode?.locksScreenOnSafeHide == true { await lockThenHide() } else { hide() }
    }

    // MARK: - 控制接口（ControlServer 调用）
    func handleCommand(_ cmd: String) async -> [String: Any] {
        switch cmd {
        case "away", "preview":
            // 已在显示时不改模式，回复里的 mode 是实际状态
            guard show(cmd == "away" ? .away : .preview) else {
                return ["ok": false, "running": true, "mode": "none", "error": CoverRefusal.message]
            }
        case "hide":    await safeHide()
        case "status":  break
        default:        return ["ok": false, "error": "未知命令 \(cmd)，可用：away / preview / guard-on / guard-off / enroll-owner / enroll-owner-alt / reset-learned / clear-owner / peek-on / peek-off / peek-pause / peek-resume / hide / status"]
        }
        var s: [String: Any] = ["ok": true, "running": true,
                                "mode": mode.map(\.rawValue) ?? "none",
                                "locked": sessionLocked(),
                                "peekingEngine": peekingPool.engineName,
                                "peekingPoolWindows": peekingPool.windowCount]
        if let mode {
            if mode == .peeking {
                s["inputFilter"] = false
                s["space"] = peekingPool.isHeldInSpace
            } else {
                s["exitPathsHealthy"] = inputFilter.isHealthy
                s["level"] = currentLevel
                s["space"] = space?.holds(windows) ?? false
                s["unlock"] = awayUnlock.rawValue
                s["unlocking"] = unlockPanel != nil
            }
        }
        return s
    }

    /// 镜头前有人（AppDelegate 收到视觉防偷窥的帧）：叫醒停帧的图案，好让眼睛盯人。有人就不降帧
    func wakeArt() {
        artActivity.wake()
    }

    private func installExitMonitors() {
        guard !inputFilter.isRunning else { return }

        inputFilter.start(
            onPhysical: { [weak self] in
                Task { @MainActor in self?.handlePhysicalInput() }
            },
            onSynthetic: { [weak self] srcPID, reason in
                // agent / cua-driver 的合成输入：放行，不关遮罩。tap 挂在主线程的 run loop 上
                MainActor.assumeIsolated { self?.logSynthetic(srcPID, reason) }
            },
            onHumanMove: { [weak self] in
                MainActor.assumeIsolated { self?.artActivity.wake() }
            }
        )

        if !inputFilter.isRunning {
            NSLog("⚠️ 无法安装输入监听（缺辅助功能权限）。遮罩只能靠看门狗或菜单关闭。")
        }

        publishWindowIDs()
    }

    private func logSynthetic(_ pid: pid_t, _ reason: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = syntheticLoggedAt[pid], now - last < Self.syntheticLogInterval { return }
        syntheticLoggedAt[pid] = now
        NSLog("合成输入 from pid=%d (%@) -> 放行（同一进程 %.0f 秒内不再记）", pid, reason, Self.syntheticLogInterval)
    }

    /// 发布遮罩 windowID，供外部抓屏工具排除；重建窗口后要重新发布
    private func publishWindowIDs() {
        let ids = windows.compactMap { w in UInt32(w.windowNumber) }
        CurtainInfoFile.write(pid: getpid(), windowIDs: ids)
        NSLog("published overlay windowIDs: %@", ids.description)
    }

    private func removeExitMonitors() {
        inputFilter.stop()
        syntheticLoggedAt.removeAll()
        CurtainInfoFile.clear()
    }

    /// 只在按键 / 点击退出路径不可用时计时。监听正常时遮罩可以一直保留，
    /// 真实锁屏下用户也总能盲输密码解锁，解锁通知会撤掉遮罩。
    /// 层级保护：SkyLightSpace 确认持有全部遮罩窗口时靠前台切换事件驱动 + 每 30 秒兜底；
    /// 否则保持每秒一次检查，满足文档 < 1 秒的上限
    private func startWatchdog() {
        watchdog?.cancel()
        if activateObserver == nil {
            activateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.guardLevel() }
            }
        }
        let limit = maxUnguardedTime
        watchdog = Task { @MainActor in
            var unguarded: TimeInterval = 0
            var ticks = 0
            while !Task.isCancelled, !self.windows.isEmpty {
                let heldInSpace = self.space?.holds(self.windows) == true
                let step: TimeInterval = heldInSpace ? 2 : 1
                try? await Task.sleep(for: .seconds(step))
                ticks += Int(step)
                if !heldInSpace || ticks >= 30 {
                    ticks = 0
                    self.guardLevel()
                }
                unguarded = self.inputFilter.isHealthy ? 0 : unguarded + step
                if unguarded >= limit {
                    NSLog("watchdog: 退出路径不可用已 %.0fs, 先锁屏再撤遮罩", limit)
                    await self.lockThenHide()
                    return
                }
            }
        }
    }

    /// 动态层级保护：别的工具（录屏/投屏的遮罩、镜像窗）压到我们上面时，抬到它之上。
    /// 层级超过 Int32.max 会溢出成负数沉到最底，所以封顶；到顶后平级的靠重新排到最前
    private func guardLevel() {
        guard unlockPanel == nil else { return }     // 面板和遮罩在同一层，抬遮罩会把面板盖住
        guard let bottom = windows.first else { return }   // 建窗顺序决定它在我们的窗口里最靠后
        let me = Int(getpid())
        let above = (CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, CGWindowID(bottom.windowNumber))
            as? [[String: Any]] ?? []).filter {
            ($0[kCGWindowOwnerPID as String] as? Int) != me && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0
        }
        guard let top = above.compactMap({ $0[kCGWindowLayer as String] as? Int }).max() else { return }
        let level = min(max(currentLevel, top + 1), Int(Int32.max))
        if level != currentLevel {
            NSLog("guardLevel: %@ 在层级 %d 压住遮罩，抬到 %d",
                  above.first { ($0[kCGWindowLayer as String] as? Int) == top }?[kCGWindowOwnerName as String] as? String ?? "?",
                  top, level)
            currentLevel = level
        }
        for w in windows {
            w.level = NSWindow.Level(rawValue: level)
            w.orderFrontRegardless()
        }
    }

    // MARK: - 解锁面板（离开模式「回来时：验证」）

    /// 真人一碰：在遮罩下方弹出解锁面板，像系统锁屏一样输密码或用触控 ID，不弹任何系统框。
    /// 面板和遮罩在同一个私有空间里；点面板外面、按 Esc、60 秒没操作都只收起面板，遮罩留着
    private func showUnlock(for purpose: UnlockPurpose) {
        if let panel = unlockPanel, unlockPurpose == purpose {
            panel.focusPassword()                 // 点到面板外面也能把焦点拿回来
            unlockIdleUntil = Date().addingTimeInterval(Self.unlockIdleSeconds)
            return
        }
        guard !locking else { return }
        if unlockPanel != nil { dismissUnlock("换成另一种验证") }
        unlockPurpose = purpose
        // 面板跟着鼠标走：接到哪块屏就在哪块屏上弹
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
                ?? NSScreen.main else { return }
        let size = NSSize(width: 280, height: 230)
        let centerY = screen.frame.minY + screen.frame.height * 0.22
        let frame = NSRect(x: screen.frame.midX - size.width / 2, y: centerY - size.height / 2,
                           width: size.width, height: size.height)

        let ctx = LAContext()
        let biometrics = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        let panel = UnlockPanel(contentRect: frame, ctx: biometrics ? ctx : nil,
                                onLight: purpose == .away && Prefs.curtainBackground == .white)
        // 防偷窥遮挡窗口在 shielding 层级，离开模式遮罩可能被 guardLevel 抬得更高：取两者之上
        panel.level = NSWindow.Level(rawValue: max(currentLevel, Int(CGShieldingWindowLevel())) + 1)
        panel.sharingType = stealthEnabled ? .none : .readOnly
        if let space, !space.adopt([panel]) { NSLog("unlock: 面板没进私有空间") }
        panel.onSubmit = { [weak self] password in self?.submitPassword(password) }
        panel.onCancel = { [weak self] in self?.dismissUnlock("Esc") }
        unlockPanel = panel
        unlockFailures = 0
        unlockIdleUntil = Date().addingTimeInterval(Self.unlockIdleSeconds)
        // tap 挂在主线程的 run loop 上，回调本来就在主线程
        inputFilter.passHuman = { [weak self] type, event in
            MainActor.assumeIsolated { self?.passToUnlock(type, event) ?? false }
        }
        panel.presentAnimated()
        panel.focusPassword()
        // 还没实测私有空间里的面板能不能拿到键盘焦点，先记下来
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard self?.unlockPanel === panel else { return }
            NSLog("unlock: 面板 key=%d appActive=%d 前台=%@", panel.isKeyWindow ? 1 : 0, NSApp.isActive ? 1 : 0,
                  NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")
        }
        unlockIdle = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.unlockPanel != nil else { return }
                if Date() > self.unlockIdleUntil {
                    self.dismissUnlock("60 秒没操作")
                    return
                }
            }
        }
        guard biometrics else { return }
        unlockAuth = ctx
        // 回调在别的线程，只带标识回主线程比对，LAContext 本身不能跨线程传
        let id = ObjectIdentifier(ctx)
        let reason = purpose == .away ? "验证后撤下幕布" : "验证是你本人后撤下遮挡"
        ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { [weak self] ok, error in
            let code = (error as? LAError)?.code
            Task { @MainActor in self?.touchIDFinished(id, ok: ok, code: code) }
        }
    }

    private func touchIDFinished(_ id: ObjectIdentifier, ok: Bool, code: LAError.Code?) {
        guard let auth = unlockAuth, ObjectIdentifier(auth) == id else { return }
        if ok { unlockSucceeded("触控 ID"); return }
        if let code {
            switch code {
            case .userCancel, .appCancel, .systemCancel:
                return                        // 自己取消（或系统收起），面板留着继续输密码
            default:
                break
            }
        }
        NSLog("unlock: 触控 ID 用不了（%@）", code.map { "\($0.rawValue)" } ?? "?")
        unlockAuth = nil
        unlockPanel?.useTouchID(false)
    }

    /// 密码核对：放到后台线程，面板已经收了就丢掉结果
    private func submitPassword(_ password: String) {
        guard !password.isEmpty else { return }
        let panel = unlockPanel
        panel?.setBusy(true)
        unlockIdleUntil = Date().addingTimeInterval(Self.unlockIdleSeconds)
        Task { @MainActor in
            let ok = await Task.detached { UnlockPanel.verifyLoginPassword(password) }.value
            guard self.unlockPanel === panel else { return }
            if ok {
                self.unlockSucceeded("密码")
            } else {
                self.unlockFailures += 1
                NSLog("unlock: 密码不对（第 %d 次）", self.unlockFailures)    // 只记次数，不记密码
                if self.unlockFailures >= Self.unlockMaxFailures {
                    self.dismissUnlock("连错 \(Self.unlockMaxFailures) 次")
                    // 「这是我」只收起面板、遮挡留着；离开模式先锁屏再撤
                    if self.unlockPurpose == .away { Task { await self.lockThenHide() } }
                } else {
                    panel?.setBusy(false)
                    panel?.rejected(attemptsLeft: Self.unlockMaxFailures - self.unlockFailures)
                }
            }
        }
    }

    private func unlockSucceeded(_ how: String) {
        NSLog("unlock: %@ 通过，撤遮罩", how)
        let purpose = unlockPurpose
        dismissUnlock("验证通过（\(how)）")
        switch purpose {
        case .away: hide()
        case .confirmOwner: onOwnerConfirmed?()
        }
    }

    /// 收起面板，遮罩留着；agent 不受影响
    private func dismissUnlock(_ why: String) {
        guard let panel = unlockPanel else { return }
        NSLog("unlock: 收起面板（%@）", why)
        unlockIdle?.cancel(); unlockIdle = nil
        unlockAuth?.invalidate(); unlockAuth = nil
        inputFilter.passHuman = nil
        panel.orderOut(nil)
        unlockPanel = nil
    }

    /// 面板开着时哪些真人输入放行：
    ///   按键（不带 ⌘ / ⌃）：面板是 key 才放。面板是 nonactivatingPanel，成为 key 时系统把键盘焦点给它，
    ///     agent 的 app 留在前台但收不到这些按键
    ///   鼠标：落在面板里才放；点击、移动也要用，不然拖不动密码框里的选区和光标
    ///   滚轮、手势和其他：一律吞掉
    /// 密码框获得焦点后系统会打开安全输入，tap 可能就收不到按键了；⌘ 组合键由
    /// UnlockPanel.performKeyEquivalent 兜底吞掉，不会漏给主菜单
    private func passToUnlock(_ type: CGEventType, _ event: CGEvent) -> Bool {
        var pass = false
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            pass = event.flags.intersection([.maskCommand, .maskControl]).isEmpty
                && unlockPanel?.isKeyWindow == true
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp,
             .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if let f = unlockPanel?.frame {
                // 面板 frame 是 Cocoa 坐标；event.location 是全局坐标（原点主屏左上、y 朝下）
                let mainMaxY = NSScreen.screens.first?.frame.maxY ?? 0
                pass = CGRect(x: f.minX, y: mainMaxY - f.maxY, width: f.width, height: f.height)
                    .contains(event.location)
            }
        default:
            break
        }
        if pass { unlockIdleUntil = Date().addingTimeInterval(Self.unlockIdleSeconds) }
        return pass
    }

    /// 先锁屏，等系统锁屏界面真正显示出来（最多等 5 秒）再撤遮罩，撤掉后露出的是锁屏而不是桌面。
    /// 看门狗和离开模式用。锁屏失败也照样撤，首要任务是防止锁死。
    private func lockThenHide() async {
        guard !locking else { return }      // 滚轮等会连发，只处理第一次
        locking = true
        defer { locking = false }
        if !sessionLocked() {
            showStatus(Self.lockingText)
            suppressLockShow = true
            lockUIShown = false
            if Self.lockScreen() {
                // 「已锁」标志在系统刚立起一层只有壁纸的底板时就变 true，时钟和密码框要 0.15～1.2 秒后才显示，
                // 收到通知时还在淡入（实测通知后 0.2～0.9 秒才淡入完）。只等标志就撤，最长约 2 秒看不到锁屏界面（2026-10-26）
                var waited = 0
                while !lockUIShown, waited < 50, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    waited += 1
                }
                if lockUIShown {
                    try? await Task.sleep(for: Self.lockUISettle)
                    await fadeOut()
                } else if sessionLocked() {
                    NSLog("lockThenHide: 5 秒内没等到锁屏界面显示，照样撤遮罩")
                }
            }
            if !sessionLocked() {
                NSLog("lockThenHide: 锁屏失败，直接撤遮罩")
                suppressLockShow = false
            }
        }
        hide()
    }

    /// 幕布上那行提示换成 text（每块屏都换）；那行原来不显示就补上
    private func showStatus(_ text: String) {
        for w in windows {
            guard let stack = w.contentView?.subviews.lazy.compactMap({ $0 as? NSStackView }).first else { continue }
            if let label = stack.arrangedSubviews.first(where: { $0.identifier == Self.subtitleID }) as? NSTextField {
                label.stringValue = text
            } else {
                stack.addArrangedSubview(Self.textLabel(text, font: Self.subtitleFont, id: Self.subtitleID))
            }
        }
    }

    /// 淡出全部遮罩窗口；系统开了「减弱动态效果」就不淡，直接返回
    private func fadeOut() async {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fading = windows
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = Self.fadeOutDuration
                for w in fading { w.animator().alphaValue = 0 }
            }, completionHandler: { done.resume() })
        }
    }

    /// 不依赖辅助功能权限的锁屏（login.framework 私有 API）。看门狗触发时
    /// 往往正缺辅助功能权限，合成 ⌃⌘Q 发不出去。
    static func lockScreen() -> Bool {
        guard let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
              let sym = dlsym(h, "SACLockScreenImmediate") else {
            NSLog("lockScreen: SACLockScreenImmediate 不可用")
            return false
        }
        typealias Fn = @convention(c) () -> Int32
        let r = unsafeBitCast(sym, to: Fn.self)()
        NSLog("SACLockScreenImmediate -> %d", r)
        return true
    }

    /// 菜单「撤下幕布」：直接撤（D1：幕布盖着时它在幕布下面，真人点不到；脚本 / 看不见时才用得上）
    func forceHide() { hide() }

    /// 配对的手机撤下幕布（PhonePairing 已经验过签名、新鲜、边沿和距离）：
    /// 和离开模式里「验证」通过一样直接撤，不先锁屏；也不碰系统锁屏 —— Mac 锁着就露出系统锁屏
    func liftFromPhone() {
        guard let mode else { return }
        NSLog("phone lift -> 撤遮罩 (%@), system locked=%d", "\(mode)", sessionLocked() ? 1 : 0)
        hide()
    }

    /// 视觉防偷窥确认主人回来：仅在离开模式下直接撤下遮罩（不先锁屏），正在执行锁屏流程时不打断
    func liftForOwnerReturn() {
        guard mode == .away, !locking else { return }
        NSLog("owner return -> 撤遮罩 (away), system locked=%d", sessionLocked() ? 1 : 0)
        hide()
    }

    // MARK: - 窗口构建
    /// 窗口整体不透明度略低于 1，系统就不会认为遮罩挡住了下面的窗口。
    /// 等于 1 时（实测 2026-10-26，macOS 26）：被遮罩完全盖住的窗口会从整屏截图里消失，
    /// 遮罩显示后才打开的窗口和内容变化都截不到；app 也认为自己不可见，可能停止重绘。
    /// 只设 isOpaque = false 不管用。
    /// WindowServer 用单精度存窗口透明度（设 0.999 读回 0.9990000129），所以取单精度里小于 1 的最大值 1 - 2⁻²⁴：
    /// 实测 2026-10-28，它和 0.999 一样截得到、被盖住的 app 认为自己可见；0.9999999999 会被舍入成 1，整屏全黑。
    /// 透出约千万分之六，HDR 高光也看不出来
    private static let curtainAlpha = CGFloat(Float(1).nextDown)
    /// 盖上时淡入、锁屏后淡出（系统开了「减弱动态效果」就不淡）
    private static let fadeInDuration: TimeInterval = 0.15
    private static let fadeOutDuration: TimeInterval = 0.25
    /// 锁屏界面开始显示后再等多久开始淡出：系统的时钟和密码框还在淡入（实测通知后 0.2～0.9 秒），
    /// 等一会儿再撤、撤的时候再淡出 0.25 秒，露出来的是已经成形的锁屏
    private static let lockUISettle: Duration = .milliseconds(450)
    /// 按下以后马上换成这行，表示已经收到、正在锁屏
    private static let lockingText = "正在锁屏…"
    private static let subtitleID = NSUserInterfaceItemIdentifier("curtainSubtitle")

    private func buildWindow(for screen: NSScreen) -> (NSWindow, CALayer, [NSView]) {
        let w = OverlayWindow(contentRect: screen.frame, styleMask: [], backing: .buffered, defer: false)
        w.animationBehavior = .none
        w.backgroundColor = .black
        w.isOpaque = true
        w.alphaValue = Self.curtainAlpha
        w.hasShadow = false
        w.ignoresMouseEvents = true              // 鼠标穿透到下层，交给全局监听处理
        w.level = NSWindow.Level(rawValue: currentLevel)
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenNone]

        // ★ 关键：对人可见，但对屏幕捕获不可见。
        //   sharingType = .none 会让这个窗口从 CGWindowListCreateImage /
        //   ScreenCaptureKit / screencapture 的结果里消失，
        //   但 WindowServer 仍然合成它，人眼照样看得见。
        //   这样 agent / cua-driver 截到的还是真实桌面。
        // 窗口铺满整屏，不留缺口，前提是 alphaValue < 1（见 curtainAlpha）。
        // 实测 2026-10-27，macOS 26，两块屏，SCK / screencapture / 单窗口截图三种抓法：
        //   alpha 1   + 铺满      → 整屏全黑
        //   alpha 1   + 留 1px    → 只拍到壁纸，被盖住的窗口全部消失
        //   alpha 0.999 + 铺满 / 留 1px → 都是真实桌面，盖住的窗口变色也拍得到
        // 所以原来的 1px 缺口 + 边缘窗已经删掉（后来 alpha 又从 0.999 提到了 curtainAlpha）。--no-stealth 可关闭。
        w.sharingType = stealthEnabled ? .none : .readOnly
        if CommandLine.arguments.contains("--transparent") {
            w.isOpaque = false
            w.backgroundColor = .clear
        }

        let content = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        content.wantsLayer = true
        let transparentMode2 = CommandLine.arguments.contains("--transparent")
        content.layer?.backgroundColor = transparentMode2
            ? NSColor.clear.cgColor
            : NSColor.black.cgColor

        let background = Prefs.curtainBackground
        let (wallpaperView, wallpaperLayer) = buildWallpaperView(base: background.base)
        let dim = buildDim(background.dim)
        let art = Prefs.curtainArt
        // 图案中心：水平居中，竖直方向按 offsetY 往上挪（Auto Layout 的 y 朝下，屏幕坐标的 y 朝上）
        let artView = art == .sign
            ? buildSign(ink: background.ink)
            : buildArt(art, center: CGPoint(x: screen.frame.midX, y: screen.frame.midY - art.offsetY),
                       dimmed: power.dimmedDisplayIDs.contains(screen.displayID))
        // 告示牌不带图案下面那两行字；空的 stack 留着，「正在锁屏…」要用
        let text = art == .sign ? Self.textStack([]) : buildText(for: mode ?? .preview)

        for v in [wallpaperView, dim, artView, text] { content.addSubview(v) }

        NSLayoutConstraint.activate([
            wallpaperView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            wallpaperView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            wallpaperView.topAnchor.constraint(equalTo: content.topAnchor),
            wallpaperView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            dim.topAnchor.constraint(equalTo: content.topAnchor),
            dim.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            text.centerXAnchor.constraint(equalTo: content.centerXAnchor),
        ])
        NSLayoutConstraint.activate(art == .sign ? [
            artView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            artView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            artView.topAnchor.constraint(equalTo: content.topAnchor),
            artView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            // 状态那行放在大字下面的空白里
            text.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.signStatusInset),
        ] : [
            artView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            artView.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: art.offsetY),
            // 顶边固定在原来两行字的顶边（中心 +33.5、高 47），换行只往下长，不会压到图案
            text.topAnchor.constraint(equalTo: content.centerYAnchor, constant: 10),
        ])
        w.contentView = content
        return (w, wallpaperLayer, [artView, text])
    }

    private func buildWallpaperView(base: NSColor) -> (NSView, CALayer) {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.wantsLayer = true
        let l = v.layer!
        l.contentsGravity = .resizeAspectFill
        l.backgroundColor = base.cgColor
        l.masksToBounds = true
        return (v, l)
    }

    private func buildDim(_ alpha: CGFloat) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.withAlphaComponent(alpha).cgColor
        return v
    }

    /// 中间的图案（CurtainArt.swift），设置里可换。dimmed：这块屏被调到 0 亮度，图案停住
    private func buildArt(_ art: CurtainArt, center: CGPoint, dimmed: Bool) -> NSView {
        let v = NSHostingView(rootView: CurtainArtView(art: art, center: center, dimmed: dimmed,
                                                       idleThrottle: mode != .preview, activity: artActivity))
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: art.size),
            v.heightAnchor.constraint(equalToConstant: art.size),
        ])
        return v
    }

    /// 告示牌：大字铺满整屏。不要 NSHostingView 自带的尺寸约束，大小只跟着窗口走
    private func buildSign(ink: NSColor) -> NSView {
        let v = NSHostingView(rootView: SignView(ink: Color(nsColor: ink)))
        v.sizingOptions = []
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    /// 告示牌底下「正在锁屏…」离屏幕底边多远
    private static let signStatusInset: CGFloat = 40

    /// 图案下面的标题和提示，设置里可改，空的那行不显示。
    /// 宽度跟着文字走，超过 480pt 换行（原来定死 194pt，默认标题要 214pt，末尾的 "ac" 被裁掉）
    private func buildText(for mode: CurtainMode) -> NSView {
        let lines: [(String, NSFont, NSUserInterfaceItemIdentifier?)] = [
            (Prefs.curtainTitle, .systemFont(ofSize: 15, weight: .medium), nil),
            (Prefs.curtainSubtitle(for: mode, unlock: mode == .away ? awayUnlock : Prefs.awayUnlock), Self.subtitleFont, Self.subtitleID),
        ]
        let labels = lines.compactMap { text, font, id -> NSTextField? in
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Self.textLabel(text, font: font, id: id)
        }

        return Self.textStack(labels)
    }

    private static func textStack(_ labels: [NSTextField]) -> NSStackView {
        let stack = NSStackView(views: labels)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 15
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private static let subtitleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

    private static func textLabel(_ text: String, font: NSFont, id: NSUserInterfaceItemIdentifier?) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = font
        l.textColor = Prefs.curtainBackground.ink.withAlphaComponent(0.5)
        l.alignment = .center
        l.preferredMaxLayoutWidth = 480
        l.translatesAutoresizingMaskIntoConstraints = false
        l.identifier = id
        return l
    }

    // MARK: - 壁纸采集（菜单用，异步）
    func grabWallpaperNow(_ done: @escaping () -> Void = {}) {
        Task { @MainActor in
            defer { done() }
            await WallpaperCapture.invalidate()
            for (i, screen) in NSScreen.screens.enumerated() {
                let ok = await WallpaperCapture.refreshOne(screen: screen)
                NSLog("grab screen[%d] display=%u -> %@", i, screen.displayID, ok ? "OK" : "FAIL")
            }
        }
    }
}

/// N2：没辅助功能时拒绝盖上的那句话（Camo §16.8）
enum CoverRefusal {
    static let message = "先给 LockCurtain 辅助功能权限。要不然盖上以后，键盘鼠标都撤不下来。"
}
