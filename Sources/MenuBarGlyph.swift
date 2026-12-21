// MenuBarGlyph.swift —— 菜单栏图标：和 App 图标同一台初代 Mac，不同状态在屏幕里切换像素级语义符号
//
// [INPUT]: 依赖 AppKit、CoreGraphics
// [OUTPUT]: 导出 MenuBarGlyph（idle / locked / guarding / guardPaused / guardStandby / suspected / shielding / keepAwake）
// [POS]: 菜单栏唯一视觉识别层，由 AppDelegate.updateStatusIcon 按优先级选用，统一所有状态下的品牌辨识度
// [PROTOCOL]: Update this header on change, then check GEMINI.md
//
// 按 @2x 像素设计（40×40，y 朝下），直边都落在整像素上，Retina 下不发虚。
// 遮罩盖着时屏幕涂满、锁是抠出来的：用奇偶填充抠，不用 .clear，模板图画进去的上下文不一定是单独一层。
// 告警态（suspected / shielding）用动态 drawingHandler + labelColor 机身 + 语义强调色，深浅色菜单栏均自适应。

import AppKit

enum MenuBarGlyph {
    enum Variant {
        case idle
        case locked
        case guarding
        case guardPaused
        case guardStandby
        case keepAwake
        case suspected
        case shielding
    }

    static let idle = make(.idle, template: true, label: "LockCurtain")
    static let locked = make(.locked, template: true, label: "幕布已盖上")
    static let guarding = make(.guarding, template: true, label: "视觉防偷窥监控中")
    static let guardPaused = make(.guardPaused, template: true, label: "防偷窥暂停中")
    static let guardStandby = make(.guardStandby, template: true, label: "防偷窥休眠待机")
    static let keepAwake = make(.keepAwake, template: true, label: "保持唤醒中")
    static let suspected = make(.suspected, template: false, label: "疑似旁人注视")
    static let shielding = make(.shielding, template: false, label: "防窥模糊中")

    private static func make(_ variant: Variant, template: Bool, label: String) -> NSImage {
        let img = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.scaleBy(x: 0.5, y: 0.5)
            draw(c, variant: variant, template: template)
            return true
        }
        img.isTemplate = template
        img.accessibilityDescription = label
        return img
    }

    private static func rr(_ r: CGRect, _ k: CGFloat) -> CGPath { CGPath(roundedRect: r, cornerWidth: k, cornerHeight: k, transform: nil) }

    private static func draw(_ c: CGContext, variant: Variant, template: Bool) {
        let bodyColor: CGColor = template ? CGColor.black : NSColor.labelColor.cgColor
        c.setFillColor(bodyColor)
        // 机身外框、软驱口（所有状态共用同一初代 Mac 轮廓）
        c.addPath(rr(CGRect(x: 1, y: 1, width: 38, height: 38), 7))
        c.addPath(rr(CGRect(x: 4, y: 4, width: 32, height: 32), 4))
        c.fillPath(using: .evenOdd)
        c.fill(CGRect(x: 23, y: 31, width: 8, height: 2))

        let screen = CGRect(x: 8, y: 8, width: 24, height: 20)
        switch variant {
        case .locked:
            // 屏幕 → 锁身（抠掉）→ 钥匙孔（填回来）；锁梁的腿刚好停在锁身顶上，不重叠
            let shackle = CGMutablePath()
            shackle.move(to: CGPoint(x: 17, y: 18)); shackle.addLine(to: CGPoint(x: 17, y: 15))
            shackle.addArc(center: CGPoint(x: 20, y: 15), radius: 3, startAngle: .pi, endAngle: 0, clockwise: false)
            shackle.addLine(to: CGPoint(x: 23, y: 18))
            c.addPath(rr(screen, 4))
            c.addPath(shackle.copy(strokingWithWidth: 2, lineCap: .butt, lineJoin: .miter, miterLimit: 10))
            c.addRect(CGRect(x: 14, y: 18, width: 12, height: 7))
            c.addRect(CGRect(x: 19, y: 20, width: 2, height: 3))
            c.fillPath(using: .evenOdd)

        case .idle:
            drawScreenFrame(c, screen: screen, color: bodyColor)
            // 屏幕框里一张笑脸：两只眼、往左勾的鼻子、一道笑
            c.fill(CGRect(x: 14, y: 13, width: 2, height: 4))
            c.fill(CGRect(x: 24, y: 13, width: 2, height: 4))
            c.fill(CGRect(x: 20, y: 13, width: 1, height: 5))
            c.fill(CGRect(x: 18, y: 17, width: 3, height: 1))
            let smile = CGMutablePath()
            smile.move(to: CGPoint(x: 14, y: 21.5)); smile.addQuadCurve(to: CGPoint(x: 26, y: 21.5), control: CGPoint(x: 20, y: 26.5))
            c.setStrokeColor(bodyColor); c.setLineWidth(2); c.setLineCap(.round)
            c.addPath(smile); c.strokePath()

        case .guarding:
            drawScreenFrame(c, screen: screen, color: bodyColor)
            drawEye(c, color: bodyColor, slash: false)

        case .guardPaused:
            drawScreenFrame(c, screen: screen, color: bodyColor)
            // 屏幕中两条竖直暂停杠
            c.fill(CGRect(x: 15, y: 13, width: 3, height: 10))
            c.fill(CGRect(x: 22, y: 13, width: 3, height: 10))

        case .guardStandby:
            drawScreenFrame(c, screen: screen, color: bodyColor)
            // 闭合眼弧线：系统锁屏/休眠待机中
            let closed = CGMutablePath()
            closed.move(to: CGPoint(x: 13, y: 17.5))
            closed.addQuadCurve(to: CGPoint(x: 27, y: 17.5), control: CGPoint(x: 20, y: 22.5))
            c.setStrokeColor(bodyColor); c.setLineWidth(2); c.setLineCap(.round)
            c.addPath(closed); c.strokePath()

        case .keepAwake:
            drawScreenFrame(c, screen: screen, color: bodyColor)
            // 屏幕里一只极简咖啡杯轮廓 + 蒸汽点
            c.fill(CGRect(x: 14, y: 16, width: 10, height: 7))
            c.setStrokeColor(bodyColor); c.setLineWidth(2); c.setLineCap(.round)
            c.stroke(CGRect(x: 24, y: 17.5, width: 3, height: 4))
            c.fill(CGRect(x: 16, y: 12, width: 2, height: 2.5))
            c.fill(CGRect(x: 20, y: 11.5, width: 2, height: 3))

        case .suspected:
            drawScreenFrame(c, screen: screen, color: bodyColor)
            drawEye(c, color: NSColor.systemOrange.cgColor, slash: false)

        case .shielding:
            drawScreenFrame(c, screen: screen, color: bodyColor)
            drawEye(c, color: NSColor.systemRed.cgColor, slash: true)
        }
    }

    private static func drawScreenFrame(_ c: CGContext, screen: CGRect, color: CGColor) {
        c.setFillColor(color)
        c.addPath(rr(screen, 4))
        c.addPath(rr(screen.insetBy(dx: 2, dy: 2), 2))
        c.fillPath(using: .evenOdd)
    }

    private static func drawEye(_ c: CGContext, color: CGColor, slash: Bool) {
        let eye = CGMutablePath()
        eye.move(to: CGPoint(x: 12.5, y: 18))
        eye.addQuadCurve(to: CGPoint(x: 27.5, y: 18), control: CGPoint(x: 20, y: 11.5))
        eye.addQuadCurve(to: CGPoint(x: 12.5, y: 18), control: CGPoint(x: 20, y: 24.5))
        c.setStrokeColor(color)
        c.setLineWidth(1.9)
        c.setLineJoin(.round)
        c.addPath(eye)
        c.strokePath()

        c.setFillColor(color)
        c.fillEllipse(in: CGRect(x: 17.5, y: 15.5, width: 5, height: 5))

        if slash {
            c.setStrokeColor(color)
            c.setLineWidth(2.2)
            c.setLineCap(.round)
            c.move(to: CGPoint(x: 13.5, y: 23.5))
            c.addLine(to: CGPoint(x: 26.5, y: 12.5))
            c.strokePath()
        }
    }
}
