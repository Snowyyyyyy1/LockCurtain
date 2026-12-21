// AntiPeepCoordinator.swift —— 防偷窥状态协调器（防抖、15 分钟临时暂停、按住 ⌃⌥ 临时看清、「这是我」、离开与归来联动、手动联调）
//
// [INPUT]: 依赖 AntiPeepTypes.swift 中的 VisionGuardState / AntiPeepPolicy / AntiPeepOverlaySink
// [OUTPUT]: 导出 AntiPeepScheduler、MainQueueAntiPeepScheduler、AntiPeepCoordinator
// [POS]: 连接视觉检测引擎（VisionGuardSource）与遮挡层（OverlayController）的纯状态机层，
//        管理旁人模糊防抖、主人离开自动盖幕布、主人回来自动撤幕布，并通过可注入时钟与调度器实现毫秒级确定性单测
// [PROTOCOL]: Update this header on change, then check GEMINI.md

import Foundation

// ============================================================================
// MARK: - 延迟调度抽象（生产走主队列，单测可注入虚拟时钟）
// ============================================================================

@MainActor
protocol AntiPeepScheduler: AnyObject {
    /// 延迟 delay 秒后执行 block，返回一个取消闭包
    func schedule(after delay: TimeInterval, _ block: @escaping @MainActor () -> Void) -> () -> Void
}

@MainActor
final class MainQueueAntiPeepScheduler: AntiPeepScheduler {
    func schedule(after delay: TimeInterval, _ block: @escaping @MainActor () -> Void) -> () -> Void {
        let item = DispatchWorkItem {
            MainActor.assumeIsolated { block() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: item)
        return { item.cancel() }
    }
}

// ============================================================================
// MARK: - 防偷窥协调器
// ============================================================================

@MainActor
final class AntiPeepCoordinator {
    private enum ThreatSignal: Equatable {
        case clear
        case suspected(statusText: String)
        case confirmed(statusText: String, direction: PeepDirection?)
    }

    var policy: AntiPeepPolicy
    weak var overlaySink: AntiPeepOverlaySink?
    var onPhaseChange: ((AntiPeepGuardPhase) -> Void)?
    var onPresentationChange: ((AntiPeepPresentation) -> Void)?
    /// 主人离开镜头满 policy.awayWhenOwnerLeftAfter 秒时调用一次；主人再出现后重新计
    var onOwnerLeft: (() -> Void)?
    /// 离开模式下检测到主人回到镜头前且无旁人注视时调用一次
    var onOwnerReturned: (() -> Void)?

    private let now: () -> Date
    private let scheduler: AntiPeepScheduler
    private weak var visionSource: VisionGuardSource?

    private(set) var isEnabled: Bool
    private(set) var lastVisionState: VisionGuardState = .idle
    private(set) var manualOverride = false
    private(set) var isShielding = false
    private(set) var temporaryClearHeld = false
    private(set) var pausedUntil: Date?
    private(set) var activeStatusText = ""
    /// 遮挡期间最近一次已知的旁人方向（遮挡层据此亮对应屏幕边缘）
    private(set) var activeDirection: PeepDirection?
    /// 「这是我」验证通过的时刻：宽限期内忽略引擎在途的旧威胁状态
    private var ownerConfirmedAt: Date?
    /// 本次离开是否已经触发过 onOwnerLeft
    private var ownerLeftFired = false
    /// 逐帧追踪的主人连续不在场起始时刻（即使期间有旁人经过或坐下，也不中断离开计时）
    private var ownerAbsentSince: Date?
    /// 当前是否盖着离开模式幕布（由上层随 overlay.mode == .away 同步）
    private(set) var isAwayCurtainActive = false
    /// 是否已武装「主人回来自动撤幕布」（需先确认主人已离开镜头）
    private(set) var isOwnerReturnArmed = false
    /// 最近一次真实检测到主人在镜头前的时刻
    private var lastOwnerPresentAt: Date?
    /// 进入离开模式时主人仍在场：记录连续未见主人的起始时刻，满 ownerReturnDepartureGrace 后武装
    private var awayOwnerAbsentSince: Date?
    /// 武装后连续干净检测到主人的起始时刻与帧数
    private var ownerReturnCandidateSince: Date?
    private var ownerReturnConfirmCount = 0

    private var cancelEnterTimer: (() -> Void)?
    private var cancelExitTimer: (() -> Void)?
    private var cancelPauseTimer: (() -> Void)?

    private(set) var phase: AntiPeepGuardPhase = .monitoring {
        didSet {
            if phase != oldValue { onPhaseChange?(phase) }
        }
    }

    private(set) var presentation: AntiPeepPresentation = .hidden {
        didSet {
            if presentation != oldValue {
                overlaySink?.applyPeekingPresentation(presentation, policy: policy)
                onPresentationChange?(presentation)
            }
        }
    }

    init(
        policy: AntiPeepPolicy = .default,
        isEnabled: Bool = true,
        now: @escaping () -> Date = Date.init,
        scheduler: AntiPeepScheduler? = nil
    ) {
        self.policy = policy
        self.isEnabled = isEnabled
        self.now = now
        self.scheduler = scheduler ?? MainQueueAntiPeepScheduler()
        self.phase = isEnabled ? .monitoring : .disabled
    }

    // MARK: - 视觉源接入

    /// 绑定视觉检测引擎；并行视觉分支实现 VisionGuardSource 后调用此方法即可接入
    func attach(source: VisionGuardSource) {
        detachSource()
        visionSource = source
        source.onStateChange = { [weak self] state in
            self?.handleVisionState(state)
        }
        handleVisionState(source.state)
    }

    func detachSource() {
        visionSource?.onStateChange = nil
        visionSource = nil
    }

    /// 便于后台相机队列直接投递视觉状态，自动切回主线程
    nonisolated func ingestVisionState(_ state: VisionGuardState) {
        Task { @MainActor [weak self] in
            self?.handleVisionState(state)
        }
    }

    // MARK: - 开关与暂停

    var isPaused: Bool {
        guard let pausedUntil else { return false }
        return now() < pausedUntil
    }

    var remainingPauseSeconds: TimeInterval {
        guard let pausedUntil else { return 0 }
        return max(0, pausedUntil.timeIntervalSince(now()))
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if !enabled {
            cancelAllDebounceTimers()
            cancelPauseTimer?()
            cancelPauseTimer = nil
            pausedUntil = nil
            manualOverride = false
            disengageShield()
            refreshPhaseAndPresentation()
        } else {
            refreshPhaseAndPresentation()
            evaluateCurrentVisionState()
        }
    }

    /// 临时暂停防偷窥（默认 15 分钟），立即撤下实时模糊并在到期后自动恢复监控
    func pause(for duration: TimeInterval? = nil) {
        let seconds = duration ?? policy.defaultPauseDuration
        guard seconds > 0 else {
            resume()
            return
        }
        cancelAllDebounceTimers()
        cancelPauseTimer?()
        cancelPauseTimer = nil

        let deadline = now().addingTimeInterval(seconds)
        pausedUntil = deadline
        manualOverride = false
        temporaryClearHeld = false
        disengageShield()

        cancelPauseTimer = scheduler.schedule(after: seconds) { [weak self] in
            self?.handlePauseExpired(expectedDeadline: deadline)
        }
        refreshPhaseAndPresentation()
    }

    /// 提前结束暂停并立即按当前视觉状态重新评估
    func resume() {
        cancelPauseTimer?()
        cancelPauseTimer = nil
        pausedUntil = nil
        refreshPhaseAndPresentation()
        evaluateCurrentVisionState()
    }

    // MARK: - 手动联调（ControlServer: peek-on / peek-off）

    /// 手动开启/关闭实时模糊，用于联调或用户手动触发；开启时自动解除暂停
    func setManualPeek(_ active: Bool, statusText: String = "检测到旁人注视（手动）") {
        if active {
            cancelPauseTimer?()
            cancelPauseTimer = nil
            pausedUntil = nil
            cancelAllDebounceTimers()
            manualOverride = true
            engageShield(statusText: statusText)
        } else {
            manualOverride = false
            cancelExitTimer?()
            cancelExitTimer = nil
            if isEnabled && !isPaused {
                switch classify(lastVisionState) {
                case .confirmed(let text, let direction):
                    activeDirection = direction
                    engageShield(statusText: text)
                case .suspected, .clear:
                    disengageShield()
                }
            } else {
                disengageShield()
            }
        }
    }

    // MARK: - 按住快捷键临时清晰窥屏钩子

    /// 主人按住/松开临时清晰窥屏快捷键时调用：
    /// 仅在处于遮挡态时生效，按住期间模糊半径平滑降至 0，松开后若威胁仍在则立即恢复模糊
    func setTemporaryClear(_ holding: Bool) {
        // 不在遮挡态时忽略：否则标记会残留，下次检测到旁人时直接以 0 模糊半径「遮挡」
        // 只提醒方式本来就没挡内容
        let effective = holding && isShielding && policy.responseStyle != .notify
        guard temporaryClearHeld != effective else { return }
        temporaryClearHeld = effective
        refreshPhaseAndPresentation()
    }

    // MARK: - 「这是我」

    /// 主人点「这是我」并验证通过后调用：立即撤下遮挡（含手动联调触发的），
    /// 宽限期内忽略引擎在途的旧威胁状态；引擎那边由调用方把当前人脸改认成主人
    func confirmOwner() {
        cancelAllDebounceTimers()
        manualOverride = false
        ownerConfirmedAt = now()
        disengageShield()
    }

    /// 强制重置全部状态（例如系统锁屏或应用退出前）
    func reset() {
        cancelAllDebounceTimers()
        manualOverride = false
        ownerConfirmedAt = nil
        ownerLeftFired = false
        ownerAbsentSince = nil
        lastOwnerPresentAt = nil
        awayOwnerAbsentSince = nil
        isOwnerReturnArmed = false
        ownerReturnCandidateSince = nil
        ownerReturnConfirmCount = 0
        temporaryClearHeld = false
        lastVisionState = .idle
        disengageShield()
        refreshPhaseAndPresentation()
    }

    // MARK: - 离开幕布与主人归来联动（与防偷窥提示/模糊解耦）

    /// 同步离开模式幕布是否处于盖着的状态：
    /// 若进入离开模式时主人已不在镜头前满 ownerReturnDepartureGrace（如自动离开或远程盖上），立即武装；
    /// 若主人仍在屏幕前（刚手动点「盖上幕布」），等主人离开镜头满宽限期再武装，防止立刻被自己撤掉。
    func setAwayCurtainActive(_ active: Bool) {
        guard isAwayCurtainActive != active else { return }
        isAwayCurtainActive = active
        ownerReturnCandidateSince = nil
        ownerReturnConfirmCount = 0
        guard active else {
            isOwnerReturnArmed = false
            awayOwnerAbsentSince = nil
            return
        }
        let current = now()
        let alreadyAway: Bool
        if let seen = lastOwnerPresentAt {
            alreadyAway = current.timeIntervalSince(seen) >= policy.ownerReturnDepartureGrace
        } else if case .ownerAbsent = lastVisionState {
            alreadyAway = true
        } else {
            alreadyAway = false
        }
        isOwnerReturnArmed = alreadyAway
        awayOwnerAbsentSince = alreadyAway ? nil : (lastOwnerPresentAt == nil ? current : nil)
    }

    /// 消费视觉引擎逐帧输出的主人在场与旁人威胁信号，独立驱动：
    /// 1) 主人离开满 awayWhenOwnerLeftAfter 自动盖上离开幕布（即使防偷窥关闭/暂停、或期间有旁人经过仍照常计时）
    /// 2) 离开模式下主人回到镜头前且无旁人注视时自动撤下离开幕布（与防偷窥开关/暂停解耦）
    func handleOwnerPresence(ownerPresent: Bool, hasThreat: Bool) {
        expirePauseIfNeeded()
        let current = now()
        if ownerPresent {
            lastOwnerPresentAt = current
            ownerAbsentSince = nil
            ownerLeftFired = false
        } else {
            if ownerAbsentSince == nil {
                ownerAbsentSince = current
            }
            if !ownerLeftFired, !isAwayCurtainActive,
               let threshold = policy.awayWhenOwnerLeftAfter,
               let since = ownerAbsentSince,
               current.timeIntervalSince(since) >= threshold {
                ownerLeftFired = true
                onOwnerLeft?()
            }
        }

        guard isAwayCurtainActive else {
            ownerReturnCandidateSince = nil
            ownerReturnConfirmCount = 0
            return
        }

        // 未武装时：必须连续未检测到主人满 ownerReturnDepartureGrace 才武装
        if !isOwnerReturnArmed {
            if ownerPresent {
                awayOwnerAbsentSince = nil
            } else if let since = awayOwnerAbsentSince {
                if current.timeIntervalSince(since) >= policy.ownerReturnDepartureGrace {
                    isOwnerReturnArmed = true
                    awayOwnerAbsentSince = nil
                }
            } else {
                awayOwnerAbsentSince = current
            }
            return
        }

        // 已武装：独立于防偷窥开关与暂停，只要打开自动撤下且主人干净在场（无旁人威胁/待复核）即累计确认
        guard policy.liftAwayWhenOwnerReturned, ownerPresent, !hasThreat else {
            ownerReturnCandidateSince = nil
            ownerReturnConfirmCount = 0
            return
        }

        if ownerReturnCandidateSince == nil {
            ownerReturnCandidateSince = current
        }
        ownerReturnConfirmCount += 1

        let requiredFrames = max(1, policy.ownerReturnConfirmFrames)
        let elapsed = ownerReturnCandidateSince.map { current.timeIntervalSince($0) } ?? 0
        guard ownerReturnConfirmCount >= requiredFrames,
              elapsed >= policy.ownerReturnConfirmDuration else {
            return
        }

        isOwnerReturnArmed = false
        ownerReturnCandidateSince = nil
        ownerReturnConfirmCount = 0
        ownerLeftFired = false
        onOwnerReturned?()
    }

    // MARK: - 视觉状态机核心

    func handleVisionState(_ state: VisionGuardState) {
        lastVisionState = state
        trackOwnerLeft(state)
        evaluateCurrentVisionState()
    }

    private func expirePauseIfNeeded() {
        if let deadline = pausedUntil, now() >= deadline {
            cancelPauseTimer?()
            cancelPauseTimer = nil
            pausedUntil = nil
        }
    }

    /// 离开检测兜底（仅推送 VisionGuardState 而不推逐帧信号时生效）：与防偷窥开关/暂停解耦
    private func trackOwnerLeft(_ state: VisionGuardState) {
        switch state {
        case .ownerClear:
            if ownerAbsentSince == nil {
                ownerLeftFired = false
            }
        case .ownerAbsent(let duration):
            guard !ownerLeftFired, !isAwayCurtainActive,
                  let threshold = policy.awayWhenOwnerLeftAfter, duration >= threshold else { return }
            ownerLeftFired = true
            onOwnerLeft?()
        case .idle, .peepingSuspected, .peepingConfirmed:
            break
        }
    }

    private func evaluateCurrentVisionState() {
        // 过期暂停惰性收口（防止外部时钟快进但调度器尚未触发的边缘情况）
        expirePauseIfNeeded()

        guard !manualOverride else {
            refreshPhaseAndPresentation()
            return
        }

        guard isEnabled, !isPaused else {
            cancelEnterTimer?()
            cancelEnterTimer = nil
            refreshPhaseAndPresentation()
            return
        }

        let signal = classify(lastVisionState)
        if let confirmedAt = ownerConfirmedAt {
            if signal == .clear || now().timeIntervalSince(confirmedAt) >= policy.ownerConfirmGrace {
                ownerConfirmedAt = nil
            } else {
                // 「这是我」之前排队的旧帧，不据此重新遮挡
                refreshPhaseAndPresentation()
                return
            }
        }

        switch signal {
        case .confirmed(let text, let direction):
            cancelExitTimer?()
            cancelExitTimer = nil
            activeDirection = direction
            if isShielding {
                activeStatusText = text
                refreshPhaseAndPresentation()
            } else if policy.confirmedEnterDebounce <= 0 {
                cancelEnterTimer?()
                cancelEnterTimer = nil
                engageShield(statusText: text)
            } else {
                scheduleEnterIfNeeded(delay: policy.confirmedEnterDebounce, fallbackText: text)
            }

        case .suspected(let text):
            cancelExitTimer?()
            cancelExitTimer = nil
            if isShielding {
                if activeStatusText.isEmpty { activeStatusText = text }
                refreshPhaseAndPresentation()
            } else if policy.suspectedEnterDebounce <= 0 {
                cancelEnterTimer?()
                cancelEnterTimer = nil
                engageShield(statusText: text)
            } else {
                scheduleEnterIfNeeded(delay: policy.suspectedEnterDebounce, fallbackText: text)
            }

        case .clear:
            cancelEnterTimer?()
            cancelEnterTimer = nil
            if isShielding {
                if policy.exitDebounce <= 0 {
                    cancelExitTimer?()
                    cancelExitTimer = nil
                    disengageShield()
                } else {
                    scheduleExitIfNeeded(delay: policy.exitDebounce)
                }
            } else {
                refreshPhaseAndPresentation()
            }
        }
    }

    private func scheduleEnterIfNeeded(delay: TimeInterval, fallbackText: String) {
        guard cancelEnterTimer == nil else { return }
        cancelEnterTimer = scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            self.cancelEnterTimer = nil
            guard self.isEnabled, !self.isPaused, !self.manualOverride, !self.isShielding else { return }
            switch self.classify(self.lastVisionState) {
            case .confirmed(let text, let direction):
                self.activeDirection = direction
                self.engageShield(statusText: text)
            case .suspected(let text):
                self.engageShield(statusText: text.isEmpty ? fallbackText : text)
            case .clear:
                break
            }
        }
    }

    private func scheduleExitIfNeeded(delay: TimeInterval) {
        guard cancelExitTimer == nil else { return }
        cancelExitTimer = scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            self.cancelExitTimer = nil
            guard !self.manualOverride, self.isShielding else { return }
            if case .clear = self.classify(self.lastVisionState) {
                self.disengageShield()
            }
        }
    }

    private func handlePauseExpired(expectedDeadline: Date) {
        cancelPauseTimer = nil
        guard pausedUntil == expectedDeadline else { return }
        pausedUntil = nil
        refreshPhaseAndPresentation()
        evaluateCurrentVisionState()
    }

    private func engageShield(statusText: String) {
        isShielding = true
        activeStatusText = statusText
        refreshPhaseAndPresentation()
    }

    private func disengageShield() {
        isShielding = false
        temporaryClearHeld = false
        activeStatusText = ""
        activeDirection = nil
        refreshPhaseAndPresentation()
    }

    private func cancelAllDebounceTimers() {
        cancelEnterTimer?()
        cancelEnterTimer = nil
        cancelExitTimer?()
        cancelExitTimer = nil
    }

    private func refreshPhaseAndPresentation() {
        if !isEnabled && !manualOverride {
            phase = .disabled
        } else if isPaused && !manualOverride {
            phase = .paused
        } else if isShielding {
            phase = temporaryClearHeld ? .temporarilyCleared : .shielding
        } else {
            phase = .monitoring
        }

        if isShielding {
            // 只提醒方式不挡内容，也就没有「临时看清」可言
            let style = policy.responseStyle
            let blurred = !temporaryClearHeld && style != .notify
            presentation = AntiPeepPresentation(
                isActive: true,
                isBlurred: blurred,
                isTemporarilyCleared: temporaryClearHeld,
                blurRadius: blurred && style == .blur ? policy.targetBlurRadius : 0,
                statusText: activeStatusText.isEmpty ? "检测到旁人注视" : activeStatusText,
                hintText: style == .notify ? "" : policy.defaultHintText,
                style: style,
                direction: activeDirection,
                offersOwnerConfirm: !manualOverride
            )
        } else {
            presentation = .hidden
        }
    }

    private func classify(_ state: VisionGuardState) -> ThreatSignal {
        switch state {
        case .idle, .ownerClear:
            return .clear
        case .peepingSuspected(let count):
            return .suspected(statusText: Self.formatPeepStatus(count: count, direction: nil))
        case .peepingConfirmed(let count, let direction):
            return .confirmed(statusText: Self.formatPeepStatus(count: count, direction: direction), direction: direction)
        case .ownerAbsent(let duration):
            if let threshold = policy.blurOnOwnerAbsentAfter, duration >= threshold {
                return .confirmed(statusText: "主人已离开座位", direction: nil)
            }
            return .clear
        }
    }

    static func formatPeepStatus(count: Int, direction: PeepDirection?) -> String {
        let base = count > 1 ? "检测到 \(count) 人注视" : "检测到旁人注视"
        if let direction, direction != .unknown {
            return "\(base)（\(direction.localizedLabel)）"
        }
        return base
    }

    /// 供 ControlServer `status` / `peek-*` 返回的 JSON 字段
    func statusDictionary() -> [String: Any] {
        [
            "enabled": isEnabled,
            "phase": phase.rawValue,
            "active": presentation.isActive,
            "blurred": presentation.isBlurred,
            "temporarilyCleared": presentation.isTemporarilyCleared,
            "manualOverride": manualOverride,
            "paused": isPaused,
            "pauseRemainingSeconds": Int(remainingPauseSeconds.rounded()),
            "statusText": presentation.statusText,
            "awayWhenOwnerLeftSeconds": policy.awayWhenOwnerLeftAfter.map { Int($0.rounded()) } ?? 0,
            "liftAwayWhenOwnerReturned": policy.liftAwayWhenOwnerReturned,
            "ownerReturnArmed": isOwnerReturnArmed,
        ]
    }
}
