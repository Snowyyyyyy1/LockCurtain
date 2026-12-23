// UnlockPanel.swift —— 离开模式「回来时：验证」与防偷窥「这是我」用的解锁面板
//
// [INPUT]: 依赖 AppKit、LocalAuthentication、LocalAuthenticationEmbeddedUI、OpenDirectory、QuartzCore
// [OUTPUT]: 导出 UnlockPanel（毛玻璃承托、密码框与提交箭头/校验微指示器、触控 ID、入场微缩放淡入、错码抖动）
// [POS]: 遮罩与防偷窥层上的独立非激活认证面板，由 OverlayController 在私有空间中拉起，不抢前台 app 焦点
// [PROTOCOL]: Update this header on change, then check GEMINI.md
//
// 像系统锁屏那样：头像、名字、密码框、触控 ID，全在 LockCurtain 自己的窗口里，
// 不弹任何系统框。密码交给系统在本机核对（OpenDirectory），LockCurtain 不保存、不记录。
// 面板是 nonactivatingPanel：不激活 LockCurtain 也能成为 key 窗口接键盘，agent 的 app 一直在前台。
// 不能靠切前台：macOS 14 起 NSApp.activate() 只是请求，tap 里收到的按键不算用户在操作 LockCurtain，
// 系统直接拒绝（实测 2026-10-29：弹面板 0.3 秒后 appActive=0、key=0，前台还是原来的 app）。

import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import OpenDirectory
import QuartzCore

@MainActor
final class UnlockPanel: NSPanel {
    /// 按回车、密码框里有内容时回调，密码框随即清空
    var onSubmit: ((String) -> Void)?
    /// Esc
    var onCancel: (() -> Void)?

    private let backdropView = NSVisualEffectView()
    private let passwordField = NSSecureTextField(frame: .zero)
    private let submitButton = NSButton(frame: .zero)
    private let spinner = NSProgressIndicator(frame: .zero)
    private let hintLabel = NSTextField(labelWithString: "")
    /// 密码框下面的红字：错了几次、还能试几次（D7）
    private let errorLabel = NSTextField(labelWithString: "")
    private var touchIDView: LAAuthenticationView?

    /// 底下是白底幕布时，毛玻璃上叠多深的黑：白光透上来是浅灰，白字看不清
    private static let tintOnLight: CGFloat = 0.62

    /// ctx = nil 表示触控 ID 不可用，只显示密码；onLight：面板底下是白底幕布
    init(contentRect: NSRect, ctx: LAContext?, onLight: Bool = false) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenNone]
        hidesOnDeactivate = false
        contentView?.wantsLayer = true          // 密码错时要抖 contentView 的 layer
        buildContent(ctx: ctx, onLight: onLight)
    }

    /// borderless 窗口默认不能成为 key，要接键盘得打开
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 吞掉所有 ⌘ / ⌃ 组合键。主菜单里有 ⌘Q 退出、⌘H 隐藏，面板拿到焦点后按下去会退出 LockCurtain、
    /// 露出没锁的桌面。按键等价先问 key window，这里返回 true 主菜单就收不到。
    /// 不带 ⌘ / ⌃ 的照常交给父类，回车、Esc 还要用
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control]).isEmpty ? super.performKeyEquivalent(with: event) : true
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    /// 回车：取出密码、立刻清空，交给外面核对（面板里不留明文）
    @objc private func submitFromField() {
        let password = passwordField.stringValue
        passwordField.stringValue = ""
        onSubmit?(password)
    }

    func focusPassword() {
        makeKey()
        _ = makeFirstResponder(passwordField)
    }

    /// 轻量入场：160ms 强 ease-out 淡入 + 微缩放，减弱动态效果时直接显示
    func presentAnimated() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            alphaValue = 1
            orderFrontRegardless()
            return
        }
        alphaValue = 0
        if let layer = backdropView.layer {
            let mx = backdropView.bounds.midX, my = backdropView.bounds.midY
            var start = CATransform3DIdentity
            start = CATransform3DTranslate(start, mx, my, 0)
            start = CATransform3DScale(start, 0.96, 0.96, 1)
            start = CATransform3DTranslate(start, -mx, -my, 0)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = start
            CATransaction.commit()
        }
        orderFrontRegardless()
        let curve = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = curve
            animator().alphaValue = 1
        }
        if let layer = backdropView.layer {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = layer.transform
            anim.toValue = CATransform3DIdentity
            anim.duration = 0.16
            anim.timingFunction = curve
            layer.transform = CATransform3DIdentity
            layer.add(anim, forKey: "unlockScaleIn")
        }
    }

    /// 核对密码期间禁止再输入，并显示微加载态，避免误以为卡死
    func setBusy(_ busy: Bool) {
        passwordField.isEnabled = !busy
        submitButton.isHidden = busy
        spinner.isHidden = !busy
        if busy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }

    /// 密码不对：抖一下、密码框下面一行红字说还能试几次，再把焦点放回密码框
    func rejected(attemptsLeft: Int) {
        errorLabel.stringValue = attemptsLeft <= 1 ? "密码不对，再错一次就先锁屏。" : "密码不对，还能试 \(attemptsLeft) 次。"
        errorLabel.isHidden = false
        if let layer = contentView?.layer {
            let shake = CAKeyframeAnimation(keyPath: "position.x")
            shake.values = [0, -10, 10, -6, 6, 0]
            shake.isAdditive = true
            shake.duration = 0.35
            layer.add(shake, forKey: "shake")
        }
        focusPassword()
    }

    /// 触控 ID 后来用不了（被锁定等）：收起图标，只留密码
    func useTouchID(_ on: Bool) {
        touchIDView?.isHidden = !on
        hintLabel.stringValue = on ? "触控 ID 或输入密码" : "输入密码"
    }

    /// prefetchUserPicture 读到的账户头像；还没读到时面板先用系统头像图标
    private static var prefetchedPicture: NSImage?

    /// 进离开模式时调：在后台读一次头像。读 OpenDirectory 是一次跨进程调用，弹面板时不在主线程上等它
    static func prefetchUserPicture() {
        Task.detached(priority: .utility) {
            guard let data = userPictureData() else { return }
            await MainActor.run { prefetchedPicture = NSImage(data: data) }
        }
    }

    /// 账户头像：OpenDirectory 里用户记录的 JPEGPhoto（第一个值是 Data）。会阻塞，别在主线程调
    nonisolated static func userPictureData() -> Data? {
        guard let node = try? ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication)),
              let record = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(),
                                            attributes: [kODAttributeTypeJPEGPhoto]),
              let values = try? record.values(forAttribute: kODAttributeTypeJPEGPhoto) else { return nil }
        return values.first as? Data
    }

    /// 预先读好的头像，没有就用系统头像图标；不碰 OpenDirectory
    static func userPicture() -> NSImage? {
        prefetchedPicture ?? NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)
    }

    private func buildContent(ctx: LAContext?, onLight: Bool) {
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        backdropView.blendingMode = .behindWindow
        backdropView.material = .hudWindow
        backdropView.state = .active
        backdropView.appearance = NSAppearance(named: .darkAqua)
        backdropView.wantsLayer = true
        backdropView.layer?.cornerRadius = 24
        backdropView.layer?.masksToBounds = true
        backdropView.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 0.32).cgColor
        backdropView.layer?.borderWidth = 1
        backdropView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        if onLight {
            // 要用子视图：NSVisualEffectView 不显示自己 layer 的 backgroundColor（实测 2026-12-23，改深浅截图没变化）
            let tint = NSView(frame: backdropView.bounds)
            tint.autoresizingMask = [.width, .height]
            tint.wantsLayer = true
            tint.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: Self.tintOnLight).cgColor
            backdropView.addSubview(tint)
        }

        let stack = NSStackView(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let avatar = NSImageView(frame: .zero)
        avatar.image = Self.userPicture()
        avatar.contentTintColor = NSColor.white.withAlphaComponent(0.85)   // 只对系统头像图标这类模板图生效
        avatar.imageScaling = .scaleProportionallyUpOrDown
        avatar.wantsLayer = true
        avatar.layer?.cornerRadius = 32
        avatar.layer?.masksToBounds = true
        avatar.layer?.borderWidth = 1.5
        avatar.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 64),
            avatar.heightAnchor.constraint(equalToConstant: 64),
        ])

        let name = NSTextField(labelWithString: NSFullUserName())
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        name.textColor = .white

        let box = NSView(frame: .zero)
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        box.layer?.cornerRadius = 16
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 212),
            box.heightAnchor.constraint(equalToConstant: 32),
        ])
        passwordField.isBordered = false
        passwordField.drawsBackground = false
        passwordField.focusRingType = .none
        passwordField.textColor = .white
        passwordField.font = .systemFont(ofSize: 13)
        // 默认的占位字是深灰，压在深色遮罩上看不见
        passwordField.placeholderAttributedString = NSAttributedString(string: "输入密码", attributes: [
            .foregroundColor: NSColor.white.withAlphaComponent(0.45), .font: NSFont.systemFont(ofSize: 13),
        ])
        passwordField.translatesAutoresizingMaskIntoConstraints = false
        passwordField.target = self
        passwordField.action = #selector(submitFromField)

        submitButton.isBordered = false
        submitButton.image = NSImage(systemSymbolName: "arrow.right.circle.fill", accessibilityDescription: "提交密码")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        submitButton.contentTintColor = NSColor.white.withAlphaComponent(0.75)
        submitButton.target = self
        submitButton.action = #selector(submitFromField)
        submitButton.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        // 高度不定死：文本框的字贴着顶上画，定高 28 会让字偏上；用自身高度再在框里垂直居中
        box.addSubview(passwordField)
        box.addSubview(submitButton)
        box.addSubview(spinner)
        NSLayoutConstraint.activate([
            passwordField.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 13),
            passwordField.trailingAnchor.constraint(equalTo: submitButton.leadingAnchor, constant: -4),
            passwordField.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            submitButton.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
            submitButton.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            submitButton.widthAnchor.constraint(equalToConstant: 22),
            submitButton.heightAnchor.constraint(equalToConstant: 22),
            spinner.centerXAnchor.constraint(equalTo: submitButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: submitButton.centerYAnchor),
        ])

        let hint = NSStackView(frame: .zero)
        hint.orientation = .horizontal
        hint.spacing = 6
        if let ctx {
            let authView = LAAuthenticationView(context: ctx, controlSize: .small)
            touchIDView = authView
            hint.addArrangedSubview(authView)
        }
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.66)
        hintLabel.stringValue = ctx == nil ? "输入密码" : "触控 ID 或输入密码"
        hint.addArrangedSubview(hintLabel)

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true

        for v in [avatar, name, box, errorLabel, hint] { stack.addArrangedSubview(v) }
        guard let content = contentView else { return }
        content.addSubview(backdropView)
        backdropView.addSubview(stack)
        NSLayoutConstraint.activate([
            backdropView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            backdropView.topAnchor.constraint(equalTo: content.topAnchor),
            backdropView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: backdropView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: backdropView.centerYAnchor),
        ])
    }

    /// 由系统在本机核对密码：LockCurtain 不保存、不记录密码，只拿到通过与否。
    /// 会阻塞（可能走网络账户），调用方放在后台线程
    nonisolated static func verifyLoginPassword(_ password: String) -> Bool {
        guard let node = try? ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication)),
              let record = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
        else { return false }
        return (try? record.verifyPassword(password)) != nil
    }
}
