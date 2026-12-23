// TrayApp.cs —— 通知区域图标和菜单，对应 Mac 版的菜单栏图标
//
// 图标（TrayGlyphs.cs）：初代 Mac，屏幕上是笑脸表示没有遮罩，屏幕涂满、抠出一把锁表示遮罩显示中，杯子表示保持唤醒中（遮罩优先）。
// 左键弹面板（StatusPanel：盖上幕布、预览、手机、保持唤醒、谁在阻止睡眠），右键弹系统原生菜单（顺序见 Commands，copy v14.3 §14.1）。
// 图标颜色跟着任务栏深浅色，切换主题时重画（D10）。第一次打开弹「开始用 LockCurtain」（GuideForm，N1）。

using System.Drawing;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using LockCurtain.Phone;

namespace LockCurtain;

internal sealed partial class TrayApp : ApplicationContext
{
    /// 面板关掉后这么久之内的左键不再打开它：面板开着时点图标，按下时面板已经因失去焦点关了，松开时不能又弹出来
    const int PanelReopenGuardMs = 300;

    readonly OverlayController overlay;
    readonly RuleStore rules = new();
    readonly RuleEngine ruleEngine;
    readonly ControlServer server;
    readonly SessionWatcher watcher;
    readonly NotifyIcon tray;
    Icon idleIcon, lockedIcon, cupIcon;
    readonly KeepAwake keepAwake = new();
    /// 右键菜单的主人：TrackPopupMenu 要一个本线程的窗口
    readonly NativeWindow menuOwner = new();
    StatusPanel? panel;
    bool panelOpening;
    long panelClosedAt;
    SettingsWindow? settings;
    /// 配对手机（蓝牙）：手机盖上 / 撤下幕布
    readonly PhoneLink phone;
    /// 设置里的「盖上幕布」快捷键
    readonly GlobalHotkey hotkey;
    PairingForm? pairing;
    GuideForm? guide;
    readonly SynchronizationContext ui;

    public TrayApp(bool stealth, bool preview)
    {
        overlay = new OverlayController(stealth);
        server = new ControlServer(HandleCommand);
        watcher = new SessionWatcher();
        watcher.LockChanged += overlay.OnSessionLockChanged;
        ruleEngine = new RuleEngine(rules, _ => overlay.Show(CurtainMode.Away));
        menuOwner.CreateHandle(new CreateParams());
        // 以管理员身份运行时，资源管理器（普通权限）重启后广播的 TaskbarCreated 会被 UIPI 挡掉，
        // NotifyIcon 收不到就不会重新添加图标，托盘图标从此消失
        Native.ChangeWindowMessageFilter(Native.RegisterWindowMessageW("TaskbarCreated"), Native.MSGFLT_ADD);

        idleIcon = MacIcon(locked: false);
        lockedIcon = MacIcon(locked: true);
        cupIcon = CupIcon();
        tray = new NotifyIcon { Icon = idleIcon, Text = $"LockCurtain · {Status()}", Visible = Settings.Current.ShowTrayIcon };
        Settings.Changed += () => tray.Visible = Settings.Current.ShowTrayIcon;
        tray.MouseUp += (_, e) =>
        {
            if (e.Button == MouseButtons.Left) ShowPanel();
            else if (e.Button == MouseButtons.Right) ShowMenu(Cursor.Position);
        };
        overlay.StateChanged += UpdateTrayIcon;
        keepAwake.Changed += UpdateTrayIcon;
        SystemEvents.UserPreferenceChanged += OnUserPreferenceChanged;

        ui = SynchronizationContext.Current!;
        phone = new PhoneLink(ui)
        {
            // 手机签名的命令（盖上幕布 = away）走和 --send away 一样的路
            OnCommand = cmd => overlay.HandleCommand(cmd),
            // 只撤遮罩，不解锁 Windows
            OnLift = overlay.LiftFromPhone,
            // 手机的 awake:*（protocol v3）：只有一直 / 1、2、5 小时 / 关
            OnAwake = keepAwake.Apply,
            KeepAwakeSnapshot = keepAwake.Wire,
        };
        overlay.StateChanged += () => phone.ReportCurtainState(overlay.Mode != null);
        // 保持唤醒不管哪儿改的（面板、设置、菜单、到点、手机），都告诉连着的手机
        keepAwake.Changed += phone.ReportKeepAwake;
        // UI 线程超过 2 秒没处理消息就写进 ble.log（连同蓝牙的状态）
        new UiWatchdog(ui, phone.DescribeState).Start();
        hotkey = new GlobalHotkey(() =>
        {
            if (overlay.Mode != null) return;
            Log.Write("快捷键 -> 盖上幕布");
            overlay.Show(CurtainMode.Away);
        });
        server.Start();
        ruleEngine.Start();
        if (phone.IsPaired) phone.Prepare();
        // 「让手机走网络连这台电脑」：默认关；开过的下次启动接着监听（只在用户自己打开过的情况下）
        if (Settings.Current.PhoneOverNetwork) phone.SetNetworkEnabled(true);
        Updater.Start(idle: () => overlay.Mode == null, exit: () => ui.Post(_ => ExitAfterUpdate(), null));
        keepAwake.Restore();
        Log.Write($"LockCurtain started, stealth={stealth}, locked={Session.QueryLocked()?.ToString() ?? "unknown"}");
        if (preview) SynchronizationContext.Current!.Post(_ => overlay.Show(CurtainMode.Preview), null);
        // 第一次打开：托盘图标多半收在 ^ 里，没人找得到（N1）
        else if (!Settings.Current.GuideShown) ui.Post(_ => ShowGuide(), null);
    }

    protected override void ExitThreadCore()
    {
        Log.Write("LockCurtain exit");
        SystemEvents.UserPreferenceChanged -= OnUserPreferenceChanged;
        panel?.Close();
        guide?.Close();
        keepAwake.Dispose();
        settings?.Close();
        hotkey.Dispose();
        pairing?.Close();
        overlay.Hide();
        overlay.WaitForBrightness(3000);
        server.Stop();
        watcher.Dispose();
        menuOwner.DestroyHandle();
        tray.Visible = false;
        tray.Dispose();
        Updater.Stop();
        base.ExitThreadCore();
    }

    /// 可以退出、且更新包已解压到暂存目录：遮罩没在显示才起 install.ps1 安装并退出。
    /// WinSparkle 点安装前问过可不可以退出（CanShutdown），但这之后规则或命令还可能把遮罩打开，这时等它撤掉再装
    void ExitAfterUpdate()
    {
        if (overlay.Mode == null)
        {
            Updater.InstallPending();
            ExitThread();
            return;
        }
        Log.Write("更新已下载，遮罩撤掉后安装并退出");
        void OnChanged()
        {
            if (overlay.Mode != null) return;
            overlay.StateChanged -= OnChanged;
            Updater.InstallPending();
            ExitThread();
        }
        overlay.StateChanged += OnChanged;
    }

    /// 切深浅色后任务栏的颜色变了：图标按新颜色重画（D10）。SystemEvents 可能在别的线程上发
    void OnUserPreferenceChanged(object? sender, UserPreferenceChangedEventArgs e)
    {
        if (e.Category is not (UserPreferenceCategory.General or UserPreferenceCategory.VisualStyle or UserPreferenceCategory.Color)) return;
        ui.Post(_ =>
        {
            Icon[] old = [idleIcon, lockedIcon, cupIcon];
            idleIcon = MacIcon(locked: false);
            lockedIcon = MacIcon(locked: true);
            cupIcon = CupIcon();
            UpdateTrayIcon();
            foreach (var i in old) i.Dispose();
        }, null);
    }

    void UpdateTrayIcon()
    {
        tray.Icon = overlay.Mode != null ? lockedIcon : keepAwake.Mode != null ? cupIcon : idleIcon;
        tray.Text = $"LockCurtain · {Status()}";
    }

    string Status() => overlay.Mode switch
    {
        null when keepAwake.Mode != null => "保持唤醒中",
        null => "幕布没盖上",
        CurtainMode.Preview => "预览中，按任意键或点一下关闭",
        _ => "离开模式中，按键会先锁屏",
    };

    /// 右键菜单的命令（copy v14.3 §14.1，「保持唤醒 ▸」按 Ato / Colo A3 放在撤下幕布后面）
    List<TrayCommand> Commands()
    {
        var idle = overlay.Mode == null;
        var phones = phone.Phones;
        return
        [
            new("盖上幕布", () => overlay.Show(CurtainMode.Away), idle),
            new("预览幕布", () => overlay.Show(CurtainMode.Preview), idle),
            // 和真人回来一样：离开模式下先锁屏再撤（N3），预览直接撤
            new("撤下幕布", () => _ = overlay.SafeHide(), !idle),
            new("保持唤醒", () => { }, SeparatorBefore: true, Submenu: KeepAwakeCommands()),
            new($"手机 · {(!phone.IsPaired ? "未配对" : phone.AnyConnected ? "已连上" : "没连上")}", () => { }, Enabled: false,
                SeparatorBefore: true),
            new("配对手机…", ShowPairing),
            .. phones.Count switch
            {
                0 => Array.Empty<TrayCommand>(),
                1 => [new TrayCommand("撤销配对…", () => PairingForm.ConfirmUnpair(phone, phones[0].ID))],
                // 配着几台时列出每一台，只撤点的那台
                _ => [new TrayCommand("撤销配对…", () => { }, Submenu: phones
                         .Select(p => new TrayCommand(UiText.PhoneTitle(p.Name, p.PairedAt), () => PairingForm.ConfirmUnpair(phone, p.ID)))
                         .ToList())],
            },
            new("设置…", () => ShowSettings(), SeparatorBefore: true),
            .. Updater.Available ? new[] { new TrayCommand("检查更新…", Updater.CheckNow) } : [],
            new("打开日志文件夹", Log.OpenDir),
            new("退出 LockCurtain", ExitThread, SeparatorBefore: true),
        ];
    }

    /// 「保持唤醒 ▸」：在跑时是置灰的状态行和「停止」；没在跑时和面板同一份菜单，「到指定时间…」去设置页里选
    List<TrayCommand> KeepAwakeCommands() => keepAwake.Mode != null
        ? [new(keepAwake.MenuStatus(), () => { }, Enabled: false), new("停止", keepAwake.Stop)]
        : KeepAwakeMenu.Choices(keepAwake, () => ShowSettings()?.PickKeepAwakeTime());

    /// settings 命令在这里处理，其余交给遮罩
    Task<Dictionary<string, object>> HandleCommand(string cmd)
    {
        if (cmd != "settings") return overlay.HandleCommand(cmd);
        ShowSettings();
        return Task.FromResult(new Dictionary<string, object> { ["ok"] = true, ["running"] = true });
    }

    /// 只开一个设置窗口，已开着就提到前面；page 不空时换到那一页
    SettingsWindow ShowSettings(string? page = null)
    {
        if (settings == null)
        {
            settings = new SettingsWindow(rules, () => overlay.Show(CurtainMode.Away), phone, keepAwake, hotkey, ShowPairing, ShowGuide);
            settings.FormClosed += (_, _) => settings = null;
        }
        if (page != null) settings.Select(page);
        if (settings.WindowState == FormWindowState.Minimized) settings.WindowState = FormWindowState.Normal;
        settings.Show();
        settings.Activate();
        return settings;
    }

    /// 「开始用 LockCurtain」：第一次打开时自己弹，以后从 设置 › 通用 › 关于 找回来
    void ShowGuide()
    {
        if (!Settings.Current.GuideShown) Settings.Update(s => s.GuideShown = true);
        if (guide == null)
        {
            guide = new GuideForm(phone, ShowPairing);
            guide.FormClosed += (_, _) => guide = null;
        }
        if (guide.WindowState == FormWindowState.Minimized) guide.WindowState = FormWindowState.Normal;
        guide.Show();
        guide.Activate();
    }

    /// 只开一个配对窗口；已开着就提到前面（码不变）
    void ShowPairing()
    {
        if (pairing != null)
        {
            if (pairing.WindowState == FormWindowState.Minimized) pairing.WindowState = FormWindowState.Normal;
            pairing.Activate();
            return;
        }
        pairing = new PairingForm(phone);
        pairing.FormClosed += (_, _) => pairing = null;
        pairing.Open();
    }

    /// 先在后台读谁在阻止睡眠（powercfg 要一两百毫秒）和过去 24 小时的睡眠，读完再弹，省得面板弹出来再变高
    async void ShowPanel()
    {
        if (panel != null || panelOpening || Environment.TickCount64 - panelClosedAt < PanelReopenGuardMs) return;
        var anchor = Cursor.Position;
        panelOpening = true;
        SleepBlockerSnapshot? blockers = null;
        (List<Span>? Sleeps, string? Error) history = (null, "没读");
        try
        {
            var reading = Task.Run(SleepEventLog.Load);
            blockers = await Task.Run(SleepBlockers.Snapshot);
            history = await reading;
        }
        catch (Exception e) { Log.Write($"托盘面板读数据出错: {e.Message}"); }
        finally { panelOpening = false; }

        panel = new StatusPanel(anchor, overlay.Mode == null, blockers, history, keepAwake, phone,
                                () => overlay.Show(CurtainMode.Away), () => overlay.Show(CurtainMode.Preview), () => ShowSettings(),
                                () => ShowSettings(SettingsWindow.PhonePage), ShowPairing);
        panel.FormClosed += (_, _) =>
        {
            panel = null;
            panelClosedAt = Environment.TickCount64;
        };
        panel.Show();
        if (Native.SetForegroundWindow(panel.Handle) && Native.GetForegroundWindow() == panel.Handle) return;
        // 拿不到前台的面板点外面不会关，改弹菜单
        Log.Write("托盘面板拿不到前台，改弹菜单");
        panel.Close();
        ShowMenu(anchor);
    }

    void ShowMenu(Point at) => NativeMenu.Show(menuOwner.Handle, at, Commands());
}

/// 收 WM_WTSSESSION_CHANGE 用的隐藏窗口
internal sealed class SessionWatcher : NativeWindow, IDisposable
{
    public event Action<bool>? LockChanged;

    public SessionWatcher()
    {
        CreateHandle(new CreateParams());
        if (!Native.WTSRegisterSessionNotification(Handle, Native.NOTIFY_FOR_THIS_SESSION))
            Log.Write($"WTSRegisterSessionNotification 失败 error={Marshal.GetLastWin32Error()}");
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == Native.WM_WTSSESSION_CHANGE)
        {
            if ((int)m.WParam == Native.WTS_SESSION_LOCK) LockChanged?.Invoke(true);
            else if ((int)m.WParam == Native.WTS_SESSION_UNLOCK) LockChanged?.Invoke(false);
        }
        base.WndProc(ref m);
    }

    public void Dispose()
    {
        Native.WTSUnRegisterSessionNotification(Handle);
        DestroyHandle();
    }
}
