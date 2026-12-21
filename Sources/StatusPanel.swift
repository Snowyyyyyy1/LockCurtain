// StatusPanel.swift —— 菜单栏左键弹出的面板：常用操作 + 视觉防偷窥主控卡片 + 手机一行 + 保持唤醒和谁在阻止睡眠 + 过去 24 小时
//
// [INPUT]: 依赖 AppKit、SwiftUI、KeepAwake、PhonePairing、SleepLedgerStore、AntiPeepTypes
// [OUTPUT]: 导出 AntiPeepPanelSnapshot、StatusPanelActions、StatusPanelController
// [POS]: 菜单栏左键主交互入口；视觉防偷窥实时数据条与阻止睡眠列表在 Popover 打开期间定时刷新，关闭即拆掉视图停刷
// [PROTOCOL]: Update this header on change, then check GEMINI.md
//
// 右键是菜单（撤下幕布、保持唤醒、配对 / 撤销配对、退出 LockCurtain 都在那里，见 AppDelegate.buildStatusMenu）。
// 「手机」那一行（A2）：已连上 / 没连上；没配对时右边是「配对手机」按钮，按钮行里不再有配对。整行点开 设置 › 手机。
// 阻止睡眠的列表放在 TimelineView 里每 2 秒重读一次；面板关掉时拆掉整个视图，TimelineView 随之停掉。
// 保持唤醒的剩余时间跟着同一个 TimelineView 刷新。
// 过去 24 小时读 powerd 的 ASL 日志（几毫秒；读不到退回 pmset，3～4 秒），每次打开面板时在后台读，5 分钟内不重读

import AppKit
import SwiftUI

struct AntiPeepPanelSnapshot {
    /// 防偷窥保护（旁人模糊/调暗/提醒）是否开启；与「离开自动盖上 / 回来自动撤下」独立
    let isPeepShieldEnabled: Bool
    /// 共享视觉摄像头是否被任一功能（防偷窥或在场自动幕布）请求运行
    let isGuardWanted: Bool
    let isCameraRunning: Bool
    let isSuspendedBySystem: Bool
    let isEnrolling: Bool
    let enrollingProgress: String
    let hasTemplates: Bool
    let templateCount: Int
    /// 自动学习产生的独立模板数（用于决定是否可重置自动学习）
    let learnedTemplateCount: Int
    /// 认出主人时累计自动学习的次数
    let learnedUpdateCount: Int
    let isModelAvailable: Bool
    let modelPath: String
    let isPaused: Bool
    let pauseRemainingMinutes: Int
    let manualOverride: Bool
    let phase: AntiPeepGuardPhase
    let visionState: VisionGuardState
    let faceCount: Int
    let threatCount: Int
    let ownerPresent: Bool
    let bestOwnerScore: Float?
    let ownerThreshold: Float
    let processingMs: Double?
    let lastError: String?
    let isDebugWindowOpen: Bool
}

struct StatusPanelActions {
    let enterAway: () -> Void
    let preview: () -> Void
    let openPairing: () -> Void
    let openPhonePage: () -> Void
    let openAntiPeepSettings: () -> Void
    let openSettings: () -> Void
    let toggleAntiPeep: (Bool) -> Void
    let enrollPrimary: () -> Void
    let enrollAlternate: () -> Void
    let togglePauseAntiPeep: () -> Void
    let toggleDebugMonitor: () -> Void
    let snapshotAntiPeep: () -> AntiPeepPanelSnapshot
}

@MainActor
final class StatusPanelController: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let ledger = SleepLedgerStore()
    private let makeContent: () -> NSViewController

    init(actions: StatusPanelActions, keepAwake: KeepAwake, pairing: PhonePairing) {
        // 先收起面板再执行：进离开模式、预览或打开录入窗前收起 popover
        let close = { [popover] in popover.performClose(nil) }
        makeContent = { [ledger] in
            let host = NSHostingController(rootView: StatusPanelView(
                enterAway: { close(); actions.enterAway() },
                preview: { close(); actions.preview() },
                openPairing: { close(); actions.openPairing() },
                openPhonePage: { close(); actions.openPhonePage() },
                openAntiPeepSettings: { close(); actions.openAntiPeepSettings() },
                openSettings: { close(); actions.openSettings() },
                toggleAntiPeep: { wantOn in
                    let snap = actions.snapshotAntiPeep()
                    if wantOn && !snap.hasTemplates { close() }
                    actions.toggleAntiPeep(wantOn)
                },
                enrollPrimary: { close(); actions.enrollPrimary() },
                enrollAlternate: { close(); actions.enrollAlternate() },
                togglePauseAntiPeep: { actions.togglePauseAntiPeep() },
                toggleDebugMonitor: { actions.toggleDebugMonitor() },
                snapshotAntiPeep: actions.snapshotAntiPeep,
                ledger: ledger, keepAwake: keepAwake, pairing: pairing))
            host.sizingOptions = [.preferredContentSize]
            return host
        }
        super.init()
        popover.behavior = .transient
        popover.delegate = self
    }

    func toggle(from button: NSStatusBarButton) {
        if popover.isShown { popover.performClose(nil); return }
        ledger.refreshIfStale()
        if popover.contentViewController == nil { popover.contentViewController = makeContent() }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // 系统开着键盘导航时，第一个按钮会带蓝色焦点环；打开时不聚焦，Tab 照样能进
        popover.contentViewController?.view.window?.makeFirstResponder(nil)
    }

    /// 关掉的面板不留视图：NSPopover 会一直持有内容，TimelineView 就会每 2 秒读一次阻止睡眠的列表
    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
    }
}

/// 暗色下用黄、亮色下用橙：黄字在浅色背景上看不清
private let warmYellow = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .systemYellow : .systemOrange
})

private struct StatusPanelView: View {
    let enterAway: () -> Void
    let preview: () -> Void
    let openPairing: () -> Void
    let openPhonePage: () -> Void
    let openAntiPeepSettings: () -> Void
    let openSettings: () -> Void
    let toggleAntiPeep: (Bool) -> Void
    let enrollPrimary: () -> Void
    let enrollAlternate: () -> Void
    let togglePauseAntiPeep: () -> Void
    let toggleDebugMonitor: () -> Void
    let snapshotAntiPeep: () -> AntiPeepPanelSnapshot
    @ObservedObject var ledger: SleepLedgerStore
    @ObservedObject var keepAwake: KeepAwake
    @ObservedObject var pairing: PhonePairing
    @State private var antiPeepTick: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button(action: enterAway) { Label("盖上幕布", systemImage: "figure.walk.departure") }
                    .buttonStyle(.borderedProminent)
                Button("预览幕布", action: preview)
                Spacer()
                Button(action: openSettings) { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("设置…")
            }
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let _ = antiPeepTick
                AntiPeepCard(
                    snapshot: snapshotAntiPeep(),
                    onToggleGuard: { on in
                        toggleAntiPeep(on)
                        antiPeepTick &+= 1
                    },
                    onEnrollPrimary: enrollPrimary,
                    onEnrollAlternate: enrollAlternate,
                    onOpenAntiPeepSettings: openAntiPeepSettings,
                    onTogglePause: {
                        togglePauseAntiPeep()
                        antiPeepTick &+= 1
                    },
                    onToggleDebug: {
                        toggleDebugMonitor()
                        antiPeepTick &+= 1
                    }
                )
            }
            PhoneRow(pairing: pairing, openPairing: openPairing, openPhonePage: openPhonePage)
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                SleepBlockersCard(snapshot: SleepBlockers.snapshot(), keepAwake: keepAwake)
            }
            SleepHistoryCard(store: ledger)
        }
        .padding(14)
        .frame(width: 360)
    }
}

// MARK: - 视觉防偷窥主控卡片

private struct AntiPeepCard: View {
    let snapshot: AntiPeepPanelSnapshot
    @AppStorage(PrefKey.antiPeepResponse) private var response = AntiPeepResponseStyle.blur
    @AppStorage(PrefKey.awayWhenOwnerLeft) private var ownerLeftSeconds = 0
    @AppStorage(PrefKey.liftAwayWhenOwnerReturned) private var liftOnOwnerReturn = false
    @State private var showDetails = false
    let onToggleGuard: (Bool) -> Void
    let onEnrollPrimary: () -> Void
    let onEnrollAlternate: () -> Void
    let onOpenAntiPeepSettings: () -> Void
    let onTogglePause: () -> Void
    let onToggleDebug: () -> Void

    private var badge: (text: String, color: Color, icon: String) {
        if snapshot.isEnrolling {
            return ("录入中", Color(nsColor: .systemBlue), "camera.viewfinder")
        }
        if snapshot.phase == .shielding || snapshot.manualOverride {
            return ("防窥模糊中", Color(nsColor: .systemRed), "eye.slash.fill")
        }
        if snapshot.phase == .temporarilyCleared {
            return ("临时清晰", Color(nsColor: .systemBlue), "eye.fill")
        }
        if snapshot.isPeepShieldEnabled && snapshot.isPaused {
            return ("暂停中 (\(snapshot.pauseRemainingMinutes)m)", Color(nsColor: .systemGray), "pause.circle.fill")
        }
        if let err = snapshot.lastError, !err.isEmpty, !snapshot.isCameraRunning {
            return ("错误", Color(nsColor: .systemOrange), "exclamationmark.triangle.fill")
        }
        if !snapshot.hasTemplates {
            return ("未录入", Color(nsColor: .systemGray), "person.crop.circle.badge.questionmark")
        }
        if snapshot.isGuardWanted && snapshot.isSuspendedBySystem {
            return ("锁屏休眠中", Color(nsColor: .systemGray), "moon.zzz.fill")
        }
        if snapshot.isPeepShieldEnabled {
            switch snapshot.visionState {
            case .peepingConfirmed:
                return ("防窥模糊中", Color(nsColor: .systemRed), "eye.slash.fill")
            case .peepingSuspected:
                return ("疑似旁人", warmYellow, "exclamationmark.triangle.fill")
            case .ownerClear:
                return ("监控中·仅主人", Color(nsColor: .systemGreen), "eye.fill")
            case .ownerAbsent:
                return ("监控中·暂离", Color(nsColor: .systemTeal), "person.slash")
            case .idle:
                return (snapshot.isCameraRunning ? "监控中" : "启动中", Color(nsColor: .systemGreen), "eye.fill")
            }
        }
        // 防偷窥关闭，但「离开自动盖上 / 回来自动撤下」独立运行中
        if snapshot.isGuardWanted {
            if case .ownerAbsent = snapshot.visionState {
                return ("在场监测·暂离", Color(nsColor: .systemTeal), "person.slash")
            }
            return (snapshot.isCameraRunning ? "在场监测中" : "启动中", Color(nsColor: .systemTeal), "person.crop.circle")
        }
        if liftOnOwnerReturn {
            return ("待机·归来撤幕", Color(nsColor: .systemTeal), "person.crop.circle.badge.checkmark")
        }
        return ("已关闭", Color(nsColor: .systemGray), "eye.slash")
    }

    private var statusSummaryLine: String {
        if snapshot.isEnrolling {
            return snapshot.enrollingProgress.isEmpty ? "正在采集主人面容…" : snapshot.enrollingProgress
        }
        if let err = snapshot.lastError, !err.isEmpty, !snapshot.isCameraRunning {
            return err
        }
        if !snapshot.hasTemplates {
            return "先录入主人面容（仅存本地特征向量），即可独立使用防偷窥与自动盖/撤幕布。"
        }
        if snapshot.isPeepShieldEnabled && snapshot.isPaused {
            return "防偷窥已暂停，约 \(snapshot.pauseRemainingMinutes) 分钟后恢复；自动盖/撤幕布不受影响。"
        }
        if snapshot.isGuardWanted && snapshot.isSuspendedBySystem {
            return "系统锁屏/休眠时已自动关闭摄像头，解锁后恢复。"
        }
        if snapshot.isPeepShieldEnabled && snapshot.isCameraRunning {
            switch snapshot.visionState {
            case .peepingConfirmed(let count, let dir):
                let whereText = dir.map { "（\($0.localizedLabel)）" } ?? ""
                return "已检测到 \(count) 位旁人看屏\(whereText)，屏幕实时保护中。"
            case .peepingSuspected(let count):
                return "检测到 \(count) 位疑似旁人，正在防抖确认…"
            case .ownerClear:
                return snapshot.ownerPresent ? "仅检测到主人，画面保持清晰。" : "监控中，等待识别主人…"
            case .ownerAbsent(let sec):
                return "主人已离开镜头约 \(Int(sec)) 秒。"
            case .idle:
                return "摄像头已启动，正在检测画面…"
            }
        }
        if !snapshot.isPeepShieldEnabled && snapshot.isGuardWanted {
            if case .ownerAbsent(let sec) = snapshot.visionState {
                return "防偷窥已关闭；主人已离开镜头约 \(Int(sec)) 秒（满 \(ownerLeftSeconds) 秒自动盖幕布）。"
            }
            return "防偷窥已关闭；仅在场监测，离开 \(ownerLeftSeconds) 秒自动盖上幕布。"
        }
        if !snapshot.isPeepShieldEnabled && liftOnOwnerReturn {
            return "防偷窥已关闭；平时不开镜头，盖上离开幕布后检测到你回来自动撤下。"
        }
        return "已录入 \(snapshot.templateCount) 条面容模板，防偷窥与自动盖/撤幕布可独立开关。"
    }

    var body: some View {
        let info = badge
        let toggleBinding = Binding<Bool>(
            get: { snapshot.isPeepShieldEnabled },
            set: { newVal in onToggleGuard(newVal) }
        )
        let autoAwayBinding = Binding<Bool>(
            get: { ownerLeftSeconds > 0 },
            set: { ownerLeftSeconds = $0 ? Prefs.awayWhenOwnerLeftChoices[0] : 0 }
        )

        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: info.icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(info.color)
                    .frame(width: 28, height: 28)
                    .background(info.color.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("防偷窥保护")
                            .font(.system(size: 14, weight: .semibold))
                        statusPill(text: info.text, color: info.color)
                    }
                    Text(templateSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Toggle("", isOn: toggleBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(snapshot.isEnrolling)
                    .help(snapshot.isPeepShieldEnabled ? "关闭防偷窥保护（不影响自动盖/撤幕布）" : "开启防偷窥保护")
            }

            Text(statusSummaryLine)
                .font(.system(size: 11.5))
                .foregroundStyle(snapshot.lastError != nil && !snapshot.isCameraRunning ? Color(nsColor: .systemOrange) : .secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if snapshot.hasTemplates {
                if snapshot.isPeepShieldEnabled || snapshot.isPaused {
                    HStack(spacing: 8) {
                        Text("发现旁人时")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Picker("发现旁人时", selection: $response) {
                            ForEach(AntiPeepResponseStyle.allCases, id: \.self) { Text($0.localizedLabel).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }

                VStack(spacing: 5) {
                    HStack(spacing: 8) {
                        Text(ownerLeftSeconds > 0 ? "离开 \(ownerLeftSeconds)s 自动盖幕布" : "离开自动盖幕布")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Toggle("", isOn: autoAwayBinding)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .help("独立于防偷窥：连续未检测到主人时自动进入离开模式")
                    }
                    HStack(spacing: 8) {
                        Text("回来自动撤幕布")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Toggle("", isOn: $liftOnOwnerReturn)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .help("独立于防偷窥：离开模式下检测到主人回到镜头前且无旁人注视时，自动撤下幕布")
                    }
                }
            }

            // 精简主操作行：日常只露高频动作，工程监测收进「详情」
            HStack(spacing: 6) {
                if !snapshot.hasTemplates {
                    Button("录入面容", action: onEnrollPrimary)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(snapshot.isEnrolling)
                } else {
                    if snapshot.isPeepShieldEnabled || snapshot.isPaused {
                        Button(snapshot.isPaused ? "恢复防窥" : "暂停15分", action: onTogglePause)
                            .controlSize(.small)
                    }
                    Button("视觉设置…", action: onOpenAntiPeepSettings)
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { showDetails.toggle() }
                } label: {
                    HStack(spacing: 3) {
                        Text(showDetails ? "收起" : "详情")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .rotationEffect(.degrees(showDetails ? 180 : 0))
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("展开实时检测数据、面容模板与调试窗")
            }

            if showDetails {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(snapshot.isCameraRunning ? Color(nsColor: .systemGreen) : Color(nsColor: .systemGray))
                                .frame(width: 7, height: 7)
                            Text(snapshot.isCameraRunning ? "相机运行" : "相机未开")
                                .font(.system(size: 11, weight: .medium))
                        }
                        Text("人脸 \(snapshot.faceCount)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("威胁 \(snapshot.threatCount)")
                            .font(.system(size: 11, weight: snapshot.threatCount > 0 ? .semibold : .regular).monospacedDigit())
                            .foregroundStyle(snapshot.threatCount > 0 ? Color(nsColor: .systemRed) : .secondary)
                        Spacer(minLength: 0)
                        if let ms = snapshot.processingMs, snapshot.isCameraRunning {
                            Text(String(format: "%.0fms", ms))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    ownerMatchBar

                    HStack(spacing: 6) {
                        Button(snapshot.hasTemplates ? "重录正面" : "录入面容", action: onEnrollPrimary)
                            .controlSize(.small)
                            .disabled(snapshot.isEnrolling)
                        if snapshot.hasTemplates {
                            Button("追加模板", action: onEnrollAlternate)
                                .controlSize(.small)
                                .disabled(snapshot.isEnrolling)
                        }
                        Spacer(minLength: 0)
                        Button(action: onToggleDebug) {
                            Label("调试窗", systemImage: snapshot.isDebugWindowOpen ? "video.fill" : "video")
                                .labelStyle(.titleAndIcon)
                        }
                        .controlSize(.small)
                        .tint(snapshot.isDebugWindowOpen ? .accentColor : nil)
                        .help("开关实时视觉调试悬浮窗")
                    }
                }
                .padding(9)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
    }

    private func statusPill(text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5.5, height: 5.5)
            Text(text).font(.system(size: 10.5, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(color.opacity(0.16), in: Capsule())
    }

    private var ownerMatchBar: some View {
        let score = snapshot.bestOwnerScore
        let threshold = max(0.01, min(1.0, snapshot.ownerThreshold))
        let clampedScore = Double(max(0, min(1, score ?? 0)))
        let scoreLabel = score.map { String(format: "%.2f / 阈值 %.2f", $0, threshold) }
            ?? String(format: "-- / 阈值 %.2f", threshold)
        let barColor: Color = {
            guard let score else { return .secondary.opacity(0.35) }
            return score >= threshold ? Color(nsColor: .systemGreen) : warmYellow
        }()

        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("主人匹配度")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(scoreLabel)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(score != nil ? .primary : .secondary)
            }
            GeometryReader { geo in
                let w = geo.size.width
                let fillW = w * clampedScore
                let threshX = w * Double(threshold)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule().fill(barColor).frame(width: max(0, fillW))
                    Rectangle()
                        .fill(Color.primary.opacity(0.65))
                        .frame(width: 1.5, height: 8)
                        .offset(x: max(0, min(w - 1.5, threshX - 0.75)))
                }
            }
            .frame(height: 6)
        }
    }
}

/// 「手机」一行（A2）
private struct PhoneRow: View {
    @ObservedObject var pairing: PhonePairing
    let openPairing: () -> Void
    let openPhonePage: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "iphone").font(.system(size: 16)).frame(width: 20)
            Text("手机").font(.system(size: 13))
            Spacer()
            if pairing.phones.isEmpty {
                Button("配对手机", action: openPairing).controlSize(.small)
            } else {
                let on = pairing.anyPhoneConnected
                HStack(spacing: 5) {
                    Circle().fill(on ? Color(nsColor: .systemGreen) : Color(nsColor: .systemGray)).frame(width: 8, height: 8)
                    Text(on ? PhonePath.connectedText(pairing.connectedPath) : "没连上").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        .frame(height: 30)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(hovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { over in
            withAnimation(.easeOut(duration: 0.14)) { hovered = over }
        }
        .onTapGesture(perform: openPhonePage)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

private struct SleepBlockersCard: View {
    let snapshot: SleepBlockersSnapshot
    @ObservedObject var keepAwake: KeepAwake
    @State private var pickingTime = false
    @State private var endTime = Date()

    /// LockCurtain 自己的断言由上面保持唤醒那一行代表，不再重复列
    private var rows: [SleepBlocker] { snapshot.others }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(warmYellow)
                    .frame(width: 30, height: 30)
                    .background(warmYellow.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                Text("阻止睡眠")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(warmYellow)
                Spacer()
                if !keepAwake.isOn && !pickingTime { keepAwakeMenu }
            }
            if pickingTime { timePicker }
            if let until = keepAwake.until { keepAwakeRow(until) }
            if rows.isEmpty && !keepAwake.isOn {
                Text("没有 app 在阻止睡眠。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                HStack(spacing: 10) {
                    Image(nsImage: row.icon)
                        .resizable()
                        .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.title)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !row.reason.isEmpty {
                            Text(row.reason)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    KindBadge(kind: row.kind)
                }
                .help(row.reason)
            }
            if snapshot.systemServices > 0 {
                Text("另有 \(snapshot.systemServices) 个系统服务也在阻止睡眠。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
    }

    private var keepAwakeMenu: some View {
        Menu("保持唤醒") {
            KeepAwakeMenuItems(keepAwake: keepAwake) {
                endTime = KeepAwakeText.defaultEndTime()
                pickingTime = true
            }
        }
        .fixedSize()
        .help("不盖幕布，只让电脑不睡；屏幕照样会熄灭")
    }

    private var timePicker: some View {
        KeepAwakeTimePicker(keepAwake: keepAwake, endTime: $endTime) { pickingTime = false }
    }

    private func keepAwakeRow(_ until: KeepAwake.Until) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("LockCurtain 保持唤醒")
                    .font(.system(size: 13, weight: .medium))
                Text(Self.detail(until))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("停止") { keepAwake.stop() }
        }
    }

    private static func detail(_ until: KeepAwake.Until) -> String { KeepAwakeText.detail(until) }
}

private struct KindBadge: View {
    let kind: SleepBlockKind

    var body: some View {
        let (text, color) = kind == .display ? ("显示器", Color(nsColor: .systemBlue)) : ("系统", warmYellow)
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(color.opacity(0.18), in: Capsule())
    }
}

// MARK: - 过去 24 小时

private let sleepColor = Color(nsColor: .systemIndigo)
private let activeColor = Color(nsColor: .systemGreen).opacity(0.75)

private func duration(_ seconds: Double) -> String { KeepAwakeText.duration(seconds) }

private struct SleepHistoryCard: View {
    @ObservedObject var store: SleepLedgerStore
    @State private var hoverFraction: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("过去 24 小时").font(.system(size: 13, weight: .semibold))
                Spacer()
                if store.isLoading { ProgressView().controlSize(.small) }
            }
            if let l = store.ledger {
                VStack(spacing: 4) {
                    HistoryBar(ledger: l, hoverFraction: $hoverFraction)
                        .frame(height: 14)
                    if let frac = hoverFraction {
                        HistoryHoverReadout(ledger: l, fraction: frac)
                            .transition(.opacity)
                    } else {
                        HStack { Text("24 小时前"); Spacer(); Text("12 小时前"); Spacer(); Text("现在") }
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
                .animation(.easeOut(duration: 0.12), value: hoverFraction != nil)
                HStack(alignment: .top, spacing: 18) {
                    LegendItem(color: sleepColor, label: "睡眠", seconds: l.asleep.totalDuration)
                    LegendItem(color: activeColor, label: "在用", seconds: l.active.totalDuration)
                    LegendItem(color: warmYellow, label: "被阻止", seconds: l.blocked.totalDuration)
                        .help("醒着、没人在用，但有程序不让它睡")
                }
                if !l.apps.isEmpty {
                    Text("被谁阻止").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(l.apps.prefix(5)) { c in
                    let app = SleepBlockers.display(processName: c.id)
                    HStack(spacing: 8) {
                        Image(nsImage: app.icon).resizable().frame(width: 18, height: 18)
                        Text(app.title).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(duration(c.seconds)).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if !l.services.isEmpty {
                    let names = l.services.prefix(2).map(\.id).joined(separator: "、") + (l.services.count > 2 ? " 等" : "")
                    Text("系统服务 \(duration(l.servicesTotal))（\(names)）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if store.error != nil {
                // D12：读不到时能再读一次（错误细节写日志，不上界面）
                HStack(spacing: 6) {
                    Text("没读到。").font(.callout).foregroundStyle(.secondary)
                    Button("再读一次") { store.refresh() }.controlSize(.small)
                }
            } else {
                Text("正在读取电源日志…").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// 24 小时的时间条：底色是醒着但没人用、也没被拦着（在等空闲计时）；鼠标划过可查看对应时刻与区间明细
private struct HistoryBar: View {
    let ledger: SleepLedger
    @Binding var hoverFraction: Double?

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                let w = ledger.window
                func paint(_ set: IntervalSet, _ color: Color) {
                    for iv in set.intervals {
                        let x0 = CGFloat((iv.start - w.start) / w.duration) * size.width
                        let x1 = CGFloat((iv.end - w.start) / w.duration) * size.width
                        ctx.fill(Path(CGRect(x: x0, y: 0, width: max(x1 - x0, 1), height: size.height)), with: .color(color))
                    }
                }
                paint(ledger.asleep, sleepColor)
                paint(ledger.active, activeColor)
                paint(ledger.blocked, warmYellow)

                if let frac = hoverFraction {
                    let x = min(max(0, CGFloat(frac) * size.width), size.width - 1.5)
                    ctx.fill(Path(CGRect(x: x, y: 0, width: 1.5, height: size.height)), with: .color(.primary.opacity(0.85)))
                }
            }
            .background(.quaternary)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    let w = max(1, geo.size.width)
                    hoverFraction = min(max(0, Double(loc.x / w)), 1)
                case .ended:
                    hoverFraction = nil
                }
            }
        }
    }
}

/// 鼠标悬停在 24 小时时间条上时显示的单行区间明细（时刻 + 状态 + 起止时间与时长）
private struct HistoryHoverReadout: View {
    let ledger: SleepLedger
    let fraction: Double

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        let t = ledger.window.start + fraction * ledger.window.duration
        let sample = Self.inspect(ledger: ledger, at: t)
        HStack(spacing: 5) {
            Circle().fill(sample.color).frame(width: 6, height: 6)
            Text(sample.label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary)
            Text(sample.detail)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    private static func inspect(ledger: SleepLedger, at t: Double) -> (label: String, color: Color, detail: String) {
        let pairs: [(IntervalSet, String, Color)] = [
            (ledger.blocked, "被阻止", warmYellow),
            (ledger.active, "在用", activeColor),
            (ledger.asleep, "睡眠", sleepColor),
        ]
        for (set, label, color) in pairs {
            if let iv = set.intervals.first(where: { t >= $0.start && t <= $0.end }) {
                let s = timeFmt.string(from: Date(timeIntervalSince1970: iv.start))
                let e = timeFmt.string(from: Date(timeIntervalSince1970: iv.end))
                return (label, color, "\(s)–\(e) · \(duration(iv.duration))")
            }
        }
        let clock = timeFmt.string(from: Date(timeIntervalSince1970: t))
        return ("空闲等待", .secondary, "\(clock)（未睡眠、无阻止）")
    }
}

private struct LegendItem: View {
    let color: Color
    let label: String
    let seconds: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
                Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(duration(seconds)).font(.system(size: 12, weight: .medium).monospacedDigit())
        }
        .lineLimit(1)
    }
}

extension AntiPeepCard {
    /// 「已录入 2 条模板 · 已自动学习 5 次」：让用户知道识别在随使用变准
    var templateSummary: String {
        guard snapshot.hasTemplates else { return "未录入主人面容" }
        let base = "已录入 \(snapshot.templateCount) 条模板"
        return snapshot.learnedUpdateCount > 0 ? base + " · 已自动学习 \(snapshot.learnedUpdateCount) 次" : base
    }
}
