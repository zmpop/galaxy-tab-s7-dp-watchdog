# 在 v1.4.0 上单独添加「供电方向（FORCE_SINK）」开关

> **适用版本**：第 1~2.6 节是 fs1/fs2/fs3 共有的实现；第 2.7、2.8 两节描述的是 **v1.4.0+fs3** 的
> 最终形态，fs1 原始版本在唤醒路径上与此不同（fs1 会跳过 `restore_video()`、且 `hpd` 无边沿，
> 唤醒约 8 秒）。逐版差异见 [VERSIONS.md](../VERSIONS.md)。fs1 的原始源码可用
> `git checkout v1.4.0-fs1 -- v1.4.0-force-sink` 取回。

基线：`zmpop/galaxy-tab-s7-dp-watchdog` tag `v1.4.0`（commit `1bec1aa`，"wake gate + screen-off timeout enforcer"）  
产物目录：`D:\WorkBuddy_temp\2026-12-03-11-56-42\tpdp\v140\`  
改动规模：`screenvid.sh` 393 → 472 行；新增 1 个 CGI；另改 3 个文件各几行。**没有引入 1.8/1.9/1.11 的任何逻辑**。

| 文件                | 交付物                                        |
| ----------------- | ------------------------------------------ |
| 改好的完整模块目录         | `v140\build\tab-dp-watchdog\`              |
| 补丁（可 `git apply`） | `v140\v1.4.0-add-force-sink.patch`         |
| 可直接刷的包            | `v140\dist\tab_dp_watchdog-v1.4.0-fs1.zip` |



---

## 1. 为什么上一份文档不能直接用

v1.4.0 和 1.11.x 是两个完全不同的骨架：

| 能力                             | v1.4.0                                | v1.11.x |
| ------------------------------ | ------------------------------------- | ------- |
| 主循环                            | 1 秒固定节拍，`while true` 里就是心跳 + 事件 + 状态机 | 同       |
| `otgcut` 守护（每 200ms 压 otg）     | **不存在**（v1.9.1 才有）                    | 有       |
| `sink gate`（port_type=sink 断电） | **不存在**（v1.8.0 才有）                    | 有       |
| 外部 VBUS 判断 `usb/online`        | **完全没有**                              | 到处都有    |
| 软恢复 / HPD 边沿重训 / hold 锁存       | **不存在**                               | 有       |
| 配置热加载                          | 只在启动时 source 一次                       | 部分热加载   |

所以在 v1.4.0 上，**根本没有任何东西会切断平板对外 5V**——它不是"切了又自己开"，而是从来没切过。这个开关在 1.4.0 上的价值比在 1.11.x 上更大，同时要补的配套也更少（没有别的守护抢着写 `otg/online`）。

---

## 2. 一共 6 处改动

行号均为 **v1.4.0 原文件**行号，改完后的行号见括号。

### 2.1 节点定义（原 40 行 → 41–42 行）

```sh
TYPEC_PORT=/sys/class/typec/port0
OTG_ONLINE=/sys/class/power_supply/otg/online
EXT_VBUS=/sys/class/power_supply/usb/online
```

### 2.2 参数区（原 44 行之后 → 47–60 行）

```sh
# ---- "always a sink" switch (v1.4.0+fs) ----
# FORCE_SINK=1: the tablet must never act as a power Source. The daemon pins
# otg/online=0 on every tick with no timeout, so the port can never feed the
# external screen (or any USB device) from the battery. Only otg/online works
# here: max77705 rejects port_type=sink with "invalid typec_role" while a
# partner is attached, so port_type is not an option.
FORCE_SINK=0
FS_CFG_TICKS=3          # re-read FORCE_SINK from the config every N ticks (~3s)
RESTORE_REQUIRE_VBUS=1
```

`RESTORE_REQUIRE_VBUS` 的理由见 §3，不能省。

### 2.3 配置值校验（原 53 行之后 → 71–72 行）

```sh
[ -f "$LOGDIR/config" ] && . "$LOGDIR/config"
# the config is plain text written by the CGIs; never trust its values blindly
case "$FORCE_SINK" in 0|1) ;; *) FORCE_SINK=0 ;; esac
case "$RESTORE_REQUIRE_VBUS" in 0|1) ;; *) RESTORE_REQUIRE_VBUS=1 ;; esac
```

### 2.4 VBUS 判断函数（原 71–73 行 `cable_present()` 之后 → 96 行）

```sh
# Is the port being fed from outside? usb/online is the authoritative answer
# (it tracks VBUS on the CC/PD path, not the DP link).
ext_vbus_ok() {
    local u
    u=$(cat "$EXT_VBUS" 2>/dev/null)
    [ -z "$u" ] && return 0          # node missing: never block on it
    [ "$u" = "1" ] && return 0
    return 1
}
```

### 2.5 `restore_video()` 加前置校验（原 131 行函数体内，紧跟 `link_present` 判断之后）

```sh
restore_video() {
    if ! link_present; then
        ...
        return 2
    fi
    if [ "$RESTORE_REQUIRE_VBUS" = "1" ] && ! ext_vbus_ok; then
        rm -f "$MARKER"
        echo on > "$STATE_FILE"
        log "restore skipped: no external VBUS (usb/online=$(cat "$EXT_VBUS" 2>/dev/null)) - hpd=1 on an unsupplied port is the panic path"
        return 2
    fi
    local i=0 ok=0
```

返回 2 而不是 1：让调用方走「已跳过」而不是「失败重试」，否则会累积 `VIDEO_MAX_FAIL`。

### 2.6 主循环：重读配置 + 每拍压 5V（原 247 行 `while true; do` 之后）

```sh
while true; do
    # ---- "always a sink" switch (v1.4.0+fs) --------------------------------
    # otg/online is the only lever that actually removes the tablet's 5V, and
    # the kernel re-arms the 5V boost within ~1s, so it must be re-pinned
    # every tick - a one-shot write is useless.
    fs_tick=$((fs_tick + 1))
    if [ "$fs_tick" -ge "$FS_CFG_TICKS" ]; then
        fs_tick=0
        _fs=$(sed -n 's/^FORCE_SINK=\([01]\).*/\1/p' "$LOGDIR/config" 2>/dev/null | tail -n 1)
        case "$_fs" in 0|1) FORCE_SINK=$_fs ;; esac
    fi
    if [ "$FORCE_SINK" = "1" ]; then
        if [ "$(cat "$OTG_ONLINE" 2>/dev/null)" != "0" ]; then
            echo 0 > "$OTG_ONLINE" 2>/dev/null
        fi
        if [ "$sink_notice" != "1" ]; then
            sink_notice=1
            log "force_sink: ON - ..."
        fi
    elif [ "$sink_notice" = "1" ]; then
        sink_notice=0
        log "force_sink: OFF - ..."
    fi
```

配套两个变量（原 245 行 `feed_retry=0` 之后）：

```sh
sink_notice=0
fs_tick=0
```

两处实现细节：

- **写前先读**。每次写 `otg/online` 都会让 `max77705` 驱动同步重配置，1.4.0 的节拍是死的 `sleep 1`，写多了会把 1 秒拖成 3–7 秒，连带把唤醒闸门和 DP 轮询都拖慢。
- **用 `sed` 单行取值，不要 `. "$CFG"`**。整个 source 会把 `WAKE_GATE`、`HZ_MODE` 之类一起热重置，1.4.0 的语义是「配置只在上电时读一次」，热加载单个键不会破坏这个语义。

### 2.7 不要屏蔽恢复路径（2026-12-03 修正，原设计有误）

最初的做法是「开关打开时跳过 restore 与慢重试」，理由写的是「端口没电，怎么恢复都没用」。真机
实测证明这个判断错了两处：

**(a) 开关打开 ≠ 端口没电。** `FORCE_SINK=1` 只压 `otg/online`；屏自己在供电时 `usb/online=1`，
链路完全可恢复。屏蔽 `restore_video()` 之后，每次唤醒都退化成 `service.sh` 的 `port_type` 虚拟
拔插，实测要 8 秒才出画面（`17:57:01 wake` → `17:57:09 DP=1`）。这个分支已删除，改为直接调用
`restore_video()` —— 它内部的 `RESTORE_REQUIRE_VBUS` 校验本来就覆盖了「屏没电」（返回 2，不写
`hpd`）。

**(b) 慢重试同理。** 条件里的 `[ "$FORCE_SINK" != "1" ]` 已去掉；`restore_video()` 返回 2 时置
`slow=0`，不会累积失败，真正失败（返回 1）才进慢重试。

```sh
                log "screen on but video down (status=$ACT_ST src=$src) - restoring"
                restore_video
                case "$?" in
                    0) slow=0 ;;
                    2) slow=0 ;;                 # nothing to do: no partner / no VBUS
                    *) slow=1; slow_tick=0 ;;
                esac
```

### 2.8 `restore_video()` 必须有真实的 0→1 边沿

原文只写 `echo 1 > hpd`。hpd 本来就是 1 时这是空操作：内核看不到边沿，不会重训链路，connector
一直 `disconnected`。开机那次就是这么烧掉 6 秒的（`17:56:01 startup` → `17:56:07 restore: HPD
path failed` → 掉进 `port_type` 兜底）。

```sh
        [ "$(cat "$HPD_NODE" 2>/dev/null)" = "0" ] || { echo 0 > "$HPD_NODE" 2>/dev/null; sleep 1; }
        while [ $i -lt 4 ]; do
            echo 1 > "$HPD_NODE" 2>/dev/null
            sleep 1
            refresh_actual
            if video_actual_on; then
                ok=1
                log "video restored (HPD edge 0->1) ok, latency ~$((i + 2))s"
                break
            fi
            i=$((i + 1))
        done
```

息屏时 `cut_video()` 已经把节点写成 0，所以正常唤醒不付这 1 秒。同机连测 3 轮：唤醒到
`DP=connected` 稳定 **1.88 s**。

---

## 3. 为什么必须加 `RESTORE_REQUIRE_VBUS`

v1.4.0 **完全没有 VBUS 检查**：`restore_video()` 上来就是 `echo 1 > hpd`，失败再 `port_type sink→dual`。在屏幕自己有电时这没问题；但本开关的常见用法恰恰是「屏没电、线还插着」——此时写 `hpd=1` 就是无供电重复上流，是已知的 kernel panic 路径（上游在 v1.6.0 专门为此加了闸，注释里写得很清楚）。

所以这 4 行不是可选加固，是这个开关的**安全前提**：开关关掉的那一刻，`FORCE_SINK` 变 0，如果不看 VBUS，`restore_video()` 会立刻在没电的端口上写 `hpd=1`。

想保留 1.4.0 原行为（不建议）：把 `RESTORE_REQUIRE_VBUS=0` 写进 `/data/adb/tpdp/config`。

---

## 4. Web 三件套

### 4.1 新增 `web/cgi-bin/sink`

完整文件见 `v140\build\tab-dp-watchdog\web\cgi-bin\sink`。要点：

- 只做 **持久化**，不碰硬件、不重启守护（重启守护会拆掉 DP 链路导致黑屏）；
- 原子改写：`grep -v '^FORCE_SINK='` → 追加 → `mv` 覆盖 → `sync`；
- `sync` 不能省。实测过一次掉电：`mv` 完成后立刻断电，重启后键值丢失，因为数据还在页缓存；
- 返回 JSON，并把当前 `otg`/`usb` 一并带上，前端不用再查一次。

### 4.2 `web/cgi-bin/status`

三处：默认值行加 `FORCE_SINK=0`；校验白名单 `for v in ... FORCE_SINK`；JSON 末尾加 `"force_sink":%d,"otg_online":%d,"usb_online":%d` 并在 `printf` 参数里对应追加三个值。

`printf` 的格式串与参数**必须一一对应**，多一个少一个整个 JSON 就错位，前端会静默失败。

### 4.3 `web/index.html`

在「屏幕唤醒控制」卡片之后插入新卡片（`class="card"`，开关沿用既有 `class="sw"` / `<span class="knob">`），JS 部分：

- `var sink={on:0,busy:false};`
- `paintSink()` + `#swSink` 的 click 处理器（乐观绘制，失败回滚）；
- `fetchStatus()` 里同步 `force_sink` 与 `otg_online`/`usb_online`。

同步那段必须带 `!sink.busy`：否则点击后 2 秒内的一次轮询会把乐观绘制改回旧值，开关看起来「自己弹回去」。

### 4.4 `customize.sh`（漏了必 403）

```sh
  for f in status devices save recover hz wake sink autoshut.sh; do
```

Magisk 解压不保留权限位，CGI 靠这里 `set_perm` 才能执行。漏掉的表现是：界面正常、能点，但请求 403，日志里**一条记录都没有**（CGI 根本没被执行）。

---

## 5. 我没有动的地方：`service.sh` 的三处 `echo 1 > hpd`

v1.4.0 的 `service.sh`（DP 故障看门狗）有三处写 `hpd=1`，都没有 VBUS 校验：

| 位置                               | 触发条件                 | 与本开关的关系                          |
| -------------------------------- | -------------------- | -------------------------------- |
| `hz_reevaluate()`（约 133–136 行）   | 切换刷新率档位 / 开机时档位与上限不符 | 切换档位时屏通常有电，风险低                   |
| `boot_video_failsafe()`（约 193 行） | 开机时 partner 在、链路 off | 开机时若屏没电，会写；属 1.4.0 既有行为          |
| 陈旧 `video_off` 标记清理（约 311 行）     | 标记超过阈值且屏幕已亮          | **最可能被本开关连带触发**：息屏切断 → 拔屏供电 → 唤醒 |

要一并加固，把 `screenvid.sh` 里的 `ext_vbus_ok()` 复制过去，三处改成：

```sh
ext_vbus_ok && echo 1 > "$HPD_NODE" 2>/dev/null
```

我没默认改，因为这会改动 1.4.0 的 DP 恢复行为，超出「只加一个开关」的范围；但它和开关共用同一个场景，建议你在测试时一起加。

---

## 6. 我已经做过的验证

### 6.1 状态机（把改好的真实代码块抽出来跑，不是另写模拟）

```
1) flag=0, 2 ticks      : otg=1 (want 1)      ← 开关关闭时不碰硬件
2) flag=1, 3 ticks      : otg=0 (want 0)      ← 压住
3) kernel re-arms otg=1 : otg=0 (want 0)      ← 内核重新 arm 后被立刻压回（核心行为）
4) flag=0, 2 ticks      : otg=0 (want 0)      ← 关闭时不写 otg=1
日志：ON 1 次、OFF 1 次（无刷屏）
```

第 3 项是这套方案能不能成立的关键：单次写入会被内核复原，必须每拍复压。

### 6.2 CGI（在设备上跑暂存副本）

```
{"ok":true,"force_sink":1,"otg":0,"usb":1,"msg":"已开启：平板始终保持受电方…"}
{"ok":false,"msg":"force_sink 参数无效（需要 0 或 1）"}     ← force_sink=9
{"ok":false,"msg":"缺少 force_sink 参数"}                    ← 空 body
```

非法值不写配置，日志里留一条 `web: force_sink -> 1 (otg=0 usb=1)`。

### 6.3 `status`

解析出的 JSON：`force_sink=1, otg_online=0, usb_online=1, screen=on, video=on, hz_mode=auto, gate=1`。

### 6.4 安装包

- `magisk --install-module` 实跑，`exit 0`，`customize.sh` 全流程无报错；
- 暂存目录权限：`web/cgi-bin/sink` = `-rwxr-xr-x`，其余 CGI 同为 0755；
- 暂存目录内全部脚本 `sh -n` 通过；`module.prop` 解析为 `v1.4.0+fs1` / `14001`；
- 补丁可干净应用：在 LF 基线上 `git apply --check` 通过，应用后与交付目录逐字节一致。

### 6.5 两个已知坑（实测）

1. **降级安装会立刻改写 `module.prop`**。在已装 1.11.x 的设备上装这个 1.4.0 包，Magisk 会先把 `module.prop` 覆盖进 `/data/adb/modules/tab_dp_watchdog/`（版本显示立刻变成 v1.4.0+fs1），但其余代码要重启才切换。我这次测试后已把 `module.prop` 还原成 v1.11.2-local5，五个文件的 md5 与 1.11.2 基线逐一对齐。你自己测试时注意：**降级测试完要么重装回去，要么手工改回 `version=`**，否则 Magisk 里显示的版本和实际代码不一致。
2. **1.4.0 的 `screenvid.sh` 启动时会检查 `/data/adb/tpdp/video.disabled`**，存在就直接退出。1.11.x 若留下过这个文件，降级后开关会「完全没反应」——先 `rm -f /data/adb/tpdp/video.disabled`。

---

## 7. 刷入与回滚

刷入（Magisk App → 模块 → 从本地安装 → 选 `tab_dp_watchdog-v1.4.0-fs1.zip` → 重启）：

```sh
adb push v140/dist/tab_dp_watchdog-v1.4.0-fs1.zip /sdcard/Download/
```

开关用法（重启后）：

```sh
# 开
adb shell "su -c '/data/adb/magisk/busybox wget -qO- --post-data \"force_sink=1\" http://127.0.0.1:<端口>/cgi-bin/sink'"
# 校验：otg 应为 0，bat 不应持续为负
adb shell "su -c 'echo otg=$(cat /sys/class/power_supply/otg/online) usb=$(cat /sys/class/power_supply/usb/online) bat=$(cat /sys/class/power_supply/battery/current_now)'"
adb shell "su -c 'grep force_sink /data/adb/tpdp/log | tail -3'"
```

日志里 `web: force_sink -> 1` 与 `[video] force_sink: ON` **两行都要有**；只有前者说明守护没读到（`LOGDIR` 不一致或 §2.6 没插进 `while` 内）。

回滚：

```sh
adb shell "su -c 'sed -i \"/^FORCE_SINK=/d\" /data/adb/tpdp/config'"   # 关掉开关
# 或整包退回官方 v1.4.0
```

---

## 8. 硬约束（别踩）

1. **不要在 partner 供电时写 `otg/online=1`**。本机 2026-12-03 13:31 实测：`usb=1` 时写 1，设备立刻失联（adbd + WiFi 全断），约 90 秒后重启。所以关闭开关只停止压制，让内核自己把 Source 能力 arm 回来。
2. **开关生效不靠重启守护**（重启断链路黑屏），靠主循环每 3 拍重读配置。
3. **CGI 写配置后必须 `sync`**。  
   |  |  |  
   | --- | --- |
4. **不要用 `pkill -f` 重启守护**：`pkill -f modules/tab_dp_watchdog/screenvid.sh` 会匹配到 adb 自己的命令行，把整条 `su -c` 杀掉、后续命令静默丢失。用 `kill $(pgrep -f "tab_dp_watchdog/screenvid" | head -1)`。
5. **开关打开时外屏黑是预期结果**：端口没电，屏自身也没电时它必然黑；此时 `pclk` 可能仍非 0（编码器还在跑），不能拿它当「屏活着」的证据。
