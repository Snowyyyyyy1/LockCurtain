// SleepLog.swift —— 读电源断言和睡眠/唤醒事件：直接读 powerd 的 ASL 文件，读不到再退回解析 `pmset -g log`
//
// 快路径（SleepLogReader.readRecentLog）：/private/var/log/powermanagement/YYYY.MM.DD.asl 是 powerd 写的
// 二进制 ASL 文件，`pmset -g log` 的内容和它们一一对得上。直接按 ASL 键取字段（SleepLogASL），不用跑 pmset、
// 不用正则；读过的记录按 ASLMessageID 记住，下次只读更新的（SleepLogASLCache）。
// 实测（2026-12-06，macOS 27.2，最近 25 小时约 1.3 万条断言）：冷读 361 ms、热读 1 ms 以内，pmset 要 4.9 秒再加解析 0.4 秒；
// 算出的 24 小时账本和解析 pmset 文本的完全一样。ASL 还多读到进程名带括号的断言（如「T3 Code (Nightly)」），文本正则漏掉了它们。
//
// 移植自 mac-sleep-doctor 的 Sources/Models/PowerLog.swift（只保留断言与睡眠/唤醒事件）、
// Sources/Clients/PowerLogParser.swift、Sources/Clients/PowerLogClient.swift（readLog 部分，改为同步）。
// 唤醒请求（Wake Requests）、延迟（Delays）和 WakeTime 没有移植。
//
// 日志格式示例（来自 macOS 27.2 上 57k 行的真实日志）：
//
//   2026-09-22 21:36:36 +0800 Assertions          \tPID 3527(nsurlsessiond) Created SystemIsActive "NSURLSessionTask 5A00F064..." 00:00:00  id:0x0xc0000856e [System: ...]
//   2026-09-22 21:54:44 +0800 Sleep               \tEntering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active Using Batt (Charge:79%) 123 secs
//   2026-09-22 21:56:47 +0800 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to smc.sysState.Wake(0x70070000) wifibt SMC.OutboxNotEmpty bluetooth-pcie/ Using BATT (Charge:79%) 10 secs
//
// 时间戳带有 `+0800` 这样的偏移量。解析时必须使用这个偏移，不能用本机时区：
// 否则跨夏令时切换时，同一块墙上时间会被解析错。

import Foundation
import asl

/// 日志中的一条断言记录。
struct AssertionLogEntry: Sendable, Hashable {
    /// 真实日志中出现过的全部动作词。漏掉一个会悄悄破坏统计，所以用测试锁定这个集合。
    enum Action: String, Sendable {
        case created = "Created"
        case released = "Released"
        case summary = "Summary"
        case timedOut = "TimedOut"
        case turnedOn = "TurnedOn"
        case turnedOff = "TurnedOff"
        case clientDied = "ClientDied"
        case capExpired = "CapExpired"

        /// 该动作是否结束断言的一段有效区间。
        var closesInterval: Bool {
            switch self {
            case .released, .timedOut, .turnedOff, .clientDied, .capExpired: true
            case .created, .turnedOn, .summary: false
            }
        }

        /// 该动作是否开始断言的一段有效区间。
        var opensInterval: Bool {
            switch self {
            case .created, .turnedOn: true
            case .released, .timedOut, .turnedOff, .clientDied, .capExpired, .summary: false
            }
        }
    }

    let timestamp: Date
    let pid: pid_t
    let processName: String
    let action: Action
    let type: String
    let name: String
    /// 内核在这一行报告的累计时长（秒）。
    let reportedDuration: Double
    let assertionID: String
}

/// 一次睡眠或唤醒事件。
struct SleepEvent: Sendable, Hashable {
    enum Kind: String, Sendable {
        case sleep = "Sleep"
        case darkWake = "DarkWake"
        case wake = "Wake"

        var label: String {
            switch self {
            case .sleep: "睡眠"
            case .darkWake: "后台唤醒"
            case .wake: "唤醒"
            }
        }
    }

    let timestamp: Date
    let kind: Kind
    let reason: String
    /// 前一段睡眠状态持续的秒数（日志报告了才有）。
    let duration: Double
    let powerSource: String?
    let batteryPercent: Int?

    /// 是否为空闲睡眠（而不是维护性唤醒）。
    var isIdleSleep: Bool {
        reason.hasPrefix("Idle") || reason.hasPrefix("Sleep Service")
            || reason.hasPrefix("Maintenance") || reason == "Sleep"
    }
}

/// 一次解析的结果。
struct SleepLog: Sendable {
    var assertions: [AssertionLogEntry] = []
    var events: [SleepEvent] = []
    var parsedAt: Date = .distantPast
    /// 源文本的行数，用于界面底部的「已解析 N 行」。
    var sourceLineCount: Int = 0

    static let empty = SleepLog()
}

/// 解析 `pmset -g log` 的文本。
enum SleepLogParser {

    // MARK: - 正则
    //
    // 时间戳（`2026-09-22 21:36:36 +0800`）已在循环里单独取出，这些正则只匹配
    // 时间戳之后的部分，但仍保留时间戳格式作为前缀校验。

    /// 断言生命周期。真实日志中出现过的动作词计数：
    /// Created 8002, Released 43595, Summary 3009, TimedOut 341, TurnedOn 137,
    /// TurnedOff 95, ClientDied 32, CapExpired 7。
    private static let assertionRegex = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4}\s+Assertions\s+PID (\d+)\(([^)]*)\) (\w+) (\w+) "([^"]*)" (\d+):(\d+):(\d+)\s+id:(\S+)"#
    )

    /// `Entering Sleep state due to 'Reason':... N secs`，原因用单引号括起，可以含空格。
    private static let sleepRegex = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4} .*?Entering (Sleep|DarkWake|Wake) state due to '([^']*)'(.*?)(\d+) secs"#
    )

    /// `DarkWake from Source [flags] : due to <reason> Using BATT (Charge:79%) 10 secs`
    ///
    /// 原因止于字面上的 ` Using `，不能止于斜杠：真实原因里含斜杠（如 `RTP.multi-touch/HID Activity`），
    /// 按 `/` 切分会把它截断。`N secs` 在区间四舍五入为零时会省略。
    private static let darkWakeRegex = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4} .*?DarkWake from [^\[]*\[?[^\]]*\]?\s*:?\s*due to (.*?) Using (\w+) \(Charge:(\d+)%\)(?:\s+(\d+) secs)?"#
    )

    /// `Wake from Source [flags] : due to <reason> Using AC (Charge:65%)`
    /// 同时匹配 `DarkWake to FullWake from ...` 这种变体。
    private static let wakeRegex = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4} .*?(?:DarkWake to FullWake|Wake) from [^\[]*\[?[^\]]*\]?\s*:?\s*due to (.*?) Using (\w+) \(Charge:(\d+)%\)(?:\s+(\d+) secs)?"#
    )

    // MARK: - 入口

    /// 解析全文。since 不为 nil 时，时间早于 since 的行直接跳过。
    static func parse(_ text: String, since: Date? = nil) -> SleepLog {
        var log = SleepLog()
        log.parsedAt = Date()

        var lines = 0
        text.enumerateLines { line, _ in
            lines += 1
            // 一周的日志约 9 万行，这里按字节取固定列：line.count、index(offsetBy:) 要逐个字符数，太慢
            let u8 = line.utf8
            guard u8.count > 46 else { return }

            // 类别列：从第 26 个字节开始，固定 20 个字节，右侧空格填充
            let category = String(decoding: u8.dropFirst(26).prefix(20).prefix { $0 != 32 && $0 != 9 }, as: UTF8.self)
            guard category == "Assertions" || category == "Sleep"
                    || category == "DarkWake" || category == "Wake" else { return }

            // 时间戳是前 25 个字节 `yyyy-MM-dd HH:mm:ss +0800`；解析失败的行直接跳过
            guard let date = timestamp(u8), since.map({ date >= $0 }) ?? true else { return }

            if category == "Assertions" {
                if let entry = parseAssertion(line, date: date) {
                    log.assertions.append(entry)
                }
            } else if let event = parseEvent(line, date: date) {
                log.events.append(event)
            }
        }

        log.sourceLineCount = lines
        return log
    }

    /// `yyyy-MM-dd HH:mm:ss +0800` → Date，按行内的偏移换算，跨夏令时也对。
    /// 手写解析：DateFormatter 每行一次，一周的日志要好几秒
    static func timestamp(_ u8: String.UTF8View) -> Date? {
        let b = Array(u8.prefix(25))
        guard b.count == 25, b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-"), b[10] == UInt8(ascii: " "),
              b[13] == UInt8(ascii: ":"), b[16] == UInt8(ascii: ":"), b[19] == UInt8(ascii: " "),
              b[20] == UInt8(ascii: "+") || b[20] == UInt8(ascii: "-") else { return nil }
        func num(_ from: Int, _ len: Int) -> Int? {
            var v = 0
            for i in from..<from + len {
                guard (48...57).contains(b[i]) else { return nil }
                v = v * 10 + Int(b[i] - 48)
            }
            return v
        }
        guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2),
              let h = num(11, 2), let mi = num(14, 2), let s = num(17, 2),
              let oh = num(21, 2), let om = num(23, 2),
              (1...12).contains(mo), (1...31).contains(d), h < 24, mi < 60, s < 61 else { return nil }
        // 公历日期 → 1970-01-01 起的天数（Howard Hinnant 的 days_from_civil）
        let yy = mo <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let doy = (153 * (mo > 2 ? mo - 3 : mo + 9) + 2) / 5 + d - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        let offset = (oh * 3600 + om * 60) * (b[20] == UInt8(ascii: "-") ? -1 : 1)
        return Date(timeIntervalSince1970: Double(days * 86_400 + h * 3600 + mi * 60 + s - offset))
    }

    // MARK: - 字段解析

    private static func parseAssertion(_ line: String, date: Date) -> AssertionLogEntry? {
        guard let m = assertionRegex.firstMatch(in: line, range: line.fullNSRange),
              let pidRaw = string(line, m, 1),
              let pid = pid_t(pidRaw),
              let proc = string(line, m, 2),
              let actionRaw = string(line, m, 3),
              let type = string(line, m, 4),
              let name = string(line, m, 5),
              let hRaw = string(line, m, 6), let h = Int(hRaw),
              let mnRaw = string(line, m, 7), let mn = Int(mnRaw),
              let sRaw = string(line, m, 8), let s = Int(sRaw),
              let id = string(line, m, 9)
        else { return nil }

        // 未知动作词不丢弃这一行，而是当作 .created 处理（宁可多记，也不漏记）。
        let action = AssertionLogEntry.Action(rawValue: actionRaw) ?? .created
        return AssertionLogEntry(
            timestamp: date,
            pid: pid,
            processName: proc,
            action: action,
            type: type,
            name: name,
            reportedDuration: Double(h * 3600 + mn * 60 + s),
            assertionID: id
        )
    }

    private static func parseEvent(_ line: String, date: Date) -> SleepEvent? {
        // 必须先匹配 DarkWake：`Wake from ` 是 `DarkWake from ` 的子串，更具体的模式要优先。
        if let m = darkWakeRegex.firstMatch(in: line, range: line.fullNSRange),
           let reason = string(line, m, 1),
           let power = string(line, m, 2),
           let charge = string(line, m, 3) {
            return SleepEvent(
                timestamp: date,
                kind: .darkWake,
                reason: reason.trimmingCharacters(in: .whitespaces),
                // `N secs` 在区间为零时省略。
                duration: string(line, m, 4).flatMap(Double.init) ?? 0,
                powerSource: power,
                batteryPercent: Int(charge)
            )
        }

        if let m = wakeRegex.firstMatch(in: line, range: line.fullNSRange),
           let reason = string(line, m, 1),
           let power = string(line, m, 2),
           let charge = string(line, m, 3) {
            return SleepEvent(
                timestamp: date,
                kind: .wake,
                reason: reason.trimmingCharacters(in: .whitespaces),
                duration: string(line, m, 4).flatMap(Double.init) ?? 0,
                powerSource: power,
                batteryPercent: Int(charge)
            )
        }

        if let m = sleepRegex.firstMatch(in: line, range: line.fullNSRange),
           let kind = string(line, m, 1).flatMap(SleepEvent.Kind.init(rawValue:)),
           let reason = string(line, m, 2),
           let secs = string(line, m, 4) {
            return SleepEvent(
                timestamp: date,
                kind: kind,
                reason: reason,
                duration: Double(secs) ?? 0,
                powerSource: nil,
                batteryPercent: nil
            )
        }
        return nil
    }

    // MARK: - 辅助

    private static func string(_ line: String, _ match: NSTextCheckingResult, _ group: Int) -> String? {
        substring(line as NSString, match.range(at: group))
    }

    private static func substring(_ ns: NSString, _ range: NSRange) -> String? {
        guard range.location != NSNotFound, range.length > 0,
              range.location + range.length <= ns.length else { return nil }
        return ns.substring(with: range)
    }
}

extension StringProtocol {
    var fullNSRange: NSRange { NSRange(startIndex..<endIndex, in: self) }
}

/// 读取 `pmset -g log` 的错误。
enum SleepLogError: Error {
    case nonZeroExit(Int32)
    case undecodableOutput(Int)
}

// MARK: - ASL 字段

/// 一条 ASL 记录换成断言或睡眠/唤醒事件。字段名是 powerd 写的键（见文件头的实测说明）
enum SleepLogASL {
    enum Record: Sendable, Hashable {
        case assertion(AssertionLogEntry)
        /// 事件的 duration 先填 0，SleepLogASLCache 按下一条事件补上（和 pmset 的「N secs」一样）
        case event(SleepEvent)

        var timestamp: Date {
            switch self {
            case .assertion(let a): a.timestamp
            case .event(let e): e.timestamp
            }
        }
    }

    static let domainKey = "com.apple.iokit.domain"

    /// 只认 Assertions / Sleep / DarkWake / Wake 四个 domain；字段缺了或对不上返回 nil
    static func record(_ f: [String: String]) -> Record? {
        guard let domain = f[domainKey], let time = f["Time"].flatMap(Double.init) else { return nil }
        let date = Date(timeIntervalSince1970: time.rounded(.down))
        switch domain {
        case "Assertions":
            guard let pid = f["Process"].flatMap({ pid_t($0) }),
                  let actionRaw = f["Action"], let type = f["AssertType"], let id = f["AssertId"] else { return nil }
            // 未知动作词和文本解析一样当作 .created（宁可多记，也不漏记）
            return .assertion(AssertionLogEntry(
                timestamp: date, pid: pid, processName: f["ProcessName"] ?? "",
                action: AssertionLogEntry.Action(rawValue: actionRaw) ?? .created,
                type: type, name: f["AssertName"] ?? "",
                reportedDuration: f["AssertAge"].flatMap(age) ?? 0, assertionID: id))
        case "Sleep", "DarkWake", "Wake":
            guard let kind = SleepEvent.Kind(rawValue: domain), let message = f["Message"],
                  let reason = reason(message, kind: kind) else { return nil }
            return .event(SleepEvent(timestamp: date, kind: kind, reason: reason, duration: 0,
                                     powerSource: f["powersource"], batteryPercent: f["batterypercentage"].flatMap { Int($0) }))
        default:
            return nil
        }
    }

    /// `HH:MM:SS`（可能带尾随空格）→ 秒
    static func age(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 3, let h = Int(parts[0]), let m = Int(parts[1]), let s = Int(parts[2]) else { return nil }
        return Double(h * 3600 + m * 60 + s)
    }

    /// 和 SleepLogParser 取同样的原因：
    ///   Sleep：`Entering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active` → 引号里的
    ///   DarkWake / Wake：`DarkWake from Deep Idle [CDNP] : due to smc.sysState.Wake(0x70070000) wifibt/` → due to 之后的
    ///   （pmset 在后面拼上 ` Using BATT (Charge:79%)`，ASL 里电源和电量是单独的键）
    static func reason(_ message: String, kind: SleepEvent.Kind) -> String? {
        guard let due = message.range(of: "due to ") else { return nil }
        let rest = message[due.upperBound...]
        if kind == .sleep {
            guard rest.first == "'", let close = rest.dropFirst().firstIndex(of: "'") else { return nil }
            return String(rest[rest.index(after: rest.startIndex)..<close])
        }
        let text = rest.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }
}

/// 读过的 ASL 记录：按 ASLMessageID 递增追加，窗口外的剪掉。纯数据，测试直接喂记录
struct SleepLogASLCache: Sendable {
    private(set) var lastID: UInt64 = 0
    private(set) var records: [SleepLogASL.Record] = []

    /// 合并 id 比 lastID 大的新记录（按 id 升序传进来），再剪掉 since 之前的
    mutating func merge(_ batch: [(id: UInt64, record: SleepLogASL.Record)], since: Date) {
        for (id, record) in batch where id > lastID {
            records.append(record)
            lastID = id
        }
        if let keep = records.firstIndex(where: { $0.timestamp >= since }) {
            records.removeFirst(keep)
        } else {
            records.removeAll()
        }
    }

    /// 换成 SleepLog。睡眠和后台唤醒的时长 = 到下一条事件的秒数（最后一条为 0），和 pmset 的「N secs」一样；
    /// pmset 的 Wake 行不带时长，这里也记 0
    func log(parsedAt: Date = Date()) -> SleepLog {
        var log = SleepLog()
        log.parsedAt = parsedAt
        log.sourceLineCount = records.count
        for r in records {
            switch r {
            case .assertion(let a): log.assertions.append(a)
            case .event(let e): log.events.append(e)
            }
        }
        for i in log.events.indices {
            let e = log.events[i]
            guard e.kind != .wake, i + 1 < log.events.count else { continue }
            let next = log.events[i + 1].timestamp.timeIntervalSince(e.timestamp)
            log.events[i] = SleepEvent(timestamp: e.timestamp, kind: e.kind, reason: e.reason, duration: next,
                                       powerSource: e.powerSource, batteryPercent: e.batteryPercent)
        }
        return log
    }
}

/// 读电源日志。readRecentLog 读 ASL 文件（快），读不到退回 readSystemLog（跑 pmset）
enum SleepLogReader {
    static let aslDirectory = "/private/var/log/powermanagement"

    /// 增量缓存，后台线程读，锁住
    private static let aslLock = NSLock()
    private static var aslCache = SleepLogASLCache()
    private static var aslFiles: [String: FileStamp] = [:]

    private struct FileStamp: Equatable {
        let size: UInt64
        let modified: Date
    }

    /// since 到现在的断言和睡眠/唤醒事件。先读 ASL 文件；目录打不开或一个文件都读不了时，
    /// 退回跑 `pmset -g log` 再解析文本
    static func readRecentLog(since: Date) throws -> SleepLog {
        if let log = readASL(since: since) { return log }
        NSLog("SleepLog: 读不了 %@，退回 pmset -g log", aslDirectory)
        return SleepLogParser.parse(try readSystemLog(), since: since)
    }

    /// 文件按日期命名（powerd 用系统时区），往前多取两天，不管本进程的时区；记录本身用 Time 键筛
    private static func aslPaths(since: Date) -> [String]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: aslDirectory) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy.MM.dd"
        let floor = f.string(from: since.addingTimeInterval(-2 * 86_400))
        return names.filter { $0.hasSuffix(".asl") && $0.count == 14 && String($0.prefix(10)) >= floor }
            .sorted()
            .map { aslDirectory + "/" + $0 }
    }

    /// nil = 目录打不开或一个文件都读不了（调用方退回 pmset）
    static func readASL(since: Date) -> SleepLog? {
        guard let paths = aslPaths(since: since), !paths.isEmpty else { return nil }
        aslLock.lock()
        defer { aslLock.unlock() }
        var opened = 0
        var batch: [(id: UInt64, record: SleepLogASL.Record)] = []
        for path in paths {
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            let stamp = FileStamp(size: (attrs?[.size] as? NSNumber)?.uint64Value ?? 0,
                                  modified: attrs?[.modificationDate] as? Date ?? .distantPast)
            // 没变过的文件里没有新记录，不打开
            if aslFiles[path] == stamp { opened += 1; continue }
            guard let records = search(path, since: since, after: aslCache.lastID) else { continue }
            opened += 1
            aslFiles[path] = stamp
            batch += records
        }
        guard opened > 0 else { return nil }
        aslFiles = aslFiles.filter { paths.contains($0.key) }
        batch.sort { $0.id < $1.id }
        aslCache.merge(batch, since: since)
        return aslCache.log()
    }

    /// asl_open_path 的只读选项（头文件里的宏 Swift 导不进来）
    private static let aslOpenRead: UInt32 = 0x8000_0000

    /// 一个 ASL 文件里 Time >= since、ASLMessageID > after 的记录；打不开返回 nil
    private static func search(_ path: String, since: Date, after: UInt64) -> [(id: UInt64, record: SleepLogASL.Record)]? {
        guard let file = asl_open_path(path, aslOpenRead) else { return nil }
        defer { asl_release(file) }
        guard let query = asl_new(UInt32(ASL_TYPE_QUERY)) else { return nil }
        defer { asl_release(query) }
        let numeric = UInt32(ASL_QUERY_OP_NUMERIC)
        asl_set_query(query, ASL_KEY_TIME, String(Int(since.timeIntervalSince1970)), numeric | UInt32(ASL_QUERY_OP_GREATER_EQUAL))
        if after > 0 {
            asl_set_query(query, ASL_KEY_MSG_ID, String(after), numeric | UInt32(ASL_QUERY_OP_GREATER))
        }
        guard let results = asl_search(file, query) else { return [] }
        defer { asl_release(results) }
        let keys = ["Time", SleepLogASL.domainKey, "Process", "ProcessName", "Action", "AssertType", "AssertName",
                    "AssertAge", "AssertId", "Message", "powersource", "batterypercentage"]
        var out: [(id: UInt64, record: SleepLogASL.Record)] = []
        while let m = asl_next(results) {
            guard let idText = asl_get(m, ASL_KEY_MSG_ID), let id = UInt64(String(cString: idText)) else { continue }
            // 先看 domain，别的几十种（唤醒请求、统计…）不取其余字段
            guard let domain = asl_get(m, SleepLogASL.domainKey).map({ String(cString: $0) }),
                  ["Assertions", "Sleep", "DarkWake", "Wake"].contains(domain) else { continue }
            var fields: [String: String] = [:]
            for k in keys { if let v = asl_get(m, k) { fields[k] = String(cString: v) } }
            if let record = SleepLogASL.record(fields) { out.append((id, record)) }
        }
        return out
    }

    /// 同步运行 `pmset -g log`，返回原始文本。不需要特权，不做缓存。
    static func readSystemLog() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "log"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        try process.run()
        // 必须先读完 stdout 再 waitUntilExit，否则超过 64 KB 管道缓冲区时会死锁。
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw SleepLogError.nonZeroExit(process.terminationStatus)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw SleepLogError.undecodableOutput(data.count)
        }
        return text
    }
}
