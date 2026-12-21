// PhonePairing.swift —— Mac 端的「配对手机」（Mac 是蓝牙中心，手机是外设）
//
// Mac 不再广播。手机广播 LockCurtain 的服务，Mac 扫描、连上去、订阅手机的「发件箱」，
// 往手机的「收件箱」写回复和幕布状态：
//   * 发件箱（…5A70，notify）：手机 → Mac，配对握手（请求 / 确认 / 放弃）、签名命令
//   * 收件箱（…5A71，write）：Mac → 手机，配对应答 / 拒绝、命令收据、幕布状态、撤销通知
// 每条消息都按 PairingFraming 切块。安全全在 PairingCrypto / PairingAuthority，不靠系统蓝牙加密。
//
// 只在「配对窗口开着」或「已经配过手机」时扫描 / 连接。配过的手机记住它的外设标识，
// 断了用 central.connect()（挂起式连接，不超时）等它回来，同时继续扫描兜底（手机的蓝牙地址会轮换）。
// 幕布盖着、手机连着时每 2 秒读一次 RSSI（撤下要看距离）并写进日志；幕布打开时不读，蓝牙不白忙。
// 还不按距离自动盖。
//
// 手机报过「走近撤下」关着：RSSI 照旧 2 秒一读（「现在撤下」时手头就有样本），问询降到 120 秒一次（写入会叫醒手机 App）。
// 手机撤下幕布：幕布盖着、手机连着时，每 2 秒往手机收件箱写一条签名的问询（Poll，带新的随机 nonce；
// 写入会把后台的 App 叫醒），手机回签名的 Presence（此刻解锁着 / 锁着 / 关着）。签名和计数由
// PairingAuthority 验，撤不撤由 LiftGate 判（新鲜、边沿、近），撤就调 onLift（只撤 LockCurtain 的遮罩，
// 不碰系统锁屏），再回手机一条签名的 LiftResult。「现在撤下」是手机用下一次问询的 nonce 回的 LiftNow。
// 手机可以先发签名命令 lift-poll（只走蓝牙）：幕布盖着时马上读一次 RSSI、发一条问询，不用等下一个 2 秒。
//
// 重连（见 ReconnectPolicy.swift 的不变式：配过对 + 蓝牙开着 + 没连上 ⇒ 一直在试，间隔翻倍、最多 5 分钟）：
//   * 早断（连上了却在订阅上发件箱之前就断）：没配过手机（只开着配对窗口）时连续 5 次就硬停，
//     写一行 "stopped after 5 early drops"，等配对窗口重新打开；配过手机时从第 5 次起只是退避
//     （30 s → 60 s → … → 5 min），到点自己接着连。认得的外设报「service not found」（手机 App 没在跑）不算早断，
//     只给这个标识退避一下。
//   * 订阅上了还不用签名命令表明身份（手机 App 没在跑时系统替它留着服务，连得上、订得上，只是没人回话）：
//     认得的、配过对的手机 8 s 就断开，只静默 3 s → 5 s（封顶，不翻倍）再连，App 一打开几秒内就连上并认出身份；
//     不认得的外设 30 s 才断，并暂时不理（30 s → … → 5 min，翻倍），到点自动放出来。见 ReconnectPolicy.swift 的 NoIdentifyPolicy。
//     连上的手机里 App 重新启动（服务重建，didModifyServices）：马上断开、马上重连，不等扫描。
//   * 认得的手机报「service not found」（App 在启动中 / 没开）：这个标识 3 s → 6 s → 12 s → … → 5 min 退避，扫到时的连接间隔跟着
//     退避走（3/6/12 s，最长 15 s）；手机重新发布服务时清零。退避中只有广播带明文服务 UUID（App 在前台）才扫到就连；
//     只带哈希 UUID 的后台广播不算数（App 进程没了也会发），等退避到点再连。
//   * 配过、蓝牙开着、没连上时扫描一直开着（允许重复上报）：退避只拉开挂起式连接的失败重试，
//     一扫到手机的服务（手机 App 刚重新打开 / 手机重启后打开 App）就马上连。App 一启动就扫、就连，不等。
//     退避中扫到：第一次马上连，之后同一个标识每 30 秒最多连一次（每个广播包都会报一次，连上就断时不能打转）；
//     早断计数只在订阅成功时清零（唤醒 / 蓝牙重新打开也清），扫到不清。
//   * 挂起的 connect() 系统不会超时：挂了 10 分钟还没连上、或扫到它在广播却还卡在连 10 秒以上，取消重挂；
//     唤醒 / 蓝牙重新打开时挂着的全部取消重挂。
//   * 健康检查：每 30 秒，配过、蓝牙开着、没有认过身份的手机连着时，把记得的标识（退避中的除外）重新挂上连接、
//     确保在扫、放出到点的标识。系统唤醒（NSWorkspace.didWake / screensDidWake）也会重新挂。
//   * 记得的标识按手机记（每台最近 2 个）；一台手机认过身份，它别的没认身份的连接悄悄断掉（不拉黑）。
//   * 服务变了（didModifyServices）、发件箱退订、连续 3 次写失败：主动断开，交给正常重连。
//
// 协议 v3（handoff/ux-p1/protocol-v3.md）：
//   * ping 的回复：先 State，再 KeepAwakeState；保持唤醒每变一次（不管谁改的）都报给连着的手机
//   * awake:off / 1h / 2h / 5h / always：先回 Ack 0，再改保持唤醒，再报 KeepAwakeState（不要面容，不盖幕布）
//   * name:<手机名>：存起来给「手机」页显示
//   * away：Mac 没给辅助功能时不盖，回签名的 Ack 4（缺权限），见 canCover
//   * unpair：先回签名的 Ack 0，再删钥匙，再断开
//   * 每台手机记 name / pairedAt / lastSeen（UserDefaults，不是秘密），钥匙在钥匙串
//
// 走网络（可选，默认关，「设置 › 手机」里打开）：PhonePairing 另外拥有一个 NetworkGateway（PhoneNetwork.swift，TCP 监听），
// 建在同一个 PairingAuthority 上（同一份钥匙、同一份计数）。网络上只放行 away / awake:* / name: / 读状态，
// 撤下、解除配对、预览、设置、配对一律只走蓝牙。网关的命令回调接到和蓝牙命令一样的处理函数：away 走 canCover、
// awake:* 走 onKeepAwake、name: 走同一个存名字的函数；幕布 / 保持唤醒状态变了，蓝牙和网络两边都报。
// 一台手机两条链路都连着时，界面上算蓝牙（PhonePath.resolve）。
//
// 日志：~/Library/Logs/LockCurtain/ble.log（调试版 LockCurtain Debug/），每步一行；反复出现的（健康检查 / 退避 / RSSI / 问询）只在状态变了时写、或每分钟最多一行。
// 满 2 MB 轮转成 .log.1（只留一个）。不写码、不写钥匙。
// CBCentralManager 的回调都投递到 main 队列，所以这里的 @Published 永远在主线程上改。

import AppKit
import Combine
import CoreBluetooth
import Foundation

/// 手机现在走哪条链路连着。两条都连着时算蓝牙
enum PhonePath: Equatable {
    case bluetooth
    case network

    static func resolve(bluetooth: Bool, network: Bool) -> PhonePath? {
        bluetooth ? .bluetooth : network ? .network : nil
    }

    /// 几台手机各自的链路合成一个：都一样就是它；不一样（或没有）就是 nil，界面上只写「已连上」
    static func common(_ paths: [PhonePath]) -> PhonePath? {
        guard let first = paths.first, paths.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    /// 「已连上」后面带链路。path 为 nil 时只写「已连上」
    /// 文案：Camo copy v15.8 §18.6
    static func connectedText(_ path: PhonePath?) -> String {
        switch path {
        case .bluetooth?: return "已连上 · 蓝牙"
        case .network?: return "已连上 · 网络"
        case nil: return "已连上"
        }
    }
}

final class PhonePairing: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle                 // 没在配对
        case waiting              // 显示着码，等手机
        case paired               // 刚配上（握手验过、手机签的第一条命令也验过）
        case bluetoothOff         // 蓝牙没开
        case unauthorized         // 系统没给蓝牙权限
        case unsupported
    }

    /// 蓝牙这一层现在能不能用（「手机」页的横幅、权限页的蓝牙一行）
    enum Radio: Equatable {
        case unknown, on, off, unauthorized, unsupported
    }

    /// 「手机」页的一行
    struct PhoneInfo: Identifiable, Equatable {
        let id: UUID
        var name: String
        /// 老记录没有：界面上省掉日期
        var pairedAt: Date?
        var lastSeen: Date?
        var connected: Bool
        /// 连着时走哪条链路（蓝牙和网络都连着算蓝牙）；没连着是 nil
        var path: PhonePath? = nil
    }

    static let serviceUUID = CBUUID(string: "E9A1B2C3-D4E5-4F60-8A7B-1C2D3E4F5A6B")
    /// 手机 → Mac
    static let outboxUUID = CBUUID(string: "E9A1B2C3-D4E5-4F60-8A7B-1C2D3E4F5A70")
    /// Mac → 手机
    static let inboxUUID = CBUUID(string: "E9A1B2C3-D4E5-4F60-8A7B-1C2D3E4F5A71")

    /// 老版本用 UserDefaults 记的配对（明文配对，现在不认了）
    private static let legacyPairedKey = "phonePairing.pairedCentrals"
    /// 配过的手机的外设标识（不是秘密，只用来挂起式重连）。格式见 KnownPeripherals（ReconnectPolicy.swift）
    private static let knownPeripheralsKey = "phonePairing.knownPeripherals"
    /// 窗口关着时，订阅上发件箱的手机这么久还没用签名命令表明身份，就断开、这个标识暂时不理（限时，见 TimedIgnoreList）。
    /// 认得 + 配过对的手机用短的（NoIdentifyPolicy.knownIdentifyTimeout）；这里是别的外设
    private static let identifyTimeout: TimeInterval = NoIdentifyPolicy.otherIdentifyTimeout
    /// 连上了这么久还没订阅上发件箱（查服务 / 特征卡住了）：断开，交给正常重连
    private static let setupTimeout: TimeInterval = 30
    /// 健康检查的间隔
    private static let healthInterval: TimeInterval = 30
    /// 连续写失败这么多次：当链路死了，断开重连
    private static let maxWriteErrors = 3
    /// 认得的标识上没找到服务（手机 App 没在跑 / 在启动中）：这个标识的退避（3 s 起翻倍，封顶 5 分钟）
    private static let missingServiceBase = NoIdentifyPolicy.missingServiceBase
    private static let missingServiceCap = NoIdentifyPolicy.missingServiceCap

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var code = ""
    /// 这个窗口里错满 5 次，码作废了（「换一个码」照样能按，按了等于重新打开窗口）
    @Published private(set) var codeInvalidated = false
    /// 配过的手机（钥匙串里有钥匙的），按配对时间排
    @Published private(set) var phones: [PhoneInfo] = []
    @Published private(set) var radio: Radio = .unknown

    /// 能不能盖幕布（Mac 没给辅助功能时不能）：手机发来的 away 由它决定回 Ack 0 还是 Ack 4
    var canCover: () -> Bool = { true }
    /// 手机发来的 awake:* 命令；返回 false = 不认识
    var onKeepAwake: ((String) -> Bool)?
    /// 现在的保持唤醒状态（报给手机）
    var keepAwakeState: () -> (mode: PairingCrypto.KeepAwakeMode, endsAt: UInt64, appName: String) = { (.off, 0, "") }
    /// 手机发来的 peep:* 命令（peep:on / peep:off / peep:pause / peep:resume）
    var onAntiPeep: ((String) -> Void)?
    /// 现在的视觉防偷窥状态（报给手机）
    var antiPeepState: () -> (mode: PairingCrypto.AntiPeepWireMode, pauseEndsAt: UInt64) = { (.unavailable, 0) }

    /// 每台手机的名字 / 配对时间 / 最后连上时间：{phoneID: {name, pairedAt, lastSeen}}
    private static let phoneInfoKey = "phonePairing.phoneInfo"
    /// 手机名最长字节数（protocol v3）
    private static let maxNameBytes = 60

    /// 「走网络」开关在 UserDefaults 里的 key（Prefs.phoneOverNetwork 用同一个）；默认关
    static let networkDefaultsKey = "phoneOverNetwork"

    @Published private(set) var networkEnabled = false
    @Published private(set) var networkStatus: NetworkGateway.Status = .stopped
    /// 本机的网络地址（开着才有）；加上 networkPort 就是手机里要填的 ip:port
    @Published private(set) var networkAddresses: [NetworkAddressEntry] = []
    @Published private(set) var networkPort: UInt16?
    /// 走网络连着、认过身份的手机
    @Published private(set) var networkPeers: [NetworkGateway.Peer] = []

    /// 手机发来的命令（away / hide …），由 AppDelegate 接到原来的命令通道上
    var onCommand: ((String) async -> Void)?
    /// 手机撤下幕布（条件都满足了）：撤 LockCurtain 的遮罩，和离开模式里「验证」通过一样，不碰系统锁屏
    var onLift: (() -> Void)?

    private let authority: PairingAuthority
    private let defaults: UserDefaults
    private let gateway: NetworkGateway
    private var central: CBCentralManager?
    private var wantsBluetooth = false
    private var windowOpen = false
    /// 只在没配过手机（配对窗口模式）时会变 true
    private var stoppedAfterEarlyDrops = false
    private var earlyDrops = EarlyDropPolicy()
    /// 早断退避到点时接着连
    private var earlyDropResume: DispatchWorkItem?
    /// 认得的标识各自的退避（手机 App 没在跑）
    private var identifierBackoff: [UUID: ReconnectBackoff] = [:]
    /// 这个标识这一轮「没有服务」退避的时长（扫到时的连接间隔跟着它走）
    private var lastMissingDelay: [UUID: TimeInterval] = [:]
    /// 退避中扫到手机：第一次马上连，之后同一个标识每 30 秒最多连一次（订阅 / 认出身份才清）
    private var discoveryLimiter = DiscoveryConnectLimiter<UUID>()
    /// 健康检查 / 退避 / RSSI / 问询这些反复出现的日志：只在状态变了时写，或者每分钟最多一行
    private var logThrottle = LogThrottle()
    private static let repeatLogEvery: TimeInterval = 60
    private var rssiTimer: Timer?
    private var healthTimer: Timer?
    /// 这次扫描里已经写过日志的标识（允许重复上报，不每包都写一行）
    private var seenThisScan: Set<UUID> = []
    private var wakeObservers: [NSObjectProtocol] = []
    /// 幕布现在是不是盖着
    private var curtainClosed = false
    /// 这次盖上的时刻 T（边沿规则从这里算）
    private var curtainClosedAt: Date?
    /// 每台手机的撤下判断（按 phoneID，断开重连也留着「盖上之后见过锁着」）
    private var gates: [UUID: LiftGate] = [:]

    /// 一台连上的手机
    private final class Peer {
        let peripheral: CBPeripheral
        var inbox: CBCharacteristic?
        var outbox: CBCharacteristic?
        var subscribed = false
        var assembler = PairingFraming.Assembler()
        /// 验过签名命令之后才知道它是哪台手机
        var phoneID: UUID?
        var connectedAt: Date?
        /// 这次连接是怎么来的、什么时候来的（日志：discovered→connected→identified 用）
        var discoveredAt: Date?
        var connectRequestedAt: Date?
        var subscribedAt: Date?
        /// 待写的块，一块写完（有回执）再写下一块
        var writeQueue: [Data] = []
        var writing = false
        var disconnectAfterWrites = false
        /// 连续写失败几次
        var writeErrors = 0
        /// 这次连接上没找到我们的服务
        var serviceMissing = false
        /// 我们自己悄悄断的（重复连接 / 服务变了…）：断开时不算早断
        var quietCancel = false
        /// connect() 发出去、还没连上的时刻（系统不会让它超时，我们自己看）
        var pendingSince: Date?
        /// 卡住的挂起连接取消后马上重挂：被取消的那次如果再报一次断开 / 连不上，不理它（连上或用掉一次就清）
        var ignoreStaleDisconnect = false
        /// 收到 lift-poll 但新鲜 RSSI 样本还不够 3 个：快采够了再发 Poll，免得刚盖上就误报太远
        var pendingManualPoll = false
        var manualPollDeadline: DispatchWorkItem?
        /// 这台手机在本次盖幕布期间报过「走近撤下关闭（off）」：RSSI 照旧 2 秒一读，问询降到
        /// 每 120 秒轻探一次（兼容老版本手机）；新版手机切回开关或点「现在撤下」走 lift-poll 立刻生效
        var autoLiftOff = false
        var lastOffProbeAt = Date.distantPast
        init(_ peripheral: CBPeripheral) { self.peripheral = peripheral }
    }
    private var peers: [UUID: Peer] = [:] { didSet { refreshPhones() } }
    /// 正在处理手机的 awake:* 命令：保持唤醒的 onChange 先不报，处理完统一报一次
    private(set) var handlingAwake = false
    /// 暂时不理的外设（窗口关着时订阅上了却说不出自己是谁）；到点自动放出来
    private var ignored = TimedIgnoreList<UUID>()
    /// 认得的手机说不出身份后的短静默（3 s → 5 s 封顶）；到点自动放出来。不认得的外设走上面那份长的
    private var knownHold: TimedIgnoreList<UUID> = NoIdentifyPolicy.makeKnownHoldList()

    private func isIgnored(_ id: UUID, at now: Date) -> Bool {
        ignored.contains(id, at: now) || knownHold.contains(id, at: now)
    }

    /// store / defaults / networkPort / networkLoopbackOnly 只有自测会换（内存钥匙、独立的 UserDefaults、本机随机端口）
    init(store: PairingRecordStore = KeychainPairingStore(), defaults: UserDefaults = .standard,
         networkPort: NetworkGateway.PortChoice = .persisted, networkLoopbackOnly: Bool = false) {
        let authority = PairingAuthority(store: store, log: { Self.log($0) })
        self.authority = authority
        self.defaults = defaults
        self.gateway = NetworkGateway(authority: authority, port: networkPort, loopbackOnly: networkLoopbackOnly,
                                      defaults: defaults)
        super.init()
        defaults.removeObject(forKey: Self.legacyPairedKey)
        wireGateway()
        refreshPhones()
    }

    // MARK: - 每台手机的记录

    private func metadata() -> [String: [String: Any]] {
        defaults.dictionary(forKey: Self.phoneInfoKey) as? [String: [String: Any]] ?? [:]
    }

    private func updateMetadata(_ phoneID: UUID, _ change: (inout [String: Any]) -> Void) {
        var all = metadata()
        var entry = all[phoneID.uuidString] ?? [:]
        change(&entry)
        all[phoneID.uuidString] = entry
        defaults.set(all, forKey: Self.phoneInfoKey)
        refreshPhones()
    }

    private func forgetMetadata(_ phoneID: UUID) {
        var all = metadata()
        all[phoneID.uuidString] = nil
        defaults.set(all, forKey: Self.phoneInfoKey)
    }

    /// 钥匙串里的手机 + 存的名字 / 时间 + 现在连没连着 → phones
    func refreshPhones() {
        let meta = metadata()
        let bluetooth = Set(peers.values.compactMap(\.phoneID))
        let network = Set(networkPeers.map(\.phoneID))
        let list = authority.pairedPhoneIDs.map { id -> PhoneInfo in
            let m = meta[id.uuidString] ?? [:]
            let name = (m["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "iPhone"
            let path = PhonePath.resolve(bluetooth: bluetooth.contains(id), network: network.contains(id))
            return PhoneInfo(id: id, name: name, pairedAt: m["pairedAt"] as? Date, lastSeen: m["lastSeen"] as? Date,
                             connected: path != nil, path: path)
        }.sorted { ($0.pairedAt ?? .distantPast, $0.id.uuidString) < ($1.pairedAt ?? .distantPast, $1.id.uuidString) }
        if list != phones { phones = list }
    }

    private func touchLastSeen(_ phoneID: UUID) {
        updateMetadata(phoneID) { $0["lastSeen"] = Date() }
    }

    /// 连上的手机里有没有认过身份的
    var anyPhoneConnected: Bool { phones.contains { $0.connected } }

    /// 连着的手机走的链路：都是蓝牙 / 都是网络就是它，混着（或没连着）是 nil
    var connectedPath: PhonePath? { PhonePath.common(phones.compactMap(\.path)) }

    var isPaired: Bool { authority.isPaired }

    // MARK: - 开始 / 结束

    /// App 启动时（已配过手机）调用：开始找手机。第一次创建 CBCentralManager 会弹系统蓝牙权限。
    func prepare() {
        wantsBluetooth = true
        startHealthTimer()
        observeWake()
        if central == nil {
            Self.log("central: create")
            central = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: true])
        } else {
            resume()
        }
    }

    /// 打开配对窗口时调用：生成一个新码，开始找手机
    func start() {
        let fresh = Self.makeCode()
        authority.openWindow(code: fresh)
        code = fresh
        windowOpen = true
        phase = .waiting
        codeInvalidated = false
        ignored.removeAll()
        knownHold.removeAll()
        identifierBackoff.removeAll()
        if stoppedAfterEarlyDrops {
            Self.log("pairing window reopened: resuming after early-drop stop")
            stoppedAfterEarlyDrops = false
        }
        resetEarlyDrops(reason: "pairing window opened")
        prepare()
    }

    /// 关窗口时调用：把码作废；没配过手机就不再找
    func stop() {
        authority.closeWindow()
        code = ""
        codeInvalidated = false
        windowOpen = false
        if phase != .bluetoothOff && phase != .unauthorized && phase != .unsupported { phase = .idle }
        if !isPaired {
            Self.log("pairing window closed and nothing paired: stop scanning")
            central?.stopScan()
            for peer in peers.values { central?.cancelPeripheralConnection(peer.peripheral) }
        }
    }

    /// 撤销一台手机（「手机」页 / 右键菜单）：连着的话先收到签名的撤销通知（它会删掉自己的钥匙），再删 Mac 的钥匙。
    /// 别的手机不受影响
    func unpair(_ phoneID: UUID) {
        let notice = authority.revoke(phoneID)
        // 走网络连着的也收到签名的撤销通知，发完断开
        gateway.notifyRevoked(phoneID, notice: notice)
        for peer in peers.values where peer.phoneID == phoneID {
            peer.phoneID = nil
            if let notice {
                Self.log("revoke: notifying connected phone \(phoneID.uuidString)")
                send(notice, to: peer)
                peer.disconnectAfterWrites = true
            } else {
                central?.cancelPeripheralConnection(peer.peripheral)
            }
        }
        forget(phoneID)
        if !shouldRun {
            central?.stopScan()
            for peer in peers.values where !peer.disconnectAfterWrites {
                central?.cancelPeripheralConnection(peer.peripheral)
            }
        }
    }

    /// 删掉一台手机在 Mac 上留下的其他东西：记得的外设标识、撤下判断、名字 / 时间
    private func forget(_ phoneID: UUID) {
        gates[phoneID] = nil
        if !isPaired {
            defaults.removeObject(forKey: Self.knownPeripheralsKey)
            identifierBackoff.removeAll()
        } else {
            defaults.set(KnownPeripherals.encode(KnownPeripherals.forget(knownEntries(), phoneID: phoneID)),
                                      forKey: Self.knownPeripheralsKey)
        }
        forgetMetadata(phoneID)
        refreshPhones()
    }

    /// 幕布状态变了：告诉已连上的手机（签名的）
    func reportCurtainState(_ state: String) {
        let closed = state == "closed"
        guard curtainClosed != closed else { return }
        curtainClosed = closed
        let now = Date()
        curtainClosedAt = closed ? now : nil
        for id in gates.keys {
            if closed { gates[id]?.covered(at: now) } else { gates[id]?.uncovered() }
        }
        Self.log("lift: curtain \(closed ? "covered" : "uncovered")")
        gateway.reportCurtain(closed: closed)
        for peer in peers.values {
            if let id = peer.phoneID, let message = authority.stateMessage(closed: closed, for: id) {
                send(message, to: peer)
            }
        }
        // 盖上时重置 autoLiftOff，马上读一次、问一次（排在状态消息后面），再按 2 秒一轮；打开时停表并清掉未完成的手动问询
        if closed {
            for peer in peers.values {
                peer.autoLiftOff = false
                peer.lastOffProbeAt = .distantPast
                if peer.peripheral.state == .connected {
                    peer.peripheral.readRSSI()
                    poll(peer, behindPendingWrites: true)
                }
            }
        } else {
            for peer in peers.values {
                peer.autoLiftOff = false
                peer.lastOffProbeAt = .distantPast
                peer.pendingManualPoll = false
                peer.manualPollDeadline?.cancel()
                peer.manualPollDeadline = nil
            }
        }
        updateRSSITimer()
    }

    /// 保持唤醒变了（不管谁改的）：告诉已连上、认过身份的手机
    func reportKeepAwake() {
        reportKeepAwakeOverBluetooth()
        gateway.reportKeepAwake()
    }

    /// 视觉防偷窥状态变了：告诉已连上、认过身份的手机
    func reportAntiPeep() {
        for peer in peers.values { sendAntiPeep(to: peer) }
        gateway.reportAntiPeep()
    }

    /// 只报给蓝牙上的手机（网络手机发的 awake: 命令，网关自己已经报给网络手机了）
    private func reportKeepAwakeOverBluetooth() {
        for peer in peers.values { sendKeepAwake(to: peer) }
    }

    private func sendKeepAwake(to peer: Peer) {
        guard let id = peer.phoneID else { return }
        let s = keepAwakeState()
        if let message = authority.keepAwakeStateMessage(mode: s.mode, endsAt: s.endsAt, appName: s.appName, for: id) {
            send(message, to: peer)
        }
    }

    private func sendAntiPeep(to peer: Peer) {
        guard let id = peer.phoneID else { return }
        let s = antiPeepState()
        if let message = authority.antiPeepStateMessage(mode: s.mode, pauseEndsAt: s.pauseEndsAt, for: id) {
            send(message, to: peer)
        }
    }

    /// 换一个码：老的立刻作废。错满 5 次作废以后按它，等于关掉窗口重新打开（新码、重新给 5 次）
    func refreshCode() {
        guard phase == .waiting else { return }
        let fresh = Self.makeCode()
        if authority.refresh(code: fresh) {
            code = fresh
            Self.log("code refreshed")
        } else {
            authority.openWindow(code: fresh)
            code = fresh
            Self.log("code was locked after \(PairingCrypto.maxCodeAttempts) wrong attempts; new code issued (same as reopening the window)")
        }
        codeInvalidated = false
    }

    private static func makeCode() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    // MARK: - 扫描 / 连接

    private var shouldRun: Bool {
        wantsBluetooth && (windowOpen || isPaired) && !stoppedAfterEarlyDrops
    }

    /// 配过对、早断退避还没到点：先不连、不扫
    private var holdingAfterEarlyDrops: Bool {
        isPaired && earlyDrops.holding(at: Date())
    }

    /// 重新挂上记得的手机、开始扫描。
    /// fresh = 唤醒 / 蓝牙重新打开：之前的退避都不算了，认得的标识全都再试一次（暂时不理的也给一次机会）
    private func resume(fresh: Bool = false) {
        guard let central, central.state == .poweredOn, shouldRun else { return }
        if fresh {
            identifierBackoff.removeAll()
            discoveryLimiter.removeAll()
            knownHold.removeAll()
            resetEarlyDrops(reason: "fresh resume")
            // 唤醒 / 蓝牙重新打开：之前挂着的连接多半已经卡死了，全都取消重挂
            for peer in peers.values where peer.connectedAt == nil && peer.pendingSince != nil {
                reissuePending(peer, why: "fresh resume")
            }
        }
        if holdingAfterEarlyDrops {
            Self.log("backoff: early-drop hold, \(Int(earlyDrops.remaining(at: Date())))s left; scanning only, no pending reconnects yet")
        } else {
            pendKnown(reason: "pending reconnect to known phone", bypassIgnore: fresh)
        }
        startScan()
    }

    /// 记得的手机：挂起式连接，它一回来就连上。退避中的标识、已经有认过身份的连接的那台手机的标识跳过
    private func pendKnown(reason: String, bypassIgnore: Bool) {
        guard let central, isPaired else { return }
        let known = knownEntries()
        guard !known.isEmpty else { return }
        let now = Date()
        let identifiedPhones = Set(peers.values.compactMap(\.phoneID))
        var skipped: [String] = []
        for peripheral in central.retrievePeripherals(withIdentifiers: known.map(\.identifier))
        where peers[peripheral.identifier] == nil {
            let id = peripheral.identifier
            if let phone = KnownPeripherals.phoneID(of: id, in: known), identifiedPhones.contains(phone) { continue }
            if let backoff = identifierBackoff[id], backoff.holding(at: now) {
                skipped.append("\(id.uuidString) (no service, \(Int(backoff.remaining(at: now)))s left)")
                continue
            }
            if !bypassIgnore, isIgnored(id, at: now) {
                skipped.append("\(id.uuidString) (ignored)")
                continue
            }
            connect(peripheral, reason: reason)
        }
        // 剩几秒每次都不一样：按「跳过了哪些」去重，变了才写
        let skippedKey = skipped.map { $0.components(separatedBy: " (").first ?? $0 }.joined(separator: ",")
        if logThrottle.changed("pendKnown.skipped", value: skippedKey), !skipped.isEmpty {
            Self.log("backoff: not re-pending \(skipped.joined(separator: ", "))")
        }
    }

    private func startScan() {
        // 早断退避中也照样扫：退避只拉开挂起式连接，扫到手机就马上连
        guard let central, central.state == .poweredOn, shouldRun, !central.isScanning else { return }
        // 已经有一台验明身份的手机连着、窗口也没开：不用再扫
        if !windowOpen, peers.values.contains(where: { $0.phoneID != nil }) { return }
        // 允许重复上报：手机走开再回来、App 重新打开，同一个标识也会再报一次（只扫我们的服务，报的只有 LockCurtain 手机）
        seenThisScan.removeAll()
        central.scanForPeripherals(withServices: [Self.serviceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        Self.log("scan start (window \(windowOpen ? "open" : "closed"), paired \(isPaired))")
    }

    private func connect(_ peripheral: CBPeripheral, reason: String, discoveredAt: Date? = nil) {
        guard let central else { return }
        let peer = peers[peripheral.identifier] ?? Peer(peripheral)
        peers[peripheral.identifier] = peer
        peripheral.delegate = self
        guard peripheral.state == .disconnected else { return }
        Self.log("connect requested \(peripheral.identifier.uuidString) (\(reason))")
        peer.pendingSince = Date()
        peer.connectRequestedAt = peer.pendingSince
        peer.discoveredAt = discoveredAt
        central.connect(peripheral, options: nil)
    }

    /// 挂起的连接卡住了：取消、马上重挂（换一个新的 Peer；被取消的那次再报断开就不理）
    private func reissuePending(_ peer: Peer, why: String) {
        guard let central else { return }
        let peripheral = peer.peripheral
        let id = peripheral.identifier
        let age = peer.pendingSince.map { Int(Date().timeIntervalSince($0)) } ?? 0
        // 手机不在附近时每分钟都会重挂一次：同样的原因每 10 分钟最多写一行
        if logThrottle.shouldLog("reissue.\(id)", value: why, at: Date(), every: Self.repeatLogEvery * 10) {
            Self.log("re-issuing pending connect \(id.uuidString) (pending \(age)s): \(why)")
        }
        central.cancelPeripheralConnection(peripheral)
        let fresh = Peer(peripheral)
        fresh.ignoreStaleDisconnect = true
        fresh.pendingSince = Date()
        fresh.connectRequestedAt = fresh.pendingSince
        peers[id] = fresh
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        // 标记一直留到连上或者用掉为止（系统取消挂起的连接时不一定回调）；
        // 万一吃掉的是新这次的失败，ignoreStaleCallback 看到没在连会再挂一次，不会漏
    }

    /// 挂着太久的连接（健康检查 / 扫到它在广播时看）
    private func reissueStalePending(onlyFor id: UUID? = nil, discovered: Bool) {
        let now = Date()
        for peer in Array(peers.values) where peer.connectedAt == nil {
            guard let since = peer.pendingSince else { continue }
            if let id, peer.peripheral.identifier != id { continue }
            guard PendingConnectPolicy.isStale(pendingSince: since, discovered: discovered, at: now) else { continue }
            reissuePending(peer, why: discovered ? "advertising, but connect still pending" : "connect pending too long")
        }
    }

    private func knownEntries() -> [KnownPeripherals.Entry] {
        KnownPeripherals.parse(defaults.stringArray(forKey: Self.knownPeripheralsKey) ?? [])
    }

    private func remember(_ peripheral: CBPeripheral, as phoneID: UUID) {
        let old = knownEntries()
        let new = KnownPeripherals.remember(old, identifier: peripheral.identifier, phoneID: phoneID)
        guard new != old else { return }
        let dropped = Set(old.map(\.identifier)).subtracting(new.map(\.identifier))
        if !dropped.isEmpty {
            Self.log("known peripherals: forgetting older identifier(s) \(dropped.map(\.uuidString).joined(separator: ", ")) (keep last \(KnownPeripherals.keepPerPhone) per phone)")
        }
        defaults.set(KnownPeripherals.encode(new), forKey: Self.knownPeripheralsKey)
    }

    // MARK: - 退避 / 健康检查

    private func resetEarlyDrops(reason: String) {
        if earlyDrops.drops > 0 || earlyDrops.holdUntil != nil {
            Self.log("backoff: early-drop count reset (\(reason))")
        }
        earlyDrops.reset()
        earlyDropResume?.cancel()
        earlyDropResume = nil
    }

    /// 早断退避到点：接着连
    private func scheduleEarlyDropResume(after delay: TimeInterval) {
        earlyDropResume?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.earlyDropResume = nil
            Self.log("backoff: early-drop hold over; reconnecting")
            self.resume()
        }
        earlyDropResume = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.1, execute: work)
    }

    private func startHealthTimer() {
        guard healthTimer == nil else { return }
        healthTimer = Timer.scheduledTimer(withTimeInterval: Self.healthInterval, repeats: true) { [weak self] _ in
            self?.healthCheck()
        }
    }

    /// 每 30 秒：配过、蓝牙开着、没有认过身份的手机连着 ⇒ 放出到点的标识、重新挂记得的标识（退避中的除外）、确保在扫
    private func healthCheck() {
        let now = Date()
        // 连着的手机：至少每分钟记一次「上次连上」
        let meta = metadata()
        for id in Set(peers.values.compactMap(\.phoneID)).union(networkPeers.map(\.phoneID)) {
            let last = meta[id.uuidString]?["lastSeen"] as? Date ?? .distantPast
            if now.timeIntervalSince(last) >= 55 { touchLastSeen(id) }
        }
        let released = ignored.expire(at: now) + knownHold.expire(at: now)
        if !released.isEmpty {
            Self.log("health: ignore expired for \(released.map(\.uuidString).joined(separator: ", "))")
        }
        if let central, central.state == .poweredOn { reissueStalePending(discovered: false) }
        guard let central, central.state == .poweredOn, wantsBluetooth, isPaired, !stoppedAfterEarlyDrops,
              !peers.values.contains(where: { $0.phoneID != nil }) else {
            _ = logThrottle.changed("health", value: "idle")
            return
        }
        // 每 30 秒都跑，但日志只在状态变了时写一行
        if holdingAfterEarlyDrops {
            if logThrottle.changed("health", value: "hold") {
                Self.log("health: early-drop hold, \(Int(earlyDrops.remaining(at: now)))s left; scanning only")
            }
            startScan()
            return
        }
        if !released.isEmpty { seenThisScan.subtract(released) }
        let scanner = central.isScanning ? "on" : "restarting"
        if logThrottle.changed("health", value: "repend.\(scanner)") {
            Self.log("health: paired, no identified phone; re-pending known identifiers, scanner \(scanner)")
        }
        pendKnown(reason: "pending reconnect to known phone (health check)", bypassIgnore: false)
        startScan()
    }

    /// 系统唤醒：有时候蓝牙状态不会变一次，单靠 centralManagerDidUpdateState 接不回来
    private func observeWake() {
        guard wakeObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            wakeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                Self.log("system \(note.name == NSWorkspace.didWakeNotification ? "wake" : "screens wake"): resuming")
                self.resume(fresh: true)
                // 走网络的监听睡眠后没起来：再起一次；网卡可能变了，地址重新列
                if self.networkEnabled {
                    if case .failed = self.gateway.status { self.gateway.stop(); self.gateway.start() }
                    self.gateway.refreshAddresses()
                }
            })
        }
    }

    /// 我们自己断开一条连接（不拉黑、不算早断），交给正常重连
    private func cancelQuietly(_ peer: Peer, why: String) {
        Self.log("cancelling \(peer.peripheral.identifier.uuidString): \(why)")
        peer.quietCancel = true
        central?.cancelPeripheralConnection(peer.peripheral)
    }

    /// 只在幕布盖着且有手机连着时转，每 2 秒一轮：
    /// - 每台连着的手机都读 RSSI。读 RSSI 是 Mac 在现有连接上取值，不写手机、不叫醒手机 App；
    ///   「走近撤下」关着时也要读：「现在撤下」(lift-poll) 来时手头就有 3 个新鲜样本，不用临时快采
    ///   （实测临时快采一次约 0.8 秒，1.5 秒兜底到点只凑到 2 个，LiftNow 被拒，撤下拖到 4～7 秒，2026-12-17）
    /// - 「走近撤下」开着的手机：每轮再发 Poll；
    /// - 报过关闭（off）的手机：Poll 每 120 秒一次轻探（写入会叫醒手机 App，降频省手机电，兼顾老版本 iPhone 切回开关）
    private static let rssiSampleInterval: TimeInterval = 2
    private static let autoLiftOffProbeInterval: TimeInterval = 120
    /// lift-poll 来时新鲜样本不够 3 个（刚盖上 / 刚连上）：快采最多等这么久再问。一次读约 0.8 秒，3 个要 2.4 秒左右
    private static let manualPollFallback: TimeInterval = 3

    private func updateRSSITimer() {
        let connected = peers.values.filter { $0.peripheral.state == .connected }
        guard curtainClosed, !connected.isEmpty else {
            rssiTimer?.invalidate()
            rssiTimer = nil
            return
        }
        guard rssiTimer == nil else { return }
        rssiTimer = Timer.scheduledTimer(withTimeInterval: Self.rssiSampleInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = Date()
            for peer in self.peers.values where peer.peripheral.state == .connected {
                peer.peripheral.readRSSI()
                if !peer.autoLiftOff {
                    self.poll(peer)
                } else if now.timeIntervalSince(peer.lastOffProbeAt) >= Self.autoLiftOffProbeInterval - 1 {
                    peer.lastOffProbeAt = now
                    self.poll(peer)
                }
            }
        }
    }

    // MARK: - 收发

    private func send(_ message: Data, to peer: Peer) {
        guard let inbox = peer.inbox else {
            Self.log("send skipped: inbox of \(peer.peripheral.identifier.uuidString) not ready")
            return
        }
        // 不走长写：按单包上限切块，每块都要回执
        let limit = peer.peripheral.maximumWriteValueLength(for: .withoutResponse)
        peer.writeQueue.append(contentsOf: PairingFraming.chunks(message, maxChunk: limit))
        pump(peer, inbox)
    }

    private func pump(_ peer: Peer, _ inbox: CBCharacteristic) {
        guard !peer.writing else { return }
        guard !peer.writeQueue.isEmpty else {
            if peer.disconnectAfterWrites {
                peer.disconnectAfterWrites = false
                Self.log("disconnecting \(peer.peripheral.identifier.uuidString) after final message")
                central?.cancelPeripheralConnection(peer.peripheral)
            }
            return
        }
        peer.writing = true
        peer.peripheral.writeValue(peer.writeQueue.removeFirst(), for: inbox, type: .withResponse)
    }

    private func receive(_ message: Data, from peer: Peer) {
        let who = peer.peripheral.identifier.uuidString
        switch PairingCrypto.kind(of: message) {
        case .pairRequest, .pairConfirm, .pairAbort:
            Self.log("pair message received from peripheral \(who)")
            switch authority.handlePair(message) {
            case .responded(let reply):
                send(reply, to: peer)
            case .accepted(let reply, _):
                send(reply, to: peer)
                code = ""
            case .rejected(let reply, _):
                send(reply, to: peer)
            case .aborted:
                break
            case .noCode(let reply), .malformed(let reply):
                send(reply, to: peer)
            }
            if authority.isLocked { code = ""; codeInvalidated = true }
        case .presence, .liftNow:
            handleAnswer(message, from: peer)
        case .command:
            switch authority.handleCommand(message) {
            case .accepted(let command, let phoneID, let counter, let confirmed, let ack):
                let firstTime = peer.phoneID == nil
                peer.phoneID = phoneID
                remember(peer.peripheral, as: phoneID)
                if firstTime { identified(peer, as: phoneID) }
                if confirmed {
                    phase = .paired
                    NSLog("LockCurtain paired with a phone (%@)", phoneID.uuidString)
                    updateMetadata(phoneID) { $0["pairedAt"] = Date() }
                }
                if firstTime { touchLastSeen(phoneID) }
                // N2：没给辅助功能就不盖（盖上以后键盘鼠标撤不下来），回签名的「缺权限」
                if command.lowercased() == "away", !canCover() {
                    Self.log("command \"away\" from \(phoneID.uuidString) refused: accessibility permission missing (ack 4)")
                    send(authority.missingPermissionAck(counter: counter, for: phoneID) ?? ack, to: peer)
                    return
                }
                send(ack, to: peer)
                handle(command, phoneID: phoneID, peer: peer)
            case .rejected(_, _, let ack):
                if let ack { send(ack, to: peer) }
            }
        default:
            Self.log("message of unknown kind (\(message.count) bytes) from \(who) ignored")
        }
    }

    // MARK: - 走网络

    /// 打开 / 关掉「让手机走网络连这台电脑」：存进 UserDefaults，起 / 停监听。关掉会断开所有网络手机
    func setNetworkEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.networkDefaultsKey)
        guard enabled != networkEnabled else {
            // 已经开着但监听失败了（比如睡眠醒来以后）：再起一次
            if enabled, case .failed = gateway.status { gateway.stop(); gateway.start() }
            return
        }
        networkEnabled = enabled
        if enabled {
            Self.log("phone network: switched on")
            startHealthTimer()
            observeWake()
            gateway.start()
            networkStatus = .starting
        } else {
            Self.log("phone network: switched off")
            gateway.stop()
            networkStatus = .stopped
            networkPort = nil
            networkAddresses = []
            networkPeers = []
            refreshPhones()
        }
    }

    /// 网关的回调（都在主队列）：状态 / 地址 / 连着的手机；命令接到和蓝牙命令同一批处理函数
    private func wireGateway() {
        gateway.log = { Self.log("net: " + $0) }
        gateway.maxNameBytes = Self.maxNameBytes
        gateway.canCover = { [weak self] in self?.canCover() ?? false }
        gateway.curtainClosed = { [weak self] in self?.curtainClosed ?? false }
        gateway.keepAwakeState = { [weak self] in self?.keepAwakeState() ?? (.off, 0, "") }
        gateway.antiPeepState = { [weak self] in self?.antiPeepState() ?? (.unavailable, 0) }
        gateway.onCommand = { [weak self] command, phoneID in self?.handleNetworkCommand(command, phoneID: phoneID) }
        gateway.onStatusChanged = { [weak self] in
            guard let self, self.networkEnabled else { return }
            self.networkStatus = self.gateway.status
            self.networkPort = self.gateway.port
        }
        gateway.onAddressesChanged = { [weak self] in
            guard let self, self.networkEnabled else { return }
            self.networkAddresses = self.gateway.addresses
        }
        gateway.onPeersChanged = { [weak self] in
            guard let self else { return }
            let before = Set(self.networkPeers.map(\.phoneID))
            self.networkPeers = self.networkEnabled ? self.gateway.peers : []
            // 走网络的手机断了：和蓝牙一样记一次「上次连上」
            for id in before.subtracting(self.networkPeers.map(\.phoneID)) where self.authority.pairedPhoneIDs.contains(id) {
                self.touchLastSeen(id)
            }
            self.refreshPhones()
        }
        gateway.onPeerIdentified = { [weak self] id in self?.touchLastSeen(id) }
    }

    /// 网络上放行的命令（网关已经验过签名、查过白名单、先回过收据）：away / awake:* / name:。
    /// 和蓝牙一样的处理；这里再查一次 NetworkPolicy，万一网关放过别的也不执行
    private func handleNetworkCommand(_ command: String, phoneID: UUID) {
        guard NetworkPolicy.allows(command: command) else {
            Self.log("net: command from \(phoneID.uuidString) not allowed over network; ignored")
            return
        }
        if command.hasPrefix("name:") {
            applyName(command, phoneID: phoneID)
            return
        }
        let lower = command.lowercased()
        if lower.hasPrefix("awake:") {
            // 网关自己会把新的保持唤醒状态推给网络手机；这里只补上蓝牙那边
            if applyKeepAwake(lower, phoneID: phoneID) { reportKeepAwakeOverBluetooth() }
            return
        }
        if lower.hasPrefix("peep:") {
            Self.log("net: anti-peep command \(lower) from \(phoneID.uuidString)")
            onAntiPeep?(lower)
            return
        }
        if lower == "away" {
            Task { @MainActor in await self.onCommand?(lower) }
        }
    }

    // MARK: - 撤下

    private func gate(for phoneID: UUID) -> LiftGate {
        if let gate = gates[phoneID] { return gate }
        var gate = LiftGate()
        if curtainClosed, let at = curtainClosedAt { gate.covered(at: at) }
        return gate
    }

    /// 幕布盖着、手机认过身份：发一条签名的问询（新 nonce）。
    /// behindPendingWrites：刚排进去的状态消息 / 收据后面照样排这一条（盖上、lift-poll 时用）
    private func poll(_ peer: Peer, behindPendingWrites: Bool = false) {
        guard curtainClosed, let id = peer.phoneID, peer.subscribed, peer.inbox != nil else { return }
        // 定时问询：上一条还没写完（手机没回执）就不再堆
        guard behindPendingWrites || (peer.writeQueue.isEmpty && !peer.writing) else {
            if logThrottle.shouldLog("poll.\(id)", value: "skipped", at: Date(), every: Self.repeatLogEvery) {
                Self.log("lift: poll skipped for \(id.uuidString): previous write still pending")
            }
            return
        }
        let nonce = PairingCrypto.makeNonce()
        guard let message = authority.pollMessage(nonce: nonce, for: id) else { return }
        var gate = gate(for: id)
        gate.issue(nonce, at: Date())
        gates[id] = gate
        if logThrottle.shouldLog("poll.\(id)", value: "sent", at: Date(), every: Self.repeatLogEvery) {
            Self.log("lift: poll sent to \(id.uuidString) nonce \(Self.short(nonce)) (logged at most once a minute)")
        }
        send(message, to: peer)
    }

    private func handleAnswer(_ message: Data, from peer: Peer) {
        guard case .accepted(let answer) = authority.handleAnswer(message) else { return }
        let id = answer.phoneID
        // 签名对，但不是这条连接上认过的那台手机：不理
        guard peer.phoneID == id else {
            Self.log("lift: answer from \(id.uuidString) on a connection identified as \(peer.phoneID?.uuidString ?? "nobody"); ignored")
            return
        }
        let now = Date()
        var gate = gate(for: id)
        let wasArmed = gate.edgeArmed
        let (median, samples) = gate.rssiMedian(at: now)
        let rssiText = "rssi median \(median.map(String.init) ?? "-") of [\(samples.map(String.init).joined(separator: ","))], need >= \(LiftGate.nearMedianDBm)"
        let decision: LiftGate.Decision
        switch answer.kind {
        case .presence(let status):
            let word: String
            switch status {
            case .unlocked: word = "unlocked"
            case .locked: word = "locked"
            case .off: word = "off"
            }
            // 每 2 秒一条：手机的状态变了才写，没变每分钟最多一行
            if logThrottle.shouldLog("presence.\(id)", value: word, at: now, every: Self.repeatLogEvery) {
                Self.log("lift: presence from \(id.uuidString): \(word), nonce \(Self.short(answer.nonce)), counter \(answer.counter), \(rssiText)")
            }
            decision = gate.presence(status, nonce: answer.nonce, at: now)
            if !wasArmed && gate.edgeArmed {
                Self.log("lift: edge armed for \(id.uuidString) (locked seen after cover)")
            }
            // 只对本次盖幕布新鲜 nonce 的回答更新开关状态，避免上一次的迟到包误停当前轮询
            let freshForThisCover: Bool
            switch decision {
            case .refuse(.notCovered), .refuse(.unknownNonce), .refuse(.staleNonce):
                freshForThisCover = false
            default:
                freshForThisCover = true
            }
            if freshForThisCover {
                if status == .off {
                    peer.lastOffProbeAt = now
                    if !peer.autoLiftOff {
                        peer.autoLiftOff = true
                        Self.log("lift: auto-lift off on \(id.uuidString); RSSI every 2s, poll every 120s")
                    }
                } else if peer.autoLiftOff {
                    peer.autoLiftOff = false
                    peer.lastOffProbeAt = .distantPast
                    Self.log("lift: auto-lift re-enabled on \(id.uuidString); resuming 2s poll")
                }
            }
        case .liftNow:
            Self.log("lift: lift-now request from \(id.uuidString), nonce \(Self.short(answer.nonce)), counter \(answer.counter), \(rssiText)")
            decision = gate.liftNow(nonce: answer.nonce, at: now)
        }
        gates[id] = gate

        let isLiftNow = answer.kind == .liftNow
        let label = isLiftNow ? "lift-now result" : "lift decision"
        switch decision {
        case .lift:
            Self.log("lift: \(label): lifted (\(rssiText))")
            if let reply = authority.liftResultMessage(.lifted, counter: answer.counter, for: id) { send(reply, to: peer) }
            onLift?()
        case .refuse(let why):
            let reason = Self.describe(why)
            if isLiftNow || logThrottle.shouldLog("refuse.\(id)", value: reason, at: now, every: Self.repeatLogEvery) {
                Self.log("lift: \(label): refused, \(reason)")
            }
            if isLiftNow {
                let status = LiftGate.resultStatus(for: why)
                if let reply = authority.liftResultMessage(status, counter: answer.counter, for: id) { send(reply, to: peer) }
            }
        }
    }

    private static func describe(_ refusal: LiftGate.Refusal) -> String {
        switch refusal {
        case .notCovered: return "curtain not covered"
        case .unknownNonce: return "nonce unknown or already used"
        case .staleNonce: return "nonce stale (older than \(Int(LiftGate.challengeLifetime))s or from before cover)"
        case .toggleOff: return "phone setting off"
        case .phoneLocked: return "phone locked"
        case .edgeNotArmed: return "edge rule: no locked report from this phone since cover"
        case .notNear(let median): return "not near (median \(median) < \(LiftGate.nearMedianDBm))"
        case .noRSSI(let samples): return "not near (only \(samples) fresh rssi samples, need \(LiftGate.rssiSamples))"
        }
    }

    private static func short(_ nonce: Data) -> String {
        nonce.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private func handle(_ command: String, phoneID: UUID, peer: Peer) {
        // 手机名区分大小写，先于下面的 lowercased 处理
        if command.hasPrefix("name:") {
            applyName(command, phoneID: phoneID)
            return
        }
        let lower = command.lowercased()
        if lower.hasPrefix("awake:") {
            // 收据已经先发了；改保持唤醒（改的时候不报），再把结果报给所有连着的手机（蓝牙 + 网络）
            if applyKeepAwake(lower, phoneID: phoneID) { reportKeepAwake() }
            return
        }
        if lower.hasPrefix("peep:") {
            Self.log("phone \(phoneID.uuidString) anti-peep command \(lower)")
            onAntiPeep?(lower)
            return
        }
        switch lower {
        case "lift-poll":
            // 手机要撤下：马上要一个新 nonce，不等下一个 2 秒。收据已经排在前面。
            // 若刚盖上、新鲜 RSSI 样本还不够 3 个，先快采凑齐再发 Poll，避免手机立刻回 LiftNow 误判太远
            guard curtainClosed else { return }
            Self.log("lift: lift-poll from \(phoneID.uuidString)")
            if gate(for: phoneID).rssiMedian(at: Date()).median != nil {
                peer.peripheral.readRSSI()
                poll(peer, behindPendingWrites: true)
            } else {
                peer.pendingManualPoll = true
                peer.manualPollDeadline?.cancel()
                let fallback = DispatchWorkItem { [weak self, weak peer] in
                    guard let self, let peer, peer.pendingManualPoll else { return }
                    peer.pendingManualPoll = false
                    peer.manualPollDeadline = nil
                    self.poll(peer, behindPendingWrites: true)
                }
                peer.manualPollDeadline = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.manualPollFallback, execute: fallback)
                peer.peripheral.readRSSI()
            }
        case "ping":
            // 握手确认 / 重连时表明身份：把现在的幕布状态、保持唤醒与防偷窥状态告诉它
            if let state = authority.stateMessage(closed: curtainClosed, for: phoneID) { send(state, to: peer) }
            sendKeepAwake(to: peer)
            sendAntiPeep(to: peer)
            if !windowOpen { central?.stopScan() }
        case "unpair":
            // 顺序：签名的 Ack 0 已经在 receive 里先排进写队列，这里才删钥匙，写完再断开
            Self.log("phone \(phoneID.uuidString) asked to unpair")
            let notice = authority.revoke(phoneID)
            gateway.notifyRevoked(phoneID, notice: notice)
            peer.phoneID = nil
            forget(phoneID)
            peer.disconnectAfterWrites = true
            if let inbox = peer.inbox { pump(peer, inbox) }
            if !shouldRun { central?.stopScan() }
        case let other where !other.isEmpty:
            Task { @MainActor in await self.onCommand?(other) }
        default:
            break
        }
    }

    /// name:<手机名>（蓝牙和网络共用）：存起来给「手机」页显示。手机名区分大小写
    private func applyName(_ command: String, phoneID: UUID) {
        let trimmed = String(command.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = String(decoding: PairingCrypto.utf8Prefix(trimmed, maxBytes: Self.maxNameBytes), as: UTF8.self)
        Self.log("phone \(phoneID.uuidString) name: \(name)")
        updateMetadata(phoneID) { $0["name"] = name }
    }

    /// awake:*（蓝牙和网络共用）：改保持唤醒，改的时候 AppDelegate 的 onChange 不报（handlingAwake）。返回认不认识
    private func applyKeepAwake(_ lower: String, phoneID: UUID) -> Bool {
        handlingAwake = true
        let known = onKeepAwake?(lower) ?? false
        handlingAwake = false
        Self.log("phone \(phoneID.uuidString) keep-awake command \(lower)\(known ? "" : " (unknown, ignored)")")
        return known
    }

    /// 一条连接第一次认出是哪台手机：这个标识的退避 / 拉黑记录都清掉；
    /// 同一台手机别的还没认身份的连接（iPhone 会用好几个标识出现）悄悄断掉，不拉黑
    private func identified(_ peer: Peer, as phoneID: UUID) {
        let id = peer.peripheral.identifier
        ignored.forgive(id)
        knownHold.forgive(id)
        identifierBackoff[id] = nil
        discoveryLimiter.succeeded(id)
        logConnectTiming(peer)
        let known = knownEntries()
        for other in peers.values where other !== peer && other.phoneID == nil && !other.quietCancel {
            guard KnownPeripherals.phoneID(of: other.peripheral.identifier, in: known) == phoneID else { continue }
            cancelQuietly(other, why: "duplicate link to phone \(phoneID.uuidString), already identified on \(id.uuidString)")
        }
    }

    /// 连上了：这么久还没订阅上发件箱就断开（不拉黑），交给正常重连。只认这一次连接（同一个标识重连了不算）
    private func scheduleSetupCheck(_ peer: Peer) {
        let id = peer.peripheral.identifier
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.setupTimeout) { [weak self, weak peer] in
            guard let self, let peer, self.peers[id] === peer, !peer.subscribed,
                  peer.peripheral.state == .connected else { return }
            Self.log("peripheral \(id.uuidString) not subscribed within \(Int(Self.setupTimeout))s of connecting; disconnecting")
            self.central?.cancelPeripheralConnection(peer.peripheral)
        }
    }

    /// 第一次认出身份：写一行从扫到 / 发起连接 → 连上 → 订阅 → 认出身份各花了多少毫秒（量「手机 App 打开到连上」用）
    private func logConnectTiming(_ peer: Peer) {
        let now = Date()
        func ms(_ from: Date?, _ to: Date?) -> String {
            guard let from, let to else { return "?" }
            return String(Int((to.timeIntervalSince(from) * 1000).rounded()))
        }
        let start = peer.discoveredAt ?? peer.connectRequestedAt
        let via = peer.discoveredAt != nil ? "scan" : "pending"
        Self.log("phone connect: discovered→connected→identified \(ms(start, peer.connectedAt)) ms → \(ms(peer.connectedAt, now)) ms "
                 + "(subscribed at +\(ms(peer.connectedAt, peer.subscribedAt)) ms; total \(ms(start, now)) ms; via \(via)) on \(peer.peripheral.identifier.uuidString)")
    }

    /// 窗口关着时订阅上了却说不出身份：认得 + 配过对的手机等 8 s，还不说就断开、静默 3 s → 5 s（封顶）再连；
    /// 别的外设等 30 s，断开、暂时不理（30 s → … → 5 min 翻倍；没配过也不认得的本次运行不再理）。
    /// 计时绑在这一次连接上：同一个标识断了又连上，老的计时不会算到新连接头上。
    private func scheduleIdentifyCheck(_ peer: Peer) {
        let id = peer.peripheral.identifier
        let kind = NoIdentifyPolicy.kind(paired: isPaired, known: knownEntries().contains { $0.identifier == id })
        let timeout = NoIdentifyPolicy.identifyTimeout(kind)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self, weak peer] in
            guard let self, let peer, self.peers[id] === peer, peer.phoneID == nil, !self.windowOpen,
                  peer.peripheral.state == .connected else { return }
            let now = Date()
            let t = Int(timeout)
            switch kind {
            case .knownPaired:
                let d = self.knownHold.ignore(id, at: now) ?? 0
                Self.log("hold: known paired peripheral \(id.uuidString) did not identify within \(t)s of subscribing; short hold \(Int(d))s (max \(Int(NoIdentifyPolicy.knownHoldCap))s), then reconnecting")
                self.scheduleHoldResume(id, after: d)
            case .timed, .permanent:
                if let d = self.ignored.ignore(id, at: now, permanent: kind == .permanent) {
                    Self.log("ignore: peripheral \(id.uuidString) did not identify within \(t)s of subscribing; ignoring it for \(Int(d))s")
                } else {
                    Self.log("ignore: peripheral \(id.uuidString) did not identify within \(t)s of subscribing; ignoring it this session")
                }
            }
            self.central?.cancelPeripheralConnection(peer.peripheral)
        }
    }

    /// 订阅上了、认得的配对手机却迟迟不表明身份：往它的收件箱写一条签名的幕布状态，用写入把后台的 App 叫醒。
    /// 日志里有 153 次订阅后 8 秒都没有 ping、断开重连后又秒回（订阅没叫醒 App），每次空耗 13～15 秒（2026-12-17）。
    /// 手机收到验过签名的消息就算确认、再发 name: 表明身份；这里不因此认身份，认身份仍只看手机的签名命令
    private static let identifyNudgeDelay: TimeInterval = 1.5

    private func scheduleIdentifyNudge(_ peer: Peer) {
        let id = peer.peripheral.identifier
        guard isPaired, let phoneID = KnownPeripherals.phoneID(of: id, in: knownEntries()) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.identifyNudgeDelay) { [weak self, weak peer] in
            guard let self, let peer, self.peers[id] === peer, peer.phoneID == nil, peer.subscribed,
                  peer.peripheral.state == .connected,
                  let state = self.authority.stateMessage(closed: self.curtainClosed, for: phoneID) else { return }
            Self.log("identify: \(id.uuidString) silent \(Self.identifyNudgeDelay)s after subscribing; writing signed state to wake the phone app")
            self.send(state, to: peer)
        }
    }

    /// 短静默到点：接着连这个标识（不等 30 秒一次的健康检查；扫到它也会连，这里是兜底，保证一直有东西在重试）
    private func scheduleHoldResume(_ id: UUID, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.1) { [weak self] in
            guard let self, self.shouldRun, self.peers[id] == nil, !self.isIgnored(id, at: Date()),
                  !self.holdingAfterEarlyDrops, self.identifierBackoff[id].map({ !$0.holding(at: Date()) }) ?? true,
                  !self.peers.values.contains(where: { $0.phoneID != nil }) else { return }
            self.pendKnown(reason: "pending reconnect after short hold", bypassIgnore: false)
        }
    }

    /// 蓝牙这条链路上的每个事件都写一行，卡住时不用猜是物理连接、GATT，还是消息没过来
    /// 自测把日志接走，不写真的 ble.log
    static var logOverride: ((String) -> Void)?

    static func log(_ text: String) {
        if let logOverride { logOverride(text); return }
        BLELogFile.shared.write(text)
        NSLog("LockCurtain BLE: %@", text)
    }
}

// MARK: - CBCentralManagerDelegate

extension PhonePairing: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Self.log("central state \(central.state.rawValue)")
        switch central.state {
        case .poweredOn: radio = .on
        case .poweredOff: radio = .off
        case .unauthorized: radio = .unauthorized
        case .unsupported: radio = .unsupported
        default: break
        }
        switch central.state {
        case .poweredOn:
            if phase == .bluetoothOff || phase == .unauthorized { phase = windowOpen ? .waiting : .idle }
            resume(fresh: true)
        case .poweredOff, .resetting:
            // 蓝牙关掉时系统不会逐个回调断开，连接全都作废：清掉旧连接，否则重新开蓝牙后以为手机还连着，不再扫也不再连
            if !peers.isEmpty {
                Self.log("bluetooth off: dropping \(peers.count) stale peer(s)")
                for peer in peers.values { if let id = peer.phoneID { gates[id]?.resetRSSI() } }
                peers.removeAll()
                updateRSSITimer()
            }
            if central.state == .poweredOff { phase = .bluetoothOff }
        case .unauthorized:
            phase = .unauthorized
        case .unsupported:
            phase = .unsupported
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let id = peripheral.identifier
        // 允许重复上报：已经连着的不再管；还挂着没连上的，它都在广播了还卡着就重挂
        if peers[id] != nil {
            if shouldRun { reissueStalePending(onlyFor: id, discovered: true) }
            return
        }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "(no name)"
        let firstThisScan = seenThisScan.insert(id).inserted
        guard shouldRun else { return }
        let now = Date()
        if isIgnored(id, at: now) {
            // 认得的手机的短静默至多 5 s；不认得的才是长的。每个广播包都报一次，只写第一次
            if firstThisScan { Self.log("discovered \(id.uuidString) name=\(name) rssi=\(RSSI) (ignored for now)") }
            return
        }
        // 扫到我们的服务 UUID：马上连。退避中（早断 / 这个标识没服务）也是第一次扫到马上连，
        // 之后同一个标识每 30 秒最多一次——每个广播包都报一次，连上就断的话不能每包都连。
        // 早断计数只在订阅 / 认出身份成功时才清零
        let missing = identifierBackoff[id]?.holding(at: now) ?? false
        // 「没服务」退避中、广播里只有哈希过的服务 UUID（iOS 后台广播的溢出区）：不算「App 在跑」。
        // 实测 App 进程没了时手机照样发这种广播，GATT 里却没有我们的服务，按扫到就连会每 15 秒空连一次、
        // 连几个小时（2026-12-12 连了 455 次）。等退避到点由挂起式连接去试；App 在前台时广播带明文 UUID，照旧马上连
        let plainUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        if missing, !plainUUIDs.contains(Self.serviceUUID) {
            if logThrottle.shouldLog("discover.hashedOnly.\(id)", value: "held", at: now, every: Self.repeatLogEvery) {
                Self.log("backoff: \(id.uuidString) advertising hashed service UUID only (app not in foreground); waiting for missing-service backoff")
            }
            return
        }
        let holding = holdingAfterEarlyDrops || missing
        // 认得的手机「没有服务」的退避：扫到时的连接间隔跟着退避走（3/6/12 s，最长 15 s）；别的退避照旧 30 s
        let interval = missing && !holdingAfterEarlyDrops
            ? NoIdentifyPolicy.missingServiceDiscoverInterval(backoff: lastMissingDelay[id] ?? DiscoveryConnectLimiter<UUID>.interval)
            : DiscoveryConnectLimiter<UUID>.interval
        guard discoveryLimiter.allow(id, holding: holding, interval: interval, at: now) else {
            if logThrottle.shouldLog("discover.hold.\(id)", value: "held", at: now, every: Self.repeatLogEvery) {
                Self.log("backoff: \(id.uuidString) discovered during backoff; next connect in \(Int(discoveryLimiter.remaining(id, interval: interval, at: now).rounded(.up)))s")
            }
            return
        }
        Self.log("discovered \(id.uuidString) name=\(name) rssi=\(RSSI)\(holding ? " (during backoff: at most one connect per \(Int(interval))s)" : "")")
        connect(peripheral, reason: holding ? "discovered by scan during backoff" : "discovered by scan", discoveredAt: now)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Self.log("connected \(peripheral.identifier.uuidString)")
        let peer = peers[peripheral.identifier] ?? Peer(peripheral)
        peers[peripheral.identifier] = peer
        peer.connectedAt = Date()
        peer.pendingSince = nil
        peer.ignoreStaleDisconnect = false
        peripheral.delegate = self
        // 同一台手机已经在别的标识上认过身份：这条是重复的，悄悄断掉（不拉黑）
        if let phone = KnownPeripherals.phoneID(of: peripheral.identifier, in: knownEntries()),
           peers.values.contains(where: { $0 !== peer && $0.phoneID == phone }) {
            cancelQuietly(peer, why: "duplicate link to phone \(phone.uuidString), already identified on another identifier")
            return
        }
        peripheral.discoverServices([Self.serviceUUID])
        updateRSSITimer()
        scheduleSetupCheck(peer)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if ignoreStaleCallback(for: peripheral, what: "connect failure") { return }
        Self.log("failed to connect \(peripheral.identifier.uuidString): \(error?.localizedDescription ?? "no error")")
        peers[peripheral.identifier] = nil
        startScan()
    }

    /// 重挂的那次之前被取消的连接又报了一次：不理；要是重挂被它吃掉了（又成了没在连），再挂一次
    private func ignoreStaleCallback(for peripheral: CBPeripheral, what: String) -> Bool {
        guard let peer = peers[peripheral.identifier], peer.ignoreStaleDisconnect, peer.connectedAt == nil else { return false }
        peer.ignoreStaleDisconnect = false
        Self.log("ignoring \(what) for \(peripheral.identifier.uuidString) from the cancelled pending connect")
        if peripheral.state == .disconnected, let central {
            peer.pendingSince = Date()
            central.connect(peripheral, options: nil)
        }
        return true
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if ignoreStaleCallback(for: peripheral, what: "disconnect") { return }
        let id = peripheral.identifier
        let peer = peers[id]
        let wasReady = peer?.subscribed ?? false
        let duration = peer?.connectedAt.map { String(format: "%.1fs", Date().timeIntervalSince($0)) } ?? "?"
        Self.log("disconnected \(id.uuidString) after \(duration), ready=\(wasReady): \(error?.localizedDescription ?? "no error")")
        let wasIdentified = peer?.phoneID != nil
        let quiet = peer?.quietCancel ?? false
        let serviceMissing = peer?.serviceMissing ?? false
        if let phone = peer?.phoneID {
            gates[phone]?.resetRSSI()
            if authority.pairedPhoneIDs.contains(phone) { touchLastSeen(phone) }
        }
        peers[id] = nil
        updateRSSITimer()
        let now = Date()
        let known = knownEntries().contains { $0.identifier == id }

        if quiet {
            // 我们自己断的（重复连接 / 服务变了 / 链路死了）：不算早断
        } else if serviceMissing && known && isPaired {
            // 认得的手机、但上面没有我们的服务：手机 App 没在跑（被划掉 / 手机重启过），不算早断。
            // 这个标识退避一下再挂；扫描一直开着，App 一打开就扫到、马上连
            var backoff = identifierBackoff[id] ?? ReconnectBackoff(base: Self.missingServiceBase, cap: Self.missingServiceCap)
            let d = backoff.fail(at: now)
            identifierBackoff[id] = backoff
            lastMissingDelay[id] = d
            // 刚试过：扫到它也要等够这一档的间隔再连（不然 0.3 s 后扫到又连一次，台阶一下子爬上去）
            discoveryLimiter.noteAttempt(id, at: now)
            Self.log("backoff: \(id.uuidString) has no LockCurtain service (phone app not running or still starting); not an early drop, re-pending in \(Int(d))s "
                     + "(step \(backoff.step), staircase \(Int(Self.missingServiceBase))s doubling to \(Int(Self.missingServiceCap))s; scan-connect every \(Int(NoIdentifyPolicy.missingServiceDiscoverInterval(backoff: d)))s)")
            DispatchQueue.main.asyncAfter(deadline: .now() + d + 0.1) { [weak self] in
                guard let self, self.shouldRun, self.peers[id] == nil,
                      self.identifierBackoff[id].map({ !$0.holding(at: Date()) }) ?? false else { return }
                if self.peers.values.contains(where: { $0.phoneID != nil }) { return }
                self.pendKnown(reason: "pending reconnect after missing service backoff", bypassIgnore: false)
            }
        } else if !wasReady && shouldRun && !isIgnored(id, at: now) {
            switch earlyDrops.noteDrop(paired: isPaired, at: now) {
            case .keepGoing:
                Self.log("early drop \(earlyDrops.drops)/\(EarlyDropPolicy.maxEarlyDrops)")
            case .backoff(let d):
                Self.log("early drop \(earlyDrops.drops) (paired): backoff \(Int(d))s before pending reconnects; scanning stays on")
                scheduleEarlyDropResume(after: d)
            case .stop:
                // 没配过手机（只开着配对窗口）：硬停，等重新打开窗口
                stoppedAfterEarlyDrops = true
                central.stopScan()
                for p in peers.values { central.cancelPeripheralConnection(p.peripheral) }
                Self.log("stopped after \(EarlyDropPolicy.maxEarlyDrops) early drops (not paired); reopen the pairing window to retry")
                return
            }
        }
        guard shouldRun, !isIgnored(id, at: now) else { startScan(); return }
        // 认得的手机、我们自己悄悄断的（服务重建 / 退订…，多半是手机 App 刚重新启动）：马上重连，不等扫描
        // （同一台手机已经在别的标识上认过身份时，这条是重复的，不再连回来）
        let quietRestart = quiet && known && isPaired && !peers.values.contains { $0.phoneID != nil }
        if (wasIdentified || quietRestart) && isPaired {
            if holdingAfterEarlyDrops {
                Self.log("backoff: early-drop hold; not re-pending \(id.uuidString) yet")
            } else {
                connect(peripheral, reason: quietRestart && !wasIdentified ? "pending reconnect after quiet cancel (known phone)" : "pending reconnect after drop")
            }
        }
        startScan()
    }
}

// MARK: - CBPeripheralDelegate

extension PhonePairing: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            Self.log("service not found on \(peripheral.identifier.uuidString): \(error?.localizedDescription ?? "-")")
            peers[peripheral.identifier]?.serviceMissing = true
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([Self.outboxUUID, Self.inboxUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let peer = peers[peripheral.identifier] else { return }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == Self.outboxUUID { peer.outbox = characteristic }
            if characteristic.uuid == Self.inboxUUID { peer.inbox = characteristic }
        }
        guard let outbox = peer.outbox, peer.inbox != nil else {
            Self.log("characteristics missing on \(peripheral.identifier.uuidString): \(error?.localizedDescription ?? "-")")
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        Self.log("services ready on \(peripheral.identifier.uuidString) (max write \(peripheral.maximumWriteValueLength(for: .withoutResponse)))")
        peripheral.setNotifyValue(true, for: outbox)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.outboxUUID, let peer = peers[peripheral.identifier] else { return }
        if let error {
            Self.log("subscribe failed on \(peripheral.identifier.uuidString): \(error.localizedDescription)")
            return
        }
        let wasSubscribed = peer.subscribed
        peer.subscribed = characteristic.isNotifying
        if characteristic.isNotifying, !wasSubscribed { peer.subscribedAt = Date() }
        Self.log("\(characteristic.isNotifying ? "subscribed" : "unsubscribed") outbox on \(peripheral.identifier.uuidString)")
        if characteristic.isNotifying {
            resetEarlyDrops(reason: "subscribed")
            discoveryLimiter.succeeded(peripheral.identifier)
            // 计时从订阅上开始（不是从连上开始）：手机后台时表明身份要好几秒
            if !wasSubscribed, !windowOpen {
                scheduleIdentifyCheck(peer)
                scheduleIdentifyNudge(peer)
            }
        } else if peripheral.state == .connected {
            // 连着却退订了（手机那边服务重建过）：这条连接没用了，断开交给正常重连
            cancelQuietly(peer, why: "outbox no longer notifying")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard invalidatedServices.contains(where: { $0.uuid == Self.serviceUUID }),
              let peer = peers[peripheral.identifier] else { return }
        // 手机的服务重建了（App 重启而连接没断）：旧的特征都作废了，断开交给正常重连。
        // 这是「App 刚启动」的信号：这个标识的「没有服务」退避 / 短静默都清掉，马上重连（断开回调里连）
        let id = peripheral.identifier
        identifierBackoff[id] = nil
        lastMissingDelay[id] = nil
        knownHold.forgive(id)
        discoveryLimiter.succeeded(id)
        Self.log("service republished on \(id.uuidString) (phone app restarting?): clearing its backoff, reconnecting at once")
        cancelQuietly(peer, why: "LockCurtain service invalidated (didModifyServices)")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.outboxUUID, let peer = peers[peripheral.identifier],
              let chunk = characteristic.value, error == nil else { return }
        if let message = peer.assembler.feed(chunk) {
            receive(message, from: peer)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let peer = peers[peripheral.identifier], let inbox = peer.inbox else { return }
        peer.writing = false
        if let error {
            peer.writeErrors += 1
            Self.log("write to inbox of \(peripheral.identifier.uuidString) failed (\(peer.writeErrors)/\(Self.maxWriteErrors)): \(error.localizedDescription)")
            peer.writeQueue.removeAll()
            if peer.writeErrors >= Self.maxWriteErrors {
                cancelQuietly(peer, why: "\(peer.writeErrors) consecutive write errors")
                return
            }
        } else {
            peer.writeErrors = 0
        }
        pump(peer, inbox)
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let rid = peripheral.identifier.uuidString
        if let error {
            if logThrottle.shouldLog("rssi.\(rid)", value: "failed", at: Date(), every: Self.repeatLogEvery) {
                Self.log("rssi \(rid) read failed: \(error.localizedDescription)")
            }
        } else {
            // 每 2 秒读一次：每分钟最多写一行
            if logThrottle.shouldLog("rssi.\(rid)", value: "ok", at: Date(), every: Self.repeatLogEvery) {
                Self.log("rssi \(rid) \(RSSI) (logged at most once a minute)")
            }
            if let peer = peers[peripheral.identifier], let id = peer.phoneID {
                let now = Date()
                var gate = gate(for: id)
                gate.recordRSSI(RSSI.intValue, at: now)
                gates[id] = gate
                if peer.pendingManualPoll {
                    if gate.rssiMedian(at: now).median != nil {
                        peer.pendingManualPoll = false
                        peer.manualPollDeadline?.cancel()
                        peer.manualPollDeadline = nil
                        poll(peer, behindPendingWrites: true)
                    } else if curtainClosed, peripheral.state == .connected {
                        // 样本还不够：回调一到就读下一次（一次读本身就要一个连接间隔，不用再人为隔开）
                        peripheral.readRSSI()
                    }
                }
            }
        }
    }
}

/// App 自己的日志文件夹：~/Library/Logs/LockCurtain/（调试版 LockCurtain Debug/）。
/// 不放 /tmp：/tmp 所有用户共享，日志里有手机标识。右键菜单和 设置 › 权限 › 排查信息 的「打开日志文件夹」打开这里
enum LogFolder {
    static let url: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs", isDirectory: true)
        let name = Bundle.main.bundleIdentifier?.hasSuffix(".debug") == true ? "LockCurtain Debug" : "LockCurtain"
        return base.appendingPathComponent(name, isDirectory: true)
    }()

    static func file(_ name: String) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.appendingPathComponent(name)
    }

    static func open() {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    /// 老版本写在 /tmp 的蓝牙日志：删掉（只删自己的，别的用户的删不掉也不管）
    static func removeLegacyTmpLog() {
        for p in ["/tmp/lockcurtain-ble.log", "/tmp/lockcurtain-ble.log.1"] {
            if let owner = (try? FileManager.default.attributesOfItem(atPath: p))?[.ownerAccountID] as? NSNumber,
               owner.uint32Value == getuid() {
                try? FileManager.default.removeItem(atPath: p)
            }
        }
    }
}

/// 蓝牙日志 ble.log（在 LogFolder 里）：一个 DateFormatter、一个一直开着的 FileHandle；满 2 MB 改名成 .1（只留一个）重新开
final class BLELogFile: @unchecked Sendable {
    static let shared = BLELogFile(path: LogFolder.file("ble.log").path)

    private let path: String
    private let lock = NSLock()
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()
    private var handle: FileHandle?
    private var size: UInt64 = 0

    init(path: String) { self.path = path }

    func write(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = Data("[\(formatter.string(from: Date()))] \(text)\n".utf8)
        // 有人把日志删了（想从头看）：重新开一个，别往删掉的文件里写
        if handle == nil || !FileManager.default.fileExists(atPath: path) {
            try? handle?.close()
            open()
        }
        if LogRotation.needsRotation(size: size) {
            try? handle?.close()
            handle = nil
            let old = path + ".1"
            try? FileManager.default.removeItem(atPath: old)
            try? FileManager.default.moveItem(atPath: path, toPath: old)
            open()
        }
        guard let handle else { return }
        handle.write(line)
        size += UInt64(line.count)
    }

    private func open() {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        handle = FileHandle(forWritingAtPath: path)
        size = (try? handle?.seekToEnd()) ?? 0
    }
}
