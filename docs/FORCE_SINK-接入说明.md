# FORCE_SINK「供电方向」开关 —— 实现说明与旧版移植指南

目标版本：任意 `screenvid.sh` 为主循环的版本（本文档的定位锚点按 **v1.11.1 原版**给出，其他版本按锚点文本搜索即可）
参考实现：`/data/adb/modules/tab_dp_watchdog/`（本机 v1.11.2-local5）
文档路径：`D:\WorkBuddy_temp\2026-12-03-11-56-42\tpdp\FORCE_SINK-接入说明.md`

---

## 1. 它到底在做什么

一句话：**每个主循环周期（1 秒）把 `/sys/class/power_supply/otg/online` 压到 0，并且永远不还回去。**

平板作为 DRP 端口时，只要它自己被判定成 Source，就会用电池通过 VBUS 给外接屏供电（本机实测 `battery/current_now = -1.4A ~ -2.3A`）。这个状态是内核的 `max77705` 充电驱动自己维护的，用户态唯一能持续压制它的杠杆就是 `otg/online`。

**为什么不用 `port_type=sink`**：本机 `max77705` 在 partner 挂着时会拒绝 `port_type` 的 sink 写入，内核日志报 `max77705_port_type_set: invalid typec_role`，写入无效。v1.9.0 之前那套「power role governor」就是死在这里被删掉的。所以：

| 杠杆 | 效果 | 结论 |
|---|---|---|
| `port_type=sink` | partner 在线时被内核拒绝，`invalid typec_role` | 不可用 |
| `power_role=source/sink` | 同一驱动，同样被拒 | 不可用 |
| **`otg/online=0`** | 立即撤掉 5V 升压，内核约 1 秒后自己重新 arm，所以必须反复写 | **唯一有效** |

`otg/online` 的自愈特性是这套方案的核心难点：**写一次只在 1 秒内有效**，内核会把 Source 能力重新打开，因此必须每拍复压，不能「设一次就完事」。

---

## 2. 组成（四层 + 一个打包细节）

```
/data/adb/tpdp/config           FORCE_SINK=0|1            持久化开关（唯一真值）
screenvid.sh                    每 3 拍重读 config + 每拍压 otg=0
web/cgi-bin/sink                POST force_sink=0|1 → 原子写 config + sync
web/cgi-bin/status              多返回 force_sink / otg_online 两个字段
web/index.html                  「供电方向」卡片 + 开关 + 实时状态行
customize.sh                    CGI 可执行白名单必须包含 sink（否则 403）
```

设计要点：**CGI 只写配置，不碰硬件**。原因见 §5 第 2 条——重启守护会拆掉 DP 链路导致黑屏，所以开关必须靠守护自己热重读，不能靠重启生效。

---

## 3. 移植（v1.11.1 上共 4 处改动）

### 3.1 参数区：新增 `FORCE_SINK` 默认值

定位（v1.11.1 第 144–145 行附近）：

```sh
PD_SETTLE=4             # seconds to let the PD contract settle after VBUS returns
PD_REPAIR=1             # 1 = health-check (and repair) once PD has settled
```

在其后插入：

```sh
FORCE_SINK=0            # web switch: 1 = the tablet must never be a Source (pin otg/online=0 forever)
```

`OTG_ONLINE` 在 v1.11.1 第 140 行已存在（`OTG_ONLINE=/sys/class/power_supply/otg/online`），不需要另加。若你的版本没有，补上这一行。

### 3.2 变量区：新增两个运行时变量

定位（v1.11.1 第 646–650 行附近，`slow=0` / `slow_tick=0` / `restore_fail=0` 那一段）：

```sh
slow=0
slow_tick=0
restore_fail=0
```

在其后插入：

```sh
sink_notice=0          # FORCE_SINK edge already logged
cfg_tick=0             # config re-read cadence for FORCE_SINK
```

### 3.3 主循环开头：重读配置 + 压住 5V （核心）

定位（v1.11.1 第 675 行）：

```sh
while true; do
    # ---- external VBUS observation + sink gate (v1.8.0) --------------------
```

在 `while true; do` 之后、`# ---- external VBUS observation` 之前插入：

```sh
    # ---- "always a sink" web switch ---------------------------------------
    # FORCE_SINK=1 means the user wants the tablet to stay a power SINK no
    # matter what: never feed the port, never act as Source, no timeout and no
    # release. This is the only lever that actually removes the tablet's 5V -
    # max77705 rejects port_type=sink ("invalid typec_role") while a partner is
    # attached, so otg/online is what we pin.
    #
    # The value lives in the config, so re-read it here: the web CGI only
    # persists it, and restarting this daemon would tear the DP link down.
    cfg_tick=$(( ${cfg_tick:-0} + 1 ))
    if [ "$cfg_tick" -ge 3 ]; then
        cfg_tick=0
        _fs=$(sed -n 's/^FORCE_SINK=\([01]\).*/\1/p' "$LOGDIR/config" 2>/dev/null | tail -n 1)
        case "$_fs" in 0|1) FORCE_SINK=$_fs ;; esac
    fi
    if [ "$FORCE_SINK" = "1" ]; then
        if [ "$(cat "$OTG_ONLINE" 2>/dev/null)" != "0" ]; then
            echo 0 > "$OTG_ONLINE" 2>/dev/null
        fi
        if [ "$sink_notice" != "1" ]; then
            sink_notice=1
            log "force_sink: ON - otg/online pinned to 0, the tablet will not feed the port (usb=$(cat /sys/class/power_supply/usb/online 2>/dev/null))"
        fi
    elif [ "$sink_notice" = "1" ]; then
        sink_notice=0
        # Hand the port back to the kernel by simply stopping the pin. Do NOT
        # write otg/online=1 here: measured 2026-12-03 13:31, writing 1 while a
        # partner was supplying VBUS took the whole device down (adbd and WiFi
        # died, the unit rebooted). The kernel re-arms Source on its own within
        # a second or two once nobody is pinning it at 0.
        log "force_sink: OFF - the port is back under the kernel's own role control (usb=$(cat /sys/class/power_supply/usb/online 2>/dev/null))"
    fi
```

三个容易写错的细节：

1. **写前先读**：`if [ "$(cat "$OTG_ONLINE")" != "0" ]` 这个判断不是洁癖。每次写 `otg/online` 都会让充电驱动同步重配置一遍，本机实测会把 1 秒的主节拍拖到 3–7 秒。已经是 0 就别写。
2. **读配置用 `sed` 单行提取**，不要 `. "$CFG"`：配置文件里可能还有别的键和注释，source 整个文件会在主循环里引入意外副作用，而且每 3 秒 fork 一次外部 sed 比 source 便宜。
3. **反序匹配 `tail -n 1`**：config 被 CGI 重写过多次时可能有重复键，取最后一行为准。

### 3.4 关掉两条会打架的自动恢复路径（关键，否则开关等于没开）

开关打开时端口本来就没有 5V，任何「恢复画面」的动作都是无效动作，而且 v1.11.1 的恢复阶梯还会把自己弄死。

**第一处**：v1.11.1 第 862 行附近的软恢复调用点：

```sh
        elif link_present; then
            if soft_restore; then
```

改成：

```sh
        elif link_present && [ "$FORCE_SINK" != "1" ]; then
            if soft_restore; then
```

原因：`soft_restore()` 会做 `port_type sink→dual` 虚拟拔插，还会 `sleep` 好几秒等链路。在无 VBUS 的情况下它必然失败，失败累计到 `RESTORE_MAX_FAIL`（5 次）时会写 `/data/adb/tpdp/video.disabled` 并 `exit 0`——**整个守护从此退出**，开关直接失效，只能重启平板恢复。

**第二处**：v1.11.1 第 968 行附近的慢重试循环：

```sh
    # ---- slow retry loop for a stuck restore ----
    if [ "$slow" = "1" ] && [ "$want" = "on" ]; then
```

改成：

```sh
    # ---- slow retry loop for a stuck restore ----
    if [ "$slow" = "1" ] && [ "$want" = "on" ] && [ "$FORCE_SINK" != "1" ]; then
```

同样理由：它每 `RESTORE_RETRY_TICKS` 拍调一次 `restore_video()`。

> 若你移植的版本有本文档未提到的其它 `hpd` / `port_type` 写入路径，一律用 `[ "$FORCE_SINK" != "1" ]` 挂闸。判断标准很简单：**无 VBUS 时任何试图点亮外屏的动作都是纯浪费，且失败计数器会累积到写 `video.disabled`。**

### 3.5 不要动 `otgcut.sh`

v1.11.1 的 `otgcut` 守护已经在压 `otg/online`，但它的规则是「屏幕息屏才切、亮屏释放」，且**只写 0、从不写 1**（`grep 'echo 1 >' otgcut.sh` 无结果，已核对）。所以它和 `FORCE_SINK` 方向一致，不需要改，也不会互相打架——两者都写 0 时幂等。

---

## 4. Web 界面三件套

### 4.1 新增 CGI `web/cgi-bin/sink`（整文件）

```sh
#!/system/bin/sh
# CGI: "always a sink" switch.
#
# POST body: force_sink=0|1
#   1 = the tablet must never act as a power Source: screenvid pins
#       otg/online=0 on every tick and holds it there with no timeout, so the
#       port can never feed the screen / a USB device from the battery.
#   0 = default: the port goes back to the kernel's own role control, and the
#       automatic "cut the 5V while the sink is cold" hold resumes.
#
# The CGI only persists the value. screenvid re-reads it from the config every
# 3 seconds, so the switch applies without restarting the daemon (a restart
# would tear the DP link down and black the screen).
echo "Content-Type: application/json"
echo ""

LOGDIR=/data/adb/tpdp
CFG=$LOGDIR/config
mkdir -p "$LOGDIR"
FORCE_SINK=0
[ -f "$CFG" ] && . "$CFG" 2>/dev/null
case "$FORCE_SINK" in 0|1) ;; *) FORCE_SINK=0 ;; esac

body=""
if [ "$REQUEST_METHOD" = "POST" ] && [ -n "$CONTENT_LENGTH" ]; then
    body=$(dd bs=1 count="$CONTENT_LENGTH" 2>/dev/null)
fi

v=$(printf '%s' "$body" | sed -n 's/.*force_sink=\([^&]*\).*/\1/p' | head -n 1)
if [ -z "$v" ]; then
    printf '{"ok":false,"msg":"缺少 force_sink 参数"}'
    exit 0
fi
case "$v" in
    0|1) FORCE_SINK=$v ;;
    *)   printf '{"ok":false,"msg":"force_sink 参数无效（需要 0 或 1）"}'; exit 0 ;;
esac

# atomic rewrite: drop our key, re-append, rename over the original, then touch
touch "$CFG" 2>/dev/null
tmp="$CFG.tmp"
if [ -f "$CFG" ]; then
    grep -v -E '^FORCE_SINK=' "$CFG" > "$tmp" 2>/dev/null
else
    : > "$tmp"
fi
printf 'FORCE_SINK=%s\n' "$FORCE_SINK" >> "$tmp"
chmod 0600 "$tmp" 2>/dev/null
mv -f "$tmp" "$CFG" 2>/dev/null || {
    printf '{"ok":false,"msg":"配置文件写入失败"}'
    exit 0
}
touch "$CFG" 2>/dev/null
# A sudden power loss right after the switch must not roll the flag back.
# Measured 2026-12-03 13:31: the config was written and verified, then the
# device went down and came back without the FORCE_SINK key - the rename was
# still in the page cache. fsync it before reporting success.
sync 2>/dev/null

otg=$(cat /sys/class/power_supply/otg/online 2>/dev/null)
usb=$(cat /sys/class/power_supply/usb/online 2>/dev/null)
case "$otg" in ''|*[!0-9]*) otg=-1 ;; esac
case "$usb" in ''|*[!0-9]*) usb=-1 ;; esac

echo "$(date '+%Y-%m-%d %H:%M:%S') web: force_sink -> $FORCE_SINK (otg=$otg usb=$usb)" >> "$LOGDIR/log"

if [ "$FORCE_SINK" = "1" ]; then
    msg="已开启：平板始终保持受电方，不再向端口输出 5V（3 秒内生效）"
else
    msg="已关闭：端口供电方向交回内核，自动断电保持恢复（3 秒内生效）"
fi

printf '{"ok":true,"force_sink":%s,"otg":%s,"usb":%s,"msg":"%s"}' \
    "$FORCE_SINK" "$otg" "$usb" "$msg"
```

### 4.2 `web/cgi-bin/status` 增加两个字段

**(a)** 默认值那行（第 10 行附近）追加 `FORCE_SINK=0`：

```sh
WAKE_GATE=1; WAKE_GATE_TOUCH=1; TIMEOUT_ENFORCE=1; ENABLED=1; FORCE_SINK=0
```

以及校验白名单（第 16 行附近）：

```sh
case "$FORCE_SINK" in 0|1) ;; *) FORCE_SINK=0 ;; esac
```

**(b)** 采样 `otg/online`（放在 `usb_online` 采样旁边）：

```sh
otg_online=$(cat /sys/class/power_supply/otg/online 2>/dev/null)
case "$otg_online" in ''|*[!0-9]*) otg_online=-1 ;; esac
```

**(c)** 输出 JSON 末尾加 `,"force_sink":%d,"otg_online":%d`，并把 `"$FORCE_SINK" "$otg_online"` 追加到参数列表末尾。字段顺序无所谓，但 `printf` 的格式串与参数**必须一一对应**，多一个少一个会让整个 JSON 错位。

### 4.3 `web/index.html`

**(a) 卡片**：放在「模块总开关」卡片之后（`<div class="card dep">` 里，`关闭后本模块完全停手…` 那段 `<p class="hint">` 所在卡片结束处）：

```html
<div class="card dep">
  <h2>供电方向</h2>
  <p class="hint">开启后平板<b>只受电、不向外供电</b>：无论亮屏还是息屏、外屏是否已掉电，端口始终保持为受电方，绝不用电池向外输出 5V（关闭前实测约 -1.4 至 -2.3A 反向放电）。<b>自身没有供电的外接屏会因此保持黑屏</b>，这是本开关的预期效果。关闭后恢复自动断电保持逻辑，端口供电方向交回内核。</p>
  <div class="row first">
    <div class="rtxt">
      <span class="rt">始终作为受电方（不向外供电）</span>
      <span class="rd" id="sinkDesc">当前：读取中…</span>
    </div>
    <button class="sw" id="swSink" type="button" role="switch" aria-checked="false"><span class="knob"></span></button>
  </div>
  <div id="sinkState" class="hzstate">供电方向: 读取中…</div>
</div>
```

`class="sw"` / `class="knob"` 是原界面既有的开关样式，不要自造；`class="card dep"` 让它在总开关关闭时一起变灰。

**(b) 状态变量**（放在 `var en={on:1,busy:false,engines:-1};` 之后）：

```js
// power direction: on = the tablet must stay a sink forever
var sink={on:0,busy:false};
```

**(c) 绘制 + 点击**（放在 `function showClosed(){` 之前）：

```js
function paintSink(){
  var s=$('swSink');
  s.classList.toggle('on',sink.on===1);
  s.setAttribute('aria-checked',sink.on===1?'true':'false');
  var d;
  if(sink.busy)        d='正在切换…';
  else if(sink.on===1) d='已开启 · 平板只受电，不对外输出 5V';
  else                 d='已关闭 · 自动断电保持生效';
  $('sinkDesc').textContent='当前：'+d;
}

$('swSink').addEventListener('click',function(){
  if(closed||sink.busy)return;
  var want=sink.on?0:1;
  sink.busy=true; sink.on=want;      // optimistic paint, corrected by the reply
  this.disabled=true;
  paintSink();
  fetch('cgi-bin/sink',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:'force_sink='+want})
   .then(function(r){return r.json()})
   .then(function(res){
     if(res.ok){
       sink.on=res.force_sink;
       toast(res.msg||'已保存',5000);
     }else{
       sink.on=want?0:1;              // roll back
       toast('切换失败: '+(res.msg||'未知错误'),6000);
     }
     paintSink();
   })
   .catch(function(){sink.on=want?0:1;paintSink();toast('请求失败：服务可能已关闭',5000);showClosed()})
   .then(function(){
     sink.busy=false;
     var me=$('swSink'); me.disabled=closed;
     // the daemon re-reads the flag every 3s; sample the status until settled
     var n=0, t=setInterval(function(){fetchStatus();if(++n>=4)clearInterval(t)},1000);
   });
});
```

**(d) 状态同步**：在 `fetchStatus` 的回调里（其他 `if(typeof s.…` 判断附近）加：

```js
    // ---- power direction sync ----
    if(typeof s.force_sink==='number'&&!sink.busy){
      sink.on=s.force_sink;
      paintSink();
    }
    if(typeof s.otg_online==='number'){
      var o=s.otg_online, u=s.usb_online;
      var st='供电方向: '+(o===1?'<span class="badge bad">平板在向端口输出 5V</span>'
            :(o===0?'<span class="badge ok">未输出 5V（受电方）</span>':'<span class="badge">未知</span>'));
      st+='&nbsp;外屏供电: '+(u===1?'<span class="badge ok">已接入</span>'
            :(u===0?'<span class="badge bad">未接入</span>':'<span class="badge">未知</span>'));
      $('sinkState').innerHTML=st;
    }
```

注意 `!sink.busy` 这个条件：不加的话，点击后 2 秒内的一次 status 拉取会把乐观绘制的值改回旧值，开关看起来「自己弹回去」。

### 4.4 `customize.sh` 必改（漏了就是 403）

Magisk 解压不保留权限位，所有文件一律 0644，靠 `customize.sh` 里的 `set_perm` 恢复。原白名单：

```sh
  for f in status devices save recover hz wake enable autoshut.sh; do
```

改成：

```sh
  for f in status devices save recover hz wake enable sink autoshut.sh; do
```

**这是最容易漏的一步**：漏掉后模块装好、界面正常、开关能点，但一点就收到 HTTP 403/500，且日志里没有任何记录（CGI 根本没被执行）。

---

## 5. 五条硬约束（都是本机实测踩出来的）

### 1) 任何情况下不要在 partner 供电时写 `otg/online=1`

2026-12-03 13:31 实测：`usb/online=1`（屏正在给平板充电）时执行 `echo 1 > otg/online`，设备**立刻完全失联**——adbd 断、WiFi 断、ping 不通，约 90 秒后重启回来（`uptime` 从 197 秒重新计数），DP 链路全断。

这就是关闭开关时「只停止压制、不写 1」的原因：内核在无人压制后会自己把 Source 能力 arm 回来，1–2 秒内完成，不需要用户态推它。

### 2) 开关生效不要靠重启守护

`screenvid.sh` 重启 = DP 链路断开 = 外屏黑屏。所以配置必须由守护**自己轮询重读**（3 拍 = 约 3 秒）。同理，CGI 里绝对不能 `pkill screenvid`。

### 3) CGI 写配置后必须 `sync`

13:31 那次事故里，CGI 写入并回读校验都成功，但设备重启后 `FORCE_SINK` 键消失了——`mv` 之后数据还在页缓存。加 `sync` 后复测正常。

### 4) 不要用 `pkill -f` 重启守护

`pkill -f modules/tab_dp_watchdog/screenvid.sh` 会匹配到 `adb shell su -c "..."` 这条命令行本身，把整条 shell 杀掉，后续命令静默不执行（表现为「改了没生效」）。用：

```sh
kill $(pgrep -f "tab_dp_watchdog/screenvid" | head -1)
```

### 5) 开关打开时不要指望恢复画面

端口没 5V 就是没 5V：外屏自己没供电时它必然是黑的，这是开关的**预期行为**，不是故障。此时 `pclk` 可能仍非 0（编码器还在跑），不要拿它当「屏活着」的证据。

---

## 6. 验证（不需要改硬件）

### 6.1 直接用手写节点验证压制（最快）

```sh
# 读当前方向：usb=1 且 bat 为负 → 平板在放电
adb shell "su -c 'cat /sys/class/power_supply/usb/online /sys/class/power_supply/battery/current_now'"

# 开开关（直接改 config，等同于 CGI 的写入；注意必须带 sync）
adb shell "su -c 'grep -v \"^FORCE_SINK=\" /data/adb/tpdp/config > /data/adb/tpdp/config.tmp; echo FORCE_SINK=1 >> /data/adb/tpdp/config.tmp; sync; mv -f /data/adb/tpdp/config.tmp /data/adb/tpdp/config; sync; cat /data/adb/tpdp/config'"

# 3 秒后应看到 otg=0；bat 由负转正（屏在给平板充电）或接近 0
adb shell "su -c 'echo otg=$(cat /sys/class/power_supply/otg/online) usb=$(cat /sys/class/power_supply/usb/online) bat=$(cat /sys/class/power_supply/battery/current_now)'"
```

### 6.2 走 CGI（验证 Web 链路）

设备上起一个临时 httpd（不影响模块自带的那个端口）：

```sh
adb shell "su -c '/data/adb/magisk/busybox httpd -p 127.0.0.1:8899 -h /data/adb/modules/tab_dp_watchdog/web'"
adb shell "su -c '/data/adb/magisk/busybox wget -qO- --post-data \"force_sink=1\" http://127.0.0.1:8899/cgi-bin/sink'"
adb shell "su -c '/data/adb/magisk/busybox wget -qO- http://127.0.0.1:8899/cgi-bin/status'"
```

期望 `{"ok":true,"force_sink":1,...}`，以及 status 里出现 `"force_sink":1,"otg_online":0`。

### 6.3 日志断言

```sh
adb shell "su -c 'grep force_sink /data/adb/tpdp/log | tail -5'"
```

期望：

```
… web: force_sink -> 1 (otg=1 usb=1)
… [video] force_sink: ON - otg/online pinned to 0, the tablet will not feed the port (usb=1)
… web: force_sink -> 0
… [video] force_sink: OFF - the port is back under the kernel's own role control (usb=1)
```

`web:` 行来自 CGI，`[video]` 行来自守护——**两行都要有**。只有 `web:` 行说明守护没读到（`LOGDIR` 路径不一致 / 第 3.3 节没插进去 / sed 模式写错）。

### 6.4 内核重新 arm 的压制效果

```sh
# 连续采样 6 次，每次间隔 1 秒，otg 应全程为 0
for i in 1 2 3 4 5 6; do
  adb shell "su -c 'echo t=$(cut -d. -f1 /proc/uptime) otg=$(cat /sys/class/power_supply/otg/online)'"
  sleep 1
done
```

若出现 `otg=1` 的孤立采样，说明复压频率不够（主循环被别的动作拖慢了）；本机实测把「写前先读」加上后节拍稳定在 1 秒。

---

## 7. 排错表

| 现象 | 原因 | 处理 |
|---|---|---|
| 点开关收到 403/500，日志无记录 | `customize.sh` 白名单漏 `sink`，文件是 0644 | 补 §4.4 后重装，或临时 `chmod 755 web/cgi-bin/sink` |
| 日志只有 `web: force_sink -> 1`，没有 `[video] force_sink: ON` | 守护没重读 config | 检查 §3.3 是否插在 `while true; do` 之内；`sed` 模式是否为 `^FORCE_SINK=\([01]\)`；`LOGDIR` 是否一致 |
| 开关点了 3 秒没反应，之后自己弹回 | CGI 写失败（`mv` 跨设备/权限）或前端 `!sink.busy` 缺失 | 看 CGI 返回的 `ok`/`msg`；补 §4.3(d) 的 busy 判断 |
| 开关开着，但 `otg` 仍是 1 | `otgcut` 或别的守护在同拍写了 1；或主循环没跑到该分支（卡在 `soft_restore` 的 `sleep` 里） | 确认 §3.4 两处 guard 已加；`ps -A \| grep screenvid` 看进程是否还在 |
| 开关开着过一会儿模块整块失效（无日志、界面状态不动） | 恢复阶梯失败 5 次写了 `/data/adb/tpdp/video.disabled` 并 `exit 0` | 删掉该文件并重启；根因是 §3.4 没加 guard |
| 重启后开关变回关 | CGI 没 `sync`，或写到别处（有 `/data/adb/tpdp/config.bak` 之类） | 补 `sync`；确认写的是 `$LOGDIR/config` |

---

## 8. 回滚

```sh
# 关掉开关（推荐路径，端口交回内核）
adb shell "su -c '/data/adb/magisk/busybox wget -qO- --post-data \"force_sink=0\" http://127.0.0.1:8899/cgi-bin/sink'"

# 彻底移除该功能：删掉 config 里的键即可，守护会退回默认 0
adb shell "su -c 'sed -i \"/^FORCE_SINK=/d\" /data/adb/tpdp/config'"
```

参考实现里原脚本备份在同目录 `screenvid.sh.orig-1.11.1`，回滚整份脚本：

```sh
adb shell "su -c 'cd /data/adb/modules/tab_dp_watchdog && cp -f screenvid.sh.orig-1.11.1 screenvid.sh && chmod 755 screenvid.sh && kill \$(pgrep -f tab_dp_watchdog/screenvid | head -1)'"
```

---

## 9. 行为边界（写在界面上给用户看的）

- 开关打开期间**没有超时、不会自动恢复**，直到手动关闭。这是与「自动断电保持」最大的区别——后者在 180 秒无 partner 时会还一次 5V（防呆：拔线换 U 盘时端口得有电）。
- 开关打开期间，`SOURCE_RELEASE` / hold / 恢复阶梯全部跳过（参考实现里用 `rel_ok=1` 短路）。
- `hold.armed` 标记在开关打开期间保留不删，这样关掉开关后立刻回到「已 arm 的自动断电保持」，不需要等下一次 DP 枚举重新建立。
- 开关只管供电方向，**不动** DP 链路、唤醒闸门、刷新率上限。也就是说：开关开着 + 外屏有电，画面照常；开关开着 + 外屏没电，屏黑且平板不放电。
