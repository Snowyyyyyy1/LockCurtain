// PowerGuard.cs —— 离开模式下防休眠、压低亮度
//
// 只在离开模式生效。两个用户设置（设置窗口「离开模式」页，见 Settings.cs）：
//   屏幕常亮（默认开）    ES_DISPLAY_REQUIRED，屏幕不熄、屏保不启动。
//                         关掉则只要 ES_SYSTEM_REQUIRED，允许熄屏；熄屏后要不要重新登录看系统设置
//   亮度调到最低（默认关） 见 Brightness.cs。WMI 第一次连接要几百毫秒，放到后台做，不拖慢遮罩上屏
//
// 调暗和恢复都不在 UI 线程上做，排成一条后台任务链（brightness）：
// WMI 卡住时 UI 线程不等，遮罩照样能撤；恢复一定排在调暗之后，调暗再慢也不会漏掉恢复。
// 以前撤遮罩时在 UI 线程上 Wait(3000) 再同步恢复：WMI 卡住就卡 UI，调暗超过 3 秒就不恢复、屏幕一直是 0。
// Mac 版 2026-12-21 实际遇到过 corebrightnessd 不回话卡死主线程，Windows 版照同样的思路改。
//
// SetThreadExecutionState 的状态跟着调用线程走，所以只在 UI 线程上调用。

namespace LockCurtain;

internal sealed class PowerGuard
{
    bool engaged;
    /// 调暗、恢复按顺序排在这条链上，只在 UI 线程上改这个字段
    Task brightness = Task.CompletedTask;
    Task<Dictionary<string, byte>>? dimmed;

    public void Engage()
    {
        var settings = Settings.Current;
        var flags = Native.ES_CONTINUOUS | Native.ES_SYSTEM_REQUIRED;
        if (settings.AwayKeepDisplayOn) flags |= Native.ES_DISPLAY_REQUIRED;
        engaged = Native.SetThreadExecutionState(flags) != 0;
        Log.Write($"PowerGuard engage (keepDisplayOn={settings.AwayKeepDisplayOn}) -> {engaged}");
        if (settings.AwayDimBrightness)
        {
            dimmed = brightness.ContinueWith(_ => Brightness.Dim(), TaskScheduler.Default);
            brightness = dimmed;
        }
    }

    public void Release()
    {
        if (engaged)
        {
            Native.SetThreadExecutionState(Native.ES_CONTINUOUS);
            engaged = false;
            Log.Write("PowerGuard release");
        }
        // 恢复排在调暗后面，在后台做。这里在撤遮罩的路上，什么错都只记日志
        var d = dimmed;
        dimmed = null;
        if (d == null) return;
        brightness = d.ContinueWith(t =>
        {
            try
            {
                if (t.Status == TaskStatus.RanToCompletion) Brightness.Restore(t.Result);
                else Log.Write($"PowerGuard: 调暗没做完（{t.Status}），不恢复亮度");
            }
            catch (Exception e)
            {
                Log.Write($"PowerGuard: 恢复亮度出错 {e}");
            }
        }, TaskScheduler.Default);
    }

    /// 退出前调用：线程池是后台线程，进程一退，排着的恢复就没了。最多等 ms 毫秒，WMI 卡住也照样退出
    public void WaitForBrightness(int ms) => brightness.Wait(ms);
}
