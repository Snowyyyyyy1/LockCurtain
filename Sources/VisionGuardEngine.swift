// VisionGuardEngine.swift —— 端侧 2D 人脸识别与视觉防偷窥核心引擎
//
// [INPUT]: 依赖 AVFoundation、CoreGraphics、CoreImage（仅调试存图）、CoreVideo、FaceAligner、FaceEmbedder、OwnerProfileStore、AntiPeepTypes
// [OUTPUT]: 导出 VisionGuardConfig、FaceDisposition、TrackedFaceReport、VisionFrameDiagnostics、
//           FaceIoUTracker、PeepingFilter、VisionGuardStateMachine、AdaptiveFrameThrottler、VisionGuardEngine
// [POS]: 防偷窥视觉管线核心；整合低功耗采样、IoU 追踪、防误报过滤、快遮慢放滞回状态机及每帧调试诊断输出；
//        主人验证后点「这是我」时把画面里的人脸改认成主人，并按放宽门槛学习这次纠正
// [PROTOCOL]: Update this header on change, then check GEMINI.md

import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

// ==============================================================================
// MARK: - 引擎配置（对外状态 VisionGuardState 统一定义于 Sources/AntiPeepTypes.swift）
// ==============================================================================

/// 引擎可调参数（默认值经桌面常见视距 50–120 cm 标定）
public struct VisionGuardConfig: Sendable, Equatable {
    /// 主人余弦相似度判定阈值（InsightFace w600k_mbf 推荐 0.40–0.45）
    public var ownerMatchThreshold: Float = 0.42
    /// 最小有效人脸宽度占比（过滤远处路人，默认 6%）
    public var minFaceWidthRatio: Double = 0.06
    /// 陌生人最大看屏偏航角绝对值（弧度，约 40°；超过视为侧头路过）
    public var maxPeepingYawRadians: Double = 0.70
    /// 陌生人最大看屏俯仰角绝对值（弧度，约 31.5°；超过视为低头看手机/抬头）
    public var maxPeepingPitchRadians: Double = 0.55
    /// 静态背景脸判定帧数阈值（海报/照片连续不动 N 帧后标为静态背景）
    public var staticBackgroundFrameThreshold: Int = 8
    /// 静态背景脸中心点归一化位移容差
    public var staticCenterTolerance: Double = 0.008
    /// 静态背景脸宽高归一化变化容差
    public var staticSizeTolerance: Double = 0.008
    /// 静态背景脸特征相似度下限（若有历史特征）
    public var staticEmbeddingSimilarityThreshold: Float = 0.96
    /// 平稳态帧间隔（0.40s = 2.5 FPS，落在 2–3 FPS 节能区间）
    public var idleFrameInterval: TimeInterval = 0.40
    /// 活跃态帧间隔（0.11s ≈ 9.1 FPS，落在 8–10 FPS 快速响应区间）
    public var activeFrameInterval: TimeInterval = 0.11
    /// 连续追踪同一主人框时的特征复验间隔（默认 4.0s，落在 3–5s 省电区间）
    public var ownerReverifyInterval: TimeInterval = 4.0
    /// IoU 追踪器关联阈值
    public var trackerIoUThreshold: Double = 0.35
    /// IoU 追踪器允许短暂漏检帧数
    public var trackerMaxMissedFrames: Int = 2
    /// 快遮确认：最少连续威胁帧数（>= 2 帧）
    public var peepingConfirmFrames: Int = 2
    /// 快遮确认：最短连续威胁时长（默认 0.45s，落在 0.4–0.6s 区间）
    public var peepingConfirmDuration: TimeInterval = 0.45
    /// 慢放恢复：威胁完全消失后保持遮罩时长（默认 1.8s，落在 1.5–2.0s 区间）
    public var clearHoldDuration: TimeInterval = 1.8
    /// 低于该画质（Vision faceCaptureQuality）的帧比对失败时不下陌生人结论，下一帧重验。
    /// 实测：摄像头刚启动的首帧 q≈0.08–0.10、主人分数 0.17–0.30；曝光稳定后 q≈0.58、分数 0.90+
    public var minStrangerVerdictQuality: Float = 0.30
    /// 同一张脸持续低画质超过该时长仍按陌生人处理，避免暗光下真正的旁人一直被放过
    public var lowQualityStrangerGrace: TimeInterval = 1.0
    /// 判成陌生人需要连续比对失败的次数：单帧失手（挡脸、模糊、转头）只触发下一帧复核
    public var strangerConfirmVerifications: Int = 2
    /// 轨迹特征池里新样本的权重（按画质再加权的滑动平均）。多帧平均能抵消单帧噪声
    public var embeddingPoolNewWeight: Float = 0.5
    /// 主人离开超时时长（默认 5.0s）
    public var ownerAbsentTimeout: TimeInterval = 5.0
    /// 认出主人时自动学习外观变化（像 Face ID）；nil 关闭学习
    public var learningPolicy: FaceLearningPolicy? = FaceLearningPolicy()
    /// 主人档案模型标识（为空表示接受全部已录入模板）
    public var modelIdentifier: String? = "w600k_mbf_v1"

    public init() {}
}

// ==============================================================================
// MARK: - 诊断报告模型
// ==============================================================================

/// 单张被追踪人脸的处置结论
public enum FaceDisposition: String, Sendable, Equatable {
    case owner
    case peepingThreat
    case ignoredTooSmall
    case ignoredHeadPose
    case ignoredStaticBackground
    case unalignedSkipped
    /// 比对没通过但证据还不够（画质低，或只失败了一次）：暂不下陌生人结论，下一帧复核
    case verifying

    /// 是否被判定为正在看屏的偷窥威胁
    public var isThreat: Bool {
        self == .peepingThreat
    }

    /// 调试叠加框使用的身份标签
    public var identityLabel: String {
        switch self {
        case .owner:
            return "主人"
        case .peepingThreat:
            return "陌生人"
        case .ignoredTooSmall, .ignoredHeadPose, .ignoredStaticBackground, .unalignedSkipped:
            return "忽略"
        case .verifying:
            return "待验证"
        }
    }

    /// 非威胁非主人时的过滤原因（供调试小窗标注灰框原因）
    public var filterReason: String? {
        switch self {
        case .owner, .peepingThreat:
            return nil
        case .ignoredTooSmall:
            return "过小/远景"
        case .ignoredHeadPose:
            return "侧头/未看屏"
        case .ignoredStaticBackground:
            return "静态背景"
        case .unalignedSkipped:
            return "对齐跳过"
        case .verifying:
            return "复核中"
        }
    }
}

/// 单张人脸的帧级追踪与识别诊断
public struct TrackedFaceReport: Sendable, Equatable {
    public let trackID: Int
    public let boundingBox: CGRect
    public let widthRatio: Double
    /// nil 表示本帧沿用缓存身份，没有做质量分析
    public let captureQuality: Float?
    public let yaw: Double?
    public let pitch: Double?
    public let roll: Double?
    public let ownerScore: Float?
    public let usedCachedIdentity: Bool
    public let staticFrameStreak: Int
    public let disposition: FaceDisposition

    public var identityLabel: String { disposition.identityLabel }
    public var isThreat: Bool { disposition.isThreat }
    public var filterReason: String? { disposition.filterReason }

    public init(
        trackID: Int,
        boundingBox: CGRect,
        widthRatio: Double,
        captureQuality: Float?,
        yaw: Double?,
        pitch: Double?,
        roll: Double?,
        ownerScore: Float?,
        usedCachedIdentity: Bool,
        staticFrameStreak: Int,
        disposition: FaceDisposition
    ) {
        self.trackID = trackID
        self.boundingBox = boundingBox
        self.widthRatio = widthRatio
        self.captureQuality = captureQuality
        self.yaw = yaw
        self.pitch = pitch
        self.roll = roll
        self.ownerScore = ownerScore
        self.usedCachedIdentity = usedCachedIdentity
        self.staticFrameStreak = staticFrameStreak
        self.disposition = disposition
    }
}

/// 单帧完整视觉诊断（供 CLI `--watch`、单测和主程序状态栏调试面板消费）
public struct VisionFrameDiagnostics: Sendable, Equatable {
    public let timestamp: TimeInterval
    public let state: VisionGuardState
    public let faces: [TrackedFaceReport]
    public let ownerPresent: Bool
    public let bestOwnerScore: Float?
    public let activeThreatCount: Int
    public let inferenceCount: Int
    public let processingMilliseconds: Double
    public let targetFPS: Double
    public let measuredFPS: Double

    public init(
        timestamp: TimeInterval,
        state: VisionGuardState,
        faces: [TrackedFaceReport],
        ownerPresent: Bool,
        bestOwnerScore: Float?,
        activeThreatCount: Int,
        inferenceCount: Int,
        processingMilliseconds: Double,
        targetFPS: Double,
        measuredFPS: Double = 0
    ) {
        self.timestamp = timestamp
        self.state = state
        self.faces = faces
        self.ownerPresent = ownerPresent
        self.bestOwnerScore = bestOwnerScore
        self.activeThreatCount = activeThreatCount
        self.inferenceCount = inferenceCount
        self.processingMilliseconds = processingMilliseconds
        self.targetFPS = targetFPS
        self.measuredFPS = measuredFPS
    }
}

// ==============================================================================
// MARK: - 轻量多目标 IoU 追踪器（带主人身份缓存与静态背景连续计数）
// ==============================================================================

/// 单个被追踪人脸的内部状态
public struct FaceTrack: Sendable, Equatable {
    public let id: Int
    public var boundingBox: CGRect
    public var lastSeenAt: TimeInterval
    /// 轨迹建立时刻（低画质宽限期从这里起算）
    public let firstSeenAt: TimeInterval
    public var missedFrames: Int
    /// 缓存的身份判定（nil 表示尚未完成首次 Embedding 校验）
    public var isOwner: Bool?
    public var lastOwnerScore: Float?
    public var lastVerifiedAt: TimeInterval?
    public var lastEmbedding: [Float]?
    /// 位置与尺寸几乎不变的连续帧计数（用于过滤海报/背景静态人脸）
    public var staticFrameStreak: Int
    /// 本轮静止的起点框：和它比累计位移，缓慢挪动的人不会被逐帧比较漏掉
    public var stillAnchor: CGRect
    /// 出现后明显动过：人是走进画面或会动的，海报从出现起就没动过。动过的脸永远不算静态背景
    public var hasMoved: Bool
    /// 按画质加权的近期特征平均（已 L2 归一化）与样本数
    public var pooledEmbedding: [Float]?
    public var pooledCount: Int
    /// 连续比对失败次数；> 0 时下一帧必须复核
    public var consecutiveMisses: Int
    /// 主人验证身份后点了「这是我」：这条轨迹离开画面前一直算主人，不再比对
    public var confirmedByUser: Bool
    /// 最近一次比对时的画质与头姿（「这是我」时据此判断能不能学习）
    public var lastQuality: Float?
    public var lastYaw: Double?
    public var lastPitch: Double?

    public init(id: Int, boundingBox: CGRect, timestamp: TimeInterval) {
        self.id = id
        self.boundingBox = boundingBox
        self.lastSeenAt = timestamp
        self.firstSeenAt = timestamp
        self.missedFrames = 0
        self.isOwner = nil
        self.lastOwnerScore = nil
        self.lastVerifiedAt = nil
        self.lastEmbedding = nil
        self.staticFrameStreak = 0
        self.stillAnchor = boundingBox
        self.hasMoved = false
        self.pooledEmbedding = nil
        self.pooledCount = 0
        self.consecutiveMisses = 0
        self.confirmedByUser = false
        self.lastQuality = nil
        self.lastYaw = nil
        self.lastPitch = nil
    }

    /// 判断本帧是否必须调用 CoreML 提取 Embedding
    public func needsEmbedding(at now: TimeInterval, ownerReverifyInterval: TimeInterval) -> Bool {
        if confirmedByUser { return false }
        guard let isOwner, let lastVerifiedAt, consecutiveMisses == 0 else {
            return true
        }
        if isOwner {
            // 连续跟踪同一主人框时缓存身份，每 3–5 秒复验一次以大幅降低 ANE 负载
            return (now - lastVerifiedAt) >= ownerReverifyInterval
        }
        // 非主人（陌生人）在尚未判定为静态背景前按较高频率复验，防止主人转头误判成陌生人后无法快速纠正
        return (now - lastVerifiedAt) >= min(1.0, ownerReverifyInterval * 0.25)
    }
}

/// 轻量贪心 IoU 多目标追踪器
public final class FaceIoUTracker {
    public let iouThreshold: Double
    public let maxMissedFrames: Int
    public let staticCenterTolerance: Double
    public let staticSizeTolerance: Double

    private var nextID = 1
    public private(set) var tracks: [FaceTrack] = []

    public init(
        iouThreshold: Double = 0.35,
        maxMissedFrames: Int = 2,
        staticCenterTolerance: Double = 0.008,
        staticSizeTolerance: Double = 0.008
    ) {
        self.iouThreshold = iouThreshold
        self.maxMissedFrames = maxMissedFrames
        self.staticCenterTolerance = staticCenterTolerance
        self.staticSizeTolerance = staticSizeTolerance
    }

    /// 将本帧检测框与现有轨迹按最大 IoU 贪心匹配，返回每个检测框对应的 (trackIndex, isNewTrack)
    public func update(
        boxes: [CGRect],
        at timestamp: TimeInterval
    ) -> [(trackID: Int, isNew: Bool)] {
        var matchedTrackIndices = Set<Int>()
        var assignments = [(trackID: Int, isNew: Bool)](repeating: (0, true), count: boxes.count)

        // 构建所有超过阈值的候选对并按 IoU 降序贪心匹配
        var candidates: [(boxIndex: Int, trackIndex: Int, iou: Double)] = []
        for (bi, box) in boxes.enumerated() {
            for (ti, track) in tracks.enumerated() {
                let iou = FaceAligner.rectIoU(box, track.boundingBox)
                if iou >= iouThreshold {
                    candidates.append((bi, ti, iou))
                }
            }
        }
        candidates.sort { $0.iou > $1.iou }

        var matchedBoxes = Set<Int>()
        for candidate in candidates {
            if matchedBoxes.contains(candidate.boxIndex) || matchedTrackIndices.contains(candidate.trackIndex) {
                continue
            }
            matchedBoxes.insert(candidate.boxIndex)
            matchedTrackIndices.insert(candidate.trackIndex)

            let ti = candidate.trackIndex
            let newBox = boxes[candidate.boxIndex]
            let anchor = tracks[ti].stillAnchor
            if Self.isBoxNearlyStill(anchor, newBox,
                                     centerTolerance: staticCenterTolerance, sizeTolerance: staticSizeTolerance) {
                tracks[ti].staticFrameStreak = tracks[ti].hasMoved ? 0 : tracks[ti].staticFrameStreak + 1
            } else {
                // 只超出一点点按检测框抖动处理，仅重新起算；明显位移才永久标记「动过」，
                // 避免海报因为框抖了一下就一直被当成旁人
                let factor = Self.movedToleranceFactor
                if !Self.isBoxNearlyStill(anchor, newBox,
                                          centerTolerance: staticCenterTolerance * factor,
                                          sizeTolerance: staticSizeTolerance * factor) {
                    tracks[ti].hasMoved = true
                }
                tracks[ti].stillAnchor = newBox
                tracks[ti].staticFrameStreak = 0
            }

            tracks[ti].boundingBox = newBox
            tracks[ti].lastSeenAt = timestamp
            tracks[ti].missedFrames = 0

            assignments[candidate.boxIndex] = (tracks[candidate.trackIndex].id, false)
        }

        // 未匹配的旧轨迹累加 missedFrames，超限清理
        for ti in tracks.indices where !matchedTrackIndices.contains(ti) {
            tracks[ti].missedFrames += 1
        }
        tracks.removeAll { $0.missedFrames > maxMissedFrames }

        // 为未匹配的新检测框创建新轨迹
        for (bi, box) in boxes.enumerated() where !matchedBoxes.contains(bi) {
            let newTrack = FaceTrack(id: nextID, boundingBox: box, timestamp: timestamp)
            nextID += 1
            tracks.append(newTrack)
            assignments[bi] = (newTrack.id, true)
        }

        return assignments
    }

    public func track(id: Int) -> FaceTrack? {
        tracks.first { $0.id == id }
    }

    /// 写回某条轨迹的最新特征验证结果
    public func recordVerification(
        trackID: Int,
        isOwner: Bool,
        score: Float,
        embedding: [Float],
        staticEmbeddingSimilarityThreshold: Float,
        at timestamp: TimeInterval
    ) {
        guard let idx = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        if let prevEmbedding = tracks[idx].lastEmbedding {
            let selfSim = FaceEmbedder.cosineSimilarity(prevEmbedding, embedding)
            if selfSim < staticEmbeddingSimilarityThreshold {
                // 画面纹理显著变化（表情/转头），清零静态背景计数
                tracks[idx].staticFrameStreak = 0
            }
        }
        tracks[idx].isOwner = isOwner
        tracks[idx].consecutiveMisses = 0
        tracks[idx].lastOwnerScore = score
        tracks[idx].lastEmbedding = embedding
        tracks[idx].lastVerifiedAt = timestamp
    }

    /// 把本帧特征并入轨迹特征池，返回池化后的向量与样本数
    public func pool(trackID: Int, embedding: [Float], weight: Float, newWeight: Float) -> (vector: [Float], count: Int)? {
        guard let idx = tracks.firstIndex(where: { $0.id == trackID }),
              let sample = FaceEmbedder.l2Normalize(embedding) else { return nil }
        let pooled: [Float]
        if let old = tracks[idx].pooledEmbedding {
            // 画质低的帧权重小：w = newWeight × 画质，限制在 [0.1, newWeight]
            let w = min(newWeight, max(0.1, newWeight * weight))
            pooled = FaceEmbedder.l2Normalize(zip(old, sample).map { (1 - w) * $0 + w * $1 }) ?? sample
        } else {
            pooled = sample
        }
        tracks[idx].pooledEmbedding = pooled
        tracks[idx].pooledCount += 1
        return (pooled, tracks[idx].pooledCount)
    }

    /// 记下本次比对时的画质与头姿
    public func notePose(trackID: Int, quality: Float?, yaw: Double?, pitch: Double?) {
        guard let idx = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        tracks[idx].lastQuality = quality
        tracks[idx].lastYaw = yaw
        tracks[idx].lastPitch = pitch
    }

    /// 把当前所有没认成主人的轨迹改认成主人（主人验证后点了「这是我」），返回被改认的轨迹
    @discardableResult
    public func confirmNonOwnersAsOwner() -> [FaceTrack] {
        var changed: [FaceTrack] = []
        for idx in tracks.indices where tracks[idx].isOwner != true {
            tracks[idx].isOwner = true
            tracks[idx].confirmedByUser = true
            tracks[idx].consecutiveMisses = 0
            changed.append(tracks[idx])
        }
        return changed
    }

    /// 记一次比对失败，返回连续失败次数
    @discardableResult
    public func registerMiss(trackID: Int) -> Int {
        guard let idx = tracks.firstIndex(where: { $0.id == trackID }) else { return 0 }
        tracks[idx].consecutiveMisses += 1
        return tracks[idx].consecutiveMisses
    }

    public func reset() {
        tracks.removeAll()
        nextID = 1
    }

    /// 位移超过静止容差的这个倍数，才算真的动过（而不是检测框抖动）
    public static let movedToleranceFactor = 3.0

    public static func isBoxNearlyStill(
        _ a: CGRect,
        _ b: CGRect,
        centerTolerance: Double,
        sizeTolerance: Double
    ) -> Bool {
        let dx = abs(Double(a.midX - b.midX))
        let dy = abs(Double(a.midY - b.midY))
        let dw = abs(Double(a.width - b.width))
        let dh = abs(Double(a.height - b.height))
        return dx <= centerTolerance && dy <= centerTolerance && dw <= sizeTolerance && dh <= sizeTolerance
    }
}

// ==============================================================================
// MARK: - 防误报过滤器（最小尺寸 / 头姿粗筛 / 静态背景脸）
// ==============================================================================

public enum PeepingFilter {
    /// 判断人脸是否通过最小宽度占比门槛（过滤远处路人）
    public static func passesMinimumSize(
        widthRatio: Double,
        config: VisionGuardConfig
    ) -> Bool {
        widthRatio >= config.minFaceWidthRatio
    }

    /// 判断非主人人脸的头姿是否像是在看屏幕（过滤明显侧头/低头看手机的旁人）
    public static func isLookingTowardScreen(
        yaw: Double?,
        pitch: Double?,
        config: VisionGuardConfig
    ) -> Bool {
        if let yaw, abs(yaw) > config.maxPeepingYawRadians {
            return false
        }
        if let pitch, abs(pitch) > config.maxPeepingPitchRadians {
            return false
        }
        return true
    }

    /// 判断非主人轨迹是否属于静态背景脸（海报、照片、摆件）
    public static func isStaticBackgroundFace(
        staticFrameStreak: Int,
        config: VisionGuardConfig
    ) -> Bool {
        staticFrameStreak >= config.staticBackgroundFrameThreshold
    }

    /// 综合判定单张非主人人脸的处置结果
    public static func classifyNonOwner(
        widthRatio: Double,
        yaw: Double?,
        pitch: Double?,
        staticFrameStreak: Int,
        config: VisionGuardConfig
    ) -> FaceDisposition {
        if !passesMinimumSize(widthRatio: widthRatio, config: config) {
            return .ignoredTooSmall
        }
        if isStaticBackgroundFace(staticFrameStreak: staticFrameStreak, config: config) {
            return .ignoredStaticBackground
        }
        if !isLookingTowardScreen(yaw: yaw, pitch: pitch, config: config) {
            return .ignoredHeadPose
        }
        return .peepingThreat
    }
}

// ==============================================================================
// MARK: - 快遮慢放滞回状态机
// ==============================================================================

/// 单帧摘要观测（输入给状态机的纯数据契约）
public struct GuardFrameObservation: Sendable, Equatable {
    public let ownerPresent: Bool
    public let activeThreatCount: Int
    public let threatDirection: PeepDirection?

    public init(
        ownerPresent: Bool,
        activeThreatCount: Int,
        threatDirection: PeepDirection? = nil
    ) {
        self.ownerPresent = ownerPresent
        self.activeThreatCount = activeThreatCount
        self.threatDirection = threatDirection
    }
}

/// 纯确定性快遮慢放状态机（可在单元测试中用虚拟时间戳做全路径验证）
public final class VisionGuardStateMachine {
    public var config: VisionGuardConfig
    public private(set) var state: VisionGuardState = .idle

    private var consecutiveThreatFrames = 0
    private var threatStartedAt: TimeInterval?
    private var threatClearedAt: TimeInterval?
    private var lastOwnerSeenAt: TimeInterval?
    private var lastConfirmedCount = 1
    private var lastConfirmedDirection: PeepDirection?

    public init(config: VisionGuardConfig = VisionGuardConfig()) {
        self.config = config
    }

    /// 启动状态机（进入初始监控态）
    public func activate(at now: TimeInterval) {
        state = .ownerClear
        consecutiveThreatFrames = 0
        threatStartedAt = nil
        threatClearedAt = nil
        lastOwnerSeenAt = now
        lastConfirmedCount = 1
        lastConfirmedDirection = nil
    }

    /// 停止状态机并回到 idle
    public func deactivate() {
        state = .idle
        consecutiveThreatFrames = 0
        threatStartedAt = nil
        threatClearedAt = nil
        lastOwnerSeenAt = nil
        lastConfirmedCount = 1
        lastConfirmedDirection = nil
    }

    /// 推进一步状态转移
    @discardableResult
    public func step(observation: GuardFrameObservation, at now: TimeInterval) -> VisionGuardState {
        if state == .idle {
            activate(at: now)
        }

        if observation.ownerPresent {
            lastOwnerSeenAt = now
        }

        if observation.activeThreatCount > 0 {
            // 检测到有效陌生人看屏：重置恢复计时并累加连续威胁计数
            threatClearedAt = nil
            if threatStartedAt == nil {
                threatStartedAt = now
                consecutiveThreatFrames = 1
            } else {
                consecutiveThreatFrames += 1
            }

            let elapsed = now - (threatStartedAt ?? now)
            if state.isPeepingConfirmed {
                lastConfirmedCount = observation.activeThreatCount
                lastConfirmedDirection = observation.threatDirection
                state = .peepingConfirmed(
                    strangerCount: lastConfirmedCount,
                    direction: lastConfirmedDirection
                )
                return state
            }

            let enoughFrames = consecutiveThreatFrames >= max(1, config.peepingConfirmFrames)
            let enoughDuration = elapsed >= config.peepingConfirmDuration
            if enoughFrames && enoughDuration {
                lastConfirmedCount = observation.activeThreatCount
                lastConfirmedDirection = observation.threatDirection
                state = .peepingConfirmed(
                    strangerCount: lastConfirmedCount,
                    direction: lastConfirmedDirection
                )
            } else {
                state = .peepingSuspected(strangerCount: observation.activeThreatCount)
            }
            return state
        }

        // 本帧无有效威胁：清零连续威胁累积
        consecutiveThreatFrames = 0
        threatStartedAt = nil

        // 若正处于已确认偷窥态，必须等待威胁持续消失满 clearHoldDuration（慢放防抖）
        if state.isPeepingConfirmed {
            if threatClearedAt == nil {
                threatClearedAt = now
            }
            if (now - (threatClearedAt ?? now)) < config.clearHoldDuration {
                state = .peepingConfirmed(
                    strangerCount: lastConfirmedCount,
                    direction: lastConfirmedDirection
                )
                return state
            }
            threatClearedAt = nil
        }

        // 威胁已解除：根据主人是否在场与离开时长决定 ownerClear / ownerAbsent
        if observation.ownerPresent {
            state = .ownerClear
            return state
        }

        let absentSince = lastOwnerSeenAt ?? now
        let absentDuration = max(0, now - absentSince)
        if absentDuration >= config.ownerAbsentTimeout {
            state = .ownerAbsent(duration: absentDuration)
        } else {
            state = .ownerClear
        }
        return state
    }
}

// ==============================================================================
// MARK: - 动态帧率节流器（平稳态 2–3 FPS / 活跃态 8–10 FPS）
// ==============================================================================

public final class AdaptiveFrameThrottler {
    public var config: VisionGuardConfig
    private var lastProcessedAt: TimeInterval?

    public init(config: VisionGuardConfig = VisionGuardConfig()) {
        self.config = config
    }

    /// 根据当前状态与是否存在未验证新脸计算目标采样间隔
    public func currentInterval(state: VisionGuardState, hasPendingVerification: Bool) -> TimeInterval {
        if hasPendingVerification || state.isPeepingSuspected || state.isPeepingConfirmed {
            return config.activeFrameInterval
        }
        return config.idleFrameInterval
    }

    public func targetFPS(state: VisionGuardState, hasPendingVerification: Bool) -> Double {
        let interval = max(0.01, currentInterval(state: state, hasPendingVerification: hasPendingVerification))
        return 1.0 / interval
    }

    /// 判断当前时间戳的帧是否应放行处理
    public func shouldProcess(
        at timestamp: TimeInterval,
        state: VisionGuardState,
        hasPendingVerification: Bool
    ) -> Bool {
        let interval = currentInterval(state: state, hasPendingVerification: hasPendingVerification)
        if let last = lastProcessedAt, (timestamp - last) < interval {
            return false
        }
        lastProcessedAt = timestamp
        return true
    }

    public func reset() {
        lastProcessedAt = nil
    }
}

// ==============================================================================
// MARK: - VisionGuardEngine（端侧完整视觉防偷窥引擎）
// ==============================================================================

public enum VisionGuardEngineError: Error, LocalizedError {
    case cameraPermissionDenied(AVAuthorizationStatus)
    case noCameraAvailable
    case failedToConfigureSession

    public var errorDescription: String? {
        switch self {
        case .cameraPermissionDenied(let status):
            return "未获得摄像头权限 (AVAuthorizationStatus=\(status.rawValue))"
        case .noCameraAvailable:
            return "未检测到可用的前置/内置摄像头"
        case .failedToConfigureSession:
            return "无法配置 AVCaptureSession 视频采集管线"
        }
    }
}

/// 端侧 2D 人脸识别与防偷窥视觉引擎
///
/// 重要安全约束：
/// - `init` 阶段绝不访问 `AVCaptureDevice` / `AVCaptureSession`，不会触发系统摄像头授权弹窗；
/// - 仅在调用 `start()` 启动实时采集时检查并打开摄像头；
/// - 离线基准测试与单元测试可直接调用 `processFrame(_:timestamp:)` / `processImage(_:timestamp:)` 走完完整视觉管线。
public final class VisionGuardEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    public let aligner: FaceAligner
    public let embedder: FaceEmbedder
    public let profileStore: OwnerProfileStore
    public var config: VisionGuardConfig {
        didSet {
            processingQueue.async { [weak self] in
                guard let self else { return }
                self.stateMachine.config = self.config
                self.throttler.config = self.config
            }
        }
    }

    /// 状态切换回调（在后台串行队列触发；UI 层可自行切回 MainActor）
    public var onStateChange: ((VisionGuardState, VisionFrameDiagnostics) -> Void)?
    /// 每帧诊断回调（适用于 `--watch` 终端监控与调试面板）
    public var onDiagnostics: ((VisionFrameDiagnostics) -> Void)?

    private let tracker: FaceIoUTracker
    private let stateMachine: VisionGuardStateMachine
    private let throttler: AdaptiveFrameThrottler
    private let processingQueue = DispatchQueue(
        label: "dev.local.lockcurtain.vision-guard.processing",
        qos: .userInitiated
    )

    private let stateLock = NSLock()
    private var _currentState: VisionGuardState = .idle
    private var _isRunning = false
    private var hasPendingVerification = false
    /// 摄像头设备与当前出帧节奏（只在 start/stop 与 processingQueue 上访问）
    private var captureDevice: AVCaptureDevice?
    /// 仅调试：非 nil 时每个处理帧都对齐并把 112×112 人脸存成 PNG（离线对比模型用），只在 processingQueue 上访问
    private var faceDumpDirectory: URL?
    private lazy var faceDumpContext = CIContext()
    private var appliedFrameInterval: TimeInterval = 0
    private var lastFrameTimestamp: TimeInterval?
    private var smoothedFPS: Double = 0

    private var captureSession: AVCaptureSession?
    private var _captureAspectRatio: CGFloat = 4.0 / 3.0

    public var activeCaptureSession: AVCaptureSession? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return captureSession
    }

    public var currentCaptureAspectRatio: CGFloat {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _captureAspectRatio
    }

    public var currentState: VisionGuardState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentState
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    public init(
        aligner: FaceAligner = FaceAligner(),
        embedder: FaceEmbedder,
        profileStore: OwnerProfileStore,
        config: VisionGuardConfig = VisionGuardConfig()
    ) {
        self.aligner = aligner
        self.embedder = embedder
        self.profileStore = profileStore
        self.config = config
        self.tracker = FaceIoUTracker(
            iouThreshold: config.trackerIoUThreshold,
            maxMissedFrames: config.trackerMaxMissedFrames,
            staticCenterTolerance: config.staticCenterTolerance,
            staticSizeTolerance: config.staticSizeTolerance
        )
        self.stateMachine = VisionGuardStateMachine(config: config)
        self.throttler = AdaptiveFrameThrottler(config: config)
        super.init()
    }

    // --------------------------------------------------------------------------
    // MARK: - 摄像头授权查询（零弹窗）与实时会话生命周期
    // --------------------------------------------------------------------------

    /// 防偷窥要看的是坐在 Mac 前的人：优先内置摄像头。
    /// 系统默认设备可能是旁边的 iPhone（连续互通相机），那样拍到的不是屏幕前
    public static func preferredCamera() -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified)
            ?? AVCaptureDevice.default(for: .video)
    }

    /// 查询当前摄像头授权状态（只读，不触发系统弹窗）
    public static func cameraAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .video)
    }

    /// 启动实时摄像头采集与防偷窥监测（vga640x480 + alwaysDiscardsLateVideoFrames）
    public func start(requestPermissionIfNotDetermined: Bool = false) throws {
        let status = Self.cameraAuthorizationStatus()
        if status == .notDetermined && requestPermissionIfNotDetermined {
            let semaphore = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .video) { ok in
                granted = ok
                semaphore.signal()
            }
            semaphore.wait()
            if !granted {
                throw VisionGuardEngineError.cameraPermissionDenied(.denied)
            }
        } else if status != .authorized {
            throw VisionGuardEngineError.cameraPermissionDenied(status)
        }

        let session = AVCaptureSession()
        session.beginConfiguration()
        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }

        guard let device = Self.preferredCamera() else {
            session.commitConfiguration()
            throw VisionGuardEngineError.noCameraAvailable
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw VisionGuardEngineError.failedToConfigureSession
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            // 摄像头原生 YUV：Vision 与 CoreImage 直接吃，省掉每帧转 BGRA
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: processingQueue)

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw VisionGuardEngineError.failedToConfigureSession
        }
        session.addOutput(output)
        session.commitConfiguration()

        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let aspect: CGFloat = (dims.width > 0 && dims.height > 0)
            ? CGFloat(dims.width) / CGFloat(dims.height)
            : (4.0 / 3.0)

        let now = ProcessInfo.processInfo.systemUptime
        processingQueue.sync {
            self.captureDevice = device
            self.appliedFrameInterval = 0
            self.tracker.reset()
            self.throttler.reset()
            self.stateMachine.activate(at: now)
            self.hasPendingVerification = false
            self.lastFrameTimestamp = nil
            self.smoothedFPS = 0
        }

        stateLock.lock()
        self.captureSession = session
        self._captureAspectRatio = aspect
        self._isRunning = true
        self._currentState = .ownerClear
        stateLock.unlock()

        session.startRunning()
    }

    /// 停止实时摄像头采集并回到 idle 状态
    public func stop() {
        stateLock.lock()
        let session = self.captureSession
        self.captureSession = nil
        self._isRunning = false
        self._currentState = .idle
        stateLock.unlock()

        session?.stopRunning()
        processingQueue.sync {
            self.captureDevice = nil
            self.tracker.reset()
            self.throttler.reset()
            self.stateMachine.deactivate()
            self.hasPendingVerification = false
            self.lastFrameTimestamp = nil
            self.smoothedFPS = 0
        }
    }

    /// 复位内部追踪与状态机（离线多场景测试前可调用）
    public func resetState(at timestamp: TimeInterval? = nil) {
        tracker.reset()
        throttler.reset()
        hasPendingVerification = false
        lastFrameTimestamp = nil
        smoothedFPS = 0
        if let timestamp {
            stateMachine.activate(at: timestamp)
            setCurrentState(.ownerClear)
        } else {
            stateMachine.deactivate()
            setCurrentState(.idle)
        }
    }

    // --------------------------------------------------------------------------
    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate
    // --------------------------------------------------------------------------

    /// 仅调试：开始或停止把对齐后的人脸存到目录（nil 停止）
    public func setFaceDumpDirectory(_ url: URL?) {
        processingQueue.async { self.faceDumpDirectory = url }
    }

    private func dumpAlignedFace(_ buffer: CVPixelBuffer, to dir: URL, timestamp: TimeInterval, trackID: Int, quality: Float) {
        let image = CIImage(cvPixelBuffer: buffer)
        let name = String(format: "f%.3f_t%d_q%.2f.png", timestamp, trackID, quality)
        try? faceDumpContext.writePNGRepresentation(of: image, to: dir.appendingPathComponent(name),
                                        format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
    }

    /// 认出主人后交给 FaceTemplateLearner 判断要不要学；学习失败不影响识别
    private func learnFromOwnerMatch(embedding: [Float], face: DetectedFace, faceCount: Int) {
        guard let policy = config.learningPolicy else { return }
        learn(FaceLearningSample(
            embedding: embedding,
            quality: face.captureQuality ?? 0,
            yaw: face.yaw,
            pitch: face.pitch,
            faceCount: faceCount,
            isShielding: currentState.isPeepingSuspected || currentState.isPeepingConfirmed
        ), policy: policy)
    }

    @discardableResult
    private func learn(_ sample: FaceLearningSample, policy: FaceLearningPolicy) -> FaceLearningDecision {
        let model = config.modelIdentifier
        let learned = profileStore.learnedTemplates(matchingModel: model)
        let decision = FaceTemplateLearner.decide(
            sample: sample,
            anchors: profileStore.anchorEmbeddings(matchingModel: model),
            learned: learned,
            lastLearnedAt: learned.map(\.lastUpdatedAt).max(),
            now: Date(),
            policy: policy
        )
        if case .skip = decision { return decision }
        do {
            try profileStore.applyLearning(decision, modelIdentifier: model ?? "w600k_mbf_v1", quality: sample.quality)
        } catch {
            NSLog("VisionGuardEngine: learning save failed: %@", error.localizedDescription)
        }
        return decision
    }

    /// 主人验证身份后点「这是我」：当前画面里没认成主人的人脸改认成主人，直到离开画面；
    /// 状态机立即回到安全态。画面里只有这一张脸时，按放宽的门槛学习这次纠正
    /// （录入模板相似度仍有下限，误点在朋友脸上也学不进去）。completion 在 processingQueue 上回调是否学到
    public func confirmCurrentFacesAsOwner(completion: (@Sendable (_ confirmed: Int, _ learned: Bool) -> Void)? = nil) {
        processingQueue.async { [self] in
            let changed = tracker.confirmNonOwnersAsOwner()
            var learned = false
            if let policy = config.learningPolicy, tracker.tracks.count == 1, let track = changed.first,
               let vector = track.pooledEmbedding ?? track.lastEmbedding {
                let decision = learn(FaceLearningSample(
                    embedding: vector,
                    quality: track.lastQuality ?? 0,
                    yaw: track.lastYaw,
                    pitch: track.lastPitch,
                    faceCount: 1,
                    isShielding: false
                ), policy: policy.relaxedForUserConfirmation())
                if case .skip = decision {} else { learned = true }
            }
            hasPendingVerification = false
            if let last = lastFrameTimestamp {
                stateMachine.activate(at: last)
                setCurrentState(.ownerClear)
            }
            completion?(changed.count, learned)
        }
    }

    /// 让摄像头出帧节奏跟上处理节奏：空闲 0.4s 处理一帧时，不必让传感器按 30fps 出帧再在回调里扔掉。
    /// 出帧比处理快 1.5 倍，节流器到点时总有新帧可用
    private func matchCameraFrameRate(toInterval interval: TimeInterval) {
        guard let device = captureDevice, abs(interval - appliedFrameInterval) > 0.001 else { return }
        appliedFrameInterval = interval
        let wanted = 1.5 / interval
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        // 只能设在设备支持的区间内，否则 AVFoundation 直接抛异常
        let range = ranges.first(where: { $0.minFrameRate <= wanted && wanted <= $0.maxFrameRate })
            ?? ranges.min(by: {
                min(abs($0.minFrameRate - wanted), abs($0.maxFrameRate - wanted))
                    < min(abs($1.minFrameRate - wanted), abs($1.maxFrameRate - wanted))
            })
        guard let range else { return }
        let fps = min(max(wanted, range.minFrameRate), range.maxFrameRate)
        var duration = CMTime(seconds: 1.0 / fps, preferredTimescale: 600)
        duration = CMTimeMaximum(duration, range.minFrameDuration)
        duration = CMTimeMinimum(duration, range.maxFrameDuration)
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        matchCameraFrameRate(toInterval: throttler.currentInterval(
            state: stateMachine.state,
            hasPendingVerification: hasPendingVerification
        ))
        guard throttler.shouldProcess(
            at: now,
            state: stateMachine.state,
            hasPendingVerification: hasPendingVerification
        ) else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        _ = processFrameInternal(pixelBuffer: pixelBuffer, cgImage: nil, timestamp: now)
    }

    // --------------------------------------------------------------------------
    // MARK: - 离线 / 同步帧处理入口（完整管线：检测 -> 追踪 -> 对齐 -> ANE 推理 -> 过滤 -> 状态机）
    // --------------------------------------------------------------------------

    /// 处理一帧 CVPixelBuffer（直接走完整视觉管线）
    public func processFrame(
        _ pixelBuffer: CVPixelBuffer,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> VisionFrameDiagnostics {
        processFrameInternal(pixelBuffer: pixelBuffer, cgImage: nil, timestamp: timestamp)
    }

    /// 处理一张 CGImage（用于离线图片流与端到端单元测试）
    public func processImage(
        _ cgImage: CGImage,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> VisionFrameDiagnostics {
        processFrameInternal(pixelBuffer: nil, cgImage: cgImage, timestamp: timestamp)
    }

    private func processFrameInternal(
        pixelBuffer: CVPixelBuffer?,
        cgImage: CGImage?,
        timestamp: TimeInterval
    ) -> VisionFrameDiagnostics {
        let startTime = CFAbsoluteTimeGetCurrent()

        // 拿到人脸框后先更新追踪器，再只对需要重新比对的脸做关键点与质量分析：
        // 主人身份缓存期间大多数帧只跑最轻的人脸框检测
        let config = self.config
        let dumping = faceDumpDirectory != nil
        var trackedAssignments: [(trackID: Int, isNew: Bool)]?
        let detailFor: ([CGRect]) -> IndexSet = { [tracker] boxes in
            let assigned = tracker.update(boxes: boxes, at: timestamp)
            trackedAssignments = assigned
            var picks = IndexSet()
            for (i, box) in boxes.enumerated()
            where PeepingFilter.passesMinimumSize(widthRatio: Double(box.width), config: config) {
                let needs = tracker.track(id: assigned[i].trackID)?.needsEmbedding(
                    at: timestamp,
                    ownerReverifyInterval: config.ownerReverifyInterval
                ) ?? true
                if needs || dumping { picks.insert(i) }
            }
            return picks
        }

        let detectedFaces: [DetectedFace]
        do {
            if let pixelBuffer {
                detectedFaces = try aligner.detectFaces(in: pixelBuffer, detailFor: detailFor)
            } else if let cgImage {
                detectedFaces = try aligner.detectFaces(in: cgImage, detailFor: detailFor)
            } else {
                detectedFaces = []
            }
        } catch {
            detectedFaces = []
        }

        // 没检测到人脸（或检测出错）时回调不会触发，仍要让追踪器老化旧轨迹
        let assignments = trackedAssignments ?? tracker.update(
            boxes: detectedFaces.map(\.topLeftBoundingBox), at: timestamp)
        let ownerTemplates = profileStore.referenceEmbeddings(matchingModel: config.modelIdentifier)

        var reports: [TrackedFaceReport] = []
        var ownerPresent = false
        var bestOwnerScore: Float?
        var activeThreatCount = 0
        var inferenceCount = 0
        var sawNewFace = false

        for (index, face) in detectedFaces.enumerated() {
            let assignment = assignments[index]
            if assignment.isNew {
                sawNewFace = true
            }

            // 过小人脸（远处路人）直接短路跳过对齐与 ANE 推理，省电且杜绝远景误报
            if !PeepingFilter.passesMinimumSize(widthRatio: face.widthRatio, config: config) {
                let streak = tracker.track(id: assignment.trackID)?.staticFrameStreak ?? 0
                reports.append(TrackedFaceReport(
                    trackID: assignment.trackID,
                    boundingBox: face.topLeftBoundingBox,
                    widthRatio: face.widthRatio,
                    captureQuality: face.captureQuality,
                    yaw: face.yaw,
                    pitch: face.pitch,
                    roll: face.roll,
                    ownerScore: nil,
                    usedCachedIdentity: false,
                    staticFrameStreak: streak,
                    disposition: .ignoredTooSmall
                ))
                continue
            }

            let trackSnapshot = tracker.track(id: assignment.trackID)
            let needInference = dumping || (trackSnapshot?.needsEmbedding(
                at: timestamp,
                ownerReverifyInterval: config.ownerReverifyInterval
            ) ?? true)

            var isOwner = trackSnapshot?.isOwner ?? false
            var ownerScore = trackSnapshot?.lastOwnerScore
            var usedCache = !needInference
            var alignedOK = true
            var verdictDeferred = false

            if needInference {
                let alignedBuffer: CVPixelBuffer?
                if let pixelBuffer {
                    alignedBuffer = aligner.alignFace(in: pixelBuffer, face: face)
                } else if let cgImage {
                    alignedBuffer = aligner.alignFace(in: cgImage, face: face)
                } else {
                    alignedBuffer = nil
                }

                if let dir = faceDumpDirectory, let alignedBuffer {
                    dumpAlignedFace(alignedBuffer, to: dir, timestamp: timestamp,
                                    trackID: assignment.trackID, quality: face.captureQuality ?? 0)
                }
                if let alignedBuffer, let embedding = try? embedder.extractEmbedding(from: alignedBuffer) {
                    inferenceCount += 1
                    // 单帧与轨迹特征池各比一次：任一认出主人即为主人；
                    // 陌生人要连续失败够次数才下结论，单帧失手只触发下一帧复核
                    let quality = face.captureQuality ?? 0
                    let single = FaceEmbedder.matchOwner(
                        embedding: embedding,
                        against: ownerTemplates,
                        threshold: config.ownerMatchThreshold
                    )
                    let pooled = tracker.pool(
                        trackID: assignment.trackID, embedding: embedding,
                        weight: quality, newWeight: config.embeddingPoolNewWeight
                    )
                    tracker.notePose(trackID: assignment.trackID, quality: face.captureQuality,
                                     yaw: face.yaw, pitch: face.pitch)
                    let pooledMatch = (pooled?.count ?? 0) >= 2
                        ? FaceEmbedder.matchOwner(embedding: pooled!.vector, against: ownerTemplates,
                                                  threshold: config.ownerMatchThreshold)
                        : nil
                    let ownerNow = single.isOwner || (pooledMatch?.isOwner ?? false)
                    let score = max(single.bestScore, pooledMatch?.bestScore ?? -1)

                    var commit = true
                    if !ownerNow {
                        let misses = tracker.registerMiss(trackID: assignment.trackID)
                        let trackAge = timestamp - (trackSnapshot?.firstSeenAt ?? timestamp)
                        let lowQuality = quality < config.minStrangerVerdictQuality
                            && trackAge < config.lowQualityStrangerGrace
                        let alreadyStranger = trackSnapshot?.isOwner == false
                        if lowQuality || (!alreadyStranger && misses < config.strangerConfirmVerifications) {
                            // 证据不够：保留原有判定（新脸则待复核），下一帧复核
                            commit = false
                            verdictDeferred = true
                        }
                    }
                    if commit {
                        isOwner = ownerNow
                        ownerScore = score
                        usedCache = false
                        tracker.recordVerification(
                            trackID: assignment.trackID,
                            isOwner: ownerNow,
                            score: score,
                            embedding: embedding,
                            staticEmbeddingSimilarityThreshold: config.staticEmbeddingSimilarityThreshold,
                            at: timestamp
                        )
                        // 只从本帧单独就高把握认出的样本学习，池化结果不作为学习依据
                        if single.isOwner {
                            learnFromOwnerMatch(embedding: embedding, face: face, faceCount: detectedFaces.count)
                        }
                    }
                } else {
                    alignedOK = false
                }
            }

            let updatedStreak = tracker.track(id: assignment.trackID)?.staticFrameStreak ?? 0
            let disposition: FaceDisposition
            if !alignedOK && trackSnapshot?.isOwner == nil {
                disposition = .unalignedSkipped
            } else if verdictDeferred && trackSnapshot?.isOwner == nil {
                disposition = .verifying
            } else if isOwner {
                disposition = .owner
                ownerPresent = true
                if let ownerScore {
                    bestOwnerScore = max(bestOwnerScore ?? -1, ownerScore)
                }
            } else {
                disposition = PeepingFilter.classifyNonOwner(
                    widthRatio: face.widthRatio,
                    yaw: face.yaw,
                    pitch: face.pitch,
                    staticFrameStreak: updatedStreak,
                    config: config
                )
                if disposition == .peepingThreat {
                    activeThreatCount += 1
                }
            }

            reports.append(TrackedFaceReport(
                trackID: assignment.trackID,
                boundingBox: face.topLeftBoundingBox,
                widthRatio: face.widthRatio,
                captureQuality: face.captureQuality,
                yaw: face.yaw,
                pitch: face.pitch,
                roll: face.roll,
                ownerScore: ownerScore,
                usedCachedIdentity: usedCache,
                staticFrameStreak: updatedStreak,
                disposition: disposition
            ))
        }

        let ownerBox = reports
            .filter { $0.disposition == .owner }
            .max(by: { $0.boundingBox.width < $1.boundingBox.width })?
            .boundingBox
        let threatBoxes = reports
            .filter { $0.disposition == .peepingThreat }
            .map(\.boundingBox)
        let threatDirection = PeepDirection.infer(threatBoxes: threatBoxes, ownerBox: ownerBox)

        let previousState = currentState
        let newState = stateMachine.step(
            observation: GuardFrameObservation(
                ownerPresent: ownerPresent,
                activeThreatCount: activeThreatCount,
                threatDirection: threatDirection
            ),
            at: timestamp
        )
        setCurrentState(newState)

        // 若出现新脸或有尚未归类人脸，切到 8–10 FPS 活跃采样以便在 0.4–0.6s 内迅速确认
        hasPendingVerification = sawNewFace || activeThreatCount > 0
            || reports.contains(where: { $0.disposition == .unalignedSkipped || $0.disposition == .verifying })
            || tracker.tracks.contains(where: { $0.consecutiveMisses > 0 })

        if let pixelBuffer {
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            if w > 0 && h > 0 {
                let ratio = CGFloat(w) / CGFloat(h)
                stateLock.lock()
                _captureAspectRatio = ratio
                stateLock.unlock()
            }
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        if let prev = lastFrameTimestamp, timestamp > prev {
            let instFPS = 1.0 / max(0.001, timestamp - prev)
            smoothedFPS = smoothedFPS == 0 ? instFPS : (smoothedFPS * 0.65 + instFPS * 0.35)
        }
        lastFrameTimestamp = timestamp

        let targetFPS = throttler.targetFPS(
            state: newState,
            hasPendingVerification: hasPendingVerification
        )
        let diagnostics = VisionFrameDiagnostics(
            timestamp: timestamp,
            state: newState,
            faces: reports,
            ownerPresent: ownerPresent,
            bestOwnerScore: bestOwnerScore,
            activeThreatCount: activeThreatCount,
            inferenceCount: inferenceCount,
            processingMilliseconds: elapsedMs,
            targetFPS: targetFPS,
            measuredFPS: smoothedFPS > 0 ? smoothedFPS : targetFPS
        )

        onDiagnostics?(diagnostics)
        if newState != previousState {
            onStateChange?(newState, diagnostics)
        }
        return diagnostics
    }

    private func setCurrentState(_ state: VisionGuardState) {
        stateLock.lock()
        _currentState = state
        stateLock.unlock()
    }
}
