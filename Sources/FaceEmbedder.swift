// FaceEmbedder.swift —— CoreML ANE 人脸特征提取（512 维 L2 归一化向量）与多模板余弦比对

import Accelerate
import CoreGraphics
import CoreML
import CoreVideo
import Foundation

// ==============================================================================
// MARK: - 错误与匹配结果
// ==============================================================================

public enum FaceEmbedderError: Error, LocalizedError {
    case modelNotFound(URL)
    case missingImageInput
    case missingVectorOutput
    case invalidOutputTensor
    case emptyEmbedding
    case pixelBufferCreationFailed

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let url):
            return "未找到 CoreML 模型文件: \(url.path)"
        case .missingImageInput:
            return "CoreML 模型未声明图像输入特征"
        case .missingVectorOutput:
            return "CoreML 模型未声明向量输出特征"
        case .invalidOutputTensor:
            return "无法从 CoreML 输出中解析特征向量"
        case .emptyEmbedding:
            return "特征向量范数为零，无法归一化"
        case .pixelBufferCreationFailed:
            return "无法将 CGImage 转换为 112x112 CVPixelBuffer"
        }
    }
}

/// 多模板比对结果
public struct OwnerMatchResult: Sendable, Equatable {
    public let isOwner: Bool
    public let bestScore: Float
    public let threshold: Float
    public let matchedTemplateID: UUID?
    public let matchedTemplateLabel: String?
    public let templateCount: Int

    public init(
        isOwner: Bool,
        bestScore: Float,
        threshold: Float,
        matchedTemplateID: UUID?,
        matchedTemplateLabel: String?,
        templateCount: Int
    ) {
        self.isOwner = isOwner
        self.bestScore = bestScore
        self.threshold = threshold
        self.matchedTemplateID = matchedTemplateID
        self.matchedTemplateLabel = matchedTemplateLabel
        self.templateCount = templateCount
    }
}

/// 供比对使用的轻量模板引用（解耦 FaceEmbedder 与持久化存储模型）
public struct ReferenceEmbedding: Sendable, Equatable {
    public let id: UUID
    public let label: String
    public let vector: [Float]

    public init(id: UUID, label: String, vector: [Float]) {
        self.id = id
        self.label = label
        self.vector = vector
    }
}

// ==============================================================================
// MARK: - FaceEmbedder
// ==============================================================================

/// 基于 CoreML（computeUnits = .all，优先 Apple Silicon ANE）的人脸特征提取与比对器
public final class FaceEmbedder: @unchecked Sendable {
    public let modelURL: URL
    public let inputFeatureName: String
    public let outputFeatureName: String
    public let embeddingDimension: Int
    public let computeUnits: MLComputeUnits

    private let model: MLModel

    /// 加载已编译的 `.mlmodelc`（若传入 `.mlpackage` / `.mlmodel` 则自动按需编译）
    public init(
        modelURL: URL,
        computeUnits: MLComputeUnits = .all
    ) throws {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw FaceEmbedderError.modelNotFound(modelURL)
        }

        let compiledURL: URL
        if modelURL.pathExtension == "mlmodelc" {
            compiledURL = modelURL
        } else {
            compiledURL = try MLModel.compileModel(at: modelURL)
        }

        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        let loaded = try MLModel(contentsOf: compiledURL, configuration: config)

        let inputs = loaded.modelDescription.inputDescriptionsByName
        guard let imageInput = inputs.first(where: { $0.value.type == .image }) else {
            throw FaceEmbedderError.missingImageInput
        }

        let outputs = loaded.modelDescription.outputDescriptionsByName
        guard let vectorOutput = outputs.first(where: { $0.value.type == .multiArray }) else {
            throw FaceEmbedderError.missingVectorOutput
        }

        let declaredDim = vectorOutput.value.multiArrayConstraint?.shape
            .map { $0.intValue }
            .filter { $0 > 0 }
            .reduce(1, *) ?? 512

        self.modelURL = modelURL
        self.model = loaded
        self.inputFeatureName = imageInput.key
        self.outputFeatureName = vectorOutput.key
        self.embeddingDimension = declaredDim
        self.computeUnits = computeUnits
    }

    // --------------------------------------------------------------------------
    // MARK: - 特征提取
    // --------------------------------------------------------------------------

    /// 对 112x112 CVPixelBuffer 执行 ANE 推理，返回 L2 归一化后的特征向量（512 或 128 维）
    public func extractEmbedding(from alignedPixelBuffer: CVPixelBuffer) throws -> [Float] {
        let input = try MLDictionaryFeatureProvider(dictionary: [
            inputFeatureName: MLFeatureValue(pixelBuffer: alignedPixelBuffer),
        ])
        let output = try model.prediction(from: input)
        guard let multiArray = output.featureValue(for: outputFeatureName)?.multiArrayValue else {
            throw FaceEmbedderError.invalidOutputTensor
        }
        let raw = Self.extractFloatArray(from: multiArray)
        guard let normalized = Self.l2Normalize(raw) else {
            throw FaceEmbedderError.emptyEmbedding
        }
        return normalized
    }

    /// 对已对齐的 112x112 CGImage 执行推理（便捷重载）
    public func extractEmbedding(from alignedCGImage: CGImage) throws -> [Float] {
        guard let pixelBuffer = Self.makePixelBuffer(from: alignedCGImage, size: FaceAligner.outputSize) else {
            throw FaceEmbedderError.pixelBufferCreationFailed
        }
        return try extractEmbedding(from: pixelBuffer)
    }

    // --------------------------------------------------------------------------
    // MARK: - 向量数学与多模板余弦比对
    // --------------------------------------------------------------------------

    /// L2 归一化（使用 Accelerate vDSP 向量指令）
    public static func l2Normalize(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        var sumSquares: Float = 0
        vDSP_dotpr(vector, 1, vector, 1, &sumSquares, vDSP_Length(vector.count))
        let norm = sqrtf(sumSquares)
        guard norm.isFinite, norm > 1e-12 else { return nil }
        var divisor = norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &divisor, &out, 1, vDSP_Length(vector.count))
        return out
    }

    /// 计算向量 L2 范数
    public static func l2Norm(_ vector: [Float]) -> Float {
        guard !vector.isEmpty else { return 0 }
        var sumSquares: Float = 0
        vDSP_dotpr(vector, 1, vector, 1, &sumSquares, vDSP_Length(vector.count))
        return sqrtf(sumSquares)
    }

    /// 计算两个特征向量的余弦相似度（自动兼容已归一化与未归一化输入，范围 [-1, 1]）
    public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return -1 }
        let n = vDSP_Length(lhs.count)
        var dot: Float = 0
        var normL: Float = 0
        var normR: Float = 0
        vDSP_dotpr(lhs, 1, rhs, 1, &dot, n)
        vDSP_dotpr(lhs, 1, lhs, 1, &normL, n)
        vDSP_dotpr(rhs, 1, rhs, 1, &normR, n)
        let denom = sqrtf(normL * normR)
        guard denom.isFinite, denom > 1e-12 else { return -1 }
        return max(-1, min(1, dot / denom))
    }

    /// 与多模板（Primary + Alternate）逐一比对，取最高余弦相似度判定是否为主人
    public static func matchOwner(
        embedding: [Float],
        against templates: [ReferenceEmbedding],
        threshold: Float
    ) -> OwnerMatchResult {
        guard !templates.isEmpty else {
            return OwnerMatchResult(
                isOwner: false,
                bestScore: -1,
                threshold: threshold,
                matchedTemplateID: nil,
                matchedTemplateLabel: nil,
                templateCount: 0
            )
        }

        var bestScore: Float = -1
        var bestTemplate: ReferenceEmbedding?
        for template in templates {
            let score = cosineSimilarity(embedding, template.vector)
            if score > bestScore {
                bestScore = score
                bestTemplate = template
            }
        }

        return OwnerMatchResult(
            isOwner: bestScore >= threshold,
            bestScore: bestScore,
            threshold: threshold,
            matchedTemplateID: bestTemplate?.id,
            matchedTemplateLabel: bestTemplate?.label,
            templateCount: templates.count
        )
    }

    // --------------------------------------------------------------------------
    // MARK: - 内部转换辅助
    // --------------------------------------------------------------------------

    private static func extractFloatArray(from array: MLMultiArray) -> [Float] {
        let count = array.count
        var result = [Float](repeating: 0, count: count)

        switch array.dataType {
        case .float32:
            if isContiguousLastDimension(array) {
                let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
                result.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: ptr, count: count)
                }
            } else {
                for i in 0..<count { result[i] = array[i].floatValue }
            }
        case .float16:
            if isContiguousLastDimension(array) {
                let ptr = array.dataPointer.assumingMemoryBound(to: Float16.self)
                for i in 0..<count { result[i] = Float(ptr[i]) }
            } else {
                for i in 0..<count { result[i] = array[i].floatValue }
            }
        case .double:
            if isContiguousLastDimension(array) {
                let ptr = array.dataPointer.assumingMemoryBound(to: Double.self)
                for i in 0..<count { result[i] = Float(ptr[i]) }
            } else {
                for i in 0..<count { result[i] = array[i].floatValue }
            }
        default:
            for i in 0..<count { result[i] = array[i].floatValue }
        }
        return result
    }

    private static func isContiguousLastDimension(_ array: MLMultiArray) -> Bool {
        let dims = array.shape.map { $0.intValue }
        let strides = array.strides.map { $0.intValue }
        guard dims.count == strides.count, !dims.isEmpty else { return false }
        var expected = 1
        for i in stride(from: dims.count - 1, through: 0, by: -1) {
            if dims[i] > 1 && strides[i] != expected { return false }
            expected *= dims[i]
        }
        return true
    }

    private static func makePixelBuffer(from image: CGImage, size: CGSize) -> CVPixelBuffer? {
        let width = Int(size.width)
        let height = Int(size.height)
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &buffer
        ) == kCVReturnSuccess, let pb = buffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb),
              let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pb
    }
}
