// OverlayController.cs —— 遮罩的显示、撤除和退出路径
//
// 两种模式（Mac 版还有「锁屏」模式：Windows 的锁屏界面在安全桌面上，普通程序画不上去，
// 锁屏期间自动化工具也用不了，所以没有这一种）：
//   preview  菜单「预览幕布」或 --send preview，真人输入后直接撤
//   away     菜单「盖上幕布」或 --send away，真人输入后先锁屏，确认锁上再撤
//
// 退出路径：
//   1. 真人按键 / 点击 / 滚轮 —— InputFilter（前台是管理员窗口时钩子看不到，InputFilter 事后发现）
//   2. 看门狗 —— 钩子连续 120 秒不可用时，先锁屏再撤遮罩，防止锁死
//   3. 会话被锁（Win+L、Ctrl+Alt+Del 里点锁定）—— 直接撤，锁屏本身就挡住了桌面
//   4. 菜单「撤下幕布」/ --send hide —— 和真人回来一样走 SafeHide：离开模式下先锁屏再撤
//   5. 配对的手机撤下（LiftFromPhone）—— 签名、新鲜、走近都验过，只撤遮罩、不锁屏
//
// 安全约束和 Mac 版一样：离开模式下任何撤遮罩的路径都先锁屏，不会露出已解锁的桌面。
// 等锁屏确认的那几秒，幕布上的提示换成「正在锁屏…」，人知道按键起作用了。
//
// 背景：程序画的图和模糊壁纸存在 SharedCache 里，几块屏同时画；启动时和换背景时先预画好，盖上时直接贴。

using System.Diagnostics;
using Microsoft.Win32;

namespace LockCurtain;

internal enum CurtainMode { Preview, Away }

internal sealed class OverlayController
{
    const int MaxUnguardedSeconds = 120;
    /// 离开模式下真人回来、等锁屏确认的这几秒里，幕布上那行提示换成它
    const string LockingSubtitle = "正在锁屏…";

    /// 模糊壁纸（1/4 的小图）按 (屏, 壁纸, 屏的位置, 窗口尺寸) 缓存，壁纸没换就不重新模糊。
    /// WallpaperInfo 是 record，比的是图片对象：同一个文件没改过时 Wallpaper.Load 给的是缓存里同一个 Image，
    /// 所以「路径 + 修改时间」没变就对得上；铺法、底色变了也对不上。位置要算进来：跨屏铺法每块屏取的是不同的一块
    static readonly SharedCache<(string Device, WallpaperInfo Wallpaper, Rectangle Bounds, Size Size), Bitmap> Blurred = new(capacity: 4);

    readonly List<OverlayForm> forms = new();
    readonly InputFilter input = new();
    readonly PowerGuard power = new();
    readonly System.Windows.Forms.Timer guardTimer = new() { Interval = 1000 };
    readonly System.Windows.Forms.Timer rebuildTimer = new() { Interval = 500 };
    readonly SynchronizationContext ui;
    readonly bool stealth;
    DateTime armedAt;
    bool locking;
    int unguardedSeconds;
    string? lastAbove;

    public CurtainMode? Mode { get; private set; }
    public event Action? StateChanged;

    public OverlayController(bool stealth)
    {
        this.stealth = stealth;
        ui = SynchronizationContext.Current ?? throw new InvalidOperationException("需要在 UI 线程上创建");
        guardTimer.Tick += (_, _) => Guard();
        // 插拔显示器、改分辨率时会连着来好几次，停 0.5 秒没有新的再重建
        rebuildTimer.Tick += (_, _) =>
        {
            rebuildTimer.Stop();
            if (forms.Count == 0) return;
            Log.Write("屏幕布局变了，重建遮罩窗口");
            RebuildForms();
        };
        SystemEvents.DisplaySettingsChanged += (_, _) => ui.Post(_ =>
        {
            // 没盖着时按新的屏幕布局重新预画；盖着时重建窗口，背景跟着按新尺寸画
            if (forms.Count == 0)
            {
                Prewarm();
                return;
            }
            rebuildTimer.Stop();
            rebuildTimer.Start();
        }, null);
        var prewarmed = Settings.Current.CurtainBackground;
        Settings.Changed += () =>
        {
            if (Settings.Current.CurtainBackground == prewarmed) return;
            prewarmed = Settings.Current.CurtainBackground;
            Prewarm();
        };
        Prewarm();
    }

    /// 程序画的背景按每块屏的像素尺寸和 DPI 先在后台画好，第一次盖上就不用先黑一下（换背景时扔掉旧背景的图）
    static void Prewarm()
    {
        var sizes = new List<(int, int, float)>();
        foreach (var screen in Screen.AllScreens)
            if (Native.ScreenDpi(screen.Bounds) is { } dpi)
                sizes.Add((screen.Bounds.Width, screen.Bounds.Height, dpi / 96f));
        Settings.Current.CurtainBackground.PrewarmRendered(sizes);
    }

    // MARK: - 显示
    public void Show(CurtainMode mode)
    {
        if (forms.Count > 0) return;    // 已在显示时不改模式
        Mode = mode;
        armedAt = DateTime.UtcNow.AddSeconds(1);
        unguardedSeconds = 0;
        lastAbove = null;
        if (mode == CurtainMode.Away) power.Engage();
        BuildForms();
        input.Start(() => ui.Post(_ => HandlePhysicalInput(), null));
        if (!input.IsRunning) Log.Write("⚠️ 无法安装输入钩子，遮罩只能靠看门狗或菜单关闭");
        guardTimer.Start();
        Log.Write($"overlay shown ({mode}), {forms.Count} windows, stealth={forms.All(f => f.Stealthed)}");
        StateChanged?.Invoke();
    }

    /// 每块屏建一个窗口，先黑底上屏；背景在后台准备，好了再补上
    void BuildForms()
    {
        var art = Settings.Current.CurtainArt;
        var background = Settings.Current.CurtainBackground;
        if (art == CurtainArt.Custom) CustomArt.Reload();
        foreach (var screen in Screen.AllScreens)
        {
            var form = new OverlayForm(screen, stealth, art, background, Mode ?? CurtainMode.Away);
            form.Show();
            form.Bounds = screen.Bounds;    // 建在另一块缩放不同的屏上时，系统可能按 DPI 改过尺寸
            form.EnsureTopmost();
            forms.Add(form);
        }
        _ = ApplyBackgroundAsync(forms.ToList(), background);
    }

    /// 先建新窗口、再关旧窗口，中间不留空档：离开模式下不会露出桌面（和 Mac 版 rebuildWindows 一样）。
    /// 不经过 Hide()，钩子、防休眠、看门狗都保持原样
    void RebuildForms()
    {
        var old = forms.ToList();
        forms.Clear();
        BuildForms();
        foreach (var f in old) f.Close();
    }

    /// 壁纸类先读壁纸文件；模糊壁纸再按系统铺法画整屏、缩小、模糊。程序画的图按每块屏的像素尺寸和缩放比例画。
    /// 每块屏同时在后台线程上画（多块屏可能共用缓存里的同一张壁纸，PaintWallpaper 锁着它）；
    /// 程序画的图和模糊壁纸缓存里有就同步贴上，窗口第一次绘制时已经有背景。纯黑什么也不用做
    static async Task ApplyBackgroundAsync(List<OverlayForm> targets, CurtainBackground background)
    {
        if (background == CurtainBackground.Black) return;
        var clock = Stopwatch.StartNew();
        var wallpapers = background.UsesWallpaper()
            ? await Task.Run(() => Wallpaper.Load(targets.Select(f => f.Display).ToList()))
            : null;
        await Task.WhenAll(targets.Select(f => ApplyBackgroundAsync(f, background, wallpapers)));
        Log.Write($"background {background} ready in {clock.ElapsedMilliseconds} ms");
    }

    /// 一块屏的背景。窗口的尺寸和 DPI 在 UI 线程上先读好；wallpapers 只在壁纸类背景时有
    static async Task ApplyBackgroundAsync(OverlayForm form, CurtainBackground background, Dictionary<string, WallpaperInfo>? wallpapers)
    {
        Rectangle bounds = form.Display.Bounds;
        Size size = form.ClientSize;
        Lease<Bitmap>? image;
        if (wallpapers == null)
            image = await background.AcquireRendered(size.Width, size.Height, form.DeviceDpi / 96f);
        else
        {
            if (!wallpapers.TryGetValue(form.Display.DeviceName, out var wallpaper)) return;
            if (background == CurtainBackground.Wallpaper)
            {
                if (!form.IsDisposed) form.SetWallpaper(wallpaper);
                return;
            }
            image = await Blurred.Acquire((form.Display.DeviceName, wallpaper, bounds, size), () =>
            {
                using var full = OverlayForm.RenderWallpaper(wallpaper, bounds, size);
                return CurtainBackgrounds.Blur(full);
            });
        }
        if (image != null) form.SetBackgroundImage(image);
    }

    // MARK: - 隐藏
    public void Hide()
    {
        if (Mode == null) return;
        Log.Write("overlay hide");
        guardTimer.Stop();
        rebuildTimer.Stop();
        input.Stop();
        power.Release();
        CloseForms();
        Mode = null;
        StateChanged?.Invoke();
    }

    /// 退出前等亮度恢复做完（见 PowerGuard.WaitForBrightness）
    public void WaitForBrightness(int ms) => power.WaitForBrightness(ms);

    void CloseForms()
    {
        foreach (var f in forms) f.Close();
        forms.Clear();
    }

    // MARK: - 退出路径
    void HandlePhysicalInput()
    {
        if (Mode == null || DateTime.UtcNow < armedAt) return;
        Log.Write($"真人输入 -> 撤遮罩 ({Mode})");
        _ = SafeHide();
    }

    /// 撤遮罩，但绝不露出已解锁的桌面：离开模式下先锁屏再撤
    public async Task SafeHide()
    {
        if (Mode == CurtainMode.Away) await LockThenHide();
        else Hide();
    }

    /// 先锁屏，确认锁上（最多等 5 秒）再撤遮罩。锁屏失败也照样撤，首要任务是防止锁死
    async Task LockThenHide()
    {
        if (locking) return;    // 滚轮等会连发，只处理第一次
        locking = true;
        try
        {
            if (!Session.IsLocked())
            {
                // 锁屏要等系统确认（最多 5 秒），先让人看到按键起作用了
                foreach (var f in forms) f.ShowSubtitle(LockingSubtitle);
                var ok = Native.LockWorkStation();
                Log.Write($"LockWorkStation -> {ok}");
                for (var i = 0; ok && i < 50 && !Session.IsLocked(); i++) await Task.Delay(100);
                if (!Session.IsLocked()) Log.Write("lockThenHide: 锁屏失败，直接撤遮罩");
            }
            Hide();
        }
        finally { locking = false; }
    }

    /// 配对的手机撤下幕布（PhoneLink 已验过签名、新鲜、边沿、近）：只撤遮罩，不碰 Windows 的锁屏，更不会解锁 Windows。
    /// 离开模式下也不先锁屏 —— 人就在电脑前、手机此刻解锁着，撤下来就是为了直接接着用；Windows 已经锁着的话锁屏照样在
    public void LiftFromPhone()
    {
        if (Mode is not { } mode) return;
        Log.Write($"phone lift -> 撤遮罩 ({mode}), system locked={Session.IsLocked()}");
        Hide();
    }

    /// 会话锁上了：锁屏界面已经挡住桌面，遮罩没用了
    public void OnSessionLockChanged(bool locked)
    {
        Session.LockedByNotification = locked;
        Log.Write(locked ? "session locked" : "session unlocked");
        if (locked && !locking) Hide();
    }

    /// 每秒一次：钩子体检、看门狗、置顶保护
    void Guard()
    {
        input.Heartbeat();
        input.CheckHealth();
        unguardedSeconds = input.IsHealthy ? 0 : unguardedSeconds + 1;
        if (unguardedSeconds >= MaxUnguardedSeconds)
        {
            Log.Write($"watchdog: 退出路径不可用已 {MaxUnguardedSeconds}s，先锁屏再撤遮罩");
            _ = LockThenHide();
            return;
        }

        // 别的置顶窗口（任务管理器的「置顶」、录屏工具的浮窗）后来居上时，把遮罩重新排到最前。
        // 开始菜单、通知等系统界面在更高的层带里，普通程序盖不过，它们能露在遮罩上面
        foreach (var f in forms)
        {
            f.WakeIfCursorMoved();
            var above = f.EnsureTopmost();
            if (above != null && above != lastAbove) Log.Write($"guardTopmost: {above} 压住遮罩，重新置顶");
            if (above != null) lastAbove = above;
        }
    }

    // MARK: - 控制接口（ControlServer 调用，在 UI 线程上）
    public async Task<Dictionary<string, object>> HandleCommand(string cmd)
    {
        switch (cmd)
        {
            // 锁屏界面在安全桌面上，遮罩盖不上去；现在盖上，解锁回来的人一碰又锁屏
            case "away" or "preview" when Session.IsLocked():
                return new() { ["ok"] = false, ["running"] = true, ["locked"] = true,
                               ["error"] = "会话已锁屏，幕布盖不到锁屏界面上；解锁后再发" };
            case "away": Show(CurtainMode.Away); break;
            case "preview": Show(CurtainMode.Preview); break;
            case "hide": await SafeHide(); break;
            case "status": break;
            default:
                return new() { ["ok"] = false, ["error"] = $"未知命令 {cmd}，可用：away / preview / hide / status / settings" };
        }
        var s = new Dictionary<string, object>
        {
            ["ok"] = true,
            ["running"] = true,
            ["mode"] = Mode?.ToString().ToLowerInvariant() ?? "none",
            ["locked"] = Session.IsLocked(),
        };
        if (Mode != null)
        {
            s["exitPathsHealthy"] = input.IsHealthy;
            s["stealth"] = forms.Count > 0 && forms.All(f => f.Stealthed);
            s["windows"] = forms.Count;
        }
        return s;
    }
}
