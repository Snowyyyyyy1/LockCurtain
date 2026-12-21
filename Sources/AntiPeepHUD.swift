// AntiPeepHUD.swift —— 顶部轻量毛玻璃胶囊 HUD（独立无边框、不抢焦点、点击穿透、自动淡出）
//
// [INPUT]: 依赖 AppKit、QuartzCore；不依赖 UNUserNotificationCenter 通知权限
// [OUTPUT]: 导出 AntiPeepHUDStyle、AntiPeepHUD（单例 show(style:title:detail:duration:)）
// [POS]: 防偷窥全流程的 100% 可见即时反馈层，由 AppDelegate / FaceEnrollWindow / StatusPanel 调用，
//        位于主屏顶部刘海/菜单栏下方，保证 debug / ad-hoc 包下任何操作都有明确屏幕视觉反馈
// [PROTOCOL]: Update this header on change, then check GEMINI.md

import AppKit
import QuartzCore

// ============================================================================
// MARK: - HUD 样式
// ============================================================================

enum AntiPeepHUDStyle {
    case success
    case info
    case warning
    case error

    var symbolName: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .info:    return "eye.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error:   return "xmark.octagon.fill"
        }
    }

    var accentColor: NSColor {
        switch self {
        case .success: return .systemGreen
        case .info:    return .systemBlue
        case .warning: return .systemOrange
        case .error:   return .systemRed
        }
    }

    var defaultDuration: TimeInterval {
        switch self {
        case .success, .info: return 2.1
        case .warning:        return 2.4
        case .error:          return 2.8
        }
    }
}

// ============================================================================
// MARK: - 顶部毛玻璃胶囊 HUD
// ============================================================================

@MainActor
final class AntiPeepHUD {
    static let shared = AntiPeepHUD()

    private var panel: NSPanel?
    private var pillView: HUDCapsuleView?
    private var dismissWork: DispatchWorkItem?
    private var generation: UInt64 = 0

    private init() {}

    /// 强 ease-out 曲线：入场与退场都立刻响应，不拖泥带水
    private static let easeOutCurve = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)

    /// 在主屏顶部刘海/菜单栏下方弹出轻量胶囊提示，自动淡出；连续调用会平滑替换文案并重置计时
    func show(
        _ style: AntiPeepHUDStyle,
        title: String,
        detail: String? = nil,
        symbolName: String? = nil,
        duration: TimeInterval? = nil
    ) {
        let holdSeconds = duration ?? style.defaultDuration
        generation &+= 1
        let myGen = generation

        dismissWork?.cancel()
        dismissWork = nil

        let (panel, pill) = ensurePanel()
        pill.configure(
            symbolName: symbolName ?? style.symbolName,
            tint: style.accentColor,
            title: title,
            detail: detail
        )

        let fittingSize = pill.fittingContentSize()
        let screen = NSScreen.screens.first ?? NSScreen.main
        let targetOrigin = Self.topCenterOrigin(for: fittingSize, on: screen)
        let targetFrame = NSRect(origin: targetOrigin, size: fittingSize)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        let alreadyVisible = panel.isVisible && panel.alphaValue > 0.05
        if reduceMotion {
            pill.setScale(1.0, animated: false)
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        } else if alreadyVisible {
            pill.setScale(1.0, animated: false)
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = Self.easeOutCurve
                panel.animator().alphaValue = 1
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            let startOrigin = NSPoint(x: targetOrigin.x, y: targetOrigin.y + 6)
            panel.setFrame(NSRect(origin: startOrigin, size: fittingSize), display: true)
            panel.alphaValue = 0
            pill.setScale(0.96, animated: false)
            panel.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = Self.easeOutCurve
                panel.animator().alphaValue = 1
                panel.animator().setFrameOrigin(targetOrigin)
            }
            pill.setScale(1.0, animated: true, duration: 0.18, timing: Self.easeOutCurve)
        }

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.dismiss(expectedGeneration: myGen)
            }
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1.0, holdSeconds), execute: work)
    }

    func hideImmediately() {
        generation &+= 1
        dismissWork?.cancel()
        dismissWork = nil
        panel?.orderOut(nil)
        panel?.alphaValue = 0
    }

    private func dismiss(expectedGeneration: UInt64) {
        guard generation == expectedGeneration, let panel else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            panel.alphaValue = 0
            panel.orderOut(nil)
            return
        }
        let exitOrigin = NSPoint(x: panel.frame.origin.x, y: panel.frame.origin.y + 4)
        pillView?.setScale(0.97, animated: true, duration: 0.14, timing: Self.easeOutCurve)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            ctx.timingFunction = Self.easeOutCurve
            panel.animator().alphaValue = 0
            panel.animator().setFrameOrigin(exitOrigin)
        }, completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, self.generation == expectedGeneration else { return }
                panel?.orderOut(nil)
                self.pillView?.setScale(1.0, animated: false)
            }
        })
    }

    private func ensurePanel() -> (NSPanel, HUDCapsuleView) {
        if let panel, let pillView {
            return (panel, pillView)
        }
        let p = NonActivatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let view = HUDCapsuleView(frame: NSRect(x: 0, y: 0, width: 280, height: 44))
        p.contentView = view
        panel = p
        pillView = view
        return (p, view)
    }

    /// 定位在主屏顶部刘海/菜单栏下方居中
    private static func topCenterOrigin(for size: NSSize, on screen: NSScreen?) -> NSPoint {
        guard let screen else {
            return NSPoint(x: 400, y: 700)
        }
        let frame = screen.frame
        let safeTop = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY, 28)
        let x = round(frame.midX - size.width / 2)
        let y = round(frame.maxY - safeTop - 12 - size.height)
        return NSPoint(x: x, y: y)
    }
}

// ============================================================================
// MARK: - 内部面板与毛玻璃胶囊视图
// ============================================================================

private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class HUDCapsuleView: NSView {
    private let effectView = NSVisualEffectView()
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")
    private let textStack = NSStackView()
    private let rootStack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        effectView.translatesAutoresizingMaskIntoConstraints = false
        effectView.blendingMode = .behindWindow
        effectView.material = .hudWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        addSubview(effectView)

        iconBadge.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 13

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconBadge.addSubview(iconView)

        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1

        detailField.font = .systemFont(ofSize: 11.5, weight: .regular)
        detailField.textColor = .secondaryLabelColor
        detailField.lineBreakMode = .byTruncatingTail
        detailField.maximumNumberOfLines = 1

        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.addArrangedSubview(titleField)
        textStack.addArrangedSubview(detailField)

        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.orientation = .horizontal
        rootStack.alignment = .centerY
        rootStack.spacing = 10
        rootStack.edgeInsets = NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 16)
        rootStack.addArrangedSubview(iconBadge)
        rootStack.addArrangedSubview(textStack)
        effectView.addSubview(rootStack)

        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconBadge.widthAnchor.constraint(equalToConstant: 26),
            iconBadge.heightAnchor.constraint(equalToConstant: 26),
            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            rootStack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: effectView.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        effectView.layer?.cornerRadius = bounds.height / 2
    }

    /// 围绕胶囊中心做轻微缩放（0.96 -> 1.0），不依赖 anchorPoint 偏移以免破坏 Auto Layout
    func setScale(_ scale: CGFloat, animated: Bool, duration: TimeInterval = 0.16, timing: CAMediaTimingFunction? = nil) {
        guard let layer = effectView.layer else { return }
        let midX = effectView.bounds.midX
        let midY = effectView.bounds.midY
        var t = CATransform3DIdentity
        if scale != 1.0 {
            t = CATransform3DTranslate(t, midX, midY, 0)
            t = CATransform3DScale(t, scale, scale, 1)
            t = CATransform3DTranslate(t, -midX, -midY, 0)
        }
        if animated {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = layer.presentation()?.transform ?? layer.transform
            anim.toValue = t
            anim.duration = duration
            anim.timingFunction = timing ?? CAMediaTimingFunction(name: .easeOut)
            layer.transform = t
            layer.add(anim, forKey: "hudScale")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "hudScale")
            layer.transform = t
            CATransaction.commit()
        }
    }

    func configure(symbolName: String, tint: NSColor, title: String, detail: String?) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?.withSymbolConfiguration(cfg)
        iconView.image = img
        iconView.contentTintColor = tint
        iconBadge.layer?.backgroundColor = tint.withAlphaComponent(0.18).cgColor

        titleField.stringValue = title
        if let detail, !detail.isEmpty {
            detailField.stringValue = detail
            detailField.isHidden = false
        } else {
            detailField.stringValue = ""
            detailField.isHidden = true
        }
        needsLayout = true
    }

    func fittingContentSize() -> NSSize {
        layoutSubtreeIfNeeded()
        let raw = rootStack.fittingSize
        let width = min(max(raw.width, 190), 480)
        let height = max(raw.height, 44)
        return NSSize(width: ceil(width), height: ceil(height))
    }
}
