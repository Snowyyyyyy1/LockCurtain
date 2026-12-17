// LiveBlurCurtainView.swift —— 实时动态毛玻璃视图与每屏常驻窗口池
//
// [INPUT]: 依赖 AppKit、QuartzCore、SkyLightSpace、OverlayWindow、ScreenLayoutChange、
//          AntiPeepPresentation、AntiPeepPolicy
// [OUTPUT]: 导出 LiveBlurEngine、LiveBlurCurtainView、PeekingWindowPool
// [POS]: 防偷窥模式（.peeking）的渲染与窗口生命周期承载层，由 OverlayController 持有并配合
//        ScreenChangeCoalescer 维持多屏常驻零抖动池；不依赖屏幕录制权限
// [PROTOCOL]: Update this header on change

import AppKit
import CoreGraphics
import QuartzCore

// ============================================================================
// MARK: - 实时模糊引擎选型
// ============================================================================

/// 实时动态模糊底层实现：
/// 实测 macOS 27.3（Build 26C62）下：
///   - CABackdropLayer + CAFilter("gaussianBlur")（windowServerAware = true, scale = 0.5）
///     在 SkyLight Space 400 与普通空间 CGShieldingWindowLevel 下均可实时采样下层 Space 0 动态画面，
///     且支持 GPU 连续插值动画（CABasicAnimation keyPath: filters.gaussianBlur.inputRadius, 0 -> 40），
///     无额外白雾偏色，不依赖屏幕录制权限。
///   - NSVisualEffectView(.behindWindow) 作为 100% 公开 API 兜底，在私有类不可用时自动降级为透明渐变。
enum LiveBlurEngine: String {
    case backdropLayer = "CABackdropLayer"
    case visualEffectFallback = "NSVisualEffectView"
}

// ============================================================================
// MARK: - 实时动态毛玻璃视图（含顶部轻量提示条）
// ============================================================================

@MainActor
final class LiveBlurCurtainView: NSView {
    let engine: LiveBlurEngine

    private var backdropLayer: CALayer?
    private let tintLayer = CALayer()
    private var fallbackEffectView: NSVisualEffectView?
    private let bannerView = PeepBannerView()
    private var bannerTopConstraint: NSLayoutConstraint?

    private var currentTargetRadius: Double = 0
    private var animationGeneration: UInt64 = 0

    /// 重度模糊时的轻微磨砂压暗透明度（避免纯白页面刺眼，同时增强防偷窥不可读性）
    private static let maxTintOpacity: Float = 0.14
    private static let blurKeyPath = "filters.gaussianBlur.inputRadius"
    private static let blurAnimKey = "liveBlurRadiusAnim"
    private static let tintAnimKey = "liveBlurTintAnim"

    init(frame: NSRect, topSafeInset: CGFloat) {
        if let backdrop = Self.makeBackdropLayer(frame: NSRect(origin: .zero, size: frame.size)) {
            self.engine = .backdropLayer
            self.backdropLayer = backdrop
        } else {
            self.engine = .visualEffectFallback
            self.backdropLayer = nil
        }

        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        if let backdrop = backdropLayer {
            backdrop.setValue(false, forKey: "enabled")
            layer?.addSublayer(backdrop)
        } else {
            let vev = NSVisualEffectView(frame: bounds)
            vev.autoresizingMask = [.width, .height]
            vev.blendingMode = .behindWindow
            vev.material = .hudWindow
            vev.state = .active
            vev.alphaValue = 0
            addSubview(vev)
            fallbackEffectView = vev
        }

        tintLayer.frame = bounds
        tintLayer.backgroundColor = NSColor.black.withAlphaComponent(CGFloat(Self.maxTintOpacity)).cgColor
        tintLayer.opacity = 0
        layer?.addSublayer(tintLayer)

        bannerView.translatesAutoresizingMaskIntoConstraints = false
        bannerView.alphaValue = 0
        addSubview(bannerView)

        let topOffset = max(topSafeInset, 28) + 14
        let topConstraint = bannerView.topAnchor.constraint(equalTo: topAnchor, constant: topOffset)
        bannerTopConstraint = topConstraint
        NSLayoutConstraint.activate([
            bannerView.centerXAnchor.constraint(equalTo: centerXAnchor),
            topConstraint,
            bannerView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            bannerView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer?.frame = bounds
        tintLayer.frame = bounds
        CATransaction.commit()
    }

    func updateTopSafeInset(_ inset: CGFloat) {
        bannerTopConstraint?.constant = max(inset, 28) + 14
    }

    func updateBanner(statusText: String, hintText: String, temporarilyCleared: Bool) {
        if temporarilyCleared {
            bannerView.update(
                iconName: "eye.fill",
                statusText: "已临时清晰查看",
                hintText: "松开快捷键恢复防偷窥模糊"
            )
        } else {
            bannerView.update(
                iconName: "eye.slash.fill",
                statusText: statusText,
                hintText: hintText
            )
        }
    }

    /// 平滑过渡到目标模糊半径，支持中途打断并从当前视觉帧无缝接续
    func animate(
        toRadius targetRadius: Double,
        referenceMaxRadius: Double,
        bannerAlpha: CGFloat,
        duration: TimeInterval,
        easing: CAMediaTimingFunctionName,
        reduceMotion: Bool,
        completion: (() -> Void)? = nil
    ) {
        animationGeneration &+= 1
        let myGen = animationGeneration
        let clampedRadius = max(0, targetRadius)
        let denom = max(referenceMaxRadius, 1)
        let normalized = min(1.0, max(0.0, clampedRadius / denom))
        let targetTintOpacity = Float(normalized)
        let effectiveDuration = reduceMotion ? 0 : max(0, duration)
        currentTargetRadius = clampedRadius

        switch engine {
        case .backdropLayer:
            animateBackdropLayer(
                toRadius: clampedRadius,
                targetTintOpacity: targetTintOpacity,
                bannerAlpha: bannerAlpha,
                duration: effectiveDuration,
                easing: easing,
                generation: myGen,
                completion: completion
            )
        case .visualEffectFallback:
            animateFallbackView(
                targetAlpha: CGFloat(normalized),
                targetTintOpacity: targetTintOpacity,
                bannerAlpha: bannerAlpha,
                duration: effectiveDuration,
                generation: myGen,
                completion: completion
            )
        }
    }

    /// 立即归零并关闭背景采样，确保窗口隐藏时零 GPU/合成器开销
    func resetToIdle() {
        animationGeneration &+= 1
        currentTargetRadius = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let backdrop = backdropLayer {
            backdrop.removeAnimation(forKey: Self.blurAnimKey)
            backdrop.setValue(0.0, forKeyPath: Self.blurKeyPath)
            backdrop.setValue(false, forKey: "enabled")
        }
        tintLayer.removeAnimation(forKey: Self.tintAnimKey)
        tintLayer.opacity = 0
        CATransaction.commit()
        fallbackEffectView?.alphaValue = 0
        bannerView.alphaValue = 0
    }

    // MARK: - 内部动画实现

    private func animateBackdropLayer(
        toRadius targetRadius: Double,
        targetTintOpacity: Float,
        bannerAlpha: CGFloat,
        duration: TimeInterval,
        easing: CAMediaTimingFunctionName,
        generation myGen: UInt64,
        completion: (() -> Void)?
    ) {
        guard let backdrop = backdropLayer else {
            completion?()
            return
        }

        let currentVisualRadius: Double = {
            if let pres = backdrop.presentation(),
               let val = pres.value(forKeyPath: Self.blurKeyPath) as? Double {
                return val
            }
            if let val = backdrop.value(forKeyPath: Self.blurKeyPath) as? Double {
                return val
            }
            return currentTargetRadius
        }()
        let currentVisualTint = tintLayer.presentation()?.opacity ?? tintLayer.opacity

        // 只要目标非零或正从非零淡出，就保持 backdrop 采样开启；淡出完成后再由 resetToIdle 关闭
        backdrop.setValue(true, forKey: "enabled")

        if duration <= 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdrop.removeAnimation(forKey: Self.blurAnimKey)
            backdrop.setValue(targetRadius, forKeyPath: Self.blurKeyPath)
            tintLayer.removeAnimation(forKey: Self.tintAnimKey)
            tintLayer.opacity = targetTintOpacity
            CATransaction.commit()
            bannerView.alphaValue = bannerAlpha
            if targetRadius <= 0 {
                backdrop.setValue(false, forKey: "enabled")
            }
            completion?()
            return
        }

        let timing = CAMediaTimingFunction(name: easing)

        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(timing)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == myGen else { return }
                if targetRadius <= 0 {
                    self.backdropLayer?.setValue(false, forKey: "enabled")
                }
                completion?()
            }
        }

        let blurAnim = CABasicAnimation(keyPath: Self.blurKeyPath)
        blurAnim.fromValue = currentVisualRadius
        blurAnim.toValue = targetRadius
        blurAnim.duration = duration
        blurAnim.timingFunction = timing
        backdrop.setValue(targetRadius, forKeyPath: Self.blurKeyPath)
        backdrop.add(blurAnim, forKey: Self.blurAnimKey)

        let tintAnim = CABasicAnimation(keyPath: "opacity")
        tintAnim.fromValue = currentVisualTint
        tintAnim.toValue = targetTintOpacity
        tintAnim.duration = duration
        tintAnim.timingFunction = timing
        tintLayer.opacity = targetTintOpacity
        tintLayer.add(tintAnim, forKey: Self.tintAnimKey)

        CATransaction.commit()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = timing
            bannerView.animator().alphaValue = bannerAlpha
        }
    }

    private func animateFallbackView(
        targetAlpha: CGFloat,
        targetTintOpacity: Float,
        bannerAlpha: CGFloat,
        duration: TimeInterval,
        generation myGen: UInt64,
        completion: (() -> Void)?
    ) {
        guard let vev = fallbackEffectView else {
            completion?()
            return
        }
        if duration <= 0 {
            vev.alphaValue = targetAlpha
            tintLayer.opacity = targetTintOpacity
            bannerView.alphaValue = bannerAlpha
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            vev.animator().alphaValue = targetAlpha
            bannerView.animator().alphaValue = bannerAlpha
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.animationGeneration == myGen else { return }
                completion?()
            }
        })
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        tintLayer.opacity = targetTintOpacity
        CATransaction.commit()
    }

    private static func makeBackdropLayer(frame: CGRect) -> CALayer? {
        guard let backdropCls = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let filterCls = NSClassFromString("CAFilter") as? NSObject.Type else {
            return nil
        }
        let sel = NSSelectorFromString("filterWithType:")
        guard filterCls.responds(to: sel),
              let filter = filterCls.perform(sel, with: "gaussianBlur")?.takeUnretainedValue() as? NSObject else {
            return nil
        }
        filter.setValue("gaussianBlur", forKey: "name")
        filter.setValue(0.0, forKey: "inputRadius")
        filter.setValue(true, forKey: "inputNormalizeEdges")

        let layer = backdropCls.init()
        layer.frame = frame
        layer.setValue(true, forKey: "windowServerAware")
        layer.setValue(0.5, forKey: "scale")
        layer.filters = [filter]
        return layer
    }
}

// ============================================================================
// MARK: - 顶部轻量防偷窥提示条（不抢焦点、点击穿透）
// ============================================================================

@MainActor
private final class PeepBannerView: NSView {
    private let iconView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let dotLabel = NSTextField(labelWithString: "·")
    private let hintLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 17
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.72).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        statusLabel.lineBreakMode = .byTruncatingTail

        dotLabel.font = .systemFont(ofSize: 12, weight: .medium)
        dotLabel.textColor = NSColor.white.withAlphaComponent(0.38)

        hintLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.66)
        hintLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [iconView, statusLabel, dotLabel, hintLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(iconName: String, statusText: String, hintText: String) {
        iconView.image = NSImage(systemSymbolName: iconName, accessibilityDescription: statusText)
        statusLabel.stringValue = statusText
        let trimmedHint = hintText.trimmingCharacters(in: .whitespacesAndNewlines)
        hintLabel.stringValue = trimmedHint
        dotLabel.isHidden = trimmedHint.isEmpty
        hintLabel.isHidden = trimmedHint.isEmpty
    }
}

// ============================================================================
// MARK: - 每屏常驻防偷窥窗口池（空闲隐藏零开销，触发零新建抖动）
// ============================================================================

@MainActor
final class PeekingWindowPool {
    private struct Entry {
        let window: OverlayWindow
        let view: LiveBlurCurtainView
    }

    private var entries: [CGDirectDisplayID: Entry] = [:]
    private let stealthEnabled: Bool
    private var space: SkyLightSpace?

    private(set) var isVisible = false
    private var lastPresentation: AntiPeepPresentation = .hidden
    private var lastPolicy: AntiPeepPolicy = .default
    private var transitionGeneration: UInt64 = 0

    init(stealthEnabled: Bool, space: SkyLightSpace?) {
        self.stealthEnabled = stealthEnabled
        self.space = space
    }

    var windowCount: Int { entries.count }

    var activeWindowIDs: [UInt32] {
        guard isVisible else { return [] }
        return entries.values.compactMap { UInt32($0.window.windowNumber) }
    }

    var isHeldInSpace: Bool {
        guard isVisible, let space else { return false }
        let wins = entries.values.map(\.window)
        return !wins.isEmpty && space.holds(wins)
    }

    var engineName: String {
        entries.values.first?.view.engine.rawValue ?? LiveBlurEngine.backdropLayer.rawValue
    }

    /// 预创建当前全部屏幕的常驻窗口并保持隐藏（零开销待命）
    func prepare(screens: [NSScreen]) {
        reconcile(screens: screens, allowInPlaceMoveOnly: false)
    }

    /// 响应 ScreenChangeCoalescer 的多屏变更：
    ///   - .moved：原地更新窗口 frame 与顶部安全区，不销毁重建
    ///   - .rebuilt：增删对应屏幕的池内窗口，若正在遮挡则新屏立即同步当前模糊态
    func syncScreens(_ screens: [NSScreen], change: ScreenLayoutChange) {
        switch change {
        case .unchanged:
            return
        case .moved:
            reconcile(screens: screens, allowInPlaceMoveOnly: true)
        case .rebuilt:
            reconcile(screens: screens, allowInPlaceMoveOnly: false)
        }
    }

    /// 应用防偷窥展示状态（快速淡入 120-180ms、平滑淡出 250-350ms、支持中途打断与临时清晰窥屏）
    func apply(
        presentation: AntiPeepPresentation,
        policy: AntiPeepPolicy,
        screens: [NSScreen],
        onHidden: (() -> Void)? = nil
    ) {
        lastPolicy = policy
        let wasVisible = isVisible
        let previous = lastPresentation
        lastPresentation = presentation

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if presentation.isActive {
            transitionGeneration &+= 1
            reconcile(screens: screens, allowInPlaceMoveOnly: false)
            guard !entries.isEmpty else { return }

            let windows = entries.values.map(\.window)
            isVisible = true
            for entry in entries.values {
                entry.view.updateBanner(
                    statusText: presentation.statusText,
                    hintText: presentation.hintText,
                    temporarilyCleared: presentation.isTemporarilyCleared
                )
                if !wasVisible {
                    entry.window.orderFrontRegardless()
                }
            }
            if let space, !space.holds(windows) {
                adoptSpaceIfNeeded(windows)
            }

            let isClearToggle = wasVisible && (previous.isTemporarilyCleared != presentation.isTemporarilyCleared)
            let duration = isClearToggle ? policy.clearPeekFadeDuration : policy.fadeInDuration
            let easing: CAMediaTimingFunctionName = isClearToggle ? .easeInEaseOut : .easeOut

            let bannerAlpha: CGFloat = presentation.isTemporarilyCleared ? 0.58 : 1.0
            for entry in entries.values {
                entry.view.animate(
                    toRadius: presentation.blurRadius,
                    referenceMaxRadius: policy.targetBlurRadius,
                    bannerAlpha: bannerAlpha,
                    duration: duration,
                    easing: easing,
                    reduceMotion: reduceMotion
                )
            }
            return
        }

        // presentation.isActive == false：平滑淡出后隐藏窗口（零空闲开销）
        guard wasVisible else {
            onHidden?()
            return
        }

        transitionGeneration &+= 1
        let myGen = transitionGeneration
        isVisible = false
        let targets = Array(entries.values)
        guard !targets.isEmpty else {
            onHidden?()
            return
        }

        var remaining = targets.count
        for entry in targets {
            entry.view.animate(
                toRadius: 0,
                referenceMaxRadius: policy.targetBlurRadius,
                bannerAlpha: 0,
                duration: policy.fadeOutDuration,
                easing: .easeInEaseOut,
                reduceMotion: reduceMotion
            ) { [weak self] in
                guard let self, self.transitionGeneration == myGen else { return }
                entry.view.resetToIdle()
                entry.window.orderOut(nil)
                remaining -= 1
                if remaining == 0 {
                    onHidden?()
                }
            }
        }
    }

    /// 高优先级遮罩（.away / .lock / .preview）接管或应用退出时立即隐藏，不等待 300ms 淡出
    func hideImmediately() {
        transitionGeneration &+= 1
        isVisible = false
        lastPresentation = .hidden
        for entry in entries.values {
            entry.view.resetToIdle()
            entry.window.orderOut(nil)
        }
    }

    // MARK: - 池维护

    private func reconcile(screens: [NSScreen], allowInPlaceMoveOnly: Bool) {
        let currentIDs = Set(screens.map(\.displayID))

        if !allowInPlaceMoveOnly {
            let staleIDs = entries.keys.filter { !currentIDs.contains($0) }
            for id in staleIDs {
                if let entry = entries.removeValue(forKey: id) {
                    entry.view.resetToIdle()
                    entry.window.orderOut(nil)
                }
            }
        }

        var createdWindows: [OverlayWindow] = []
        for screen in screens {
            let id = screen.displayID
            let topInset = screen.safeAreaInsets.top
            if let existing = entries[id] {
                if existing.window.frame != screen.frame {
                    existing.window.setFrame(screen.frame, display: isVisible)
                }
                existing.view.updateTopSafeInset(topInset)
            } else {
                let entry = makePooledEntry(for: screen, topInset: topInset)
                entries[id] = entry
                createdWindows.append(entry.window)
                if isVisible && lastPresentation.isActive {
                    entry.view.updateBanner(
                        statusText: lastPresentation.statusText,
                        hintText: lastPresentation.hintText,
                        temporarilyCleared: lastPresentation.isTemporarilyCleared
                    )
                    entry.window.orderFrontRegardless()
                    entry.view.animate(
                        toRadius: lastPresentation.blurRadius,
                        referenceMaxRadius: lastPolicy.targetBlurRadius,
                        bannerAlpha: lastPresentation.isTemporarilyCleared ? 0.58 : 1.0,
                        duration: 0,
                        easing: .easeOut,
                        reduceMotion: true
                    )
                }
            }
        }

        if isVisible && !createdWindows.isEmpty {
            adoptSpaceIfNeeded(createdWindows)
        }
    }

    private func makePooledEntry(for screen: NSScreen, topInset: CGFloat) -> Entry {
        let w = OverlayWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.animationBehavior = .none
        w.isOpaque = false
        w.backgroundColor = .clear
        w.alphaValue = 1
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.sharingType = stealthEnabled ? .none : .readOnly
        w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.isReleasedWhenClosed = false

        let view = LiveBlurCurtainView(frame: NSRect(origin: .zero, size: screen.frame.size), topSafeInset: topInset)
        w.contentView = view
        return Entry(window: w, view: view)
    }

    private func adoptSpaceIfNeeded(_ windows: [OverlayWindow]) {
        guard let space, !windows.isEmpty else { return }
        if !space.adopt(windows) {
            NSLog("PeekingWindowPool: SkyLightSpace 不可用，保持普通空间 CGShieldingWindowLevel")
            self.space = nil
            for w in windows {
                w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
                w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            }
        }
    }
}
