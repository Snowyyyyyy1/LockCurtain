# LockCurtain 详细说明

Mac 版的完整用法和实现细节。简介、安装和 Windows 版见 [README](../README.zh-CN.md)。

在每块屏幕上盖一层「壁纸 + 压暗 + 图案 + 提示文案」的遮罩，并把遮罩做成对屏幕捕获透明，让后台自动化任务照常工作。
遮罩显示期间只拦截真人的键鼠输入，程序合成的输入照常放行；不处理任何账号信息。
离开模式和看门狗会调用系统锁屏，除此之外不改变锁屏状态。

## 快速开始

```bash
git clone https://github.com/Snowyyyyyy1/LockCurtain.git
cd LockCurtain
./build.sh
open LockCurtain.app
```

不要用 `open -n`，它会另起一个实例。菜单栏始终呈现同一台初代 Mac，并在屏幕里用像素图标区分状态：平时是笑脸，遮罩盖着时抠出一把锁，防偷窥监控中是眼睛（疑似旁人变橙、防窥保护中变红斜杠、暂停是双竖杠、锁屏休眠待机是闭眼弧线），保持唤醒时屏幕里是咖啡杯。
左键点开是面板，见「菜单栏面板」；右键（或按住 ⌃ 点）是菜单：

| 菜单项 | 作用 |
|---|---|
| 进入离开模式 | 不锁屏，遮罩盖在桌面上让 agent 干活；真人一碰就先锁屏再撤遮罩，见下文 |
| 锁屏遮罩预览 | 立即显示遮罩，不用真的锁屏 |
| 紧急关闭遮罩 | 任何时候强制撤掉遮罩 |
| 设置…（⌘,） | 打开设置窗口 |

## 菜单栏面板

左键点菜单栏图标弹出，从上到下：

- **常用操作**：盖上幕布、预览幕布、设置。
- **防偷窥保护 & 在场自动幕布**：顶部状态胶囊与防偷窥主开关（仅控制旁人模糊/调暗/提醒）、一句当下摘要；下方独立提供「离开自动盖幕布」与「回来自动撤幕布」开关（与防偷窥解耦，可只开自动盖/撤而不开偷窥提醒；仅开「回来自动撤幕布」时平时不开摄像头，只在离开模式下按需启动）；点击「详情」可展开实时相机状态、人脸/威胁数、主人匹配度进度条、重录/追加模板和实时调试窗。
- **手机**：已配对手机的连接状态（蓝牙/网络），点击直达设置中的「手机」页。
- **阻止睡眠**：现在有哪些 app 不让 Mac 睡。「显示器」是不让屏幕变暗（看视频、演示），「系统」是不让机器睡（屏幕可以黑）。
  - 数据来自 `IOPMCopyAssertionsByProcess`，不需要权限；面板开着时每 2 秒刷新。
  - powerd、coreaudiod 这类系统服务（程序在 `/System`、`/usr/sbin`、`/usr/libexec` 等目录下）不逐个列出，只在底下计数。
    `/usr/bin` 下的 `caffeinate` 是人自己跑的，照常列出。
  - 右上角「保持唤醒」：不盖遮罩，只让 Mac 不睡，相当于 Amphetamine 的会话。可选一直、1 / 2 / 5 小时、到指定时间、某个 app 开着时。
    - 只拦系统睡眠（`PreventUserIdleSystemSleep`），屏幕照样按系统设置熄灭，合盖照样睡。
    - 和离开模式互不影响：锁屏、解锁都不会结束它，只有点「停止」、时间到了或那个 app 退出才结束。
    - 开着时菜单栏图标变成咖啡杯，卡片里多一行显示还剩多久。
    - LockCurtain 退出时还开着的会话，下次启动接着开：一直的照开，定时的没到点才开，跟着 app 的那个 app 还开着才开（按 bundle ID 找）。
      配合设置里的「登录时打开 LockCurtain」，开机就自动保持唤醒，相当于 Amphetamine 的「启动时开始会话」。
- **过去 24 小时**：一条支持鼠标悬停查看时段明细（起止时间、状态与时长）的时间条，加上睡眠、在用、被阻止三个总时长，以及被阻止期间各 app 各占多久。
  - 被阻止 = 有程序不让睡的时间，去掉睡着的和你在用的。系统认为你在用（`UserIsActive`）的时候本来就不会睡，算不上被谁拦着。
  - 几个 app 同时在拦时，每个 app 都算满这段时间，所以各 app 的时长加起来可以超过总数。
  - 系统服务计入被阻止的总时长，但合成一行显示。已经退出的系统服务认不出来，会当成 app 列出。
  - 数据来自 `pmset -g log`，读一次要 3～4 秒，所以每次打开面板时在后台读，5 分钟内不重读。
    日志的读法（大部分断言只有 Released 一行，要按时长倒推）写在 `Sources/SleepLedger.swift` 文件头。

## 设置窗口

| 页 | 内容 |
|---|---|
| 通用 | 登录时打开 LockCurtain（默认关，用系统登录项 `SMAppService`）、在 Dock 中显示（默认关）、在菜单栏中显示（默认开）、锁屏时显示遮罩（默认开）、遮罩实时小样与图案/背景/文字；关于（版本号、自动检查更新） |
| 手机 | 已配对的手机、走网络连接开关与本机地址列表；iPhone 端同步显示并可快捷开关/暂停视觉防偷窥 |
| 离开模式 | 看不到你时自动盖上幕布、检测到你回来时自动撤下幕布（独立于防偷窥提示，仅需录入主人面容）；屏幕常亮、亮度调到最低，见「离开模式」；立即进入离开模式与全局快捷键 |
| 视觉防偷窥 | 防偷窥提示与遮挡主开关、暂停/恢复、发现旁人时的保护方式（模糊/调暗/只提醒）、独立的离开模式自动盖上/撤下开关、主人面容模板录入/追加/重置/清除、本地模型状态与实时调试窗 |
| 保持唤醒 | 独立保持唤醒状态与改时长 / 到指定时间 |
| 规则 | 满足条件时自动进入离开模式，见「规则」 |
| 远程控制 | 命令行路径和命令、快捷指令的配置步骤 |
| 权限 | 屏幕录制、辅助功能、蓝牙、相机的授权状态和申请按钮；抓取当前壁纸（只重新抓一遍放进内存，不写任何文件） |

**两个图标都隐藏后怎么回到设置：** 在访达或启动台里再打开一次 LockCurtain，
或者运行 `--send settings`。再次打开时，系统会把 reopen 事件送给已经在运行的实例，不会另起一个（实测）。

图标开关存在 UserDefaults 里，运行中的 App 用 KVO 监听，所以从外面改也会立即生效：

```bash
defaults write dev.local.lockcurtain showDockIcon -bool true
defaults write dev.local.lockcurtain showMenuBarIcon -bool false
```

**遮罩图案**：机械眼（默认）、魔瞳、镇宅符、机械表、保险库、挂锁、自定义图片、告示牌、不显示。机械眼和魔瞳会盯光标（Windows 版也会）：光标一动，眼球就转过去看它，光标停在眼睛上时直视，在另一块屏上时斜着看过去；盯着时光圈或竖瞳收窄、不眨眼，光标停下 3 秒后回去东张西望。开着视觉防偷窥时，光标停下 3 秒后，眼睛改盯镜头前离得最近的人（脸框最大的那个，不管是不是你），人走开 3 秒后再回去东张西望；鼠标一动又先盯光标。这只借用防偷窥已经开着的摄像头，不为它另开，所以没开防偷窥、系统锁屏或睡眠时只跟光标。有人在镜头前时图案不降帧、不停帧（Windows 版没有）。光标位置每帧读一次 `NSEvent.mouseLocation`，不需要新权限；移动鼠标不会撤遮罩（移动和触控板手势会被吞掉，下层 app 收不到，但光标照样动），只有按键、点击、滚轮会。程序挪动光标时眼睛也会跟。开了「减弱动态效果」时不动。镇宅符照《太上秘法镇宅灵符》（正统道藏洞真部神符类）第三十道描的，原注「盗贼不侵，万事称意」。自定义图片默认是账户头像，在通用页可以换成任意图片（缩到 512px 以内存进设置的 `curtainImage`），可以选裁成圆形（`curtainImageRound`）。
通用页里点缩略图切换，下次显示遮罩时生效；也可以 `defaults write dev.local.lockcurtain curtainArt mechEye`
（取值 `mechEye` / `demonEye` / `talisman` / `clock` / `vault` / `padlock` / `custom` / `sign` / `none`）。动画图案都按时间实时画，每秒 30 帧，
加新图案见 `Sources/CurtainArt.swift` 文件头。

**告示牌**：整屏只显示几行大字，给路过的人看，默认是「暂时离开 / 非占座　请勿挪动物品 / 谢谢」。在通用页选中告示牌后直接改内容，存在设置的 `curtainSign`；
第一行最大，其余行是它的 0.42 倍，每行不自动换行，字号由最宽的一行和总高度撑满，所以一行越短字越大。清空就只剩背景。
底色用「遮罩背景」选纯黑或纯白，文字颜色自动反过来。选了告示牌时不显示下面说的标题和提示，离开模式的「屏幕常亮」固定为开、「亮度调到最低」固定为关，不然告示看不见。
静态文字，不耗电；只有 Mac 版有。

**遮罩背景**：壁纸（默认，当前壁纸压暗 28%）、模糊壁纸、纯黑、纯白、星空、远山、碳纤维。星空、远山、碳纤维是程序画的静态图，
每次显示遮罩时按屏幕像素尺寸在后台线程画一张（2 倍屏上 150～800 毫秒），不跑动画，也不用抓屏。
纯黑能让外接屏也暗下来（外接屏调不了亮度）。纯白底上的文字和告示牌自动用黑字，解锁面板的底色加深（只有 Mac 版有纯白）。通用页里点缩略图切换，或者
`defaults write dev.local.lockcurtain curtainBackground black`
（取值 `wallpaper` / `blurred` / `black` / `white` / `starfield` / `hills` / `carbon`）。画法见 `Sources/CurtainBackground.swift`。

**遮罩文字**：图案下面的两行字，默认标题 `LockCurtain is Using Your Mac`、提示 `Press any key or click to unlock`。
在通用页的「遮罩文字」里改，下次显示遮罩时生效；某一行留空就不显示这一行，超过 480pt 宽自动换行。也可以
`defaults write dev.local.lockcurtain curtainTitle "Agent 正在用这台 Mac"`（提示那行是 `curtainSubtitle`），
`defaults delete dev.local.lockcurtain curtainTitle` 恢复默认。

## 规则

一条规则由若干条件组成，**开着的条件全部满足**时进入离开模式。一个条件都没开的规则不会触发。

| 条件 | 说明 |
|---|---|
| 空闲 N 分钟 | 键盘、鼠标 N 分钟没动（`CGEventSource.secondsSinceLastEventType`） |
| 某个 app 或进程在运行 | 列表里任意一个在运行即可。可以填 app 的 bundle ID，也可以填进程名：命令行工具没有 bundle ID，比如 `claude` 就要填进程名 |
| 有 app 在阻止睡眠 | 列表留空时，任意 app 在阻止睡眠即可；也可以只列几个 app（bundle ID 或进程名）。认法和面板的「阻止睡眠」一样，系统服务和 LockCurtain 自己不算 |
| 时间段 | 起止时间加星期几。允许跨午夜，跨过去的后半夜算开始那天 |
| 接着电源 | 用电池时不触发 |

触发方式：

- **只在条件刚满足的那一刻触发一次。** 你回来撤掉遮罩后，条件要先变成不满足、再重新满足，才会再次触发。
  否则「某 app 在运行」这类会一直成立的条件，在你撤掉遮罩后会马上又把遮罩盖上。
- **新建或修改规则后的第一次检查不触发**，App 启动后的第一次检查也不触发。
  所以改出一条正好满足的规则时，不会把正在改设置的人盖住。
- **锁屏期间暂停检查，状态保持不变。** 否则解锁的那一刻条件会从「不满足」变成「满足」而触发，
  人一碰又锁屏，形成死循环。
- 条件结束后（比如 agent 退出了），遮罩保持，等人回来。

规则每 5 秒检查一次，存在 `~/Library/Application Support/LockCurtain/rules.json`。
判断逻辑是纯函数（`Sources/Rules.swift`），自测在 `Tests/RulesSelfTest.swift`。

## 怎么退出遮罩

遮罩放在层级 400 的私有空间里（不可用时退回 `CGShieldingWindowLevel() + 1`），覆盖一切。三条退出路径：

1. **按任意键** —— 全局按键监听
2. **点任意鼠标键** —— 全局鼠标监听
3. **看门狗** —— 前两条不可用（缺辅助功能权限、监听被系统停用）连续超过 120 秒时，先锁屏再撤遮罩，防止锁死；锁屏失败也照样撤

前两条依赖辅助功能权限。监听正常时遮罩不限时长，被系统停用会自动重新启用；
真实锁屏下盲输密码解锁，遮罩也会随解锁通知撤掉。都失效时用菜单「紧急关闭遮罩」，或 `pkill -9 -f LockCurtain`。

真人的按键、点击、滚轮会被吞掉，不会落到遮罩下面 agent 正在操作的窗口上。
遮罩刚显示的 1 秒内不认真人输入（避免点菜单那一下的余波、触控板惯性直接把它撤掉），但照样吞掉。

真人输入之后怎么撤，取决于遮罩是怎么出现的：

| 模式 | 怎么出现 | 真人输入之后 |
|---|---|---|
| 锁屏 | 系统锁屏后自动盖上 | 直接撤，露出系统锁屏 |
| 预览 | 菜单「锁屏遮罩预览」或 `--preview` | 直接撤，回到桌面 |
| 离开 | 菜单「进入离开模式」、规则触发或 `--send away` | 先锁屏，等锁屏界面出来再撤 |

## 离开模式

真实锁屏下自动化工具能不能照常工作没有保证，离开模式换了个思路：**不锁屏**，
遮罩盖在已解锁的桌面上，agent 在正常会话里干活；安全由 LockCurtain 负责——
真人一碰键鼠，输入被吞掉，同时调 `SACLockScreenImmediate` 锁屏，等系统锁屏界面（时钟、密码框）显示出来、淡入做完才撤遮罩
（`com.apple.screenLockUIIsShown` 之后再等 1.5 秒，通知最多等 5 秒）。系统的「已锁」标志在锁屏界面出来前约 2 秒就变了，不能只看它。
路过的人看不到桌面、碰不到任何窗口，按一下只会进入系统锁屏。

设置窗口「离开模式」页的「回来时」可以改成「验证 Mac 密码或触控 ID」：真人一碰，遮罩不撤，遮罩下方出现解锁面板
（头像、名字、密码框、触控 ID），全在 LockCurtain 自己的窗口里，不弹任何系统框。密码交给系统在本机核对
（OpenDirectory 的 `verifyPassword`），LockCurtain 只拿到通过与否，不保存、不记录密码。通过就直接撤遮罩、
不锁屏，agent 不受影响；连错 3 次改成先锁屏再撤；按 Esc 或 60 秒没操作只收起面板，遮罩留着。
面板开着时只放行落在面板里的鼠标和面板拿到焦点时的按键（不带 ⌘ / ⌃），其余照样吞掉，遮罩也暂停抬层级。
触控 ID 用 `LAAuthenticationView` 嵌在面板里。**还没实测完**：私有空间里的面板能不能拿到键盘焦点、
密码框的安全输入打开后事件 tap 还收不收得到按键，要看日志里那行 `unlock: 面板 key=…`。

防休眠（设置窗口「离开模式」页，只在离开模式生效，真实锁屏时不防，免得锁屏过夜的 Mac 永远不睡）：

| 设置 | 默认 | 作用 |
|---|---|---|
| 屏幕常亮 | 开 | 开：`PreventUserIdleDisplaySleep`，屏幕不熄。关：只 `PreventUserIdleSystemSleep`，允许熄屏；但熄屏后如果系统设置了「立即要求密码」，会话会被锁上 |
| 亮度调到最低 | 关 | 进入时把屏幕亮度调到 0，撤遮罩时恢复。走 DisplayServices 私有 API，实测只有内置屏支持，外接屏跳过。进程被 `kill -9` 时来不及恢复，需手动调回 |

合盖仍会让 MacBook 休眠，防休眠断言管不了这一条。

## 视觉防偷窥的人脸模型

视觉防偷窥用前置摄像头认出机主，认人靠 InsightFace 的 MobileFaceNet（`w600k_mbf`）。
这份权重只许非商用研究和个人自用，所以仓库不放它，发布包也不带它。要用这个功能，先自己下载：

```bash
./scripts/fetch-face-model.sh        # 要 uv；下载、校验 SHA256、转成 CoreML、编译
```

脚本把模型编译到 `Models/`，再装到 `~/Library/Application Support/LockCurtain/Models/`。
发布版从后者读，装好后重新开启视觉防偷窥就行，不用重启 App。
自己用 `./build.sh` 编的包会顺带把 `Models/` 里的模型打进 App；`release.sh` 编的发布包不打，打进去了就报错停下。
模型来源、校验值和实测数据见 `Models/MODEL_PROVENANCE.md`。

## 控制接口

给 agent、脚本和远程控制用。App 内只有一套命令处理逻辑，本机走 Unix 域套接字，
App 自己不监听任何网络端口；远程控制都是在外面调用这条命令行。

```bash
LC=/Applications/LockCurtain.app/Contents/MacOS/LockCurtain
$LC --send away      # 进入离开模式（App 没运行时会先拉起）
$LC --send preview   # 显示预览遮罩（同上）
$LC --send hide      # 撤遮罩；离开模式下先锁屏再撤
$LC --send status    # 查询状态
$LC --send settings  # 打开设置窗口（App 没运行时会先拉起）
```

一行命令进，一行 JSON 出；回复里 `ok` 为 true 时退出码 0，否则 1：

```json
{"locked":false,"mode":"away","ok":true,"running":true,"exitPathsHealthy":true,"level":2147483629,"space":true}
```

`mode` 取值 `none` / `lock` / `preview` / `away`；`exitPathsHealthy`、`level`（遮罩当前层级）、`space`（遮罩是否在私有空间里）、
`unlock`（`lockScreen` / `systemAuth`）和 `unlocking`（解锁面板是否开着）只在遮罩显示时出现。
App 没运行时 `status` / `hide` 不会拉起它，直接返回 `{"ok":true,"running":false}`。

**安全约束：任何命令都不会露出已解锁的桌面。** 离开模式下的 `hide` 和真人输入一样先锁屏；
没有远程解锁。控制通道就算被人拿到，最多只能把遮罩拉起来或者锁屏。

套接字在 `~/Library/Application Support/LockCurtain/control.sock`，权限 0600，
服务端还用 `getpeereid` 校验对方 uid，只接受当前用户。多个实例同时运行时，
靠 `control.lock` 文件锁决定由谁提供服务。在沙箱里运行的 agent 可能连不上这个套接字，
需要把路径加进沙箱白名单，或者在沙箱外调用。

### 远程控制：快捷指令 + SSH

```
iPhone 快捷指令「通过 SSH 运行脚本」 → 组网（如 Surge Ponte） → Mac 的 sshd → $LC --send away
```

1. Mac 打开「系统设置 → 通用 → 共享 → 远程登录」，建议只允许密钥登录
2. 快捷指令里添加「通过 SSH 运行脚本」，脚本填上面那条完整路径的命令，认证方式选 SSH 密钥
3. 远程开启要求 Mac 是醒着的：组网唤醒不了休眠的 Mac；进入离开模式之后才会防休眠

## 界面构成

```
NSWindow  styleMask = 0
          level     = 2147483629（动态，见下）
          space     = SkyLight 私有空间，绝对层级 400（见下）
          ignoresMouseEvents = true
          canBecomeKey = false
└── contentView
    ├── wallpaperView   layer.contents = CGImage（壁纸 / 模糊壁纸 / 程序画的背景，纯黑、纯白时为空），backgroundColor 是底色，
    │                   contentsGravity = resizeAspectFill
    ├── dimView         black，壁纸 alpha 0.28、模糊壁纸 0.35，其余 0
    ├── artView         NSHostingView(CurtainArtView)：眼睛 160x160 centerY -88，30 帧/秒，
    │                   自定义图片 140x140 centerY -78；系统开了「减弱动态效果」时停在一帧；
    │                   告示牌是铺满整屏的 NSHostingView(SignView)，textStack 空着、移到底边上方 40
    └── textStack       标题 15pt medium / 提示 12pt semibold，宽度随文字、最宽 480 换行，
                        空的那行不放；vertical + centerX，spacing 15，顶边 centerY +10
```

### 私有空间（层级 400）

macOS 先按空间（Space）的绝对层级叠放窗口：普通桌面 0、锁屏 300、锁屏上的通知 400；
同一个空间里，才按窗口层级排。遮罩显示时会新建一个绝对层级 400 的空间，把所有遮罩窗口放进去
（`SkyLightSpace.swift`，做法同 [Lakr233/SkyLightWindow](https://github.com/Lakr233/SkyLightWindow)）。
这样普通空间里的窗口，层级再高也盖不过遮罩。

实测（2026-10-26，macOS 26，主屏和外接屏）：

| | 普通空间，层级 `shield+1` | 私有空间 400 |
|---|---|---|
| 别的窗口在普通空间、层级 `Int32.max` | 被盖住 | 在上面；遮罩的窗口层级设成 0 也一样 |
| 锁屏 | 锁屏界面的窗口更高（日志里见过 2147483630、2147483646），要靠下面的动态层级保护抬上去 | 直接在锁屏界面上面 |
| `excludingWindows` 抓屏 | 正常 | 正常 |

这是私有 API，系统升级可能失效，而且失效时不报错。所以每次放进去之后都用 `SLSCopySpacesForWindows`
查一遍（掩码要用 `0xFFFF`，实测 7 查不到自建的空间）。查不到就把遮罩窗口重建成普通窗口，
本次运行不再用私有空间，只靠窗口层级和下面的动态层级保护。加 `--no-space` 可以直接关闭。

### 动态层级保护

固定层级会被别的工具盖住：录屏、投屏工具的遮罩或镜像窗可以把层级设到 `Int32.max`。
镜像窗显示的是屏幕的真实内容，所以一旦盖在遮罩上面，就会把下层桌面露出来。

遮罩显示期间，每秒查一次 `CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, 我们最靠后的窗口)`。
只要发现别的进程的不透明窗口压在我们上面，就把全部遮罩窗口抬到「对方层级 + 1」，并重新排到最前。

- 层级封顶 `Int32.max`。超过之后会溢出成负数，窗口沉到最底层（实测）。
- 到顶之后如果还有平级的窗口，靠重新排到最前压住对方：层级相同时，后排到前面的窗口在上（实测）。
- 抬高之后不会降回来，每次 `show()` 都从 2147483629 重新开始。
- 最坏情况下，别的窗口会在遮罩上露出不到 1 秒。
- 遮罩在私有空间里时照样运行，作为私有空间失效时的后备。

## 壁纸层怎么来的

不读取壁纸文件，而是直接抓系统绘制壁纸的那个窗口：

```swift
let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
let display = content.displays.first { $0.displayID == screen.displayID }!
let wallpaperWindow = content.windows.first {
    ["com.apple.dock", "com.apple.WindowManager"].contains($0.owningApplication?.bundleIdentifier ?? "")
        && ($0.title ?? "").hasPrefix("Wallpaper")
        && $0.frame.equalTo(display.frame)
}!

let filter = SCContentFilter(desktopIndependentWindow: wallpaperWindow)
let cfg = SCStreamConfiguration()
cfg.showsCursor = false
cfg.pixelFormat = 1111970369                              // BGRA
cfg.width  = Int(display.frame.width  * scale)
cfg.height = Int(display.frame.height * scale)
let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
```

只框住壁纸窗口，拿到的图不含 Dock、菜单栏和任何前台窗口。

实测对照（主屏 1728×1117 @2x）：

| 抓法 | 结果 | 大小 |
|---|---|---|
| `desktopIndependentWindow` | 纯净壁纸 | 15,644,387 B |
| `including: [壁纸窗口]` | 同上（逐字节一致） | 15,644,387 B |
| `display:` 整屏 | 含桌面内容 | 864,991 B |

## 和自动化工具共存

这是本项目的核心目标：遮罩挡人眼，不挡自动化。

### 输入：任何工具都放行

用 `kCGEventSourceUnixProcessID`（field 41）区分输入来源：

```
field41 == 0  → 硬件（真人）      → 吞掉，撤掉遮罩
field41 != 0  → 程序合成的事件    → 放行
```

所以不需要为每个工具维护白名单。已验证的来源：

| 来源 | 结果 |
|---|---|
| CGEvent 原生事件 | 遮罩保持 |
| `osascript` System Events 按键 | 遮罩保持 |
| cua-driver（移动 / 按键 / 点击） | 遮罩保持 |

想改成「除自己之外谁动键鼠都算真人」，设 `LOCKCURTAIN_STRICT=1`。严格模式的豁免名单：
可执行文件路径含 cua-driver 等关键词的进程、`LOCKCURTAIN_EXEMPT_PIDS="123,456"`，
以及 `~/Library/Application Support/LockCurtain/exempt-pids.txt`（每行一个 pid）。

运行时文件都放在 `~/Library/Application Support/LockCurtain/`，不放 `/tmp`：
`/tmp` 所有用户共享，别的用户能往里写豁免 pid、伪造 `overlay.json`。

### 抓屏：对捕获透明

遮罩窗口设 `sharingType = .none`，每块屏一个窗口，铺满整屏。

**遮罩窗口的 `alphaValue` 必须略低于 1（现在是单精度里小于 1 的最大值 0.99999994）。** 等于 1 时，系统认为遮罩挡住了下面的窗口：
被完全盖住的窗口会从整屏截图里整个消失；铺满 100% 时整屏截图直接全黑。
被盖住的 app 也认为自己不可见，可能停止重绘。只设 `isOpaque = false` 不管用。

实测一（2026-10-26，macOS 26，另一个进程的窗口压在遮罩下面，用 cua-driver 截整屏）：

| 遮罩窗口 | 遮罩显示前就开着、显示后变色的窗口 | 遮罩显示后才打开的窗口 | 被盖住的 app 认为自己可见 |
|---|---|---|---|
| `alphaValue = 1` | 截不到 | 截不到 | 否 |
| `alphaValue = 1`、`isOpaque = false` | 截不到 | 截不到 | 否 |
| `alphaValue = 0.999` | 截得到，是变色后的颜色 | 截得到 | 是 |

实测二（2026-10-27，macOS 26，主屏 + 外接屏，遮罩下面放一个 3 秒后变色的窗口；
每格用 ScreenCaptureKit 整屏、`screencapture -D`、单窗口截图三种抓法，各跑 3 次，结果一致）：

| 遮罩窗口 | 铺满 100% | 留 1px 缺口 |
|---|---|---|
| `alphaValue = 1` | 整屏全黑 ❌ | 只有壁纸，被盖住的窗口消失 ❌ |
| `alphaValue = 0.999` | 真实桌面，变色前后都拍到 ✅ | 真实桌面，变色前后都拍到 ✅ |

以前的版本按 `alphaValue = 1` 的结论给遮罩留了 1px 缺口，再拼一块 1px 宽的边缘窗，
让未覆盖区域只剩右上角 1 个像素。改成 0.999 之后铺满也能透出，缺口和边缘窗都删掉了。
单窗口截图（`SCContentFilter(desktopIndependentWindow:)`）不受遮罩影响，四种组合都正常。

实测三（2026-10-28，macOS 26）：同样的变色窗口，逐档把 alpha 往 1 推，每档跑两次。
WindowServer 用单精度存透明度，设 0.999 读回来是 0.9990000129：

| 设的值 | WindowServer 读回 | 抓屏 | 被盖住的 app 认为自己可见 |
|---|---|---|---|
| 1 | 1 | 整屏全黑 ❌ | 否 |
| 0.999 / 0.9999 / 0.99999 / 0.999999 | 对应的单精度值 | 真实桌面 ✅ | 是 |
| 0.99999994（`Float(1).nextDown`） | 0.9999999404 | 真实桌面 ✅ | 是 |
| 0.9999999999 | 舍入成 1 | 整屏全黑 ❌ | 否 |

所以取 `Float(1).nextDown`，再高就会被舍入成 1。换上之后用真 App 的预览遮罩（私有空间、两块屏）又跑了 3 次，结果一样。
测试程序是 `Tests/CaptureProbe.swift`，系统大版本升级后重跑一遍（`probe real` 不通过时退出码为 1）。
以前的 0.999 透出 0.1%：普通画面里不到 1 个色阶，但 HDR 高光比普通白亮好几倍，暗处可能看得出很淡的影子。
现在透出约千万分之六，HDR 下也看不出来。
`--no-stealth` 时用同一个值：app 以为自己被挡住而停止重绘的问题，和抓屏透不透明无关。

想关闭这个行为（例如希望录屏时对方能看到遮罩），加 `--no-stealth`。

### 如果确实需要显式排除

遮罩会把 windowID 写到 `~/Library/Application Support/LockCurtain/overlay.json`：

```json
{ "pid": 8398, "windowIDs": [51622, 51623], "updatedAt": "2026-10-25T07:20:32Z" }
```

外部工具读这个文件，用 `SCContentFilter(display:excludingWindows:)` 把这些窗口排除掉。
`Sources/CurtainCapture.swift` 里的 `CurtainCapture.displayExcludingCurtain()` 是参考实现，
它编译在本 App 内，外部工具调不到，照抄到自己的工具里即可：

```swift
let image = try await CurtainCapture.displayExcludingCurtain()
```

## 三个实现要点

### 1. 主线程不能同步等截图

`SCScreenshotManager.captureImage` 的完成回调需要主线程派发。
在主线程上用信号量等待结果 = 永久死锁，表现为整个 App 冻住、遮罩盖在屏幕上、按什么都没反应。

```swift
// 错误：主线程阻塞，回调永远回不来
let sem = DispatchSemaphore(value: 0)
Task.detached { image = try? await shoot(); sem.signal() }
sem.wait()

// 正确：先上屏，壁纸异步补
func show() {
    for screen in screens { /* 建窗、orderFrontRegardless，先黑底 */ }
    Task { @MainActor in
        let images = await WallpaperCapture.prewarm(screens: screens)
        for (id, img) in images { self.wallpaperLayers[id]?.contents = img }
    }
}
```

### 2. 两套坐标系不能混用

双屏时副屏壁纸永远匹配不到，退化成黑底。原因是拿 AppKit 坐标去比 CoreGraphics 坐标：

| 来源 | 副屏 frame | 坐标系 |
|---|---|---|
| `NSScreen.frame` | `(1728, 607, 1920, 1080)` | AppKit，原点主屏左下，y 向上 |
| `SCDisplay.frame` | `(1728, -570, 1920, 1080)` | CoreGraphics，原点左上，y 向下 |
| `SCWindow.frame` | `(1728, -570, 1920, 1080)` | CoreGraphics |

必须用 `SCDisplay.frame` 去比 `SCWindow.frame`。

### 3. 签名方式决定权限会不会丢

```
ad-hoc（codesign --sign -）
    designated => cdhash H"65424899..."                    ← 每次编译都变
固定证书
    designated => identifier "dev.local.lockcurtain"
                  and certificate leaf = H"7fa3491..."      ← 不变
```

系统把 designated requirement 整个存进 `csreq`。ad-hoc 的 requirement 就是 cdhash，所以：

| 操作 | ad-hoc | 固定证书 |
|---|---|---|
| 改代码重编译 | 授权失效 | 保留 |
| 改 Info.plist | 授权失效 | 保留 |
| 重新签署 | 授权失效 | 保留 |

`build.sh` 用哪张证书：环境变量 `LOCKCURTAIN_CERT`，没有就读仓库根目录的 `.signing-cert`（一行证书名，不进 git），
都没有才用 ad-hoc，并提示每次重新编译都要重新授权。自己建一张：钥匙串访问 → 证书助理 → 创建证书，
类型选「代码签名」，然后 `echo "证书名" > .signing-cert`。

钥匙串还有一层：配对记录（手机的密钥）存在登录钥匙串里，系统给每条记录记一个分区（`partition_id`）。
自签证书没有团队 ID，分区只能是 `cdhash:…`，所以每次重新编译、每次自动更新后第一次读配对记录都会弹钥匙串授权。
用 Developer ID 证书签，分区是 `teamid:…`，重新编译和更新都不再弹。发布版用的是 Developer ID。

开发时用 `./build.sh --debug` 编调试版 `LockCurtain Debug.app`：bundle ID 是 `dev.local.lockcurtain.debug`，同一张证书签。
系统权限、设置、运行时目录（`~/Library/Application Support/LockCurtain Debug/`）都和正式版分开，
所以可以和 /Applications 里的正式版同时开着，互不抢控制套接字；第一次要单独给它两个权限。调试版永远不检查更新。

## 系统权限

| 权限 | 用途 | 怎么给 |
|---|---|---|
| 屏幕录制 | 读取壁纸窗口 | `--args --request-permissions` 或系统设置 |
| 辅助功能 | 全局按键 / 鼠标监听（退出遮罩） | 需在系统设置里手动勾选 |

辅助功能没有弹窗（应用不带 Dock 图标时不会出现），
需要到「系统设置 → 隐私与安全性 → 辅助功能」点 `+` 添加 `LockCurtain.app`。

## 自动更新和发布

自动更新用 [Sparkle](https://sparkle-project.org) 2.10.1，`build.sh` 下载固定版本、核对 sha256 后打包进 App。

- 发布版每天查一次 GitHub Release 上的 `appcast.xml`。有新版本时弹出更新窗口，点了才下载安装，不会自己装。
  设置「通用 → 关于」里可以关掉自动检查，也可以手动「检查更新…」；菜单栏右键菜单和 App 菜单里也有。
- 遮罩显示时不打扰：定时检查查到新版本先不弹窗，等遮罩撤掉再弹；正要重启安装时遮罩盖着（比如进了离开模式），
  也等撤掉再重启，不会为了更新撤遮罩（`Sources/Updater.swift`）。
- 更新包用 EdDSA 签名，签名对不上就拒装；新版本和旧版本用同一张证书签，designated requirement 不变，
  屏幕录制和辅助功能权限不会丢（都实测过）。
- 自己从源码编的版本没有公钥（`LOCKCURTAIN_EDDSA_PUBLIC_KEY`），不检查更新，也就不会被官方版本覆盖。

Windows 版用 [WinSparkle](https://winsparkle.org)，和 Mac 共用同一把 EdDSA 密钥，见 `windows/LockCurtain/Updater.cs`。

发新版本（维护者）：

1. 改 `VERSION`（Mac 和 Windows 共用），写 `release-notes/<版本>.md`：「- 」开头一行一条，
   只对一边成立的写成「- [mac] …」「- [win] …」。提交并推送。
2. `./release.sh`：编 Mac 和 Windows 版，签更新包，生成 `appcast.xml` 和 `appcast-windows.xml`，产物放进 `dist/`。
   签名用登录钥匙串里 `lockcurtain` 账户下的 EdDSA 私钥（`.cache/Sparkle-2.10.1/bin/generate_keys --account lockcurtain` 生成）。
   这把钥匙丢了，已经装上的 App 就再也收不到更新，要另外备份。
3. 检查 `dist/` 没问题后 `./release.sh --publish`，用 `gh` 建 Release 并上传。
   App 从 `releases/latest/download/` 读更新清单，所以总是读到最新那个 Release 的。

## 文件结构

```
LockCurtain/
├── build.sh                      下载 Sparkle + 图标 + 编译 + 签署 + 权限检查
├── release.sh                    发布：打包、签更新包、生成 appcast、建 GitHub Release
├── scripts/fetch-face-model.sh   下载人脸模型、转 CoreML，装到用户模型目录（模型不进仓库、不进发布包）
├── Models/MODEL_PROVENANCE.md    人脸模型的来源、校验值、许可和实测数据
├── VERSION                       版本号，Mac 和 Windows 共用
├── release-notes/                每个版本的发布说明
├── README.md / README.zh-CN.md   简介和安装（英文 / 中文）
├── LICENSE                       AGPL-3.0
├── docs/guide.md                 本文
├── Sources/
│   ├── main.swift                入口，命令行参数分发
│   ├── AppDelegate.swift         主菜单、菜单栏、Dock 图标、reopen、命令分发
│   ├── StatusPanel.swift         菜单栏左键弹出的面板：常用操作、阻止睡眠和保持唤醒、过去 24 小时
│   ├── MenuBarGlyph.swift        菜单栏图标：初代 Mac，平时屏幕上是笑脸，遮罩盖着时抠出一把锁
│   ├── Preferences.swift         通用设置的 UserDefaults key
│   ├── SettingsWindow.swift      设置窗口（SwiftUI）：通用 / 离开模式 / 远程控制 / 权限
│   ├── RulesPane.swift           设置窗口的规则页和规则编辑器
│   ├── Rules.swift               规则模型、条件判断、边沿触发（纯函数）
│   ├── RuleEngine.swift          规则存储、系统状态采集、定时检查
│   ├── OverlayController.swift   遮罩窗口、锁屏监听、退出路径
│   ├── SkyLightSpace.swift       把遮罩放进层级 400 的私有空间（私有 API，失效时退回）
│   ├── CurtainArt.swift          遮罩图案的列表和视图
│   ├── CurtainBackground.swift   遮罩背景：壁纸、模糊壁纸、纯黑、纯白，和程序画的星空、远山、碳纤维
│   ├── MechEye.swift             遮罩上的机械眼（SwiftUI Canvas，按时间 t 画帧）
│   ├── ArtPresets.swift          其余动画图案：魔瞳、镇宅符、机械表、保险库门、挂锁
│   ├── WallpaperCapture.swift    壁纸采集（纯 async）
│   ├── CurtainInputFilter.swift  真人输入 / 合成输入判定
│   ├── CurtainCapture.swift      带排除的整屏抓取 + windowID 发布 + 运行时文件路径
│   ├── PowerGuard.swift          离开模式的防休眠、亮度（内置屏亮度在 actor 上读写，不占主线程）
│   ├── KeepAwake.swift           保持唤醒：不盖遮罩的防休眠，定时或跟着某个 app 结束
│   ├── SleepBlockers.swift       现在谁在阻止睡眠（读电源断言），分显示器 / 系统两类
│   ├── SleepLog.swift            解析 pmset -g log 的电源断言和睡眠 / 唤醒事件
│   ├── SleepLedger.swift         过去 24 小时的睡眠 / 在用 / 被阻止统计
│   ├── IntervalSet.swift         时间区间的并、交、差
│   ├── ProcessTable.swift        读进程表：全部 pid、可执行文件路径
│   ├── ControlServer.swift       控制接口：Unix 域套接字服务端 + --send 命令行客户端
│   ├── Updater.swift             自动更新（Sparkle）：只有发布版打开，遮罩盖着时不弹窗、不重启
│   └── ScreenChangeCoalescer.swift  屏幕变化通知合并 + 布局差异比对
├── Tests/
│   ├── ScreenChangeCoalescerSelfTest.swift  合并器自测，运行方式见文件头
│   ├── SleepLogSelfTest.swift    电源日志解析、区间代数、24 小时统计的自测
│   ├── RulesSelfTest.swift       规则自测，运行方式见文件头
│   └── CaptureProbe.swift        遮罩下面的窗口抓屏拍不拍得到（会真的盖遮罩），运行方式见文件头
├── Tools/
│   ├── make-icon.swift           用代码画 App 图标（初代 Macintosh），build.sh 调用；--ico 出 Windows 图标
│   └── EyePreview.swift          离线渲染动画图案的拼图和 GIF，运行方式见文件头
├── windows/                      Windows 版（C#，在 Mac 上用 windows/build.sh 交叉编译）
├── proposals/                    未合入的改动提案；已合入的在 archive/
└── LockCurtain.app               构建产物
```

## 命令行

```bash
open LockCurtain.app                           # 正常运行；已在运行时打开设置窗口
open -n LockCurtain.app --args --status        # 打印系统权限
open -n LockCurtain.app --args --preview       # 立即显示遮罩并常驻（直到按键或点击）
open -n LockCurtain.app --args --capture       # 抓取所有屏幕壁纸
open -n LockCurtain.app --args --no-stealth    # 关闭抓屏透明
open -n LockCurtain.app --args --level 3000    # 自定义窗口层级
open -n LockCurtain.app --args --no-space      # 不用私有空间，只靠窗口层级
LockCurtain.app/Contents/MacOS/LockCurtain --send status   # 控制运行中的实例，见「控制接口」
```

