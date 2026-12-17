// FaceEnrollWindow.swift —— 可视化「主人面容录入」窗口与通用实时相机预览组件
//
// [INPUT]: 依赖 AppKit、SwiftUI、AVFoundation、VisionGuardAdapter、AntiPeepHUD、OwnerProfileStore
// [OUTPUT]: 导出 LiveCameraPreviewView、CameraOverlayMapper、FaceEnrollWindowController
// [POS]: 面容建档交互入口（主模板正面 / 追加模板），提供实时摄像头画面、Vision 人脸框叠画、
//        0/5→5/5 进度条、质量分、相机权限引导与录入成功后一键开启防偷窥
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
                contentRect: NSRect(x: 0, y: 0, width: 440, height: 530),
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
            w.setContentSize(NSSize(width: 440, height: 530))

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
    @Published var collectedSamples: Int = 0
    @Published var targetSamples: Int = 5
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
        self.collectedSamples = 0
        self.targetSamples = 5
        self.latestQuality = nil
        self.isAcceptableFrame = false
        self.previewSession = nil

        guard visionGuard.isModelAvailable else {
            let msg = VisionGuardAdapterError.modelMissing(
                expectedPath: visionGuard.modelURL?.path ?? "Models/\(VisionGuardAdapter.defaultModelName).mlmodelc"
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
        collectedSamples = 0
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
                sampleCount: 5,
                timeoutSeconds: 30.0,
                onSessionReady: { [weak self] session, aspect in
                    guard let self else { return }
                    self.videoAspect = aspect
                    self.previewSession = session
                    self.stage = .capturing
                    self.guidanceText = "请正对镜头，保持光线充足"
                },
                onFrameFeedback: { [weak self] fb in
                    guard let self else { return }
                    self.faceBoxes = fb.faceBoxes
                    self.collectedSamples = fb.collectedSamples
                    self.targetSamples = fb.targetSamples
                    self.latestQuality = fb.latestQuality
                    self.guidanceText = fb.guidanceText
                    self.isAcceptableFrame = fb.isAcceptableFrame
                }
            )

            self.previewSession = nil
            self.faceBoxes = []
            guard !Task.isCancelled else { return }

            switch result {
            case .success(let template):
                let total = self.visionGuard.templateCount
                self.collectedSamples = self.targetSamples
                self.stage = .succeeded(label: template.label, totalCount: total)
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

    var body: some View {
        VStack(spacing: 16) {
            headerSection
            previewStage
            statusAndProgressSection
            Spacer(minLength: 0)
            footerButtons
        }
        .padding(20)
        .frame(width: 440, height: 530)
    }

    private var headerSection: some View {
        VStack(spacing: 4) {
            Text(model.role == .primary ? "录入主人正面面容" : "追加主人面容模板")
                .font(.system(size: 17, weight: .semibold))
            Text("仅在本地提取并保存 512 维特征向量，绝不保存或上传任何照片。")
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
                faceBoxOverlay
                guideRingOverlay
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
                    Text("请前往「系统设置 → 隐私与安全性 → 相机」，勾选 LockCurtain Debug 后点击重试。")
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
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.green)
                    Text("录入成功（共 \(totalCount) 条模板）")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("已保存「\(savedLabel)」特征模板，现在可以开启视觉防偷窥。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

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

    private var guideRingOverlay: some View {
        Ellipse()
            .strokeBorder(
                model.isAcceptableFrame ? Color.green.opacity(0.65) : Color.white.opacity(0.35),
                style: StrokeStyle(lineWidth: 2, dash: [6, 6])
            )
            .frame(width: 170, height: 215)
            .allowsHitTesting(false)
    }

    private var faceBoxOverlay: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                let boxColor: Color = model.faceBoxes.count == 1
                    ? (model.isAcceptableFrame ? .green : .orange)
                    : .red
                for box in model.faceBoxes {
                    let mapped = CameraOverlayMapper.mapTopLeftNormalizedRect(
                        box,
                        in: size,
                        videoAspect: model.videoAspect,
                        mirrored: true
                    )
                    let path = Path(roundedRect: mapped, cornerRadius: 8)
                    ctx.stroke(path, with: .color(boxColor), lineWidth: 2.5)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .allowsHitTesting(false)
    }

    private var topGuidancePill: some View {
        VStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.isAcceptableFrame ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(model.guidanceText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.black.opacity(0.65), in: Capsule())
            .padding(.top, 12)
            Spacer()
        }
        .allowsHitTesting(false)
    }

    private var statusAndProgressSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("采样进度 \(model.collectedSamples)/\(model.targetSamples)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                Spacer()
                if let q = model.latestQuality {
                    Text(String(format: "质量分 %.2f", q))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(q >= 0.35 ? .green : .orange)
                } else {
                    Text("质量分 --")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            ProgressView(
                value: Double(model.collectedSamples),
                total: Double(max(1, model.targetSamples))
            )
            .progressViewStyle(.linear)
            .tint(model.collectedSamples >= model.targetSamples ? .green : .accentColor)

            HStack(spacing: 6) {
                ForEach(0..<max(1, model.targetSamples), id: \.self) { idx in
                    Capsule()
                        .fill(idx < model.collectedSamples ? Color.green : Color.secondary.opacity(0.22))
                        .frame(height: 4)
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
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
