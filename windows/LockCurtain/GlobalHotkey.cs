// GlobalHotkey.cs —— 盖上幕布（离开模式）的全局快捷键，在「设置 › 离开模式」里录、清除
//
// 组合键存在 Settings.AwayHotkey：WinForms 的 Keys 值（键码 | Control | Alt | Shift），null = 没设。
// 要带 Ctrl 或 Alt：只有 Shift + 键会吞掉正常打字。Win 键的组合大多被系统占着，不支持。
// RegisterHotKey 注册在一个隐藏窗口上，收 WM_HOTKEY。设置一改就重新注册；被别的程序占着时注册失败，
// Conflict 为 true，设置页上说出来。设置页录新组合键时 Suspended，不然按到现在的快捷键会直接盖上幕布。
// 锁屏界面在安全桌面上，快捷键在那里本来就收不到。

using System.Runtime.InteropServices;

namespace LockCurtain;

internal sealed class GlobalHotkey : NativeWindow, IDisposable
{
    const int Id = 1;
    readonly Action pressed;
    /// 上一次照着注册的组合键（null = 没注册），注册失败也记着，设置没变就不重试
    int? applied;
    bool registered, suspended;

    /// 设置里的快捷键被别的程序占着，没注册上
    public bool Conflict { get; private set; }

    public GlobalHotkey(Action pressed)
    {
        this.pressed = pressed;
        CreateHandle(new CreateParams());
        Settings.Changed += Apply;
        Apply();
    }

    /// 暂时不注册（设置页录新组合键的时候）
    public bool Suspended
    {
        get => suspended;
        set
        {
            suspended = value;
            Apply();
        }
    }

    void Apply()
    {
        var want = suspended ? null : Settings.Current.AwayHotkey;
        if (want == applied) return;
        if (registered) Native.UnregisterHotKey(Handle, Id);
        applied = want;
        registered = Conflict = false;
        if (want is not { } value) return;
        var combo = (Keys)value;
        registered = Native.RegisterHotKey(Handle, Id, Modifiers(combo) | Native.MOD_NOREPEAT, (uint)(combo & Keys.KeyCode));
        Conflict = !registered;
        Log.Write(registered
            ? $"快捷键 {Describe(combo)} 已注册（盖上幕布）"
            : $"快捷键 {Describe(combo)} 注册失败 error={Marshal.GetLastWin32Error()}，多半被别的程序占了");
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == Native.WM_HOTKEY && (int)m.WParam == Id) pressed();
        base.WndProc(ref m);
    }

    public void Dispose()
    {
        Settings.Changed -= Apply;
        if (registered) Native.UnregisterHotKey(Handle, Id);
        DestroyHandle();
    }

    /// 能不能当快捷键：有一个不是修饰键的键，还带着 Ctrl 或 Alt
    public static bool IsValid(Keys combo) =>
        (combo & (Keys.Control | Keys.Alt)) != 0
        && (combo & Keys.KeyCode) is not (Keys.None or Keys.ControlKey or Keys.LControlKey or Keys.RControlKey
            or Keys.ShiftKey or Keys.LShiftKey or Keys.RShiftKey or Keys.Menu or Keys.LMenu or Keys.RMenu or Keys.LWin or Keys.RWin);

    /// 给人看的写法，如 Ctrl+Alt+L
    public static string Describe(Keys combo) => new KeysConverter().ConvertToString(combo) ?? combo.ToString();

    static uint Modifiers(Keys combo) =>
        ((combo & Keys.Control) != 0 ? Native.MOD_CONTROL : 0)
        | ((combo & Keys.Alt) != 0 ? Native.MOD_ALT : 0)
        | ((combo & Keys.Shift) != 0 ? Native.MOD_SHIFT : 0);
}
