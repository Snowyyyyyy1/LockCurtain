// PowerGuard.swift —— 离开模式下防休眠、压低亮度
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

import AppKit
import IOKit.pwr_mgt

enum AwaySettings {
    static var keepDisplayOn: Bool { UserDefaults.standard.object(forKey: PrefKey.awayKeepDisplayOn) as? Bool ?? true }
    static var dimBrightness: Bool { UserDefaults.standard.bool(forKey: PrefKey.awayDimBrightness) }
}

@MainActor
final class PowerGuard {
    private var engaged = false
    private var assertion: IOPMAssertionID = 0
    private var savedBrightness: [CGDirectDisplayID: Float] = [:]
    /// 调到 0 亮度的屏：遮罩上的图案在这些屏上不动（看不见，不白画）
    private(set) var dimmedDisplayIDs: Set<CGDirectDisplayID> = []
    /// 外接屏的 DDC 调光（硬件亮度）。外接屏全黑靠 gamma，压了 gamma 的屏才进 dimmedDisplayIDs
    private let externalDDC = ExternalDisplayDDC()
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
    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static func symbol<T>(_ name: String, as: T.Type) -> T? {
        guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW),
              let s = dlsym(h, name) else { return nil }
        return unsafeBitCast(s, to: T.self)
    }

    private func dim() {
        guard let get = Self.symbol("DisplayServicesGetBrightness", as: GetFn.self),
              let set = Self.symbol("DisplayServicesSetBrightness", as: SetFn.self) else {
            NSLog("PowerGuard: DisplayServices 不可用，跳过调暗")
            return
        }
        for id in NSScreen.screens.map(\.displayID) {
            var b: Float = 0
            guard get(id, &b) == 0 else { continue }
            savedBrightness[id] = b
            let r = set(id, 0)
            if r == 0 { dimmedDisplayIDs.insert(id) }
            NSLog("PowerGuard: display %u brightness %.2f -> 0, set=%d", id, b, r)
        }
    }

    /// DisplayServices 管不了的外接屏交给 DDC
    private func dimExternal() {
        let external = NSScreen.screens.map(\.displayID)
            .filter { savedBrightness[$0] == nil && CGDisplayIsBuiltin($0) == 0 }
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
        defer { savedBrightness.removeAll(); dimmedDisplayIDs.removeAll() }
        guard !savedBrightness.isEmpty,
              let set = Self.symbol("DisplayServicesSetBrightness", as: SetFn.self) else { return }
        for (id, b) in savedBrightness {
            NSLog("PowerGuard: display %u brightness -> %.2f, set=%d", id, b, set(id, b))
        }
    }
}
