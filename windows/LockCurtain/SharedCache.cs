// SharedCache.cs —— 几块屏、几次盖上共用的贵东西（遮罩背景的位图），按键缓存，所有权归缓存
//
// 程序画的背景（整屏按像素算，几百毫秒）和模糊壁纸（缩小 + 模糊）只取决于键：键一样就给缓存里的那一份，不再画。
// 同一个键同时只画一次：盖上幕布和预热同时要，等的是同一次。
// 所有权：值归缓存。调用方 Acquire 拿到一张租约（Lease），用完 Dispose 租约，从不 Dispose 值本身。
// 有租约没还的值不会被扔；没人用的值超过 capacity（至少 1，刚画好的那份最新，不会被自己挤掉）个时，最久没用的先 Dispose。
// 不碰值本身：GDI+ 的图同一时刻只能一个线程画，调用方只在 UI 线程上画（见 OverlayForm）。

namespace LockCurtain;

/// 用完 Dispose 的一份借用：Dispose 只是归还，值还归缓存。重复 Dispose 只算一次
internal sealed class Lease<T>(T value, Action release) : IDisposable
{
    int returned;

    public T Value { get; } = value;

    public void Dispose()
    {
        if (Interlocked.Exchange(ref returned, 1) == 0) release();
    }
}

internal sealed class SharedCache<TKey, TValue>(int capacity) where TKey : notnull where TValue : class, IDisposable
{
    sealed class Entry(TValue value)
    {
        public readonly TValue Value = value;
        public int Users;
        public long LastUsed;
    }

    readonly object gate = new();
    readonly Dictionary<TKey, Entry> entries = new();
    readonly Dictionary<TKey, Task<bool>> rendering = new();
    long clock;

    /// 缓存里有就同步给（返回的 Task 已完成）；没有就在线程池上 render，存进缓存再给。render 返回 null 时给 null
    public async Task<Lease<TValue>?> Acquire(TKey key, Func<TValue?> render)
    {
        while (true)
        {
            Task<bool> pending;
            lock (gate)
            {
                if (entries.TryGetValue(key, out var hit))
                {
                    hit.Users++;
                    hit.LastUsed = ++clock;
                    return new Lease<TValue>(hit.Value, () => Release(hit));
                }
                pending = Render(key, render);
            }
            if (!await pending.ConfigureAwait(false)) return null;
            // 画好已经存进缓存，回到上面拿；刚好被别的 Release 挤掉的话再画一次
        }
    }

    /// 先画好放进缓存，不借（预热）
    public Task Prewarm(TKey key, Func<TValue?> render)
    {
        lock (gate) return entries.ContainsKey(key) ? Task.CompletedTask : Render(key, render);
    }

    /// 没人借着、unwanted 说不要的，马上 Dispose（比如背景换了，旧背景的图留着只占内存）
    public void Drop(Func<TKey, bool> unwanted)
    {
        lock (gate)
            foreach (var key in entries.Where(p => p.Value.Users == 0 && unwanted(p.Key)).Select(p => p.Key).ToList())
            {
                entries[key].Value.Dispose();
                entries.Remove(key);
            }
    }

    /// 在 gate 里调。同一个键已经在画就等它；任务的结果是画没画出来
    Task<bool> Render(TKey key, Func<TValue?> render)
    {
        if (rendering.TryGetValue(key, out var running)) return running;
        var task = Task.Run(() =>
        {
            TValue? value = null;
            try { value = render(); }
            finally
            {
                lock (gate)
                {
                    rendering.Remove(key);
                    if (value != null && !entries.ContainsKey(key))
                    {
                        entries[key] = new Entry(value) { LastUsed = ++clock };
                        Trim();
                    }
                    else value?.Dispose();
                }
            }
            return value != null;
        });
        rendering[key] = task;
        return task;
    }

    void Release(Entry entry)
    {
        lock (gate)
        {
            entry.Users--;
            Trim();
        }
    }

    /// 在 gate 里调：没人借着的超过 capacity 个，最久没用的先扔
    void Trim()
    {
        var idle = entries.Where(p => p.Value.Users == 0).OrderBy(p => p.Value.LastUsed).ToList();
        foreach (var p in idle.Take(idle.Count - capacity))
        {
            p.Value.Value.Dispose();
            entries.Remove(p.Key);
        }
    }
}
