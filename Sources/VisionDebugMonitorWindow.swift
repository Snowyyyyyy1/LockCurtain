// VisionDebugMonitorWindow.swift —— 可开关的实时视觉防偷窥调试小窗
//
// [INPUT]: 依赖 AppKit、SwiftUI、AVFoundation、VisionGuardAdapter、VisionGuardEngine、
//          AntiPeepCoordinator、LiveCameraPreviewView、CameraOverlayMapper
// [OUTPUT]: 导出 VisionDebugMonitorController
// [POS]: 面向实测与调参的角落悬浮调试窗（默认关闭），展示实时相机画面、每张脸的绿/红/灰标注框、
//        分数、yaw/pitch、过滤原因以及底部 FPS/状态/ANE耗时；关闭后解绑订阅与预览层，零绘制开销
// [PROTOCOL]: Update this header on change, then check GEMINI.md

import AppKit
import AVFoundation
import SwiftUI

// ============================================================================
// MARK: - 调试小窗控制器
// ============================================================================

@MainActor
final class VisionDebugMonitorController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let visionGuard: VisionGuardAdapter
    private let antiPeep: AntiPeepCoordinator
    private let onEnableGuard: () -> Void
    private let onEnrollOwner: () -> Void
    private let onVisibilityChange: (Bool) -> Void

    private var viewModel: VisionDebugViewModel?

    var isOpen: Bool { panel?.isVisible == true }

    init(
        visionGuard: VisionGuardAdapter,
        antiPeep: AntiPeepCoordinator,
        onEnableGuard: @escaping () -> Void,
        onEnrollOwner: @escaping () -> Void,
        onVisibilityChange: @escaping (Bool) -> Void
    ) {
        self.visionGuard = visionGuard
        self.antiPeep = antiPeep
        self.onEnableGuard = onEnableGuard
        self.onEnrollOwner = onEnrollOwner
        self.onVisibilityChange = onVisibilityChange
        super.init()
    }

    func toggle() {
        if isOpen {
            close()
        } else {
            show()
        }
    }

    func show() {
        if panel == nil {
            let vm = VisionDebugViewModel(
                visionGuard: visionGuard,
                antiPeep: antiPeep,
                onEnableGuard: onEnableGuard,
                onEnrollOwner: onEnrollOwner
            )
            self.viewModel = vm

            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 380, height: 360),
                styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.title = "视觉防偷窥 · 实时调试"
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.delegate = self

            let host = NSHostingController(rootView: VisionDebugMonitorView(model: vm))
            p.contentViewController = host
            p.setContentSize(NSSize(width: 380, height: 360))

            // 默认停靠在主屏右下角，不挡住屏幕中央工作区
            if let v = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame {
                let sz = p.frame.size
                p.setFrameOrigin(NSPoint(x: v.maxX - sz.width - 20, y: v.minY + 20))
            }
            panel = p
        }

        attachLiveFeed()
        panel?.orderFrontRegardless()
        onVisibilityChange(true)
    }

    func close() {
        detachLiveFeed()
        panel?.orderOut(nil)
        onVisibilityChange(false)
    }

    /// 当防偷窥开启/关闭或状态变更时由 AppDelegate 通知同步（窗口未打开时零操作）
    func refreshIfOpen() {
        guard isOpen, let vm = viewModel else { return }
        vm.syncSessionAndState()
    }

    func windowWillClose(_ notification: Notification) {
        detachLiveFeed()
        onVisibilityChange(false)
    }

    private func attachLiveFeed() {
        guard let vm = viewModel else { return }
        vm.syncSessionAndState()
        visionGuard.onDebugDiagnostics = { [weak vm] diag in
            vm?.ingest(diag)
        }
    }

    private func detachLiveFeed() {
        visionGuard.onDebugDiagnostics = nil
        viewModel?.detachSession()
    }
}

// ============================================================================
// MARK: - 调试窗口状态模型
// ============================================================================

@MainActor
private final class VisionDebugViewModel: ObservableObject {
    @Published var session: AVCaptureSession?
    @Published var videoAspect: CGFloat = 4.0 / 3.0
    @Published var isCameraRunning: Bool = false
    @Published var hasTemplates: Bool = false
    @Published var diagnostics: VisionFrameDiagnostics?
    @Published var visionStateName: String = "idle"
    @Published var guardPhaseName: String = "disabled"
    @Published var ownerThreshold: Float = 0.42

    private let visionGuard: VisionGuardAdapter
    private let antiPeep: AntiPeepCoordinator
    let onEnableGuard: () -> Void
    let onEnrollOwner: () -> Void

    init(
        visionGuard: VisionGuardAdapter,
        antiPeep: AntiPeepCoordinator,
        onEnableGuard: @escaping () -> Void,
        onEnrollOwner: @escaping () -> Void
    ) {
        self.visionGuard = visionGuard
        self.antiPeep = antiPeep
        self.onEnableGuard = onEnableGuard
        self.onEnrollOwner = onEnrollOwner
    }

    func syncSessionAndState() {
        isCameraRunning = visionGuard.isCameraRunning
        hasTemplates = visionGuard.hasTemplates
        ownerThreshold = visionGuard.config.ownerMatchThreshold
        visionStateName = visionGuard.state.stateName
        guardPhaseName = antiPeep.phase.rawValue
        videoAspect = visionGuard.currentCaptureAspectRatio
        session = visionGuard.isCameraRunning ? visionGuard.activeCaptureSession : nil
        if let latest = visionGuard.latestDiagnostics, visionGuard.isCameraRunning {
            diagnostics = latest
        } else if !visionGuard.isCameraRunning {
            diagnostics = nil
        }
    }

    func ingest(_ diag: VisionFrameDiagnostics) {
        diagnostics = diag
        visionStateName = diag.state.stateName
        guardPhaseName = antiPeep.phase.rawValue
        isCameraRunning = visionGuard.isCameraRunning
        videoAspect = visionGuard.currentCaptureAspectRatio
        if session !== visionGuard.activeCaptureSession {
            session = visionGuard.activeCaptureSession
        }
    }

    func detachSession() {
        session = nil
        diagnostics = nil
    }
}

// ============================================================================
// MARK: - 调试小窗 SwiftUI 视图
// ============================================================================

private struct VisionDebugMonitorView: View {
    @ObservedObject var model: VisionDebugViewModel

    var body: some View {
        VStack(spacing: 0) {
            cameraStage
                .frame(width: 380, height: 285)
                .clipped()

            Divider()

            statusFooter
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
        }
        .frame(width: 380, height: 360)
    }

    @ViewBuilder
    private var cameraStage: some View {
        ZStack {
            Color.black

            if model.isCameraRunning, model.session != nil {
                LiveCameraPreviewView(session: model.session, mirrored: true)
                faceOverlayCanvas
                legendBadge
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("防偷窥监控未运行")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(model.hasTemplates
                         ? "开启视觉防偷窥后，这里会实时显示人脸框与相似度分数。"
                         : "尚未录入主人面容，请先录入后再开启视觉防偷窥。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.72))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    if model.hasTemplates {
                        Button("立即开启防偷窥") { model.onEnableGuard() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    } else {
                        Button("录入主人面容") { model.onEnrollOwner() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private var faceOverlayCanvas: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    guard let faces = model.diagnostics?.faces else { return }
                    for face in faces {
                        let rect = CameraOverlayMapper.mapTopLeftNormalizedRect(
                            face.boundingBox,
                            in: size,
                            videoAspect: model.videoAspect,
                            mirrored: true
                        )
                        let color = Self.color(for: face.disposition)
                        let path = Path(roundedRect: rect, cornerRadius: 5)
                        ctx.stroke(path, with: .color(color), lineWidth: face.isThreat ? 2.8 : 2.0)
                    }
                }

                if let faces = model.diagnostics?.faces {
                    ForEach(faces, id: \.trackID) { face in
                        let rect = CameraOverlayMapper.mapTopLeftNormalizedRect(
                            face.boundingBox,
                            in: geo.size,
                            videoAspect: model.videoAspect,
                            mirrored: true
                        )
                        let tagColor = Self.color(for: face.disposition)
                        Text(Self.overlayCaption(for: face))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(tagColor.opacity(0.88), in: RoundedRectangle(cornerRadius: 4))
                            .fixedSize()
                            .position(
                                x: min(max(rect.midX, 58), geo.size.width - 58),
                                y: max(12, rect.minY - 10)
                            )
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var legendBadge: some View {
        VStack {
            HStack(spacing: 8) {
                legendDot(.green, "主人")
                legendDot(.red, "威胁")
                legendDot(.gray, "忽略")
                Spacer()
                if let diag = model.diagnostics {
                    Text("人脸 \(diag.faces.count) · 威胁 \(diag.activeThreatCount)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(.black.opacity(0.58), in: Capsule())
            .padding(8)
            Spacer()
        }
        .allowsHitTesting(false)
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.system(size: 10, weight: .medium)).foregroundStyle(.white)
        }
    }

    private var statusFooter: some View {
        let fpsText = model.diagnostics.map { String(format: "%.1f/%.1f", $0.measuredFPS, $0.targetFPS) } ?? "--"
        let aneText = model.diagnostics.map { String(format: "%.1fms", $0.processingMilliseconds) } ?? "--"
        let scoreText = model.diagnostics?.bestOwnerScore.map {
            String(format: "%.2f / %.2f", $0, model.ownerThreshold)
        } ?? String(format: "-- / %.2f", model.ownerThreshold)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                metricItem(label: "FPS", value: fpsText)
                metricItem(label: "ANE", value: aneText)
                metricItem(label: "主人分", value: scoreText)
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                metricItem(label: "Vision", value: model.visionStateName)
                metricItem(label: "Phase", value: model.guardPhaseName)
                Spacer(minLength: 0)
            }
        }
    }

    private func metricItem(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
    }

    private static func color(for disposition: FaceDisposition) -> Color {
        switch disposition {
        case .owner:
            return .green
        case .peepingThreat:
            return .red
        case .ignoredTooSmall, .ignoredHeadPose, .ignoredStaticBackground, .unalignedSkipped:
            return .gray
        case .lowQualityDeferred:
            return .yellow
        }
    }

    private static func overlayCaption(for face: TrackedFaceReport) -> String {
        let scoreStr = face.ownerScore.map { String(format: "%.2f", $0) } ?? "--"
        let degPose: String = {
            var parts: [String] = []
            if let y = face.yaw {
                parts.append(String(format: "y%+.0f°", y * 180.0 / .pi))
            }
            if let p = face.pitch {
                parts.append(String(format: "p%+.0f°", p * 180.0 / .pi))
            }
            return parts.isEmpty ? "" : " " + parts.joined(separator: " ")
        }()

        switch face.disposition {
        case .owner:
            return "主人 \(scoreStr)"
        case .peepingThreat:
            return "陌生人 \(scoreStr)\(degPose)"
        default:
            let reason = face.filterReason ?? "忽略"
            if face.disposition == .ignoredHeadPose {
                return "\(reason) \(scoreStr)\(degPose)"
            }
            return "\(reason) \(scoreStr)"
        }
    }
}
