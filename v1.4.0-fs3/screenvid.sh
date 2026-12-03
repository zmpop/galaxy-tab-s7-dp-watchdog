#!/system/bin/sh
# Tab S7 DP Link Watchdog - screen gated video output (screenvid)
#
# Started and supervised by service.sh, runs as root.
#
# PURPOSE
#   When the tablet screen turns off (power key, screen timeout, AOD) cut the
#   DP video signal to the external screen immediately. When the screen turns
#   back on, restore it and re-establish the link.
#
# MECHANISM
#   /sys/kernel/debug/drm_dp/hpd is the msm DP HPD simulation node:
#     echo 0 -> connector reports disconnected -> link torn down, no signal
#     echo 1 -> connector reports connected    -> link re-trained, signal back
#   (legacy /sys/class/drm/card0-DP-1/dpms is read-only on this kernel, so it
#    cannot be used; port_type replug is kept as a fallback but it also kills
#    the touchscreen USB path and takes much longer, so HPD is preferred.)
#
# STATE (all under /data/adb/tpdp)
#   video.state      "on" / "off"   - last applied intent (informational)
#   video_off        marker         - video is intentionally cut; service.sh
#                                     uses this to suppress DP fault recovery
#   video.disabled   marker         - cut kept failing, feature disabled for
#                                     this boot (video is left ON = safe)
#   hb.video         heartbeat      - mtime touched every ~10s
#   screen.ev        screen_toggled event feed (one line per toggle)

MODDIR=${0%/*}
LOGDIR=/data/adb/tpdp
LOG=$LOGDIR/log
mkdir -p "$LOGDIR"

# ---------- defaults (override via $LOGDIR/config) ----------
VIDEO_SWITCH=1
HPD_NODE=/sys/kernel/debug/drm_dp/hpd
DP_CONN=/sys/class/drm/card0-DP-1/status
DP_EN=/sys/class/drm/card0-DP-1/enabled
EXTCON_STATE=/sys/class/extcon/extcon0/state
PARTNER_DIR=/sys/class/typec/port0-partner
TYPEC_PORT=/sys/class/typec/port0
OTG_ONLINE=/sys/class/power_supply/otg/online
EXT_VBUS=/sys/class/power_supply/usb/online
POLL_TICKS_ON=15        # while video is ON:  full poll every 15 ticks (s)
POLL_TICKS_OFF=3        # while video is OFF: full poll every 3 ticks (s)
VIDEO_MAX_FAIL=5        # consecutive cut failures -> stop cutting (keep ON)
RESTORE_RETRY_TICKS=10  # retry interval for a failed restore (s)
# ---- "always a sink" switch (v1.4.0+fs) ----
# FORCE_SINK=1: the tablet must never act as a power Source. The daemon pins
# otg/online=0 on every tick with no timeout, so the port can never feed the
# external screen (or any USB device) from the battery. Only otg/online works
# here: max77705 rejects port_type=sink with "invalid typec_role" while a
# partner is attached, so port_type is not an option.
FORCE_SINK=0
FS_CFG_TICKS=3          # re-read FORCE_SINK from the config every N ticks (~3s)
# Writing hpd=1 on a port that has no external VBUS re-streams DP on an
# unsupplied sink - the documented kernel-panic path. With the switch on, a
# cold screen (no supply of its own) is the *normal* state, so this guard is
# what keeps "switch off" from turning into a crash. Set to 0 to restore the
# original v1.4.0 behaviour.
RESTORE_REQUIRE_VBUS=1
HB_TICKS=10             # heartbeat period (s)
STATE_FILE=$LOGDIR/video.state
MARKER=$LOGDIR/video_off
DISABLED=$LOGDIR/video.disabled
HB=$LOGDIR/hb.video
EVFILE=$LOGDIR/screen.ev
# ------------------------------------------------------------

[ -f "$LOGDIR/config" ] && . "$LOGDIR/config"
# the config is plain text written by the CGIs; never trust its values blindly
case "$FORCE_SINK" in 0|1) ;; *) FORCE_SINK=0 ;; esac
case "$RESTORE_REQUIRE_VBUS" in 0|1) ;; *) RESTORE_REQUIRE_VBUS=1 ;; esac
MODVER=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)
[ -n "$MODVER" ] || MODVER=unknown

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') [video] $*" >> "$LOG"
    [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 524288 ] && \
        tail -n 400 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
}

# debugfs is normally mounted by the platform, but do not depend on it
ensure_hpd() {
    [ -e "$HPD_NODE" ] && return 0
    mount -t debugfs none /sys/kernel/debug 2>/dev/null
    [ -e "$HPD_NODE" ] && return 0
    return 1
}

cable_present() {
    grep -q 'DP=1' "$EXTCON_STATE" 2>/dev/null
}

# Is the port being fed from outside? usb/online is the authoritative answer
# (it tracks VBUS on the CC/PD path, not the DP link).
ext_vbus_ok() {
    local u
    u=$(cat "$EXT_VBUS" 2>/dev/null)
    [ -z "$u" ] && return 0          # node missing: never block on it
    [ "$u" = "1" ] && return 0
    return 1
}

# Is a partner (the screen) physically attached? NOTE: extcon DP is NOT usable
# here: cutting the link via HPD makes extcon report DP=0 too, so it cannot
# distinguish "we cut it" from "nothing is plugged in". The Type-C partner
# directory is independent of the DP link state (CC/PD stay attached), so it
# is the authoritative answer.
link_present() {
    [ -d "$PARTNER_DIR" ] && return 0
    cable_present
}

partner_present() { [ -d "$PARTNER_DIR" ]; }

refresh_actual() {
    ACT_ST=$(cat "$DP_CONN" 2>/dev/null)
    ACT_EN=$(cat "$DP_EN" 2>/dev/null)
}

video_actual_off() { [ "$ACT_ST" = "disconnected" ] && [ "$ACT_EN" = "disabled" ]; }
video_actual_on()  { [ "$ACT_ST" = "connected" ] && [ "$ACT_EN" = "enabled" ]; }

# on | off | unknown  (authoritative, system_server query)
screen_want() {
    local w
    w=$(dumpsys power 2>/dev/null | sed -n 's/.*mWakefulness=\([A-Za-z]*\).*/\1/p' | head -n 1)
    case "$w" in
        Awake)         echo on ;;
        Asleep|Dozing) echo off ;;
        *)             echo unknown ;;
    esac
}

# ---- actions -------------------------------------------------------------

cut_video() {
    if ! ensure_hpd; then
        log "cut: HPD node unavailable, cannot cut"
        return 1
    fi
    local i=0
    while [ $i -lt 3 ]; do
        echo 0 > "$HPD_NODE" 2>/dev/null
        sleep 1
        refresh_actual
        if video_actual_off; then
            touch "$MARKER"
            echo off > "$STATE_FILE"
            log "video cut (HPD=0) ok, latency ~$((i + 1))s"
            return 0
        fi
        i=$((i + 1))
    done
    refresh_actual
    log "cut FAILED (status=$ACT_ST enabled=$ACT_EN)"
    return 1
}

restore_video() {
    if ! link_present; then
        rm -f "$MARKER"
        echo on > "$STATE_FILE"
        log "restore skipped: no partner/cable attached"
        return 2
    fi
    local i=0 ok=0 use_hpd=1
    if [ "$RESTORE_REQUIRE_VBUS" = "1" ] && ! ext_vbus_ok; then
        # No VBUS on the port: writing hpd=1 here is the RAMDUMP panic path, so
        # the HPD route stays off. But the sink may well be self-powered (its
        # own DC input) and only needs a port re-attach, so go straight to the
        # port_type fallback instead of returning and letting service.sh burn
        # two strikes (~5s) before doing the very same thing. Measured
        # 2026-12-03 18:21:45 wake -> 18:21:56 DP=1: 5s of that was pure
        # strike-counting idle time.
        use_hpd=0
        log "restore: no external VBUS - skipping hpd, going straight to port_type replug"
    fi
    if [ "$use_hpd" = "1" ] && ensure_hpd; then
        # Force a real 0->1 edge. If hpd is already high, writing 1 is a no-op:
        # the kernel sees no edge, never re-trains the link, and the connector
        # stays "disconnected" until the port is replugged. Measured on this
        # unit (17:56:01 startup): the plain hpd=1 path burned 6s and then fell
        # through to a port_type replug. A 0->1 edge recovers in ~2s.
        # After a normal screen-off the node is already 0 (cut_video wrote it),
        # so the extra second is only paid when hpd was left high.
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
    elif [ "$use_hpd" = "1" ]; then
        log "restore: HPD node unavailable, going straight to port_type fallback"
    fi

    if [ "$ok" = "0" ]; then
        # fallback: full virtual replug (kills USB touch briefly, ~6-15s)
        [ "$use_hpd" = "1" ] && log "restore: HPD path failed (status=$ACT_ST), fallback to port_type replug"
        # sink takes effect immediately (measured 0.0s disconnect), so there is
        # nothing to wait for before writing dual back. The 4.5s that follows is
        # the display's own DP re-training - open-loop measured on this unit, it
        # is not something the tablet side can shorten.
        echo sink > "$TYPEC_PORT/port_type" 2>/dev/null
        echo dual > "$TYPEC_PORT/port_type" 2>/dev/null
        i=0
        while [ $i -lt 40 ]; do
            refresh_actual
            if video_actual_on; then
                ok=1
                log "video restored via port_type replug (after $((i / 3))s)"
                break
            fi
            sleep 0.3
            i=$((i + 1))
        done
    fi

    echo on > "$STATE_FILE"
    if [ "$ok" = "1" ]; then
        rm -f "$MARKER"
        return 0
    fi
    # Failed: drop the marker so the DP watchdog can also try (independent
    # recovery engine) and so a stale marker can never suppress recovery.
    rm -f "$MARKER"
    log "restore FAILED (status=$ACT_ST enabled=$ACT_EN) - will retry"
    return 1
}

# ---- main ---------------------------------------------------------------

if [ "$VIDEO_SWITCH" != "1" ]; then
    log "screenvid: disabled by config (VIDEO_SWITCH=$VIDEO_SWITCH), exiting"
    exit 0
fi
if [ -f "$DISABLED" ]; then
    log "screenvid: feature was disabled earlier this boot ($(cat "$DISABLED" 2>/dev/null)) - not starting"
    exit 0
fi

# wait for the system to be usable (dumpsys power needs system_server)
i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 150 ]; do
    sleep 2
    i=$((i + 2))
done

# L0 - startup reconciliation. Never inherit a stale "cut" intent: read the
# real screen state and force the link to match it.
rm -f "$MARKER"
log "===== screenvid $MODVER started (poll on=${POLL_TICKS_ON}s off=${POLL_TICKS_OFF}s) ====="
ensure_hpd
refresh_actual
start_want=$(screen_want)
if [ "$start_want" = "off" ]; then
    if link_present; then
        video_actual_off || cut_video >/dev/null 2>&1
        touch "$MARKER"      # keep the DP watchdog suppressed across restarts
    else
        rm -f "$MARKER"
    fi
    echo off > "$STATE_FILE"
else
    if link_present && ! video_actual_on; then
        log "startup: link down while screen is $start_want, forcing restore"
        restore_video
    else
        echo on > "$STATE_FILE"
    fi
fi

# screen_toggled event feed (instant path); drained and re-read on death
# NOTE: truncation runs in a subshell - a redirection failure on a special
# builtin would otherwise terminate this daemon (mksh), i.e. a broken/unwritable
# event file must degrade to polling, never kill the gatekeeper.
[ -f "$EVFILE" ] || rm -rf "$EVFILE" 2>/dev/null
( : > "$EVFILE" ) 2>/dev/null
logcat -b events -s screen_toggled:I > "$EVFILE" 2>/dev/null &
EVPID=$!

last_want=""
last_ev_line=""
cut_fail=0
slow=0
slow_tick=0
tick=0
hb_tick=0
feed_fail=0
feed_retry=0
sink_notice=0
fs_tick=0

while true; do
    # ---- "always a sink" switch (v1.4.0+fs) --------------------------------
    # FORCE_SINK=1: never feed the port, never act as Source, no timeout and no
    # automatic release. otg/online is the only lever that actually removes the
    # tablet's 5V (max77705 rejects port_type=sink while a partner is attached),
    # and the kernel re-arms the 5V boost within ~1s, so it must be re-pinned
    # every tick - a one-shot write is useless.
    #
    # The value is re-read from the config here: the web CGI only persists it,
    # and restarting this daemon would tear the DP link down (black screen).
    fs_tick=$((fs_tick + 1))
    if [ "$fs_tick" -ge "$FS_CFG_TICKS" ]; then
        fs_tick=0
        _fs=$(sed -n 's/^FORCE_SINK=\([01]\).*/\1/p' "$LOGDIR/config" 2>/dev/null | tail -n 1)
        case "$_fs" in 0|1) FORCE_SINK=$_fs ;; esac
    fi
    if [ "$FORCE_SINK" = "1" ]; then
        if [ "$(cat "$OTG_ONLINE" 2>/dev/null)" != "0" ]; then
            # read before write: every write makes the charger driver
            # reconfigure synchronously and stretches the 1s tick to 3-7s
            echo 0 > "$OTG_ONLINE" 2>/dev/null
        fi
        if [ "$sink_notice" != "1" ]; then
            sink_notice=1
            log "force_sink: ON - otg/online pinned to 0, the tablet will not feed the port (usb=$(cat "$EXT_VBUS" 2>/dev/null))"
        fi
    elif [ "$sink_notice" = "1" ]; then
        sink_notice=0
        # Hand the port back by simply stopping the pin. Do NOT write
        # otg/online=1 here: measured 2026-12-03 13:31 on this platform,
        # writing 1 while a partner supplied VBUS killed adbd + WiFi and
        # rebooted the device. The kernel re-arms Source on its own.
        log "force_sink: OFF - the port is back under the kernel's own role control (usb=$(cat "$EXT_VBUS" 2>/dev/null))"
    fi


    # ---- supervise the main daemon (mutual watchdog) ----
    hb_tick=$((hb_tick + 1))
    if [ "$hb_tick" -ge "$HB_TICKS" ]; then
        hb_tick=0
        date +%s > "$HB"
        if [ -f "$LOGDIR/hb.main" ]; then
            mage=$(( $(date +%s) - $(stat -c %Y "$LOGDIR/hb.main" 2>/dev/null || echo 0) ))
            if [ "$mage" -gt 90 ]; then
                if ! pgrep -f 'modules/tab_dp_watchdog/service.sh' >/dev/null 2>&1; then
                    log "main daemon dead (heartbeat ${mage}s old) - restarting it"
                    nohup sh "$MODDIR/service.sh" >/dev/null 2>&1 &
                fi
            fi
        fi
    fi

    # ---- event feed health (bounded restart: never spin) ----
    if ! kill -0 "$EVPID" 2>/dev/null; then
        now=$(date +%s)
        if [ "$now" -ge "$feed_retry" ]; then
            feed_fail=$((feed_fail + 1))
            [ "$feed_fail" -le 3 ] && log "screen event feed died (try $feed_fail) - poll fallback active"
            [ "$feed_fail" = "4" ] && log "event feed unavailable - polling only from now on"
            [ -f "$EVFILE" ] || rm -rf "$EVFILE" 2>/dev/null
            ( : > "$EVFILE" ) 2>/dev/null
            logcat -b events -s screen_toggled:I > "$EVFILE" 2>/dev/null &
            EVPID=$!
            last_want=""
            last_ev_line=""
            feed_retry=$((now + 15))
        fi
    else
        feed_fail=0
    fi

    # ---- decide desired state (event first, poll as safety net) ----
    # The last line of the feed is only treated as an EVENT when it differs
    # from the last line we already consumed. Otherwise a frozen/stalled feed
    # would replay the same line after every poll-driven state change and
    # immediately undo it.
    want=""
    src=""
    ev_line=$(tail -n 1 "$EVFILE" 2>/dev/null)
    if [ -n "$ev_line" ] && [ "$ev_line" != "$last_ev_line" ]; then
        last_ev_line="$ev_line"
        case "$ev_line" in
            *screen_toggled:*1) want=on ;;
            *screen_toggled:*0) want=off ;;
        esac
        [ -n "$want" ] && src=event
    fi

    tick=$((tick + 1))
    limit=$POLL_TICKS_ON
    [ "$last_want" = "off" ] && limit=$POLL_TICKS_OFF
    if [ -z "$want" ] || [ "$tick" -ge "$limit" ]; then
        tick=0
        p=$(screen_want)
        if [ "$p" != "unknown" ]; then
            if [ "$src" != "event" ]; then
                want=$p
                src=poll
            elif [ "$p" != "$want" ]; then
                log "event says $want but power says $p - trusting power"
                want=$p
                src=poll-fix
            fi
        fi
    fi

    # ---- act on transition, or periodically reconcile drift ----
    if [ -n "$want" ] && { [ "$want" != "$last_want" ] || [ "$src" = "poll" ] || [ "$src" = "poll-fix" ]; }; then
        refresh_actual
        if [ "$want" = "off" ]; then
            if video_actual_off; then
                [ -f "$MARKER" ] || { touch "$MARKER"; echo off > "$STATE_FILE"; }
            elif ! link_present; then
                # nothing attached: nothing to cut, and no marker to suppress
                echo off > "$STATE_FILE"
                rm -f "$MARKER"
            else
                if cut_video; then
                    cut_fail=0
                else
                    cut_fail=$((cut_fail + 1))
                    log "cut failure $cut_fail/$VIDEO_MAX_FAIL"
                    if [ "$cut_fail" -ge "$VIDEO_MAX_FAIL" ]; then
                        echo "cut failed $cut_fail times in a row" > "$DISABLED"
                        log "!! video switching DISABLED for this boot - video left ON by design"
                        rm -f "$MARKER"
                        exit 0
                    fi
                fi
            fi
        else
            if video_actual_on; then
                # already up (or restored by the DP watchdog): drop any marker
                [ -f "$MARKER" ] && log "video already up - clearing cut marker"
                rm -f "$MARKER"
                echo on > "$STATE_FILE"
                slow=0
            elif ! link_present; then
                rm -f "$MARKER"
                echo on > "$STATE_FILE"
                slow=0
            else
                # FORCE_SINK deliberately does NOT gate this path.
                # restore_video() already refuses to write hpd=1 without
                # external VBUS (RESTORE_REQUIRE_VBUS), which is the panic path,
                # so the switch is safe here. Gating it only pushed every wake
                # through service.sh's port_type replug: measured 2026-12-03
                # 17:57:01 wake -> 17:57:09 DP=1, 8s of black screen.
                log "screen on but video down (status=$ACT_ST src=$src) - restoring"
                restore_video
                case "$?" in
                    0) slow=0 ;;
                    2) slow=0 ;;                 # nothing to do: no partner / no VBUS
                    *) slow=1; slow_tick=0 ;;
                esac
            fi
        fi
        last_want=$want
    fi

    # ---- link sanity: DRM must not report a phantom display ----
    # (protects against a HPD override masking a real unplug)
    if [ "$src" = "poll" ] || [ -z "$src" ]; then
        refresh_actual
        if ! partner_present && [ "$ACT_ST" = "connected" ]; then
            [ -e "$HPD_NODE" ] && echo 0 > "$HPD_NODE" 2>/dev/null
            log "sanity: no partner attached but connector reported connected -> HPD low"
        fi
    fi

    # ---- slow retry loop for a stuck restore ----
    if [ "$slow" = "1" ] && [ "$want" = "on" ]; then
        slow_tick=$((slow_tick + 1))
        if [ "$slow_tick" -ge "$RESTORE_RETRY_TICKS" ]; then
            slow_tick=0
            refresh_actual
            if video_actual_on; then
                slow=0
                rm -f "$MARKER"
            else
                log "restore retry (still down, status=$ACT_ST)"
                restore_video && slow=0
            fi
        fi
    fi

    sleep 1
done
