// AntiPeepTypes.swift —— 防偷窥视觉信号协议、遮罩模式策略与展示模型
//
// 仅依赖 Foundation / CoreGraphics（纯值类型与协议，不耦合 AppKit / Vision / AVFoundation），
// 作为防偷窥遮挡层（OverlayController / AntiPeepCoordinator）与视觉检测引擎（VisionGuardEngine）的统一契约。

import CoreGraphics
import Foundation

// ============================================================================
// MARK: - 遮罩模式与权限/输入拦截策略
// ============================================================================

/// 遮罩为什么显示：决定权限校验、输入拦截与撤下路径
public enum CurtainMode: String, Equatable, Sendable {
    case lock     // 系统真锁屏了，盖在锁屏上；真人输入 → 直接撤，露出系统锁屏
    case preview  // 看效果 / 测试；真人输入 → 直接撤
    case away     // 离开模式：盖在已解锁的桌面上让 agent 干活；真人输入 → 先锁屏再撤
    case peeking  // 防偷窥实时模糊：不抢焦点、不锁屏、不拦截输入、不强制校验辅助功能权限

    /// 是否必须拥有辅助功能权限才能盖上（.away / .preview 需要 CGEvent tap 撤下；.lock / .peeking 不需要）
    public var requiresAccessibility: Bool {
        switch self {
        case .away, .preview: return true
        case .lock, .peeking: return false
        }
    }

    /// 是否启动 CurtainInputFilter 吞掉真人键鼠输入（.peeking 默认允许主人继续盲打）
    public var usesInputFilter: Bool {
        switch self {
        case .away, .preview, .lock: return true
        case .peeking: return false
        }
    }

    /// safeHide() 时是否必须先锁屏再撤下
    public var locksScreenOnSafeHide: Bool {
        self == .away
    }

    /// 在给定辅助功能授权状态下，是否允许进入该模式
    public func canEnter(accessibilityTrusted: Bool) -> Bool {
        !requiresAccessibility || accessibilityTrusted
    }

    /// 新模式是否可以接管当前模式：
    /// 不透明高优先级遮罩（.away / .lock / .preview）可无缝接管 .peeking；
    /// 已在 .away / .lock / .preview 时，不被 .peeking 降级覆盖。
    public func canSupersede(_ current: CurtainMode?) -> Bool {
        guard let current else { return true }
        return current == .peeking && self != .peeking
    }
}

// ============================================================================
// MARK: - 视觉防偷窥引擎输出信号（blur 与 vision 统一契约）
// ============================================================================

/// 旁人注视的大致方向（用于轻量提示条，便于主人判断来源）
public enum PeepDirection: String, Equatable, Hashable, Sendable, Codable {
    case left
    case right
    case behind
    case front
    case unknown

    public var localizedLabel: String {
        switch self {
        case .left:    return "左侧"
        case .right:   return "右侧"
        case .behind:  return "后方"
        case .front:   return "正前方"
        case .unknown: return "旁侧"
        }
    }

    /// 根据归一化（左上角原点）的陌生人框与主人框粗略推断旁人方位
    /// 前置摄像头未镜像原图中，画面右侧 (midX > 0.5) 对应人眼物理左侧，画面左侧对应物理右侧
    public static func infer(threatBoxes: [CGRect], ownerBox: CGRect?) -> PeepDirection? {
        guard let primary = threatBoxes.max(by: { $0.width < $1.width }) else { return nil }
        let refX = ownerBox?.midX ?? 0.5
        let dx = primary.midX - refX
        if dx > 0.12 { return .left }
        if dx < -0.12 { return .right }
        return .behind
    }
}

/// 发现旁人时屏幕怎么反应（设置里可选）
public enum AntiPeepResponseStyle: String, CaseIterable, Equatable, Sendable {
    /// 整屏重度模糊：最安全，默认
    case blur
    /// 整屏压暗：像 Windows 旁观者检测，自己凑近仍能看清，旁人难以辨认
    case dim
    /// 只在顶部提示并在旁人方向的屏幕边缘亮光，不挡内容
    case notify

    public var localizedLabel: String {
        switch self {
        case .blur:   return "模糊屏幕"
        case .dim:    return "调暗屏幕"
        case .notify: return "只提醒"
        }
    }
}

/// 视觉检测引擎向上层输出的标准化状态
public enum VisionGuardState: Equatable, Sendable {
    /// 未运行或尚未完成初始化
    case idle
    /// 仅检测到主人，环境安全
    case ownerClear
    /// 疑似出现旁人视线（尚未达到强确认阈值，用于进入防抖）
    case peepingSuspected(strangerCount: Int)
    /// 已确认旁人看屏
    case peepingConfirmed(strangerCount: Int, direction: PeepDirection?)
    /// 主人离开镜头视野持续时长（秒）
    case ownerAbsent(duration: TimeInterval)

    /// 供日志、CLI 与状态 JSON 使用的稳定状态名
    public var stateName: String {
        switch self {
        case .idle:             return "idle"
        case .ownerClear:       return "ownerClear"
        case .peepingSuspected: return "peepingSuspected"
        case .peepingConfirmed: return "peepingConfirmed"
        case .ownerAbsent:      return "ownerAbsent"
        }
    }

    public var isPeepingSuspected: Bool {
        if case .peepingSuspected = self { return true }
        return false
    }

    public var isPeepingConfirmed: Bool {
        if case .peepingConfirmed = self { return true }
        return false
    }

    public var isOwnerAbsent: Bool {
        if case .ownerAbsent = self { return true }
        return false
    }

    public var strangerCount: Int {
        switch self {
        case .peepingSuspected(let count): return count
        case .peepingConfirmed(let count, _): return count
        case .idle, .ownerClear, .ownerAbsent: return 0
        }
    }
}

/// 视觉检测引擎的抽象接口：VisionGuardAdapter 实现此协议直连 AntiPeepCoordinator
@MainActor
public protocol VisionGuardSource: AnyObject {
    var state: VisionGuardState { get }
    var onStateChange: ((VisionGuardState) -> Void)? { get set }
    func start()
    func stop()
}

// ============================================================================
// MARK: - 协调策略与展示输出
// ============================================================================

/// 防偷窥防抖、暂停与模糊动画参数
public struct AntiPeepPolicy: Equatable, Sendable {
    /// 疑似注视持续多久才触发模糊，过滤单帧误报（秒）
    public var suspectedEnterDebounce: TimeInterval = 0.25
    /// 已确认注视的进入延迟，默认 0 表示立即遮挡（秒）
    public var confirmedEnterDebounce: TimeInterval = 0.0
    /// 恢复安全后持续多久才淡出模糊，避免频繁闪烁（秒）
    public var exitDebounce: TimeInterval = 1.2
    /// 临时暂停的默认时长（秒，默认 15 分钟）
    public var defaultPauseDuration: TimeInterval = 15 * 60
    /// 主人离开超过该时长是否自动模糊；nil 表示不在离开时自动模糊
    public var blurOnOwnerAbsentAfter: TimeInterval? = nil
    /// 重度模糊目标半径（对应 CABackdropLayer gaussianBlur inputRadius）
    public var targetBlurRadius: Double = 40.0
    /// 快速淡入时长（120–180ms）
    public var fadeInDuration: TimeInterval = 0.15
    /// 平滑淡出时长（250–350ms）
    public var fadeOutDuration: TimeInterval = 0.30
    /// 按住快捷键临时清晰窥屏时的过渡时长
    public var clearPeekFadeDuration: TimeInterval = 0.12
    /// 顶部提示条右侧的轻量操作提示文案（按键与 PeekingWindowPool.clearModifiers 一致）
    public var defaultHintText: String = "按住 ⌃⌥ 临时查看"
    /// 发现旁人时的反应方式
    public var responseStyle: AntiPeepResponseStyle = .blur
    /// 调暗方式的黑色遮罩不透明度
    public var dimOpacity: Float = 0.85
    /// 主人离开镜头多久后进入离开模式；nil 表示不自动进入
    public var awayWhenOwnerLeftAfter: TimeInterval? = nil
    /// 离开模式下检测到主人回来且无旁人注视时，是否自动撤下幕布（默认关）
    public var liftAwayWhenOwnerReturned: Bool = false
    /// 手动在屏幕前盖上离开幕布后，需连续未见主人多久才武装「回来自动撤下」（避免刚盖上就被自己撤掉）
    public var ownerReturnDepartureGrace: TimeInterval = 3.0
    /// 触发「主人回来自动撤下」所需的最少连续确认帧数（防单帧误判）
    public var ownerReturnConfirmFrames: Int = 2
    /// 触发「主人回来自动撤下」所需的最短持续确认时长（过滤快速走过镜头）
    public var ownerReturnConfirmDuration: TimeInterval = 0.45
    /// 「这是我」验证通过后，忽略引擎在途旧状态的时长（秒）
    public var ownerConfirmGrace: TimeInterval = 1.0

    public init() {}

    public static let `default` = AntiPeepPolicy()
}

/// 协调器对外可观测的运行阶段
public enum AntiPeepGuardPhase: String, Equatable, Sendable {
    case disabled
    case monitoring
    case paused
    case shielding
    case temporarilyCleared
}

/// 协调器输出给遮挡层的纯状态快照
public struct AntiPeepPresentation: Equatable, Sendable {
    /// 是否处于防偷窥遮挡会话中（含临时清晰窥屏期间）
    public let isActive: Bool
    /// 当前是否需要渲染模糊（false 且 isActive == true 表示主人按住了临时清晰窥屏键）
    public let isBlurred: Bool
    /// 主人是否正在按住临时清晰窥屏快捷键
    public let isTemporarilyCleared: Bool
    /// 目标模糊半径（0 表示清晰）
    public let blurRadius: Double
    /// 轻量提示条主状态文案
    public let statusText: String
    /// 轻量提示条快捷键/操作提示文案
    public let hintText: String
    /// 反应方式：决定遮挡层画模糊、压暗还是只提醒
    public let style: AntiPeepResponseStyle
    /// 旁人方向：遮挡层在对应屏幕边缘亮光；nil 表示不知道方向
    public let direction: PeepDirection?
    /// 是否给出「这是我」按钮（手动联调触发的遮挡没有可纠正的人脸，不给）
    public let offersOwnerConfirm: Bool

    public init(
        isActive: Bool,
        isBlurred: Bool,
        isTemporarilyCleared: Bool,
        blurRadius: Double,
        statusText: String,
        hintText: String,
        style: AntiPeepResponseStyle = .blur,
        direction: PeepDirection? = nil,
        offersOwnerConfirm: Bool = false
    ) {
        self.isActive = isActive
        self.isBlurred = isBlurred
        self.isTemporarilyCleared = isTemporarilyCleared
        self.blurRadius = blurRadius
        self.statusText = statusText
        self.hintText = hintText
        self.style = style
        self.direction = direction
        self.offersOwnerConfirm = offersOwnerConfirm
    }

    public static let hidden = AntiPeepPresentation(
        isActive: false,
        isBlurred: false,
        isTemporarilyCleared: false,
        blurRadius: 0,
        statusText: "",
        hintText: ""
    )
}

/// 遮挡层接收防偷窥渲染指令的抽象接口（由 OverlayController 实现）
@MainActor
public protocol AntiPeepOverlaySink: AnyObject {
    func applyPeekingPresentation(_ presentation: AntiPeepPresentation, policy: AntiPeepPolicy)
}
