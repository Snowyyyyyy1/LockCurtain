// CacheSelfTest —— 验证 windows/LockCurtain/SharedCache.cs：遮罩背景位图的缓存和所有权
//
// 运行（在 Mac 上也能跑，不需要 Windows）：
//   cd windows/Tests/CacheSelfTest && dotnet run
//
// 用一个记着有没有被 Dispose 的假值代替 Bitmap。全部通过返回 0，有失败返回 1。

using LockCurtain;

var failures = 0;
var total = 0;

void Check(bool cond, string name)
{
    total++;
    Console.WriteLine((cond ? "  OK   " : "  FAIL ") + name);
    if (!cond) failures++;
}

var renders = 0;
Func<Fake?> Slow(string name) => () =>
{
    Interlocked.Increment(ref renders);
    Thread.Sleep(100);
    return new Fake(name);
};

Console.WriteLine("== 命中和同时只画一次 ==");
var cache = new SharedCache<string, Fake>(capacity: 1);
var first = await cache.Acquire("a", Slow("a"));
Check(renders == 1 && first?.Value.Name == "a", "没有 -> 画一次");
var again = cache.Acquire("a", Slow("a"));
Check(again.IsCompleted && renders == 1, "再要同一个键 -> 同步给缓存里的，不再画");
var hit = await again;
Check(ReferenceEquals(first!.Value, hit!.Value), "给的是同一份");
renders = 0;
var together = await Task.WhenAll(Enumerable.Range(0, 6).Select(_ => cache.Acquire("b", Slow("b"))));
Check(renders == 1 && together.All(l => ReferenceEquals(l!.Value, together[0]!.Value)), "6 个同时要新键 -> 只画一次，共用一份");
renders = 0;
var warm = cache.Prewarm("c", Slow("c"));
var duringWarm = cache.Acquire("c", Slow("c"));
await warm;
Check((await duringWarm)?.Value.Name == "c" && renders == 1, "预热时来要 -> 等同一次，不重画");

Console.WriteLine("== 所有权 ==");
var a = first.Value;
first.Dispose();
Check(!a.Disposed, "还有一张租约没还 -> 不扔");
hit.Dispose();
foreach (var l in together) l!.Dispose();
Check(a.Disposed != together[0]!.Value.Disposed, "都还了 -> 超出 capacity 的最久没用的那份被扔，留下最近用的");
var survivor = a.Disposed ? together[0]!.Value : a;
Check(!survivor.Disposed, "留下的那份没被扔");

var twice = new SharedCache<string, Fake>(capacity: 1);
var x1 = await twice.Acquire("x", () => new Fake("x"));
var x2 = await twice.Acquire("x", () => null);
(await twice.Acquire("y", () => new Fake("y")))!.Dispose();      // y 没人用了，比 x 新
x2!.Dispose();
x2.Dispose();
Check(!x1!.Value.Disposed, "重复还同一张租约只算一次：另一张还借着，x 不会被当成没人用的挤掉");

Console.WriteLine("== 换背景时丢掉 ==");
var drop = new SharedCache<string, Fake>(capacity: 4);
var keep = await drop.Acquire("starfield", () => new Fake("starfield"));
await drop.Prewarm("hills", () => new Fake("hills"));
var hills = await drop.Acquire("hills", () => null);
var hillsValue = hills!.Value;
hills.Dispose();
drop.Drop(k => k != "carbon");
Check(hillsValue.Disposed, "没人用、不要了 -> 马上扔");
Check(!keep!.Value.Disposed, "正在用的不扔（窗口还开着）");
keep.Dispose();
Check(!keep.Value.Disposed, "还了以后没超出 capacity -> 留着");

Console.WriteLine("== 画不出来 ==");
var none = new SharedCache<string, Fake>(capacity: 2);
Check(await none.Acquire("black", () => null) == null, "render 返回 null -> 给 null，不存");
var threw = false;
try { await none.Acquire("boom", () => throw new InvalidOperationException("boom")); }
catch (InvalidOperationException) { threw = true; }
Check(threw && (await none.Acquire("boom", () => new Fake("ok")))?.Value.Name == "ok", "render 抛异常 -> 交给调用方，下次重新画");

Console.WriteLine(failures == 0
    ? $"全部通过（共 {total} 项）"
    : $"{failures} 项失败（共 {total} 项）");
return failures == 0 ? 0 : 1;

sealed class Fake(string name) : IDisposable
{
    public string Name { get; } = name;
    public bool Disposed { get; private set; }
    public void Dispose() => Disposed = true;
}
