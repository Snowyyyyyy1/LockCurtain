// VisionGuardSelfTest.swift —— 验证 2D 人脸对齐/追踪/过滤/状态机/CoreML ANE 推理与端到端联调链路
//
// 运行方式:
//   D=$TMPDIR/vgtest; rm -rf "$D" && mkdir -p "$D"
//   cp Tests/VisionGuardSelfTest.swift "$D/main.swift"
//   xcrun swiftc -O -o "$D/selftest" "$D/main.swift" \
//     Sources/AntiPeepTypes.swift Sources/AntiPeepCoordinator.swift \
//     Sources/FaceAligner.swift Sources/FaceEmbedder.swift \
//     Sources/OwnerProfileStore.swift Sources/VisionGuardEngine.swift \
//     Sources/VisionGuardAdapter.swift
//   "$D/selftest"

import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import ImageIO

setvbuf(stdout, nil, _IONBF, 0)

var failures = 0
func check(_ cond: Bool, _ name: String) {
    print((cond ? "  OK   " : "  FAIL ") + name)
    if !cond { failures += 1 }
}

func approx(_ a: Double, _ b: Double, tol: Double = 1e-4) -> Bool {
    abs(a - b) <= tol
}

func makeSyntheticBuffer(seed: UInt8) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault, 112, 112, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
    )
    precondition(status == kCVReturnSuccess && pb != nil)
    let buf = pb!
    CVPixelBufferLockBaseAddress(buf, [])
    defer { CVPixelBufferUnlockBaseAddress(buf, []) }
    let ptr = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
    let bpr = CVPixelBufferGetBytesPerRow(buf)
    for y in 0..<112 {
        for x in 0..<112 {
            let off = y * bpr + x * 4
            if seed % 2 == 0 {
                // 棋盘格高频纹理
                let block = ((x / 8) + (y / 8)) % 2 == 0 ? UInt8(240) : UInt8(15)
                ptr[off + 0] = block
                ptr[off + 1] = UInt8(255 &- block)
                ptr[off + 2] = UInt8((x &* 3) & 0xFF)
            } else {
                // 同心圆环纹理
                let dx = x - 56
                let dy = y - 56
                let ring = ((dx * dx + dy * dy) / 64) % 2 == 0 ? UInt8(230) : UInt8(25)
                ptr[off + 0] = UInt8((y &* 2) & 0xFF)
                ptr[off + 1] = ring
                ptr[off + 2] = UInt8(255 &- ring)
            }
            ptr[off + 3] = 255
        }
    }
    return buf
}

func loadImage(_ path: String) -> CGImage? {
    guard FileManager.default.fileExists(atPath: path),
          let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
        return nil
    }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

// ==============================================================================
// 1. Umeyama 2D 相似变换验证
// ==============================================================================
print("== 1. Umeyama 相似变换 ==")
do {
    let dst = FaceAligner.arcFaceTemplate112
    // 构造已知逆变换：先缩放 2.5 倍、旋转 +23°、再平移 (140, 85) 生成源点
    let angle = 23.0 * .pi / 180.0
    let scale = 2.5
    let forwardGT = CGAffineTransform(translationX: 140, y: 85)
        .rotated(by: angle)
        .scaledBy(x: scale, y: scale)
    let src = dst.map { $0.applying(forwardGT) }

    let estimated = FaceAligner.estimateUmeyamaSimilarityTransform(from: src, to: dst)
    check(estimated != nil, "已知旋转+缩放+平移的 5 点可求得相似变换")
    if let t = estimated {
        let maxErr = zip(src, dst).map { s, d -> Double in
            let p = s.applying(t)
            return hypot(Double(p.x - d.x), Double(p.y - d.y))
        }.max() ?? 999
        check(maxErr < 1e-4, String(format: "重投影最大误差 < 1e-4 px (实际=%.6f)", maxErr))
        let det = Double(t.a * t.d - t.b * t.c)
        check(det > 0 && approx(det, 1.0 / (scale * scale), tol: 1e-4), "行列式为正且无镜像反射")
        check(approx(Double(t.a), Double(t.d), tol: 1e-6) && approx(Double(t.b), Double(-t.c), tol: 1e-6), "矩阵满足相似变换正交结构")
    }

    let degenerate = Array(repeating: CGPoint(x: 10, y: 10), count: 5)
    check(FaceAligner.estimateUmeyamaSimilarityTransform(from: degenerate, to: dst) == nil, "退化重合点返回 nil")
    check(FaceAligner.estimateUmeyamaSimilarityTransform(from: [CGPoint(x: 1, y: 2)], to: [CGPoint(x: 3, y: 4)]) == nil, "少于 2 点返回 nil")
}

// ==============================================================================
// 2. IoU 追踪器与主人身份缓存 / 静态背景计数验证
// ==============================================================================
print("== 2. IoU 追踪器 ==")
do {
    let tracker = FaceIoUTracker(iouThreshold: 0.35, maxMissedFrames: 2)
    let ownerBox1 = CGRect(x: 0.30, y: 0.25, width: 0.22, height: 0.30)
    let ownerBox2 = CGRect(x: 0.302, y: 0.251, width: 0.22, height: 0.30) // 几乎静止
    let strangerBox = CGRect(x: 0.68, y: 0.20, width: 0.16, height: 0.22)

    let a0 = tracker.update(boxes: [ownerBox1], at: 0.0)
    check(a0.count == 1 && a0[0].isNew, "首帧创建新轨迹")
    let ownerID = a0[0].trackID
    check(tracker.track(id: ownerID)?.needsEmbedding(at: 0.0, ownerReverifyInterval: 4.0) == true, "新轨迹需要首次 Embedding 推理")

    let dummyEmb = FaceEmbedder.l2Normalize([1, 0, 0, 0])!
    tracker.recordVerification(
        trackID: ownerID,
        isOwner: true,
        score: 0.78,
        embedding: dummyEmb,
        staticEmbeddingSimilarityThreshold: 0.96,
        at: 0.0
    )
    check(tracker.track(id: ownerID)?.needsEmbedding(at: 2.0, ownerReverifyInterval: 4.0) == false, "主人连续追踪 2s 内命中缓存（跳过推理）")
    check(tracker.track(id: ownerID)?.needsEmbedding(at: 4.1, ownerReverifyInterval: 4.0) == true, "主人连续追踪超 4s 触发定期复验")

    // 同框再出现旁人：主人保持原 trackID，旁人分配新 trackID
    let a1 = tracker.update(boxes: [ownerBox2, strangerBox], at: 0.5)
    check(a1[0].trackID == ownerID && !a1[0].isNew, "主人框 IoU 匹配保持同一 trackID")
    check(a1[1].trackID != ownerID && a1[1].isNew, "新出现陌生人分配独立 trackID")

    // 静态背景框连续 8 帧不动 -> staticFrameStreak >= 8
    let posterID = a1[1].trackID
    for step in 1...8 {
        _ = tracker.update(boxes: [ownerBox2, strangerBox], at: 0.5 + Double(step) * 0.2)
    }
    let streak = tracker.track(id: posterID)?.staticFrameStreak ?? 0
    check(streak >= 8, "连续静止 8 帧触发静态背景计数 (streak=\(streak))")

    // 显著移动后重置静态计数
    let movedBox = CGRect(x: 0.71, y: 0.22, width: 0.16, height: 0.22)
    _ = tracker.update(boxes: [ownerBox2, movedBox], at: 2.5)
    check((tracker.track(id: posterID)?.staticFrameStreak ?? 99) == 0, "人脸移动后静态计数清零")

    // 明显动过的脸（走进画面后坐定）之后再静止也不算静态背景
    for step in 1...10 {
        _ = tracker.update(boxes: [ownerBox2, movedBox], at: 2.5 + Double(step) * 0.2)
    }
    check((tracker.track(id: posterID)?.staticFrameStreak ?? 99) == 0, "动过的脸静止 10 帧仍不计为静态背景")

    // 缓慢挪动：每帧只动 0.5%（逐帧看都算静止），累计位移超出容差后重新起算
    do {
        let slow = FaceIoUTracker()
        var box = CGRect(x: 0.40, y: 0.30, width: 0.15, height: 0.20)
        let id = slow.update(boxes: [box], at: 0)[0].trackID
        var maxStreak = 0
        for step in 1...12 {
            box.origin.x += 0.005
            _ = slow.update(boxes: [box], at: Double(step) * 0.2)
            maxStreak = max(maxStreak, slow.track(id: id)?.staticFrameStreak ?? 0)
        }
        check(maxStreak < 8, "缓慢挪动的人不会累积成静态背景 (max streak=\(maxStreak))")
    }

    // 连续漏检超过 maxMissedFrames 后清除旧轨迹
    _ = tracker.update(boxes: [], at: 3.0)
    _ = tracker.update(boxes: [], at: 3.2)
    _ = tracker.update(boxes: [], at: 3.4)
    check(tracker.tracks.isEmpty, "漏检超过 maxMissedFrames 后自动回收轨迹")
}

// ==============================================================================
// 3. 防误报过滤器（尺寸 / 头姿 / 静态背景）
// ==============================================================================
print("== 3. 防误报过滤 ==")
do {
    let cfg = VisionGuardConfig()
    check(
        PeepingFilter.classifyNonOwner(widthRatio: 0.055, yaw: 0.0, pitch: 0.0, staticFrameStreak: 0, config: cfg) == .ignoredTooSmall,
        "宽度占比 5.5% < 6% -> 远处路人被过滤"
    )
    check(
        PeepingFilter.classifyNonOwner(widthRatio: 0.14, yaw: 0.95, pitch: 0.0, staticFrameStreak: 0, config: cfg) == .ignoredHeadPose,
        "偏航角 54° 明显侧头 -> 被过滤"
    )
    check(
        PeepingFilter.classifyNonOwner(widthRatio: 0.14, yaw: 0.05, pitch: -0.70, staticFrameStreak: 0, config: cfg) == .ignoredHeadPose,
        "俯仰角 -40° 低头看手机 -> 被过滤"
    )
    check(
        PeepingFilter.classifyNonOwner(widthRatio: 0.14, yaw: 0.05, pitch: 0.05, staticFrameStreak: 8, config: cfg) == .ignoredStaticBackground,
        "连续静止 8 帧 -> 静态背景脸被过滤"
    )
    check(
        PeepingFilter.classifyNonOwner(widthRatio: 0.14, yaw: 0.20, pitch: -0.10, staticFrameStreak: 1, config: cfg) == .peepingThreat,
        "近距且朝向屏幕的活体陌生人 -> 识别为偷窥威胁"
    )
}

// ==============================================================================
// 4. 快遮慢放滞回状态机 & 动态帧率节流器
// ==============================================================================
print("== 4. 快遮慢放状态机与动态帧率 ==")
do {
    var cfg = VisionGuardConfig()
    cfg.peepingConfirmFrames = 2
    cfg.peepingConfirmDuration = 0.45
    cfg.clearHoldDuration = 1.8
    cfg.ownerAbsentTimeout = 5.0

    let sm = VisionGuardStateMachine(config: cfg)
    check(sm.state == .idle, "初始状态为 idle")

    sm.activate(at: 0.0)
    check(sm.state == .ownerClear, "激活后进入 ownerClear")

    // 单帧短暂闪现陌生人 -> peepingSuspected，下一帧消失 -> 直接撤销回 ownerClear
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 1), at: 1.0).isPeepingSuspected, "首帧威胁 -> peepingSuspected")
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 0), at: 1.2) == .ownerClear, "单帧误闪消失 -> 退回 ownerClear")

    // 连续陌生人看屏 >=2 帧且满 0.45s -> 快遮 peepingConfirmed
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 1, threatDirection: .right), at: 2.0).isPeepingSuspected, "t=2.0 威胁第 1 帧 -> peepingSuspected")
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 1, threatDirection: .right), at: 2.2).isPeepingSuspected, "t=2.2 仅 0.2s 未满 0.45s -> 保持 peepingSuspected")
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 1, threatDirection: .right), at: 2.5) == .peepingConfirmed(strangerCount: 1, direction: .right), "t=2.5 满 0.5s 且 >=2 帧 -> peepingConfirmed（快遮）")

    // 威胁消失 -> 1.8s 内慢放保持 peepingConfirmed，满 1.8s 才恢复 ownerClear
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 0), at: 3.0).isPeepingConfirmed, "t=3.0 刚消失 0.0s -> 保持遮罩")
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 0), at: 4.5).isPeepingConfirmed, "t=4.5 消失 1.5s < 1.8s -> 保持遮罩")
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 0), at: 4.85) == .ownerClear, "t=4.85 消失 1.85s >= 1.8s -> 恢复 ownerClear（慢放）")

    // 主人离开超时 -> ownerAbsent；主人返回 -> ownerClear
    check(sm.step(observation: .init(ownerPresent: false, activeThreatCount: 0), at: 8.0) == .ownerClear, "t=8.0 主人离开 3.15s < 5.0s -> 仍为 ownerClear")
    check(sm.step(observation: .init(ownerPresent: false, activeThreatCount: 0), at: 10.0).isOwnerAbsent, "t=10.0 主人离开 5.15s >= 5.0s -> ownerAbsent")
    check(sm.step(observation: .init(ownerPresent: true, activeThreatCount: 0), at: 10.5) == .ownerClear, "主人回到屏幕前 -> 恢复 ownerClear")

    // 动态帧率节流器：平稳态 2.5 FPS vs 活跃态 ~9.1 FPS
    let throttler = AdaptiveFrameThrottler(config: cfg)
    let idleFPS = throttler.targetFPS(state: .ownerClear, hasPendingVerification: false)
    let activeFPS = throttler.targetFPS(state: .peepingSuspected(strangerCount: 1), hasPendingVerification: true)
    check(idleFPS >= 2.0 && idleFPS <= 3.0, String(format: "平稳态目标帧率在 2–3 FPS (实际=%.2f)", idleFPS))
    check(activeFPS >= 8.0 && activeFPS <= 10.0, String(format: "活跃态目标帧率在 8–10 FPS (实际=%.2f)", activeFPS))
    check(throttler.shouldProcess(at: 0.0, state: .ownerClear, hasPendingVerification: false), "首帧放行")
    check(!throttler.shouldProcess(at: 0.2, state: .ownerClear, hasPendingVerification: false), "平稳态 0.2s < 0.4s 节流丢弃")
    check(throttler.shouldProcess(at: 0.2, state: .peepingSuspected(strangerCount: 1), hasPendingVerification: true), "切到活跃态 0.2s >= 0.11s 立即放行")
}

// ==============================================================================
// 5. OwnerProfileStore 模板读写与权限校验
// ==============================================================================
print("== 5b. 自动学习（FaceTemplateLearner）==")
do {
    func unit(_ v: [Float]) -> [Float] { FaceEmbedder.l2Normalize(v)! }
    let anchor = ReferenceEmbedding(id: UUID(), label: "正面", vector: [1, 0, 0, 0])
    let now = Date()
    func sample(_ v: [Float], q: Float = 0.6, yaw: Double = 0, faces: Int = 1, shielding: Bool = false) -> FaceLearningSample {
        FaceLearningSample(embedding: v, quality: q, yaw: yaw, pitch: 0, faceCount: faces, isShielding: shielding)
    }
    func decide(_ s: FaceLearningSample, learned: [FaceTemplate] = [], last: Date? = nil) -> FaceLearningDecision {
        FaceTemplateLearner.decide(sample: s, anchors: [anchor], learned: learned, lastLearnedAt: last, now: now)
    }
    func isSkip(_ d: FaceLearningDecision) -> Bool { if case .skip = d { return true }; return false }

    let mid = unit([0.62, 0.78, 0, 0])   // 锚点分 0.62：认得出但不算稳，值得学
    check(isSkip(decide(sample(unit([0.95, 0.31, 0, 0])))), "锚点已覆盖（≥0.85）的样本不学")
    if case .add(_, nil) = decide(sample(mid)) { check(true, "锚点认可、高把握的新外观新增学习模板") }
    else { check(false, "锚点认可、高把握的新外观新增学习模板") }
    check(isSkip(decide(sample(unit([0.40, 0.92, 0, 0])))), "锚点分不足 0.50 的样本不学（防链式漂移）")
    check(isSkip(decide(sample(mid, q: 0.3))), "画质不足不学")
    check(isSkip(decide(sample(mid, yaw: 0.5))), "侧脸不学")
    check(isSkip(decide(sample(mid, faces: 2))), "画面里有别人时不学")
    check(isSkip(decide(sample(mid, shielding: true))), "遮挡期间不学")
    check(isSkip(decide(sample(mid), last: now.addingTimeInterval(-30))), "两分钟内不重复学习")

    let learnedT = FaceTemplate(role: .learned, label: "自动学习", embedding: mid, captureQuality: 0.6,
                                modelIdentifier: "test_v1", updatedAt: now.addingTimeInterval(-600), updateCount: 1)
    let near = unit([0.60, 0.79, 0.1, 0])
    if case .merge(let id, let v) = decide(sample(near), learned: [learnedT]) {
        check(id == learnedT.id && FaceEmbedder.cosineSimilarity(v, anchor.vector) >= 0.5,
              "相近样本合并进已有学习模板，且仍贴近锚点")
    } else { check(false, "相近样本合并进已有学习模板，且仍贴近锚点") }

    let full = (0..<3).map { i in
        FaceTemplate(role: .learned, label: "自动学习",
                     embedding: unit([0.7, 0, 0.71, 0].enumerated().map { $0.offset == 3 ? Float(i) * 0.3 : $0.element }),
                     captureQuality: 0.6, modelIdentifier: "test_v1",
                     updatedAt: now.addingTimeInterval(-Double(1000 * (i + 1))), updateCount: 1)
    }
    if case .add(_, let replacing) = decide(sample(mid), learned: full) {
        check(replacing == full[2].id, "学习模板已满时替换最久没更新的")
    } else { check(false, "学习模板已满时替换最久没更新的") }

    // 「这是我」纠正：门槛放宽到 0.35，仍拒绝明显不像的人，且不受两分钟间隔限制
    let relaxed = FaceLearningPolicy().relaxedForUserConfirmation()
    func decideConfirmed(_ s: FaceLearningSample) -> FaceLearningDecision {
        FaceTemplateLearner.decide(sample: s, anchors: [anchor], learned: [], lastLearnedAt: now.addingTimeInterval(-5),
                                   now: now, policy: relaxed)
    }
    let weak = unit([0.40, 0.92, 0, 0])   // 锚点分 0.40：平时没认出，验证后可以学
    check(!isSkip(decideConfirmed(sample(weak, q: 0.38))), "「这是我」验证后：锚点分 0.40、画质 0.38 的样本可以学")
    check(isSkip(decideConfirmed(sample(unit([0.2, 0.98, 0, 0])))), "「这是我」验证后：锚点分 0.20 的脸（多半是别人）仍不学")
    check(isSkip(decideConfirmed(sample(weak, faces: 2))), "「这是我」验证后：画面里不止一张脸仍不学")

    // 追踪器：改认后整条轨迹算主人、不再比对
    let ct = FaceIoUTracker()
    _ = ct.update(boxes: [CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)], at: 0)
    let cid = ct.tracks[0].id
    ct.recordVerification(trackID: cid, isOwner: false, score: 0.3, embedding: [1, 0, 0, 0],
                          staticEmbeddingSimilarityThreshold: 0.9, at: 0)
    let changed = ct.confirmNonOwnersAsOwner()
    check(changed.count == 1 && ct.track(id: cid)?.isOwner == true && ct.track(id: cid)?.confirmedByUser == true,
          "「这是我」把没认出的轨迹改认成主人")
    check(ct.track(id: cid)?.needsEmbedding(at: 100, ownerReverifyInterval: 4) == false, "改认后的轨迹不再复核")
    check(ct.confirmNonOwnersAsOwner().isEmpty, "已是主人的轨迹不重复改认")

    // 存储：学习、重置、重录正面
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lc-learn-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try OwnerProfileStore(backend: .file(url))
    _ = try store.addTemplate(embedding: [1, 0, 0, 0], role: .primary, label: "正面", modelIdentifier: "test_v1")
    try store.applyLearning(.add(vector: mid, replacing: nil), modelIdentifier: "test_v1", quality: 0.6)
    check(store.learnedTemplates(matchingModel: "test_v1").count == 1
          && store.anchorEmbeddings(matchingModel: "test_v1").count == 1, "学习模板与锚点分开存取")
    check(store.referenceEmbeddings(matchingModel: "test_v1").count == 2, "比对时学习模板一起参与")
    try store.clearLearned()
    check(store.learnedTemplates(matchingModel: "test_v1").isEmpty
          && store.anchorEmbeddings(matchingModel: "test_v1").count == 1, "重置自动学习只清学习模板")
    try store.applyLearning(.add(vector: mid, replacing: nil), modelIdentifier: "test_v1", quality: 0.6)
    _ = try store.addTemplate(embedding: [0.9, 0.1, 0, 0], role: .primary, label: "正面", modelIdentifier: "test_v1")
    check(store.learnedTemplates(matchingModel: "test_v1").isEmpty, "重录正面时作废旧锚点下学到的模板")
}

print("== 5c. 转头录入覆盖（EnrollmentPoseCoverage）==")
do {
    func lm(noseX: CGFloat, noseY: CGFloat) -> FivePointLandmarks {
        FivePointLandmarks(leftEye: CGPoint(x: 100, y: 100), rightEye: CGPoint(x: 200, y: 100),
                           noseTip: CGPoint(x: 150 + noseX * 100, y: 160 + noseY * 100),
                           leftMouth: CGPoint(x: 115, y: 210), rightMouth: CGPoint(x: 185, y: 210))
    }
    let frontal = EnrollmentPoseCoverage.rawNoseOffset(lm(noseX: 0, noseY: 0))!
    check(abs(frontal.x) < 1e-9 && abs(frontal.y - 0.6) < 1e-9, "鼻尖偏移按眼距归一化")

    var cov = EnrollmentPoseCoverage(centerTarget: 4, requiredSegments: 8, minimumSegmentsOnTimeout: 4)
    let e: [Float] = [1, 0, 0, 0]
    check(cov.classify(raw: CGPoint(x: 0.3, y: 0.6), yaw: nil, pitch: nil) == .notOnRing, "正面阶段：侧着脸不算正面")
    check(cov.classify(raw: frontal, yaw: 0.4, pitch: 0) == .notOnRing, "正面阶段：Vision 头姿偏大也不算正面")
    for _ in 0..<4 { cov.record(cov.classify(raw: frontal, yaw: 0, pitch: 0), raw: frontal, embedding: e, quality: 0.6) }
    check(cov.isCenterDone && cov.baseline == frontal, "正面采满后用平均鼻尖偏移定基准")

    // 原图鼻尖往右 = 用户往自己左边转；镜像预览里在屏幕左边，应点亮左侧（第 6 段）
    check(cov.classify(raw: CGPoint(x: 0.3, y: 0.6), yaw: nil, pitch: nil) == .segment(6), "向左转点亮屏幕左侧")
    check(cov.classify(raw: CGPoint(x: -0.3, y: 0.6), yaw: nil, pitch: nil) == .segment(0), "向右转点亮屏幕右侧")
    check(cov.classify(raw: CGPoint(x: 0, y: 0.3), yaw: nil, pitch: nil) == .segment(3), "抬头（鼻尖在图里上移）点亮上方")
    check(cov.classify(raw: CGPoint(x: 0.05, y: 0.6), yaw: nil, pitch: nil) == .notOnRing, "转得不够不算")
    check(cov.classify(raw: CGPoint(x: 1.2, y: 0.6), yaw: nil, pitch: nil) == .notOnRing, "偏移大到不可信不算")

    for (i, seg) in [0, 1, 3, 5].enumerated() {
        let angle = Double(seg) * Double.pi / 6
        let raw = CGPoint(x: 0 - 0.3 * cos(angle), y: 0.6 - 0.3 * sin(angle))
        check(cov.record(cov.classify(raw: raw, yaw: nil, pitch: nil), raw: raw, embedding: e, quality: 0.4),
              "第 \(i + 1) 个方向段采样")
    }
    let dup = CGPoint(x: -0.3, y: 0.6)
    check(!cov.record(cov.classify(raw: dup, yaw: nil, pitch: nil), raw: dup, embedding: e, quality: 0.4), "同一段不重复采")
    check(!cov.isComplete && cov.isAcceptableOnTimeout, "采到 4 段：未完成，但超时可以保存")
    let labels = cov.templates(label: "正面").map(\.label)
    check(labels == ["正面", "正面·向右", "正面·抬头", "正面·向左"], "模板：正面一条加每个采到的方向一条")

    let frontOnly = EnrollmentPoseCoverage(centerTarget: 5, requiredSegments: 0)
    check(frontOnly.coveredSegments.isEmpty && !frontOnly.isComplete, "只录正面：没有圆环")
}

print("== 5. OwnerProfileStore 持久化 ==")
do {
    let tmpURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("lockcurtain-owner-selftest-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmpURL) }

    let store = try OwnerProfileStore(backend: .file(tmpURL))
    let t1 = try store.addTemplate(embedding: [3, 4, 0, 0], role: .primary, label: "正面", modelIdentifier: "test_v1")
    _ = try store.addTemplate(embedding: [0, 3, 4, 0], role: .alternate, label: "戴眼镜", modelIdentifier: "test_v1")

    check(approx(Double(FaceEmbedder.l2Norm(t1.embedding)), 1.0, tol: 1e-5), "保存时自动完成 L2 归一化")
    let attrs = try FileManager.default.attributesOfItem(atPath: tmpURL.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    check(perms == 0o600, String(format: "模板文件权限为 0600 (实际=%o)", perms))

    // 重复录同名备用模板：替换旧的，不追加
    _ = try store.addTemplate(embedding: [0, 3, 4, 0], role: .alternate, label: "戴眼镜", modelIdentifier: "test_v1")
    check(store.profile.templates.count == 2, "同名备用模板重复录入时替换而不追加")

    let reloaded = try OwnerProfileStore(backend: .file(tmpURL))
    check(reloaded.profile.templates.count == 2, "重新加载保留 Primary + Alternate 多模板")

    let match = FaceEmbedder.matchOwner(
        embedding: [0, 0.6, 0.8, 0],
        against: reloaded.referenceEmbeddings(matchingModel: "test_v1"),
        threshold: 0.9
    )
    check(match.isOwner && match.matchedTemplateLabel == "戴眼镜", "多模板比对精准命中 Alternate 模板")

    var dimMismatchCaught = false
    do {
        _ = try reloaded.addTemplate(embedding: [1, 2], role: .alternate, label: "错误维度", modelIdentifier: "test_v1")
    } catch OwnerProfileStoreError.dimensionMismatch {
        dimMismatchCaught = true
    }
    check(dimMismatchCaught, "拒绝写入维度不一致的特征向量")

    try reloaded.clearAll()
    check(!FileManager.default.fileExists(atPath: tmpURL.path), "clearAll 删除落盘文件")
}

// ==============================================================================
// 6. 真实 CoreML ANE 推理 + 真实人脸余弦相似度与端到端管线验证
// ==============================================================================
print("== 6. CoreML ANE 真实推理验证 ==")
do {
    let modelPath = "\(FileManager.default.currentDirectoryPath)/Models/FaceEmbedder_w600k_mbf.mlmodelc"
    if FileManager.default.fileExists(atPath: modelPath) {
        let embedder = try FaceEmbedder(modelURL: URL(fileURLWithPath: modelPath), computeUnits: .all)
        let pbA = makeSyntheticBuffer(seed: 1)
        let pbB = makeSyntheticBuffer(seed: 2)

        let vA1 = try embedder.extractEmbedding(from: pbA)
        let vA2 = try embedder.extractEmbedding(from: pbA)
        let vB = try embedder.extractEmbedding(from: pbB)

        check(vA1.count == 512, "CoreML 模型输出维度为 512 (实际=\(vA1.count))")
        check(approx(Double(FaceEmbedder.l2Norm(vA1)), 1.0, tol: 1e-4), "ANE 输出完成 L2 归一化 (norm=\(FaceEmbedder.l2Norm(vA1)))")
        check(FaceEmbedder.cosineSimilarity(vA1, vA2) > 0.9999, "同帧重复 ANE 推理确定性一致")
        check(FaceEmbedder.cosineSimilarity(vA1, vB) < 0.99, "不同输入产生可区分特征向量")

        // 若本地存在公开测试人脸图，则跑完整端到端（Vision + Umeyama + ANE + 状态机）验证
        let faceDir = "\(FileManager.default.currentDirectoryPath)/.cache/test-faces"
        if let obama1 = loadImage("\(faceDir)/obama.jpg"),
           let obama2 = loadImage("\(faceDir)/obama2.jpg"),
           let biden = loadImage("\(faceDir)/biden.jpg"),
           let twoPeople = loadImage("\(faceDir)/two_people.jpg") {
            let aligner = FaceAligner()
            func emb(_ img: CGImage) throws -> [Float] {
                let faces = try aligner.detectFaces(in: img)
                let primary = faces.max(by: { $0.widthRatio < $1.widthRatio })!
                let aligned = aligner.alignFace(in: img, face: primary)!
                return try embedder.extractEmbedding(from: aligned)
            }
            let eO1 = try emb(obama1)
            let eO2 = try emb(obama2)
            let eB = try emb(biden)
            let sameSim = FaceEmbedder.cosineSimilarity(eO1, eO2)
            let diffSim = FaceEmbedder.cosineSimilarity(eO1, eB)
            check(sameSim > 0.60, String(format: "真实人脸同人不同角度余弦相似度 > 0.60 (实际=%.4f)", sameSim))
            check(diffSim < 0.25, String(format: "真实人脸不同人余弦相似度 < 0.25 (实际=%.4f)", diffSim))

            let tmpProfile = FileManager.default.temporaryDirectory
                .appendingPathComponent("lockcurtain-e2e-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tmpProfile) }
            let store = try OwnerProfileStore(backend: .file(tmpProfile))
            try store.addTemplate(embedding: eO1, role: .primary, label: "主人正面", modelIdentifier: "w600k_mbf_v1")

            let engine = VisionGuardEngine(aligner: aligner, embedder: embedder, profileStore: store)
            let d0 = engine.processImage(obama2, timestamp: 0.0)
            // 旁人第一次比对失败只进入复核，不算威胁（单帧失手不会让遮罩闪一下）
            let dV = engine.processImage(twoPeople, timestamp: 0.3)
            let d1 = engine.processImage(twoPeople, timestamp: 0.5)
            let d2 = engine.processImage(twoPeople, timestamp: 1.0)
            let d3 = engine.processImage(obama2, timestamp: 1.5)
            let d4 = engine.processImage(obama2, timestamp: 3.5)

            check(d0.state == .ownerClear && d0.ownerPresent, "端到端回放：仅主人 -> ownerClear")
            check(dV.activeThreatCount == 0 && dV.faces.contains { $0.disposition == .verifying } && dV.ownerPresent,
                  "端到端回放：旁人首次比对失败 -> 复核中，不算威胁，主人仍在")
            check(d1.state.isPeepingSuspected && d1.activeThreatCount == 1, "端到端回放：连续第 2 次比对失败 -> peepingSuspected")
            check(d2.state.isPeepingConfirmed && d2.inferenceCount == 0, "端到端回放：威胁持续 0.5s -> peepingConfirmed 且命中 IoU 身份缓存")
            check(d3.state.isPeepingConfirmed, "端到端回放：旁人刚离开 -> 慢放保持 peepingConfirmed")
            check(d4.state == .ownerClear, "端到端回放：旁人离开满 2.0s -> 恢复 ownerClear")

            // ==================================================================
            // 7. 全链路端到端联调：VisionGuardEngine → VisionGuardAdapter → AntiPeepCoordinator → MockOverlaySink
            // ==================================================================
            print("== 7. 端到端联调（Engine → Adapter → Coordinator → MockOverlaySink）==")
            @MainActor
            final class DeterministicScheduler: AntiPeepScheduler {
                private struct Item {
                    let id: Int
                    let fireAt: TimeInterval
                    var cancelled: Bool
                    let block: @MainActor () -> Void
                }
                private(set) var nowSeconds: TimeInterval = 0
                private var nextID = 0
                private var items: [Item] = []
                var now: Date { Date(timeIntervalSince1970: 1_700_000_000 + nowSeconds) }
                func schedule(after delay: TimeInterval, _ block: @escaping @MainActor () -> Void) -> () -> Void {
                    nextID += 1
                    let id = nextID
                    items.append(Item(id: id, fireAt: nowSeconds + max(0, delay), cancelled: false, block: block))
                    return { [weak self] in
                        guard let self else { return }
                        if let i = self.items.firstIndex(where: { $0.id == id }) { self.items[i].cancelled = true }
                    }
                }
                func advance(by delta: TimeInterval) {
                    let target = nowSeconds + delta
                    while true {
                        items.removeAll { $0.cancelled }
                        guard let idx = items.indices
                            .filter({ items[$0].fireAt <= target + 1e-9 })
                            .min(by: { items[$0].fireAt < items[$1].fireAt }) else { break }
                        let item = items.remove(at: idx)
                        nowSeconds = max(nowSeconds, item.fireAt)
                        item.block()
                    }
                    nowSeconds = target
                }
            }

            @MainActor
            final class MockOverlaySink: AntiPeepOverlaySink {
                private(set) var history: [AntiPeepPresentation] = []
                var latest: AntiPeepPresentation { history.last ?? .hidden }
                func applyPeekingPresentation(_ presentation: AntiPeepPresentation, policy: AntiPeepPolicy) {
                    history.append(presentation)
                }
            }

            await MainActor.run {
                engine.resetState(at: 0.0)
                let adapter = VisionGuardAdapter(engine: engine)
                let sched = DeterministicScheduler()
                let sink = MockOverlaySink()
                var policy = AntiPeepPolicy.default
                policy.exitDebounce = 0.2
                let coordinator = AntiPeepCoordinator(policy: policy, now: { sched.now }, scheduler: sched)
                coordinator.overlaySink = sink
                coordinator.attach(source: adapter)

                check(!adapter.isGuardWanted && !adapter.isCameraRunning, "默认安全关闭：未主动开启时不启动摄像头")

                // 帧 0：仅主人清晰
                _ = adapter.processOfflineImage(obama2, timestamp: 0.0)
                check(adapter.state == .ownerClear, "联调 t=0.0s：仅主人 -> adapter.state == .ownerClear")
                check(coordinator.phase == .monitoring && !sink.latest.isActive, "联调 t=0.0s：画面清晰，未拉起遮罩")

                // 帧 1：出现陌生人第 1 帧 -> peepingSuspected
                _ = adapter.processOfflineImage(twoPeople, timestamp: 0.3)
                check(adapter.state == .ownerClear && !sink.latest.isActive, "联调 t=0.3s：陌生人首次比对失败只复核，不拉遮罩")

                _ = adapter.processOfflineImage(twoPeople, timestamp: 0.5)
                check(adapter.state == .peepingSuspected(strangerCount: 1), "联调 t=0.5s：连续第 2 次失败 -> peepingSuspected(1)")

                // 帧 2：持续陌生人看屏 -> peepingConfirmed -> 自动拉起 .peeking 实时模糊
                _ = adapter.processOfflineImage(twoPeople, timestamp: 1.0)
                check(adapter.state.isPeepingConfirmed && adapter.state.strangerCount == 1, "联调 t=1.0s：连续确认 -> peepingConfirmed(1)")
                check(coordinator.phase == .shielding, "联调 t=1.0s：协调器进入 shielding")
                check(sink.latest.isActive && sink.latest.isBlurred && sink.latest.blurRadius == 40.0,
                      "联调 t=1.0s：MockOverlaySink 收到实时模糊指令 (radius=40, text=\(sink.latest.statusText))")

                // 帧 3：陌生人刚离开 -> 引擎慢放窗口内保持模糊
                _ = adapter.processOfflineImage(obama2, timestamp: 1.5)
                check(adapter.state.isPeepingConfirmed && sink.latest.isBlurred, "联调 t=1.5s：陌生人刚离开，慢放窗口内保持模糊")

                // 帧 4：陌生人离开满 2.0s -> 引擎恢复 ownerClear -> 协调器经 exitDebounce 自动恢复清晰
                _ = adapter.processOfflineImage(obama2, timestamp: 3.5)
                check(adapter.state == .ownerClear, "联调 t=3.5s：引擎慢放结束 -> ownerClear")
                sched.advance(by: 0.25)
                check(coordinator.phase == .monitoring && !sink.latest.isActive && !sink.latest.isBlurred,
                      "联调 t=3.5s+0.25s：经滞回防抖自动撤下模糊恢复清晰")

                // 验证状态字典包含完整观测指标
                let status = adapter.statusDictionary()
                let tplCount = status["templateCount"] as? Int ?? -1
                let vState = status["visionState"] as? String ?? ""
                let faceCount = status["lastFaceCount"] as? Int ?? -1
                let ownerScore = status["lastOwnerScore"] as? Double ?? -1
                check(tplCount == 1 && vState == "ownerClear" && faceCount == 1 && ownerScore > 0.60,
                      String(format: "状态快照完整 (templates=%d, state=%@, faces=%d, score=%.3f)", tplCount, vState, faceCount, ownerScore))

                // 验证调试诊断增强字段（身份标签、威胁标记、过滤原因、实测 FPS）
                if let lastDiag = adapter.latestDiagnostics, let ownerFace = lastDiag.faces.first {
                    check(ownerFace.identityLabel == "主人" && !ownerFace.isThreat && ownerFace.filterReason == nil,
                          "诊断人脸框元数据正确 (owner)")
                    check(lastDiag.measuredFPS > 0, String(format: "诊断包含实测 FPS (%.2f)", lastDiag.measuredFPS))
                }
                check(FaceDisposition.peepingThreat.isThreat && FaceDisposition.peepingThreat.identityLabel == "陌生人",
                      "威胁人脸 disposition 元数据正确")
                check(FaceDisposition.ignoredHeadPose.filterReason == "侧头/未看屏"
                      && FaceDisposition.ignoredTooSmall.filterReason == "过小/远景"
                      && FaceDisposition.ignoredStaticBackground.filterReason == "静态背景",
                      "忽略人脸过滤原因文案完整")

                // 验证锁屏/休眠状态切换不误拉摄像头
                adapter.handleScreenLocked()
                check(adapter.isSuspendedBySystem && adapter.state == .idle && !adapter.isCameraRunning, "锁屏事件置为系统暂停且摄像头关闭")
                adapter.handleScreenUnlocked()
                check(!adapter.isSuspendedBySystem && !adapter.isCameraRunning, "未开启防偷窥时解锁不误启动摄像头")
            }
        } else {
            print("  SKIP 未找到 .cache/test-faces/ 公开测试图，跳过真实人像相似度回放")
        }
    } else {
        print("  SKIP 未找到 \(modelPath)，跳过真实 CoreML ANE 推理测试（运行 ./scripts/fetch-face-model.sh 可生成）")
    }
}

print(failures == 0 ? "\n全部通过" : "\n失败 \(failures) 项")
exit(failures == 0 ? 0 : 1)
