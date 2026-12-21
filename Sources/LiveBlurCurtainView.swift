// LiveBlurCurtainView.swift —— 实时动态毛玻璃视图与每屏常驻窗口池
//
// [INPUT]: 依赖 AppKit、QuartzCore、SkyLightSpace、OverlayWindow、ScreenLayoutChange、
//          AntiPeepPresentation、AntiPeepPolicy
// [OUTPUT]: 导出 LiveBlurEngine、LiveBlurCurtainView、PeekingPanel、PeekingWindowPool
// [POS]: 防偷窥模式（.peeking）的渲染与窗口生命周期承载层，由 OverlayController 持有并配合
//        ScreenChangeCoalescer 维持多屏常驻零抖动池；不依赖屏幕录制权限。
//        按反应方式画模糊 / 压暗 / 只提醒，在旁人方向的屏幕边缘亮光；遮挡期间 30Hz 轮询
//        ⌃⌥（临时看清）与鼠标位置（只在「这是我」按钮上接点击，其余穿透）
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
    /// 旁人方向的屏幕边缘亮光：容器跟提示条一起淡入淡出，里面的渐变层做呼吸
    private let glowContainer = CALayer()
    private let glowLayer = CAGradientLayer()
    private var glowDirection: PeepDirection?
    private var fallbackEffectView: NSVisualEffectView?
    private let bannerView = PeepBannerView()
    private var bannerTopConstraint: NSLayoutConstraint?

    private var currentTargetRadius: Double = 0
    private var animationGeneration: UInt64 = 0

    /// 重度模糊时的轻微磨砂压暗透明度（避免纯白页面刺眼，同时增强防偷窥不可读性）
    static let blurTintOpacity: Float = 0.14
    /// 边缘亮光的宽度（占屏幕短边的比例，上下限 pt）
    private static let glowFraction: CGFloat = 0.11
    private static let glowRange: ClosedRange<CGFloat> = 90...180
    private static let glowPulseKey = "peepGlowPulse"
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
        tintLayer.backgroundColor = NSColor.black.cgColor
        tintLayer.opacity = 0
        layer?.addSublayer(tintLayer)

        // 亮光在压暗层之上、提示条之下（提示条的 layer 随 addSubview 排在后面）
        glowContainer.frame = bounds
        glowContainer.opacity = 0
        glowLayer.colors = [NSColor.systemOrange.withAlphaComponent(0.75).cgColor, NSColor.systemOrange.withAlphaComponent(0).cgColor]
        glowLayer.isHidden = true
        glowContainer.addSublayer(glowLayer)
        layer?.addSublayer(glowContainer)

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

    /// 只有「这是我」按钮接点击，其余区域点击穿透（窗口平时 ignoresMouseEvents，鼠标移到按钮上才放开）
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bannerView.confirmButtonHit(convert(local, to: bannerView))
    }

    /// 「这是我」按钮在屏幕坐标里的位置；按钮没显示时为 nil
    var confirmButtonScreenFrame: NSRect? {
        guard let window, bannerView.alphaValue > 0.01 else { return nil }
        return bannerView.confirmButtonRect.map { window.convertToScreen(bannerView.convert($0, to: nil)) }
    }

    var onConfirmOwner: (() -> Void)? {
        get { bannerView.onConfirm }
        set { bannerView.onConfirm = newValue }
    }

    func setConfirmHovered(_ hovered: Bool) {
        bannerView.setConfirmHovered(hovered)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer?.frame = bounds
        tintLayer.frame = bounds
        glowContainer.frame = bounds
        layoutGlow()
        CATransaction.commit()
    }

    /// 在旁人方向的屏幕边缘亮光：左右两侧贴对应边，后方、正前方、未知贴顶边
    func setGlowDirection(_ direction: PeepDirection?, reduceMotion: Bool) {
        guard direction != glowDirection else { return }
        glowDirection = direction
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glowLayer.isHidden = direction == nil
        layoutGlow()
        CATransaction.commit()
        glowLayer.removeAnimation(forKey: Self.glowPulseKey)
        guard direction != nil, !reduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.55
        pulse.toValue = 1.0
        pulse.duration = 1.1
        pulse.autoreverses = true
        // 只呼吸几下引起注意，然后停在常亮：一直动会让整屏窗口每帧重新合成，费电
        pulse.repeatCount = 3
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glowLayer.add(pulse, forKey: Self.glowPulseKey)
    }

    private func layoutGlow() {
        guard let direction = glowDirection else { return }
        let size = bounds.size
        let depth = min(max(min(size.width, size.height) * Self.glowFraction, Self.glowRange.lowerBound),
                        Self.glowRange.upperBound)
        // layer 坐标原点在左下：startPoint 是最亮的一端
        switch direction {
        case .left:
            glowLayer.frame = CGRect(x: 0, y: 0, width: depth, height: size.height)
            glowLayer.startPoint = CGPoint(x: 0, y: 0.5); glowLayer.endPoint = CGPoint(x: 1, y: 0.5)
        case .right:
            glowLayer.frame = CGRect(x: size.width - depth, y: 0, width: depth, height: size.height)
            glowLayer.startPoint = CGPoint(x: 1, y: 0.5); glowLayer.endPoint = CGPoint(x: 0, y: 0.5)
        case .behind, .front, .unknown:
            glowLayer.frame = CGRect(x: 0, y: size.height - depth, width: size.width, height: depth)
            glowLayer.startPoint = CGPoint(x: 0.5, y: 1); glowLayer.endPoint = CGPoint(x: 0.5, y: 0)
        }
    }

    func updateTopSafeInset(_ inset: CGFloat) {
        bannerTopConstraint?.constant = max(inset, 28) + 14
    }

    func updateBanner(statusText: String, hintText: String, temporarilyCleared: Bool, offersConfirm: Bool) {
        if temporarilyCleared {
            bannerView.update(
                iconName: "eye.fill",
                statusText: "已临时清晰查看",
                hintText: "松开 ⌃⌥ 恢复遮挡",
                showsConfirm: false
            )
        } else {
            bannerView.update(
                iconName: "eye.slash.fill",
                statusText: statusText,
                hintText: hintText,
                showsConfirm: offersConfirm
            )
        }
    }

    /// 平滑过渡到目标模糊半径，支持中途打断并从当前视觉帧无缝接续
    func animate(
        toRadius targetRadius: Double,
        referenceMaxRadius: Double,
        tintOpacity: Float,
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
        let targetTintOpacity = tintOpacity
        let effectiveDuration = reduceMotion ? 0 : max(0, duration)
        currentTargetRadius = clampedRadius
        animateGlowContainer(to: bannerAlpha, duration: effectiveDuration)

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
        glowContainer.opacity = 0
        CATransaction.commit()
        setGlowDirection(nil, reduceMotion: true)
        fallbackEffectView?.alphaValue = 0
        bannerView.alphaValue = 0
    }

    /// 亮光容器跟提示条同步淡入淡出
    private func animateGlowContainer(to alpha: CGFloat, duration: TimeInterval) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        if duration <= 0 { CATransaction.setDisableActions(true) }
        glowContainer.opacity = Float(alpha)
        CATransaction.commit()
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
    private let effectView = NSVisualEffectView()
    private let iconView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let dotLabel = NSTextField(labelWithString: "·")
    private let hintLabel = NSTextField(labelWithString: "")
    private let confirmButton = BannerButton(title: "这是我", target: nil, action: nil)
    var onConfirm: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        effectView.translatesAutoresizingMaskIntoConstraints = false
        effectView.blendingMode = .behindWindow
        effectView.material = .hudWindow
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 17
        effectView.layer?.masksToBounds = true
        effectView.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 0.36).cgColor
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        addSubview(effectView)

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        statusLabel.lineBreakMode = .byTruncatingTail

        dotLabel.font = .systemFont(ofSize: 12, weight: .medium)
        dotLabel.textColor = NSColor.white.withAlphaComponent(0.38)

        hintLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.68)
        hintLabel.lineBreakMode = .byTruncatingTail

        confirmButton.target = self
        confirmButton.action = #selector(confirmTapped)
        confirmButton.isHidden = true

        let stack = NSStackView(views: [iconView, statusLabel, dotLabel, hintLabel, confirmButton])
        stack.setCustomSpacing(12, after: hintLabel)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            stack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: effectView.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// point 在本视图坐标里；落在「这是我」按钮上才返回按钮
    func confirmButtonHit(_ point: NSPoint) -> NSView? {
        guard let rect = confirmButtonRect, rect.contains(point) else { return nil }
        return confirmButton
    }

    /// 「这是我」按钮在本视图坐标里的位置；按钮隐藏时为 nil
    var confirmButtonRect: NSRect? {
        confirmButton.isHidden ? nil : confirmButton.convert(confirmButton.bounds, to: self)
    }

    func setConfirmHovered(_ hovered: Bool) {
        confirmButton.isHovered = hovered
    }

    @objc private func confirmTapped() { onConfirm?() }

    func update(iconName: String, statusText: String, hintText: String, showsConfirm: Bool) {
        iconView.image = NSImage(systemSymbolName: iconName, accessibilityDescription: statusText)
        statusLabel.stringValue = statusText
        let trimmedHint = hintText.trimmingCharacters(in: .whitespacesAndNewlines)
        hintLabel.stringValue = trimmedHint
        dotLabel.isHidden = trimmedHint.isEmpty
        hintLabel.isHidden = trimmedHint.isEmpty
        confirmButton.isHidden = !showsConfirm
        if !showsConfirm { confirmButton.isHovered = false }
    }
}

/// 提示条里的胶囊按钮：窗口不激活 LockCurtain，所以第一下点击就要生效，并具备悬停提亮与按压缩放
@MainActor
private final class BannerButton: NSButton {
    var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            updateAppearance(pressed: false)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        font = .systemFont(ofSize: 12, weight: .semibold)
        contentTintColor = .white
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityLabel("这是我：验证身份后撤下遮挡")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var title: String {
        didSet {
            attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            ])
        }
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 22, height: 24)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        updateAppearance(pressed: true)
        super.mouseDown(with: event)
        updateAppearance(pressed: false)
    }

    private func updateAppearance(pressed: Bool) {
        guard let layer else { return }
        let alpha: CGFloat = pressed ? 0.34 : (isHovered ? 0.28 : 0.18)
        let scale: CGFloat = pressed ? 0.96 : 1.0
        var t = CATransform3DIdentity
        if scale != 1.0 {
            let mx = bounds.midX, my = bounds.midY
            t = CATransform3DTranslate(t, mx, my, 0)
            t = CATransform3DScale(t, scale, scale, 1)
            t = CATransform3DTranslate(t, -mx, -my, 0)
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0))
        layer.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
        layer.transform = t
        CATransaction.commit()
    }
}

// ============================================================================
// MARK: - 每屏常驻防偷窥窗口池（空闲隐藏零开销，触发零新建抖动）
// ============================================================================

/// 防偷窥遮挡窗口：nonactivatingPanel，点「这是我」不会把 LockCurtain 切到前台、抢走主人正在用的 app
@MainActor
final class PeekingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PeekingWindowPool {
    private struct Entry {
        let window: PeekingPanel
        let view: LiveBlurCurtainView
    }

    /// 按住这组修饰键临时看清（只这两个，多按别的不算）
    static let clearModifiers: NSEvent.ModifierFlags = [.control, .option]
    /// 遮挡期间轮询修饰键与鼠标位置的间隔：修饰键单独按下不产生全局事件，不申请输入监控权限只能轮询
    private static let inputPollInterval: TimeInterval = 1.0 / 30
    /// 按住 / 松开临时看清键
    var onClearKeyChange: ((Bool) -> Void)?
    /// 点了「这是我」
    var onConfirmOwner: (() -> Void)?
    private var inputPoll: Timer?
    private var clearKeyHeld = false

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
            startInputPoll()
            for entry in entries.values {
                entry.view.updateBanner(
                    statusText: presentation.statusText,
                    hintText: presentation.hintText,
                    temporarilyCleared: presentation.isTemporarilyCleared,
                    offersConfirm: presentation.offersOwnerConfirm
                )
                entry.view.setGlowDirection(presentation.direction, reduceMotion: reduceMotion)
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
            let tint = Self.tintOpacity(for: presentation, policy: policy)
            for entry in entries.values {
                entry.view.animate(
                    toRadius: presentation.blurRadius,
                    referenceMaxRadius: policy.targetBlurRadius,
                    tintOpacity: tint,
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
        stopInputPoll()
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
                tintOpacity: 0,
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
        stopInputPoll()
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

        var createdWindows: [PeekingPanel] = []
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
                        temporarilyCleared: lastPresentation.isTemporarilyCleared,
                        offersConfirm: lastPresentation.offersOwnerConfirm
                    )
                    entry.view.setGlowDirection(lastPresentation.direction, reduceMotion: true)
                    entry.window.orderFrontRegardless()
                    entry.view.animate(
                        toRadius: lastPresentation.blurRadius,
                        referenceMaxRadius: lastPolicy.targetBlurRadius,
                        tintOpacity: Self.tintOpacity(for: lastPresentation, policy: lastPolicy),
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

    /// 压暗层不透明度：模糊方式只轻压一点防白页刺眼，调暗方式压到 policy.dimOpacity，只提醒不压
    private static func tintOpacity(for presentation: AntiPeepPresentation, policy: AntiPeepPolicy) -> Float {
        guard presentation.isBlurred else { return 0 }
        switch presentation.style {
        case .blur:   return LiveBlurCurtainView.blurTintOpacity
        case .dim:    return policy.dimOpacity
        case .notify: return 0
        }
    }

    // MARK: - 临时看清键与「这是我」按钮

    private func startInputPoll() {
        guard inputPoll == nil else { return }
        let timer = Timer(timeInterval: Self.inputPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollInput() }
        }
        RunLoop.main.add(timer, forMode: .common)
        inputPoll = timer
    }

    private func stopInputPoll() {
        inputPoll?.invalidate()
        inputPoll = nil
        for entry in entries.values {
            entry.window.ignoresMouseEvents = true
            entry.view.setConfirmHovered(false)
        }
        if clearKeyHeld {
            clearKeyHeld = false
            onClearKeyChange?(false)
        }
    }

    private func pollInput() {
        let flags = NSEvent.modifierFlags.intersection([.command, .control, .option, .shift])
        let held = flags == Self.clearModifiers
        if held != clearKeyHeld {
            clearKeyHeld = held
            onClearKeyChange?(held)
        }
        // 鼠标在「这是我」上才接点击，别处一律穿透给下面的 app
        let mouse = NSEvent.mouseLocation
        for entry in entries.values {
            let over = entry.view.confirmButtonScreenFrame?.contains(mouse) ?? false
            entry.view.setConfirmHovered(over)
            if entry.window.ignoresMouseEvents == over { entry.window.ignoresMouseEvents = !over }
        }
    }

    private func makePooledEntry(for screen: NSScreen, topInset: CGFloat) -> Entry {
        let w = PeekingPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        w.hidesOnDeactivate = false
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
        view.onConfirmOwner = { [weak self] in self?.onConfirmOwner?() }
        w.contentView = view
        return Entry(window: w, view: view)
    }

    private func adoptSpaceIfNeeded(_ windows: [PeekingPanel]) {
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
