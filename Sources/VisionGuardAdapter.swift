// VisionGuardAdapter.swift —— VisionGuardEngine 与 AntiPeepCoordinator 的桥接适配器
//
// [INPUT]: 依赖 AppKit、AVFoundation、VisionGuardEngine、FaceAligner、FaceEmbedder、OwnerProfileStore、AntiPeepTypes
// [OUTPUT]: 导出 VisionGuardAdapterError、EnrollmentFrameFeedback、EnrollmentPoseCoverage、VisionGuardAdapter
// [POS]: 实现 VisionGuardSource，将后台相机/ANE 管线安全桥接到 MainActor；提供按需懒加载、锁屏/休眠停机、
//        可视化交互面容录入（带预览会话与逐帧反馈及取消）、零开销可开关调试诊断回调及调试用人脸小图导出；
//        模型不随发布包分发，按 App 包 → ~/Library/Application Support/LockCurtain/Models/ → 源码 Models/ 的顺序查找
// [PROTOCOL]: Update this header on change, then check GEMINI.md

import AppKit
import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

// ============================================================================
// MARK: - 适配器错误定义
// ============================================================================

public enum VisionGuardAdapterError: Error, LocalizedError {
    case modelMissing(expectedPath: String)
    case noOwnerEnrolled
    case alreadyEnrolling
    case cameraPermissionDenied(AVAuthorizationStatus)
    case noCameraAvailable
    case failedToConfigureSession
    case enrollmentTimeout(collected: Int, target: Int)
    case enrollmentCancelled
    case cameraNotRunning

    public var errorDescription: String? {
        switch self {
        case .modelMissing(let path):
            return "未找到人脸识别模型（\(path)）。模型不随 App 分发，请在源码仓库根目录运行 ./scripts/fetch-face-model.sh，它会装到 \(VisionGuardAdapter.userModelURL.path)。"
        case .noOwnerEnrolled:
            return "尚未录入主人面容，请先点击「录入主人面容（正面）」后再开启视觉防偷窥。"
        case .alreadyEnrolling:
            return "正在录入主人面容，请等待当前采样完成。"
        case .cameraPermissionDenied:
            return "未获得摄像头权限，请到「系统设置 → 隐私与安全性 → 相机」允许本应用访问摄像头。"
        case .noCameraAvailable:
            return "未检测到可用的前置摄像头。"
        case .failedToConfigureSession:
            return "无法初始化摄像头视频采集管线。"
        case .enrollmentTimeout(let collected, let target):
            return "面容录入超时（仅采集到 \(collected)/\(target) 帧）。请保持光线充足、画面中只有你本人，先正对镜头，再慢慢转头画圈后重试。"
        case .enrollmentCancelled:
            return "已取消面容录入。"
        case .cameraNotRunning:
            return "视觉防偷窥的摄像头没有在运行，请先开启。"
        }
    }
}

/// 录入过程中每一帧的实时视觉反馈（供 FaceEnrollWindow 叠画人脸框、转头圆环与引导文案）
public struct EnrollmentFrameFeedback: Sendable, Equatable {
    /// 归一化人脸框（左上角原点 0...1）
    public let faceBoxes: [CGRect]
    public let faceCount: Int
    public let latestQuality: Float?
    public let guidanceText: String
    public let isAcceptableFrame: Bool
    /// 正面已采几帧 / 要几帧
    public let centerCollected: Int
    public let centerTarget: Int
    /// 圆环每段是否已采到（长度 EnrollmentPoseCoverage.segmentCount；只录正面时为空）
    public let coveredSegments: [Bool]
    public let requiredSegments: Int
    /// 当前头部朝向在镜像预览里的偏移（x 向右、y 向上，单位约为眼距）；还没定基准或没看到脸时为 nil
    public let headOffset: CGPoint?

    public var collectedSegments: Int { coveredSegments.filter { $0 }.count }
    /// 0...1 总进度
    public var progress: Double {
        let total = centerTarget + requiredSegments
        guard total > 0 else { return 0 }
        return Double(min(centerCollected, centerTarget) + min(collectedSegments, requiredSegments)) / Double(total)
    }
}

// ============================================================================
// MARK: - 录入头部姿态覆盖（像 Face ID 一样转头画圈）
// ============================================================================

/// 先正对镜头采几帧定基准，再转头画圈，圆环每段采一帧。
/// 朝向用 5 点关键点算：鼻尖相对双眼中点的偏移 ÷ 眼距，减去正对时的基准。
/// 不用 Vision 的 yaw / pitch 定方向：它们的正负约定没有文档保证，而鼻尖偏移和预览画面天然一致。
/// 纯值类型，不碰摄像头，自测直接覆盖
public struct EnrollmentPoseCoverage: Sendable {
    public static let segmentCount = 12
    /// 正面要采几帧
    public let centerTarget: Int
    /// 圆环至少要采到几段；0 表示只录正面
    public let requiredSegments: Int
    /// 超时时正面采满、圆环采到这么多段也算录入成功（转不到头的方向不强求）
    public let minimumSegmentsOnTimeout: Int
    /// 正对的判定：鼻尖水平偏移（眼距比例）与 Vision 头姿绝对值上限（弧度，只看大小不看正负）
    public var centerMaxNoseX = 0.12
    public var centerMaxYaw = 0.22
    public var centerMaxPitch = 0.28
    /// 相对基准的偏移落在这个区间才算转到了某个方向；更大多半是关键点失准
    public var ringRadius: ClosedRange<Double> = 0.14...0.70

    public private(set) var baseline: CGPoint?
    private var centerRaw: [CGPoint] = []
    public private(set) var centerSamples: [(embedding: [Float], quality: Float)] = []
    public private(set) var segmentSamples: [Int: (embedding: [Float], quality: Float)] = [:]

    public init(centerTarget: Int, requiredSegments: Int, minimumSegmentsOnTimeout: Int? = nil) {
        self.centerTarget = max(1, centerTarget)
        self.requiredSegments = min(max(0, requiredSegments), Self.segmentCount)
        self.minimumSegmentsOnTimeout = min(minimumSegmentsOnTimeout ?? self.requiredSegments, self.requiredSegments)
    }

    public enum Bin: Equatable {
        /// 正对镜头（定基准阶段）
        case center
        /// 转到了圆环的第 i 段（0 = 屏幕右方，逆时针递增）
        case segment(Int)
        /// 已转向但幅度不够，或幅度大到不可信
        case notOnRing
    }

    public var isCenterDone: Bool { centerSamples.count >= centerTarget }
    public var isComplete: Bool { isCenterDone && segmentSamples.count >= requiredSegments }
    public var isAcceptableOnTimeout: Bool { isCenterDone && segmentSamples.count >= minimumSegmentsOnTimeout }
    public var coveredSegments: [Bool] {
        requiredSegments == 0 ? [] : (0..<Self.segmentCount).map { segmentSamples[$0] != nil }
    }

    /// 鼻尖相对双眼中点的偏移（图像坐标，左上原点，单位为眼距）
    public static func rawNoseOffset(_ lm: FivePointLandmarks) -> CGPoint? {
        let iod = hypot(lm.rightEye.x - lm.leftEye.x, lm.rightEye.y - lm.leftEye.y)
        guard iod > 1 else { return nil }
        let midX = (lm.leftEye.x + lm.rightEye.x) / 2
        let midY = (lm.leftEye.y + lm.rightEye.y) / 2
        return CGPoint(x: (lm.noseTip.x - midX) / iod, y: (lm.noseTip.y - midY) / iod)
    }

    /// 相对基准、换算到镜像预览的偏移：预览左右镜像，x 取反；图像 y 向下、屏幕 y 向上，y 也取反
    public func screenOffset(raw: CGPoint) -> CGPoint? {
        guard let baseline else { return nil }
        return CGPoint(x: -(raw.x - baseline.x), y: -(raw.y - baseline.y))
    }

    public func classify(raw: CGPoint, yaw: Double?, pitch: Double?) -> Bin {
        if !isCenterDone {
            let frontal = abs(raw.x) <= centerMaxNoseX
                && abs(yaw ?? 0) <= centerMaxYaw && abs(pitch ?? 0) <= centerMaxPitch
            return frontal ? .center : .notOnRing
        }
        guard let offset = screenOffset(raw: raw) else { return .notOnRing }
        let r = hypot(offset.x, offset.y)
        guard ringRadius.contains(r) else { return .notOnRing }
        let width = 2 * Double.pi / Double(Self.segmentCount)
        var angle = atan2(offset.y, offset.x) + width / 2
        if angle < 0 { angle += 2 * .pi }
        return .segment(Int(angle / width) % Self.segmentCount)
    }

    /// 记一帧样本，返回是否被采用（正面没采满时只收正面；每段只收第一帧）
    @discardableResult
    public mutating func record(_ bin: Bin, raw: CGPoint, embedding: [Float], quality: Float) -> Bool {
        switch bin {
        case .center where !isCenterDone:
            centerSamples.append((embedding, quality))
            centerRaw.append(raw)
            if isCenterDone {
                let n = CGFloat(centerRaw.count)
                baseline = CGPoint(x: centerRaw.map(\.x).reduce(0, +) / n, y: centerRaw.map(\.y).reduce(0, +) / n)
            }
            return true
        case .segment(let i) where isCenterDone && requiredSegments > 0 && segmentSamples[i] == nil:
            segmentSamples[i] = (embedding, quality)
            return true
        default:
            return false
        }
    }

    /// 方向分组：屏幕右、上、左、下各占 3 段（镜像预览里的方向就是用户自己的方向）
    public static let directionGroups: [(suffix: String, segments: Set<Int>)] = [
        ("向右", [11, 0, 1]), ("抬头", [2, 3, 4]), ("向左", [5, 6, 7]), ("低头", [8, 9, 10]),
    ]

    /// 要保存的模板：正面一条，加上每个采到样本的方向一条（各自按画质加权平均）
    public func templates(label: String) -> [(label: String, embedding: [Float], quality: Float)] {
        var result: [(String, [Float], Float)] = []
        if let center = Self.weightedMean(centerSamples) { result.append((label, center.0, center.1)) }
        for group in Self.directionGroups {
            let samples = group.segments.sorted().compactMap { segmentSamples[$0] }
            if let mean = Self.weightedMean(samples) { result.append(("\(label)·\(group.suffix)", mean.0, mean.1)) }
        }
        return result
    }

    private static func weightedMean(_ samples: [(embedding: [Float], quality: Float)]) -> ([Float], Float)? {
        guard let dim = samples.first?.embedding.count else { return nil }
        var mean = [Float](repeating: 0, count: dim)
        var weightSum: Float = 0
        for s in samples {
            let w = max(0.1, s.quality)
            weightSum += w
            for i in 0..<dim { mean[i] += s.embedding[i] * w }
        }
        return (mean.map { $0 / weightSum }, samples.map(\.quality).reduce(0, +) / Float(samples.count))
    }
}

// ============================================================================
// MARK: - 录入采样委托
// ============================================================================

private final class OwnerEnrollmentCollector: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let aligner: FaceAligner
    private let embedder: FaceEmbedder
    private let onProgress: (EnrollmentPoseCoverage) -> Void
    private let onFeedback: ((EnrollmentFrameFeedback) -> Void)?
    private let onComplete: (EnrollmentPoseCoverage) -> Void

    /// 只在 enrollQueue 上读写（超时回调也排在同一队列）
    private(set) var coverage: EnrollmentPoseCoverage
    private var lastCenterCaptureAt: TimeInterval = 0
    private var lastFeedbackAt: TimeInterval = 0
    private var finished = false
    /// 正面样本间隔：连拍几帧几乎一样，隔开一点才有信息量
    private static let centerSpacing: TimeInterval = 0.3
    private static let feedbackInterval: TimeInterval = 0.06
    /// 转头时侧脸的抓拍质量天然偏低，门槛比正面低一些
    private static let centerMinQuality: Float = 0.35
    private static let ringMinQuality: Float = 0.25

    init(
        aligner: FaceAligner,
        embedder: FaceEmbedder,
        coverage: EnrollmentPoseCoverage,
        onProgress: @escaping (EnrollmentPoseCoverage) -> Void,
        onFeedback: ((EnrollmentFrameFeedback) -> Void)? = nil,
        onComplete: @escaping (EnrollmentPoseCoverage) -> Void
    ) {
        self.aligner = aligner
        self.embedder = embedder
        self.coverage = coverage
        self.onProgress = onProgress
        self.onFeedback = onFeedback
        self.onComplete = onComplete
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard !finished else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let shouldEmitUI = onFeedback != nil && (now - lastFeedbackAt) >= Self.feedbackInterval
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let faces = (try? aligner.detectFaces(in: pb)) ?? []
        let boxes = faces.map(\.topLeftBoundingBox)
        var headOffset: CGPoint?

        func emit(quality: Float?, text: String, acceptable: Bool) {
            guard shouldEmitUI, let onFeedback else { return }
            lastFeedbackAt = now
            onFeedback(EnrollmentFrameFeedback(
                faceBoxes: boxes,
                faceCount: faces.count,
                latestQuality: quality,
                guidanceText: text,
                isAcceptableFrame: acceptable,
                centerCollected: coverage.centerSamples.count,
                centerTarget: coverage.centerTarget,
                coveredSegments: coverage.coveredSegments,
                requiredSegments: coverage.requiredSegments,
                headOffset: headOffset
            ))
        }

        guard faces.count == 1, let face = faces.first else {
            emit(quality: nil, text: faces.isEmpty ? "未检测到人脸，请正对镜头" : "检测到 \(faces.count) 张脸，请保持单人入镜",
                 acceptable: false)
            return
        }
        // 录入不传 detailFor，每张脸都有质量分与关键点
        let quality = face.captureQuality ?? 0
        guard face.widthRatio >= 0.12 else {
            emit(quality: quality, text: "距离过远，请靠近摄像头", acceptable: false)
            return
        }
        guard let landmarks = face.landmarks, let raw = EnrollmentPoseCoverage.rawNoseOffset(landmarks) else {
            emit(quality: quality, text: "请正对镜头，确保双眼与嘴部清晰可见", acceptable: false)
            return
        }
        headOffset = coverage.screenOffset(raw: raw)
        let bin = coverage.classify(raw: raw, yaw: face.yaw, pitch: face.pitch)

        let ringPhase = coverage.isCenterDone
        let wanted: Bool
        switch bin {
        case .center:
            wanted = quality >= Self.centerMinQuality && now - lastCenterCaptureAt >= Self.centerSpacing
        case .segment(let i):
            wanted = quality >= Self.ringMinQuality && coverage.segmentSamples[i] == nil
        case .notOnRing:
            wanted = false
        }
        guard wanted else {
            if !ringPhase {
                let text: String
                if bin == .notOnRing {
                    text = "请正对镜头，看着画面中央"
                } else if quality < Self.centerMinQuality {
                    text = "画面清晰度偏低（\(Int((quality * 100).rounded()))%），请保持稳定与光线充足"
                } else {
                    text = "保持不动 \(coverage.centerSamples.count)/\(coverage.centerTarget)…"
                }
                emit(quality: quality, text: text, acceptable: bin == .center && quality >= Self.centerMinQuality)
            } else {
                emit(quality: quality, text: ringGuidance(), acceptable: true)
            }
            return
        }

        guard let aligned = aligner.alignFace(in: pb, face: face),
              let emb = try? embedder.extractEmbedding(from: aligned) else {
            emit(quality: quality, text: "请正对镜头，确保双眼与嘴部清晰可见", acceptable: false)
            return
        }
        guard coverage.record(bin, raw: raw, embedding: emb, quality: quality) else { return }
        if bin == .center { lastCenterCaptureAt = now }
        headOffset = coverage.screenOffset(raw: raw)
        onProgress(coverage)

        if coverage.isComplete {
            finished = true
            emit(quality: quality, text: "录入完成", acceptable: true)
            onComplete(coverage)
        } else {
            emit(quality: quality, text: coverage.isCenterDone ? ringGuidance() : "保持不动 \(coverage.centerSamples.count)/\(coverage.centerTarget)…",
                 acceptable: true)
        }
    }

    private func ringGuidance() -> String {
        let done = coverage.segmentSamples.count
        return done == 0 ? "慢慢转动头部，让圆环一圈都亮起来" : "继续转动头部画圈 \(done)/\(coverage.requiredSegments)"
    }
}

// ============================================================================
// MARK: - VisionGuardAdapter
// ============================================================================

/// 将 VisionGuardEngine 桥接到 AntiPeepCoordinator（VisionGuardSource），
/// 管理模型懒加载、摄像头生命周期、锁屏/休眠自动停启、以及主人面容异步建档。
@MainActor
public final class VisionGuardAdapter: VisionGuardSource {
    nonisolated public static let defaultModelName = "FaceEmbedder_w600k_mbf"

    // MARK: - VisionGuardSource

    public private(set) var state: VisionGuardState = .idle {
        didSet {
            if state != oldValue {
                onStateChange?(state)
                onStatusUpdate?()
            }
        }
    }

    public var onStateChange: ((VisionGuardState) -> Void)?

    // MARK: - 对外状态与回调

    /// 用户是否开启了视觉防偷窥总开关（启动默认关闭，绝不自动开摄像头）
    public private(set) var isGuardWanted = false
    /// AVCaptureSession 当前是否正在采集
    public private(set) var isCameraRunning = false
    /// 是否因系统锁屏而暂停摄像头
    public private(set) var isSuspendedByLock = false
    /// 是否因系统休眠而暂停摄像头
    public private(set) var isSuspendedBySleep = false
    /// 是否正在采集主人面容模板
    public private(set) var isEnrolling = false
    /// 录入进行中的状态文案
    public private(set) var enrollingProgress = ""
    /// 最近一次错误信息（便于状态查询与排查）
    public private(set) var lastError: String?
    /// 最近一帧视觉诊断快照
    public private(set) var latestDiagnostics: VisionFrameDiagnostics?

    /// 运行态或录入态变化回调（便于菜单栏刷新）
    public var onStatusUpdate: (() -> Void)?
    /// 每帧诊断订阅：AppDelegate 拿人脸位置给遮罩上的眼睛盯人（FaceGaze）
    public var onFrame: ((VisionFrameDiagnostics) -> Void)?
    /// 调试小窗每帧诊断订阅（关闭调试小窗时为 nil，零额外开销）
    public var onDebugDiagnostics: ((VisionFrameDiagnostics) -> Void)?

    /// 当前运行中的监测采集会话（供调试小窗直接挂 AVCaptureVideoPreviewLayer）
    public var activeCaptureSession: AVCaptureSession? { engine?.activeCaptureSession }
    public var currentCaptureAspectRatio: CGFloat { engine?.currentCaptureAspectRatio ?? (4.0 / 3.0) }

    public var isSuspendedBySystem: Bool { isSuspendedByLock || isSuspendedBySleep }

    // MARK: - 内部依赖

    public let profileStore: OwnerProfileStore
    public let modelURL: URL?
    public var config: VisionGuardConfig

    private let aligner: FaceAligner
    private var embedder: FaceEmbedder?
    /// 正在加载的模型：开启、唤醒、解锁、录入可能同时要模型，共用同一次加载，避免重复编译或建出两个 engine
    private var embedderLoadTask: Task<FaceEmbedder, Error>?
    private var engine: VisionGuardEngine?
    private var activeEnrollmentSession: AVCaptureSession?
    private var cancelActiveEnrollment: (() -> Void)?
    /// 录入期间用户已取消：摄像头会话还没就绪时 cancelActiveEnrollment 为空，靠这个标记在每个 await 之后收口
    private var enrollmentCancelRequested = false
    private var lifecycleObserversRegistered = false
    private var wakeResumeTask: Task<Void, Never>?

    private let cameraLifecycleQueue = DispatchQueue(
        label: "dev.local.lockcurtain.vision-guard.lifecycle",
        qos: .userInitiated
    )

    // MARK: - 初始化（零摄像头访问、零 CoreML 预加载）

    public init(
        profileStore: OwnerProfileStore? = nil,
        modelURL: URL? = nil,
        config: VisionGuardConfig = VisionGuardConfig(),
        aligner: FaceAligner = FaceAligner()
    ) {
        if let profileStore {
            self.profileStore = profileStore
        } else if let loaded = try? OwnerProfileStore(backend: .defaultApplicationSupportFile()) {
            self.profileStore = loaded
        } else {
            let fallbackURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("lockcurtain-owner-fallback.json")
            self.profileStore = (try? OwnerProfileStore(backend: .file(fallbackURL))) ?? {
                fatalError("无法初始化 OwnerProfileStore")
            }()
        }
        self.modelURL = modelURL ?? Self.resolveDefaultModelURL()
        self.config = config
        self.aligner = aligner
    }

    /// 供端到端自测注入已构造好的 VisionGuardEngine（不触碰系统摄像头与锁屏通知）
    public init(engine: VisionGuardEngine) {
        self.profileStore = engine.profileStore
        self.modelURL = engine.embedder.modelURL
        self.config = engine.config
        self.aligner = engine.aligner
        self.embedder = engine.embedder
        self.engine = engine
        bindEngineCallbacks(engine)
    }

    // MARK: - 模板与模型查询

    public var isModelAvailable: Bool {
        guard let url = modelURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// 有录入模板才算可用（自动学习的模板不能单独撑起识别）
    public var hasTemplates: Bool {
        !profileStore.anchorEmbeddings(matchingModel: config.modelIdentifier).isEmpty
    }

    /// 录入的模板条数（不含自动学习的）
    public var templateCount: Int {
        profileStore.profile.templates.filter { $0.role != .learned }.count
    }

    public var templateLabels: [String] {
        profileStore.profile.templates.filter { $0.role != .learned }.map(\.label)
    }

    /// 自动学习的模板条数与累计学习次数
    public var learnedTemplateCount: Int {
        profileStore.learnedTemplates(matchingModel: config.modelIdentifier).count
    }

    public var learnedUpdateCount: Int {
        profileStore.learnedTemplates(matchingModel: config.modelIdentifier).reduce(0) { $0 + ($1.updateCount ?? 0) }
    }

    /// 仅调试：接下来 seconds 秒把对齐后的 112×112 人脸存进一个 0700 临时目录，返回目录。
    /// 只存对齐小图、不存整帧；用于离线对比不同识别模型，用完由调用方删除
    public func startFaceDump(seconds: TimeInterval) throws -> URL {
        guard let engine, isCameraRunning else { throw VisionGuardAdapterError.cameraNotRunning }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc-face-dump-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        engine.setFaceDumpDirectory(dir)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak engine] in
            engine?.setFaceDumpDirectory(nil)
        }
        return dir
    }

    /// 主人验证身份后点「这是我」：把画面里没认出的人脸改认成主人，返回改认了几张脸、是否学到了这次纠正
    public func confirmCurrentFacesAsOwner() async -> (confirmed: Int, learned: Bool) {
        guard let engine else { return (0, false) }
        let result = await withCheckedContinuation { (cont: CheckedContinuation<(confirmed: Int, learned: Bool), Never>) in
            engine.confirmCurrentFacesAsOwner { confirmed, learned in cont.resume(returning: (confirmed, learned)) }
        }
        onStatusUpdate?()
        return result
    }

    /// 清空自动学习的模板（学歪了时让用户一键回到只用录入模板）
    @discardableResult
    public func resetLearnedTemplates() -> Result<Void, Error> {
        do {
            try profileStore.clearLearned()
            onStatusUpdate?()
            return .success(())
        } catch {
            lastError = error.localizedDescription
            return .failure(error)
        }
    }

    /// 用户自己下载的模型放这里：发布包不带模型（权重仅限非商用，不随 App 分发），
    /// scripts/fetch-face-model.sh 编译完会装到这个目录。正式版和调试版共用
    nonisolated public static var userModelURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LockCurtain/Models/\(defaultModelName).mlmodelc")
    }

    /// 查找顺序：App Bundle Resources（自己从源码编的包）→ 用户模型目录 → 当前目录 Models/ → 源码目录 Models/
    public static func resolveDefaultModelURL() -> URL? {
        let fm = FileManager.default
        if let bundled = Bundle.main.url(forResource: defaultModelName, withExtension: "mlmodelc"),
           fm.fileExists(atPath: bundled.path) {
            return bundled
        }
        if fm.fileExists(atPath: userModelURL.path) {
            return userModelURL
        }

        let fileName = "\(defaultModelName).mlmodelc"
        let cwdCandidate = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("Models")
            .appendingPathComponent(fileName)
        if fm.fileExists(atPath: cwdCandidate.path) {
            return cwdCandidate
        }

        if let execURL = Bundle.main.executableURL {
            // <repo>/LockCurtain Debug.app/Contents/MacOS/LockCurtain -> <repo>/Models/...
            let repoCandidate = execURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Models")
                .appendingPathComponent(fileName)
            if fm.fileExists(atPath: repoCandidate.path) {
                return repoCandidate
            }
        }
        return nil
    }

    // MARK: - VisionGuardSource 生命周期

    public func start() {
        Task { [weak self] in
            _ = await self?.enableGuard(requestPermission: true)
        }
    }

    public func stop() {
        disableGuard()
    }

    /// 显式开启视觉防偷窥（异步校验模型/模板/摄像头权限并启动采集）
    public func enableGuard(requestPermission: Bool = true) async -> Result<Void, Error> {
        guard !isEnrolling else {
            return .failure(VisionGuardAdapterError.alreadyEnrolling)
        }
        guard hasTemplates else {
            let err = VisionGuardAdapterError.noOwnerEnrolled
            lastError = err.localizedDescription
            return .failure(err)
        }

        do {
            try await Self.ensureCameraAccess(requestIfNotDetermined: requestPermission)
            let eng = try await loadOrCreateEngine()
            isGuardWanted = true
            lastError = nil

            if isSuspendedBySystem || Self.isSessionLocked() {
                isSuspendedByLock = Self.isSessionLocked()
                NSLog("VisionGuardAdapter: guard enabled while locked/asleep; will start camera after unlock")
                onStatusUpdate?()
                return .success(())
            }

            try await startEngineCapture(eng)
            onStatusUpdate?()
            return .success(())
        } catch {
            isGuardWanted = false
            isCameraRunning = false
            state = .idle
            lastError = error.localizedDescription
            NSLog("VisionGuardAdapter: enableGuard failed: %@", error.localizedDescription)
            onStatusUpdate?()
            return .failure(error)
        }
    }

    /// 关闭视觉防偷窥并彻底停止摄像头（熄灭绿灯）
    public func disableGuard() {
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        isGuardWanted = false
        lastError = nil
        stopCameraOnly(reason: "user-disabled")
        latestDiagnostics = nil
        onStatusUpdate?()
    }

    /// 应用退出时同步停掉摄像头（确保绿灯立即熄灭）
    public func shutdownForTermination() {
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        isGuardWanted = false
        isCameraRunning = false
        state = .idle
        activeEnrollmentSession?.stopRunning()
        activeEnrollmentSession = nil
        engine?.stop()
    }

    // MARK: - 系统锁屏 / 休眠自动停启摄像头

    public func watchSystemLifecycle() {
        guard !lifecycleObserversRegistered else { return }
        lifecycleObserversRegistered = true

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScreenLocked() }
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScreenUnlocked() }
        }

        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWillSleep() }
        }
        wnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDidWake() }
        }
        NSLog("VisionGuardAdapter: watching system lock/sleep notifications")
    }

    /// 公开方法便于单元测试或外部直接触发锁屏/休眠事件
    public func handleScreenLocked() {
        isSuspendedByLock = true
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        stopCameraOnly(reason: "screen-locked")
        onStatusUpdate?()
    }

    public func handleScreenUnlocked() {
        isSuspendedByLock = false
        resumeIfWanted(reason: "screen-unlocked")
        onStatusUpdate?()
    }

    public func handleWillSleep() {
        isSuspendedBySleep = true
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        stopCameraOnly(reason: "will-sleep")
        onStatusUpdate?()
    }

    public func handleDidWake() {
        isSuspendedBySleep = false
        wakeResumeTask?.cancel()
        // 唤醒时系统往往仍处于锁屏界面；稍等 0.6s 并复核锁屏状态，避免在锁屏上亮摄像头绿灯
        wakeResumeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            if Self.isSessionLocked() {
                self.isSuspendedByLock = true
                NSLog("VisionGuardAdapter: woke while session is locked; waiting for screenIsUnlocked")
                return
            }
            self.isSuspendedByLock = false
            self.resumeIfWanted(reason: "did-wake")
            self.onStatusUpdate?()
        }
    }

    private func resumeIfWanted(reason: String) {
        guard isGuardWanted, !isSuspendedByLock, !isSuspendedBySleep, !isEnrolling, !isCameraRunning else {
            return
        }
        NSLog("VisionGuardAdapter: auto-resuming camera after %@", reason)
        Task { [weak self] in
            guard let self else { return }
            do {
                let eng = try await self.loadOrCreateEngine()
                guard self.isGuardWanted, !self.isSuspendedBySystem, !self.isEnrolling else { return }
                try await self.startEngineCapture(eng)
                self.onStatusUpdate?()
            } catch {
                self.lastError = error.localizedDescription
                self.isCameraRunning = false
                self.state = .idle
                NSLog("VisionGuardAdapter: resume failed (%@): %@", reason, error.localizedDescription)
                self.onStatusUpdate?()
            }
        }
    }

    // MARK: - 异步 5 帧主人面容录入与清除

    /// 异步录入主人面容，只存特征向量。
    /// poseSweep = false：采 `sampleCount` 帧正面，存一条模板。
    /// poseSweep = true：先采 4 帧正面，再像 Face ID 一样转头画圈；正面存为 `label`，
    /// 采到的每个方向另存一条「label·方向」备用模板，侧脸和低头抬头时也认得出
    public func enrollOwner(
        role: FaceTemplateRole = .primary,
        label: String = FaceTemplateRole.primary.defaultLabel,
        sampleCount: Int = 5,
        poseSweep: Bool = false,
        timeoutSeconds: TimeInterval = 25.0,
        onSessionReady: ((AVCaptureSession, CGFloat) -> Void)? = nil,
        onFrameFeedback: ((EnrollmentFrameFeedback) -> Void)? = nil
    ) async -> Result<FaceTemplate, Error> {
        guard !isEnrolling else {
            return .failure(VisionGuardAdapterError.alreadyEnrolling)
        }

        let shouldRestoreGuard = isGuardWanted
        isEnrolling = true
        enrollmentCancelRequested = false
        enrollingProgress = "正在检查摄像头权限…"
        lastError = nil
        onStatusUpdate?()

        // 录入前先停掉监测摄像头，避免同时占用采集会话
        if isCameraRunning {
            stopCameraOnly(reason: "enrollment-begin")
        }

        defer {
            cancelActiveEnrollment = nil
            enrollmentCancelRequested = false
            isEnrolling = false
            enrollingProgress = ""
            onStatusUpdate?()
            if shouldRestoreGuard && isGuardWanted && !isSuspendedBySystem {
                resumeIfWanted(reason: "enrollment-finished")
            }
        }

        do {
            try await Self.ensureCameraAccess(requestIfNotDetermined: true)
            try throwIfEnrollmentCancelled()
            enrollingProgress = "正在加载本地人脸模型…"
            onStatusUpdate?()

            let emb = try await loadOrCreateEmbedder()
            try throwIfEnrollmentCancelled()
            let aligner = self.aligner
            enrollingProgress = "正在采样 0/\(sampleCount)（请正对摄像头）…"
            onStatusUpdate?()

            let plan = poseSweep
                ? EnrollmentPoseCoverage(centerTarget: Self.sweepCenterSamples, requiredSegments: Self.sweepRequiredSegments,
                                         minimumSegmentsOnTimeout: Self.sweepMinimumSegments)
                : EnrollmentPoseCoverage(centerTarget: sampleCount, requiredSegments: 0)
            let coverage = try await captureEnrollmentSamples(
                aligner: aligner,
                embedder: emb,
                coverage: plan,
                timeoutSeconds: timeoutSeconds,
                onSessionReady: onSessionReady,
                onFrameFeedback: onFrameFeedback
            )

            // 采样刚好结束时用户关窗：不保存用户已放弃的模板
            try throwIfEnrollmentCancelled()
            let templates = coverage.templates(label: label)
            guard let center = templates.first else {
                throw VisionGuardAdapterError.enrollmentTimeout(collected: 0, target: plan.centerTarget)
            }
            let model = config.modelIdentifier ?? "w600k_mbf_v1"
            // 正面先存：重录正面会清掉旧的正面与学习模板；方向模板同名替换，重录不会越积越多
            let saved = try profileStore.addTemplate(
                embedding: center.embedding, role: role, label: center.label,
                captureQuality: center.quality, modelIdentifier: model
            )
            for extra in templates.dropFirst() {
                try profileStore.addTemplate(
                    embedding: extra.embedding, role: .alternate, label: extra.label,
                    captureQuality: extra.quality, modelIdentifier: model
                )
            }
            NSLog("VisionGuardAdapter: enrolled '%@' (%@) + %d pose templates, total=%d",
                  saved.label, saved.role.rawValue, templates.count - 1, profileStore.profile.templates.count)
            return .success(saved)
        } catch {
            if case VisionGuardAdapterError.enrollmentCancelled = error {
                NSLog("VisionGuardAdapter: enrollment cancelled by user")
            } else {
                lastError = error.localizedDescription
                NSLog("VisionGuardAdapter: enrollment failed: %@", error.localizedDescription)
            }
            return .failure(error)
        }
    }

    /// 主动取消正在进行的面容录入（关闭录入窗时立即停止采集并熄灭摄像头绿灯）
    public func cancelEnrollment() {
        if isEnrolling { enrollmentCancelRequested = true }
        cancelActiveEnrollment?()
        cancelActiveEnrollment = nil
    }

    private func throwIfEnrollmentCancelled() throws {
        if enrollmentCancelRequested || Task.isCancelled {
            throw VisionGuardAdapterError.enrollmentCancelled
        }
    }

    /// 只读查询当前摄像头授权状态（不触发系统弹窗）
    public static func cameraAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .video)
    }

    /// 主动向系统请求摄像头权限
    public static func requestCameraAccess() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .video) { ok in
                cont.resume(returning: ok)
            }
        }
    }

    /// 清除全部已录入主人面容模板（同时关闭视觉防偷窥）
    @discardableResult
    public func clearOwnerTemplates() -> Result<Void, Error> {
        if isGuardWanted || isCameraRunning {
            disableGuard()
        }
        do {
            try profileStore.clearAll()
            lastError = nil
            onStatusUpdate?()
            NSLog("VisionGuardAdapter: cleared all owner face templates")
            return .success(())
        } catch {
            lastError = error.localizedDescription
            onStatusUpdate?()
            return .failure(error)
        }
    }

    // MARK: - 离线端到端推理入口（供自动化联调自测同步驱动）

    /// 在不启动摄像头的情况下，同步驱动注入的 VisionGuardEngine 处理一帧离线图像并推送状态给 AntiPeepCoordinator
    @discardableResult
    public func processOfflineImage(_ image: CGImage, timestamp: TimeInterval) -> VisionFrameDiagnostics? {
        guard let engine else { return nil }
        let diag = engine.processImage(image, timestamp: timestamp)
        latestDiagnostics = diag
        state = diag.state
        return diag
    }

    // MARK: - 状态 JSON 字典（合并到 ControlServer status 的 antiPeep 字段）

    public func statusDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "guardEnabled": isGuardWanted,
            "cameraRunning": isCameraRunning,
            "suspendedBySystem": isSuspendedBySystem,
            "enrolling": isEnrolling,
            "enrollingProgress": enrollingProgress,
            "modelAvailable": isModelAvailable,
            "templateCount": templateCount,
            "templateLabels": templateLabels,
            "learnedTemplateCount": learnedTemplateCount,
            "learnedUpdateCount": learnedUpdateCount,
            "visionState": state.stateName,
            "lastFaceCount": latestDiagnostics?.faces.count ?? 0,
            "lastThreatCount": latestDiagnostics?.activeThreatCount ?? 0,
            "lastOwnerPresent": latestDiagnostics?.ownerPresent ?? false,
        ]
        if let score = latestDiagnostics?.bestOwnerScore {
            dict["lastOwnerScore"] = Double((score * 1000).rounded() / 1000)
        } else {
            dict["lastOwnerScore"] = NSNull()
        }
        if let ms = latestDiagnostics?.processingMilliseconds {
            dict["lastProcessingMs"] = Double((ms * 10).rounded() / 10)
        } else {
            dict["lastProcessingMs"] = NSNull()
        }
        if let lastError {
            dict["lastError"] = lastError
        }
        return dict
    }

    // MARK: - 内部实现：模型懒加载、相机启停、权限检查

    private func loadOrCreateEmbedder() async throws -> FaceEmbedder {
        if let existing = embedder { return existing }
        if let pending = embedderLoadTask { return try await pending.value }
        guard let url = modelURL, FileManager.default.fileExists(atPath: url.path) else {
            let expected = modelURL?.path ?? Self.userModelURL.path
            throw VisionGuardAdapterError.modelMissing(expectedPath: expected)
        }
        // 模型编译可能要几秒，放在独立的后台任务里，不占摄像头启停队列（锁屏时停摄像头不必排队等它）
        let task = Task.detached(priority: .userInitiated) {
            try FaceEmbedder(modelURL: url, computeUnits: .all)
        }
        embedderLoadTask = task
        defer { embedderLoadTask = nil }
        let loaded = try await task.value
        self.embedder = loaded
        return loaded
    }

    private func loadOrCreateEngine() async throws -> VisionGuardEngine {
        if let existing = engine { return existing }
        let emb = try await loadOrCreateEmbedder()
        // 等模型期间另一个调用方可能已经建好 engine：复用它，不再建第二个
        if let existing = engine { return existing }
        let eng = VisionGuardEngine(
            aligner: aligner,
            embedder: emb,
            profileStore: profileStore,
            config: config
        )
        bindEngineCallbacks(eng)
        self.engine = eng
        return eng
    }

    private func bindEngineCallbacks(_ eng: VisionGuardEngine) {
        eng.onDiagnostics = { [weak self] diag in
            Task { @MainActor [weak self] in
                guard let self, self.isCameraRunning else { return }
                self.latestDiagnostics = diag
                self.onFrame?(diag)
                self.onDebugDiagnostics?(diag)
            }
        }
        eng.onStateChange = { [weak self] newState, diag in
            Task { @MainActor [weak self] in
                guard let self, self.isCameraRunning else { return }
                self.latestDiagnostics = diag
                self.state = newState
            }
        }
    }

    private func startEngineCapture(_ eng: VisionGuardEngine) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            cameraLifecycleQueue.async {
                do {
                    try eng.start(requestPermissionIfNotDetermined: false)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        // 启动要等 session 真正跑起来；这期间若锁屏/睡眠/关闭防护，stopCameraOnly 看到的还是「没在跑」，
        // 不会安排停止。这里补检查，否则摄像头会在锁屏状态下一直亮着
        guard isGuardWanted, !isSuspendedBySystem, !isEnrolling else {
            NSLog("VisionGuardAdapter: guard state changed while camera was starting; stopping it")
            cameraLifecycleQueue.async { eng.stop() }
            return
        }
        isCameraRunning = true
        state = .ownerClear
        NSLog("VisionGuardAdapter: camera started")
    }

    private func stopCameraOnly(reason: String) {
        let wasRunning = isCameraRunning
        isCameraRunning = false
        state = .idle
        guard let eng = engine, wasRunning || eng.isRunning else { return }
        NSLog("VisionGuardAdapter: stopping camera (%@)", reason)
        cameraLifecycleQueue.async {
            eng.stop()
        }
    }

    /// 转头录入：正面几帧、圆环至少几段；超时时圆环有这么多段也保存
    private static let sweepCenterSamples = 4
    private static let sweepRequiredSegments = 8
    private static let sweepMinimumSegments = 4

    private func captureEnrollmentSamples(
        aligner: FaceAligner,
        embedder: FaceEmbedder,
        coverage plan: EnrollmentPoseCoverage,
        timeoutSeconds: TimeInterval,
        onSessionReady: ((AVCaptureSession, CGFloat) -> Void)? = nil,
        onFrameFeedback: ((EnrollmentFrameFeedback) -> Void)? = nil
    ) async throws -> EnrollmentPoseCoverage {
        try await withCheckedThrowingContinuation { cont in
            let enrollQueue = DispatchQueue(label: "dev.local.lockcurtain.enroll", qos: .userInitiated)
            cameraLifecycleQueue.async { [weak self] in
                let session = AVCaptureSession()
                session.beginConfiguration()
                if session.canSetSessionPreset(.vga640x480) {
                    session.sessionPreset = .vga640x480
                }
                guard let device = VisionGuardEngine.preferredCamera() else {
                    session.commitConfiguration()
                    cont.resume(throwing: VisionGuardAdapterError.noCameraAvailable)
                    return
                }
                let input: AVCaptureDeviceInput
                do {
                    input = try AVCaptureDeviceInput(device: device)
                } catch {
                    session.commitConfiguration()
                    cont.resume(throwing: error)
                    return
                }
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    cont.resume(throwing: VisionGuardAdapterError.failedToConfigureSession)
                    return
                }
                session.addInput(input)

                let output = AVCaptureVideoDataOutput()
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                output.alwaysDiscardsLateVideoFrames = true

                let finishLock = NSLock()
                var completed = false
                var timeoutWork: DispatchWorkItem?
                var retainedDelegate: OwnerEnrollmentCollector?

                func finish(_ result: Result<EnrollmentPoseCoverage, Error>) {
                    finishLock.lock()
                    if completed {
                        finishLock.unlock()
                        return
                    }
                    completed = true
                    timeoutWork?.cancel()
                    timeoutWork = nil
                    finishLock.unlock()

                    session.stopRunning()
                    retainedDelegate = nil
                    Task { @MainActor [weak self] in
                        self?.activeEnrollmentSession = nil
                        self?.cancelActiveEnrollment = nil
                    }
                    cont.resume(with: result)
                }

                let delegate = OwnerEnrollmentCollector(
                    aligner: aligner,
                    embedder: embedder,
                    coverage: plan,
                    onProgress: { coverage in
                        let text = coverage.isCenterDone && coverage.requiredSegments > 0
                            ? "正在转头采样 \(coverage.segmentSamples.count)/\(coverage.requiredSegments)…"
                            : "正在采样正面 \(coverage.centerSamples.count)/\(coverage.centerTarget)（保持正对摄像头）…"
                        Task { @MainActor [weak self] in
                            self?.enrollingProgress = text
                            self?.onStatusUpdate?()
                        }
                    },
                    onFeedback: onFrameFeedback == nil ? nil : { feedback in
                        Task { @MainActor in
                            onFrameFeedback?(feedback)
                        }
                    },
                    onComplete: { coverage in
                        finish(.success(coverage))
                    }
                )
                retainedDelegate = delegate

                output.setSampleBufferDelegate(delegate, queue: enrollQueue)
                guard session.canAddOutput(output) else {
                    session.commitConfiguration()
                    retainedDelegate = nil
                    cont.resume(throwing: VisionGuardAdapterError.failedToConfigureSession)
                    return
                }
                session.addOutput(output)
                session.commitConfiguration()

                let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
                let aspect: CGFloat = (dims.width > 0 && dims.height > 0)
                    ? CGFloat(dims.width) / CGFloat(dims.height)
                    : (4.0 / 3.0)

                Task { @MainActor [weak self] in
                    self?.activeEnrollmentSession = session
                    self?.cancelActiveEnrollment = {
                        enrollQueue.async {
                            finish(.failure(VisionGuardAdapterError.enrollmentCancelled))
                        }
                    }
                    // 会话就绪前已取消：立刻收口，摄像头不继续开着
                    if self?.enrollmentCancelRequested == true {
                        self?.cancelActiveEnrollment?()
                        return
                    }
                    onSessionReady?(session, aspect)
                }

                // 和采样委托同在 enrollQueue 上，可以直接读它的进度：转不到的方向不强求
                let timer = DispatchWorkItem {
                    guard let coverage = retainedDelegate?.coverage else { return }
                    if coverage.isAcceptableOnTimeout {
                        finish(.success(coverage))
                    } else {
                        finish(.failure(VisionGuardAdapterError.enrollmentTimeout(
                            collected: coverage.centerSamples.count + coverage.segmentSamples.count,
                            target: coverage.centerTarget + coverage.requiredSegments)))
                    }
                }
                finishLock.lock()
                timeoutWork = timer
                finishLock.unlock()
                enrollQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timer)

                session.startRunning()
                _ = retainedDelegate
            }
        }
    }

    private static func ensureCameraAccess(requestIfNotDetermined: Bool) async throws {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            return
        case .notDetermined:
            guard requestIfNotDetermined else {
                throw VisionGuardAdapterError.cameraPermissionDenied(status)
            }
            let granted = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                AVCaptureDevice.requestAccess(for: .video) { ok in
                    cont.resume(returning: ok)
                }
            }
            guard granted else {
                throw VisionGuardAdapterError.cameraPermissionDenied(.denied)
            }
        case .denied, .restricted:
            throw VisionGuardAdapterError.cameraPermissionDenied(status)
        @unknown default:
            throw VisionGuardAdapterError.cameraPermissionDenied(status)
        }
    }

    /// 只读查询当前会话是否已锁屏（避免唤醒时仍停在锁屏界面就提前打开摄像头）
    private static func isSessionLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}
