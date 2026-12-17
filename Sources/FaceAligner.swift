// FaceAligner.swift —— 基于 Apple Vision 的人脸检测、Umeyama 5 点相似变换与 112x112 对齐裁剪

import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision

// ==============================================================================
// MARK: - 数据模型
// ==============================================================================

/// 人脸 5 点关键点（图像左上角像素坐标系，顺序严格对应 ArcFace 标准模板）
public struct FivePointLandmarks: Sendable, Equatable, Codable {
    /// 观察者视角左眼中心（图中 x 较小的眼睛）
    public let leftEye: CGPoint
    /// 观察者视角右眼中心（图中 x 较大的眼睛）
    public let rightEye: CGPoint
    /// 鼻尖
    public let noseTip: CGPoint
    /// 观察者视角左嘴角
    public let leftMouth: CGPoint
    /// 观察者视角右嘴角
    public let rightMouth: CGPoint

    public init(
        leftEye: CGPoint,
        rightEye: CGPoint,
        noseTip: CGPoint,
        leftMouth: CGPoint,
        rightMouth: CGPoint
    ) {
        self.leftEye = leftEye
        self.rightEye = rightEye
        self.noseTip = noseTip
        self.leftMouth = leftMouth
        self.rightMouth = rightMouth
    }

    public var asArray: [CGPoint] {
        [leftEye, rightEye, noseTip, leftMouth, rightMouth]
    }
}

/// 单张人脸的检测结果（框、质量分、头姿、5 点关键点）
public struct DetectedFace: Sendable, Equatable {
    /// Vision 归一化框（左下角原点，0...1）
    public let boundingBox: CGRect
    /// 归一化框（左上角原点，0...1，便于 IoU 计算与日志阅读）
    public let topLeftBoundingBox: CGRect
    /// 人脸宽度占画面宽度比例（0...1）
    public let widthRatio: Double
    /// Vision 抓拍质量分（0...1）；nil 表示本帧没有为这张脸做细节分析（见 detectFaces 的 detailFor）
    public let captureQuality: Float?
    /// 水平偏航角（弧度，nil 表示当前系统/观测未给出）
    public let yaw: Double?
    /// 俯仰角（弧度，nil 表示当前系统/观测未给出）
    public let pitch: Double?
    /// 滚转角（弧度，nil 表示当前系统/观测未给出）
    public let roll: Double?
    /// 5 点关键点（左上角像素坐标）
    public let landmarks: FivePointLandmarks?
    /// 源图尺寸（像素）
    public let imageSize: CGSize

    public init(
        boundingBox: CGRect,
        captureQuality: Float?,
        yaw: Double?,
        pitch: Double?,
        roll: Double?,
        landmarks: FivePointLandmarks?,
        imageSize: CGSize
    ) {
        self.boundingBox = boundingBox
        self.topLeftBoundingBox = FaceAligner.topLeft(boundingBox)
        self.widthRatio = Double(boundingBox.size.width)
        self.captureQuality = captureQuality
        self.yaw = yaw
        self.pitch = pitch
        self.roll = roll
        self.landmarks = landmarks
        self.imageSize = imageSize
    }
}

// ==============================================================================
// MARK: - FaceAligner
// ==============================================================================

/// 基于 Apple Vision 的人脸检测与 ArcFace / Umeyama 112x112 相似变换对齐器
public final class FaceAligner: @unchecked Sendable {
    /// ArcFace / InsightFace 标准 112x112 五点目标模板（左上角像素坐标）
    public static let outputSize = CGSize(width: 112, height: 112)
    public static let arcFaceTemplate112: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963), // 左眼
        CGPoint(x: 73.5318, y: 51.5014), // 右眼
        CGPoint(x: 56.0252, y: 71.7366), // 鼻尖
        CGPoint(x: 41.5493, y: 92.3655), // 左嘴角
        CGPoint(x: 70.7299, y: 92.2041), // 右嘴角
    ]

    /// CoreImage 复用上下文（使用 GPU/Metal，关闭不必要色彩管理以降低单帧延迟）
    private let ciContext: CIContext
    private let srgbColorSpace = CGColorSpaceCreateDeviceRGB()

    /// Vision 左下角原点归一化框 → 左上角原点归一化框
    public static func topLeft(_ box: CGRect) -> CGRect {
        CGRect(x: box.origin.x, y: 1.0 - box.origin.y - box.size.height, width: box.size.width, height: box.size.height)
    }

    public init() {
        self.ciContext = CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
        ])
    }

    // --------------------------------------------------------------------------
    // MARK: - 人脸检测 + 关键点 + 质量评估
    // --------------------------------------------------------------------------

    /// 对 CVPixelBuffer 执行人脸检测、5 点关键点提取与质量打分
    ///
    /// - Parameter detailFor: 拿到人脸框（左上角原点归一化）后回调，返回需要关键点与质量分的下标。
    ///   为 nil 时全部分析。主人身份有缓存时大多数帧只需要框，跳过细节分析能省掉大半 Vision 开销
    public func detectFaces(
        in pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation = .up,
        detailFor: (([CGRect]) -> IndexSet)? = nil
    ) throws -> [DetectedFace] {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let size = orientedSize(CGSize(width: width, height: height), orientation: orientation)
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        return try runDetectionPipeline(handler: handler, imageSize: size, detailFor: detailFor)
    }

    /// 对 CGImage 执行人脸检测、5 点关键点提取与质量打分（离线测试与图片入库使用）
    public func detectFaces(
        in cgImage: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        detailFor: (([CGRect]) -> IndexSet)? = nil
    ) throws -> [DetectedFace] {
        let size = orientedSize(CGSize(width: cgImage.width, height: cgImage.height), orientation: orientation)
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        return try runDetectionPipeline(handler: handler, imageSize: size, detailFor: detailFor)
    }

    private func runDetectionPipeline(
        handler: VNImageRequestHandler,
        imageSize: CGSize,
        detailFor: (([CGRect]) -> IndexSet)?
    ) throws -> [DetectedFace] {
        // 第一阶段：先做轻量人脸框与头姿检测，无人脸时直接短路退出
        let rectRequest = VNDetectFaceRectanglesRequest()
        try handler.perform([rectRequest])
        guard let rectObservations = rectRequest.results, !rectObservations.isEmpty else {
            return []
        }

        // 第二阶段：只对调用方要的脸提取 5 点关键点与抓拍质量（复用第一阶段的人脸框）
        let detailIndices: IndexSet = detailFor.map { pick in
            pick(rectObservations.map { Self.topLeft($0.boundingBox) })
        } ?? IndexSet(integersIn: rectObservations.indices)
        let detailObservations = detailIndices.compactMap {
            rectObservations.indices.contains($0) ? rectObservations[$0] : nil
        }

        var landmarkResults: [VNFaceObservation] = []
        var qualityResults: [VNFaceObservation] = []
        if !detailObservations.isEmpty {
            let landmarksRequest = VNDetectFaceLandmarksRequest()
            landmarksRequest.inputFaceObservations = detailObservations
            let qualityRequest = VNDetectFaceCaptureQualityRequest()
            qualityRequest.inputFaceObservations = detailObservations
            try handler.perform([landmarksRequest, qualityRequest])
            landmarkResults = landmarksRequest.results ?? []
            qualityResults = qualityRequest.results ?? []
        }

        // 按 boundingBox 就近关联同一张人脸的三路结果
        return rectObservations.enumerated().map { index, rectObs in
            guard detailIndices.contains(index) else {
                return DetectedFace(
                    boundingBox: rectObs.boundingBox,
                    captureQuality: nil,
                    yaw: rectObs.yaw?.doubleValue,
                    pitch: rectObs.pitch?.doubleValue,
                    roll: rectObs.roll?.doubleValue,
                    landmarks: nil,
                    imageSize: imageSize
                )
            }
            let detailIndex = detailObservations.firstIndex(where: { $0.uuid == rectObs.uuid }) ?? index
            let lmObs = matchObservation(for: rectObs, in: landmarkResults, fallbackIndex: detailIndex)
            let qObs = matchObservation(for: rectObs, in: qualityResults, fallbackIndex: detailIndex)
            let landmarks = lmObs.flatMap { Self.extractFivePoints(from: $0, imageSize: imageSize) }
            let quality = qObs?.faceCaptureQuality ?? 0.5

            return DetectedFace(
                boundingBox: rectObs.boundingBox,
                captureQuality: quality,
                yaw: rectObs.yaw?.doubleValue,
                pitch: rectObs.pitch?.doubleValue,
                roll: rectObs.roll?.doubleValue,
                landmarks: landmarks,
                imageSize: imageSize
            )
        }
    }

    private func matchObservation(
        for target: VNFaceObservation,
        in candidates: [VNFaceObservation],
        fallbackIndex: Int
    ) -> VNFaceObservation? {
        if candidates.indices.contains(fallbackIndex),
           candidates[fallbackIndex].uuid == target.uuid {
            return candidates[fallbackIndex]
        }
        if let byUUID = candidates.first(where: { $0.uuid == target.uuid }) {
            return byUUID
        }
        var best: VNFaceObservation?
        var bestIoU = 0.0
        for candidate in candidates {
            let score = Self.rectIoU(target.boundingBox, candidate.boundingBox)
            if score > bestIoU {
                bestIoU = score
                best = candidate
            }
        }
        return bestIoU > 0.5 ? best : (candidates.indices.contains(fallbackIndex) ? candidates[fallbackIndex] : nil)
    }

    /// 从 VNFaceObservation 提取 5 点关键点并转换到左上角像素坐标
    public static func extractFivePoints(
        from observation: VNFaceObservation,
        imageSize: CGSize
    ) -> FivePointLandmarks? {
        guard let lm = observation.landmarks else { return nil }

        // Vision 的 pointsInImage 返回左下角原点像素坐标，统一翻转为左上角原点
        func toTopLeft(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x, y: imageSize.height - p.y)
        }

        func centroid(of region: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let region, region.pointCount > 0 else { return nil }
            let pts = region.pointsInImage(imageSize: imageSize)
            guard !pts.isEmpty else { return nil }
            var sx = 0.0
            var sy = 0.0
            for p in pts {
                sx += Double(p.x)
                sy += Double(p.y)
            }
            let n = Double(pts.count)
            return toTopLeft(CGPoint(x: sx / n, y: sy / n))
        }

        guard var leftEye = centroid(of: lm.leftPupil) ?? centroid(of: lm.leftEye),
              var rightEye = centroid(of: lm.rightPupil) ?? centroid(of: lm.rightEye) else {
            return nil
        }

        // 确保索引 0 为观察者视角左眼，避免极端镜像配置下左右眼顺序反转
        if leftEye.x > rightEye.x {
            swap(&leftEye, &rightEye)
        }

        // 鼻尖：优先取 noseCrest 末点（对应鼻尖位置），缺失时回退至 nose 质心
        let noseTip: CGPoint
        if let crest = lm.noseCrest, crest.pointCount > 0 {
            let pts = crest.pointsInImage(imageSize: imageSize).map(toTopLeft)
            // noseCrest 从鼻梁顶端延伸至鼻尖（y 最大者最靠近鼻尖）
            noseTip = pts.max(by: { $0.y < $1.y }) ?? pts[pts.count - 1]
        } else if let noseCenter = centroid(of: lm.nose) {
            noseTip = noseCenter
        } else {
            return nil
        }

        // 嘴角：将 outerLips 投影到双眼连线单位向量，取最小/最大投影点以兼容头部滚转
        guard let lips = lm.outerLips, lips.pointCount > 0 else { return nil }
        let lipPoints = lips.pointsInImage(imageSize: imageSize).map(toTopLeft)
        let dx = Double(rightEye.x - leftEye.x)
        let dy = Double(rightEye.y - leftEye.y)
        let eyeDist = hypot(dx, dy)
        guard eyeDist > 1e-3 else { return nil }
        let ux = dx / eyeDist
        let uy = dy / eyeDist

        var leftMouth = lipPoints[0]
        var rightMouth = lipPoints[0]
        var minProj = Double.greatestFiniteMagnitude
        var maxProj = -Double.greatestFiniteMagnitude
        for pt in lipPoints {
            let proj = Double(pt.x) * ux + Double(pt.y) * uy
            if proj < minProj {
                minProj = proj
                leftMouth = pt
            }
            if proj > maxProj {
                maxProj = proj
                rightMouth = pt
            }
        }

        return FivePointLandmarks(
            leftEye: leftEye,
            rightEye: rightEye,
            noseTip: noseTip,
            leftMouth: leftMouth,
            rightMouth: rightMouth
        )
    }

    // --------------------------------------------------------------------------
    // MARK: - Umeyama 2D 相似变换（无反射闭式最小二乘解）
    // --------------------------------------------------------------------------

    /// 计算将源点集 `src` 映射到目标点集 `dst` 的 2D 相似变换（缩放 s > 0 + 旋转 + 平移，禁止镜像反射）。
    /// 对 2D 点集，该闭式解与 Umeyama (1991) 约束 det(R) = +1 时的 SVD 解数学完全等价。
    public static func estimateUmeyamaSimilarityTransform(
        from src: [CGPoint],
        to dst: [CGPoint]
    ) -> CGAffineTransform? {
        guard src.count == dst.count, src.count >= 2 else { return nil }
        let n = Double(src.count)

        var srcMeanX = 0.0, srcMeanY = 0.0
        var dstMeanX = 0.0, dstMeanY = 0.0
        for i in 0..<src.count {
            srcMeanX += Double(src[i].x)
            srcMeanY += Double(src[i].y)
            dstMeanX += Double(dst[i].x)
            dstMeanY += Double(dst[i].y)
        }
        srcMeanX /= n
        srcMeanY /= n
        dstMeanX /= n
        dstMeanY /= n

        var denom = 0.0
        var numA = 0.0
        var numB = 0.0
        for i in 0..<src.count {
            let px = Double(src[i].x) - srcMeanX
            let py = Double(src[i].y) - srcMeanY
            let qx = Double(dst[i].x) - dstMeanX
            let qy = Double(dst[i].y) - dstMeanY
            denom += px * px + py * py
            numA += px * qx + py * qy
            numB += px * qy - py * qx
        }

        guard denom > 1e-9 else { return nil }
        let a = numA / denom
        let b = numB / denom
        guard (a * a + b * b) > 1e-12 else { return nil }

        let tx = dstMeanX - (a * srcMeanX - b * srcMeanY)
        let ty = dstMeanY - (b * srcMeanX + a * srcMeanY)

        // CGAffineTransform 映射规则：x' = a*x + c*y + tx, y' = b*x + d*y + ty
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx, ty: ty)
    }

    // --------------------------------------------------------------------------
    // MARK: - 112x112 仿射对齐与像素缓冲区渲染
    // --------------------------------------------------------------------------

    /// 将 CVPixelBuffer 中的人脸对齐裁剪为 112x112 BGRA CVPixelBuffer（可直接喂给 CoreML）
    public func alignFace(
        in pixelBuffer: CVPixelBuffer,
        face: DetectedFace,
        orientation: CGImagePropertyOrientation = .up
    ) -> CVPixelBuffer? {
        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        if orientation != .up {
            ciImage = ciImage.oriented(orientation)
        }
        return alignFace(ciImage: ciImage, face: face)
    }

    /// 将 CGImage 中的人脸对齐裁剪为 112x112 BGRA CVPixelBuffer
    public func alignFace(
        in cgImage: CGImage,
        face: DetectedFace,
        orientation: CGImagePropertyOrientation = .up
    ) -> CVPixelBuffer? {
        var ciImage = CIImage(cgImage: cgImage)
        if orientation != .up {
            ciImage = ciImage.oriented(orientation)
        }
        return alignFace(ciImage: ciImage, face: face)
    }

    /// 对齐并导出 CGImage（用于离线调试与可视化核验）
    public func alignFaceCGImage(
        in cgImage: CGImage,
        face: DetectedFace,
        orientation: CGImagePropertyOrientation = .up
    ) -> CGImage? {
        var ciImage = CIImage(cgImage: cgImage)
        if orientation != .up {
            ciImage = ciImage.oriented(orientation)
        }
        guard let warped = warpedFaceCIImage(ciImage: ciImage, face: face) else { return nil }
        let rect = CGRect(origin: .zero, size: Self.outputSize)
        return ciContext.createCGImage(warped, from: rect, format: .RGBA8, colorSpace: srgbColorSpace)
    }

    private func alignFace(ciImage: CIImage, face: DetectedFace) -> CVPixelBuffer? {
        guard let warped = warpedFaceCIImage(ciImage: ciImage, face: face),
              let outBuffer = makeOutputPixelBuffer() else {
            return nil
        }
        let rect = CGRect(origin: .zero, size: Self.outputSize)
        ciContext.render(warped, to: outBuffer, bounds: rect, colorSpace: srgbColorSpace)
        return outBuffer
    }

    private func warpedFaceCIImage(ciImage: CIImage, face: DetectedFace) -> CIImage? {
        guard let landmarks = face.landmarks else { return nil }

        // 将 CIImage 平移到 (0, 0) 原点，随后在 CoreImage 原生左下角像素坐标系中直接求解相似变换
        let extent = ciImage.extent
        let normalizedCI = extent.origin == .zero
            ? ciImage
            : ciImage.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))

        let imageHeight = extent.height
        let outHeight = Self.outputSize.height

        let srcBottomLeft = landmarks.asArray.map { CGPoint(x: $0.x, y: imageHeight - $0.y) }
        let dstBottomLeft = Self.arcFaceTemplate112.map { CGPoint(x: $0.x, y: outHeight - $0.y) }

        guard let transform = Self.estimateUmeyamaSimilarityTransform(from: srcBottomLeft, to: dstBottomLeft) else {
            return nil
        }

        let targetRect = CGRect(origin: .zero, size: Self.outputSize)
        // 用纯黑背景垫底，与 OpenCV warpAffine(borderValue=0) 语义一致
        let blackCanvas = CIImage(color: CIColor.black).cropped(to: targetRect)
        let warped = normalizedCI
            .transformed(by: transform, highQualityDownsample: true)
            .cropped(to: targetRect)
        return warped.composited(over: blackCanvas).cropped(to: targetRect)
    }

    private func makeOutputPixelBuffer() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(Self.outputSize.width),
            Int(Self.outputSize.height),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &buffer
        )
        return status == kCVReturnSuccess ? buffer : nil
    }

    // --------------------------------------------------------------------------
    // MARK: - 几何辅助
    // --------------------------------------------------------------------------

    private func orientedSize(_ size: CGSize, orientation: CGImagePropertyOrientation) -> CGSize {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored:
            return CGSize(width: size.height, height: size.width)
        default:
            return size
        }
    }

    public static func rectIoU(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let interArea = Double(inter.width * inter.height)
        let unionArea = Double(a.width * a.height + b.width * b.height) - interArea
        return unionArea > 1e-12 ? interArea / unionArea : 0
    }
}
