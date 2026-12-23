// PowerGuard.swift —— 离开模式下防休眠、压低亮度
//
// [INPUT]: 依赖 IOKit.pwr_mgt、DisplayServices 私有 API、ExternalDisplayDDC、Preferences
// [OUTPUT]: 导出 AwaySettings、PowerGuard（engage / release / dimmedDisplayIDs）
// [POS]: OverlayController 进离开模式时 engage、撤遮罩时 release；不管遮罩画什么
// [PROTOCOL]: Update this header on change, then check CLAUDE.md
//
// 只在离开模式生效。真实锁屏时遮罩会一直盖着，那时防休眠会让锁屏过夜的 Mac 永远不睡。
//
// 两个用户设置（菜单「设置」，存 UserDefaults）：
//   awayKeepDisplayOn  屏幕常亮（默认开）。关掉则只防系统休眠、允许熄屏；
//                      熄屏后如果系统设置了「立即要求密码」，会话会被锁上
//   awayDimBrightness  亮度调到最低（默认关）。内置屏走 DisplayServices 私有 API
//                      （实测外接屏返回 1000，不支持）。外接屏两层：DDC/CI 把硬件亮度降到 0
//                      （ExternalDisplayDDC，屏不支持就跳过），再把 gamma 压到 0 全黑——实测 ARZOPA 硬件 0 还看得见，
//                      BetterDisplay 的「组合亮度」也是这么再压暗的。撤遮罩时都恢复。
//                      进程退出 / 崩溃时系统自动还原 gamma；DDC 亮度和内置屏亮度在 kill -9 时来不及恢复，需手动调回。
//                      还原 gamma 用 CGDisplayRestoreColorSyncSettings，会连 BetterDisplay 等别的程序设的 gamma 一起还原
// 图案选了「告示牌」时这两项不起作用：屏幕一直亮着、不调暗，不然告示没人看得见。
//
// 内置屏亮度不在主线程读写：DisplayServices 是同步 XPC，要等 corebrightnessd 回话。
// 2026-12-21 合盖再开盖后 corebrightnessd 不回话，engage() 卡住主线程，遮罩撤不下来，只能 kill。
// 现在交给 InternalBrightness actor，排在 brightnessChain 上：主线程不等，恢复一定排在调暗之后。
// 代价：内置屏调暗是异步的，建遮罩时还不知道调没调成，内置屏不进 dimmedDisplayIDs，图案靠空闲降帧停下。

import AppKit
import IOKit.pwr_mgt

enum AwaySettings {
    /// 告示牌要给路过的人看，屏幕得一直亮着
    private static var showsSign: Bool { Prefs.curtainArt == .sign }
    static var keepDisplayOn: Bool { showsSign || (UserDefaults.standard.object(forKey: PrefKey.awayKeepDisplayOn) as? Bool ?? true) }
    static var dimBrightness: Bool { !showsSign && UserDefaults.standard.bool(forKey: PrefKey.awayDimBrightness) }
}

@MainActor
final class PowerGuard {
    private var engaged = false
    private var assertion: IOPMAssertionID = 0
    /// 压黑 gamma 的外接屏：遮罩上的图案在这些屏上不动（看不见，不白画）
    private(set) var dimmedDisplayIDs: Set<CGDirectDisplayID> = []
    /// 外接屏的 DDC 调光（硬件亮度）。外接屏全黑靠 gamma，压了 gamma 的屏才进 dimmedDisplayIDs
    private let externalDDC = ExternalDisplayDDC()
    private let internalBrightness = InternalBrightness()
    /// 内置屏调暗 / 恢复排成一条链，和 ddcChain 分开：一条卡住不拖另一条
    private var brightnessChain: Task<Void, Never>?
    /// 调暗 / 恢复排成一条链：撤得快时恢复也一定排在调暗之后
    private var ddcChain: Task<Void, Never>?
    /// 压过外接屏的 gamma，撤遮罩时要还原
    private var gammaBlackened = false

    func engage() {
        guard !engaged else { return }
        engaged = true

        let type = AwaySettings.keepDisplayOn ? kIOPMAssertionTypePreventUserIdleDisplaySleep
                                              : kIOPMAssertionTypePreventUserIdleSystemSleep
        let r = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                            "LockCurtain 离开模式" as CFString, &assertion)
        if r != kIOReturnSuccess { assertion = 0 }
        NSLog("PowerGuard: %@ -> %d", type, r)

        if AwaySettings.dimBrightness { dim(); dimExternal() }
    }

    func release() {
        guard engaged else { return }
        engaged = false
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
        restoreBrightness()
    }

    // MARK: - 亮度
    private func dim() {
        let screens = NSScreen.screens.map(\.displayID)
        let brightness = internalBrightness
        brightnessChain = Task { [previous = brightnessChain] in
            await previous?.value
            await brightness.dim(screens)
        }
    }

    /// DisplayServices 管不了的外接屏交给 DDC
    private func dimExternal() {
        let external = NSScreen.screens.map(\.displayID)
            .filter { CGDisplayIsBuiltin($0) == 0 }
        guard !external.isEmpty else { return }
        for id in external {
            let r = CGSetDisplayTransferByFormula(id, 0, 0, 1, 0, 0, 1, 0, 0, 1)
            if r == .success { dimmedDisplayIDs.insert(id); gammaBlackened = true }
            NSLog("PowerGuard: display %u gamma -> black, err=%d", id, r.rawValue)
        }
        let ddc = externalDDC
        ddcChain = Task { [previous = ddcChain] in
            await previous?.value
            await ddc.dim(external)
        }
    }

    private func restoreExternal() {
        if gammaBlackened {
            CGDisplayRestoreColorSyncSettings()
            gammaBlackened = false
            NSLog("PowerGuard: gamma restored")
        }
        let ddc = externalDDC
        ddcChain = Task { [previous = ddcChain] in
            await previous?.value
            await ddc.restore()
        }
    }

    private func restoreBrightness() {
        restoreExternal()
        dimmedDisplayIDs.removeAll()
        let brightness = internalBrightness
        brightnessChain = Task { [previous = brightnessChain] in
            await previous?.value
            await brightness.restore()
        }
    }
}

/// 内置屏亮度（DisplayServices 私有 API）。调用会阻塞到 corebrightnessd 回话，所以不能在主线程上调。
/// corebrightnessd 不回话时卡住的是 actor 占用的那一个线程，链上后面的任务挂起等待，不再占线程。
private actor InternalBrightness {
    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private var saved: [CGDirectDisplayID: Float] = [:]

    private static func symbol<T>(_ name: String, as: T.Type) -> T? {
        guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW),
              let s = dlsym(h, name) else { return nil }
        return unsafeBitCast(s, to: T.self)
    }

    /// 读不到亮度的屏（外接屏返回 1000）跳过。已经记过的屏不重复记（两次 dim 之间没 restore 时不把 0 当原值）
    func dim(_ displays: [CGDirectDisplayID]) {
        guard let get = Self.symbol("DisplayServicesGetBrightness", as: GetFn.self),
              let set = Self.symbol("DisplayServicesSetBrightness", as: SetFn.self) else {
            NSLog("PowerGuard: DisplayServices 不可用，跳过调暗")
            return
        }
        for id in displays where saved[id] == nil {
            var b: Float = 0
            guard get(id, &b) == 0 else { continue }
            saved[id] = b
            NSLog("PowerGuard: display %u brightness %.2f -> 0, set=%d", id, b, set(id, 0))
        }
    }

    func restore() {
        defer { saved.removeAll() }
        guard !saved.isEmpty,
              let set = Self.symbol("DisplayServicesSetBrightness", as: SetFn.self) else { return }
        for (id, b) in saved {
            NSLog("PowerGuard: display %u brightness -> %.2f, set=%d", id, b, set(id, b))
        }
    }
}
