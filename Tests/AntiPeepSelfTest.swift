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

    print("== 9. 主人离开：满设定时长触发一次，主人回来后重新计 ==")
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
        coord.pause()
        coord.handleVisionState(.ownerClear)
        coord.handleVisionState(.ownerAbsent(duration: 60))
        check(fired == 2, "暂停期间不触发")

        let off = AntiPeepCoordinator(policy: .default, now: { sched.now }, scheduler: sched)
        var offFired = false
        off.onOwnerLeft = { offFired = true }
        off.handleVisionState(.ownerAbsent(duration: 600))
        check(!offFired, "默认关闭：离开再久也不触发")
    }
}

if failures == 0 { print("\nAntiPeepSelfTest: 全部通过") } else { print("\nAntiPeepSelfTest: \(failures) 项失败") }
exit(failures == 0 ? 0 : 1)
