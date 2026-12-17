// VisionGuardAdapter.swift —— VisionGuardEngine 与 AntiPeepCoordinator 的桥接适配器
//
// 职责：
//   1. 实现 VisionGuardSource 协议，把后台相机/ANE 推理管线的 VisionGuardState 安全桥接到 MainActor
//   2. 默认关闭摄像头、按需懒加载 CoreML 模型（绝不在 App 启动时访问摄像头或触发 TCC 弹窗）
//   3. 监听系统锁屏/解锁与休眠/唤醒通知，锁屏或合盖休眠时立即停止摄像头熄灭绿灯，解锁/唤醒后按需自动恢复
//   4. 提供 5 帧异步主人面容录入、模板清空与状态快照（供菜单栏与 ControlServer CLI 使用）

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

    public var errorDescription: String? {
        switch self {
        case .modelMissing(let path):
            return "未找到人脸识别模型（\(path)），请先在仓库根目录运行 ./scripts/fetch-face-model.sh 并重新编译。"
        case .noOwnerEnrolled:
            return "尚未录入主人面容，请先点击「录入主人面容（正面）」后再开启视觉防偷窥。"
        case .alreadyEnrolling:
            return "正在录入主人面容，请等待当前采样完成。"
        case .cameraPermissionDenied:
            return "未获得摄像头权限，请到「系统设置 → 隐私与安全性 → 摄像头」允许 LockCurtain Debug 访问摄像头。"
        case .noCameraAvailable:
            return "未检测到可用的前置摄像头。"
        case .failedToConfigureSession:
            return "无法初始化摄像头视频采集管线。"
        case .enrollmentTimeout(let collected, let target):
            return "面容录入超时（仅采集到 \(collected)/\(target) 帧清晰单一正面人脸）。请保持光线充足、正对摄像头且画面中只有你本人后重试。"
        }
    }
}

// ============================================================================
// MARK: - 异步 5 帧主人面容采样委托
// ============================================================================

private final class OwnerEnrollmentCollector: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let aligner: FaceAligner
    private let embedder: FaceEmbedder
    private let targetSamples: Int
    private let onProgress: (Int, Int) -> Void
    private let onComplete: ([([Float], Float)]) -> Void

    private var collected: [([Float], Float)] = []
    private var lastCaptureAt: TimeInterval = 0
    private var finished = false

    init(
        aligner: FaceAligner,
        embedder: FaceEmbedder,
        targetSamples: Int,
        onProgress: @escaping (Int, Int) -> Void,
        onComplete: @escaping ([([Float], Float)]) -> Void
    ) {
        self.aligner = aligner
        self.embedder = embedder
        self.targetSamples = max(1, targetSamples)
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard !finished else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard (now - lastCaptureAt) >= 0.35 else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        guard let faces = try? aligner.detectFaces(in: pb), faces.count == 1,
              let face = faces.first,
              face.widthRatio >= 0.12,
              face.captureQuality >= 0.35,
              let aligned = aligner.alignFace(in: pb, face: face),
              let emb = try? embedder.extractEmbedding(from: aligned) else {
            return
        }

        lastCaptureAt = now
        collected.append((emb, face.captureQuality))
        onProgress(collected.count, targetSamples)

        if collected.count >= targetSamples {
            finished = true
            onComplete(collected)
        }
    }
}

// ============================================================================
// MARK: - VisionGuardAdapter
// ============================================================================

/// 将 VisionGuardEngine 桥接到 AntiPeepCoordinator（VisionGuardSource），
/// 管理模型懒加载、摄像头生命周期、锁屏/休眠自动停启、以及主人面容异步建档。
@MainActor
public final class VisionGuardAdapter: VisionGuardSource {
    public static let defaultModelName = "FaceEmbedder_w600k_mbf"

    // MARK: - VisionGuardSource

    public private(set) var state: VisionGuardState = .idle {
        didSet {
            if state != oldValue {
                onStateChange?(state)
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

    public var isSuspendedBySystem: Bool { isSuspendedByLock || isSuspendedBySleep }

    // MARK: - 内部依赖

    public let profileStore: OwnerProfileStore
    public let modelURL: URL?
    public var config: VisionGuardConfig

    private let aligner: FaceAligner
    private var embedder: FaceEmbedder?
    private var engine: VisionGuardEngine?
    private var activeEnrollmentSession: AVCaptureSession?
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

    public var hasTemplates: Bool {
        !profileStore.referenceEmbeddings(matchingModel: config.modelIdentifier).isEmpty
    }

    public var templateCount: Int {
        profileStore.profile.templates.count
    }

    public var templateLabels: [String] {
        profileStore.profile.templates.map(\.label)
    }

    /// 优先从 App Bundle Resources 查找已打包模型，其次回退到源码目录 Models/
    public static func resolveDefaultModelURL() -> URL? {
        let fm = FileManager.default
        if let bundled = Bundle.main.url(forResource: defaultModelName, withExtension: "mlmodelc"),
           fm.fileExists(atPath: bundled.path) {
            return bundled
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

    /// 异步采集 `sampleCount` 帧清晰单一正面人脸，求质量加权均值并 L2 归一化写入 OwnerProfileStore（仅存向量）
    public func enrollOwner(
        role: FaceTemplateRole = .primary,
        label: String = "正面",
        sampleCount: Int = 5,
        timeoutSeconds: TimeInterval = 25.0
    ) async -> Result<FaceTemplate, Error> {
        guard !isEnrolling else {
            return .failure(VisionGuardAdapterError.alreadyEnrolling)
        }

        let shouldRestoreGuard = isGuardWanted
        isEnrolling = true
        enrollingProgress = "正在检查摄像头权限…"
        lastError = nil
        onStatusUpdate?()

        // 录入前先停掉监测摄像头，避免同时占用采集会话
        if isCameraRunning {
            stopCameraOnly(reason: "enrollment-begin")
        }

        defer {
            isEnrolling = false
            enrollingProgress = ""
            onStatusUpdate?()
            if shouldRestoreGuard && isGuardWanted && !isSuspendedBySystem {
                resumeIfWanted(reason: "enrollment-finished")
            }
        }

        do {
            try await Self.ensureCameraAccess(requestIfNotDetermined: true)
            enrollingProgress = "正在加载本地人脸模型…"
            onStatusUpdate?()

            let emb = try await loadOrCreateEmbedder()
            let aligner = self.aligner
            enrollingProgress = "正在采样 0/\(sampleCount)（请正对摄像头）…"
            onStatusUpdate?()

            let samples = try await captureEnrollmentSamples(
                aligner: aligner,
                embedder: emb,
                targetSamples: sampleCount,
                timeoutSeconds: timeoutSeconds
            )

            guard !samples.isEmpty else {
                throw VisionGuardAdapterError.enrollmentTimeout(collected: 0, target: sampleCount)
            }

            let dim = samples[0].0.count
            var meanVec = [Float](repeating: 0, count: dim)
            var weightSum: Float = 0
            for (vec, q) in samples {
                let w = max(0.1, q)
                weightSum += w
                for i in 0..<dim { meanVec[i] += vec[i] * w }
            }
            for i in 0..<dim { meanVec[i] /= weightSum }
            let avgQuality = samples.map(\.1).reduce(0, +) / Float(samples.count)

            let saved = try profileStore.addTemplate(
                embedding: meanVec,
                role: role,
                label: label,
                captureQuality: avgQuality,
                modelIdentifier: config.modelIdentifier ?? "w600k_mbf_v1"
            )
            NSLog("VisionGuardAdapter: enrolled template '%@' (%@), total=%d",
                  saved.label, saved.role.rawValue, profileStore.profile.templates.count)
            return .success(saved)
        } catch {
            lastError = error.localizedDescription
            NSLog("VisionGuardAdapter: enrollment failed: %@", error.localizedDescription)
            return .failure(error)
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
        guard let url = modelURL, FileManager.default.fileExists(atPath: url.path) else {
            let expected = modelURL?.path ?? "Models/\(Self.defaultModelName).mlmodelc"
            throw VisionGuardAdapterError.modelMissing(expectedPath: expected)
        }
        let loaded = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<FaceEmbedder, Error>) in
            cameraLifecycleQueue.async {
                do {
                    let e = try FaceEmbedder(modelURL: url, computeUnits: .all)
                    cont.resume(returning: e)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        self.embedder = loaded
        return loaded
    }

    private func loadOrCreateEngine() async throws -> VisionGuardEngine {
        if let existing = engine { return existing }
        let emb = try await loadOrCreateEmbedder()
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

    private func captureEnrollmentSamples(
        aligner: FaceAligner,
        embedder: FaceEmbedder,
        targetSamples: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> [([Float], Float)] {
        try await withCheckedThrowingContinuation { cont in
            let enrollQueue = DispatchQueue(label: "dev.local.lockcurtain.enroll", qos: .userInitiated)
            cameraLifecycleQueue.async { [weak self] in
                let session = AVCaptureSession()
                session.beginConfiguration()
                if session.canSetSessionPreset(.vga640x480) {
                    session.sessionPreset = .vga640x480
                }
                guard let device = AVCaptureDevice.default(for: .video) else {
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
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                output.alwaysDiscardsLateVideoFrames = true

                let finishLock = NSLock()
                var completed = false
                var collectedCount = 0
                var timeoutWork: DispatchWorkItem?
                var retainedDelegate: OwnerEnrollmentCollector?

                func finish(_ result: Result<[([Float], Float)], Error>) {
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
                    }
                    cont.resume(with: result)
                }

                let delegate = OwnerEnrollmentCollector(
                    aligner: aligner,
                    embedder: embedder,
                    targetSamples: targetSamples,
                    onProgress: { current, total in
                        finishLock.lock()
                        collectedCount = current
                        finishLock.unlock()
                        Task { @MainActor [weak self] in
                            self?.enrollingProgress = "正在采样 \(current)/\(total)（保持正对摄像头）…"
                            self?.onStatusUpdate?()
                        }
                    },
                    onComplete: { samples in
                        finish(.success(samples))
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

                Task { @MainActor [weak self] in
                    self?.activeEnrollmentSession = session
                }

                let timer = DispatchWorkItem {
                    finishLock.lock()
                    let got = collectedCount
                    finishLock.unlock()
                    finish(.failure(VisionGuardAdapterError.enrollmentTimeout(collected: got, target: targetSamples)))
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
