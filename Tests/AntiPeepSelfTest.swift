// AntiPeepSelfTest.swift —— 验证 AntiPeepTypes.swift 与 AntiPeepCoordinator.swift 的状态机与策略
//
// 运行方式：
//   D=$TMPDIR/ap; rm -rf $D && mkdir -p $D
//   cp Tests/AntiPeepSelfTest.swift $D/main.swift
//   xcrun swiftc -o $D/selftest $D/main.swift Sources/AntiPeepTypes.swift Sources/AntiPeepCoordinator.swift
//   $D/selftest

import Foundation

setvbuf(stdout, nil, _IONBF, 0)

var failures = 0
func check(_ cond: Bool, _ name: String) {
    print((cond ? "  OK   " : "  FAIL ") + name)
    if !cond { failures += 1 }
}

// ============================================================================
// MARK: - 确定性虚拟时钟 / 调度器 / Mock Sink / Mock VisionSource
// ============================================================================

@MainActor
final class FakeScheduler: AntiPeepScheduler {
    private struct TaskItem {
        let id: Int
        let fireAt: TimeInterval
        var cancelled: Bool
        let block: @MainActor () -> Void
    }

    private(set) var nowSeconds: TimeInterval = 0
    private var nextID = 0
    private var items: [TaskItem] = []

    var now: Date { Date(timeIntervalSince1970: 1_700_000_000 + nowSeconds) }

    func schedule(after delay: TimeInterval, _ block: @escaping @MainActor () -> Void) -> () -> Void {
        nextID += 1
        let id = nextID
        items.append(TaskItem(id: id, fireAt: nowSeconds + max(0, delay), cancelled: false, block: block))
        return { [weak self] in
            guard let self else { return }
            if let idx = self.items.firstIndex(where: { $0.id == id }) {
                self.items[idx].cancelled = true
            }
        }
    }

    func advance(by delta: TimeInterval) {
        let target = nowSeconds + delta
        while true {
            items.removeAll { $0.cancelled }
            guard let nextIdx = items.indices
                .filter({ items[$0].fireAt <= target + 1e-9 })
                .min(by: { items[$0].fireAt < items[$1].fireAt }) else {
                break
            }
            let item = items.remove(at: nextIdx)
            nowSeconds = max(nowSeconds, item.fireAt)
            item.block()
        }
        nowSeconds = target
    }
}

@MainActor
final class RecordingSink: AntiPeepOverlaySink {
    private(set) var history: [AntiPeepPresentation] = []
    var latest: AntiPeepPresentation { history.last ?? .hidden }

    func applyPeekingPresentation(_ presentation: AntiPeepPresentation, policy: AntiPeepPolicy) {
        history.append(presentation)
    }
}

@MainActor
final class MockVisionSource: VisionGuardSource {
    var state: VisionGuardState = .idle {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((VisionGuardState) -> Void)?
    private(set) var started = false
    func start() { started = true }
    func stop() { started = false }
}

await MainActor.run {
    print("== 1. CurtainMode 权限解耦与优先级策略 ==")
    check(!CurtainMode.peeking.requiresAccessibility, ".peeking 不要求辅助功能权限")
    check(CurtainMode.peeking.canEnter(accessibilityTrusted: false), ".peeking 无辅助功能权限时允许放行")
    check(!CurtainMode.peeking.usesInputFilter, ".peeking 默认不启动输入拦截（允许盲打）")
    check(!CurtainMode.peeking.locksScreenOnSafeHide, ".peeking 撤下时不锁屏")

    check(CurtainMode.away.requiresAccessibility, ".away 要求辅助功能权限")
    check(!CurtainMode.away.canEnter(accessibilityTrusted: false), ".away 无辅助功能权限时拒绝")
    check(CurtainMode.away.canEnter(accessibilityTrusted: true), ".away 有辅助功能权限时放行")
    check(CurtainMode.away.usesInputFilter, ".away 启用输入拦截")
    check(CurtainMode.away.locksScreenOnSafeHide, ".away safeHide 时先锁屏")

    check(CurtainMode.preview.requiresAccessibility, ".preview 要求辅助功能权限")
    check(!CurtainMode.preview.canEnter(accessibilityTrusted: false), ".preview 无辅助功能权限时拒绝")
    check(!CurtainMode.lock.requiresAccessibility, ".lock 不要求辅助功能权限")
    check(CurtainMode.lock.canEnter(accessibilityTrusted: false), ".lock 无辅助功能权限时放行")

    check(CurtainMode.away.canSupersede(.peeking), ".away 可接管 .peeking")
    check(CurtainMode.lock.canSupersede(.peeking), ".lock 可接管 .peeking")
    check(CurtainMode.preview.canSupersede(.peeking), ".preview 可接管 .peeking")
    check(!CurtainMode.peeking.canSupersede(.away), ".peeking 不覆盖 .away")
    check(!CurtainMode.peeking.canSupersede(.lock), ".peeking 不覆盖 .lock")
    check(!CurtainMode.peeking.canSupersede(.preview), ".peeking 不覆盖 .preview")

    print("== 2. 进入防抖与退出防抖 ==")
    do {
        let sched = FakeScheduler()
        let sink = RecordingSink()
        let coord = AntiPeepCoordinator(policy: .default, now: { sched.now }, scheduler: sched)
        coord.overlaySink = sink

        // 短暂疑似 (< 0.25s) 被 ownerClear 取消：不触发模糊
        coord.handleVisionState(.peepingSuspected(strangerCount: 1))
        sched.advance(by: 0.10)
        check(!coord.presentation.isActive, "疑似 100ms 尚未达 250ms 防抖阈值，不模糊")
        coord.handleVisionState(.ownerClear)
        sched.advance(by: 0.30)
        check(!coord.presentation.isActive, "防抖期内恢复安全，不误触发模糊")

        // 持续疑似 >= 0.25s：触发模糊
        coord.handleVisionState(.peepingSuspected(strangerCount: 1))
        sched.advance(by: 0.25)
        check(coord.presentation.isActive && coord.presentation.isBlurred, "持续疑似 250ms 触发模糊")
        check(coord.presentation.blurRadius == 40.0, "目标模糊半径为 40")
        check(coord.phase == .shielding, "阶段变为 shielding")

        // 升级为已确认并带人数和方向：实时更新文案不闪烁
        coord.handleVisionState(.peepingConfirmed(strangerCount: 2, direction: .right))
        check(coord.presentation.statusText == "检测到 2 人注视（右侧）", "多旁人方向文案准确")

        // 短暂 ownerClear (< 1.2s) 后又出现疑似：保持模糊不断开
        coord.handleVisionState(.ownerClear)
        sched.advance(by: 0.80)
        check(coord.presentation.isBlurred, "恢复安全 0.8s 仍在退出防抖窗口内，保持模糊")
        coord.handleVisionState(.peepingSuspected(strangerCount: 1))
        sched.advance(by: 1.00)
        check(coord.presentation.isBlurred, "退出防抖被打断后仍保持模糊")

        // 持续 ownerClear >= 1.2s：平滑退出模糊
        coord.handleVisionState(.ownerClear)
        sched.advance(by: 1.19)
        check(coord.presentation.isBlurred, "1.19s 尚未退出")
        sched.advance(by: 0.02)
        check(!coord.presentation.isActive && !coord.presentation.isBlurred, "持续安全 1.2s 后退出模糊")
        check(coord.phase == .monitoring, "阶段回到 monitoring")
        check(sink.latest == .hidden, "sink 收到隐藏指令")
    }

    print("== 3. 已确认立即遮挡 & ownerAbsent 策略 ==")
    do {
        let sched = FakeScheduler()
        var policy = AntiPeepPolicy.default
        policy.blurOnOwnerAbsentAfter = 5.0
        let coord = AntiPeepCoordinator(policy: policy, now: { sched.now }, scheduler: sched)

        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: .left))
        check(coord.presentation.isBlurred, "peepingConfirmed 默认 0s 立即遮挡")
        check(coord.presentation.statusText == "检测到旁人注视（左侧）", "单旁人左侧文案准确")

        coord.handleVisionState(.ownerClear)
        sched.advance(by: 1.3)
        check(!coord.presentation.isActive, "清空后撤下")

        coord.handleVisionState(.ownerAbsent(duration: 3.0))
        check(!coord.presentation.isActive, "主人离开 3s 未达 5s 阈值不模糊")
        coord.handleVisionState(.ownerAbsent(duration: 5.0))
        check(coord.presentation.isBlurred && coord.presentation.statusText == "主人已离开座位", "主人离开达阈值触发模糊")
    }

    print("== 4. 临时暂停 15 分钟与自动恢复 ==")
    do {
        let sched = FakeScheduler()
        let coord = AntiPeepCoordinator(policy: .default, now: { sched.now }, scheduler: sched)

        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: .behind))
        check(coord.presentation.isBlurred, "暂停前处于模糊态")

        coord.pause()
        check(coord.isPaused && coord.phase == .paused, "pause() 默认进入暂停态")
        check(!coord.presentation.isActive, "暂停后立即撤下模糊")
        check(abs(coord.remainingPauseSeconds - 900) < 0.01, "默认暂停时长为 900 秒（15 分钟）")

        // 暂停期间持续有旁人注视，不得弹出模糊
        coord.handleVisionState(.peepingConfirmed(strangerCount: 2, direction: .right))
        sched.advance(by: 899)
        check(coord.isPaused && !coord.presentation.isActive, "暂停 899 秒时仍保持静默")

        // 满 15 分钟自动恢复，并按当前仍存在的旁人注视立刻重新遮挡
        sched.advance(by: 1)
        check(!coord.isPaused, "满 15 分钟自动结束暂停")
        check(coord.presentation.isBlurred && coord.phase == .shielding, "恢复后检测到仍在注视则自动重新模糊")

        // 再次暂停并手动提前恢复
        coord.pause(for: 300)
        check(coord.isPaused && !coord.presentation.isActive, "二次暂停成功")
        coord.resume()
        check(!coord.isPaused && coord.presentation.isBlurred, "resume() 立即恢复并重估当前状态")
    }

    print("== 5. 按住快捷键临时清晰窥屏钩子 ==")
    do {
        let sched = FakeScheduler()
        let coord = AntiPeepCoordinator(policy: .default, now: { sched.now }, scheduler: sched)

        // 空闲时按住/松开不触发模糊
        coord.setTemporaryClear(true)
        check(!coord.presentation.isActive && coord.phase == .monitoring, "空闲按住清晰键不激活遮挡")
        coord.setTemporaryClear(false)
        check(!coord.presentation.isActive, "空闲松开仍保持隐藏")

        // 空闲时按下（没有松开）不留标记：之后出现旁人仍正常模糊
        coord.setTemporaryClear(true)
        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: nil))
        check(coord.presentation.isBlurred && coord.presentation.blurRadius == 40.0,
              "空闲时按下的清晰键不残留，旁人出现照常模糊")
        coord.handleVisionState(.ownerClear)
        sched.advance(by: 1.3)
        check(!coord.presentation.isActive, "旁人离开后会话结束")

        // 遮挡期间按住清晰键：会话保持 active，模糊归零
        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: nil))
        check(coord.presentation.isBlurred && coord.presentation.blurRadius == 40.0, "进入模糊")
        coord.setTemporaryClear(true)
        check(coord.phase == .temporarilyCleared, "进入 temporarilyCleared 阶段")
        check(coord.presentation.isActive && !coord.presentation.isBlurred && coord.presentation.blurRadius == 0,
              "按住清晰键期间 isActive=true 且 blurRadius=0")
        check(coord.presentation.isTemporarilyCleared, "标记 isTemporarilyCleared=true")

        // 松开后威胁仍在：恢复模糊
        coord.setTemporaryClear(false)
        check(coord.phase == .shielding && coord.presentation.isBlurred && coord.presentation.blurRadius == 40.0,
              "松开后立即恢复重度模糊")

        // 按住清晰键期间旁人离开：防抖到期直接隐藏，后续松开不重新模糊
        coord.setTemporaryClear(true)
        coord.handleVisionState(.ownerClear)
        sched.advance(by: 1.3)
        check(!coord.presentation.isActive && coord.phase == .monitoring, "按住期间旁人离开则自动结束会话")
        coord.setTemporaryClear(false)
        check(!coord.presentation.isActive, "会话结束后松开清晰键不会重新模糊")
    }

    print("== 6. 手动联调（peek-on / peek-off）与 VisionGuardSource 接入 ==")
    do {
        let sched = FakeScheduler()
        let coord = AntiPeepCoordinator(policy: .default, now: { sched.now }, scheduler: sched)
        let source = MockVisionSource()
        coord.attach(source: source)

        coord.pause()
        coord.setManualPeek(true)
        check(!coord.isPaused && coord.manualOverride && coord.presentation.isBlurred,
              "peek-on 自动解除暂停并立即开启模糊")

        coord.setManualPeek(false)
        check(!coord.manualOverride && !coord.presentation.isActive,
              "peek-off 立即关闭模糊（无需等 1.2s 退出防抖）")

        source.state = .peepingConfirmed(strangerCount: 1, direction: .front)
        check(coord.presentation.isBlurred && coord.presentation.statusText == "检测到旁人注视（正前方）",
              "VisionGuardSource 状态推送直接驱动协调器")

        coord.detachSource()
        source.state = .ownerClear
        sched.advance(by: 2.0)
        check(coord.presentation.isBlurred, "detachSource 后不再响应旧源推送")
    }

    print("== 7. 「这是我」：立即撤下，宽限期内不被在途旧帧重新遮挡 ==")
    do {
        let sched = FakeScheduler()
        let coord = AntiPeepCoordinator(policy: .default, now: { sched.now }, scheduler: sched)
        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: .left))
        check(coord.presentation.isActive && coord.presentation.direction == .left, "确认偷看时带上方向")
        check(coord.presentation.offersOwnerConfirm, "视觉触发的遮挡给出「这是我」")
        coord.confirmOwner()
        check(!coord.presentation.isActive, "验证通过后立即撤下")
        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: .left))
        check(!coord.presentation.isActive, "宽限期内的旧威胁帧不重新遮挡")
        coord.handleVisionState(.ownerClear)
        sched.advance(by: 0.5)
        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: .right))
        check(coord.presentation.isActive, "收到安全帧后宽限结束，新的旁人照常遮挡")

        let sched2 = FakeScheduler()
        let coord2 = AntiPeepCoordinator(policy: .default, now: { sched2.now }, scheduler: sched2)
        coord2.confirmOwner()
        coord2.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: nil))
        check(!coord2.presentation.isActive, "宽限期内一直没有安全帧：先不遮")
        sched2.advance(by: 1.1)
        coord2.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: nil))
        check(coord2.presentation.isActive, "宽限 1 秒过后威胁仍在，重新遮挡")

        let coord3 = AntiPeepCoordinator(policy: .default, now: { sched.now }, scheduler: sched)
        coord3.setManualPeek(true)
        check(!coord3.presentation.offersOwnerConfirm, "手动联调触发的遮挡不给「这是我」")
    }

    print("== 8. 反应方式：调暗与只提醒 ==")
    do {
        let sched = FakeScheduler()
        var policy = AntiPeepPolicy.default
        policy.responseStyle = .dim
        let coord = AntiPeepCoordinator(policy: policy, now: { sched.now }, scheduler: sched)
        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: nil))
        check(coord.presentation.isBlurred && coord.presentation.blurRadius == 0 && coord.presentation.style == .dim,
              "调暗：遮挡但不模糊")

        coord.policy.responseStyle = .notify
        coord.handleVisionState(.peepingConfirmed(strangerCount: 2, direction: .right))
        check(coord.presentation.isActive && !coord.presentation.isBlurred && coord.presentation.hintText.isEmpty,
              "只提醒：显示提示条但不挡内容，也不提示 ⌃⌥")
        coord.setTemporaryClear(true)
        check(!coord.temporaryClearHeld, "只提醒时按住 ⌃⌥ 不进入临时看清")
    }

    print("== 9. 主人离开：与防偷窥提示/模糊解耦，满设定时长触发一次，主人回来后重新计 ==")
    do {
        let sched = FakeScheduler()
        var policy = AntiPeepPolicy.default
        policy.awayWhenOwnerLeftAfter = 30
        let coord = AntiPeepCoordinator(policy: policy, now: { sched.now }, scheduler: sched)
        var fired = 0
        coord.onOwnerLeft = { fired += 1 }
        coord.handleVisionState(.ownerAbsent(duration: 10))
        check(fired == 0, "离开 10 秒不触发")
        coord.handleVisionState(.ownerAbsent(duration: 30))
        coord.handleVisionState(.ownerAbsent(duration: 45))
        check(fired == 1, "满 30 秒触发且只触发一次")
        coord.handleVisionState(.ownerClear)
        coord.handleVisionState(.ownerAbsent(duration: 31))
        check(fired == 2, "主人回来过之后再次离开，重新触发")

        // 防偷窥暂停期间：旁人不触发防偷窥模糊，但主人离开自动盖幕布仍照常生效
        coord.pause()
        coord.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: .left))
        check(!coord.presentation.isActive, "防偷窥暂停期间不弹出防偷窥模糊")
        coord.handleVisionState(.ownerClear)
        coord.handleVisionState(.ownerAbsent(duration: 60))
        check(fired == 3, "防偷窥暂停期间主人离开仍照常触发自动盖幕布（解耦）")

        // 防偷窥完全关闭（isEnabled=false）且期间有陌生人经过/坐下：不触发防偷窥提示，仍按时触发自动盖幕布
        let sched2 = FakeScheduler()
        var p2 = AntiPeepPolicy.default
        p2.awayWhenOwnerLeftAfter = 30
        let decoupled = AntiPeepCoordinator(policy: p2, isEnabled: false, now: { sched2.now }, scheduler: sched2)
        var decoupledFired = 0
        decoupled.onOwnerLeft = { decoupledFired += 1 }
        decoupled.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        sched2.advance(by: 1)
        decoupled.handleOwnerPresence(ownerPresent: false, hasThreat: false)
        sched2.advance(by: 10)
        // 陌生人坐到电脑前：视觉引擎会切到 peepingConfirmed，但防偷窥关闭不弹提示，且不中断离开计时
        decoupled.handleVisionState(.peepingConfirmed(strangerCount: 1, direction: .front))
        decoupled.handleOwnerPresence(ownerPresent: false, hasThreat: true)
        check(!decoupled.presentation.isActive, "防偷窥关闭时不弹偷窥模糊/提醒")
        check(decoupledFired == 0, "离开 10s 尚未满 30s 不触发")
        sched2.advance(by: 20)
        decoupled.handleOwnerPresence(ownerPresent: false, hasThreat: true)
        check(decoupledFired == 1, "防偷窥关闭且陌生人在场时，主人离开满 30s 仍触发自动盖幕布")

        let off = AntiPeepCoordinator(policy: .default, now: { sched.now }, scheduler: sched)
        var offFired = false
        off.onOwnerLeft = { offFired = true }
        off.handleVisionState(.ownerAbsent(duration: 600))
        check(!offFired, "默认关闭：离开再久也不触发")
    }

    print("== 10. 主人回来自动撤下离开幕布（与防偷窥解耦） ==")
    do {
        // 10a. 默认关闭：离开后回来绝不自动撤下
        let sched0 = FakeScheduler()
        let coord0 = AntiPeepCoordinator(policy: .default, now: { sched0.now }, scheduler: sched0)
        var returned0 = 0
        coord0.onOwnerReturned = { returned0 += 1 }
        coord0.handleVisionState(.ownerAbsent(duration: 30))
        coord0.setAwayCurtainActive(true)
        coord0.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        sched0.advance(by: 0.5)
        coord0.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        check(returned0 == 0, "默认关闭：主人回来不自动撤下幕布")

        // 10b. 自动离开进入离开模式：立即武装，需满足最少帧数与持续时长才撤下，且只触发一次
        let sched = FakeScheduler()
        var policy = AntiPeepPolicy.default
        policy.liftAwayWhenOwnerReturned = true
        let coord = AntiPeepCoordinator(policy: policy, isEnabled: false, now: { sched.now }, scheduler: sched)
        var returned = 0
        coord.onOwnerReturned = {
            returned += 1
            coord.setAwayCurtainActive(false)
        }
        coord.handleVisionState(.ownerAbsent(duration: 30))
        coord.setAwayCurtainActive(true)
        check(coord.isOwnerReturnArmed, "防偷窥关闭时，离开状态进入离开模式仍立即武装")

        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        check(returned == 0, "仅 1 帧不触发")
        sched.advance(by: 0.2)
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        check(returned == 0, "2 帧但未满 0.45s 时长不触发（过滤快速走过）")
        sched.advance(by: 0.3)
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        check(returned == 1, "防偷窥关闭时，连续干净识别满 2 帧且满 0.45s 后自动撤下幕布")
        check(!coord.isOwnerReturnArmed && !coord.isAwayCurtainActive, "撤下后解除武装")

        // 10c. 主人正坐在屏幕前手动盖上幕布：不立刻撤下；短暂低头 1.5s 不武装；离开满 3s 后才武装
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        coord.setAwayCurtainActive(true)
        check(!coord.isOwnerReturnArmed, "主人在屏幕前盖上幕布时不立即武装")
        sched.advance(by: 0.5)
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        sched.advance(by: 0.5)
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        check(returned == 1, "主人一直坐在屏幕前不会把自己刚盖上的幕布撤掉")

        // 短暂离镜 1.5s 后抬头：不足 3s 不武装
        coord.handleOwnerPresence(ownerPresent: false, hasThreat: false)
        sched.advance(by: 1.5)
        coord.handleOwnerPresence(ownerPresent: false, hasThreat: false)
        check(!coord.isOwnerReturnArmed, "离开 1.5s 未满 3s 宽限不武装")
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        sched.advance(by: 0.6)
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        check(returned == 1 && !coord.isOwnerReturnArmed, "短暂离镜后抬头仍不触发")

        // 真正离开满 3s 后武装，再回来则自动撤下
        coord.handleOwnerPresence(ownerPresent: false, hasThreat: false)
        sched.advance(by: 3.0)
        coord.handleOwnerPresence(ownerPresent: false, hasThreat: false)
        check(coord.isOwnerReturnArmed, "连续离开满 3s 后成功武装")

        // 10d. 回来时身旁有旁人注视/待复核人脸：即使防偷窥关闭也拒绝撤下，等旁人离开后才撤下
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: true)
        sched.advance(by: 0.6)
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: true)
        check(returned == 1, "主人身旁有旁人威胁时拒绝自动撤下幕布")

        // 旁人离开后，主人干净在场满 0.45s 撤下
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        sched.advance(by: 0.5)
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        check(returned == 2, "旁人离开且主人持续干净在场后自动撤下")

        // 10e. 防偷窥开启但暂停 15 分钟期间：归来自动撤幕布不受影响
        coord.setEnabled(true)
        sched.advance(by: 30)
        coord.handleVisionState(.ownerAbsent(duration: 30))
        coord.setAwayCurtainActive(true)
        check(coord.isOwnerReturnArmed, "离开 30s 后再次进入离开模式立即武装")
        coord.pause()
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        sched.advance(by: 0.5)
        coord.handleOwnerPresence(ownerPresent: true, hasThreat: false)
        check(returned == 3, "防偷窥暂停期间主人回来仍可独立自动撤下幕布")
    }
}

if failures == 0 { print("\nAntiPeepSelfTest: 全部通过") } else { print("\nAntiPeepSelfTest: \(failures) 项失败") }
exit(failures == 0 ? 0 : 1)
