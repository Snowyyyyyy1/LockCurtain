import SwiftUI

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showSettings = false
    @State private var showPairing = false
    @Namespace private var glassNS

    var body: some View {
        ScrollViewReader { proxy in
            list
            #if DEBUG
            .task {
                // 截图用：-lcScrollToStatus 一启动就滚到「幕布 / 这台 Mac」那组
                if ProcessInfo.processInfo.arguments.contains("-lcScrollToStatus") {
                    try? await Task.sleep(for: .milliseconds(800))
                    proxy.scrollTo("status", anchor: .top)
                }

            }
            #endif
        }
    }

    private var list: some View {
        List {
            if isAXSize {
                // v2.7.4 大字：不放示意图；「幕布」单独一组，说明紧贴在「已盖上」下面；「这台 Mac」另起一组
                Section {
                    curtainRow
                } footer: {
                    curtainFooterAX
                }
                .id("status")

                Section {
                    macRow
                    keepAwakeRow
                    if model.antiPeep != nil {
                        antiPeepRow
                    }
                    if AppModel.autoCoverVisible {
                        autoRow
                    }
                } footer: {
                    withKeepAwakeFootnote { macFooterAX }
                }
                .id("mac")
            } else {
                Section {
                    MacScreenIllustration(state: model.screenState)
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets(top: 20, leading: 0, bottom: 16, trailing: 0))
                }

                Section {
                    curtainRow
                    macRow
                    keepAwakeRow
                    if model.antiPeep != nil {
                        antiPeepRow
                    }
                    if AppModel.autoCoverVisible {
                        autoRow
                    }
                } footer: {
                    withKeepAwakeFootnote { standardFooter }
                }
                .id("status")
            }

            if model.demoMode {
                demoSection
                    .id("demo")
            }
        }
        .listStyle(.insetGrouped)
        #if DEBUG
        // 截图用：-lcScrollToBottom 一启动就停在最底（真正的最大滚动位置，含底栏让出的空间）
        .background {
            if ProcessInfo.processInfo.arguments.contains("-lcScrollToBottom") {
                DebugScrollToBottom()
            }
        }
        #endif
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .navigationTitle("LockCurtain")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("设置", systemImage: "gearshape") {
                    showSettings = true
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.demoMode {
                demoBanner
            }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            // 没连上的分段按经过时间算：每 5 秒重算一次（回前台时 foregroundCount 变了也立刻重算）；连着时不重算
            TimelineView(unlinkedSchedule) { _ in
                let now = clockNow
                if showsBottomBar(at: now) {
                    bottomBar(at: now)
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        #if DEBUG
        .onAppear {
            // 截图用：-lcOpenSettings 一启动就打开设置
            if ProcessInfo.processInfo.arguments.contains("-lcOpenSettings") {
                showSettings = true
            }
        }
        #endif
        .sheet(isPresented: $showPairing) {
            PairingSheet()
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: model.coverTapCount)
        .sensoryFeedback(.success, trigger: model.phase) { _, newPhase in
            newPhase == .closed && model.connection == .connected
        }
        .sensoryFeedback(.warning, trigger: model.didTimeOut) { _, isTimedOut in
            isTimedOut
        }
        .sensoryFeedback(.warning, trigger: model.coverMissingPermission) { _, refused in
            refused
        }
        .sensoryFeedback(.selection, trigger: model.keepAwakeSuccessCount)
        .sensoryFeedback(.selection, trigger: model.antiPeepSuccessCount)
        .sensoryFeedback(.impact(weight: .light), trigger: model.liftTapCount)
        .sensoryFeedback(.impact(weight: .light), trigger: model.findAgainTapCount)
        .sensoryFeedback(.warning, trigger: model.liftWarningCount)
        .sensoryFeedback(.success, trigger: model.showLiftedNote) { _, isShown in
            isShown
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background { model.appDidEnterBackground() }
            if newPhase == .active { model.appDidBecomeActive() }
        }
    }

    // MARK: - Rows

    private var curtainRow: some View {
        // 不随时间变（「上次：已盖上」不带时间）：不用 TimelineView，状态变了由 model 触发重画
        let row = model.curtainRow(at: clockNow)
        return LabeledContent {
            // 上次的值和现在的值同一个 .secondary（不用 opacity 调淡：浅色下对比度 <3:1），靠「上次：」两个字区分
            Text(row.text)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
        } label: {
            Label {
                HStack(spacing: 6) {
                    Text("幕布")
                    if model.demoMode {
                        demoTagsmall
                    }
                }
            } icon: {
                // 状态点：只有电脑真的报来了（现在的值）才亮；上次的值不亮
                Image(systemName: row.isLastKnown
                      ? (model.lastKnown?.phase == .closed ? "curtains.closed" : "curtains.open")
                      : curtainSymbol)
                    .foregroundStyle(row.isLit ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .id(row.isLit)
            }
        }
        // 连上后「上次」换成现在的值：0.2 秒交叉淡入淡出，不弹 toast / alert
        .animation(.easeInOut(duration: LastKnownPresentation.liveCrossFadeDuration), value: row)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("幕布")
        .accessibilityValue(row.voice)
    }

    /// 分段用的「现在」：读一下 foregroundCount，回前台时立刻重算
    private var clockNow: Date {
        _ = model.foregroundCount
        return Date()
    }

    /// 没连上的分段、「上次连上：…」、「现在再试一次」：只有没连上（不是蓝牙关了）时才每 5 秒重算
    private var unlinkedSchedule: RefreshSchedule {
        .unlinked(model.unlinkedMacState)
    }

    /// 保持唤醒：只有点得动、倒计时还在走时才重算
    private var keepAwakeSchedule: RefreshSchedule {
        .keepAwake(model.canSetKeepAwake ? model.keepAwake : nil, now: Date())
    }

    private var macRow: some View {
        TimelineView(unlinkedSchedule) { _ in
            let row = model.macRow(at: clockNow)
            LabeledContent {
                // 一件事只说一次：没连上时下面一行已经说「正在重新连上…」，这一行不再放转圈（Ato / Colo）
                Text(row?.value ?? model.macDisplayValue)
                    .contentTransition(.opacity)
                    .foregroundStyle(.secondary)
            } label: {
                // 没连上、有「上次」：上次连上是什么时候，是「这台电脑」的副标题（不是单独一行；打开 App 的第一帧就有）
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("这台电脑")
                        if let line = row?.lastConnectedLine {
                            Text(line)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                        }
                    }
                } icon: {
                    Image(systemName: "laptopcomputer")
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    /// 保持唤醒（ux-audit A4 / copy §16.3）：整行是一个 Menu，值是电脑报来的状态；不要面容
    private var keepAwakeRow: some View {
        TimelineView(keepAwakeSchedule) { _ in
            let now = clockNow
            let isOn = model.keepAwakeIsOn(at: now)
            Menu {
                if isOn {
                    Button("关掉") { model.setKeepAwake(.off) }
                    Divider()
                }
                Button("1 小时") { model.setKeepAwake(.oneHour) }
                Button("2 小时") { model.setKeepAwake(.twoHours) }
                Button("5 小时") { model.setKeepAwake(.fiveHours) }
                Button("一直") { model.setKeepAwake(.always) }
            } label: {
                HStack(spacing: 8) {
                    Label {
                        Text("保持唤醒")
                            .foregroundStyle(model.canSetKeepAwake ? Color.primary : Color.secondary)
                    } icon: {
                        Image(systemName: "cup.and.saucer")
                            .foregroundStyle(model.canSetKeepAwake ? Color.accentColor : Color.secondary)
                    }
                    Spacer(minLength: 8)
                    if model.isSendingKeepAwake {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(model.keepAwakeDisplayValue(at: now))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            // Menu 会把整行染成主题色：值和箭头要和别的行一样是次要色
            .tint(.primary)
            .disabled(!model.canSetKeepAwake || model.isSendingKeepAwake)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("保持唤醒")
            .accessibilityValue(model.keepAwakeVoiceValue(at: now))
            .accessibilityHint(model.canSetKeepAwake ? "轻点两下选择时长" : "")
            .accessibilityAddTraits(.isButton)
        }
    }

    /// 视觉防偷窥：同步 Mac 防偷窥状态并支持快捷开启 / 暂停 15 分钟 / 恢复 / 关闭
    private var antiPeepRow: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let now = clockNow
            let state = model.antiPeep
            let isShielding = state == .shielding
            let isPaused: Bool = {
                if case .paused(let until) = state { return until > now }
                return false
            }()
            let isOn = state == .monitoring || isShielding || isPaused
            Menu {
                if isPaused {
                    Button("恢复监控") { model.setAntiPeep(.resume) }
                    Button("关掉") { model.setAntiPeep(.off) }
                } else if isOn {
                    Button("暂停 15 分钟") { model.setAntiPeep(.pause) }
                    Button("关掉") { model.setAntiPeep(.off) }
                } else {
                    Button("开启监控") { model.setAntiPeep(.on) }
                }
            } label: {
                HStack(spacing: 8) {
                    Label {
                        Text("视觉防偷窥")
                            .foregroundStyle(model.canControlAntiPeep ? Color.primary : Color.secondary)
                    } icon: {
                        Image(systemName: isShielding ? "eye.slash.fill" : (isPaused ? "pause.circle" : "eye"))
                            .foregroundStyle(isShielding ? Color.red : (model.canControlAntiPeep ? Color.accentColor : Color.secondary))
                    }
                    Spacer(minLength: 8)
                    if model.isSendingAntiPeep {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(model.antiPeepDisplayValue(at: now))
                            .monospacedDigit()
                            .foregroundStyle(isShielding ? Color.red : Color.secondary)
                            .contentTransition(.opacity)
                    }
                    if model.canControlAntiPeep {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
            }
            .tint(.primary)
            .disabled(!model.canControlAntiPeep || model.isSendingAntiPeep)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("视觉防偷窥")
            .accessibilityValue(model.antiPeepDisplayValue(at: now))
            .accessibilityHint(model.canControlAntiPeep ? "轻点两下切换防偷窥" : "")
            .accessibilityAddTraits(.isButton)
        }
    }

    /// 保持唤醒 / 视觉防偷窥没送到：紧贴在分组 footer 的最上面
    @ViewBuilder
    private func withKeepAwakeFootnote(@ViewBuilder _ rest: () -> some View) -> some View {
        if model.keepAwakeDidFail || model.antiPeepDidFail {
            VStack(alignment: .leading, spacing: 8) {
                Text("没送到，再试一次")
                rest()
            }
        } else {
            rest()
        }
    }

    private var autoRow: some View {
        Button {
            showSettings = true
        } label: {
            HStack(spacing: 8) {
                Label {
                    Text("自动")
                        .foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "figure.walk")
                        .foregroundStyle(.tint)
                }
                Spacer(minLength: 8)
                Text(model.autoDisplayValue)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var curtainSymbol: String {
        switch model.screenState {
        case .curtain, .closing, .lifting:
            "curtains.closed"
        case .desktop, .empty:
            "curtains.open"
        }
    }

    // MARK: - Footer

    /// 辅助功能大字（AX1–AX5）：说明和状态行从底部玻璃挪到「幕布 / 这台 Mac」分组的 footer，底部只留一颗全宽「现在撤下」
    private var isAXSize: Bool { dynamicTypeSize.isAccessibilitySize }

    /// 已连上、不在「连不上」那一套里
    private var showsLiftFooter: Bool {
        isAXSize && model.connection == .connected
    }

    /// 幕布盖着、不在「正在盖上…」：两行说明该出现的时候
    private var showsClosedNote: Bool {
        // 没连上时手机里记着的 .closed 是上一次的：撤下那一套只在连着时出现
        model.connection == .connected && model.phase == .closed && !model.isPending
    }

    /// 大字：「幕布」组的 footer = 状态行 + 两行说明（已连上时）
    @ViewBuilder
    private var curtainFooterAX: some View {
        if showsLiftFooter {
            VStack(alignment: .leading, spacing: 8) {
                axLiftFooter
            }
        }
    }

    /// 大字：「这台 Mac」组的 footer = 连接相关的提示（刚配好 / 没连上的排查）
    @ViewBuilder
    private var macFooterAX: some View {
        if showsLiftFooter {
            if model.justPaired {
                VStack(alignment: .leading, spacing: 8) {
                    Text("以后它自己会连上；万一断了，打开 LockCurtain 等一下就好。")
                    if model.liftOnApproach && !showsClosedNote {
                        Text("以后回到电脑前，手机解锁着、走近，幕布就撤下。")
                    }
                }
            }
        } else {
            standardFooter
        }
    }

    /// AX 大字时 footer 里的状态行 + 两行说明
    @ViewBuilder
    private var axLiftFooter: some View {
        if showsClosedNote {
            if let notice = model.liftNotice, notice != .alreadyUncovered {
                Text(liftNoticeText(notice))
            }
            VStack(alignment: .leading, spacing: 2) {
                // footer 默认整体是 secondary：第一行显式 Color.primary + 半粗，第二行显式 secondary
                Text(model.liftOnApproach
                     ? "回到电脑前，手机解锁着、走近，幕布就撤下。"
                     : "回到电脑前按任意键解锁。")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                Text(model.liftOnApproach
                     ? "手机锁着不算，别人拿着也撤不下来。"
                     : "「走近撤下」关着，走近不会自己撤。要撤就按「现在撤下」。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else if !model.didTimeOut {
            if model.liftNotice == .alreadyUncovered {
                Text("幕布已经是撤下的了。")
            } else if model.showLiftedNote {
                Text("幕布撤下了。电脑要是自己锁了屏，还得照常输密码。")
            }
        }
    }

    @ViewBuilder
    private var standardFooter: some View {
        if model.justPaired && model.connection != .notPaired {
            VStack(alignment: .leading, spacing: 8) {
                genericFooter
                Text("以后它自己会连上；万一断了，打开 LockCurtain 等一下就好。")
                if model.liftOnApproach {
                    Text("以后回到电脑前，手机解锁着、走近，幕布就撤下。")
                }
            }
        } else {
            genericFooter
        }
    }

    @ViewBuilder
    private var genericFooter: some View {
        if model.unlinkedMacState != nil {
            // 配过对、没连上：按经过时间分段（design v2.10 A），字直接换、不震动、不播报
            TimelineView(unlinkedSchedule) { _ in
                if let state = model.unlinkedMacState(at: clockNow) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(state.footer)
                            .contentTransition(.opacity)
                        if let second = state.secondFooter {
                            Text(second)
                                .transition(.opacity)
                        }
                    }
                }
            }
        } else {
            switch model.connection {
            case .notPaired:
                Text("在电脑上打开 LockCurtain 设置里的「手机」，点「配对手机」，把 6 位码输进来。")
            case .bluetoothOff:
                Text(AppModel.UnlinkedMacState.bluetoothOff.footer)
            case .notConnected, .connected:
                EmptyView()
            }
        }
    }

    // MARK: - Bottom bar

    private func showsBottomBar(at now: Date) -> Bool {
        // 配过对的手机从第一帧起就有「盖上幕布」（没连上时按下去是等连上再发，见 CoverButtonPolicy）
        model.connection == .connected || model.connection == .notPaired || model.coverButtonState != .hidden
            || model.showsRetryNow(at: now)
    }

    private func bottomBar(at now: Date) -> some View {
        GlassEffectContainer {
            VStack(spacing: 10) {
                if model.connection == .notPaired {
                    Button {
                        showPairing = true
                    } label: {
                        Text("去配对")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .glassEffectID("action", in: glassNS)
                    .transition(.opacity)
                } else if showsClosedNote && showsLiftFooter {
                    if model.liftHiddenOnNetwork {
                        networkLiftNote
                    } else {
                        axLiftButton
                            .transition(.opacity)
                    }
                } else if showsClosedNote {
                    closedNote
                        .glassEffect(.clear, in: .rect(cornerRadius: 26))
                        .glassEffectID("action", in: glassNS)
                        .transition(.opacity)
                } else {
                    if model.didTimeOut {
                        Text("电脑没有回应，状态没变。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                    } else if model.coverMissingPermission {
                        // N2：电脑签名说缺权限、没盖（copy §16.8）；按钮照旧是「盖上幕布」
                        Text("没能盖上：电脑上还缺一个权限。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .transition(.opacity)
                    } else if showsLiftFooter {
                        // AX 大字：撤下后的那两句在 footer 里
                    } else if model.liftNotice == .alreadyUncovered {
                        Text("幕布已经是撤下的了。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                    } else if model.showLiftedNote {
                        Text("幕布撤下了。电脑要是自己锁了屏，还得照常输密码。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .transition(.opacity)
                    }
                    coverButton
                    if model.showsRetryNow(at: now) {
                        retryNowButton
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
        }
        .animation(.smooth(duration: 0.35), value: model.phase)
        .animation(.smooth(duration: 0.35), value: model.isPending)
        .animation(.smooth(duration: 0.35), value: model.didTimeOut)
        .animation(.smooth(duration: 0.35), value: model.coverMissingPermission)
        .animation(.smooth(duration: 0.35), value: model.connection)
        .animation(.smooth(duration: 0.35), value: model.showsRetryNow(at: now))
        .animation(.smooth(duration: 0.35), value: model.isLifting)
        .animation(.smooth(duration: 0.35), value: model.liftNotice)
        .animation(.smooth(duration: 0.35), value: model.showLiftedNote)
    }

    /// 「现在再试一次」：没连上过了 30 秒就出现，在「盖上幕布」下面；.glass（不是 prominent），连上了就消失
    private var retryNowButton: some View {
        Button {
            model.retryNow()
        } label: {
            Text(AppModel.UnlinkedMacState.retryButtonTitle)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .glassEffectID("retry", in: glassNS)
        .accessibilityHint(AppModel.UnlinkedMacState.retryButtonHint)
        .transition(.opacity)
    }

    @ViewBuilder
    private var coverButton: some View {
        coverButtonContent
            .onAppear { LinkTiming.mark(.coverButtonShown) }
    }

    @ViewBuilder
    private var coverButtonContent: some View {
        if model.coverButtonState == .waitingForLink {
            // 没连上时按过了：转圈 + 等连上，下面一颗「取消」。点主按钮不动（和「正在盖上…」一样），取消才算数
            VStack(spacing: 4) {
                Button {
                } label: {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        // 等连上时字不变（copy v15.9 §21.3：换了字就成了另一种按钮），左边小转圈，不置灰
                        Text("盖上幕布")
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .allowsHitTesting(false)
                .glassEffectID("action", in: glassNS)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.updatesFrequently)

                // 正下方一颗无底色的「取消」（§21.3）。朴素文字按钮（无底、无玻璃），紧贴在主按钮正下方，不在主按钮里面
                Button("取消") {
                    model.cancelQueuedCover()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .frame(minHeight: 44)
                .contentShape(.rect)
                // COPY-TODO: 取消按钮的 VoiceOver 提示（Camo 没给字）
                .accessibilityHint("不等了，不盖上幕布")
            }
        } else if model.isPending {
            // v2.9 P1-2：和「盖上幕布」同样的白字蓝底、同样全宽；不用 .disabled（会变灰看不清），只是点不动
            Button {
            } label: {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                        // 转圈不跟着放大，最大字号也能一行放下「正在盖上…」
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    Text("正在盖上…")
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .allowsHitTesting(false)
            .glassEffectID("action", in: glassNS)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        } else {
            Button {
                model.cover()
            } label: {
                Label(
                    model.didTimeOut ? "再试一次" : "盖上幕布",
                    systemImage: "curtains.closed"
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .glassEffectID("action", in: glassNS)
            // COPY-TODO: 没连上时的 VoiceOver 提示（连上之前按下去是等连上再发；Camo 没给字）
            .accessibilityHint(model.coverButtonState == .coverWhenLinked
                               ? "连上这台电脑以后，盖上幕布"
                               : "发给这台电脑，盖上幕布")
        }
    }

    /// 幕布盖着：两行说明 + 现在撤下（开关开着关着同一版式，只有两行字不同）
    private var closedNote: some View {
        VStack(spacing: 10) {
            if let notice = model.liftNotice, notice != .alreadyUncovered {
                Text(liftNoticeText(notice))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
            VStack(spacing: 2) {
                if model.liftOnApproach {
                    Text("回到电脑前，手机解锁着、走近，幕布就撤下。")
                        .font(.subheadline.weight(.semibold))
                    Text("手机锁着不算，别人拿着也撤不下来。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("回到电脑前按任意键解锁。")
                        .font(.subheadline.weight(.semibold))
                    Text("「走近撤下」关着，走近不会自己撤。要撤就按「现在撤下」。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            // 「现在撤下」不看「走近撤下」开关（design v2.10 B）。走网络时不显示按钮（撤下只能在蓝牙上），换一行说明
            if model.liftHiddenOnNetwork {
                networkLiftNote
            } else {
                liftButton
            }
        }
        .multilineTextAlignment(.center)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }

    /// 走网络连着、幕布盖着：不能撤下的说明（蓝牙连上后按钮回来、这一行消失）
    private var networkLiftNote: some View {
        Text("走网络时不能撤下。撤下要手机在电脑旁边。")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 44)
    }

    @ViewBuilder
    private var liftButton: some View {
        if model.isLifting {
            // v2.9 P1-2：还是那颗文字按钮的样子（主色字），只是点不动
            Button {
            } label: {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    Text("正在撤下…")
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        } else {
            Button(model.liftNotice == .timedOut ? "再试一次" : "现在撤下") {
                model.liftNow()
            }
            .font(.body.weight(.semibold))
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
            .accessibilityHint("先验证面容，再撤下这台电脑的幕布")
        }
    }

    /// AX 大字时底部唯一的按钮：全宽玻璃「现在撤下」，变体同 liftButton
    @ViewBuilder
    private var axLiftButton: some View {
        if model.isLifting {
            Button {
            } label: {
                HStack(spacing: 8) {
                    ProgressView()
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    Text("正在撤下…")
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .allowsHitTesting(false)
            .glassEffectID("action", in: glassNS)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        } else {
            Button {
                model.liftNow()
            } label: {
                Text(model.liftNotice == .timedOut ? "再试一次" : "现在撤下")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .glassEffectID("action", in: glassNS)
            .accessibilityHint("先验证面容，再撤下这台电脑的幕布")
        }
    }

    private func liftNoticeText(_ notice: AppModel.LiftNotice) -> String {
        switch notice {
        case .timedOut: "电脑没有回应，幕布还盖着。"
        case .tooFar: "离这台电脑太远，走近再试。"
        case .refused: "这次没撤下来，再按一次。"
        case .alreadyUncovered: "幕布已经是撤下的了。"
        }
    }

    // MARK: - Demo

    private var demoBanner: some View {
        demoBannerContent
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // 不透明的页面底色垫底，再叠 14% 橙：列表滚到横幅下面也透不出来
            RoundedRectangle(cornerRadius: 18)
                .fill(Color(.systemGroupedBackground))
                .overlay(RoundedRectangle(cornerRadius: 18).fill(.orange.opacity(0.14)))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(.systemGroupedBackground), ignoresSafeAreaEdges: [])
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("演示，下面是模拟状态，没有连接任何电脑")
    }

    private var demoBannerContent: some View {
        HStack(spacing: 8) {
            Text("演示")
                .font(.caption.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(.orange, in: .capsule)
                .foregroundStyle(.black)
            // 大字时横幅一直钉在上面，只放短句，免得占掉小半屏；VoiceOver 读整句（见 demoBanner）
            Text(isAXSize ? "模拟状态" : "下面是模拟状态，没有连接任何电脑")
                .font(.footnote)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var demoTagsmall: some View {
        Text("演示")
            .font(.caption2.bold())
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.orange, in: .rect(cornerRadius: 6))
            .foregroundStyle(.black)
            .accessibilityHidden(true)
    }

    private var demoSection: some View {
        Section("演示里切换") {
            Picker(
                "演示里切换",
                selection: Binding(
                    get: { model.demoScenario },
                    set: { model.selectDemoScenario($0) }
                )
            ) {
                Text("已连上这台电脑").tag(AppModel.DemoScenario.connected)
                Text("幕布已盖上").tag(AppModel.DemoScenario.closed)
                Text("幕布撤下了").tag(AppModel.DemoScenario.lifted)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}

/// 配对页：连续断了几次时显示（手机一直在广播，电脑隔一会儿再来连；点按钮清零、马上接着来）。
/// 主屏不再用它（design v2.10 A：按经过时间分段，见 AppModel.UnlinkedMacState）。字：copy v13.3 §8.6「配对页断开时」
struct GaveUpNotice: View {
    /// 主屏底栏用玻璃大按钮；配对页里用普通的 bordered 按钮
    var prominent = false
    var retry: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 4) {
                Text("和这台电脑断开了。")
                    .font(prominent ? .subheadline.weight(.semibold) : .title2.bold())
                Text("我隔一会儿就再试一次，最长隔 5 分钟一次。接上以后，照屏幕上显示的 6 位输就行。")
                    .font(prominent ? .subheadline : .body)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)

            if prominent {
                Button(action: retry) {
                    Text("现在再试一次")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            } else {
                Button("现在再试一次", action: retry)
                    .buttonStyle(.bordered)
                    .padding(.top, 6)
            }
        }
    }
}

#Preview {
    NavigationStack {
        HomeView()
            .environment(AppModel())
    }
}

#if DEBUG
/// 截图用：-lcScrollToBottom 时找到 List 底下的 UIScrollView，滚到真正的最底（含底栏让出的 inset），并打印 inset 方便查
private struct DebugScrollToBottom: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        // 自适应高度的行要滚到了才量准，contentSize 会变：多滚几次直到不再变
        for i in 0..<5 { DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 + Double(i) * 0.4) {
            guard let window = v.window,
                  let sv = Self.scrollViews(in: window).max(by: { $0.contentSize.height < $1.contentSize.height })
            else { print("lcScroll: no scroll view"); return }
            let maxY = sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height
            sv.setContentOffset(CGPoint(x: 0, y: max(-sv.adjustedContentInset.top, maxY)), animated: false)
            let msg = "lcScroll: content=\(sv.contentSize.height) bounds=\(sv.bounds.height) adjInset=\(sv.adjustedContentInset) contentInset=\(sv.contentInset) safe=\(sv.safeAreaInsets) offset=\(sv.contentOffset.y) svFrameInWindow=\(sv.convert(sv.bounds, to: nil)) window=\(window.bounds)"
            let path = NSTemporaryDirectory() + "lcScroll.txt"
            let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            try? (old + msg + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        } }
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
    static func scrollViews(in view: UIView) -> [UIScrollView] {
        var out: [UIScrollView] = []
        if let s = view as? UIScrollView { out.append(s) }
        for sub in view.subviews { out += scrollViews(in: sub) }
        return out
    }
}
#endif
