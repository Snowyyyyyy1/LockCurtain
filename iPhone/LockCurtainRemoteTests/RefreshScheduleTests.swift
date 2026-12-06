import CryptoKit
import Foundation
import SwiftUI
import Testing
@testable import LockCurtain

/// 主屏的重算时间表：连着又没有倒计时就一次也不叫醒；没连上每 5 秒；保持唤醒倒计时每 15 秒、到点再算一次就停。
/// 还有「现在撤下」先发的 lift-poll：签得出、验得过，老电脑不会把它当成别的命令执行
struct RefreshScheduleTests {
    private static let start = Date(timeIntervalSince1970: 1_793_806_200)

    /// 时间表从 start 起的前 limit 个时刻
    private static func entries(_ schedule: RefreshSchedule, limit: Int = 1_000) -> [Date] {
        Array(schedule.entries(from: start, mode: .normal).prefix(limit))
    }

    // MARK: - 没连上的分段

    @Test
    func connectedOrUnpairedOrDemoNeverWakes() {
        // unlinkedMacState 是 nil：连着 / 没配对 / 演示
        #expect(Self.entries(.unlinked(nil)).isEmpty)
    }

    @Test
    func bluetoothOffNeverWakes() {
        // 「蓝牙关了」那几句不随时间变
        #expect(Self.entries(.unlinked(.bluetoothOff)).isEmpty)
    }

    @Test(arguments: [AppModel.UnlinkedMacState.waiting, .reconnecting, .notYet, .stillTrying, .stillTryingLong])
    func disconnectedWakesEveryFiveSecondsWithoutEnd(_ state: AppModel.UnlinkedMacState) {
        let dates = Self.entries(.unlinked(state), limit: 200)
        #expect(dates.count == 200)
        #expect(dates.first == Self.start)
        for (a, b) in zip(dates, dates.dropFirst()) {
            #expect(b.timeIntervalSince(a) == 5)
        }
    }

    @Test
    func everyDisconnectedStageChangeIsCaughtWithinOneStep() {
        // 从断开那一刻起：任意时刻看到的分段，和它之前最近一次重算时算出的一样，或者那次重算就在 5 秒内
        let dates = Self.entries(.unlinked(.reconnecting), limit: 200)
        for second in 0..<900 {
            let t = Self.start.addingTimeInterval(TimeInterval(second))
            let last = dates.last { $0 <= t }!
            let shown = AppModel.UnlinkedMacState.at(elapsed: last.timeIntervalSince(Self.start), everConnected: true, retrying: false)
            let actual = AppModel.UnlinkedMacState.at(elapsed: TimeInterval(second), everConnected: true, retrying: false)
            #expect(shown == actual || t.timeIntervalSince(last) < RefreshSchedule.unlinkedStep)
        }
    }

    // MARK: - 保持唤醒

    @Test(arguments: [KeepAwakeState.off, .always, .whileApp("Xcode")])
    func keepAwakeWithoutCountdownNeverWakes(_ state: KeepAwakeState) {
        #expect(Self.entries(.keepAwake(state, now: Self.start)).isEmpty)
    }

    @Test
    func keepAwakeRowThatCannotBeTappedNeverWakes() {
        // 点不动（没连上 / 电脑没报过）：值是「—」，传 nil
        #expect(Self.entries(.keepAwake(nil, now: Self.start)).isEmpty)
    }

    @Test
    func expiredCountdownNeverWakes() {
        let end = Self.start.addingTimeInterval(-1)
        #expect(Self.entries(.keepAwake(.timed(endsAt: end), now: Self.start)).isEmpty)
        #expect(Self.entries(.keepAwake(.untilTime(end), now: Self.start)).isEmpty)
        #expect(Self.entries(.keepAwake(.timed(endsAt: Self.start), now: Self.start)).isEmpty)
    }

    @Test(arguments: [100.0, 105.0, 3_600.0])
    func liveCountdownWakesEveryFifteenSecondsThenStopsOnceItReadsOff(_ remaining: TimeInterval) throws {
        let end = Self.start.addingTimeInterval(remaining)
        for state in [KeepAwakeState.timed(endsAt: end), .untilTime(end)] {
            let dates = Self.entries(.keepAwake(state, now: Self.start))
            #expect(dates.first == Self.start)
            for (a, b) in zip(dates, dates.dropFirst()) {
                #expect(b.timeIntervalSince(a) == 15)
            }
            // 最后一次重算在到点之后：那一次显示「关」，之后的字再也不变，停下来不会漏掉什么
            let last = try #require(dates.last)
            #expect(last >= end)
            #expect(last.timeIntervalSince(end) < RefreshSchedule.keepAwakeStep)
            #expect(AppModel.keepAwakeText(state, now: last) == "关")
            #expect(!state.isOn(at: last))
            // 到点之前的那一次还在倒计时（不会早停）
            if dates.count >= 2 {
                #expect(dates[dates.count - 2] < end)
            }
        }
    }

    @Test
    func countdownTextNeverLagsMoreThanOneStep() {
        // 每一秒看到的「还剩 …」和最近一次重算时一样，或者那次重算在 15 秒内（和以前每 15 秒一次一样）
        let end = Self.start.addingTimeInterval(1_000)
        let state = KeepAwakeState.timed(endsAt: end)
        let dates = Self.entries(.keepAwake(state, now: Self.start))
        for second in 0..<1_200 {
            let t = Self.start.addingTimeInterval(TimeInterval(second))
            let last = dates.last { $0 <= t }!
            let fresh = AppModel.keepAwakeText(state, now: last) == AppModel.keepAwakeText(state, now: t)
            #expect(fresh || t.timeIntervalSince(last) < RefreshSchedule.keepAwakeStep)
        }
    }

    // MARK: - 现在撤下：lift-poll

    @Test @MainActor
    func liftPollIsASignedCommandTheComputerCanVerify() throws {
        let key = SymmetricKey(size: .bits256)
        let phoneID = UUID()
        let data = try #require(PairingCrypto.sealCommand(BLECurtainLink.liftPollCommand, phoneID: phoneID,
                                                          counter: 42, key: key))
        let envelope = try PairingCrypto.CommandEnvelope(decoding: data)
        #expect(envelope.command == BLECurtainLink.liftPollCommand)
        #expect(envelope.counter == 42)
        #expect(envelope.phoneID == phoneID)
        #expect(PairingCrypto.verifyCommand(envelope, key: key))
        #expect(!PairingCrypto.verifyCommand(envelope, key: SymmetricKey(size: .bits256)))
    }

    @Test @MainActor
    func olderComputersCannotMistakeLiftPollForACommandTheyAct() {
        // 老电脑（Mac / Windows）认得的命令：ping、away、unpair、awake:*、name:*；别的签收后不理
        let command = BLECurtainLink.liftPollCommand.lowercased()
        #expect(!["ping", "away", "unpair", "settings", "pairing", "pairselftest", "preview", "hide", "status"].contains(command))
        #expect(!command.hasPrefix("awake:"))
        #expect(!command.hasPrefix("name:"))
    }
}
