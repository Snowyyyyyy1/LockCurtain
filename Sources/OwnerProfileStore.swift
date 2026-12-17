// OwnerProfileStore.swift —— 主人面部特征模板持久化（仅存 L2 归一化向量，0600 权限，不存原始图像）

import Foundation
import Security

// ==============================================================================
// MARK: - 模板与档案数据模型
// ==============================================================================

/// 模板角色：主模板（正面常驻）与辅助模板（眼镜、微侧脸、弱光等）
public enum FaceTemplateRole: String, Codable, Sendable, Equatable {
    case primary
    case alternate
    /// 认出主人时自动学到的模板（见 FaceTemplateLearner）；录入的 primary / alternate 是它的锚点
    case learned

    /// 各入口（菜单、录入窗、socket）统一用的模板标签；同角色同标签的备用模板会互相替换
    public var defaultLabel: String {
        switch self {
        case .primary: return "正面"
        case .alternate: return "戴眼镜"
        case .learned: return "自动学习"
        }
    }
}

/// 单条主人人脸特征模板（仅存 L2 归一化向量，绝不含原始图像）
public struct FaceTemplate: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var role: FaceTemplateRole
    public var label: String
    public let embedding: [Float]
    public let captureQuality: Float
    public let modelIdentifier: String
    public let createdAt: Date
    /// 学习模板最后一次合并新样本的时间与累计合并次数（录入模板为 nil；可选字段，旧档案照常解码）
    public let updatedAt: Date?
    public let updateCount: Int?

    public init(
        id: UUID = UUID(),
        role: FaceTemplateRole,
        label: String,
        embedding: [Float],
        captureQuality: Float,
        modelIdentifier: String,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        updateCount: Int? = nil
    ) {
        self.id = id
        self.role = role
        self.label = label
        self.embedding = embedding
        self.captureQuality = captureQuality
        self.modelIdentifier = modelIdentifier
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updateCount = updateCount
    }

    public var lastUpdatedAt: Date { updatedAt ?? createdAt }

    public var referenceEmbedding: ReferenceEmbedding {
        ReferenceEmbedding(id: id, label: label, vector: embedding)
    }
}

/// 主人面部特征档案
public struct OwnerFaceProfile: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var ownerName: String
    public var updatedAt: Date
    public var templates: [FaceTemplate]

    public init(
        schemaVersion: Int = currentSchemaVersion,
        ownerName: String = "Owner",
        updatedAt: Date = Date(),
        templates: [FaceTemplate] = []
    ) {
        self.schemaVersion = schemaVersion
        self.ownerName = ownerName
        self.updatedAt = updatedAt
        self.templates = templates
    }
}

// ==============================================================================
// MARK: - 存储后端与错误定义
// ==============================================================================

public enum OwnerProfileStoreError: Error, LocalizedError {
    case invalidEmbedding
    case dimensionMismatch(expected: Int, actual: Int)
    case keychainFailure(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidEmbedding:
            return "特征向量为空或范数为零，无法写入主人档案"
        case .dimensionMismatch(let expected, let actual):
            return "特征向量维度不一致：已有模板为 \(expected) 维，新模板为 \(actual) 维"
        case .keychainFailure(let status):
            return "Keychain 读写失败 (OSStatus=\(status))"
        }
    }
}

/// 持久化后端选择：默认落盘到 ~/Library/Application Support/LockCurtain/（0600 权限），亦支持 Keychain
public enum OwnerProfileStorageBackend: Sendable, Equatable {
    case file(URL)
    case keychain(service: String, account: String)

    /// 遵循 LockCurtain 既有约定：正式版存 LockCurtain/，调试版存 LockCurtain Debug/
    public static func defaultApplicationSupportFile(
        fileName: String = "owner-face-profile.json"
    ) -> OwnerProfileStorageBackend {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let isDebug = (Bundle.main.bundleIdentifier?.hasSuffix(".debug") == true)
            || Bundle.main.bundlePath.contains("LockCurtain Debug.app")
        let folderName = isDebug ? "LockCurtain Debug" : "LockCurtain"
        let url = base
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(fileName)
        return .file(url)
    }
}

// ==============================================================================
// MARK: - OwnerProfileStore
// ==============================================================================

/// 线程安全的主人面部特征模板库
public final class OwnerProfileStore {
    public let backend: OwnerProfileStorageBackend
    private let lock = NSLock()
    private var cachedProfile: OwnerFaceProfile

    public init(backend: OwnerProfileStorageBackend = .defaultApplicationSupportFile()) throws {
        self.backend = backend
        self.cachedProfile = OwnerFaceProfile()
        if let loaded = try loadFromBackend() {
            self.cachedProfile = loaded
        }
    }

    /// 当前档案快照
    public var profile: OwnerFaceProfile {
        lock.lock()
        defer { lock.unlock() }
        return cachedProfile
    }

    /// 是否已录入至少一条可用模板
    public var hasTemplates: Bool {
        !profile.templates.isEmpty
    }

    /// 返回可用于 FaceEmbedder 比对的模板列表（若指定 modelIdentifier 则按模型过滤）
    public func referenceEmbeddings(matchingModel modelIdentifier: String? = nil) -> [ReferenceEmbedding] {
        let current = profile.templates
        let filtered: [FaceTemplate]
        if let modelIdentifier {
            filtered = current.filter { $0.modelIdentifier == modelIdentifier }
        } else {
            filtered = current
        }
        return filtered.map(\.referenceEmbedding)
    }

    /// 录入一条新模板（自动做 L2 归一化；若 role == .primary 则替换已有 primary 模板）
    @discardableResult
    public func addTemplate(
        embedding: [Float],
        role: FaceTemplateRole,
        label: String,
        captureQuality: Float = 1.0,
        modelIdentifier: String = "w600k_mbf_v1",
        ownerName: String? = nil
    ) throws -> FaceTemplate {
        guard let normalized = FaceEmbedder.l2Normalize(embedding) else {
            throw OwnerProfileStoreError.invalidEmbedding
        }

        lock.lock()
        defer { lock.unlock() }

        if let existingSameModel = cachedProfile.templates.first(where: { $0.modelIdentifier == modelIdentifier }),
           existingSameModel.embedding.count != normalized.count {
            throw OwnerProfileStoreError.dimensionMismatch(
                expected: existingSameModel.embedding.count,
                actual: normalized.count
            )
        }

        let template = FaceTemplate(
            role: role,
            label: label,
            embedding: normalized,
            captureQuality: captureQuality,
            modelIdentifier: modelIdentifier
        )

        // 先改副本，落盘成功后再提交到缓存，避免写盘失败时内存与磁盘不一致
        var next = cachedProfile
        if let ownerName, !ownerName.isEmpty {
            next.ownerName = ownerName
        }

        if role == .primary {
            // 重录正面：旧锚点下学到的模板一起作废
            next.templates.removeAll {
                ($0.role == .primary || $0.role == .learned) && $0.modelIdentifier == modelIdentifier
            }
            next.templates.insert(template, at: 0)
        } else {
            // 同名备用模板（如重复录「戴眼镜」）替换旧的，不无限追加；模板越多每帧比对越慢
            next.templates.removeAll { $0.role == role && $0.label == label && $0.modelIdentifier == modelIdentifier }
            next.templates.append(template)
        }
        next.updatedAt = Date()

        try saveToBackendLocked(next)
        cachedProfile = next
        return template
    }

    /// 录入的锚点模板（不含自动学习的）
    public func anchorEmbeddings(matchingModel modelIdentifier: String?) -> [ReferenceEmbedding] {
        profile.templates
            .filter { $0.role != .learned && (modelIdentifier == nil || $0.modelIdentifier == modelIdentifier) }
            .map(\.referenceEmbedding)
    }

    /// 自动学习的模板
    public func learnedTemplates(matchingModel modelIdentifier: String?) -> [FaceTemplate] {
        profile.templates.filter {
            $0.role == .learned && (modelIdentifier == nil || $0.modelIdentifier == modelIdentifier)
        }
    }

    /// 执行 FaceTemplateLearner 的决定并落盘；skip 时什么也不做
    public func applyLearning(_ decision: FaceLearningDecision, modelIdentifier: String, quality: Float) throws {
        lock.lock()
        defer { lock.unlock() }
        var next = cachedProfile
        let now = Date()
        switch decision {
        case .skip:
            return
        case .merge(let id, let vector):
            guard let i = next.templates.firstIndex(where: { $0.id == id }) else { return }
            let old = next.templates[i]
            next.templates[i] = FaceTemplate(
                id: old.id, role: .learned, label: old.label, embedding: vector,
                captureQuality: max(old.captureQuality, quality), modelIdentifier: old.modelIdentifier,
                createdAt: old.createdAt, updatedAt: now, updateCount: (old.updateCount ?? 0) + 1
            )
        case .add(let vector, let replacing):
            if let replacing { next.templates.removeAll { $0.id == replacing } }
            next.templates.append(FaceTemplate(
                role: .learned, label: FaceTemplateRole.learned.defaultLabel, embedding: vector,
                captureQuality: quality, modelIdentifier: modelIdentifier,
                updatedAt: now, updateCount: 1
            ))
        }
        next.updatedAt = now
        try saveToBackendLocked(next)
        cachedProfile = next
    }

    /// 清空自动学习的模板，录入模板保留
    public func clearLearned() throws {
        lock.lock()
        defer { lock.unlock() }
        var next = cachedProfile
        next.templates.removeAll { $0.role == .learned }
        next.updatedAt = Date()
        try saveToBackendLocked(next)
        cachedProfile = next
    }

    /// 删除指定模板
    public func removeTemplate(id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        var next = cachedProfile
        next.templates.removeAll { $0.id == id }
        next.updatedAt = Date()
        try saveToBackendLocked(next)
        cachedProfile = next
    }

    /// 清空全部模板并移除持久化记录
    public func clearAll() throws {
        lock.lock()
        defer { lock.unlock() }
        try deleteFromBackendLocked()
        cachedProfile = OwnerFaceProfile()
    }

    /// 从存储后端重新加载
    public func reload() throws {
        lock.lock()
        defer { lock.unlock() }
        cachedProfile = try loadFromBackend() ?? OwnerFaceProfile()
    }

    // --------------------------------------------------------------------------
    // MARK: - 持久化后端读写
    // --------------------------------------------------------------------------

    private func loadFromBackend() throws -> OwnerFaceProfile? {
        let data: Data?
        switch backend {
        case .file(let url):
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            data = try Data(contentsOf: url)
        case .keychain(let service, let account):
            data = try readKeychain(service: service, account: account)
        }
        guard let raw = data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OwnerFaceProfile.self, from: raw)
    }

    private func saveToBackendLocked(_ profile: OwnerFaceProfile) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(profile)

        switch backend {
        case .file(let url):
            let dir = url.deletingLastPathComponent()
            // 新建目录 0700、文件 0600：防止本机其他用户读取主人面部特征向量。
            // 先写同目录临时文件并设好权限再原子替换，文件不会以默认权限出现
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            guard FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tmp.path])
            }
            do {
                try data.write(to: tmp)
                guard rename(tmp.path, url.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                throw error
            }
        case .keychain(let service, let account):
            try writeKeychain(data, service: service, account: account)
        }
    }

    private func deleteFromBackendLocked() throws {
        switch backend {
        case .file(let url):
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        case .keychain(let service, let account):
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: account,
            ]
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                throw OwnerProfileStoreError.keychainFailure(status)
            }
        }
    }

    private func readKeychain(service: String, account: String) throws -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw OwnerProfileStoreError.keychainFailure(status)
        }
        return item as? Data
    }

    private func writeKeychain(_ data: Data, service: String, account: String) throws {
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let attrs: [CFString: Any] = [kSecValueData: data]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw OwnerProfileStoreError.keychainFailure(updateStatus)
        }
        var addQuery = baseQuery
        addQuery[kSecValueData] = data
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw OwnerProfileStoreError.keychainFailure(addStatus)
        }
    }
}
