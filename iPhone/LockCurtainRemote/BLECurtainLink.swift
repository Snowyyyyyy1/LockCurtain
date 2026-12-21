// BLECurtainLink.swift —— 真的蓝牙连接（手机是外设，Mac 是中心）
//
// 手机广播 LockCurtain 的服务，Mac 来连、订阅「发件箱」：
//   * 发件箱（…5A70，notify + read）：手机 → Mac，配对请求、签名命令
//   * 收件箱（…5A71，write）       ：Mac → 手机，配对应答 / 拒绝、命令收据、幕布状态、撤销通知
// 每条消息按 PairingFraming 切块（块大小看 Mac 的 maximumUpdateValueLength）。
// 安全全在 PairingCrypto：配对用 6 位码的 CPace 握手（双向确认），命令带 HMAC 和递增计数。
//
// 屏幕上说的话全部来自 Mac 的回报，没有一处是猜的：
//   * 「已连上」= Mac 订阅了发件箱，并且 Mac 用共享钥匙签了收据（握手 / 身份确认真的成了）；
//   * 配对只有在 Mac 的应答验过、Mac 又签收了第一条命令之后才返回 accepted；
//   * 幕布状态靠 Mac 签名的状态消息，没收到就是没收到。
//
// 重连不停手（见 Sources/ReconnectPolicy.swift 的不变式：配过对 + 蓝牙开着 + 没连上 ⇒ 一直在试，最长隔 5 分钟）：
//   * 一个 ensureAdvertising() 管「该广播就在广播」：activate、蓝牙打开、Mac 退订、回到前台、退出演示、状态恢复之后、
//     每 60 秒都调一次。服务加好（didAdd 成功）才开始广播；加失败了退避重加（2 s → … → 30 s）。
//   * 手机配过对时从不停广播：App 在后台会被挂起，停了就没有计时器能把它叫醒。退避全在电脑那边。
//     早断（订阅上又在身份确认之前断开）只计数：连续 5 次记一笔、配对页换提示、这一轮配对作废；
//     连上、蓝牙重新打开、回到前台、点「现在再试一次」都清零。别的电脑的早断不算（没配过时都算）。
//   * 蓝牙重置 / 关掉：服务和订阅都没了，本地全清、等着的回执马上了结；重新 poweredOn 一律重加服务。
//   * 身份确认（签名的 ping）订阅着、没确认就每 2.5 秒再发一次；同一台电脑重新订阅就重新确认；
//     收到电脑任何一条验过签名的消息（收据 / 状态 / 问询）就算确认了。
//
// 撤下幕布：幕布盖着时 Mac 每 2 秒往收件箱写一条签名的问询（Poll + nonce；写入会把后台的 App 叫醒），
// 这里当场看 UIApplication.isProtectedDataAvailable，回一条签名的 Presence（解锁着 / 锁着 / 「走近撤下」关着），
// 不记时间、不靠解锁通知。「现在撤下」先发签名的 lift-poll 请 Mac 马上问一次（认得它的电脑收到就问；老电脑签收后不理，
// 照旧等它 2 秒一次的问询），用下一条问询的 nonce 回 LiftNow（代替那一次的 Presence）。
// 撤不撤由 Mac 判断（签名、计数、nonce、先锁过、距离），手机只如实回答。
//
// 保持唤醒（protocol-v3）：awake:off|1h|2h|5h|always 和盖上幕布一样是签名命令（不要面容）；电脑签收后再发一条签名的
// KeepAwakeState（0x0F），界面只照它显示。连上（ready）以后发一次 name:<手机名>。
//
// 撤销配对 / 换电脑之后旧电脑还不知道的那几份（pendingUnpair）：怎么认出旧电脑、什么回答才删，见 PendingUnpair.swift 开头。
// 这里的做法：
//   * 现在配着的那台照旧用现在的钥匙确认身份；被它拒了（Ack 1）的中心，或者手机没配着时来连的中心，才用旧钥匙发 unpair 试。
//   * 已经和现在这台连好时又来的中心（以及换电脑时多出来的中心）记成「旁路」：只收发撤销配对那一条，别的一概不理。
//   * 有待撤销的就一直（安静地）广播，即使什么都没配着；没有了、又只是为它广播的，就停。
//
// 走网络（Sources/PhoneNetClient.swift，TCP）：手机填了电脑的地址、蓝牙又没通时的第二条路。只能盖上、开关保持唤醒、看状态；
// 现在撤下 / Presence 回答 / 配对 / 撤销配对都只走蓝牙（电脑那边也会拒）。
//   * 顺序：这次启动里还没连上过（冷启动）：不等，蓝牙和网络一起赛，谁先通谁说了算（NetworkLinkPlan.grace = 0）；
//     连上过以后（蓝牙掉了 / 回前台）先等 NetworkLinkPlan.bleGrace（5 秒）让电脑来连。蓝牙没通、存了地址、配着对、在前台，才开网络；
//     蓝牙通了就让位（路径切回蓝牙、关掉 TCP；网络上还有等着收据的命令就让它们先了结）；进后台就关（iOS 会挂起 TCP）。没存地址永远不走网络。
//   * 网络来的消息（PhoneNetClient 已经验过签名、新鲜度、对得上等着的命令）和蓝牙走同一套处理：applyState / applyKeepAwake / handleAckFromComputer。
//   * 网络上的命令计数仍然来自钥匙串（reserveNextCounter），一次只走一条路。
//
// 服务 / 特征 UUID 必须和 Mac 端 PhonePairing 一致。

import CoreBluetooth
import CryptoKit
import Foundation
import OSLog
import UIKit

/// 一次配对请求卡在哪一步，界面按这个说话（copy v6.2 §8.5 的六句）
enum PairResult: Equatable {
    case accepted
    /// 一直没有 Mac 来连
    case notFound
    /// Mac 来连过但断了（或者连续断太多次，已经停了）
    case connectFailed
    /// Mac 明确说码不对
    case wrongCode
    /// Mac 收到了但没接受（不是码不对，是别的原因）
    case macRefused
    /// 发过去之后一直没有回音
    case noResponse
    /// 中途断开了
    case disconnected
}

@MainActor
final class BLECurtainLink: NSObject, CurtainLink {
    private(set) var snapshot: CurtainSnapshot
    var onSnapshotChange: ((CurtainSnapshot) -> Void)?
    /// Mac 发来签名的撤销通知、手机已经删了钥匙之后调用
    var onRevoked: (() -> Void)?

    /// 服务与特征：改这里就要同步改 Mac 端（Sources/PhonePairing.swift）
    /// 计算属性：CBUUID 不是 Sendable，存成静态常量会被并发检查拦下
    enum Identity {
        static var service: CBUUID { CBUUID(string: "E9A1B2C3-D4E5-4F60-8A7B-1C2D3E4F5A6B") }
        static var outbox: CBUUID { CBUUID(string: "E9A1B2C3-D4E5-4F60-8A7B-1C2D3E4F5A70") }
        static var inbox: CBUUID { CBUUID(string: "E9A1B2C3-D4E5-4F60-8A7B-1C2D3E4F5A71") }
        static let restoreIdentifier = "lc.peripheral"
        static let localName = "LockCurtain"
    }

    /// 连续早断这么多次：只记下来（日志 + 配对页换提示 + 配对这一轮作废），广播照旧不停
    private static let maxEarlyDrops = 5
    /// 加服务失败后重加：2 s 起翻倍，最长 30 s
    private static let addRetryBase: TimeInterval = 2
    private static let addRetryCap: TimeInterval = 30
    /// 身份确认没成，多久再发一次 ping（也是每次等收据的时间）
    private static let confirmRetry: Double = 2.5
    /// 兜底：每隔这么久确认一次「该广播就在广播」
    private static let ensureInterval: Double = 60
    private static let linkLog = Logger(subsystem: "LockCurtainRemote", category: "link")

    private var manager: CBPeripheralManager?
    private var outbox: CBMutableCharacteristic?
    private var inbox: CBMutableCharacteristic?
    /// 服务加好了没有（didAdd 成功才算；正在加的时候是 adding）
    private enum ServiceState { case none, adding, added }
    private var serviceState: ServiceState = .none
    private var addBackoff = ReconnectBackoff(base: BLECurtainLink.addRetryBase, cap: BLECurtainLink.addRetryCap)
    private var addRetryTask: Task<Void, Never>?
    /// 订阅着发件箱的 Mac
    private var mac: CBCentral?
    /// 这次等待里 Mac 来连过没有（区分「没找到」和「找到了连不上」）
    private var macEverSubscribed = false
    /// 这次订阅里握手 / 身份确认成了没有
    private var ready = false
    private var isPaired: Bool
    private var assembler = PairingFraming.Assembler()
    /// 待发的块，各自记着发给谁（换电脑时会同时跟两台说话）
    private var sendQueue: [(central: CBCentral, chunk: Data)] = []

    // 换电脑（copy v11 §13 / design v2.9 P2-6）：新配对在旁边配，原来那台的钥匙、连接、界面一概不碰；
    // 新的钥匙只放在内存里，Mac 签收了第一条命令才写进钥匙串、换掉原来那台。
    /// 正在换电脑
    private var replacing = false
    /// 用户关了配对页：这次换电脑作废
    private var replaceAborted = false
    /// 来配对的那台新电脑（不是原来那台）
    private var pairingCentral: CBCentral?
    private var pairingEverSubscribed = false
    private var pairingAssembler = PairingFraming.Assembler()
    /// 新电脑的钥匙，配成之前只在这里
    private var stagedRecord: PhoneLinkRecord?
    private var pendingStagedAck: (counter: UInt64, cont: CheckedContinuation<Bool, Never>)?
    private var stagedAckTimeout: Task<Void, Never>?
    private var lastStateSeq: UInt64 = 0
    /// 电脑最近一条验过签名的幕布状态是什么时候到的（快捷指令「撤下幕布」用它判断「状态是新的」）
    private(set) var lastStateAt: Date?
    /// KeepAwakeState 自己记一份 seq（和 State 共用电脑那边同一个递增计数，这里按类型各防各的重放）
    private var lastAwakeSeq: UInt64 = 0
    /// 电脑最近一条验过签名的保持唤醒状态是什么时候到的（快捷指令「保持唤醒」只认签收之后新到的）
    private(set) var lastAwakeAt: Date?
    /// AntiPeepState（0x10）自己记一份 seq
    private var lastAntiPeepSeq: UInt64 = 0

    // 待撤销（protocol-v3 §5）
    /// 旁路中心：不是现在这台、也不是来配对的那台；只为撤销配对那一条收发
    private final class SideCentral {
        let central: CBCentral
        var assembler = PairingFraming.Assembler()
        init(_ central: CBCentral) { self.central = central }
    }
    private var sideCentrals: [UUID: SideCentral] = [:]
    /// 每台中心上正在等回答的那条 unpair
    private struct PendingAttempt {
        let recordID: UUID
        let key: Data
        let counter: UInt64
        let cont: CheckedContinuation<PendingUnpairOutcome, Never>
        let timeout: Task<Void, Never>
    }
    private var pendingAttempts: [UUID: PendingAttempt] = [:]
    /// 这次连接里每台中心上试过哪几份（断开 / 重新订阅就清）
    private var pendingTried: [UUID: Set<UUID>] = [:]
    /// 正在跑撤销流程的中心
    private var pendingRunning: Set<UUID> = []
    /// 广播只是为了待撤销（没配着、也没在配对）：待撤销清空了就停
    private var quietOnly = false
    /// pair() 进行中：配对那台中心上不插撤销那一条
    private var pairingActive = false
    /// 这次连接（ready 以后）发过 name: 没有
    private var sentNameThisLink = false

    private var consecutiveFailures = 0
    /// 连续早断 5 次了。手机这边从不因此停广播（App 在后台会被挂起，计时器醒不过来，停了就再也不广播）；
    /// 退避全在电脑那边。这个标记只给配对页换提示、让这一轮配对作废；连上 / 回前台 / 再试一次就清掉
    private(set) var gaveUp = false
    /// 状态恢复带回来的服务还有效（这次进程里蓝牙没重置过）：第一次 poweredOn 不用重加
    private var restoredServiceValid = false
    private var confirmTask: Task<Void, Never>?
    private var ensureTimer: Task<Void, Never>?
    private var wantsAdvertising = false

    private enum Reply {
        case message(Data)
        case timeout
        case disconnected
    }
    private enum AckResult {
        case ok
        /// 电脑签名回 Ack 4：缺权限，没做（N2）
        case missingPermission
        /// 电脑签名回 Ack 5：这条命令走网络不被允许，没做。永远不算成功
        case notAllowedOnNetwork
        case rejected
        case failed
    }

    private var pendingReply: CheckedContinuation<Reply, Never>?
    private var replyTimeout: Task<Void, Never>?
    /// 等签名收据的命令，按计数分开（name: / awake: / ping 可能同时在路上）
    private var pendingAcks: [UInt64: (cont: CheckedContinuation<AckResult, Never>, timeout: Task<Void, Never>)] = [:]
    private var pendingCover: CheckedContinuation<CoverOutcome, Never>?
    private var coverTimeout: Task<Void, Never>?
    /// 「现在撤下」：等下一条问询；sentCounter = 已经发出去的 LiftNow 的计数，等 Mac 的结果
    private var pendingLift: (sentCounter: UInt64?, cont: CheckedContinuation<LiftOutcome, Never>)?
    private var liftTimeout: Task<Void, Never>?
    /// 「现在撤下」和面容并行（prepareLift）：面容还在验时 lift-poll 已经发出，Mac 回的问询先把 nonce 存着不回答；
    /// 面容通过后 liftNow 直接用它发 LiftNow，省掉面容之后的一来一回。Mac 只认 5 秒内的 nonce，存久了就不用
    private var liftPreparedAt: Date?
    private var preparedLiftNonce: (nonce: Data, receivedAt: Date)?
    private static let preparedNonceMaxAge: TimeInterval = 3.5
    /// prepareLift 发出的 lift-poll 还在路上：这么久之内 liftNow 不再发第二条
    private static let preparedPollGrace: TimeInterval = 3
    /// 准备状态最多留这么久（输密码也够）：面容通过后没走到 liftNow 时，之后的问询照常回答，不会一直被存着
    private static let preparedLiftMaxAge: TimeInterval = 30
    /// Mac 说「撤下了」，等它的「开着」状态到了再告诉界面
    private var awaitingLiftOpen = false
    private static let liftLog = Logger(subsystem: "LockCurtainRemote", category: "lift")
    /// 「现在撤下」最多等多久（Mac 每 2 秒问一次）
    private static let liftTimeoutSeconds: Double = 5
    /// 「现在撤下」先发的签名命令：请电脑马上问一次（不认得它的电脑签收后不理）。改这里要同步改电脑那边
    static let liftPollCommand = "lift-poll"

    // 走网络
    private let net = PhoneNetClient(queue: .main)
    /// 网络客户端开着（start 过、没 stop）
    private var netRunning = false
    private var netAddressInUse: NetworkAddress?
    /// 用户刚存了地址：不等蓝牙，马上试一次（也触发 iOS 的「本地网络」询问）；连上或失败一次就算完成
    private var netForce = false
    private var netWasReady = false
    private var netStatus: NetworkStatus = .none
    /// 在前台（进后台就关网络）
    private var inForeground = UIApplication.shared.applicationState != .background
    /// 蓝牙从什么时候开始「没通」（算那 5 秒）；蓝牙通了 / 后台 / 没配对时清掉
    private var bleWaitSince: Date?
    private var netEvalTask: Task<Void, Never>?
    /// 这次启动里连上过没有（蓝牙或网络，任何一次「已连上」）：没连上过的冷启动不等 bleGrace
    private var connectedSinceLaunch = false
    /// 走网络发出去、还在等收据的命令计数（网络停了只了结这些，不碰蓝牙的）
    private var networkAckCounters: Set<UInt64> = []
    private var sentNameThisNetLink = false
    /// 发命令时等电脑给 nonce 的最长时间（每条命令的收据后电脑才发下一个 nonce）
    private static let netNonceWaitSeconds: Double = 3

    init(paired: Bool, macName: String?) {
        isPaired = paired
        snapshot = CurtainSnapshot(
            connection: paired ? .notConnected : .notPaired,
            phase: .open,
            auto: .off,
            macName: paired ? macName : nil,
            isAway: false
        )
        super.init()
        net.reserveCounter = { PhoneKeychain.reserveNextCounter()?.counter }
        net.key = { PhoneKeychain.loadLink().map { SymmetricKeyBox($0.key).key } }
        net.phoneID = { PhoneKeychain.phoneID() }
        net.onMessage = { [weak self] message in self?.receiveFromNetwork(message) }
        net.onStateChange = { [weak self] state in self?.networkStateChanged(state) }
        net.log = { Self.linkLog.info("\($0, privacy: .public)") }
    }

    // MARK: - CurtainLink

    func activate() {
        LinkTiming.mark(.activate)
        quietOnly = false
        startLink(showPowerAlert: true)
        evaluateNetwork()
    }

    /// 什么都没配着、只有待撤销的：安静地广播（不弹蓝牙框，界面上什么都不说），等旧电脑来连
    func activateForPendingUnpair() {
        guard PhoneKeychain.hasPendingUnpair else { return }
        if !wantsAdvertising { quietOnly = !isPaired }
        startLink(showPowerAlert: isPaired)
    }

    private func startLink(showPowerAlert: Bool) {
        wantsAdvertising = true
        publishAdvertising()
        startEnsureTimer()
        if manager == nil {
            manager = CBPeripheralManager(delegate: self, queue: .main,
                                          options: [CBPeripheralManagerOptionShowPowerAlertKey: showPowerAlert,
                                                    CBPeripheralManagerOptionRestoreIdentifierKey: Identity.restoreIdentifier])
        } else {
            ensureAdvertising("activate")
        }
    }

    /// 重新打开配对 / App 打开或回到前台 / 退出演示：退避全清零，马上广播
    func resumeConnecting() {
        resetBackoff("resume")
        activate()
    }

    /// 「现在再试一次」：退避清零，广播重新开一次（让电脑马上能再看到）；订阅着没确认的就马上再确认
    func retryNow() {
        Self.linkLog.info("retry now (user)")
        resetBackoff("retry now")
        wantsAdvertising = true
        publishAdvertising()
        if let manager, manager.state == .poweredOn, serviceState == .added, manager.isAdvertising {
            manager.stopAdvertising()
        }
        activate()
        if isPaired, mac != nil, !ready { startConfirmLink(reason: "retry now") }
    }

    /// 早断计数清零
    private func resetBackoff(_ why: String) {
        if consecutiveFailures > 0 || gaveUp {
            Self.linkLog.info("early-drop count reset (\(why, privacy: .public)): was \(self.consecutiveFailures)")
        }
        consecutiveFailures = 0
        if gaveUp {
            gaveUp = false
            publish { $0.gaveUpConnecting = false }
        }
    }

    private func startEnsureTimer() {
        guard ensureTimer == nil else { return }
        ensureTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.ensureInterval))
                guard !Task.isCancelled, let self else { return }
                self.ensureAdvertising("timer")
            }
        }
    }

    func cover() async -> CoverOutcome {
        guard activePath != nil else { return .unavailable }
        publish { $0.phase = .closing }
        let ack = await sendCommand("away")
        if ack == .notAllowedOnNetwork {
            // 电脑签名说走网络不许（正常不会发生：away 在允许名单里）：没盖，绝不当成功
            publish { $0.phase = .open }
            return .timedOut
        }
        if ack == .missingPermission {
            // 电脑签名说缺权限、没盖（N2）：幕布还是开着
            publish { $0.phase = .open }
            return .missingPermission
        }
        guard ack == .ok else { return .timedOut }
        // 状态消息可能比这里先到
        if snapshot.phase == .closed { return .covered }
        return await withCheckedContinuation { cont in
            pendingCover = cont
            coverTimeout?.cancel()
            coverTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.finishCover(.timedOut)
            }
        }
    }

    func setAutoEnabled(_ isOn: Bool) {
        // 自动盖幕布的判断在 Mac 上，手机只显示；还没有对应的命令
    }

    /// 保持唤醒：签名命令，5 秒内要电脑签收；新状态由电脑随后的 KeepAwakeState 报回来
    func setKeepAwake(_ choice: KeepAwakeChoice) async -> Bool {
        guard activePath != nil else { return false }
        Self.linkLog.info("keep-awake command \(choice.command, privacy: .public)")
        return await sendCommand(choice.command, ackSeconds: 5) == .ok
    }

    /// 视觉防偷窥：签名命令，5 秒内要电脑签收；新状态由电脑随后的 AntiPeepState 报回来
    func setAntiPeep(_ choice: AntiPeepChoice) async -> Bool {
        guard activePath != nil else { return false }
        Self.linkLog.info("anti-peep command \(choice.command, privacy: .public)")
        return await sendCommand(choice.command, ackSeconds: 5) == .ok
    }

    /// 「现在撤下」（调用方已经过了面容 / 密码）：先发签名的 lift-poll 请 Mac 马上问一次，再等 Mac 的下一条问询，
    /// 用它的 nonce 发签名的 LiftNow，等 Mac 签名的结果。老版本的 Mac 不问询，就是超时。
    /// 不看「走近撤下」开关：开关只管「走近自己撤」，按「现在撤下」照样撤（电脑那边 LiftGate.liftNow 也不看开关）
    func liftNow() async -> LiftOutcome {
        // 只有蓝牙（mac != nil && ready）；走网络时 activePath == .network，这里照样 .unavailable
        guard mac != nil, ready, isPaired, activePath == .bluetooth, snapshot.phase == .closed else { return .unavailable }
        finishLift(.unavailable)
        let preparedAt = liftPreparedAt
        let prepared = preparedLiftNonce
        cancelPreparedLift()
        return await withCheckedContinuation { cont in
            pendingLift = (nil, cont)
            liftTimeout?.cancel()
            liftTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.liftTimeoutSeconds))
                guard !Task.isCancelled else { return }
                Self.liftLog.info("lift-now timed out")
                self?.finishLift(.timedOut)
            }
            let now = Date()
            if let prepared, now.timeIntervalSince(prepared.receivedAt) <= Self.preparedNonceMaxAge,
               let reserved = PhoneKeychain.reserveNextCounter(),
               let data = PairingCrypto.sealLiftNow(nonce: prepared.nonce, phoneID: PhoneKeychain.phoneID(),
                                                    counter: reserved.counter, key: SymmetricKeyBox(reserved.record.key).key) {
                pendingLift = (reserved.counter, cont)
                Self.liftLog.info("lift-now requested; answering the poll kept during Face ID, counter \(reserved.counter)")
                send(data)
            } else if let preparedAt, prepared == nil, now.timeIntervalSince(preparedAt) <= Self.preparedPollGrace {
                Self.liftLog.info("lift-now requested; the lift-poll sent during Face ID is still on its way")
            } else {
                Self.liftLog.info("lift-now requested; asking for a poll now")
                requestPollNow()
            }
        }
    }

    /// 面容 / 密码开始验的同时调：先把 lift-poll 发出去（只请 Mac 问一次，不撤任何东西）。
    /// 面容不通过要调 cancelPreparedLift；LiftNow 只在 liftNow（面容通过后）里发
    func prepareLift() {
        guard mac != nil, ready, isPaired, activePath == .bluetooth, snapshot.phase == .closed else { return }
        liftPreparedAt = Date()
        preparedLiftNonce = nil
        Self.liftLog.info("lift prepared during Face ID; asking for a poll now")
        requestPollNow()
    }

    func cancelPreparedLift() {
        liftPreparedAt = nil
        preparedLiftNonce = nil
    }

    /// 签名的 lift-poll，不等收据：新电脑收到就读 RSSI、马上发一条 Poll（不用等它 2 秒一次的那条）；
    /// 老电脑 / Windows 签收后当不认识的命令不理，照旧 2 秒后问。计数和 LiftNow 共用一个递增，
    /// 它先进发送队列，LiftNow 一定在它后面，不会被当成重放。
    private func requestPollNow() {
        guard let reserved = PhoneKeychain.reserveNextCounter(),
              let data = PairingCrypto.sealCommand(Self.liftPollCommand, phoneID: PhoneKeychain.phoneID(),
                                                   counter: reserved.counter,
                                                   key: SymmetricKeyBox(reserved.record.key).key) else { return }
        Self.liftLog.info("lift-poll sent, counter \(reserved.counter)")
        send(data)
    }

    func notifyLiftOnApproachEnabled() {
        guard ready, mac != nil, snapshot.phase == .closed else { return }
        requestPollNow()
    }

    // MARK: - 配对

    /// 等 Mac 来连，走 CPace 握手：Mac 的 Tb 验过、Mac 验过我们的 Ta 并签了 PairAccepted，才存钥匙；
    /// Mac 又签收了第一条命令，才算配上。
    func pair(code: String) async -> PairResult {
        activate()
        if gaveUp { return .connectFailed }
        pairingActive = true
        defer { pairingActive = false }
        // 配对那台中心上正在等的撤销那一条不再等（不往配对的线上插别的）
        if let id = mac?.identifier { finishPendingAttempt(id, .noAnswer) }

        // Mac 还没订阅就等它来（最多 15 秒）
        if mac == nil {
            macEverSubscribed = false
            if let failure = await waitForMac(seconds: 15) { return failure }
        }
        guard mac != nil, let macID = mac?.identifier else { return .connectFailed }

        let phoneID = PhoneKeychain.phoneID()
        guard let (request, session) = PairingCrypto.phoneStart(code: code, phoneID: phoneID) else { return .macRefused }

        // 第一步：Ya → Mac，等 Yb 和 Mac 的确认标签 Tb
        let message: Data
        switch await requestReply(request.encoded(), seconds: 8) {
        case .timeout: return .noResponse
        case .disconnected: return .disconnected
        case .message(let data): message = data
        }
        if let reason = PairingCrypto.decodePairReject(message) {
            return reason == .wrongCode ? .wrongCode : .macRefused
        }
        guard let response = try? PairingCrypto.PairResponse(decoding: message) else { return .macRefused }
        let confirm: PairingCrypto.PairConfirm
        let key: SymmetricKey
        switch PairingCrypto.phoneFinish(response, session: session) {
        case .confirm(let c, let k):
            confirm = c
            key = k
        case .wrongCode:
            // Tb 不对：两边的码不一样。告诉 Mac 这一轮作废，什么都不存
            send(PairingCrypto.pairAbort(phoneID: phoneID, sid: session.sid))
            return .wrongCode
        case .invalid:
            send(PairingCrypto.pairAbort(phoneID: phoneID, sid: session.sid))
            return .macRefused
        }

        // 第二步：Ta → Mac，等 Mac 用新钥匙签的 PairAccepted，见到了才存钥匙
        let accepted: Data
        switch await requestReply(confirm.encoded(), seconds: 8) {
        case .timeout: return .noResponse
        case .disconnected: return .disconnected
        case .message(let data): accepted = data
        }
        if let reason = PairingCrypto.decodePairReject(accepted) {
            return reason == .wrongCode ? .wrongCode : .macRefused
        }
        guard PairingCrypto.verifyPairAccepted(accepted, phoneID: phoneID, sid: session.sid, key: key) else {
            return .macRefused
        }
        let record = PhoneLinkRecord(key: key.withUnsafeBytes { Data($0) },
                                     macIdentifier: macID.uuidString, counter: 0)
        guard PhoneKeychain.saveLink(record) else { return .macRefused }

        // 钥匙确认：Mac 收下这条签名的 ping、回一张签名收据，才说配上了
        switch await sendSigned("ping") {
        case .ok, .missingPermission:
            isPaired = true
            quietOnly = false
            // 同一台电脑撤了又重新配上：它那边已经换成新钥匙，旧的那份不用再告诉它
            PhoneKeychain.removePendingUnpair(macIdentifier: macID.uuidString)
            markReady()
            return .accepted
        case .rejected, .failed, .notAllowedOnNetwork:
            PhoneKeychain.deleteLink()
            return mac == nil ? .disconnected : .macRefused
        }
    }

    // MARK: - 换电脑

    /// 已经配着一台、要换成另一台。原来那台在整个过程中照常用；
    /// 只有新电脑验过握手、又签收了第一条命令，才把钥匙换掉，并告诉原来那台「解除配对」。
    /// 取消、失败、中途断开：什么都不动。
    func pairReplacing(code: String) async -> PairResult {
        guard isPaired else { return await pair(code: code) }
        replacing = true
        replaceAborted = false
        defer { endReplacing() }
        activate()

        // 新电脑还没订阅就等它来（最多 15 秒）
        if pairingCentral == nil {
            pairingEverSubscribed = false
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline, pairingCentral == nil, !replaceAborted {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        if replaceAborted { return .disconnected }
        guard let central = pairingCentral else { return pairingEverSubscribed ? .connectFailed : .notFound }

        let phoneID = PhoneKeychain.phoneID()
        guard let (request, session) = PairingCrypto.phoneStart(code: code, phoneID: phoneID) else { return .macRefused }

        let message: Data
        switch await requestReply(request.encoded(), to: central, seconds: 8) {
        case .timeout: return .noResponse
        case .disconnected: return .disconnected
        case .message(let data): message = data
        }
        if let reason = PairingCrypto.decodePairReject(message) {
            return reason == .wrongCode ? .wrongCode : .macRefused
        }
        guard let response = try? PairingCrypto.PairResponse(decoding: message) else { return .macRefused }
        let confirm: PairingCrypto.PairConfirm
        let key: SymmetricKey
        switch PairingCrypto.phoneFinish(response, session: session) {
        case .confirm(let c, let k):
            confirm = c
            key = k
        case .wrongCode:
            send(PairingCrypto.pairAbort(phoneID: phoneID, sid: session.sid), to: central)
            return .wrongCode
        case .invalid:
            send(PairingCrypto.pairAbort(phoneID: phoneID, sid: session.sid), to: central)
            return .macRefused
        }
        if replaceAborted { return .disconnected }

        let accepted: Data
        switch await requestReply(confirm.encoded(), to: central, seconds: 8) {
        case .timeout: return .noResponse
        case .disconnected: return .disconnected
        case .message(let data): accepted = data
        }
        if let reason = PairingCrypto.decodePairReject(accepted) {
            return reason == .wrongCode ? .wrongCode : .macRefused
        }
        guard PairingCrypto.verifyPairAccepted(accepted, phoneID: phoneID, sid: session.sid, key: key) else {
            return .macRefused
        }
        if replaceAborted { return .disconnected }

        // 钥匙确认：新电脑签收这条用新钥匙签的 ping，才算配上。钥匙这时还只在内存里。
        let record = PhoneLinkRecord(key: key.withUnsafeBytes { Data($0) },
                                     macIdentifier: central.identifier.uuidString, counter: 0)
        guard await confirmStaged(record, on: central) else {
            return pairingCentral == nil ? .disconnected : .macRefused
        }
        // 最后一刻用户关了页面：还是作废
        guard !replaceAborted, pairingCentral?.identifier == central.identifier,
              let confirmed = stagedRecord else { return .disconnected }
        guard adoptReplacement(confirmed, central: central) else { return .macRefused }
        return .accepted
    }

    /// 用户关了配对页：这次换电脑作废，原来那台不动
    func cancelReplacing() {
        guard replacing else { return }
        replaceAborted = true
        finishReply(.disconnected)
        finishStagedAck(false)
    }

    private func endReplacing() {
        replacing = false
        stagedRecord = nil
        finishStagedAck(false)
        if let central = pairingCentral {
            // 没换成：那台新电脑就晾着，不再理它
            dropQueued(for: central)
            pairingCentral = nil
        }
        pairingAssembler.reset()
    }

    /// 用新钥匙签一条 ping 发给新电脑，等它签收
    private func confirmStaged(_ record: PhoneLinkRecord, on central: CBCentral) async -> Bool {
        var next = record
        next.counter += 1
        stagedRecord = next
        guard let data = PairingCrypto.sealCommand("ping", phoneID: PhoneKeychain.phoneID(), counter: next.counter,
                                                   key: SymmetricKeyBox(next.key).key) else { return false }
        finishStagedAck(false)
        return await withCheckedContinuation { cont in
            pendingStagedAck = (next.counter, cont)
            send(data, to: central)
            stagedAckTimeout?.cancel()
            stagedAckTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.finishStagedAck(false)
            }
        }
    }

    private func finishStagedAck(_ ok: Bool) {
        stagedAckTimeout?.cancel()
        stagedAckTimeout = nil
        let pending = pendingStagedAck
        pendingStagedAck = nil
        pending?.cont.resume(returning: ok)
    }

    /// 新电脑配成了：原来那份挪进待撤销（protocol-v3 §5），钥匙换成新的，改跟新电脑说话；
    /// 原来那台要是正连着，就当场用旧钥匙发 unpair（它签收了才删那份；没连着就等它下次来）
    private func adoptReplacement(_ record: PhoneLinkRecord, central: CBCentral) -> Bool {
        guard let oldLink = PhoneKeychain.loadLink() else { return false }
        // 先把旧的记进待撤销，再覆盖 link；覆盖失败就把刚记的撤回来，什么都不变
        var book = PhoneKeychain.loadPendingUnpair()
        let moved = book.add(oldLink)
        guard PhoneKeychain.savePendingUnpair(book) else { return false }
        guard PhoneKeychain.saveLink(record) else {
            PhoneKeychain.removePendingUnpair(moved.id)
            return false
        }
        PhoneKeychain.removePendingUnpair(macIdentifier: central.identifier.uuidString)
        let oldCentral = ready ? mac : nil
        /// 连着但还没确认身份的那台（不知道是谁）：之后当旁路试一试
        let unconfirmedCentral = ready ? nil : mac
        let oldAssembler = assembler
        // 原来那台的事全部收尾：从这一刻起不再给它发任何命令 / 回任何问询
        confirmTask?.cancel()
        confirmTask = nil
        finishAllAcks(.failed)
        finishCover(.unavailable)
        finishLift(.unavailable)
        awaitingLiftOpen = false
        lastStateSeq = 0
        lastAwakeSeq = 0
        if let oldCentral { dropQueued(for: oldCentral) }
        // 改跟新电脑说话
        mac = central
        macEverSubscribed = true
        assembler = pairingAssembler
        pairingAssembler = PairingFraming.Assembler()
        pairingCentral = nil
        stagedRecord = nil
        ready = false
        sentNameThisLink = false
        // 旧电脑的「上次」作废
        LastKnownStore.standard.clear()
        publish {
            $0.phase = .open
            $0.keepAwake = nil
            $0.antiPeep = nil
        }
        markReady()
        // 让新电脑报一次幕布状态
        requestState()
        // 原来那台还连着：改成旁路，当场用旧钥匙告诉它（这台刚用旧钥匙确认过，Ack 1 也算它回的）
        if let oldCentral, oldCentral.identifier != central.identifier {
            let side = SideCentral(oldCentral)
            side.assembler = oldAssembler
            sideCentrals[oldCentral.identifier] = side
            kickPendingUnpair(on: oldCentral, trusted: moved.id)
        } else if let unconfirmedCentral, unconfirmedCentral.identifier != central.identifier {
            dropQueued(for: unconfirmedCentral)
            attachSide(unconfirmedCentral)
        }
        return true
    }

    /// 手机这边解除配对（protocol-v3 §5）：界面马上回到没配对、对这台电脑什么都不再发；
    /// 钥匙挪进待撤销，连着就当场用它签一条 unpair，没连着就安静地广播、等它下次来。电脑签收了才删那份。
    func unpair() {
        let oldCentral = ready ? mac : nil
        let moved = PhoneKeychain.moveLinkToPendingUnpair()
        confirmTask?.cancel()
        confirmTask = nil
        finishAllAcks(.failed)
        if let oldCentral { dropQueued(for: oldCentral) }
        forgetLocally()
        if PhoneKeychain.hasPendingUnpair {
            quietOnly = true
            wantsAdvertising = true
            ensureAdvertising("pending unpair")
            if let oldCentral, let moved {
                // 这台刚用这把钥匙确认过身份：它回 Ack 1 也算是旧电脑回的
                kickPendingUnpair(on: oldCentral, trusted: moved.id)
            }
        } else {
            stopQuietAdvertising()
        }
    }

    /// 没配着、也没有待撤销的了：不用再广播（给最后一条消息一点时间发出去再停）
    private func stopQuietAdvertising() {
        guard !isPaired else { return }
        quietOnly = false
        wantsAdvertising = false
        publishAdvertising()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !self.wantsAdvertising else { return }
            self.manager?.stopAdvertising()
        }
    }

    /// 等 Mac 订阅：返回 nil 表示到了，否则是卡在哪
    private func waitForMac(seconds: Double) async -> PairResult? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if gaveUp { return .connectFailed }
            if mac != nil { return nil }
            try? await Task.sleep(for: .milliseconds(200))
        }
        if mac != nil { return nil }
        return macEverSubscribed ? .connectFailed : .notFound
    }

    private func requestReply(_ message: Data, to target: CBCentral? = nil, seconds: Double) async -> Reply {
        await withCheckedContinuation { cont in
            pendingReply = cont
            if let target { send(message, to: target) } else { send(message) }
            replyTimeout?.cancel()
            replyTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                self?.finishReply(.timeout)
            }
        }
    }

    /// 发一条签名命令，等 Mac 的签名收据（最多 ackSeconds 秒）。计数先写进钥匙串再发。
    private func sendSigned(_ command: String, ackSeconds: Double = 6) async -> AckResult {
        guard mac != nil,
              let reserved = PhoneKeychain.reserveNextCounter() else { return .failed }
        let counter = reserved.counter
        let phoneID = PhoneKeychain.phoneID()
        let key = SymmetricKeyBox(reserved.record.key)
        guard let data = PairingCrypto.sealCommand(command, phoneID: phoneID, counter: counter, key: key.key) else {
            return .failed
        }
        return await withCheckedContinuation { cont in
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(ackSeconds))
                guard !Task.isCancelled else { return }
                self?.finishAck(counter, .failed)
            }
            pendingAcks[counter] = (cont, timeout)
            send(data)
        }
    }

    /// 已经配过对的手机：Mac 订阅上来就用签名的 ping 表明身份，Mac 签收了才算已连上。
    /// 没签收（收据丢了 / 电脑忙 / App 刚被叫醒）：订阅着、还没确认，就每 confirmRetry 秒再发一次
    private func startConfirmLink(reason: String) {
        confirmTask?.cancel()
        guard let central = mac?.identifier else { return }
        confirmTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self, self.isPaired, !self.ready, self.mac?.identifier == central else { return }
                attempt += 1
                if attempt > 1 { Self.linkLog.info("confirm link: retry \(attempt) (\(reason, privacy: .public))") }
                let started = Date()
                let result = await self.sendSigned("ping", ackSeconds: Self.confirmRetry)
                // 这期间换了一台（或者断了）：这次的结果不算
                guard !Task.isCancelled, self.mac?.identifier == central else { return }
                if self.ready { return }
                switch result {
                case .ok:
                    self.markReady()
                    return
                case .missingPermission:
                    // 签名的回答：它认得我们
                    self.markReady()
                    return
                case .rejected, .failed, .notAllowedOnNetwork:
                    // 不认得我们（可能 Mac 那边撤销过）。没签名的拒绝谁都能伪造，所以不删钥匙，只是不说已连上，过一会儿再试。
                    self.publish { $0.connection = .notConnected }
                    // 不认这把钥匙的中心可能是撤销过的旧电脑：用待撤销的旧钥匙试一次（这次连接里每份只试一次）
                    if result == .rejected, let current = self.mac, current.identifier == central {
                        await self.runPendingUnpair(on: current)
                        guard !Task.isCancelled, self.mac?.identifier == central, !self.ready else { return }
                    }
                }
                let spent = Date().timeIntervalSince(started)
                if spent < Self.confirmRetry {
                    try? await Task.sleep(for: .seconds(Self.confirmRetry - spent))
                }
            }
        }
    }

    private func markReady() {
        let wasReady = ready
        ready = true
        confirmTask?.cancel()
        confirmTask = nil
        if !wasReady { Self.linkLog.info("link ready") }
        LinkTiming.mark(.linkReady)
        connectedSinceLaunch = true
        resetBackoff("ready")
        publish { $0.connection = .connected }
        if !wasReady { sendName() }
        // 蓝牙通了：网络让位
        evaluateNetwork()
    }

    /// 每次连上发一次手机名（protocol-v3 §1：≤ 60 字节，去掉首尾空白）。电脑拿去在「手机」页上显示
    private func sendName() {
        guard !sentNameThisLink else { return }
        sentNameThisLink = true
        let command = Self.nameCommand()
        Task { [weak self] in _ = await self?.sendSigned(command) }
    }

    private static func nameCommand() -> String {
        let raw = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = String(decoding: PairingCrypto.utf8Prefix(raw.isEmpty ? "iPhone" : raw, maxBytes: 60), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "name:" + trimmed
    }

    /// 电脑已经订阅着发件箱、却先写进来了（后台时订阅事件没把 App 叫醒，见 Mac 端 scheduleIdentifyNudge）：
    /// 照「订阅上了」处理——记下这台电脑、开始确认。之后这条写入若是验过签名的消息，noteVerifiedFromMac 马上标记连上
    private func adoptSubscribedComputer(_ central: CBCentral) {
        guard isPaired, !replacing, mac == nil,
              outbox?.subscribedCentrals?.contains(where: { $0.identifier == central.identifier }) == true else { return }
        Self.linkLog.info("computer wrote before its subscription was seen: adopting it")
        mac = central
        macEverSubscribed = true
        ready = false
        sentNameThisLink = false
        pendingTried[central.identifier] = nil
        assembler.reset()
        startConfirmLink(reason: "write before subscribe")
    }

    /// 收到 Mac 验过签名的消息（收据 / 状态 / 问询）：它一定认得我们，算已连上
    private func noteVerifiedFromMac(_ what: String) {
        guard isPaired, mac != nil, !ready else { return }
        Self.linkLog.info("verified \(what, privacy: .public) from the computer: marking ready")
        markReady()
    }

    private func forgetLocally() {
        isPaired = false
        ready = false
        lastStateSeq = 0
        lastAwakeSeq = 0
        lastAntiPeepSeq = 0
        finishCover(.unavailable)
        finishLift(.unavailable)
        awaitingLiftOpen = false
        stopNetwork()
        // 上次的样子是那台电脑的：不配对了就不留
        LastKnownStore.standard.clear()
        publish {
            $0.connection = .notPaired
            $0.macName = nil
            $0.keepAwake = nil
            $0.antiPeep = nil
        }
    }

    // MARK: - 收尾

    private func finishReply(_ reply: Reply) {
        replyTimeout?.cancel()
        replyTimeout = nil
        let cont = pendingReply
        pendingReply = nil
        cont?.resume(returning: reply)
    }

    private func finishAck(_ counter: UInt64, _ result: AckResult) {
        guard let pending = pendingAcks.removeValue(forKey: counter) else { return }
        networkAckCounters.remove(counter)
        pending.timeout.cancel()
        pending.cont.resume(returning: result)
    }

    private func finishAllAcks(_ result: AckResult) {
        for counter in Array(pendingAcks.keys) { finishAck(counter, result) }
    }

    private func finishLift(_ outcome: LiftOutcome) {
        liftTimeout?.cancel()
        liftTimeout = nil
        let pending = pendingLift
        pendingLift = nil
        pending?.cont.resume(returning: outcome)
    }

    private func finishCover(_ outcome: CoverOutcome) {
        coverTimeout?.cancel()
        coverTimeout = nil
        let cont = pendingCover
        pendingCover = nil
        cont?.resume(returning: outcome)
    }

    // MARK: - 收发

    private func send(_ message: Data) {
        guard let mac else { return }
        send(message, to: mac)
    }

    private func send(_ message: Data, to central: CBCentral) {
        let chunks = PairingFraming.chunks(message, maxChunk: central.maximumUpdateValueLength)
        sendQueue.append(contentsOf: chunks.map { (central, $0) })
        pump()
    }

    private func dropQueued(for central: CBCentral) {
        sendQueue.removeAll { $0.central.identifier == central.identifier }
    }

    private func pump() {
        guard let manager, let outbox else { sendQueue.removeAll(); return }
        while let item = sendQueue.first {
            guard manager.updateValue(item.chunk, for: outbox, onSubscribedCentrals: [item.central]) else { return }
            sendQueue.removeFirst()
        }
    }

    private func receive(_ message: Data, from central: CBCentral) {
        switch PairingCrypto.kind(of: message) {
        case .pairResponse, .pairReject, .pairAccepted:
            // 换电脑时配对的回话只认新电脑那条线（见 receivePairing）
            guard !replacing else { return }
            finishReply(.message(message))
        case .ack:
            guard let ack = try? PairingCrypto.Ack(decoding: message),
                  ack.phoneID == PhoneKeychain.phoneID() else { return }
            // 在回待撤销那条 unpair 的：只给撤销流程
            if handlePendingAttemptAck(ack, from: central) { return }
            handleAckFromComputer(ack, via: .bluetooth)
        case .state:
            applyState(message, via: .bluetooth)
        case .keepAwakeState:
            applyKeepAwake(message, via: .bluetooth)
        case .antiPeepState:
            applyAntiPeep(message, via: .bluetooth)
        case .poll:
            answerPoll(message)
        case .liftResult:
            guard let record = PhoneKeychain.loadLink(),
                  let result = PairingCrypto.openLiftResult(message, phoneID: PhoneKeychain.phoneID(),
                                                            key: SymmetricKeyBox(record.key).key) else { return }
            Self.liftLog.info("lift result from Mac: status \(result.status.rawValue), counter \(result.counter)")
            if result.status == .lifted {
                if snapshot.phase == .closed {
                    awaitingLiftOpen = true
                } else {
                    publish { $0.phoneLiftCount += 1 }
                }
            }
            if let pending = pendingLift, pending.sentCounter == result.counter {
                switch result.status {
                case .lifted:
                    // 等 Mac 的「开着」状态到了再算撤下（界面要跟着 Mac 的回报走）
                    if snapshot.phase != .closed { finishLift(.lifted) }
                case .tooFar: finishLift(.tooFar)
                case .refused: finishLift(.refused)
                case .notCovered:
                    // Mac 签名说幕布本来就没盖着：界面跟着改成「没盖上」
                    publish { $0.phase = .open }
                    finishLift(.notCovered)
                }
            }
        case .revoke:
            guard let record = PhoneKeychain.loadLink(),
                  PairingCrypto.verifyRevoke(message, phoneID: PhoneKeychain.phoneID(),
                                             key: SymmetricKeyBox(record.key).key) else {
                // 也许是旧电脑用旧钥匙签的撤销：那份待撤销就可以删了
                handlePendingRevoke(message, from: central)
                return
            }
            revokedByComputer()
        default:
            break
        }
    }

    // MARK: - 蓝牙和网络共用的处理（电脑发来、已经是这条路上收到的）

    /// 电脑的收据。via == .bluetooth 时和以前完全一样；网络来的已经被 PhoneNetClient 验过「对得上一条等着的命令」
    private func handleAckFromComputer(_ ack: PairingCrypto.Ack, via path: LinkPath) {
        // verifyAck 对签名的 0、4、5 都会过：都证明电脑认得我们
        let verified = PhoneKeychain.loadLink().map {
            PairingCrypto.verifyAck(ack, key: SymmetricKeyBox($0.key).key)
        } == true
        // 晚到的收据（前一次 ping 的）也证明电脑认得我们（网络的「已连上」由 PhoneNetClient 的 ready 说了算）
        if verified, path == .bluetooth { noteVerifiedFromMac("ack") }
        guard pendingAcks[ack.counter] != nil else { return }
        if verified {
            switch ack.status {
            case .missingPermission: finishAck(ack.counter, .missingPermission)
            case .notAllowedOnNetwork: finishAck(ack.counter, .notAllowedOnNetwork)
            default: finishAck(ack.counter, .ok)
            }
        } else {
            finishAck(ack.counter, ack.status == .unknownOrBadSignature ? .rejected : .failed)
        }
    }

    private func applyState(_ message: Data, via path: LinkPath) {
        guard let record = PhoneKeychain.loadLink(),
              let state = PairingCrypto.openState(message, phoneID: PhoneKeychain.phoneID(),
                                                  key: SymmetricKeyBox(record.key).key),
              state.seq > lastStateSeq else { return }
        if path == .bluetooth { noteVerifiedFromMac("state") }
        lastStateSeq = state.seq
        let stateNow = Date()
        lastStateAt = stateNow
        // 电脑签名报来的幕布状态：记下来，下次打开 App 第一帧当「上次」用（节流在 LastKnownStore）
        LastKnownStore.standard.notePhase(closed: state.closed, at: stateNow)
        let liftedByUs = !state.closed && awaitingLiftOpen
        if state.closed || liftedByUs { awaitingLiftOpen = false }
        publish {
            $0.phase = state.closed ? .closed : .open
            if liftedByUs { $0.phoneLiftCount += 1 }
        }
        if state.closed { finishCover(.covered) } else { finishLift(.lifted) }
    }

    private func applyKeepAwake(_ message: Data, via path: LinkPath) {
        guard let record = PhoneKeychain.loadLink(),
              let report = PairingCrypto.openKeepAwakeState(message, phoneID: PhoneKeychain.phoneID(),
                                                            key: SymmetricKeyBox(record.key).key),
              report.seq > lastAwakeSeq else { return }
        if path == .bluetooth { noteVerifiedFromMac("keep-awake state") }
        lastAwakeSeq = report.seq
        lastAwakeAt = Date()
        guard let state = KeepAwakeState(mode: report.mode, endsAt: report.endsAt, appName: report.appName) else {
            Self.linkLog.info("keep-awake state: unknown mode \(report.mode); ignored")
            return
        }
        publish { $0.keepAwake = state }
    }

    private func applyAntiPeep(_ message: Data, via path: LinkPath) {
        guard let record = PhoneKeychain.loadLink(),
              let report = PairingCrypto.openAntiPeepState(message, phoneID: PhoneKeychain.phoneID(),
                                                           key: SymmetricKeyBox(record.key).key),
              report.seq > lastAntiPeepSeq else { return }
        if path == .bluetooth { noteVerifiedFromMac("anti-peep state") }
        lastAntiPeepSeq = report.seq
        guard let state = AntiPeepState(mode: report.mode, pauseEndsAt: report.pauseEndsAt) else {
            Self.linkLog.info("anti-peep state: unknown mode \(report.mode); ignored")
            return
        }
        publish { $0.antiPeep = state }
    }

    /// 电脑用现在的钥匙签了撤销通知：钥匙删掉，界面回到没配对
    private func revokedByComputer() {
        PhoneKeychain.deleteLink()
        forgetLocally()
        onRevoked?()
    }

    /// 换电脑时，新电脑发来的：只认配对回话和那条 ping 的收据（用内存里的新钥匙验）
    private func receivePairing(_ message: Data) {
        switch PairingCrypto.kind(of: message) {
        case .pairResponse, .pairReject, .pairAccepted:
            finishReply(.message(message))
        case .ack:
            guard let ack = try? PairingCrypto.Ack(decoding: message),
                  let pending = pendingStagedAck, ack.counter == pending.counter,
                  ack.phoneID == PhoneKeychain.phoneID(), let record = stagedRecord else { return }
            finishStagedAck(ack.status == .accepted
                            && PairingCrypto.verifyAck(ack, key: SymmetricKeyBox(record.key).key))
        default:
            break
        }
    }

    // MARK: - 待撤销（protocol-v3 §5；怎么认旧电脑见 PendingUnpair.swift）

    /// 旁路中心发来的：只认撤销那一条的收据、以及旧钥匙签的 Revoke
    private func receiveSide(_ message: Data, from central: CBCentral) {
        switch PairingCrypto.kind(of: message) {
        case .ack:
            guard let ack = try? PairingCrypto.Ack(decoding: message), ack.phoneID == PhoneKeychain.phoneID() else { return }
            _ = handlePendingAttemptAck(ack, from: central)
        case .revoke:
            handlePendingRevoke(message, from: central)
        default:
            break
        }
    }

    private func handlePendingAttemptAck(_ ack: PairingCrypto.Ack, from central: CBCentral) -> Bool {
        guard let attempt = pendingAttempts[central.identifier],
              let outcome = PendingUnpairBook.classify(ack, counter: attempt.counter,
                                                       phoneID: PhoneKeychain.phoneID(), key: attempt.key) else { return false }
        finishPendingAttempt(central.identifier, outcome)
        return true
    }

    private func handlePendingRevoke(_ message: Data, from central: CBCentral) {
        let book = PhoneKeychain.loadPendingUnpair()
        guard let record = book.recordVerifying(revoke: message, phoneID: PhoneKeychain.phoneID()) else { return }
        Self.linkLog.info("pending unpair: signed revoke from the old computer; record removed")
        PhoneKeychain.removePendingUnpair(record.id)
        if pendingAttempts[central.identifier]?.recordID == record.id {
            finishPendingAttempt(central.identifier, .revoked)
        }
        pendingCleared()
    }

    private func finishPendingAttempt(_ central: UUID, _ outcome: PendingUnpairOutcome) {
        guard let attempt = pendingAttempts.removeValue(forKey: central) else { return }
        attempt.timeout.cancel()
        attempt.cont.resume(returning: outcome)
    }

    private func finishAllPendingAttempts() {
        for id in Array(pendingAttempts.keys) { finishPendingAttempt(id, .noAnswer) }
    }

    /// 这台中心还连着（是现在的 mac，或者旁路）
    private func isAttached(_ central: UUID) -> Bool {
        mac?.identifier == central || sideCentrals[central] != nil
    }

    private func kickPendingUnpair(on central: CBCentral, trusted: UUID? = nil) {
        guard PhoneKeychain.hasPendingUnpair, !pendingRunning.contains(central.identifier) else { return }
        Task { [weak self] in await self?.runPendingUnpair(on: central, trusted: trusted) }
    }

    /// 在这台中心上把还没试过的待撤销一份份试过去。trusted = 已知这台就是它的旧电脑（刚用那把钥匙确认过）
    private func runPendingUnpair(on central: CBCentral, trusted: UUID? = nil) async {
        let cid = central.identifier
        guard !pendingRunning.contains(cid) else { return }
        pendingRunning.insert(cid)
        defer { pendingRunning.remove(cid) }
        while isAttached(cid) {
            // 配对进行中，那条线上不插别的
            if pairingActive, mac?.identifier == cid { return }
            // 现在配着的那台（用现在的钥匙确认过）：绝不往它身上试旧钥匙
            if isPaired, ready, mac?.identifier == cid { return }
            var candidates = PhoneKeychain.loadPendingUnpair()
                .candidates(forCentral: cid.uuidString, alreadyTried: pendingTried[cid, default: []])
            if let trusted, let index = candidates.firstIndex(where: { $0.id == trusted }) {
                candidates.insert(candidates.remove(at: index), at: 0)
            }
            guard let next = candidates.first else { return }
            pendingTried[cid, default: []].insert(next.id)
            let outcome = await sendPendingUnpair(next.id, to: central)
            // trusted 那份：这台中心就是它的旧电脑，按记录里的标识算
            let who = next.id == trusted ? next.macIdentifier : cid.uuidString
            let delete = PendingUnpairBook.shouldDelete(outcome, record: next, central: who)
            Self.linkLog.info("pending unpair on \(cid.uuidString, privacy: .public): \(String(describing: outcome), privacy: .public)\(delete ? "; record removed" : "")")
            if delete {
                PhoneKeychain.removePendingUnpair(next.id)
                pendingCleared()
            }
            guard PendingUnpairBook.continuesAfter(outcome) else { return }
        }
    }

    /// 用那份旧钥匙签一条 unpair（计数先写进钥匙串）发给这台中心，等它回答（最多 6 秒）
    private func sendPendingUnpair(_ id: UUID, to central: CBCentral) async -> PendingUnpairOutcome {
        guard let reserved = PhoneKeychain.reservePendingCounter(id),
              let data = PairingCrypto.sealCommand("unpair", phoneID: PhoneKeychain.phoneID(), counter: reserved.counter,
                                                   key: SymmetricKeyBox(reserved.record.key).key) else { return .other }
        let cid = central.identifier
        finishPendingAttempt(cid, .noAnswer)
        return await withCheckedContinuation { cont in
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.finishPendingAttempt(cid, .noAnswer)
            }
            pendingAttempts[cid] = PendingAttempt(recordID: id, key: reserved.record.key, counter: reserved.counter,
                                                  cont: cont, timeout: timeout)
            send(data, to: central)
        }
    }

    /// 删掉了一份：都删完了、广播又只是为它开的，就停
    private func pendingCleared() {
        guard !PhoneKeychain.hasPendingUnpair else { return }
        Self.linkLog.info("pending unpair: none left")
        if quietOnly, !isPaired { stopQuietAdvertising() }
    }

    /// 旁路：不是现在这台、也不是来配对的那台，又有待撤销的，就记下来试一试；否则照旧不理
    private func attachSide(_ central: CBCentral) {
        guard PhoneKeychain.hasPendingUnpair else { return }
        if sideCentrals[central.identifier] == nil {
            sideCentrals[central.identifier] = SideCentral(central)
            pendingTried[central.identifier] = nil
        }
        kickPendingUnpair(on: central)
    }

    /// 「现在撤下」没撤下来：用签名的 ping 让 Mac 再报一次幕布状态（老 Mac 也这样回）
    func requestState() {
        guard mac != nil, ready, isPaired else { return }
        Self.liftLog.info("asking the Mac for the curtain state")
        Task { [weak self] in _ = await self?.sendSigned("ping") }
    }

    /// Mac 的问询：签名验过才回。此刻解锁着没有，当场看系统的 isProtectedDataAvailable
    private func answerPoll(_ message: Data) {
        let phoneID = PhoneKeychain.phoneID()
        guard isPaired, let record = PhoneKeychain.loadLink(),
              let nonce = PairingCrypto.openPoll(message, phoneID: phoneID, key: SymmetricKeyBox(record.key).key) else {
            Self.liftLog.info("poll ignored: not paired or bad signature")
            return
        }
        noteVerifiedFromMac("poll")
        // 面容还在验：这条问询先不回答，nonce 留给面容通过后的 LiftNow（不回答的 nonce 到点就在 Mac 那边作废）
        if let at = liftPreparedAt, Date().timeIntervalSince(at) > Self.preparedLiftMaxAge { cancelPreparedLift() }
        if pendingLift == nil, liftPreparedAt != nil {
            preparedLiftNonce = (nonce, Date())
            Self.liftLog.info("poll kept for lift-now while Face ID runs")
            return
        }
        guard let reserved = PhoneKeychain.reserveNextCounter() else { return }
        let key = SymmetricKeyBox(reserved.record.key).key
        // 「现在撤下」不看「走近撤下」开关
        if let pending = pendingLift, pending.sentCounter == nil,
           let data = PairingCrypto.sealLiftNow(nonce: nonce, phoneID: phoneID, counter: reserved.counter, key: key) {
            pendingLift = (reserved.counter, pending.cont)
            Self.liftLog.info("poll answered with lift-now, counter \(reserved.counter)")
            send(data)
            return
        }
        let status: PairingCrypto.PresenceStatus
        if !LiftSetting.isOn {
            status = .off
        } else {
            status = UIApplication.shared.isProtectedDataAvailable ? .unlocked : .locked
        }
        guard let data = PairingCrypto.sealPresence(status, nonce: nonce, phoneID: phoneID,
                                                    counter: reserved.counter, key: key) else { return }
        Self.liftLog.info("poll answered: status \(status.rawValue), counter \(reserved.counter)")
        send(data)
    }

    // MARK: - 走网络

    /// 现在说话走哪条路：蓝牙通了永远蓝牙，否则网络（ready 了的），都没有就 nil
    private var activePath: LinkPath? {
        guard isPaired else { return nil }
        return NetworkLinkPlan.path(bleReady: mac != nil && ready, networkReady: net.isReady)
    }

    /// 发一条签名命令：蓝牙通了走蓝牙（和以前一样），否则走网络
    private func sendCommand(_ command: String, ackSeconds: Double = 6) async -> AckResult {
        if mac != nil, ready { return await sendSigned(command, ackSeconds: ackSeconds) }
        return await sendSignedOverNetwork(command, ackSeconds: ackSeconds)
    }

    /// 走网络发：PhoneNetClient 把命令包上 nonce 发出去；每条命令的收据后电脑才再给一个 nonce，没有就等一会儿。
    /// 收据（含 Ack 5）经 receiveFromNetwork 了结；等不到就是 .failed。登记等收据必须在发出去的同一刻（回调里）做。
    private func sendSignedOverNetwork(_ command: String, ackSeconds: Double) async -> AckResult {
        let deadline = Date().addingTimeInterval(Self.netNonceWaitSeconds)
        let started = Date()
        var pinged = false
        while true {
            guard isPaired, net.isReady else { return .failed }
            var needNonce = false
            let result: AckResult = await withCheckedContinuation { cont in
                net.send(command) { [weak self] sent in
                    guard let self else { cont.resume(returning: .failed); return }
                    switch sent {
                    case .sent(let counter):
                        self.networkAckCounters.insert(counter)
                        let timeout = Task { [weak self] in
                            try? await Task.sleep(for: .seconds(ackSeconds))
                            guard !Task.isCancelled else { return }
                            self?.finishAck(counter, .failed)
                        }
                        self.pendingAcks[counter] = (cont, timeout)
                    case .noNonce:
                        needNonce = true
                        cont.resume(returning: .failed)
                    case .notReady, .unavailable:
                        cont.resume(returning: .failed)
                    }
                }
            }
            guard needNonce, Date() < deadline else { return result }
            // 一秒还没等到 nonce：发一条 ping 让电脑再给一个
            if !pinged, Date().timeIntervalSince(started) > 1 {
                pinged = true
                net.ping()
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// 网络客户端发来的（已验过签名、新鲜、对得上等着的命令）：和蓝牙走同一套处理。
    /// 只认收据 / 状态 / 保持唤醒 / 撤销通知；别的（Poll → Presence、撤下）网络上根本不处理
    private func receiveFromNetwork(_ message: Data) {
        guard isPaired else { return }
        switch PairingCrypto.kind(of: message) {
        case .ack:
            guard let ack = try? PairingCrypto.Ack(decoding: message), ack.phoneID == PhoneKeychain.phoneID() else { return }
            handleAckFromComputer(ack, via: .network)
        case .state:
            applyState(message, via: .network)
        case .keepAwakeState:
            applyKeepAwake(message, via: .network)
        case .antiPeepState:
            applyAntiPeep(message, via: .network)
        case .revoke:
            guard let record = PhoneKeychain.loadLink(),
                  PairingCrypto.verifyRevoke(message, phoneID: PhoneKeychain.phoneID(),
                                             key: SymmetricKeyBox(record.key).key) else { return }
            revokedByComputer()
        default:
            break
        }
    }

    private func networkStateChanged(_ state: PhoneNetClient.State) {
        // 已经停了（stop 的回声、蓝牙让位之后）：不理，免得把「失败」冲掉
        guard netRunning else { return }
        let wasReady = netWasReady
        netWasReady = state == .ready
        netStatus = NetworkLinkPlan.status(client: state, previous: netStatus)
        if state == .ready, !wasReady {
            Self.linkLog.info("network path ready")
            LinkTiming.mark(.networkReady)
            connectedSinceLaunch = true
            sendNameOverNetwork()
        }
        if wasReady, state != .ready {
            // 网络断了：等着的网络命令了结；蓝牙没通就是「没连上」
            Self.linkLog.info("network path lost")
            sentNameThisNetLink = false
            for counter in Array(networkAckCounters) { finishAck(counter, .failed) }
            if mac == nil || !ready { finishCover(.unavailable) }
        }
        publish { _ in }
        // 用户刚存的那次试连：连上或失败一次就算完成，看蓝牙在不在再决定留不留
        var failedOnce = false
        if case .waiting = state { failedOnce = true }
        if netForce, state == .ready || failedOnce {
            netForce = false
            evaluateNetwork(keepFailed: failedOnce)
        }
    }

    private func sendNameOverNetwork() {
        guard !sentNameThisNetLink else { return }
        sentNameThisNetLink = true
        let command = Self.nameCommand()
        Task { [weak self] in _ = await self?.sendSignedOverNetwork(command, ackSeconds: 6) }
    }

    /// 该不该开网络、开不开：按 NetworkLinkPlan 的规则。蓝牙状态 / 前后台 / 地址变了都调一次，可重复调
    private func evaluateNetwork(keepFailed: Bool = false) {
        netEvalTask?.cancel()
        netEvalTask = nil
        let address = NetworkAddress.load()
        let bleReady = mac != nil && ready
        // 快捷指令 / 语音正在跑、而且允许走网络：当作前台，也不等那 5 秒（见 beginIntentSession）
        let intentNetwork = intentSessions.values.contains(true)
        let foreground = inForeground || intentNetwork
        if bleReady || !foreground || !isPaired {
            bleWaitSince = nil
        } else if bleWaitSince == nil {
            bleWaitSince = Date()
        }
        var decision = NetworkLinkPlan.decide(
            paired: isPaired, hasAddress: address != nil, foreground: foreground, bleReady: bleReady,
            waited: intentNetwork ? NetworkLinkPlan.bleGrace : (bleWaitSince.map { Date().timeIntervalSince($0) } ?? 0),
            running: netRunning,
            grace: NetworkLinkPlan.grace(connectedSinceLaunch: connectedSinceLaunch))
        if netForce, isPaired, address != nil, inForeground { decision = .run }
        switch decision {
        case .run:
            if let address { startNetwork(address) }
        case .stop:
            // 蓝牙刚通、网络上还有命令在等收据：让它们先了结（最多 6 秒），别把「已经发出去的盖上」说成没回应。
            // 新命令已经走蓝牙了（activePath 蓝牙优先）
            if bleReady, foreground, isPaired, netRunning, !networkAckCounters.isEmpty {
                netEvalTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return }
                    self?.evaluateNetwork()
                }
            } else {
                stopNetwork(keepFailed: keepFailed)
            }
        case .wait(let seconds):
            netEvalTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds + 0.05))
                guard !Task.isCancelled else { return }
                self?.evaluateNetwork()
            }
        }
    }

    private func startNetwork(_ address: NetworkAddress) {
        if netRunning, netAddressInUse == address { return }
        Self.linkLog.info("network client start")
        netRunning = true
        netAddressInUse = address
        netWasReady = false
        sentNameThisNetLink = false
        netStatus = .trying
        net.start(host: address.host, port: address.port)
        publish { _ in }
    }

    private func stopNetwork(keepFailed: Bool = false) {
        netEvalTask?.cancel()
        netEvalTask = nil
        let wasRunning = netRunning
        if wasRunning {
            Self.linkLog.info("network client stop")
            net.stop()
        }
        netRunning = false
        netAddressInUse = nil
        netWasReady = false
        sentNameThisNetLink = false
        for counter in Array(networkAckCounters) { finishAck(counter, .failed) }
        let next: NetworkStatus = keepFailed && netStatus == .failed ? .failed : .none
        if netStatus != next || wasRunning {
            netStatus = next
            publish { _ in }
        }
    }

    /// 前台 / 后台：进后台关网络（iOS 会挂起 TCP），回前台重新算
    func setForeground(_ isForeground: Bool) {
        guard inForeground != isForeground else { return }
        inForeground = isForeground
        evaluateNetwork()
    }

    /// 地址存了 / 改了 / 清了。connectNow：用户刚存，不等蓝牙，马上试一次
    func networkAddressChanged(connectNow: Bool) {
        netForce = connectNow && NetworkAddress.load() != nil
        // 地址变了（或再存一次）：旧的连接作废，重新来
        stopNetwork()
        evaluateNetwork()
    }

    // MARK: - 快捷指令 / 语音（App Intents，见 CurtainIntentCore.swift）

    /// 正在跑的快捷指令：token → 它要不要网络。App 在后台时没有这个就不走网络；有了：蓝牙没通就马上开网络
    /// （不等 5 秒，后台也开），结束时 endIntentSession 再算一遍，后台的就关掉。蓝牙那一路一点没动。
    private var intentSessions: [UUID: Bool] = [:]

    func beginIntentSession(allowNetwork: Bool) -> UUID {
        let token = UUID()
        intentSessions[token] = allowNetwork
        Self.linkLog.info("intent session start (network \(allowNetwork ? "allowed" : "not needed", privacy: .public), app foreground \(self.inForeground, privacy: .public))")
        if allowNetwork { evaluateNetwork() }
        return token
    }

    func endIntentSession(_ token: UUID) {
        guard let allowedNetwork = intentSessions.removeValue(forKey: token) else { return }
        Self.linkLog.info("intent session end")
        if allowedNetwork { evaluateNetwork() }
    }

    /// 「预览幕布」：签名命令 preview，只走蓝牙（网络白名单里没有它），等电脑签名的收据。
    /// 电脑不会为预览报状态，所以最多只能说到「电脑收到了」
    func previewNow() async -> PreviewOutcome {
        guard mac != nil, ready, isPaired, activePath == .bluetooth else { return .unavailable }
        Self.linkLog.info("preview command")
        switch await sendSigned("preview", ackSeconds: 5) {
        case .ok: return .received
        case .failed: return .timedOut
        case .missingPermission, .notAllowedOnNetwork, .rejected: return .refused
        }
    }

    // MARK: - 内部

    private func publish(_ change: (inout CurtainSnapshot) -> Void) {
        var next = snapshot
        change(&next)
        // 路径跟着现状走（蓝牙优先）；网络通着、蓝牙没通就是「已连上 · 网络」
        let path = activePath
        if path == .network {
            next.connection = .connected
        } else if path == nil, snapshot.path == .network, next.connection == .connected {
            // 网络刚断：不再是已连上
            let btOff = manager.map { [.poweredOff, .unauthorized, .unsupported].contains($0.state) } ?? false
            next.connection = !isPaired ? .notPaired : (btOff ? .bluetoothOff : .notConnected)
        }
        next.path = path
        next.networkStatus = isPaired ? netStatus : .none
        guard next != snapshot else { return }
        noteLastKnown(from: snapshot.connection, to: next.connection)
        snapshot = next
        onSnapshotChange?(next)
    }

    /// 「上次连上」：刚连上写一次，连着时按节流刷新，断开那一刻再写一次。不配对时不写
    private func noteLastKnown(from old: CurtainConnection, to new: CurtainConnection) {
        guard isPaired else { return }
        let now = Date()
        if new == .connected {
            if old == .connected {
                LastKnownStore.standard.touch(at: now)
            } else {
                LastKnownStore.standard.noteConnected(at: now)
            }
        } else if old == .connected {
            LastKnownStore.standard.noteDisconnected(at: now)
        }
    }

    /// 加服务；广播等 didAdd 成功再开（不然电脑连上来会找不到服务）
    private func publishService() {
        guard let manager, manager.state == .poweredOn, serviceState == .none else { return }
        let outbox = CBMutableCharacteristic(type: Identity.outbox, properties: [.notify, .read],
                                             value: nil, permissions: [.readable])
        let inbox = CBMutableCharacteristic(type: Identity.inbox, properties: [.write],
                                            value: nil, permissions: [.writeable])
        let service = CBMutableService(type: Identity.service, primary: true)
        service.characteristics = [outbox, inbox]
        self.outbox = outbox
        self.inbox = inbox
        serviceState = .adding
        Self.linkLog.info("adding service")
        manager.add(service)
    }

    /// 唯一的入口：该广播（想广播、蓝牙开着）就确保服务加好了、在广播。连着电脑时也照样广播（Windows 靠广播量距离）
    private func ensureAdvertising(_ why: String) {
        guard wantsAdvertising, let manager, manager.state == .poweredOn else { return }
        switch serviceState {
        case .none:
            Self.linkLog.info("ensure advertising (\(why, privacy: .public)): service not added yet")
            publishService()
        case .adding:
            break
        case .added:
            startAdvertising(why)
        }
    }

    private func startAdvertising(_ why: String) {
        guard wantsAdvertising, let manager, manager.state == .poweredOn, serviceState == .added,
              !manager.isAdvertising else { return }
        Self.linkLog.info("start advertising (\(why, privacy: .public))")
        LinkTiming.mark(.advertisingStarted)
        manager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Identity.service],
            CBAdvertisementDataLocalNameKey: Identity.localName,
        ])
        // 广播（重新）开始：主屏重新算「等这台 Mac 来连…」
        publish { $0.waitEpoch += 1 }
    }

    /// 「想广播」告诉界面
    private func publishAdvertising() {
        let on = wantsAdvertising
        publish { $0.isAdvertising = on }
    }

    /// Mac 订阅上又在握手 / 身份确认之前断了。配过对时只算配着的那台电脑（别的电脑来连又走不算）
    private func noteEarlyDrop(_ central: CBCentral) {
        if isPaired, let paired = PhoneKeychain.loadLink()?.macIdentifier, central.identifier.uuidString != paired {
            Self.linkLog.info("early drop from another computer; not counted")
            return
        }
        consecutiveFailures += 1
        Self.linkLog.info("early drop \(self.consecutiveFailures)/\(Self.maxEarlyDrops)")
        guard consecutiveFailures >= Self.maxEarlyDrops, !gaveUp else { return }
        // 不停广播：手机在后台会被挂起，停了就没有计时器能把它叫醒。只记下来，退避交给电脑
        Self.linkLog.info("\(self.consecutiveFailures) early drops in a row; still advertising (computer backs off)")
        gaveUp = true
        publish { $0.gaveUpConnecting = true }
    }
}

/// 钥匙串里存的是原始字节，用的时候包成 SymmetricKey
private struct SymmetricKeyBox {
    let key: SymmetricKey
    init(_ data: Data) { key = SymmetricKey(data: data) }
}

// MARK: - CBPeripheralManagerDelegate

extension BLECurtainLink: @preconcurrency CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            LinkTiming.mark(.poweredOn)
            if snapshot.connection == .bluetoothOff {
                publish { $0.connection = self.isPaired ? .notConnected : .notPaired }
            }
            resetBackoff("bluetooth on")
            // 蓝牙开 / 重置之后，之前加的服务已经没了：一律重加（只有刚从状态恢复、中间没重置过的才留着）
            if restoredServiceValid, serviceState == .added {
                Self.linkLog.info("bluetooth on: keeping restored service")
            } else if serviceState != .adding {
                Self.linkLog.info("bluetooth on: re-adding service")
                peripheral.removeAllServices()
                serviceState = .none
            }
            restoredServiceValid = false
            ensureAdvertising("bluetooth on")
        case .resetting, .poweredOff, .unauthorized, .unsupported:
            Self.linkLog.info("bluetooth state \(peripheral.state.rawValue): full reset")
            resetForBluetoothLoss()
            // 重置中只是一下子，界面不说「蓝牙关了」；但该断的一样断
            if peripheral.state == .resetting {
                if isPaired, snapshot.connection == .connected { publish { $0.connection = .notConnected } }
            } else {
                publish { $0.connection = .bluetoothOff }
            }
        default:
            break
        }
    }

    /// 蓝牙重置 / 关掉：系统已经把服务和订阅都扔了。本地全清：服务、电脑、待发、等着的回执都马上了结
    private func resetForBluetoothLoss() {
        cancelPreparedLift()
        serviceState = .none
        restoredServiceValid = false
        outbox = nil
        inbox = nil
        addRetryTask?.cancel()
        addRetryTask = nil
        confirmTask?.cancel()
        confirmTask = nil
        mac = nil
        ready = false
        sendQueue.removeAll()
        assembler.reset()
        if pairingCentral != nil {
            pairingCentral = nil
            pairingAssembler.reset()
        }
        finishStagedAck(false)
        finishReply(.disconnected)
        finishAllAcks(.failed)
        finishCover(.unavailable)
        finishLift(.unavailable)
        awaitingLiftOpen = false
        sideCentrals.removeAll()
        pendingTried.removeAll()
        finishAllPendingAttempts()
        // 蓝牙没了：网络（有地址的话）等 5 秒后顶上
        evaluateNetwork()
    }

    /// 系统把 App 叫回来时（状态恢复），把之前加过的服务和订阅着的 Mac 接回来
    /// 恢复回来的状态里没有我们的服务时也不能直接返回：系统可能还留着上次的（溢出区）广播，GATT 里却没有服务，
    /// 电脑连上来只看到「service not found」，一直撤不了幕布（2026-12-17 实测）。照样标记要广播，poweredOn 时重加服务
    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] ?? []
        for characteristic in services.first(where: { $0.uuid == Identity.service })?.characteristics ?? [] {
            guard let c = characteristic as? CBMutableCharacteristic else { continue }
            if c.uuid == Identity.outbox { outbox = c }
            if c.uuid == Identity.inbox { inbox = c }
        }
        serviceState = outbox != nil && inbox != nil ? .added : .none
        restoredServiceValid = serviceState == .added
        wantsAdvertising = true
        publishAdvertising()
        startEnsureTimer()
        if let central = outbox?.subscribedCentrals?.first {
            mac = central
            macEverSubscribed = true
            if isPaired {
                startConfirmLink(reason: "restored")
            } else if let central = mac {
                kickPendingUnpair(on: central)
            }
        }
        Self.linkLog.info("state restored (service \(self.serviceState == .added ? "kept" : "missing"), subscribed \(self.mac != nil))")
        // 恢复完：该广播就广播（状态还没到 poweredOn 时，poweredOn 那里会再调一次）
        ensureAdvertising("restored")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard service.uuid == Identity.service else { return }
        if let error {
            serviceState = .none
            let delay = addBackoff.fail(at: Date())
            Self.linkLog.error("add service failed: \(error.localizedDescription, privacy: .public); retry in \(Int(delay))s")
            addRetryTask?.cancel()
            addRetryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.ensureAdvertising("add retry")
            }
            return
        }
        serviceState = .added
        addBackoff.reset()
        Self.linkLog.info("service added")
        LinkTiming.mark(.serviceAdded)
        startAdvertising("service added")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == Identity.outbox else { return }
        if central.identifier == pairingCentral?.identifier { return }
        LinkTiming.mark(.firstSubscribe)
        if sideCentrals[central.identifier] != nil {
            // 旁路中心重新订阅：新连接，撤销那一条再试一次
            pendingTried[central.identifier] = nil
            sideCentrals[central.identifier]?.assembler.reset()
            kickPendingUnpair(on: central)
            return
        }
        if central.identifier == mac?.identifier {
            // 同一台电脑又订阅了一次（它那边是一条新连接，要重新表明身份）：重新确认，不能不理
            pendingTried[central.identifier] = nil
            guard isPaired, !replacing else {
                if !isPaired, !pairingActive { kickPendingUnpair(on: central) }
                return
            }
            Self.linkLog.info("same computer subscribed again: re-confirming link")
            ready = false
            sentNameThisLink = false
            assembler.reset()
            startConfirmLink(reason: "re-subscribe")
            evaluateNetwork()
            return
        }
        if isPaired && replacing {
            // 换电脑：原来那台（认得它的标识、且现在没连着）照常接回来；别的电脑就是来配对的
            let isOldComputer = mac == nil && central.identifier.uuidString == PhoneKeychain.loadLink()?.macIdentifier
            if !isOldComputer {
                if pairingCentral == nil {
                    pairingCentral = central
                    pairingEverSubscribed = true
                    pairingAssembler.reset()
                } else {
                    attachSide(central)
                }
                return
            }
        } else if isPaired && ready && mac != nil {
            // 已经和配着的那台连好了：别的电脑来连不顶掉现在的连接；有待撤销的就当旁路试一试，否则不理
            attachSide(central)
            return
        }
        if let old = mac { dropQueued(for: old) }
        mac = central
        macEverSubscribed = true
        ready = false
        sentNameThisLink = false
        pendingTried[central.identifier] = nil
        assembler.reset()
        if isPaired {
            startConfirmLink(reason: "subscribe")
        } else if !pairingActive {
            // 没配着：来连的可能是撤销过的旧电脑
            kickPendingUnpair(on: central)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == Identity.outbox else { return }
        if central.identifier == pairingCentral?.identifier {
            // 来配对的新电脑走了：这次换电脑失败，原来那台不受影响
            dropQueued(for: central)
            pairingCentral = nil
            pairingAssembler.reset()
            finishReply(.disconnected)
            finishStagedAck(false)
            return
        }
        if sideCentrals[central.identifier] != nil {
            if let still = outbox?.subscribedCentrals, still.contains(where: { $0.identifier == central.identifier }) { return }
            sideCentrals[central.identifier] = nil
            pendingTried[central.identifier] = nil
            finishPendingAttempt(central.identifier, .noAnswer)
            dropQueued(for: central)
            return
        }
        guard central.identifier == mac?.identifier else {
            dropQueued(for: central)
            return
        }
        // 电脑那边有两条连接、悄悄关掉多的那条时，这里也会来一次退订；它还订阅着就不算断
        if let still = outbox?.subscribedCentrals, still.contains(where: { $0.identifier == central.identifier }) {
            Self.linkLog.info("computer unsubscribed but is still subscribed (duplicate link closed); keeping link")
            return
        }
        let wasReady = ready
        let triedPending = pendingTried[central.identifier] != nil
        pendingTried[central.identifier] = nil
        finishPendingAttempt(central.identifier, .noAnswer)
        mac = nil
        ready = false
        confirmTask?.cancel()
        confirmTask = nil
        dropQueued(for: central)
        assembler.reset()
        Self.linkLog.info("computer unsubscribed (ready \(wasReady))")
        // 收下撤销那一条就断开的旧电脑不算早断
        if !wasReady, !triedPending { noteEarlyDrop(central) }
        ensureAdvertising("unsubscribed")
        // 断了：手机不知道 Mac 在不在，只说「没连上」；主屏从这一刻重新等 20 秒
        publish {
            $0.connection = self.isPaired ? .notConnected : .notPaired
            $0.waitEpoch += 1
        }
        // 换电脑时原来那台断了，不影响正在跟新电脑配的那一轮
        if !replacing { finishReply(.disconnected) }
        finishAllAcks(.failed)
        finishCover(.unavailable)
        finishLift(.unavailable)
        awaitingLiftOpen = false
        // 蓝牙断了：网络（有地址的话）等 5 秒后顶上
        evaluateNetwork()
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        pump()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        // 发件箱只走通知；直接读给空值
        guard request.characteristic.uuid == Identity.outbox else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        request.value = Data()
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        guard requests.allSatisfy({ $0.characteristic.uuid == Identity.inbox }) else {
            peripheral.respond(to: first, withResult: .requestNotSupported)
            return
        }
        // 一组请求要一起回一次（回第一条）
        peripheral.respond(to: first, withResult: .success)
        for request in requests {
            guard let chunk = request.value else { continue }
            let from = request.central.identifier
            if from == pairingCentral?.identifier {
                if let message = pairingAssembler.feed(chunk) { receivePairing(message) }
            } else if let side = sideCentrals[from] {
                if let message = side.assembler.feed(chunk) { receiveSide(message, from: request.central) }
            } else if mac == nil || from == mac?.identifier {
                if mac == nil { adoptSubscribedComputer(request.central) }
                if let message = assembler.feed(chunk) { receive(message, from: request.central) }
            }
            // 别的电脑写进来的：不理
        }
    }
}
