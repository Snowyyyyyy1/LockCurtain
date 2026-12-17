// vision-guard-bench —— LockCurtain 2D 人脸识别与防偷窥视觉引擎离线基准 & 实时诊断工具

import AVFoundation
import CoreGraphics
import CoreImage
import CoreML
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

setvbuf(stdout, nil, _IONBF, 0)

// ==============================================================================
// MARK: - 命令行参数解析与帮助
// ==============================================================================

func printUsage() {
    print("""
    vision-guard-bench —— LockCurtain 2D 人脸识别与防偷窥视觉引擎离线基准 & 实时诊断工具

    用法:
      vision-guard-bench --bench [图片路径] [--model <mlmodelc>] [--iters 200] [--warmup 20]
          离线实测 Apple Silicon ANE 单帧 112x112 推理延迟、物理内存占用、向量维度与 L2 范数；
          若提供图片路径，则额外测试端到端（Vision 检测 + Umeyama 对齐 + CoreML 推理）延迟。

      vision-guard-bench --compare <图A> <图B> [--model <mlmodelc>] [--dump-aligned <目录>]
          对两张人脸图做对齐与特征提取，输出余弦相似度与头姿/质量诊断。

      vision-guard-bench --matrix <图1> <图2> [图3 ...] [--model <mlmodelc>] [--dump-aligned <目录>]
          计算多张人脸图的两两余弦相似度矩阵（适合同人多角度 vs 不同人区分度实测）。

      vision-guard-bench --replay --owner <主人图> <帧1> <帧2> ... [--model <mlmodelc>] [--step 0.5]
          纯离线回放图片序列，验证完整 VisionGuardEngine 状态机输出（不访问摄像头）。

      vision-guard-bench --enroll [--label 正面] [--role primary|alternate] [--samples 5] [--model <mlmodelc>]
          【需摄像头权限】打开前置摄像头采集主人模板并写入 OwnerProfileStore（仅存特征向量）。

      vision-guard-bench --watch [--threshold 0.42] [--model <mlmodelc>]
          【需摄像头权限】实时运行 VisionGuardEngine，终端打印画面人数、主人匹配分、陌生人头姿、状态机与 FPS。
    """)
}

struct CLIOptions {
    var modelPath: String
    var iterations: Int = 200
    var warmup: Int = 20
    var threshold: Float = 0.42
    var label: String = "正面"
    var role: FaceTemplateRole = .primary
    var samples: Int = 5
    var stepSeconds: Double = 0.5
    var ownerImagePath: String?
    var dumpAlignedDir: String?
    var profilePath: String?
    var positional: [String] = []
    var mode: String = ""

    static func defaultModelPath() -> String {
        let fm = FileManager.default
        let cwd = fm.currentDirectoryPath
        let candidates = [
            "\(cwd)/Models/FaceEmbedder_w600k_mbf.mlmodelc",
            "\(cwd)/../../Models/FaceEmbedder_w600k_mbf.mlmodelc",
        ]
        for path in candidates where fm.fileExists(atPath: path) {
            return path
        }
        return candidates[0]
    }
}

func parseArgs(_ args: [String]) -> CLIOptions {
    var opts = CLIOptions(modelPath: CLIOptions.defaultModelPath())
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--bench", "--compare", "--matrix", "--replay", "--enroll", "--watch", "--help", "-h":
            opts.mode = arg
        case "--model":
            i += 1
            if i < args.count { opts.modelPath = args[i] }
        case "--iters":
            i += 1
            if i < args.count, let v = Int(args[i]) { opts.iterations = max(1, v) }
        case "--warmup":
            i += 1
            if i < args.count, let v = Int(args[i]) { opts.warmup = max(0, v) }
        case "--threshold":
            i += 1
            if i < args.count, let v = Float(args[i]) { opts.threshold = v }
        case "--label":
            i += 1
            if i < args.count { opts.label = args[i] }
        case "--role":
            i += 1
            if i < args.count, let r = FaceTemplateRole(rawValue: args[i]) { opts.role = r }
        case "--samples":
            i += 1
            if i < args.count, let v = Int(args[i]) { opts.samples = max(1, v) }
        case "--step":
            i += 1
            if i < args.count, let v = Double(args[i]) { opts.stepSeconds = max(0.05, v) }
        case "--owner":
            i += 1
            if i < args.count { opts.ownerImagePath = args[i] }
        case "--dump-aligned":
            i += 1
            if i < args.count { opts.dumpAlignedDir = args[i] }
        case "--profile":
            i += 1
            if i < args.count { opts.profilePath = args[i] }
        default:
            opts.positional.append(arg)
        }
        i += 1
    }
    return opts
}

// ==============================================================================
// MARK: - 图像 IO 与内存采样辅助
// ==============================================================================

func loadCGImage(at path: String) throws -> CGImage {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        throw NSError(domain: "VisionGuardBench", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "无法读取图片: \(path)",
        ])
    }
    return img
}

func savePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        return
    }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

/// 读取当前进程物理内存占用（MB，使用 mach task_vm_info.phys_footprint）
func currentMemoryFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return -1 }
    return Double(info.phys_footprint) / (1024.0 * 1024.0)
}

func percentile(_ sorted: [Double], p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
    return sorted[idx]
}

func makeSynthetic112PixelBuffer() -> CVPixelBuffer? {
    var buffer: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    guard CVPixelBufferCreate(
        kCFAllocatorDefault,
        112,
        112,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &buffer
    ) == kCVReturnSuccess, let pb = buffer else {
        return nil
    }
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    if let base = CVPixelBufferGetBaseAddress(pb) {
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<112 {
            for x in 0..<112 {
                let offset = y * bytesPerRow + x * 4
                ptr[offset + 0] = UInt8((x * 2) % 256)
                ptr[offset + 1] = UInt8((y * 2) % 256)
                ptr[offset + 2] = UInt8(((x + y) * 3) % 256)
                ptr[offset + 3] = 255
            }
        }
    }
    return pb
}

func extractPrimaryFaceEmbedding(
    imagePath: String,
    aligner: FaceAligner,
    embedder: FaceEmbedder,
    dumpDir: String?
) throws -> (face: DetectedFace, embedding: [Float], alignMs: Double, embedMs: Double) {
    let cgImage = try loadCGImage(at: imagePath)
    let t0 = CFAbsoluteTimeGetCurrent()
    let faces = try aligner.detectFaces(in: cgImage)
    guard let primary = faces.max(by: { $0.widthRatio < $1.widthRatio }),
          let alignedPB = aligner.alignFace(in: cgImage, face: primary) else {
        throw NSError(domain: "VisionGuardBench", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "未在图片中检测到可对齐的人脸: \(imagePath)",
        ])
    }
    let t1 = CFAbsoluteTimeGetCurrent()
    if let dumpDir, let alignedCG = aligner.alignFaceCGImage(in: cgImage, face: primary) {
        let baseName = URL(fileURLWithPath: imagePath).deletingPathExtension().lastPathComponent
        savePNG(alignedCG, to: "\(dumpDir)/\(baseName)_aligned112.png")
    }
    let embedding = try embedder.extractEmbedding(from: alignedPB)
    let t2 = CFAbsoluteTimeGetCurrent()
    return (primary, embedding, (t1 - t0) * 1000.0, (t2 - t1) * 1000.0)
}

func degreesString(_ radians: Double?) -> String {
    guard let radians else { return "n/a" }
    return String(format: "%+.1f°", radians * 180.0 / .pi)
}

// ==============================================================================
// MARK: - 各子命令实现
// ==============================================================================

func runBench(opts: CLIOptions) throws {
    let memBefore = currentMemoryFootprintMB()
    let loadStart = CFAbsoluteTimeGetCurrent()
    let embedder = try FaceEmbedder(modelURL: URL(fileURLWithPath: opts.modelPath), computeUnits: .all)
    let loadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0
    let memAfterLoad = currentMemoryFootprintMB()

    let aligner = FaceAligner()
    var sampleBuffer: CVPixelBuffer?
    var sampleCGImage: CGImage?
    if let imgPath = opts.positional.first {
        let img = try loadCGImage(at: imgPath)
        sampleCGImage = img
        let faces = try aligner.detectFaces(in: img)
        if let face = faces.max(by: { $0.widthRatio < $1.widthRatio }) {
            sampleBuffer = aligner.alignFace(in: img, face: face)
        }
    }
    guard let inputPB = sampleBuffer ?? makeSynthetic112PixelBuffer() else {
        throw FaceEmbedderError.pixelBufferCreationFailed
    }

    // 预热 ANE 编译缓存与执行路径
    var lastEmbedding: [Float] = []
    for _ in 0..<opts.warmup {
        lastEmbedding = try embedder.extractEmbedding(from: inputPB)
    }

    var latenciesMs: [Double] = []
    latenciesMs.reserveCapacity(opts.iterations)
    for _ in 0..<opts.iterations {
        let t0 = CFAbsoluteTimeGetCurrent()
        lastEmbedding = try embedder.extractEmbedding(from: inputPB)
        let t1 = CFAbsoluteTimeGetCurrent()
        latenciesMs.append((t1 - t0) * 1000.0)
    }
    let memAfterInfer = currentMemoryFootprintMB()

    let sorted = latenciesMs.sorted()
    let mean = latenciesMs.reduce(0, +) / Double(latenciesMs.count)
    let norm = FaceEmbedder.l2Norm(lastEmbedding)

    print("=== Apple Silicon ANE CoreML 基准测试 ===")
    print("模型路径          : \(opts.modelPath)")
    print("输入/输出特征名    : \(embedder.inputFeatureName) -> \(embedder.outputFeatureName)")
    print("ComputeUnits      : .all (优先 ANE)")
    print("输出向量维度       : \(lastEmbedding.count)")
    print(String(format: "输出 L2 范数       : %.6f", norm))
    print(String(format: "模型加载耗时       : %.2f ms", loadMs))
    print(String(format: "物理内存占用       : 加载前 %.1f MB -> 加载后 %.1f MB -> 推理后 %.1f MB (增量 %+.1f MB)",
                 memBefore, memAfterLoad, memAfterInfer, memAfterInfer - memBefore))
    print(String(format: "单张 112x112 延迟  : min=%.3f ms | p50=%.3f ms | mean=%.3f ms | p95=%.3f ms | p99=%.3f ms (iters=%d)",
                 sorted.first ?? 0, percentile(sorted, p: 0.50), mean, percentile(sorted, p: 0.95), percentile(sorted, p: 0.99), opts.iterations))

    // 若指定了真实人脸图，额外实测端到端单帧延迟（Vision 检测+关键点+质量 + Umeyama 对齐 + CoreML ANE 推理）
    if let cgImage = sampleCGImage {
        let e2eIters = min(30, opts.iterations)
        var e2eMs: [Double] = []
        for _ in 0..<3 {
            let faces = try aligner.detectFaces(in: cgImage)
            if let f = faces.first, let pb = aligner.alignFace(in: cgImage, face: f) {
                _ = try embedder.extractEmbedding(from: pb)
            }
        }
        for _ in 0..<e2eIters {
            let t0 = CFAbsoluteTimeGetCurrent()
            let faces = try aligner.detectFaces(in: cgImage)
            if let f = faces.max(by: { $0.widthRatio < $1.widthRatio }),
               let pb = aligner.alignFace(in: cgImage, face: f) {
                _ = try embedder.extractEmbedding(from: pb)
            }
            let t1 = CFAbsoluteTimeGetCurrent()
            e2eMs.append((t1 - t0) * 1000.0)
        }
        let sortedE2E = e2eMs.sorted()
        let meanE2E = e2eMs.reduce(0, +) / Double(e2eMs.count)
        print(String(format: "端到端单帧延迟     : p50=%.2f ms | mean=%.2f ms | p95=%.2f ms (Vision+Umeyama+ANE, iters=%d)",
                     percentile(sortedE2E, p: 0.50), meanE2E, percentile(sortedE2E, p: 0.95), e2eIters))
    }
}

func runCompare(opts: CLIOptions) throws {
    guard opts.positional.count >= 2 else {
        print("错误: --compare 需要两张图片路径")
        exit(2)
    }
    let aligner = FaceAligner()
    let embedder = try FaceEmbedder(modelURL: URL(fileURLWithPath: opts.modelPath), computeUnits: .all)
    let a = try extractPrimaryFaceEmbedding(imagePath: opts.positional[0], aligner: aligner, embedder: embedder, dumpDir: opts.dumpAlignedDir)
    let b = try extractPrimaryFaceEmbedding(imagePath: opts.positional[1], aligner: aligner, embedder: embedder, dumpDir: opts.dumpAlignedDir)
    let sim = FaceEmbedder.cosineSimilarity(a.embedding, b.embedding)

    print("=== 人脸相似度对比 ===")
    print(String(format: "图 A: %@ (dim=%d, norm=%.5f, quality=%.3f, yaw=%@, pitch=%@, align=%.1fms, embed=%.2fms)",
                 opts.positional[0], a.embedding.count, FaceEmbedder.l2Norm(a.embedding),
                 (a.face.captureQuality ?? 0), degreesString(a.face.yaw), degreesString(a.face.pitch), a.alignMs, a.embedMs))
    print(String(format: "图 B: %@ (dim=%d, norm=%.5f, quality=%.3f, yaw=%@, pitch=%@, align=%.1fms, embed=%.2fms)",
                 opts.positional[1], b.embedding.count, FaceEmbedder.l2Norm(b.embedding),
                 (b.face.captureQuality ?? 0), degreesString(b.face.yaw), degreesString(b.face.pitch), b.alignMs, b.embedMs))
    print(String(format: "余弦相似度: %.4f (阈值 %.2f -> %@)",
                 sim, opts.threshold, sim >= opts.threshold ? "同一人 MATCH" : "不同人 NON-MATCH"))
}

func runMatrix(opts: CLIOptions) throws {
    guard opts.positional.count >= 2 else {
        print("错误: --matrix 至少需要两张图片路径")
        exit(2)
    }
    let aligner = FaceAligner()
    let embedder = try FaceEmbedder(modelURL: URL(fileURLWithPath: opts.modelPath), computeUnits: .all)

    var items: [(name: String, face: DetectedFace, embedding: [Float])] = []
    for path in opts.positional {
        let res = try extractPrimaryFaceEmbedding(imagePath: path, aligner: aligner, embedder: embedder, dumpDir: opts.dumpAlignedDir)
        let name = URL(fileURLWithPath: path).lastPathComponent
        items.append((name, res.face, res.embedding))
        print(String(format: "  [%@] dim=%d norm=%.5f w=%.3f quality=%.3f yaw=%@ pitch=%@ align=%.1fms embed=%.2fms",
                     name, res.embedding.count, FaceEmbedder.l2Norm(res.embedding),
                     res.face.widthRatio, (res.face.captureQuality ?? 0),
                     degreesString(res.face.yaw), degreesString(res.face.pitch), res.alignMs, res.embedMs))
    }

    print("\n=== 两两余弦相似度矩阵 ===")
    let header = items.map { String(format: "%14s", ($0.name as NSString).utf8String!) }.joined(separator: " ")
    print(String(format: "%18s %@", ("" as NSString).utf8String!, header))
    for i in 0..<items.count {
        var row = String(format: "%18s", (items[i].name as NSString).utf8String!)
        for j in 0..<items.count {
            let sim = FaceEmbedder.cosineSimilarity(items[i].embedding, items[j].embedding)
            row += String(format: " %14.4f", sim)
        }
        print(row)
    }
}

func runReplay(opts: CLIOptions) throws {
    guard let ownerPath = opts.ownerImagePath, !opts.positional.isEmpty else {
        print("错误: --replay 需要 --owner <主人图> 及至少一帧序列图片")
        exit(2)
    }
    let aligner = FaceAligner()
    let embedder = try FaceEmbedder(modelURL: URL(fileURLWithPath: opts.modelPath), computeUnits: .all)

    let tmpURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("vision-guard-replay-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmpURL) }

    let store = try OwnerProfileStore(backend: .file(tmpURL))
    let ownerInfo = try extractPrimaryFaceEmbedding(imagePath: ownerPath, aligner: aligner, embedder: embedder, dumpDir: nil)
    try store.addTemplate(
        embedding: ownerInfo.embedding,
        role: .primary,
        label: "离线主人模板",
        captureQuality: (ownerInfo.face.captureQuality ?? 0),
        modelIdentifier: "w600k_mbf_v1"
    )

    var cfg = VisionGuardConfig()
    cfg.ownerMatchThreshold = opts.threshold
    let engine = VisionGuardEngine(aligner: aligner, embedder: embedder, profileStore: store, config: cfg)

    print("=== 离线序列回放（主人参考图: \(URL(fileURLWithPath: ownerPath).lastPathComponent)）===")
    var t: TimeInterval = 0
    for path in opts.positional {
        let img = try loadCGImage(at: path)
        let diag = engine.processImage(img, timestamp: t)
        let faceSummary = diag.faces.map { f in
            let scoreStr = f.ownerScore.map { String(format: "%.3f", $0) } ?? "n/a"
            return "#\(f.trackID)[\(f.disposition.rawValue) score=\(scoreStr) yaw=\(degreesString(f.yaw)) pitch=\(degreesString(f.pitch)) cache=\(f.usedCachedIdentity ? "Y" : "N")]"
        }.joined(separator: ", ")
        print(String(format: "t=%5.2fs | %-18s | faces=%d threats=%d infer=%d %.1fms | %@ | %@",
                     t, (diag.state.stateName as NSString).utf8String!,
                     diag.faces.count, diag.activeThreatCount, diag.inferenceCount, diag.processingMilliseconds,
                     URL(fileURLWithPath: path).lastPathComponent, faceSummary))
        t += opts.stepSeconds
    }
}

// ==============================================================================
// MARK: - 实时摄像头录入 (--enroll) 与终端监控 (--watch)
// ==============================================================================

final class EnrollmentCaptureDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let aligner: FaceAligner
    let embedder: FaceEmbedder
    let targetSamples: Int
    let onComplete: ([([Float], Float)]) -> Void

    private var collected: [([Float], Float)] = []
    private var lastCaptureAt: TimeInterval = 0
    private var finished = false

    init(
        aligner: FaceAligner,
        embedder: FaceEmbedder,
        targetSamples: Int,
        onComplete: @escaping ([([Float], Float)]) -> Void
    ) {
        self.aligner = aligner
        self.embedder = embedder
        self.targetSamples = targetSamples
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
              (face.captureQuality ?? 0) >= 0.35,
              let aligned = aligner.alignFace(in: pb, face: face),
              let emb = try? embedder.extractEmbedding(from: aligned) else {
            return
        }

        lastCaptureAt = now
        collected.append((emb, (face.captureQuality ?? 0)))
        print(String(format: "  已采集样本 %d/%d (quality=%.3f, yaw=%@, pitch=%@)",
                     collected.count, targetSamples, (face.captureQuality ?? 0),
                     degreesString(face.yaw), degreesString(face.pitch)))

        if collected.count >= targetSamples {
            finished = true
            onComplete(collected)
        }
    }
}

func makeProfileStore(opts: CLIOptions) throws -> OwnerProfileStore {
    if let path = opts.profilePath {
        return try OwnerProfileStore(backend: .file(URL(fileURLWithPath: path)))
    }
    return try OwnerProfileStore(backend: .defaultApplicationSupportFile())
}

func runEnroll(opts: CLIOptions) throws {
    let aligner = FaceAligner()
    let embedder = try FaceEmbedder(modelURL: URL(fileURLWithPath: opts.modelPath), computeUnits: .all)
    let store = try makeProfileStore(opts: opts)

    let status = VisionGuardEngine.cameraAuthorizationStatus()
    if status == .notDetermined {
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        AVCaptureDevice.requestAccess(for: .video) { granted in
            ok = granted
            sem.signal()
        }
        sem.wait()
        guard ok else { throw VisionGuardEngineError.cameraPermissionDenied(.denied) }
    } else if status != .authorized {
        throw VisionGuardEngineError.cameraPermissionDenied(status)
    }

    let session = AVCaptureSession()
    session.beginConfiguration()
    if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
    guard let device = AVCaptureDevice.default(for: .video) else {
        throw VisionGuardEngineError.noCameraAvailable
    }
    let input = try AVCaptureDeviceInput(device: device)
    guard session.canAddInput(input) else { throw VisionGuardEngineError.failedToConfigureSession }
    session.addInput(input)

    let output = AVCaptureVideoDataOutput()
    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    output.alwaysDiscardsLateVideoFrames = true
    let queue = DispatchQueue(label: "dev.local.lockcurtain.enroll", qos: .userInitiated)

    let doneSem = DispatchSemaphore(value: 0)
    var samplesResult: [([Float], Float)] = []
    let delegate = EnrollmentCaptureDelegate(
        aligner: aligner,
        embedder: embedder,
        targetSamples: opts.samples
    ) { collected in
        samplesResult = collected
        doneSem.signal()
    }
    output.setSampleBufferDelegate(delegate, queue: queue)
    guard session.canAddOutput(output) else { throw VisionGuardEngineError.failedToConfigureSession }
    session.addOutput(output)
    session.commitConfiguration()

    print("=== 主人面部模板采集 ===")
    print("请仅由主人面向屏幕，保持自然光照（目标样本数: \(opts.samples)，角色: \(opts.role.rawValue)，标签: \(opts.label)）...")
    session.startRunning()
    let waitRes = doneSem.wait(timeout: .now() + 30.0)
    session.stopRunning()

    guard waitRes == .success, !samplesResult.isEmpty else {
        print("超时：30 秒内未采集到足够清晰的单一正面人脸")
        exit(1)
    }

    // 对多帧归一化向量求质量加权均值后再做 L2 归一化，提升模板抗光照/噪声能力
    let dim = samplesResult[0].0.count
    var meanVec = [Float](repeating: 0, count: dim)
    var weightSum: Float = 0
    for (vec, q) in samplesResult {
        let w = max(0.1, q)
        weightSum += w
        for i in 0..<dim { meanVec[i] += vec[i] * w }
    }
    for i in 0..<dim { meanVec[i] /= weightSum }
    let avgQuality = samplesResult.map(\.1).reduce(0, +) / Float(samplesResult.count)

    let saved = try store.addTemplate(
        embedding: meanVec,
        role: opts.role,
        label: opts.label,
        captureQuality: avgQuality,
        modelIdentifier: "w600k_mbf_v1"
    )
    print("录入成功！模板 ID=\(saved.id.uuidString)，当前档案模板总数=\(store.profile.templates.count)")
    if case .file(let url) = store.backend {
        print("存储路径（仅向量，无照片）: \(url.path)")
    }
}

func runWatch(opts: CLIOptions) throws {
    let aligner = FaceAligner()
    let embedder = try FaceEmbedder(modelURL: URL(fileURLWithPath: opts.modelPath), computeUnits: .all)
    let store = try makeProfileStore(opts: opts)
    if !store.hasTemplates {
        print("提示：主人档案为空，请先运行 `--enroll` 录入主人模板。")
    }

    var cfg = VisionGuardConfig()
    cfg.ownerMatchThreshold = opts.threshold
    let engine = VisionGuardEngine(aligner: aligner, embedder: embedder, profileStore: store, config: cfg)

    var lastFrameTime: TimeInterval?
    var emaFPS: Double = 0

    engine.onDiagnostics = { diag in
        if let prev = lastFrameTime, diag.timestamp > prev {
            let instFPS = 1.0 / (diag.timestamp - prev)
            emaFPS = emaFPS == 0 ? instFPS : (emaFPS * 0.7 + instFPS * 0.3)
        }
        lastFrameTime = diag.timestamp

        let ownerScoreStr = diag.bestOwnerScore.map { String(format: "%.3f", $0) } ?? "n/a"
        let strangerInfo = diag.faces
            .filter { $0.disposition != .owner }
            .map { f in
                "#\(f.trackID)(\(f.disposition.rawValue),w=\(String(format: "%.2f", f.widthRatio)),yaw=\(degreesString(f.yaw)),pitch=\(degreesString(f.pitch)))"
            }
            .joined(separator: " ")

        print(String(format: "[%-16s] faces=%d ownerScore=%@ threats=%d infer=%d proc=%.1fms fps=%.1f(target %.1f) %@",
                     (diag.state.stateName as NSString).utf8String!,
                     diag.faces.count,
                     ownerScoreStr,
                     diag.activeThreatCount,
                     diag.inferenceCount,
                     diag.processingMilliseconds,
                     emaFPS,
                     diag.targetFPS,
                     strangerInfo))
    }

    print("=== VisionGuardEngine 实时摄像头诊断（Ctrl+C 退出）===")
    try engine.start(requestPermissionIfNotDetermined: true)

    signal(SIGINT) { _ in
        print("\n收到退出信号，停止摄像头采集。")
        exit(0)
    }
    dispatchMain()
}

// ==============================================================================
// MARK: - 主入口
// ==============================================================================

do {
    let opts = parseArgs(CommandLine.arguments)
    switch opts.mode {
    case "--bench":
        try runBench(opts: opts)
    case "--compare":
        try runCompare(opts: opts)
    case "--matrix":
        try runMatrix(opts: opts)
    case "--replay":
        try runReplay(opts: opts)
    case "--enroll":
        try runEnroll(opts: opts)
    case "--watch":
        try runWatch(opts: opts)
    default:
        printUsage()
        if !opts.mode.isEmpty && opts.mode != "--help" && opts.mode != "-h" {
            exit(2)
        }
    }
} catch {
    fputs("错误: \(error.localizedDescription)\n", stderr)
    exit(1)
}
