// RuleEngine.swift —— 规则的存储、系统状态采集、定时检查
//
// 规则存在 ~/Library/Application Support/LockCurtain/rules.json，设置窗口改动后立即保存。
// 每 5 秒采集一次系统状态，交给 RuleTrigger 做边沿检测，命中就进入离开模式。

import AppKit
import Darwin
import IOKit.ps
import Combine

@MainActor
final class RuleStore: ObservableObject {
    @Published var rules: [CurtainRule] = [] {
        didSet { if rules != oldValue { save() } }
    }

    private static var url: URL { AppPaths.file("rules.json") }

    init() {
        guard let d = try? Data(contentsOf: Self.url) else { return }
        do { rules = try JSONDecoder().decode([CurtainRule].self, from: d) }
        catch { NSLog("rules.json 解析失败，按无规则处理: %@", "\(error)") }
    }

    private func save() {
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(rules).write(to: Self.url, options: .atomic)
        } catch { NSLog("rules.json 保存失败: %@", "\(error)") }
    }
}

enum SystemFacts {
    /// 进程列表要遍历全部 pid、阻止睡眠要读全部电源断言：先采空闲、时间、电源，
    /// 只有过了这几关、又用到它们的规则才收集。没过关的规则无论如何不命中，边沿结果不变
    @MainActor
    static func collect(for rules: [CurtainRule]) -> RuleFacts {
        var facts = RuleFacts(idleSeconds: idleSeconds(), running: [], sleepBlockers: [],
                              now: Date(), onACPower: onACPower())
        let live = rules.filter { $0.matchesCheap(facts) }
        if live.contains(where: { $0.processes != nil }) { facts.running = running() }
        if live.contains(where: { $0.sleepBlockers != nil }) { facts.sleepBlockers = SleepBlockers.snapshot().identities }
        return facts
    }

    /// 距上一次键盘/鼠标输入的秒数（kCGAnyInputEventType）
    static func idleSeconds() -> Double {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// 运行中 app 的 bundle ID，加上所有进程名（命令行工具没有 bundle ID）
    static func running() -> Set<String> {
        var s = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        for pid in ProcessTable.allPIDs() {
            if proc_name(pid, &name, UInt32(name.count)) > 0 { s.insert(String(cString: name)) }
        }
        return s
    }

    static func onACPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (type as String) == kIOPMACPowerKey
    }
}

@MainActor
final class RuleEngine {
    let store: RuleStore
    private var trigger = RuleTrigger()
    private var timer: Timer?
    private let fire: (CurtainRule) -> Void

    init(store: RuleStore, fire: @escaping (CurtainRule) -> Void) {
        self.store = store
        self.fire = fire
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    private func tick() {
        guard store.rules.contains(where: \.enabled) else { trigger = RuleTrigger(); return }
        // 锁屏时 step 不看事实也不改状态（frozen 直接返回），先判断就省掉一次主线程的进程表、电源断言扫描
        guard !sessionLocked() else { return }
        let facts = SystemFacts.collect(for: store.rules)
        let fired = trigger.step(store.rules, facts)
        if let r = fired.first {
            NSLog("rule fired: %@", r.name)
            fire(r)
        }
    }
}
