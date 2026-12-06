// RefreshSchedule.swift —— 主屏上随时间变的字什么时候重算（TimelineView 的时间表）
//
// 省电：没有字会随时间变，就一次也不叫醒 SwiftUI。
//   * 没连上（配过对、不在演示、不是蓝牙关了）：分段、「上次连上：…」、「现在再试一次」按经过时间变，每 5 秒重算。
//     连着、没配对、蓝牙关了：这些字不随时间变，不重算（状态变了由 @Observable 触发重画）。
//   * 保持唤醒：能点、是会走完的（定时 / 到某个时刻）、还没到点，才每 15 秒重算；到点后再算一次（变成「关」）就停。
//     关、一直、某个 app 开着时、点不动（「—」）：不重算。
// 「幕布」那一行不随时间变，不用时间表。

import SwiftUI

struct RefreshSchedule: TimelineSchedule, Equatable, Sendable {
    /// 隔多久重算一次；nil = 不重算
    let step: TimeInterval?
    /// 重算到哪个时刻为止（过了它再算一次就停）；nil = 一直算
    let until: Date?

    static let paused = RefreshSchedule(step: nil, until: nil)

    /// 没连上的分段每隔多久重算
    static let unlinkedStep: TimeInterval = 5
    /// 保持唤醒的倒计时每隔多久重算
    static let keepAwakeStep: TimeInterval = 15

    /// 没连上的那几段（AppModel.unlinkedMacState）；nil = 连着 / 没配对 / 演示
    static func unlinked(_ state: AppModel.UnlinkedMacState?) -> RefreshSchedule {
        guard let state, state != .bluetoothOff else { return .paused }
        return RefreshSchedule(step: unlinkedStep, until: nil)
    }

    /// 保持唤醒那一行；state 传 nil = 点不动（显示「—」）
    static func keepAwake(_ state: KeepAwakeState?, now: Date) -> RefreshSchedule {
        switch state {
        case .timed(let end), .untilTime(let end):
            guard end > now else { return .paused }
            return RefreshSchedule(step: keepAwakeStep, until: end)
        case .off, .always, .whileApp, nil:
            return .paused
        }
    }

    /// 从 start 起每 step 一个时刻；有 until 时，最后一个是第一个不早于 until 的时刻
    func entries(from start: Date, mode: TimelineScheduleMode) -> UnfoldSequence<Date, Date?> {
        sequence(state: step.map { _ in start }) { next -> Date? in
            guard let date = next, let step else { return nil }
            if let until, date >= until.addingTimeInterval(step) { return nil }
            next = date.addingTimeInterval(step)
            return date
        }
    }
}
