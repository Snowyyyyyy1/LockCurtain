// FaceEnrollWindow.swift —— 可视化「主人面容录入」窗口与通用实时相机预览组件
//
// [INPUT]: 依赖 AppKit、SwiftUI、AVFoundation、VisionGuardAdapter、AntiPeepHUD、OwnerProfileStore
// [OUTPUT]: 导出 LiveCameraPreviewView、CameraOverlayMapper、FaceEnrollWindowController
// [POS]: 面容建档交互入口（主模板 / 追加模板），提供实时摄像头画面、Vision 人脸框叠画、
//        面容 ID 式转头圆环（先正对定基准，再转头点亮 12 段刻度）、质量分、相机权限引导与录入成功后一键开启防偷窥
// [PROTOCOL]: Update this header on change, then check GEMINI.md

import AppKit
import AVFoundation
import QuartzCore
import SwiftUI

// ============================================================================
// MARK: - 归一化坐标映射工具（AVCaptureVideoPreviewLayer resizeAspectFill + 镜像）
// ============================================================================

enum CameraOverlayMapper {
    /// 将左上角归一化框（0...1）映射到容器视图的左上角像素坐标（适配 SwiftUI Canvas / GeometryReader）
    static func mapTopLeftNormalizedRect(
        _ rect: CGRect,
        in containerSize: CGSize,
        videoAspect: CGFloat,
        mirrored: Bool = true
    ) -> CGRect {
        guard containerSize.width > 0, containerSize.height > 0 else { return .zero }
        let safeAspect = videoAspect > 0.1 ? videoAspect : (4.0 / 3.0)
        let containerAspect = containerSize.width / containerSize.height

        let renderWidth: CGFloat
        let renderHeight: CGFloat
        let offsetX: CGFloat
        let offsetY: CGFloat

        if safeAspect > containerAspect {
            renderHeight = containerSize.height
            renderWidth = renderHeight * safeAspect
            offsetX = (containerSize.width - renderWidth) * 0.5
            offsetY = 0
        } else {
            renderWidth = containerSize.width
            renderHeight = renderWidth / safeAspect
            offsetX = 0
            offsetY = (containerSize.height - renderHeight) * 0.5
        }

        let nx = mirrored ? (1.0 - rect.origin.x - rect.size.width) : rect.origin.x
        let ny = rect.origin.y
        return CGRect(
            x: offsetX + nx * renderWidth,
            y: offsetY + ny * renderHeight,
            width: rect.size.width * renderWidth,
            height: rect.size.height * renderHeight
        )
    }
}

// ============================================================================
// MARK: - 零拷贝实时相机预览（SwiftUI NSViewRepresentable）
// ============================================================================

struct LiveCameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession?
    var mirrored: Bool = true

    func makeNSView(context: Context) -> CameraPreviewNSView {
        let view = CameraPreviewNSView()
        view.mirrored = mirrored
        view.session = session
        return view
    }

    func updateNSView(_ nsView: CameraPreviewNSView, context: Context) {
        nsView.mirrored = mirrored
        if nsView.session !== session {
            nsView.session = session
        }
    }
}

@MainActor
final class CameraPreviewNSView: NSView {
    private let previewLayer = AVCaptureVideoPreviewLayer()

    var mirrored: Bool = true {
        didSet { applyTransform() }
    }

    var session: AVCaptureSession? {
        get { previewLayer.session }
        set {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.session = newValue
            CATransaction.commit()
            applyTransform()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true

        previewLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        applyTransform()
    }

    private func applyTransform() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.transform = CATransform3DIdentity
        previewLayer.frame = bounds
        if mirrored {
            previewLayer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
        }
        CATransaction.commit()
    }
}

// ============================================================================
// MARK: - 面容录入窗口控制器
// ============================================================================

@MainActor
final class FaceEnrollWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let viewModel: FaceEnrollViewModel
    private let visionGuard: VisionGuardAdapter
    private let onEnableGuardRequested: () -> Void

    init(
        visionGuard: VisionGuardAdapter,
        onEnableGuardRequested: @escaping () -> Void
    ) {
        self.visionGuard = visionGuard
        self.onEnableGuardRequested = onEnableGuardRequested
        self.viewModel = FaceEnrollViewModel(
            visionGuard: visionGuard,
            onEnableGuardRequested: onEnableGuardRequested
        )
        super.init()
    }

    func show(role: FaceTemplateRole, label: String) {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 440, height: 492),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            w.title = "录入主人面容"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.level = .floating
            w.delegate = self

            let host = NSHostingController(rootView: FaceEnrollView(
                model: viewModel,
                onClose: { [weak self] in self?.close() }
            ))
            w.contentViewController = host
            w.setContentSize(NSSize(width: 440, height: 492))

            if let v = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame {
                let sz = w.frame.size
                w.setFrameOrigin(NSPoint(x: v.midX - sz.width / 2, y: v.midY - sz.height / 2))
            }
            window = w
        }

        window?.title = role == .primary ? "录入主人面容（正面）" : "追加面容模板（\(label)）"
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)

        viewModel.begin(role: role, label: label)
    }

    func close() {
        window?.performClose(nil)
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.cancelIfRunning()
    }
}

// ============================================================================
// MARK: - 录入状态模型
// ============================================================================

@MainActor
private final class FaceEnrollViewModel: ObservableObject {
    enum Stage: Equatable {
        case idle
        case needsPermission
        case permissionDenied
        case loadingModel
        case capturing
        case succeeded(label: String, totalCount: Int)
        case failed(message: String, isCameraDenied: Bool)
    }

    @Published var stage: Stage = .idle
    @Published var role: FaceTemplateRole = .primary
    @Published var label: String = FaceTemplateRole.primary.defaultLabel
    @Published var previewSession: AVCaptureSession?
    @Published var videoAspect: CGFloat = 4.0 / 3.0
    @Published var faceBoxes: [CGRect] = []
    /// 最近一帧的转头覆盖进度（圆环每段、正面帧数、当前头部朝向）
    @Published var pose: EnrollmentFrameFeedback?
    @Published var latestQuality: Float?
    @Published var guidanceText: String = "准备开启前置摄像头…"
    @Published var isAcceptableFrame: Bool = false

    private let visionGuard: VisionGuardAdapter
    private let onEnableGuardRequested: () -> Void
    private var activeTask: Task<Void, Never>?

    init(
        visionGuard: VisionGuardAdapter,
        onEnableGuardRequested: @escaping () -> Void
    ) {
        self.visionGuard = visionGuard
        self.onEnableGuardRequested = onEnableGuardRequested
    }

    func begin(role: FaceTemplateRole, label: String) {
        cancelIfRunning()
        self.role = role
        self.label = label
        self.faceBoxes = []
        self.pose = nil
        self.latestQuality = nil
        self.isAcceptableFrame = false
        self.previewSession = nil

        guard visionGuard.isModelAvailable else {
            let msg = VisionGuardAdapterError.modelMissing(
                expectedPath: visionGuard.modelURL?.path ?? VisionGuardAdapter.userModelURL.path
            ).localizedDescription
            stage = .failed(message: msg, isCameraDenied: false)
            AntiPeepHUD.shared.show(.error, title: "缺少人脸识别模型", detail: "请检查模型文件是否打包完整")
            return
        }

        let auth = VisionGuardAdapter.cameraAuthorizationStatus()
        switch auth {
        case .authorized:
            startCaptureTask()
        case .notDetermined:
            stage = .needsPermission
            guidanceText = "需要前置摄像头权限，仅在本地提取人脸特征向量"
            requestPermissionAndStart()
        case .denied, .restricted:
            stage = .permissionDenied
            guidanceText = "系统未授予相机权限"
            AntiPeepHUD.shared.show(.warning, title: "未获得相机权限", detail: "请在系统设置中允许访问相机")
        @unknown default:
            stage = .permissionDenied
        }
    }

    func requestPermissionAndStart() {
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await VisionGuardAdapter.requestCameraAccess()
            guard !Task.isCancelled else { return }
            if granted {
                self.startCaptureTask()
            } else {
                self.stage = .permissionDenied
                self.guidanceText = "相机权限被拒绝"
                AntiPeepHUD.shared.show(.warning, title: "相机权限被拒绝", detail: "可在录入窗口一键打开系统设置")
            }
        }
    }

    func retryCurrent() {
        begin(role: role, label: label)
    }

    func startAlternate() {
        begin(role: .alternate, label: FaceTemplateRole.alternate.defaultLabel)
    }

    func enableGuardNow() {
        onEnableGuardRequested()
    }

    func openCameraSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    func cancelIfRunning() {
        activeTask?.cancel()
        activeTask = nil
        if visionGuard.isEnrolling {
            visionGuard.cancelEnrollment()
        }
        previewSession = nil
        faceBoxes = []
    }

    private func startCaptureTask() {
        stage = .loadingModel
        guidanceText = "正在加载端侧人脸模型并打开摄像头…"
        pose = nil
        faceBoxes = []
        latestQuality = nil
        isAcceptableFrame = false

        let targetRole = role
        let targetLabel = label
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.visionGuard.enrollOwner(
                role: targetRole,
                label: targetLabel,
                poseSweep: true,
                timeoutSeconds: 40.0,
                onSessionReady: { [weak self] session, aspect in
                    guard let self else { return }
                    self.videoAspect = aspect
                    self.previewSession = session
                    self.stage = .capturing
                    self.guidanceText = "先正对镜头，保持不动"
                },
                onFrameFeedback: { [weak self] fb in
                    guard let self else { return }
                    let prevSegments = self.pose?.collectedSegments ?? 0
                    self.faceBoxes = fb.faceBoxes
                    self.pose = fb
                    self.latestQuality = fb.latestQuality
                    self.guidanceText = fb.guidanceText
                    self.isAcceptableFrame = fb.isAcceptableFrame
                    if fb.collectedSegments > prevSegments {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                }
            )

            self.previewSession = nil
            self.faceBoxes = []
            guard !Task.isCancelled else { return }

            switch result {
            case .success(let template):
                let total = self.visionGuard.templateCount
                self.stage = .succeeded(label: template.label, totalCount: total)
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                AntiPeepHUD.shared.show(
                    .success,
                    title: "面容录入成功",
                    detail: "已保存「\(template.label)」（共 \(total) 条模板）"
                )
            case .failure(let error):
                if case VisionGuardAdapterError.enrollmentCancelled = error {
                    self.stage = .idle
                    return
                }
                let isDenied: Bool
                if case VisionGuardAdapterError.cameraPermissionDenied = error {
                    isDenied = true
                } else {
                    isDenied = false
                }
                if isDenied {
                    self.stage = .permissionDenied
                } else {
                    self.stage = .failed(message: error.localizedDescription, isCameraDenied: false)
                }
                AntiPeepHUD.shared.show(.error, title: "面容录入未完成", detail: error.localizedDescription)
            }
        }
    }
}

// ============================================================================
// MARK: - 录入窗口 SwiftUI 视图
// ============================================================================

private struct FaceEnrollView: View {
    @ObservedObject var model: FaceEnrollViewModel
    let onClose: () -> Void

    private var appDisplayName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "LockCurtain"
    }

    var body: some View {
        VStack(spacing: 14) {
            headerSection
            previewStage
            statusStrip
            Spacer(minLength: 0)
            footerButtons
        }
        .padding(20)
        .frame(width: 440, height: 492)
    }

    private var headerSection: some View {
        VStack(spacing: 4) {
            Text(model.role == .primary ? "录入主人面容" : "追加主人面容（\(model.label)）")
                .font(.system(size: 17, weight: .semibold))
            Text("先正对镜头，再像设置面容 ID 一样慢慢转头画一圈。只在本地保存特征向量，不保存也不上传照片。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    @ViewBuilder
    private var previewStage: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.black.opacity(0.88))

            switch model.stage {
            case .capturing:
                LiveCameraPreviewView(session: model.previewSession, mirrored: true)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                EnrollPoseRing(pose: model.pose, acceptable: model.isAcceptableFrame, multiFace: model.faceBoxes.count > 1)
                topGuidancePill

            case .loadingModel:
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    Text("正在加载本地模型并启动前置摄像头…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.85))
                }

            case .needsPermission:
                VStack(spacing: 12) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 42))
                        .foregroundStyle(.blue)
                    Text("正在等待系统相机授权…")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                    Text("请在系统弹窗中点击「允许」，或点击下方按钮重新触发请求。")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("请求相机权限") { model.requestPermissionAndStart() }
                        .buttonStyle(.borderedProminent)
                }

            case .permissionDenied:
                VStack(spacing: 12) {
                    Image(systemName: "camera.metering.unknown")
                        .font(.system(size: 42))
                        .foregroundStyle(.orange)
                    Text("未获得相机访问权限")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("请前往「系统设置 → 隐私与安全性 → 相机」，勾选 \(appDisplayName) 后点击重试。")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.78))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 26)
                    HStack(spacing: 10) {
                        Button("打开系统设置 → 相机") { model.openCameraSettings() }
                            .buttonStyle(.borderedProminent)
                        Button("已授权，重试") { model.retryCurrent() }
                    }
                }

            case .succeeded(let savedLabel, let totalCount):
                EnrollSuccessBadge(savedLabel: savedLabel, totalCount: totalCount)

            case .failed(let message, let isDenied):
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(.red)
                    Text("面容录入未完成")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.82))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    HStack(spacing: 10) {
                        if isDenied {
                            Button("打开系统设置 → 相机") { model.openCameraSettings() }
                                .buttonStyle(.borderedProminent)
                        }
                        Button("重新录入") { model.retryCurrent() }
                            .buttonStyle(.borderedProminent)
                    }
                }

            case .idle:
                VStack(spacing: 10) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("准备就绪")
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
        }
        .frame(width: 396, height: 297) // 严格 4:3，匹配 640x480 前置摄像头
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 2)
        )
    }

    private var borderColor: Color {
        switch model.stage {
        case .capturing:
            return model.isAcceptableFrame ? Color.green.opacity(0.85) : Color.orange.opacity(0.7)
        case .succeeded:
            return Color.green.opacity(0.9)
        case .permissionDenied, .failed:
            return Color.red.opacity(0.75)
        default:
            return Color.white.opacity(0.15)
        }
    }

    private var topGuidancePill: some View {
        VStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.faceBoxes.count > 1 ? Color.red : (model.isAcceptableFrame ? Color.green : Color.orange))
                    .frame(width: 7, height: 7)
                Text(model.guidanceText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .environment(\.colorScheme, .dark)
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
            .padding(.top, 12)
            Spacer()
        }
        .animation(.easeOut(duration: 0.16), value: model.guidanceText)
        .allowsHitTesting(false)
    }

    private var statusStrip: some View {
        HStack(spacing: 10) {
            Text(progressTitle)
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
            Spacer()
            if let q = model.latestQuality {
                HStack(spacing: 4) {
                    Circle()
                        .fill(q >= 0.35 ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(String(format: "清晰度 %.0f%%", min(100, max(0, q * 100))))
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("等待人脸…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }

    private var progressTitle: String {
        guard let pose = model.pose else { return "准备中" }
        if pose.centerCollected < pose.centerTarget {
            return "正面 \(pose.centerCollected)/\(pose.centerTarget)"
        }
        return "正面 ✓ · 转头 \(min(pose.collectedSegments, pose.requiredSegments))/\(pose.requiredSegments)"
    }

    private var footerButtons: some View {
        HStack(spacing: 10) {
            switch model.stage {
            case .succeeded:
                Button("追加模板（戴眼镜）") {
                    model.startAlternate()
                }
                Spacer()
                Button("完成") {
                    onClose()
                }
                Button("立即开启防偷窥") {
                    onClose()
                    model.enableGuardNow()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)

            case .capturing, .loadingModel, .needsPermission:
                Spacer()
                Button("取消") {
                    model.cancelIfRunning()
                    onClose()
                }
                .keyboardShortcut(.cancelAction)

            case .permissionDenied, .failed, .idle:
                Spacer()
                Button("关闭") {
                    onClose()
                }
            }
        }
    }
}

// ============================================================================
// MARK: - 转头圆环（像设置面容 ID：先正对定基准，再转头把一圈刻度点亮）
// ============================================================================

private struct EnrollSuccessBadge: View {
    let savedLabel: String
    let totalCount: Int
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.green)
                .scaleEffect(appeared || reduceMotion ? 1.0 : 0.85)
                .opacity(appeared || reduceMotion ? 1.0 : 0)
                .animation(.spring(response: 0.34, dampingFraction: 0.72), value: appeared)
            Text("录入成功（共 \(totalCount) 条模板）")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
            Text("已保存「\(savedLabel)」特征模板，现在可以开启视觉防偷窥。")
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .onAppear { appeared = true }
    }
}

private struct EnrollPoseRing: View {
    let pose: EnrollmentFrameFeedback?
    let acceptable: Bool
    var multiFace: Bool = false

    private static let radius: CGFloat = 112
    private static let tickLength: CGFloat = 14
    /// 头部偏移（约为眼距比例）换算到圆环上的点：偏移 0.45 时贴到圆环
    private static let offsetScale: CGFloat = 112 / 0.45

    private var haloColor: Color {
        if multiFace { return .red.opacity(0.75) }
        return acceptable ? .green.opacity(0.5) : .white.opacity(0.22)
    }

    var body: some View {
        let segments = pose?.coveredSegments ?? []
        let centerFraction = pose.map { Double($0.centerCollected) / Double(max(1, $0.centerTarget)) } ?? 0
        let ringPhase = centerFraction >= 1 && !segments.isEmpty
        ZStack {
            // 圆外压暗，视线集中在圆里
            Rectangle()
                .fill(Color.black.opacity(0.45))
                .mask(
                    Rectangle()
                        .overlay(Circle().frame(width: Self.radius * 2 - 6, height: Self.radius * 2 - 6).blendMode(.destinationOut))
                        .compositingGroup()
                )
            // 柔和取景光圈：多脸红、对准绿、待对准白
            Circle()
                .strokeBorder(haloColor, lineWidth: 2)
                .frame(width: Self.radius * 2 - 6, height: Self.radius * 2 - 6)
                .animation(.easeOut(duration: 0.18), value: haloColor)
            // 正面阶段：内圈进度
            Circle()
                .trim(from: 0, to: centerFraction)
                .stroke(Color.white.opacity(ringPhase ? 0 : 0.85), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: Self.radius * 2 - 18, height: Self.radius * 2 - 18)
                .animation(.easeOut(duration: 0.25), value: centerFraction)
            // 转头阶段：一圈刻度
            ForEach(0..<EnrollmentPoseCoverage.segmentCount, id: \.self) { i in
                ForEach(0..<3, id: \.self) { k in
                    tick(index: i, sub: k, lit: segments.indices.contains(i) && segments[i], active: ringPhase)
                }
            }
            if ringPhase, let offset = pose?.headOffset {
                let p = clamped(offset)
                Circle()
                    .fill(Color.white)
                    .frame(width: 9, height: 9)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .offset(x: p.x, y: -p.y)
                    .animation(.linear(duration: 0.08), value: p)
            }
        }
        .allowsHitTesting(false)
    }

    /// 每段画 3 根刻度，点亮时整段一起变绿
    private func tick(index: Int, sub: Int, lit: Bool, active: Bool) -> some View {
        let segmentWidth = 360.0 / Double(EnrollmentPoseCoverage.segmentCount)
        // 第 0 段以屏幕右方为中心，逆时针递增；SwiftUI 角度顺时针为正，取负
        let degrees = -(Double(index) * segmentWidth + (Double(sub) - 1) * segmentWidth / 3)
        return Capsule()
            .fill(lit ? Color.green : Color.white.opacity(active ? 0.45 : 0.22))
            .frame(width: Self.tickLength, height: 3)
            .offset(x: Self.radius + Self.tickLength / 2)
            .rotationEffect(.degrees(degrees))
            .scaleEffect(lit ? 1.08 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: lit)
    }

    private func clamped(_ offset: CGPoint) -> CGPoint {
        let p = CGPoint(x: offset.x * Self.offsetScale, y: offset.y * Self.offsetScale)
        let r = hypot(p.x, p.y)
        let limit = Self.radius - 8
        return r > limit ? CGPoint(x: p.x / r * limit, y: p.y / r * limit) : p
    }
}

