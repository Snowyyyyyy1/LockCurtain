// CurtainArt.swift —— 遮罩中间的图案，设置窗口里可以换
//
// [INPUT]: 依赖 SwiftUI、OpenDirectory（账户头像）、Preferences（PrefKey、Prefs 默认文字）、MechEye 与 ArtPresets 的画法
// [OUTPUT]: 导出 CurtainArt、CurtainArtView、SignView、ArtLayers、CurtainImage
// [POS]: 图案的列表和视图；OverlayController 贴在遮罩上，SettingsWindow 用它画小样和缩略图
// [PROTOCOL]: Update this header on change, then check CLAUDE.md
//
// 动画图案都是「时间 t → 一帧」的纯函数，用 TimelineView + Canvas 实时画；
// 同一个 t 永远画出同一帧，Tools/EyePreview.swift 靠这一点离线出预览。
// 两只眼还会盯光标，多一个参数 MechEye.Stare，记着光标什么时候动过、眼球最近一跳的起止点。
// 视觉防偷窥的摄像头开着时，光标没在动就盯镜头前离得最近的人（FaceGaze）。
// 不动的层（外壳、表盘、墙板、锁身、纸）带每帧都要算的阴影和模糊：ArtLayerCache 按尺寸画成位图，
// 每帧贴图、只画动的部分。不传缓存层时（Tools/EyePreview）照旧逐层现画，结果一样。
// 遮罩上的图案在这块屏被调到 0 亮度时整个停住；遮罩上（看效果除外）光标 30 秒没动降到每秒 8 帧、2 分钟停帧，一动马上回到 30 帧。
// 「告示牌」不是中间的一块图案，而是铺满整屏的大字（SignView），遮罩和小样都直接用 SignView，不按 size / offsetY 摆。
// 新加一种图案：在 CurtainArt 里加一个 case，补上 title / size / offsetY / layeredDraw（有不动的层再补 staticBack / staticFront）。

import AppKit
import Combine
import OpenDirectory
import SwiftUI

enum CurtainArt: String, CaseIterable, Identifiable {
    case mechEye, demonEye, talisman, clock, vault, padlock, custom, sign, none

    var id: Self { self }

    var title: String {
        switch self {
        case .mechEye: "机械眼"
        case .demonEye: "魔瞳"
        case .talisman: "镇宅符"
        case .clock: "机械表"
        case .vault: "保险库"
        case .padlock: "挂锁"
        case .custom: "自定义图片"
        case .sign: "告示牌"
        case .none: "不显示"
        }
    }

    /// 在遮罩上的边长（pt）
    var size: CGFloat {
        switch self {
        case .mechEye, .demonEye, .talisman, .clock, .vault, .padlock: 160
        case .sign: 160     // 只有缩略图用；遮罩上铺满整屏
        case .custom: 140
        case .none: 0
        }
    }

    /// 中心相对屏幕中心的竖直偏移（负数在上方），和下面的文案留出间距
    var offsetY: CGFloat {
        switch self {
        case .custom: -78
        default: -88
        }
    }

    /// 动画图案的画法，所有层现画；静态图案为 nil。最后一个参数是盯光标的状态，只有两只眼用
    var draw: ((inout GraphicsContext, CGSize, Double, MechEye.Stare?) -> Void)? {
        layeredDraw.map { f in { g, s, t, stare in f(&g, s, t, stare, .none) } }
    }

    /// 同上，不动的层有缓存的位图就贴图（ArtLayers.none = 全部现画）
    var layeredDraw: ((inout GraphicsContext, CGSize, Double, MechEye.Stare?, ArtLayers) -> Void)? {
        switch self {
        case .mechEye: { g, s, t, stare, l in MechEye.draw(&g, size: s, t: t, stare: stare, layers: l) }
        case .demonEye: { g, s, t, stare, _ in DemonEye.draw(&g, size: s, t: t, stare: stare) }
        case .clock: { g, s, t, _, l in ClockArt.draw(&g, size: s, t: t, layers: l) }
        case .talisman: { g, s, t, _, l in TalismanArt.draw(&g, size: s, t: t, layers: l) }
        case .vault: { g, s, t, _, l in VaultArt.draw(&g, size: s, t: t, layers: l) }
        case .padlock: { g, s, t, _, l in PadlockArt.draw(&g, size: s, t: t, layers: l) }
        case .custom, .sign, .none: nil
        }
    }

    /// 不动的后层（图案坐标系里画），ArtLayerCache 画成位图；nil = 没有
    var staticBack: ((inout GraphicsContext) -> Void)? {
        switch self {
        case .mechEye: MechEye.drawBack
        case .clock: ClockArt.drawBack
        case .vault: VaultArt.drawBack
        case .padlock: PadlockArt.drawBodyLayer
        case .talisman: TalismanArt.drawPaper
        case .demonEye, .custom, .sign, .none: nil
        }
    }

    /// 缓存的层贴在一直在动的坐标系里（纸在摆），贴图时要重新取样：位图按两倍像素画、高质量插值，纸纤维不发糊。
    /// 锁身只在验锁那一下震，平时落在像素格上，按不动的处理
    var staticLayersMove: Bool { self == .talisman }

    /// 不动的前层（压在动的部分上面）
    var staticFront: ((inout GraphicsContext) -> Void)? {
        switch self {
        case .mechEye: MechEye.drawGlass
        case .clock: ClockArt.drawCrystal
        default: nil
        }
    }

    /// 会不会转过去盯着光标
    var stares: Bool { self == .mechEye || self == .demonEye }

    /// 停在一帧时画哪一刻：镇宅符停在写完、余光还在的时候，魔瞳避开眨眼，不然可能停在一张白纸或一只闭着的眼上
    func stillTime(_ t: Double) -> Double {
        switch self {
        case .talisman: t - t.truncatingRemainder(dividingBy: TalismanArt.cycle) + TalismanArt.still
        case .demonEye: DemonEye.pose(t).open < 0.95 ? t - 0.5 : t
        default: t
        }
    }
}

/// 图案里不动的层画好的位图。rect 是位图在图案坐标系（MechEye.unitSpace）里的位置：
/// 比画布四周各多 pad 点，阴影、锁的震动、纸的摆动都不会被裁掉
struct ArtLayers {
    var back: Image?
    var front: Image?
    var rect: CGRect = .zero

    static let none = ArtLayers()
    static let pad: CGFloat = 16

    /// 画布 size（点）的位图范围，换到图案坐标系里。没有额外变换时正好落在像素格上，贴图不糊
    static func unitRect(for size: CGSize) -> CGRect {
        let s = min(size.width, size.height) / 240
        return CGRect(x: (-pad - size.width / 2) / s, y: (-pad - size.height / 2) / s,
                      width: (size.width + 2 * pad) / s, height: (size.height + 2 * pad) / s)
    }

    func back(_ g: inout GraphicsContext, orDraw draw: (inout GraphicsContext) -> Void) {
        if let back { g.draw(back, in: rect) } else { draw(&g) }
    }

    func front(_ g: inout GraphicsContext, orDraw draw: (inout GraphicsContext) -> Void) {
        if let front { g.draw(front, in: rect) } else { draw(&g) }
    }
}

/// 按（图案, 画布尺寸, 屏幕倍率）把不动的层画一次，之后一直用。一张 192pt 见方的 2 倍图约 0.6 MB
@MainActor
enum ArtLayerCache {
    private struct Key: Hashable {
        let art: CurtainArt
        let width: Double
        let height: Double
        let scale: Double
    }

    private static var cache: [Key: ArtLayers] = [:]

    static func layers(_ art: CurtainArt, size: CGSize, scale: CGFloat) -> ArtLayers {
        guard size.width > 0, size.height > 0, art.staticBack != nil || art.staticFront != nil else { return .none }
        let key = Key(art: art, width: size.width, height: size.height, scale: scale)
        if let hit = cache[key] { return hit }
        let moves = art.staticLayersMove
        let layers = ArtLayers(back: art.staticBack.flatMap { render($0, size: size, scale: scale, moves: moves) },
                               front: art.staticFront.flatMap { render($0, size: size, scale: scale, moves: moves) },
                               rect: ArtLayers.unitRect(for: size))
        cache[key] = layers
        return layers
    }

    /// moves：贴图会重新取样，按两倍像素画、高质量插值；不动的层按屏幕像素画、默认插值，1:1 贴上和现画一样
    private static func render(_ draw: @escaping (inout GraphicsContext) -> Void, size: CGSize, scale: CGFloat,
                               moves: Bool) -> Image? {
        let pad = ArtLayers.pad
        let canvas = Canvas { g, _ in
            g.translateBy(x: pad, y: pad)
            MechEye.unitSpace(&g, size)
            draw(&g)
        }
        .frame(width: size.width + 2 * pad, height: size.height + 2 * pad)
        let renderer = ImageRenderer(content: canvas)
        renderer.scale = moves ? 2 * scale : scale
        guard let cg = renderer.cgImage else { return nil }
        let image = Image(decorative: cg, scale: renderer.scale)
        return moves ? image.interpolation(.high) : image
    }
}

/// 遮罩上（看效果除外）光标静止分档：30 秒降到 8 帧，2 分钟彻底停帧（0 FPS），光标一动由 CurtainActivity 即时唤醒
private enum IdleThrottle {
    static let after: TimeInterval = 30
    static let sleepAfter: TimeInterval = 120
    static let activeFPS = 30.0
    static let idleFPS = 8.0
}

/// 遮罩共享的活跃信号：CurtainInputFilter 收到真人鼠标移动时唤醒已停帧的图案，无需轮询定时器
@MainActor
final class CurtainActivity: ObservableObject {
    @Published private(set) var wakeToken: UInt64 = 0

    func wake() {
        wakeToken &+= 1
    }
}

/// 镜头前离得最近的那个人，换算成屏幕上的一点，给机械眼、魔瞳盯人用。
/// 视觉防偷窥的摄像头开着时，AppDelegate 每处理一帧更新一次（2.5–9 帧/秒）；这里不开摄像头，
/// 摄像头没开就一直是 nil，眼睛照旧只跟光标。只在主线程读写
final class FaceGaze {
    static let shared = FaceGaze()
    /// 这么久没新帧就当没人：摄像头最慢 0.4 秒一帧，停了（锁屏、睡眠、关防偷窥）也就不再更新
    static let stale = 1.2

    private var point: CGPoint?
    private var at = -Double.infinity

    /// faces 是摄像头原始画面里的人脸框（Vision 归一化坐标，原点左下，没镜像）。返回镜头前有没有人
    @discardableResult
    func update(faces: [CGRect], t: Double = Date.timeIntervalSinceReferenceDate) -> Bool {
        at = t
        // 脸框最大 = 离得最近
        guard let face = faces.max(by: { $0.width * $0.height < $1.width * $1.height }),
              let f = Self.cameraScreen?.frame else { point = nil; return false }
        // 摄像头在这块屏上沿正中；画面没镜像，人在画面左边其实站在屏幕右边
        point = CGPoint(x: f.minX + (1 - face.midX) * f.width, y: f.minY + face.midY * f.height)
        return true
    }

    func current(_ t: Double) -> CGPoint? { t - at < Self.stale ? point : nil }

    /// 摄像头所在的屏：内建屏；合盖接外接屏时没有内建屏，用主屏
    private static var cameraScreen: NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
        } ?? NSScreen.main
    }
}

/// 光标最后一次动的时刻。在 Canvas 里每帧更新，引用类型，改它不触发重画
private final class CursorIdle {
    private var cursor: CGPoint?
    private(set) var lastMove = Date.timeIntervalSinceReferenceDate

    /// 返回光标这一帧动没动
    func feed(_ t: Double, cursor c: CGPoint) -> Bool {
        defer { cursor = c }
        guard let last = cursor, hypot(c.x - last.x, c.y - last.y) > 0.5 else { return false }
        lastMove = t
        return true
    }

    func markActive(at t: Double = Date.timeIntervalSinceReferenceDate) {
        lastMove = t
        cursor = NSEvent.mouseLocation
    }
}

struct CurtainArtView: View {
    let art: CurtainArt
    /// 设置窗口里没选中的缩略图停在一帧，省得几个一起跑
    var animated = true
    /// 图案中心的屏幕坐标（原点在左下）。遮罩上给出，眼睛就会盯着光标；设置窗口里不给
    var center: CGPoint?
    /// 这块屏被离开模式调到 0 亮度：看不见，停在一帧
    var dimmed = false
    /// 遮罩上（离开模式、锁屏模式，看效果除外）：光标 30 秒没动降到每秒 8 帧，2 分钟停到 0 帧。
    /// 锁屏模式真人一动遮罩就撤，用不着唤醒；以前只在离开模式降帧，锁屏挂一夜也一直 30 帧
    var idleThrottle = false
    /// 真人鼠标移动、镜头前有人时由 OverlayController 唤醒已停帧的图案
    var activity: CurtainActivity? = nil
    @State private var stare = MechEye.Stare()
    @State private var idle = CursorIdle()
    @State private var slow = false
    @State private var sleeping = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Group {
            if let draw = art.layeredDraw {
                // 30 帧够看出动作；遮罩可能挂几个小时，没人看时降帧并停帧。系统开了「减弱动态效果」就停在一帧
                let paused = !animated || reduceMotion || dimmed || sleeping
                let fps = slow ? IdleThrottle.idleFPS : IdleThrottle.activeFPS
                TimelineView(.animation(minimumInterval: 1 / fps, paused: paused)) { tl in
                    let t = tl.date.timeIntervalSinceReferenceDate
                    Canvas { g, size in
                        let layers = ArtLayerCache.layers(art, size: size, scale: displayScale)
                        // 遮罩吞掉鼠标移动，但光标照样动（系统画的），每帧读一次光标位置就够，不用新权限
                        let cursor = NSEvent.mouseLocation
                        if !paused, art.stares, let center {
                            stare.feed(t, cursor: cursor, face: FaceGaze.shared.current(t), eye: center)
                        }
                        if !paused, idleThrottle { throttle(t, cursor: cursor) }
                        draw(&g, size, paused ? art.stillTime(t) : t, paused ? nil : stare, layers)
                    }
                }
            } else if art == .custom {
                CustomImageArt()
            } else if art == .sign {
                SignView(ink: .white)
            }
        }
        .onReceive(activity?.$wakeToken.dropFirst().eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { _ in
            guard idleThrottle else { return }
            idle.markActive()
            if sleeping { sleeping = false }
            if slow { slow = false }
        }
    }

    /// 画的时候不能改 @State，换帧率或停帧放到下一轮主线程；提交前复核唤醒序号，防止与鼠标唤醒竞态
    private func throttle(_ t: Double, cursor: CGPoint) {
        let moved = idle.feed(t, cursor: cursor)
        let elapsed = moved ? 0 : t - idle.lastMove
        let wantSleep = activity != nil && elapsed > IdleThrottle.sleepAfter
        let wantSlow = !wantSleep && elapsed > IdleThrottle.after
        guard wantSleep != sleeping || wantSlow != slow else { return }
        let token = activity?.wakeToken ?? 0
        DispatchQueue.main.async {
            guard (activity?.wakeToken ?? 0) == token else { return }
            let nowElapsed = Date.timeIntervalSinceReferenceDate - idle.lastMove
            let stillSleep = activity != nil && nowElapsed > IdleThrottle.sleepAfter
            let stillSlow = !stillSleep && nowElapsed > IdleThrottle.after
            sleeping = stillSleep
            slow = stillSlow
        }
    }
}

/// 告示牌：几行大字铺满给它的地方，远处也看得清。第一行最大，其余行小一截；
/// 每行原样显示、不换行，字号由最宽的一行和总高度决定，所以一行越短字越大。静态的，不耗电
struct SignView: View {
    let ink: Color
    @AppStorage(PrefKey.curtainSign) private var text = Prefs.defaultCurtainSign

    /// 除第一行外，字号是第一行的几倍
    private static let restRatio: CGFloat = 0.42
    /// 行与行之间空第一行字号的几倍
    private static let gapRatio: CGFloat = 0.1
    /// 字最多占宽、高的多少；上下留的空放「正在锁屏…」那行状态
    private static let maxWidth: CGFloat = 0.84, maxHeight: CGFloat = 0.7

    var body: some View {
        GeometryReader { geo in
            // 首尾的空行去掉，中间的空行留着当间隔
            let lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
            let size = Self.fontSize(lines, in: geo.size)
            VStack(spacing: size * Self.gapRatio) {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                    Text(line.isEmpty ? " " : line)
                        .font(Font(Self.font(i, size)))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(ink)
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private static func font(_ line: Int, _ size: CGFloat) -> NSFont {
        line == 0 ? .systemFont(ofSize: size, weight: .bold) : .systemFont(ofSize: size * restRatio, weight: .medium)
    }

    /// 第一行的字号：按 100pt 量一遍，再等比放大到刚好放得下
    private static func fontSize(_ lines: [String], in box: CGSize) -> CGFloat {
        let probe: CGFloat = 100
        let sizes = lines.enumerated().map { i, line in
            NSAttributedString(string: line.isEmpty ? " " : line, attributes: [.font: font(i, probe)]).size()
        }
        let width = sizes.map(\.width).max() ?? 0
        let height = sizes.map(\.height).reduce(0, +) + probe * gapRatio * CGFloat(lines.count - 1)
        guard width > 0, height > 0 else { return probe }
        return probe * min(box.width * maxWidth / width, box.height * maxHeight / height)
    }
}

/// 自定义图片：用户选的图，没选就用账户头像。裁成圆形时像系统锁屏的头像，带一圈白边；不裁就按原比例放进方框
private struct CustomImageArt: View {
    @AppStorage(PrefKey.curtainImage) private var data: Data?
    @AppStorage(PrefKey.curtainImageRound) private var round = true

    var body: some View {
        if let img = data.flatMap(NSImage.init(data:)) ?? CurtainImage.accountPicture {
            if round {
                Image(nsImage: img).resizable().scaledToFill()
                    .frame(width: 120, height: 120)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2))
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 5)
            } else {
                Image(nsImage: img).resizable().scaledToFit()
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 5)
            }
        }
    }
}

enum CurtainImage {
    /// 最长边缩到这个像素数再存；遮罩上最大 140pt，Retina 下 280px 就够，留一点余量
    static let maxPixels = 512.0

    /// 账户头像（系统设置里给这个用户设的那张），读不到就用通用的账户图标。
    /// 每次建遮罩时重读，用户在系统设置里换了头像不用重启
    static var accountPicture: NSImage? {
        if let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeLocalNodes)),
           let rec = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: [kODAttributeTypeJPEGPhoto]),
           let jpeg = (try? rec.values(forAttribute: kODAttributeTypeJPEGPhoto))?.first as? Data,
           let small = encode(jpeg).flatMap(NSImage.init(data:)) {
            return small
        }
        return NSImage(named: NSImage.userAccountsName)
    }

    /// 读一张图，缩到 maxPixels 以内，带透明的存 PNG、不带的存 JPEG；读不了返回 nil
    static func encode(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,     // 按 EXIF 方向转正
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
              ] as CFDictionary)
        else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let alpha = props?[kCGImagePropertyHasAlpha] as? Bool ?? true
        let rep = NSBitmapImageRep(cgImage: cg)
        return rep.representation(using: alpha ? .png : .jpeg, properties: alpha ? [:] : [.compressionFactor: 0.9])
    }
}
