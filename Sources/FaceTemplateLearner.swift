// FaceTemplateLearner.swift —— 主人面容自动学习的判定规则（像 Face ID：认出主人时顺手学习外观变化）
//
// [INPUT]: 依赖 FaceEmbedder（余弦相似度、L2 归一化）、OwnerProfileStore 的 FaceTemplate / ReferenceEmbedding
// [OUTPUT]: 导出 FaceLearningPolicy、FaceLearningSample、FaceLearningDecision、FaceTemplateLearner.decide
// [POS]: 纯函数，不碰存储与摄像头。VisionGuardEngine 每次比对成功后调用 decide，
//        再把结果交给 OwnerProfileStore.applyLearning 落盘。规则写在这里，自测直接覆盖。
//
// 防漂移的核心约束：录入的模板（锚点）永不改写；每个被学习的样本都必须单独达到锚点分数下限，
// 学习模板更新后也必须仍与锚点足够接近。所以学得再多，也只是在锚点认可的范围内细化，
// 不会一步步被带向另一个人。
// [PROTOCOL]: Update this header on change, then check GEMINI.md

import Foundation

/// 自动学习的门槛
public struct FaceLearningPolicy: Sendable, Equatable {
    /// 本帧对全部模板（含学习模板）的最高分下限：只学高把握的识别
    public var minOverallScore: Float = 0.60
    /// 本帧对录入锚点的最高分下限：每个样本都要被锚点单独认可，防止链式漂移
    public var minAnchorScore: Float = 0.50
    /// 锚点分数达到这个值说明录入模板已覆盖这种外观，不必再学
    public var anchorAlreadyCoversScore: Float = 0.85
    /// 画质下限（Vision faceCaptureQuality）
    public var minQuality: Float = 0.45
    /// 头姿上限（弧度，约 20°）：只学接近正脸的样本
    public var maxYawRadians: Double = 0.35
    public var maxPitchRadians: Double = 0.35
    /// 与某条学习模板相似度达到这个值就合并进去，否则新开一条
    public var mergeSimilarity: Float = 0.80
    /// 合并时新样本的权重（指数滑动平均）
    public var mergeWeight: Float = 0.15
    /// 学习模板条数上限（每帧都要逐条比对，条数越多越慢）
    public var maxLearnedTemplates: Int = 3
    /// 两次学习的最短间隔（秒）：外观变化是慢变量，也避免频繁写盘
    public var minInterval: TimeInterval = 120
    /// 更新后的学习模板与锚点的最高相似度下限：低于它说明在偏离主人，拒绝本次更新
    public var minAnchorSimilarityAfterUpdate: Float = 0.50

    public init() {}

    /// 主人验证身份后点「这是我」时用的门槛：那一帧本来就没认出来，分数门槛降到明显高于陌生人
    /// （实测陌生人对录入模板最高约 0.09），画质门槛也降一些；不受学习间隔限制
    public func relaxedForUserConfirmation() -> FaceLearningPolicy {
        var p = self
        p.minOverallScore = 0.35
        p.minAnchorScore = 0.35
        p.minAnchorSimilarityAfterUpdate = 0.35
        p.minQuality = 0.35
        p.minInterval = 0
        return p
    }
}

/// 一次比对成功时的样本
public struct FaceLearningSample: Sendable {
    public let embedding: [Float]
    public let quality: Float
    public let yaw: Double?
    public let pitch: Double?
    /// 本帧画面中的人脸数：只有主人一个人时才学
    public let faceCount: Int
    /// 当时是否正在遮挡（有旁人）：遮挡期间不学
    public let isShielding: Bool

    public init(embedding: [Float], quality: Float, yaw: Double?, pitch: Double?, faceCount: Int, isShielding: Bool) {
        self.embedding = embedding
        self.quality = quality
        self.yaw = yaw
        self.pitch = pitch
        self.faceCount = faceCount
        self.isShielding = isShielding
    }
}

public enum FaceLearningDecision: Equatable {
    case skip(String)
    /// 合并进已有学习模板（id 不变，向量换成合并后的）
    case merge(templateID: UUID, vector: [Float])
    /// 新增一条学习模板；replacing 非空时先删掉那条（已满时替换最久没更新的）
    case add(vector: [Float], replacing: UUID?)
}

public enum FaceTemplateLearner {
    public static func decide(
        sample: FaceLearningSample,
        anchors: [ReferenceEmbedding],
        learned: [FaceTemplate],
        lastLearnedAt: Date?,
        now: Date,
        policy: FaceLearningPolicy = FaceLearningPolicy()
    ) -> FaceLearningDecision {
        guard !anchors.isEmpty else { return .skip("没有录入模板") }
        if let lastLearnedAt, now.timeIntervalSince(lastLearnedAt) < policy.minInterval {
            return .skip("学习间隔未到")
        }
        guard sample.faceCount == 1 else { return .skip("画面里不止一张脸") }
        guard !sample.isShielding else { return .skip("正在遮挡") }
        guard sample.quality >= policy.minQuality else { return .skip("画质不足") }
        if let yaw = sample.yaw, abs(yaw) > policy.maxYawRadians { return .skip("侧脸") }
        if let pitch = sample.pitch, abs(pitch) > policy.maxPitchRadians { return .skip("低头或抬头") }
        guard let vector = FaceEmbedder.l2Normalize(sample.embedding) else { return .skip("特征无效") }

        let anchorScore = bestScore(vector, anchors.map(\.vector))
        guard anchorScore >= policy.minAnchorScore else { return .skip("锚点分数不足") }
        guard anchorScore < policy.anchorAlreadyCoversScore else { return .skip("录入模板已覆盖") }
        let overall = max(anchorScore, bestScore(vector, learned.map(\.embedding)))
        guard overall >= policy.minOverallScore else { return .skip("综合分数不足") }

        // 和最像的学习模板足够接近：合并（慢慢平均），否则新开一条
        let nearest = learned
            .map { ($0, FaceEmbedder.cosineSimilarity(vector, $0.embedding)) }
            .max(by: { $0.1 < $1.1 })
        if let (template, similarity) = nearest, similarity >= policy.mergeSimilarity {
            let w = policy.mergeWeight
            let mixed = zip(template.embedding, vector).map { (1 - w) * $0 + w * $1 }
            guard let merged = FaceEmbedder.l2Normalize(mixed) else { return .skip("合并结果无效") }
            guard bestScore(merged, anchors.map(\.vector)) >= policy.minAnchorSimilarityAfterUpdate else {
                return .skip("合并后偏离锚点")
            }
            return .merge(templateID: template.id, vector: merged)
        }

        let replacing = learned.count >= policy.maxLearnedTemplates
            ? learned.min(by: { $0.lastUpdatedAt < $1.lastUpdatedAt })?.id
            : nil
        return .add(vector: vector, replacing: replacing)
    }

    private static func bestScore(_ v: [Float], _ others: [[Float]]) -> Float {
        others.map { FaceEmbedder.cosineSimilarity(v, $0) }.max() ?? -1
    }
}
