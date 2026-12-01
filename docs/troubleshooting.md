# 根因分析:Galaxy Tab S7 一线通(DP Alt Mode)外接触摸屏黑屏问题

> 实验环境:SM-T970(SM8250),One UI 5 / Android 13,Magisk 28.1,
> 一线通 USB-C 全功能线(视频+触摸+反向供电),外接触摸屏 2560×1600@120Hz(ELAN 04f3:8512)。
> 所有结论均经 ADB 实时采集的内核日志与状态时间线验证。

## 一、问题现象

| # | 现象 |
|---|---|
| 1 | 单独插一线通(屏幕无外部供电):平板有连接提示音,屏幕黑屏 |
| 2 | 正确顺序(先屏幕供电、后一线通)才显示;先插线后供电则黑屏,必须重新拔插一线通 |
| 3 | 重启平板后黑屏,必须重新拔插一线通 |
| 4 | 从屏幕端拔插 PD 供电线后黑屏;从电源端拔插同一根线则很快恢复 |

## 二、核心机制:DP Alt Mode 协商是"边沿触发、一次性"的

USB-C 视频链路的建立需要依次完成:

```
① CC 附着检测(听到提示音=仅完成此步)
② PD 供电协商
③ VDM 能力发现(Discover Identity / SVIDs / Modes)
④ Enter Mode + DP Configure(Pin Assignment)
⑤ HPD 置位(屏幕宣告"我在这")
⑥ DP AUX/EDID 链路训练
⑦ 出画面
```

**关键**:这套握手只在 CC attach 边沿触发时执行一次。协商失败/中断后,
规范上不会自动重试;对端后续上电、本端重启,都不会重新发起——
除非再次出现 detach→attach 边沿(物理拔插,或本模块的虚拟拔插)。

## 三、逐现象根因

### 现象 1/2:屏幕供电与协商顺序

- 平板作 source 只能输出 5V/约 0.9A,点不亮屏幕背光 → 屏幕必须外部供电(正常设计)。
- 屏幕未上电时,其 CC 下拉电阻可从平板的 VBUS 5V"寄生供电"维持存活 →
  平板检测到附着并响提示音,但 PD/VDM 无应答 → 协商停在 ③④。
- 屏幕事后上电不会触发平板重试(无新边沿)→ 黑屏。
- 本模块的解法:屏幕上电、触摸 USB 枚举后,由看门狗主动制造边沿。

### 现象 3:重启后黑屏(实测证据)

重启后采集到的状态:

```
Type-C partner: PRESENT(附着从未断开,CC 上的 Rd 一直在线)
extcon0:        DP=0(外接屏按"已断开"处理)
dp_debug:       全零(DP 链路完全未重建)
DisplayManager: 只剩内置屏
```

平板侧状态机随重启清零,但对端(屏幕)持续上电、保持附着——
双方互相"等对方先开口",没有 detach 边沿就永远不重新协商。

### 现象 4:PD 供电线拔插位置差异(实测时间线)

监控采样(1 秒粒度)捕获的完整过程:

**从屏幕端拔插(故障路径)**

```
T+0    拔线:屏幕整机 brown-out 猝死,触摸消失,DP=0
       平板立刻翻转为 [source],用 5V 寄生维持视频口 CC(partner 不掉)
T+3    插回:屏幕快速启动,以 sink 身份挂上(吃平板电池,实测峰值 -2069mA),
       DP 一度恢复
T+15   屏幕策略引擎要拿回 source 角色(正常工作时要反向给平板供电),
       角色翻转触发异常 detach,平板侧内核日志:
         max77705_detach_pd : Detach PD CHARGER
         max77705_port_type_set: invalid typec_role   ← 三星驱动状态机落入非法态
       之后 partner 在 0/1 间震荡、CC 事件持续风暴,端口永久卡死 → 黑屏
```

**从电源端拔插(恢复路径)**

```
拔线:充电头自身状态机复位(旧 PD 合同、VBUS 状态全部归零)
插回:平板获得全新附着流程 → 屏幕以 sink 过渡挂上 → 角色交换干净完成
      → 受电恢复,全程约 7 秒
```

**本质差异**:拔屏幕端时,充电头那边"从未拔出过"——
CC 断开确认需 tCCDebounce(≈100-200ms)、VBUS 下电更慢,
快速插回等于旧合同原样续期、屏幕带电热启动骑上平板残留的附着状态;
拔电源端时整条供电链的协商状态被彻底归零,全链路走一遍全新流程。

## 四、为什么"虚拟拔插"有效

向 `/sys/class/typec/port0/port_type` 依次写入 `sink`、`dual`,
会让 Type-C 控制器(MAX77705)执行一次 CC 电气状态切换——
等效于物理拔插产生的 detach→attach 边沿,
从而重新触发 ②~⑦ 的完整协商链。实测在故障态下执行,
约 5 秒恢复 2560×1600@120Hz + 触摸,与物理拔插效果一致。

## 五、验证过的无效方案(避坑)

| 方案 | 结果 |
|---|---|
| `msm-dp-display` 驱动 unbind/rebind | 内核未暴露 unbind 属性,不可行 |
| `max77705-usbc` 驱动 unbind/rebind | 端口复位后 CC 附着检测不恢复,还导致 ADB 掉线 |
| DRM debugfs `force detect` | HPD 信号路径未建立,无效 |
| 智能插座切断屏幕电源"模拟拔插" | 无效——平板 VBUS 维持 CC 附着,对平板而言线从未拔出 |

## 六、诊断速查

```bash
# DP 链路状态(DP=1 健康)
adb shell su -c 'cat /sys/class/extcon/extcon0/state'
# DP 链路细节(速率/通道/分辨率)
adb shell su -c 'cat /sys/kernel/debug/drm_dp/dp_debug'
# 触摸屏 USB 是否在线(04f3:8512)
adb shell su -c 'ls /sys/bus/usb/devices/'
# Type-C 端口与对端
adb shell su -c 'cat /sys/class/typec/port0/{data_role,power_role}'
# 内核 CC/PD 事件
adb shell su -c 'dmesg | grep -iE "max77705|ccic|uvdm" | tail -30'
```

## 七、原始实验数据

完整 1 秒粒度监控时间线见
[monitor-log-2026-11-09.txt](monitor-log-2026-11-09.txt)
(含屏幕端拔插故障路径与电源端拔插恢复路径的对照)。

## 八、2026-11-26 新增定案:拔掉屏幕 PD 供电导致内核 panic

### 现象

一线通正常工作,从**屏幕端**拔掉 PD 供电线(USB-C 数据线仍连着)后,平板在数秒到
十几秒内直接重启。不是软重启:三星 `power_off_reset_reason.txt` 没有记录,真正的
死因在 `ro.boot.bootreason`(`kernel_panic,asynchroomus_serror_ilterrupt`)与
RAMDUMP 的 `eRR.p` 里(同一签名 4 次:`RWC 80/83/86/89`)。

### 完整链条(kmsg + power_supply 逐帧对齐)

```
t+0.0s  屏幕 PD 供电被拔:usb/online 1 -> 0
t+0.5s  MUIC 判 OTG:port0 power_role sink -> source,otg/online=1
        电池放电 ~1.9A,Vbat 3.90V -> 3.73V(平板在给屏供电)
t+1~3s  DP 链路掉一次(屏幕侧掉电)-> 模块判"亮屏但视频没了"-> restore_video
        [sh: 1837] dp_display_usbpd_configure_cb: +++     <- echo 1 > drm_dp/hpd
        dp_display_enable: add DP_STATE_ENABLED  2560x1600@60(pclk 268.5/300MHz)
t+X    用户把 PD 插回 -> USB PD VDM 重协商
        dp_display_disconnect_sync: DP_STATE_ABORTED state(0x15f)
        sde_kms_wait_for_commit_done -110   x2
        TZBSP_ERR_FATAL_NOC_ERROR -> MM NoC fatal -> SError(NMI) -> panic
```

### 关键反证(为什么不是"欠压"或"断电"本身)

- 同一个 boot 里 `0x15f` 出现 **2 次**都没有 panic;
- 拔掉 PD 后把链路**彻底拆干净**(不再拉高 HPD),连续 4 次拔插全部正常,
  `R22/R24/R27` 计数为 0,boot_id 不变;
- 复测间隔 18.2s / 38.0s / 10.3s / 10.0s 均通过。

结论:致死的不是断电,而是**断电后视频流又被软件拉活,然后二次拆链**——
`HPD` 拉低时 DRM 侧的视频流仍为 ENABLED,commit 路径等不到完成,MM NoC 报致命错误,
TrustZone 收到 SError 后触发安全看门狗复位。

### 为什么不能从源头阻止(无效杠杆)

| 尝试 | 结果 |
|---|---|
| `port0/preferred_role = sink` | `invalid typec_role`,内核拒绝写入 |
| `port0/port_type = sink`(partner 挂着时) | `max77705_port_type_set: invalid typec_role`,3 次尝试 100% 失败 |
| 压 `otg/online = 0`(单次写) | 1 秒内被充电驱动重新打开,单次写无效 —— **但持续压制有效,见第十节更正** |

角色翻转确实无法从软件阻止;但**平板对外输出的 5V 可以压住**(每 200ms 压一次
`otg/online`),这是 v1.9.1 的 `otgcut.sh`。当时这一格写「软件开关无效」是因为只试了
单次写入,见[第十节](#十2026-11-26-2100-更正屏幕不断电的真因与有效杠杆)。

### v1.6.0 修复点

所有会把 HPD 拉高(或等效重新上流)的路径前校验 `usb/online == 1`:

| 文件 | 位置 |
|---|---|
| `screenvid.sh` | `restore_video()` 拉高 HPD 前;主循环 VBUS 边沿守卫(主动 `hpd=0` + 每 3s 复核) |
| `service.sh` | `boot_video_failsafe()`、`hz_reevaluate()`、陈旧 `video_off` 标记清理、`virtual_replug()` 及故障恢复主循环 |
| `action.sh` | 「执行」按钮的强制恢复 |
| `web/cgi-bin/hz` | 刷新率切换后的链路重枚举 |
| `web/cgi-bin/recover` | Web 界面的手动恢复 |

供电判定:外部供电在位 `usb/online=1` / `power_role=sink` / `otg/online=0` / 电池充电;
缺失时 `usb/online=0` / `power_role=source` / `otg/online=1` / 放电约 1.9A。
节点不存在(安装/卸载环境)不拦截。

行为:PD 断电期间外接屏不显示(预期),PD 接回约 3 秒画面自动恢复;息屏/亮屏切换
在供电正常时行为完全不变。逃生口 `VBUS_GUARD=0`(不推荐)。

## 九、`magisk --install-module` 报 `! Unable to extract zip file!`（v1.9.0 定案：归档结构错误）

### 现象

```bash
adb shell su -c 'magisk --install-module /sdcard/Download/tab-dp-watchdog-v1.6.0.zip'
- Device is system-as-root
! Unable to extract zip file!
```

**已定案（v1.9.0）：错判在这里。** 当时写下的结论是「本机 CLI 安装器坏了」，
换 v1.4.0 官方包也报同一个错，于是有了 `deploy_direct.sh` 这条绕路。
真实原因是**归档结构**：

```bash
unzip -l tab-dp-watchdog-v1.6.0.zip | head -3
#  tab-dp-watchdog/module.prop      <- 多了一层目录
#  tab-dp-watchdog/service.sh
```

`tools/build.py` 当时用 `os.path.relpath(p, ROOT)` 算归档内路径，把仓库里的
`tab-dp-watchdog/` 这一层也打进去了。安装器解压完找 `./module.prop`，只找到一个
同名目录，于是报「无法解压」——**任何**包都会失败，包括官方包（官方包被
`deploy_direct.sh` 那套流程重新打过一次，同样带上了前缀）。

修复后的正确结构，以及构建时的自检：

```bash
python3 tools/build.py
#  layout: root module.prop + META-INF/com/google/android/update-binary (0755)
unzip -l dist/tab-dp-watchdog-v1.9.0.zip | head -4
#  module.prop
#  service.sh
#  META-INF/com/google/android/update-binary
```

v1.9.0 起 `build.py` 会拒绝产出不符合结构的包：根级 `module.prop` 缺失、必需文件
缺失、出现 `tab-dp-watchdog/` 前缀、`update-binary` 没有执行位，任一命中即 `SystemExit`。

### 第二个坑：装上了但一个守护都不起

`unzip` 不还原 zip 里记录的权限位，解压后所有文件都是 `0644`：

```
-rw-r--r-- 1 root root 21075 service.sh     # 面具不会拉起它
```

表现为：模块列表里版本号已经是新版，`/data/adb/tpdp/log` 却一行新日志也没有。
v1.9.0 在 `customize.sh` 开头显式 `chmod 0755`，并且在 zip 内就把
`web/cgi-bin/*` 存成 `0755`（即使 `customize.sh` 没跑，Web 界面也不会 404）。

装完自查：

```bash
adb shell su -c 'ls -l /data/adb/modules/tab_dp_watchdog/*.sh'   # 必须 rwxr-xr-x
adb shell su -c 'tail -5 /data/adb/tpdp/log'                     # 必须出现 ===== service vX.Y.Z started
```

### 手动兜底（无面具环境仍然可用）

```bash
adb push tab-dp-watchdog-v1.10.0.zip /data/local/tmp/
adb shell su -c 'sh /data/local/tmp/deploy_direct.sh /data/local/tmp/tab-dp-watchdog-v1.10.0.zip'
# 等价于 tools/deploy_direct.sh，无面具 CLI 也能落地
```

`tools/deploy_direct.sh` 做的事和安装器一致：解压(去掉 META-INF) → 放进 `/data/adb/modules/tab_dp_watchdog`
→ owner `root:root`、脚本 `0755`、数据 `0644` → 清 `disable/remove/update/skip_mount` 标记 → 校验版本与守卫。
本模块不含 system 分区 overlay，只有 root 跑的脚本，所以直接放置与安装器产物字节等价。

验证：设备上 `service.sh`/`screenvid.sh`/`wakegate.sh`/`otgcut.sh` 四个守护正常拉起，
`uninstall.sh` 哈希与仓库 blob 一致。

## 十、2026-11-26 21:00 更正：屏幕不断电的真因与有效杠杆

### 起因

用户反馈两件事：并入模块后重新拔插 PD「画面不恢复」，以及「拔掉 PD 后触摸屏仍然有电」
——而并入模块之前的手工补丁版本是能断电的。逐项实测后发现：**能断电的那段逻辑从来
没进过模块**，而不是模块把功能弄坏了。

### 逐个杠杆实测（SM-T970，root shell，每次只改一个变量）

| 操作 | 结果 | 判定 |
|---|---|---|
| `echo 0 > drm_dp/hpd` | **11-27 重测：1 秒内 `disconnected` / `disabled` / `state=0x0` / `pclk=0`，5/5 可复现**（本节原记的「零变化」是错的，见下方修正） | 有效，但只切视频、不切 5V |
| `echo 1 > drm_dp/hpd`（HPD 已经是 1） | 无变化 | **空操作**——写同一个值不会动任何东西 |
| 切断之后 `echo 1 > drm_dp/hpd` | `pclk` 0→268500，1 秒回画面 | **有效（恢复就靠这个边沿）** |
| `echo sink > port0/port_type` | 立刻断链、`usb/online 1→0`；**约 48 秒后内核重新装回 Source**，期间仍供 1.3–1.5A；回读 `[dual] source sink`，看起来"没生效" | 半有效，且比原厂 ~25s 自然翻转更差 |
| `echo sink > power_role`（PR_SWAP） | 回读仍 `[source]` | 无效 |
| `echo 0 > otg/online`（单次） | 1 秒内被充电驱动重新置 1 | 无效 |
| **每 200ms 压 `otg/online=0`** | 电流从 -1600 附近掉到 -700 以下并保持 | **有效** |
| 熄屏 | `state 0xa5→0x0`，整条链路拆除 | 有效，但连带拆画面 |

### 修正（2026-11-27）：`hpd` 是边沿杠杆，不是空操作

上表第一行「零变化」带偏了整个 v1.7.0–v1.10.0：`cut_video()` 据此删掉了唯一的切断
动作，只写标记，**息屏后外接屏继续显示**（真机复现：屏幕 off 期间 `status=connected
enabled=enabled pclock=268500` 持续数分钟，日志每 3~5 秒刷一行「no usable cut lever」）。

真相是 `hpd` 只在**边沿**动作：1→0 拆链、0→1 重训，写同一个值是 no-op。当时是在
`echo 1 > hpd` 之后立刻 `echo 0` 并马上读节点，链路还没回落就读，于是记成了「空操作」。
重测结论（同一内核，活流 2560x1600@60，外部供电正常）：

- `hpd=0`：1 秒内 `pclk=0`；约 5 秒后内核把 `status` 抬回 `connected`，但 `enabled`
  仍是 `disabled`、`pclk` 仍是 0，画面仍然是黑的 → **判活不能用 `status`**；
- `hpd=1`（紧接切断）：1 秒内 `pclk` 回到 268500，画面回来，且**不掉 USB**；
- `port_type` 拔插只在「HPD 本来就是 1、链路因别的原因死了」时才需要。

v1.11.0 按这三条重写：`cut_video()` 真写 `hpd=0`、判活用 `enabled=disabled &&
pclk=0`、切断期间每 15 秒重压，恢复阶梯把 `hpd=1` 提到第一级。

### v1.8.0 的 sink 闸门为什么失败

按 v1.8.0 的设计钉 `port_type=sink` 想断 5V，实测三重代价：

1. partner 挂着时内核直接拒绝（`max77705_port_type_set: invalid typec_role`），
   只能等它自己掉；
2. 即使写进去了，内核 48 秒后重新装回 Source，这 48 秒里**仍然在供 1.3–1.5A**；
3. 端口被钉在 `[source]` 期间**无法充电**，而且这个状态会跨重启保留，得手工写回
   `dual` 才能恢复。

结论：`SINK_GATE` 默认关闭，只留作实验开关。

### 有效的做法（v1.9.1 `otgcut.sh`）

外部 VBUS 连续 3 次采样缺失即接管，每 200ms 把 `otg/online` 按回 0；PD 回来连续 20
次采样才释放。安全闸只在对端 `supports_usb_power_delivery=yes` 或本次开机 DP 亮过时
生效，避免把 U 盘之类的普通 OTG 会话断电。

真机日志：

```
20:48:13 [otgcut] external VBUS gone - cutting the tablet 5V boost
20:48:14 [otgcut] otg boost cut #1 (was=1 -> 0) ma=-469
```

### 附带结论：18:10 那次「验证通过」需要重新解读

回放 `out/verify-20261126-1810/series-window.csv`：t+0 `role=source usb=0 ma=-1929`，
t+26s `role=sink ma=-872`。也就是说那次平板**同样以 1.9A 在给屏供电**，屏幕"断电"的
观感来自 DP 一直没恢复（黑屏待机），不是停了 5V。

## 十一、判活陷阱：`status=connected` + `enabled` 会骗过守护

2026-11-26 19:18 的事故现场：

```
card0-DP-1/status   = connected
card0-DP-1/enabled  = enabled
card0-DP-1/dpms     = On
dp_debug pclock     = 0          <- 实际上一个像素都没在送
```

守卫当时用 `status=connected && enabled` 判活，于是"确认画面正常"，可屏幕是黑的。原因
是 PD 刚回来就写了 `hpd=1`，落在 VDM 重协商窗口里，链路停在半协商态。

从那以后（v1.7.0）：判活只看 `dp_debug` 的 `pclock > 0`；PD 回来先 `PD_SETTLE`
（默认 4 秒）等协商，并且 `usb/online` 要连续 `VBUS_OK_STRIKES`（默认 3）次采样为 1
才算供电回来——写 `port_type` 期间 VBUS 会 1→0→1 抖动。

## 十二、停用模块的正确姿势（v1.10.0）

`pkill -f tab_dp_watchdog` 看着"停掉了"，其实留下一堆半路状态：`video_off` 标记还在
（下次开机才会被清）、`sink_gate` 还压着端口、像素时钟上限也没恢复。结果是"关了模块
但行为还是模块的"。

正确做法是把配置改成 `ENABLED=0`（或界面顶部开关）：

```bash
adb shell su -c 'sed -i "/^ENABLED=/d" /data/adb/tpdp/config; echo ENABLED=0 >> /data/adb/tpdp/config'
adb shell su -c 'tail -6 /data/adb/tpdp/log'   # 应出现 switch: master switch OFF ...
```

`service.sh` 的 `apply_enabled()` 会在一个轮询周期内完成：三个守护退出 → 释放
`sink_gate`、`port_type` 写回 `dual` → 清 `video_off`（仅在确有外部供电时才抬 HPD）→
像素时钟上限恢复原值。写回 `ENABLED=1` 后 3 秒内全部恢复，无需重启。

---

## 十三、2026-12-02 定案：外接屏变黑、唤不回来，只能重启

### 现象

- 平板还在放视频声音，触摸正常，电源键能把系统从 Dozing 唤醒（`mWakefulness=Awake`）；
- 外接显示器**始终黑屏**，`dumpsys display` 里只剩 `mDisplayId=0`，外接屏整个从
  DisplayManager 消失；
- 重启后一切恢复。

关键前提：**这台平板没有内置屏**，外接显示器是唯一画面。所以"外接屏黑"= 整机黑。

### 日志证据

```
00:15:57 [video] vbus: external VBUS gone (usb/online=0 otg=0 role=source ma=-704)
                 - holding the link down, engaging the sink gate ...
00:15:58 [otgcut] external VBUS gone - cutting the tablet 5V boost (ma=-1596)
00:43:07 [video] cut drifted while the screen is off (pclk=537260) - re-cutting
00:43:09 [video] video cut confirmed via hpd=0 (pclk=0)
            ← 此后 10 分钟：一条 restore 行都没有
```

### 根因：两个"保护"互相把用户锁死

1. **`screenvid` 的空分支**。v1.7.0 的主循环里：

   ```sh
   if [ "$vbus_ok_now" = "0" ] && [ "$want" = "on" ]; then
       # unpowered: last_want is left alone on purpose ...
       :
   ```

   `last_want` 故意不更新 → 以后连 `restore` 都不会再被触发。设计假设是
   "没有外部供电就别碰链路，等 PD 回来"，在普通平板上这只是"外接屏暂时没画面"。
   在这台机器上，它就是**永久黑屏**。

2. **`otgcut` 只看 VBUS 不看屏幕**。屏幕亮着它照样 5Hz 压 `otg/online=0`：
   靠平板 5V 供电的接收端直接断粮，链路自然回不来，VBUS 也就永远不会回来——
   自锁。

### 修复（v1.11.1）

| 位置 | 改动 |
|---|---|
| `otgcut.sh` | 每 ~2s 查 `dumpsys power mWakefulness`，**只有 Asleep/Dozing 才切断**；读不到状态按"亮屏"处理；屏幕一醒立刻释放 |
| `screenvid.sh` | 新增 `soft_restore()`：`port_type=dual` 还 Source 能力 → 等内核自己重断言 HPD → 不行再虚拟拔插；**全程不写 `hpd=1`**（17:36 panic 路径） |
| `screenvid.sh` | `vbus_cut` / `MARKER` / sink 闸门只在**屏幕关着**时置位，亮屏时只记日志 |
| `screenvid.sh` | `RESTORE_MAX_FAIL=5`：软恢复连续失败 5 次 → 写 `video.disabled`，本次开机停用切断，把画面留给用户 |

### 排查同类问题的三个动作

```bash
# 1. 外接屏到底还在不在（比 DP 连接器状态更权威）
adb shell su -c 'dumpsys display | grep -c DisplayDeviceInfo'

# 2. 模块是不是在"等供电"
adb shell su -c 'grep -E "vbus:|soft restore|NOT holding" /data/adb/tpdp/log | tail -20'

# 3. 端口现在是谁在供电
adb shell su -c 'cat /sys/class/power_supply/usb/online /sys/class/power_supply/otg/online /sys/class/typec/port0/power_role'
```

`usb/online=0` + `role=source` + `ma=-1000` 上下 = 平板在反供接收端，这时任何
"断 5V" 的动作都等于拔显示器电源。
