// WallpaperCapture.swift
// 抓取每块屏幕当前的壁纸，供遮罩层做背景。
//
// 思路：macOS 的壁纸由系统进程用一个独立窗口绘制。直接截整屏会带上
// 所有前台窗口，所以这里只抓那个壁纸窗口本身，得到一张干净的原图。
//
// 三个要点：
//   1. 用 SCContentFilter(desktopIndependentWindow:) 只框住壁纸窗口
//   2. 坐标必须用 SCDisplay.frame 和 SCWindow.frame 比较，两者都是
//      CoreGraphics 坐标；NSScreen.frame 是 AppKit 坐标，副屏会差一个
//      主屏高度，永远匹配不上
//   3. 全程 async/await，绝不在主线程上阻塞等截图结果

import AppKit
import ScreenCaptureKit

actor WallpaperStore {
    static let shared = WallpaperStore()
    private var cache: [CGDirectDisplayID: CGImage] = [:]
    private var inflight: [CGDirectDisplayID: Task<CGImage?, Never>] = [:]

    func cached(_ id: CGDirectDisplayID) -> CGImage? { cache[id] }
    func store(_ id: CGDirectDisplayID, _ img: CGImage) { cache[id] = img }
    func invalidate() { cache.removeAll(); inflight.removeAll() }
    /// 拔掉的屏不再留着它的壁纸（一张 5K 约 59 MB）
    func retain(only ids: Set<CGDirectDisplayID>) { cache = cache.filter { ids.contains($0.key) } }

    /// 每次都重新抓（壁纸可能已更换），不重复并发；
    /// storeInCache=false 时（模糊壁纸按 1/4 分辨率直抓）不覆盖全分辨率缓存
    func image(for id: CGDirectDisplayID, content: SCShareableContent?, scale: CGFloat,
               storeInCache: Bool = true) async -> CGImage? {
        if storeInCache, let t = inflight[id] { return await t.value ?? cache[id] }

        let task = Task<CGImage?, Never> { [weak self] in
            do {
                let c: SCShareableContent
                if let content { c = content }
                else { c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
                let img = try await WallpaperCapture.shoot(content: c, displayID: id, scale: scale)
                if storeInCache { await self?.store(id, img) }
                return img
            } catch {
                NSLog("wallpaper fail display=%u: %@", id, String(describing: error))
                return nil
            }
        }
        if storeInCache { inflight[id] = task }
        let img = await task.value
        if storeInCache { inflight[id] = nil }
        return img ?? (storeInCache ? cache[id] : nil)
    }
}

enum WallpaperCapture {
    /// 核心：SCDisplay.frame ↔ SCWindow.frame（都是 CG 坐标）
    static func shoot(content: SCShareableContent,
                      displayID: CGDirectDisplayID,
                      scale: CGFloat) async throws -> CGImage {
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "LockCurtain", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no SCDisplay \(displayID)"])
        }

        let wmBundles: Set<String> = ["com.apple.dock", "com.apple.WindowManager"]
        let hit = content.windows.first { w in
            guard let bid = w.owningApplication?.bundleIdentifier, wmBundles.contains(bid) else { return false }
            guard (w.title ?? "").hasPrefix("Wallpaper") else { return false }
            return w.frame.equalTo(display.frame)          // CG ↔ CG
        }
        guard let wp = hit else {
            throw NSError(domain: "LockCurtain", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                            "no wallpaper window for display \(displayID) frame=\(display.frame)"])
        }

        let filter = SCContentFilter(desktopIndependentWindow: wp)

        let cfg = SCStreamConfiguration()
        cfg.showsCursor = false
        cfg.pixelFormat = 1111970369
        cfg.width = max(1, Int((display.frame.width * scale).rounded()))
        cfg.height = max(1, Int((display.frame.height * scale).rounded()))
        cfg.scalesToFit = true

        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    /// 重新抓一块屏的壁纸，只刷新内存里的图（设置页「抓取当前壁纸」用）。
    /// 不写任何文件：截到的画面只在这台机器的内存里，落盘的东西一样都不留。
    @discardableResult
    static func refreshOne(screen: NSScreen) async -> Bool {
        guard let img = await WallpaperStore.shared.image(for: screen.displayID, content: nil,
                                                          scale: screen.backingScaleFactor) else { return false }
        NSLog("refresh display=%u %dx%d", screen.displayID, img.width, img.height)
        return true
    }

    /// 设置页缩略图用：有缓存用缓存，没有就按 1 倍抓一张。不写进缓存，缓存留给遮罩用全分辨率的
    static func preview(displayID: CGDirectDisplayID) async -> CGImage? {
        if let img = await WallpaperStore.shared.cached(displayID) { return img }
        guard let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        return try? await shoot(content: c, displayID: displayID, scale: 1)
    }

    /// 异步抓所有屏幕（窗口列表只取一次，几块屏一起抓），返回 [displayID: CGImage]。
    /// scaleMultiplier=0.25 用于模糊壁纸，直接按 1/4 分辨率抓取，减少 16 倍像素传输与 IOSurface 占用
    @MainActor
    static func prewarm(screens: [NSScreen], scaleMultiplier: CGFloat = 1,
                        storeInCache: Bool = true) async -> [CGDirectDisplayID: CGImage] {
        var out: [CGDirectDisplayID: CGImage] = [:]
        let targets = screens.map { ($0.displayID, $0.backingScaleFactor * scaleMultiplier) }
        if storeInCache { await WallpaperStore.shared.retain(only: Set(targets.map(\.0))) }
        guard !targets.isEmpty else { return out }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            NSLog("prewarm: SCShareableContent failed %@", String(describing: error))
            return out
        }

        await withTaskGroup(of: (CGDirectDisplayID, CGImage?).self) { group in
            for (id, scale) in targets {
                group.addTask { (id, await WallpaperStore.shared.image(for: id, content: content, scale: scale, storeInCache: storeInCache)) }
            }
            for await (id, img) in group {
                guard let img else { continue }
                out[id] = img
                NSLog("prewarm ok display=%u %dx%d", id, img.width, img.height)
            }
        }
        return out
    }

    /// 调试：三套坐标 + 匹配结果
    static func diagnose() async -> String {
        var s = ""
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            s += "SCDisplays:\n"
            for d in content.displays { s += "  id=\(d.displayID) frame=\(d.frame)\n" }
            s += "NSScreens:\n"
            for sc in NSScreen.screens { s += "  id=\(sc.displayID) frame=\(sc.frame)\n" }
            s += "Wallpaper windows:\n"
            for w in content.windows where (w.title ?? "").hasPrefix("Wallpaper") {
                s += "  winID=\(w.windowID) frame=\(w.frame)\n"
            }
            s += "匹配（SCDisplay ↔ SCWindow）:\n"
            for sc in NSScreen.screens {
                guard let d = content.displays.first(where: { $0.displayID == sc.displayID }) else {
                    s += "  id=\(sc.displayID) 无 SCDisplay\n"; continue
                }
                let m = content.windows.first { (($0.title ?? "").hasPrefix("Wallpaper")) && $0.frame.equalTo(d.frame) }
                s += "  id=\(sc.displayID) display=\(d.frame) -> \(m.map { "winID=\($0.windowID)" } ?? "无")\n"
            }
        } catch { s += "ERR \(error)" }
        return s
    }

    static func invalidate() async { await WallpaperStore.shared.invalidate() }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }
}
