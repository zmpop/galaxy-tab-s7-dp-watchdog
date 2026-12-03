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
# v1.11.0 - THE CUT LEVER WAS THERE ALL ALONG (regression fix 2026-11-27)
#   Report on hardware: with the screen off the external panel kept showing the
#   picture. Reason: v1.7.0 deleted the only working cut lever after one bad
#   measurement ("echo 0 > hpd is a no-op"), so cut_video() has been pure
#   bookkeeping since - it logged "no usable cut lever" and did nothing while
#   the encoder kept streaming. Measured 2026-11-27 19:05-19:07 on the device,
#   screen off (mWakefulness=Dozing/Asleep), no module intervention:
#     status=connected enabled=enabled pclock=268500KHz  ...for minutes.
#   Re-measured 19:14-19:16 on a live 2560x1600@60 stream, external VBUS on:
#     echo 0 > drm_dp/hpd  -> within 1s status=disconnected enabled=disabled
#                             state=0x0 pclock=0 (picture gone). ~5s later the
#                             kernel re-asserts hotplug (status=connected) but
#                             enabled stays disabled and pclock stays 0, so the
#                             sink stays black. Repeatable 5/5.
#     echo 1 > drm_dp/hpd  -> WHEN HPD IS ALREADY 1 this is a no-op, and that is
#                             the trap v1.7.0 fell into: it poked 1 at a link
#                             whose HPD was already high, saw nothing happen,
#                             and concluded the node was inert. Immediately
#                             after a 1->0 cut the very same write re-enables
#                             the encoder in ~1s (measured 19:26: pclk 537260
#                             -> 0 -> 268500). A lever only moves on an edge.
#     port_type sink->dual -> within 1s status=connected enabled=enabled
#                             state=0xa5 pclock=268500 (picture back). Dead
#                             link only: here it is the fallback, because it
#                             costs a USB drop.
#   Correct division of labour:
#     cut     = hpd 1->0 (safe: pulling HPD DOWN never re-streams, so - unlike
#                         a raise - it needs no VBUS guard)
#     restore = hpd 0->1 first (instant, no USB drop), then port_type replug
#               when HPD is already high and the link is down for some other
#               reason - a same-value write can never move anything.
#   cut_video() now really writes the lever, re-pins hpd=0 every CUT_REPIN
#   seconds while the cut is meant to hold (the kernel re-asserts hotplug on
#   its own and a half-asserted link is what later confuses PD re-negotiation),
#   and judges success by enabled+pclock rather than status.
#
# MECHANISM  (v1.7.0 - rewritten after measuring every lever on the device)
#   The display stack is the ONLY thing that really cuts or re-establishes the
#   DP stream. Measured on SM-T970 / T970ZCS7DXH1:
#     screen off  -> status=disconnected enabled=disabled dp_debug state=0x0 pclock=0
#     screen on   -> status=connected    enabled=enabled    state=0xa5 pclock=268500
#   /sys/kernel/debug/drm_dp/hpd - v1.7.0 measured this as a no-op and stopped
#   writing it. THAT MEASUREMENT WAS WRONG; the line is kept only to explain
#   the regression that v1.11.0 fixes (hpd=0 cuts a live stream in <1s):
#     echo 0 > hpd  -> rc=0, no state change, no kernel log  (NO-OP *WRONG*)
#     echo 1 > hpd  -> dp_usbpd_simulate_connect, but only re-configures an
#                      already-connected link; it does not enable the encoder
#   /sys/class/drm/card0-DP-1/dpms is read-only (open fails: Permission denied).
#   port_type sink->dual is kept as the one lever that forces a real virtual
#   replug (it does kill the touchscreen USB path for a few seconds).
#
# v1.8.0 - AND THE SCREEN HAS TO ACTUALLY LOSE POWER
#   v1.7.0 stopped poking the link but left the tablet free to feed the screen
#   from its own battery: on the VBUS-loss edge the port flips to Attached.SRC
#   (measured: otg=1, role=[source], battery -1625mA) and the screen stays
#   powered, so it never goes dark. `port_type` is the ONLY lever that really
#   removes that: echo sink -> usb/online 1->0, dp disconnected, pclock 0.
#   (hpd writes are inert in both directions; otg/online is re-enabled by the
#   kernel within a second; the read-back of port_type keeps lying "[dual]",
#   so success can only be judged by the effect.) Hence the sink gate below:
#   pin sink while VBUS is absent, release the instant it returns.
#
# v1.7.0 - WHY THE OLD GUARD BROKE THE PICTURE (regression report 2026-11-26)
#   v1.6.0 (a) poked hpd=0 on the VBUS edge and every 3s afterwards, and
#   (b) called restore_video() the instant VBUS came back - and restore_video
#   writes hpd=1 as its first action. That poke landed inside the PD
#   re-negotiation window, left the sink half-arbitrated (status=enabled,
#   pclock=0, screen black) and, because the old success test only looked at
#   status/enabled, the daemon believed it had restored and stopped trying.
#   The patch that verified clean on 4 consecutive pulls (tabpdmon 18:10) did
#   the opposite: it wrote NOTHING and merely refused to restore while VBUS was
#   absent. v1.7.0 goes back to that: suppress only, let the kernel own the
#   link, and judge success by dp_debug pclock instead of status/enabled.
#
# STATE (all under /data/adb/tpdp)
#   video.state      "on" / "off"   - last applied intent (informational)
#   video_off        marker         - video is intentionally cut; service.sh
#                                     uses this to suppress DP fault recovery
#   video.disabled   marker         - cut kept failing, feature disabled for
#                                     this boot (video is left ON = safe)
#   hb.video         heartbeat      - mtime touched every ~10s
#   screen.ev        screen_toggled event feed (one line per toggle)
#
# v1.6.0 - EXTERNAL VBUS GUARD (kernel panic fix)
#   Pulling the external screen's PD supply makes the tablet flip to Source and
#   feed the screen from its own battery (power_role=source, otg/online=1,
#   ~1.9A draw, Vbat 3.90 -> 3.73V). If HPD is forced high in that state the DP
#   link re-streams 2560x1600@60 on a port with no external supply; when the PD
#   is plugged back in, VDM re-negotiation aborts a still-ENABLED stream:
#     DP_STATE_ABORTED state(0x15f) -> sde_kms_wait_for_commit_done -110 x2
#     -> MM NoC fatal -> TZBSP_ERR_FATAL_NOC_ERROR -> SError(NMI) -> panic
#   (observed 2026-11-26 17:36, repeated 4x in the RAMDUMP eRR.p signature).
#   This daemon therefore (a) actively holds HPD low the moment external VBUS
#   disappears, and (b) refuses every restore while it is absent. The link
#   comes back by itself once the PD supply is reconnected (<=3s).
#   Set VBUS_GUARD=0 in $LOGDIR/config to disable (NOT recommended: the tablet
#   may then power the screen itself and hit the panic path again).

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
POLL_TICKS_ON=15        # while video is ON:  full poll every 15 ticks (s)
POLL_TICKS_OFF=3        # while video is OFF: full poll every 3 ticks (s)
VIDEO_MAX_FAIL=5        # consecutive cut failures -> stop cutting (keep ON)
RESTORE_MAX_FAIL=5      # v1.11.1: consecutive restore failures with the screen
                        # ON -> stop cutting for this boot (a dark external sink
                        # is a dark DEVICE on a tablet without an internal panel)
RESTORE_RETRY_TICKS=10  # retry interval for a failed restore (s)
CUT_REPIN=15            # v1.11.0: while the cut holds, re-write hpd=0 every N s
CUT_LEVER=1             # v1.11.0: 1 = really cut via hpd=0 (0 = observe only)
HB_TICKS=10             # heartbeat period (s)
STATE_FILE=$LOGDIR/video.state
MARKER=$LOGDIR/video_off
DISABLED=$LOGDIR/video.disabled
HB=$LOGDIR/hb.video
EVFILE=$LOGDIR/screen.ev
# ---- external VBUS guard ----
VBUS_GUARD=1            # 1 = never touch the DP link while external VBUS is absent
EXT_VBUS=/sys/class/power_supply/usb/online
OTG_ONLINE=/sys/class/power_supply/otg/online
POWER_ROLE=$TYPEC_PORT/power_role
BAT_CUR=/sys/class/power_supply/battery/current_now
DP_DEBUG=/sys/kernel/debug/drm_dp/dp_debug
PD_SETTLE=4             # seconds to let the PD contract settle after VBUS returns
PD_REPAIR=1             # 1 = health-check (and repair) once PD has settled
# ---- source hold (v1.11.2-local3) ----
# On this device the sink cannot run without its own supply (measured: with the
# supply pulled the panel stays dark no matter what the encoder does). So
# usb/online=0 with the screen on means the sink is dark AND the tablet is
# feeding it for nothing - and that feeding is exactly what latches the sink's
# PD into Rd, so it never asserts Rp when its own supply comes back.
SOURCE_RELEASE=1        # 1 = hold otg/online=0 while the screen is on and VBUS is absent
HOLD_REASSERT=2         # re-pin the hold every N seconds (the kernel re-arms Source)
HOLD_MAX=180            # seconds a hold survives with no partner before we call it a pulled cable
FORCE_SINK=0            # web switch: 1 = the tablet must never be a Source (pin otg/online=0 forever)
PD_SETTLE_FAST=2        # settle used when a hold is released (the sink was cold)
HOLD_ARMED=$LOGDIR/hold.armed   # remembers "this port carries a real DP sink"
# ---- sink gate (v1.8.0) ----
# When the screen's own PD supply disappears the DRP flips to Attached.SRC and
# the tablet starts feeding the screen ~1.6-1.9A from its battery. Measured on
# this device: `port_type` is the ONLY lever that actually kills that output
# (hpd writes are inert, otg/online is re-enabled by the kernel). Pinning the
# port to sink-only removes the Rp/Source capability, so VBUS cannot come up
# and the screen is genuinely depowered - which is the state the passing
# pull-test runs ended in.
SINK_GATE=0             # 1 = pin port_type=sink while external VBUS is absent.
# DEFAULT OFF (v1.8.1): measured on SM-T970 - pinning sink does NOT stop the
# 5V output (the kernel re-arms Source and keeps feeding 1.3-1.5A for ~48s,
# vs ~25s in stock behaviour), it only tears the DP link down repeatedly.
# The screen therefore stays powered either way; the flag is kept for
# experiments only. What actually keeps the screen dark is that the DP
# link is never re-streamed while VBUS is absent (the v1.7.0 behaviour).
GATE_MARKER=$LOGDIR/sink_gate          # service.sh/action.sh honour this
GATE_TS=$LOGDIR/sink_gate.ts
GATE_RELEASE=$LOGDIR/sink_gate.release
GATE_STRIKES=2          # consecutive "no VBUS" polls before engaging
GATE_REASSERT=6         # re-pin every N seconds while it stays absent
GATE_GRACE=10           # do not re-engage for N seconds after a release
VBUS_OK_STRIKES=3       # consecutive usb/online=1 samples before power counts as back
# ------------------------------------------------------------

[ -f "$LOGDIR/config" ] && . "$LOGDIR/config"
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

# ---- v1.6.0: external VBUS guard ---------------------------------------
# usb/online = 1  -> real external power is on the port (charger / screen PD)
# usb/online = 0  -> nothing feeds VBUS; the tablet is Source and powers the
#                    screen from its own battery -> re-streaming DP is fatal
# node missing    -> cannot judge (installer/uninstaller context): never block
ext_vbus_ok() {
    [ "$VBUS_GUARD" = "1" ] || return 0
    local u
    u=$(cat "$EXT_VBUS" 2>/dev/null)
    [ -z "$u" ] && return 0
    [ "$u" = "1" ] && return 0
    return 1
}

# one-line evidence for the log / reports
vbus_evidence() {
    echo "usb/online=$(cat "$EXT_VBUS" 2>/dev/null) otg=$(cat "$OTG_ONLINE" 2>/dev/null) role=$(cat "$POWER_ROLE" 2>/dev/null) port=$(cat "$TYPEC_PORT/port_type" 2>/dev/null) ma=$(cat "$BAT_CUR" 2>/dev/null)"
}

# ---- v1.8.0: sink gate -------------------------------------------------
# pin_sink(): remove the port's Source capability. Measured effect on SM-T970:
#   usb/online 1 -> 0, DP connector disconnected, pclock 0  (screen loses 5V)
# The sysfs read-back of port_type stays "[dual] source sink" even on success,
# so the write result cannot be verified by reading it back - only by the
# effect. Never claim success from the return code alone.
pin_sink() {
    [ "$SINK_GATE" = "1" ] || return 1
    echo sink > "$TYPEC_PORT/port_type" 2>/dev/null || return 1
    return 0
}

gate_is_on() { [ -f "$GATE_MARKER" ]; }

gate_engage() {
    [ "$SINK_GATE" = "1" ] || return 1        # disabled: never even mark it
    gate_is_on && return 0
    printf 'sink\n' > "$GATE_MARKER" 2>/dev/null
    date +%s > "$GATE_TS" 2>/dev/null
    pin_sink
    return 0
}

gate_release() {
    local reason="$1"
    gate_is_on || { echo dual > "$TYPEC_PORT/port_type" 2>/dev/null; return 0; }
    rm -f "$GATE_MARKER" "$GATE_TS" 2>/dev/null
    echo dual > "$TYPEC_PORT/port_type" 2>/dev/null
    date +%s > "$GATE_RELEASE" 2>/dev/null
    gate_grace_until=$(( $(date +%s) + GATE_GRACE ))
    log "sink gate: released ($reason) -> port_type=dual, ${GATE_GRACE}s grace before it may re-engage"
    return 0
}

gate_in_grace() {
    local now t
    now=$(date +%s)
    [ "$now" -lt "${gate_grace_until:-0}" ] && return 0
    t=$(cat "$GATE_RELEASE" 2>/dev/null)
    case "$t" in ''|*[!0-9]*) return 1 ;; esac
    [ $(( now - t )) -lt "$GATE_GRACE" ] && return 0
    return 1
}


refresh_actual() {
    ACT_ST=$(cat "$DP_CONN" 2>/dev/null)
    ACT_EN=$(cat "$DP_EN" 2>/dev/null)
}

# Is the controller actually driving pixels? status/enabled both lie after a
# botched HPD poke: they report connected/enabled while dp_debug shows
# resolution=0x0@0Hz pclock=0KHz and the sink is black. pclock is the truth.
dp_pclk() {
    grep -m1 'pclock=' "$DP_DEBUG" 2>/dev/null | sed 's/.*pclock=//; s/KHz.*//'
}

video_real_streaming() {
    local pclk
    [ -e "$DP_DEBUG" ] || return 0          # node absent: cannot judge, trust status
    pclk=$(dp_pclk)
    case "$pclk" in ''|*[!0-9]*) return 0 ;; esac
    [ "$pclk" -gt 0 ]
}

video_actual_off() {
    [ "$ACT_ST" = "disconnected" ] && [ "$ACT_EN" = "disabled" ]
}
video_actual_on() {
    [ "$ACT_ST" = "connected" ] && [ "$ACT_EN" = "enabled" ] && video_real_streaming
}

# v1.11.0: what matters is "the sink is dark", not whether the connector still
# reports itself connected. After hpd=0 the kernel re-asserts hotplug within
# ~5s (status flips back to connected) while the encoder stays disabled and
# pclock stays 0 - the screen is black either way. Judging on status alone
# would make every cut look like a failure and re-poke the lever forever.
video_cut_ok() {
    refresh_actual
    [ "$ACT_EN" = "disabled" ] || return 1
    local p
    p=$(dp_pclk)
    case "$p" in ''|*[!0-9]*) return 0 ;; esac    # node unreadable: trust enabled
    [ "$p" -eq 0 ]
}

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

# v1.11.1: cached screen state for the 1s control path. `dumpsys power` is a
# binder round trip into system_server - calling it on every tick would be a
# fork+binder storm, and the answer cannot change faster than 3s in any way
# that matters here. Sets SCREEN_ST (never echo it: a command substitution
# would run in a subshell and lose the cache).
SCREEN_ST=unknown
scr_cache_ts=0
screen_state() {
    local now
    now=$(date +%s)
    if [ $(( now - scr_cache_ts )) -ge 3 ]; then
        SCREEN_ST=$(screen_want)
        scr_cache_ts=$now
    fi
}

# ---- actions -------------------------------------------------------------

cut_video() {
    # v1.11.0: actually cut. `echo 0 > drm_dp/hpd` tears the stream down within
    # a second (status=disconnected enabled=disabled state=0x0 pclock=0) on a
    # live 2560x1600@60 link - measured 2026-11-27, repeatable. v1.7.0 had
    # declared this lever a no-op and left the encoder streaming, which is why
    # the external panel kept showing the picture while the tablet was asleep.
    # hpd=0 also does not need the VBUS guard: pulling HPD DOWN can never
    # re-stream DP, only hpd=1 can.
    local i=0

    if video_cut_ok; then
        touch "$MARKER"
        echo off > "$STATE_FILE"
        log "video cut confirmed (encoder already off, status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk))"
        return 0
    fi

    if [ "$CUT_LEVER" != "1" ]; then
        touch "$MARKER"
        echo off > "$STATE_FILE"
        log "video cut: lever disabled by config (CUT_LEVER=$CUT_LEVER) - observing only (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk))"
        return 0
    fi

    if ! ensure_hpd; then
        log "video cut FAILED: $HPD_NODE unavailable (debugfs not mounted?) - screen stays lit"
        return 1
    fi

    log "cut: hpd=0 (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk))"
    while [ $i -lt 3 ]; do
        echo 0 > "$HPD_NODE" 2>/dev/null
        sleep 1
        if video_cut_ok; then
            touch "$MARKER"
            echo off > "$STATE_FILE"
            log "video cut confirmed via hpd=0 (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk))"
            return 0
        fi
        i=$((i + 1))
        log "cut: still streaming after hpd=0 (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - retry $i/3"
    done

    # Never claim success on a cut that did not happen: the caller counts
    # failures and disables the feature (leaving video ON) after VIDEO_MAX_FAIL,
    # which is the safe failure mode. No marker here - the link is still live.
    refresh_actual
    log "cut FAILED after 3 hpd=0 writes (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk))"
    return 1
}

# v1.11.1: the "screen is ON but the sink is dark and there is no external
# VBUS" path used to be a deliberate no-op, and that is what left this tablet
# blind on 2026-12-02:
#   00:15:57 external VBUS gone  -> vbus_cut, MARKER touched, "holding the link
#                                   down"; otgcut started holding otg/online=0
#                                   at 5 Hz, so the sink lost its 5V supply
#   00:42:16 the user woke the tablet (this device has NO internal panel - the
#           external sink is the only screen), restore left the picture off and
#           went back to sleep; the log shows no restore line at all
#   00:53 the tablet had to be rebooted to get a picture back
# On a normal tablet a dark external sink still leaves a usable device. Here it
# does not, so "hands off until PD returns" is not an acceptable answer.
# What is still NOT allowed: echo 1 > hpd. That is the 17:36 panic write
# (re-stream with no external supply). Everything else that has ever moved this
# link is allowed, cheapest first:
#   1. hand the port back to dual (Source capability returns, so a sink that
#      lives off the tablet's own 5V can boot again) + wait for the kernel to
#      re-assert HPD by itself
#   2. port_type sink->dual virtual replug - measured to bring the picture back
#      in ~1s, and what the four verified PD pull tests ended on
soft_next=0
soft_restore() {
    local i=0 now
    now=$(date +%s)
    [ "$now" -lt "${soft_next:-0}" ] && return 1     # rate limit: 10s between tries
    soft_next=$(( now + 10 ))

    echo dual > "$TYPEC_PORT/port_type" 2>/dev/null
    log "soft restore: screen ON, sink dark, no external VBUS ($(vbus_evidence)) - port left dual, NO hpd write; waiting for the sink to power itself"
    while [ $i -lt 4 ]; do
        sleep 1
        refresh_actual
        if video_actual_on; then
            log "soft restore: link came back on its own (pclk=$(dp_pclk))"
            return 0
        fi
        i=$((i + 1))
    done

    log "soft restore: still dark (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - port_type virtual replug"
    echo sink > "$TYPEC_PORT/port_type" 2>/dev/null
    sleep 2
    echo dual > "$TYPEC_PORT/port_type" 2>/dev/null
    i=0
    while [ $i -lt 6 ]; do
        sleep 1
        refresh_actual
        if video_actual_on; then
            log "soft restore: video back via port_type replug (pclk=$(dp_pclk))"
            return 0
        fi
        i=$((i + 1))
    done
    log "soft restore FAILED (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - will retry"
    return 1
}

# v1.9.2: the entry check in restore_video() is not enough.
# The repair ladder takes up to ~25s (replug 2s + 12 polls + 4 polls + bounce).
# Measured 2026-11-26 20:48: the PD was pulled 1s after restore started, otgcut
# logged "external VBUS gone", and screenvid still walked on into hpd=1 - i.e.
# straight into the 17:36 panic path. Every stage must re-check before writing.
vbus_lost_mid_restore() {
    ext_vbus_ok && return 1
    log "restore ABORTED at $1: external VBUS disappeared mid-repair ($(vbus_evidence)) - holding the link down instead of forcing HPD"
    vbus_notice=1
    vbus_wait=1
    echo off > "$STATE_FILE"
    touch "$MARKER"
    return 0
}

restore_video() {
    if ! link_present; then
        rm -f "$MARKER"
        echo on > "$STATE_FILE"
        log "restore skipped: no partner/cable attached"
        return 2
    fi

    # ---- VBUS guard: the one rule that actually held up on hardware --------
    # Refuse to touch the link while external VBUS is absent. This is literally
    # the patch that survived 4 consecutive PD pulls (tabpdmon 18:10): a gate,
    # not a poke. Writing hpd=0 here (v1.6.0) changed nothing on this kernel and
    # the follow-up hpd=1 on VBUS return is what killed the picture.
    if ! ext_vbus_ok; then
        echo off > "$STATE_FILE"
        touch "$MARKER"
        if [ "$vbus_notice" != "1" ]; then
            log "restore SUPPRESSED: no external VBUS ($(vbus_evidence)) - refusing to touch the link (17:36 panic path), waiting for PD"
            vbus_notice=1
        fi
        vbus_wait=1
        return 0
    fi
    vbus_notice=0
    vbus_wait=0

    refresh_actual
    if video_actual_on; then
        # already streaming: no action, and definitely no poke (the poke is what
        # leaves status=enabled with pclock=0 and a black screen)
        echo on > "$STATE_FILE"
        rm -f "$MARKER"
        return 0
    fi

    local i=0 ok=0
    # ---- step 0: HPD 0->1 - the resume edge, and it is instant --------------
    # v1.11.0 measured: after a 1->0 cut, writing 1 puts the picture back in
    # ~1s (status=connected enabled=enabled pclock=268500) - no replug, no USB
    # drop. Writing 1 while HPD is already 1 is a no-op, which is exactly what
    # v1.7.0 read as "hpd is inert"; that is why the ladder falls through to
    # the replug below when this does nothing. We are past the VBUS gate above,
    # so the 17:36 panic path is fenced off.
    vbus_lost_mid_restore "step0/hpd" && return 0
    if ensure_hpd; then
        log "restore: hpd=1 (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk))"
        echo 1 > "$HPD_NODE" 2>/dev/null
        i=0
        while [ $i -lt 3 ]; do
            sleep 1
            refresh_actual
            if video_actual_on; then
                ok=1
                log "video restored via hpd=1 (pclk=$(dp_pclk))"
                break
            fi
            i=$((i + 1))
        done
    fi

    # ---- step 1: virtual replug - re-enumerates a link that is really down ---
    if [ "$ok" = "0" ]; then
        vbus_lost_mid_restore "step1/replug" && return 0
        log "restore: hpd=1 did not re-enable the encoder (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - port_type virtual replug"
        echo sink > "$TYPEC_PORT/port_type" 2>/dev/null
        sleep 2
        echo dual > "$TYPEC_PORT/port_type" 2>/dev/null
        i=0
        while [ $i -lt 12 ]; do
            vbus_lost_mid_restore "step1/poll" && return 0
            refresh_actual
            if video_actual_on; then
                ok=1
                log "video restored via port_type replug (pclk=$(dp_pclk))"
                break
            fi
            sleep 1
            i=$((i + 1))
        done
    fi

    # ---- step 2: hpd=1 again after the replug (the 0->1 edge may be needed) --
    if [ "$ok" = "0" ] && ensure_hpd; then
        vbus_lost_mid_restore "step2/hpd" && return 0
        log "restore: replug ineffective, re-asserting hpd=1"
        echo 1 > "$HPD_NODE" 2>/dev/null
        i=0
        while [ $i -lt 4 ]; do
            sleep 1
            refresh_actual
            if video_actual_on; then
                ok=1
                log "video restored via hpd=1 after replug (pclk=$(dp_pclk))"
                break
            fi
            i=$((i + 1))
        done
    fi

    # ---- step 3: screen bounce - display-stack re-enable, the proven repair -
    [ "$ok" = "0" ] && { vbus_lost_mid_restore "step3/bounce" && return 0; }
    if [ "$ok" = "0" ] && [ "$PD_REPAIR" = "1" ]; then
        log "restore: link enabled but no pixels (pclk=0) - bouncing the screen for a clean encoder re-enable"
        input keyevent 26 2>/dev/null
        sleep 2
        input keyevent 26 2>/dev/null
        i=0
        while [ $i -lt 6 ]; do
            vbus_lost_mid_restore "step3/poll" && return 0
            sleep 1
            refresh_actual
            if video_actual_on; then
                ok=1
                log "video restored via screen bounce (pclk=$(dp_pclk))"
                break
            fi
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
    log "restore FAILED (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - will retry"
    return 1
}

# ---- v1.11.2-local: force a real DP re-train after the sink lost power -----
# pclk is the ENCODER's pixel clock, not proof that the sink is listening.
# Measured on this unit (SM-T970, 2026-12-03): with the screen's own PD supply
# pulled, the tablet stayed Source and kept feeding the sink 1.4-3.0A; the sink
# reset, then came back on the tablet's 5V and the link re-streamed by itself
# (pclk 0 -> 537260, no action from us). When the sink's own supply was plugged
# back in, the sink reset a second time (power-path switch) but the encoder kept
# running - status=connected enabled=enabled pclk=537260 - so the main loop took
# the "PD settled, link healthy - nothing to do" branch and never retrained.
# Result: a black panel with a perfectly healthy-looking encoder.
#
# The only lever that re-runs AUX / EDID / link training while the cable stays
# attached is the HPD 1->0->1 edge (verified in dmesg: host_init -> aux_init ->
# secdp_EDID -> link_train #1/#2 -> display_enable). port_type cannot do it here
# because max77705 rejects "sink" with "invalid typec_role" while a partner is
# attached. So: one forced edge after every VBUS-loss episode, before judging.
force_retrain() {
    local attempt=0
    ensure_hpd || return 1
    ext_vbus_ok || return 1
    refresh_actual
    while [ "$attempt" -lt 2 ]; do
        ext_vbus_ok || return 1
        log "retrain: forced HPD 1->0 (attempt $((attempt + 1))/2, pclk=$(dp_pclk) status=$ACT_ST enabled=$ACT_EN) - pclk alone cannot prove the sink is alive"
        echo 0 > "$HPD_NODE" 2>/dev/null
        sleep 1
        if ! ext_vbus_ok; then
            log "retrain ABORTED before hpd=1: external VBUS gone ($(vbus_evidence)) - keeping the link down (panic path)"
            touch "$MARKER"
            echo off > "$STATE_FILE"
            vbus_notice=1
            vbus_wait=1
            return 2
        fi
        echo 1 > "$HPD_NODE" 2>/dev/null
        sleep 3
        refresh_actual
        if video_actual_on; then
            log "retrain: link back after forced HPD edge (pclk=$(dp_pclk))"
            return 0
        fi
        log "retrain: still dark after HPD edge (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk))"
        attempt=$((attempt + 1))
        [ "$attempt" -lt 2 ] && sleep 2
    done
    return 1
}

# v1.11.2-local3 - hold the port depowered instead of cycling it.
#
# v1.11.2-local2 cut the tablet's 5V for up to 6s and restored it on failure,
# with a 20s cooldown. Measured 13:02-13:03: the sink only asserted Rp 5s AFTER
# the cut (its own PD controller restarts), and the cooldown added up to 20s of
# blind waiting. Worst case ~31s from plugging the supply back to a picture.
#
# Holding otg=0 instead keeps the sink completely cold. When the user plugs its
# supply back the sink boots as a Source, asserts Rp on its own and VBUS just
# appears - no cut/restore cycle, no cooldown, and the tablet only has to watch
# usb/online (one sysfs read per tick). hpd is pinned low at the same time so
# the eventual attach runs a clean host_init + link training instead of poking
# a stale encoder.
#
# Gate: only for a real display sink. A plain USB device on this port must keep
# its 5V, so the hold is armed only when DP was enumerated or the encoder was
# still clocking, and that fact is remembered in a file across restarts.
hold_ok() {
    [ "$ACT_ST" != "disconnected" ] && return 0
    local p
    p=$(dp_pclk)
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    [ "$p" -gt 0 ]
}

hold_pin() {
    # Only the 5V. Measured 13:02:35: the moment the tablet stops feeding the
    # port, the driver tears the DP link down by itself (status=disconnected
    # enabled=disabled pclk=0), so no hpd write is needed here - and writing
    # hpd into a sink that has no supply at all is the known panic path.
    # Skip the write when it is already 0: each write makes the charger driver
    # reconfigure synchronously and that stalls the 1s main tick.
    [ "$(cat "$OTG_ONLINE" 2>/dev/null)" = "0" ] && return 0
    echo 0 > "$OTG_ONLINE" 2>/dev/null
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
        if video_cut_ok || cut_video >/dev/null 2>&1; then
            touch "$MARKER"      # keep the DP watchdog suppressed across restarts
        fi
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
cut_tick=0
tick=0
hb_tick=0
feed_fail=0
feed_retry=0
vbus_notice=0
vbus_wait=0
vbus_cut=0
vbus_had_loss=0        # v1.11.2-local: a VBUS loss happened -> force a re-train on return
hold_state=0           # v1.11.2-local3: 1 = port held depowered while the sink is cold
hold_next=0
hold_since=0
hold_lost_since=0      # v1.11.2-local4: when the partner vanished during a hold
sink_notice=0          # v1.11.2-local5: FORCE_SINK edge already logged
cfg_tick=0             # v1.11.2-local5: config re-read cadence for FORCE_SINK
hold_release=0         # 1 = the next PD-settled pass must use the fast hpd=1 path
restore_fail=0
# seed the stabiliser so the very first poll is trusted: otherwise a daemon
# start while VBUS is present would log a bogus "VBUS gone" edge.
vbus_gone_n=0
vbus_ok_n=$VBUS_OK_STRIKES
gate_next=0
gate_grace_until=0

# A gate must never survive a dead run: a sink-only port cannot charge and
# would keep the screen dark with no way back. The kernel resets the port on
# reboot, but the marker file lives in /data, so reconcile it here.
if gate_is_on; then
    rm -f "$GATE_MARKER" "$GATE_TS" 2>/dev/null
    echo dual > "$TYPEC_PORT/port_type" 2>/dev/null
    log "sink gate: stale marker from a previous run cleared -> port_type=dual"
fi

while true; do
    # ---- v1.11.2-local5: "always a sink" web switch -----------------------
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

    # ---- external VBUS observation + sink gate (v1.8.0) --------------------
    # Two separate jobs here:
    #   1. link handling stays hands-off (hpd writes are inert and harmful);
    #   2. power gating DOES act: while nothing feeds the port the tablet must
    #      not feed it either. port_type=sink is the lever that really cuts the
    #      5V output - without it the screen stays alive on the tablet's
    #      battery (measured 1.6-1.9A) and never loses power.
    vbus_ok_now=0
    if ext_vbus_ok; then
        vbus_ok_n=$(( ${vbus_ok_n:-0} + 1 ))
        # v1.8.1: a single usb/online=1 sample is NOT proof that power is back.
        # Measured: writing port_type makes VBUS flicker 1 -> 0 -> 1 for a few
        # seconds, and a restore injected into that window is exactly what left
        # the sink black on 2026-11-26 19:18. Require VBUS_OK_STRIKES samples.
        [ "${vbus_ok_n:-0}" -ge "$VBUS_OK_STRIKES" ] && vbus_ok_now=1
        # v1.11.2-local3: while the port is held depowered nothing writes
        # port_type, so VBUS cannot flicker here - one sample is proof that the
        # sink has its own supply back. Saves the 3s strike filter.
        [ "$hold_state" = "1" ] && vbus_ok_now=1
    else
        vbus_ok_n=0
    fi
    if [ "$vbus_ok_now" = "1" ] && gate_is_on; then
        gate_release "external VBUS present"
    fi
    if [ "$vbus_ok_now" = "0" ]; then
        vbus_gone_n=$(( ${vbus_gone_n:-0} + 1 ))
        if [ "$vbus_cut" != "1" ]; then
            vbus_cut=1
            vbus_had_loss=1
            vbus_resume=0
            screen_state
            if [ "$SCREEN_ST" = "off" ]; then
                touch "$MARKER"
                echo off > "$STATE_FILE"
                log "vbus: external VBUS gone ($(vbus_evidence)) - screen is OFF, holding the link down and gating the sink so the tablet cannot feed the screen"
            else
                # v1.11.1: do NOT mark a cut while the screen is on. On this
                # device the external sink is the only display; holding the link
                # down here is indistinguishable from pulling the cable.
                rm -f "$MARKER"
                log "vbus: external VBUS gone ($(vbus_evidence)) - screen is ON, NOT holding the link down (a dark sink is a dark device here)"
            fi
            gate_next=0
        fi
        # Engage after GATE_STRIKES consecutive polls, then re-pin every
        # GATE_REASSERT seconds: the kernel re-arms Source capability on its
        # own, and that is exactly what keeps the screen powered today.
        # v1.11.1: only while the screen is off - pinning sink takes the port's
        # Source capability away, which starves a bus-powered sink.
        screen_state
        if [ "$SINK_GATE" = "1" ] && [ "$SCREEN_ST" = "off" ] && \
           [ "${vbus_gone_n:-0}" -ge "$GATE_STRIKES" ] && ! gate_in_grace; then
            _now=$(date +%s)
            if ! gate_is_on; then
                gate_engage
                gate_next=$(( _now + GATE_REASSERT ))
                if ext_vbus_ok; then
                    gate_release "VBUS reappeared during engage"
                else
                    log "sink gate: ENGAGED (port_type=sink after ${vbus_gone_n} polls without VBUS, $(vbus_evidence)) - tablet can no longer output 5V, screen is depowered"
                fi
            elif [ "$_now" -ge "${gate_next:-0}" ]; then
                gate_next=$(( _now + GATE_REASSERT ))
                pin_sink
                ext_vbus_ok && gate_release "VBUS reappeared during re-assert"
            fi
        fi
    elif [ "$vbus_cut" = "1" ]; then
        vbus_cut=0
        vbus_wait=0
        vbus_gone_n=0
        if [ "$hold_state" = "1" ]; then
            # v1.11.2-local3: we cut the 5V and pinned hpd=0 ourselves, so there
            # is no stale encoder to clear and no need to wait out the full
            # settle window - the sink is a cold Source now.
            hold_state=0
            hold_release=1
            # v1.11.2-local4: the hold trusted a single VBUS sample, so the
            # strike counter is still 0 here. Without this the next tick sees
            # 1 < VBUS_OK_STRIKES and logs a bogus second "VBUS gone" edge.
            vbus_ok_n=$VBUS_OK_STRIKES
            rm -f "$HOLD_ARMED" 2>/dev/null
            vbus_resume=$(( $(date +%s) + PD_SETTLE_FAST ))
            settle=$PD_SETTLE_FAST
        else
            vbus_resume=$(( $(date +%s) + PD_SETTLE ))
            settle=$PD_SETTLE
        fi
        refresh_actual
        log "vbus: external VBUS back ($(vbus_evidence)) - status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk); letting the PD contract settle ${settle}s before judging"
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
    # v1.6.0: while a restore is blocked on missing VBUS, poll the power state
    # every 3s so the picture comes back right after the PD is reconnected.
    [ "$vbus_wait" = "1" ] && limit=$POLL_TICKS_OFF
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
    # v1.7.0: two windows where the normal path is deliberately skipped -
    #   (a) no external VBUS: hands off the link entirely;
    #   (b) PD just came back: wait PD_SETTLE seconds so the contract is up and
    #       the kernel has finished its own re-attach before we judge anything.
    # After (b) expires a single health check runs; it only repairs when the
    # controller is genuinely not driving pixels (pclk=0).
    if [ "${vbus_resume:-0}" != "0" ] && [ "$(date +%s)" -ge "${vbus_resume:-0}" ]; then
        vbus_resume=0
        if [ "$PD_REPAIR" = "1" ] && [ "$(screen_want)" != "off" ]; then
            # v1.11.2-local: after a VBUS-loss episode, pclk is not trustworthy -
            # the encoder can keep clocking into a sink that reset when its own
            # supply came back. Force one HPD edge first; only then judge.
            retrain_rc=0
            if [ "${hold_release:-0}" = "1" ]; then
                # v1.11.2-local3: the hold already owns the edge (otg=0 plus
                # hpd=0 for the whole time the sink was cold), so hpd=1 IS the
                # 0->1 edge - no extra bounce, no full retrain unless it fails.
                hold_release=0
                vbus_had_loss=0
                refresh_actual
                if video_actual_on; then
                    log "hold released: link came up on its own once the sink booted (pclk=$(dp_pclk))"
                else
                    log "hold released: asserting hpd=1 (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - the sink is a proper Source now"
                    restore_video
                    refresh_actual
                    if ! video_actual_on; then
                        log "hold released: hpd=1 did not light it (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - forcing a full HPD edge"
                        force_retrain
                        retrain_rc=$?
                    fi
                fi
            elif [ "${vbus_had_loss:-0}" = "1" ]; then
                vbus_had_loss=0
                force_retrain
                retrain_rc=$?
                # VBUS vanished mid-retrain: re-arm so the next return retries
                [ "$retrain_rc" = "2" ] && vbus_had_loss=1
            fi
            if [ "$retrain_rc" != "2" ]; then
                refresh_actual
                if video_actual_on; then
                    rm -f "$MARKER"
                    echo on > "$STATE_FILE"
                    log "vbus: PD settled, link healthy (pclk=$(dp_pclk)) - nothing to do"
                else
                    log "vbus: PD settled but the sink is still dark (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - repairing"
                    restore_video && slow=0 || { slow=1; slow_tick=0; }
                fi
            fi
        else
            # screen is off (or repair disabled): the wake path does its own
            # hpd edge from the cut state, so do not carry a stale retrain flag
            vbus_had_loss=0
        fi
    fi

    if [ "$vbus_ok_now" = "0" ] && [ "$want" = "on" ]; then
        # v1.11.1: screen ON with no external VBUS used to be a deliberate no-op
        # ("wait for PD"). On a tablet whose only display is the external sink
        # that is a dead end: the user is blind and nothing ever retries. Try
        # the VBUS-free half of the restore ladder instead, and give up on the
        # cut entirely if it keeps failing.
        refresh_actual
        # v1.11.2-local3: while the sink has no supply of its own it can only be
        # dark, so stop feeding it from the battery and hold the port depowered.
        # Nothing below can work anyway: no VBUS means no CC/PD contract, and
        # hpd writes only poke a dead link. The sink comes back as a Source the
        # moment its own supply returns - we just have to not be feeding it.
        rel_ok=0
        if [ "$FORCE_SINK" = "1" ]; then
            # The switch owns the port: it is already pinned at 0V, so there is
            # nothing to restore until the user turns it off - a sink with no
            # supply cannot be lit by any hpd write.
            rel_ok=1
        elif [ "$SOURCE_RELEASE" = "1" ]; then
            # v1.11.2-local4: never let the hold be released by its own side
            # effect. Measured 13:14:39-13:14:59: the hold cut the 5V, the sink
            # lost CC power ~4s later, port0-partner vanished, link_present went
            # false and the old branch read that as "the cable was pulled" - it
            # handed the 5V back, the sink's CC woke up on that very 5V, the
            # partner reappeared and the whole thing oscillated every 10s.
            # Net result: the tablet kept feeding the port (otg=1, -1.4..-2.3A)
            # and the screen never went properly cold.
            #
            # So: arm only while the partner is still attached (a real DP sink),
            # then latch the hold and release it only when either
            #   (a) external VBUS comes back  -> the sink booted as a Source, or
            #   (b) the partner has been gone for HOLD_MAX seconds -> the cable
            #       really is out and a plain USB device may need the 5V.
            now=$(date +%s)
            if [ "$hold_state" != "1" ]; then
                if [ ! -e "$HOLD_ARMED" ] && partner_present && hold_ok; then
                    touch "$HOLD_ARMED" 2>/dev/null
                fi
                if [ -e "$HOLD_ARMED" ]; then
                    hold_state=1
                    hold_since=$now
                    hold_next=0
                    hold_lost_since=0
                    log "hold: sink has no supply of its own (usb=0 $(vbus_evidence)) - 5V cut and held off so the sink can boot as a Source"
                fi
            fi
            if [ "$hold_state" = "1" ]; then
                if partner_present; then
                    hold_lost_since=0
                elif [ "${hold_lost_since:-0}" = "0" ]; then
                    hold_lost_since=$now
                    log "hold: partner gone after our own cut - that is the sink losing CC power, not the cable; keeping the 5V off"
                elif [ $(( now - hold_lost_since )) -ge "$HOLD_MAX" ]; then
                    log "hold: no partner for ${HOLD_MAX}s - treating it as an unplugged cable; giving the tablet 5V back"
                    echo 1 > "$OTG_ONLINE" 2>/dev/null
                    hold_state=0
                    hold_lost_since=0
                    rm -f "$HOLD_ARMED" 2>/dev/null
                fi
            fi
            if [ "$hold_state" = "1" ] && [ "$now" -ge "${hold_next:-0}" ]; then
                hold_next=$(( now + HOLD_REASSERT ))
                hold_pin
            fi
        fi
        [ "$hold_state" = "1" ] && rel_ok=1
        if [ "$rel_ok" = "1" ]; then
            :
        elif video_actual_on; then
            if [ -f "$MARKER" ]; then
                rm -f "$MARKER"
                echo on > "$STATE_FILE"
                log "vbus: screen on and video up without external VBUS - clearing the cut marker"
            fi
            restore_fail=0
            last_want=$want
        elif link_present && [ "$SOURCE_RELEASE" != "1" ]; then
            # Only reachable with the v1.11.2-local2 release logic switched off:
            # the ladder below cannot work while the sink's PD is latched (no
            # VBUS means no contract, and port_type cannot be re-driven with a
            # partner attached). Kept for the SOURCE_RELEASE=0 experiment.
            if soft_restore; then
                restore_fail=0
                last_want=$want
                slow=0
                rm -f "$MARKER"
                echo on > "$STATE_FILE"
            else
                restore_fail=$(( ${restore_fail:-0} + 1))
                [ -f "$MARKER" ] && rm -f "$MARKER"
                log "soft restore failure $restore_fail/$RESTORE_MAX_FAIL (screen on, no external VBUS)"
                if [ "$restore_fail" -ge "$RESTORE_MAX_FAIL" ]; then
                    echo "external sink stayed dark with no external VBUS after $restore_fail restores" > "$DISABLED"
                    log "!! video switching DISABLED for this boot - the cut is what leaves this device without a screen; video left ON by design"
                    rm -f "$MARKER"
                    echo on > "$STATE_FILE"
                    ext_vbus_ok && echo 1 > "$HPD_NODE" 2>/dev/null
                    exit 0
                fi
            fi
        fi
    elif [ "${vbus_resume:-0}" != "0" ]; then
        # settle window: the kernel is mid-reattach, do not interfere
        :
    elif [ -n "$want" ] && { [ "$want" != "$last_want" ] || [ "$src" = "poll" ] || [ "$src" = "poll-fix" ]; }; then
        refresh_actual
        if [ "$want" = "off" ]; then
            if video_cut_ok; then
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
                log "screen on but video down (status=$ACT_ST src=$src) - restoring"
                if restore_video; then
                    slow=0
                    restore_fail=0
                else
                    slow=1
                    slow_tick=0
                fi
            fi
        fi
        last_want=$want
    fi

    # ---- link sanity: DRM must not report a phantom display ----
    # v1.7.0: report only. The old code wrote hpd=0 here - inert on this kernel,
    # but still a poke at the driver's simulated-HPD state while the framework
    # is streaming, which is exactly the class of poke that broke the sink.
    if [ "$src" = "poll" ] || [ -z "$src" ]; then
        refresh_actual
        if ! partner_present && [ "$ACT_ST" = "connected" ]; then
            [ "$phantom_notice" = "1" ] || \
                log "sanity: no partner attached but connector reports connected (pclk=$(dp_pclk)) - observing only, no hpd write"
            phantom_notice=1
        else
            phantom_notice=0
        fi
    fi

    # ---- v1.11.0: keep the cut in force ----
    # The kernel re-asserts hotplug on its own ~5s after hpd=0 (status returns
    # to connected while the encoder stays disabled). That half-asserted link
    # is harmless for the picture, but it is not a state to sit in for hours:
    # any PD re-negotiation in that window can flip the port around. Re-pin
    # hpd=0 every CUT_REPIN seconds while the cut is meant to hold, and repair
    # immediately if the encoder ever comes back on its own.
    if [ "$last_want" = "off" ] && [ -f "$MARKER" ] && [ "$CUT_LEVER" = "1" ]; then
        cut_tick=$((cut_tick + 1))
        if [ "$cut_tick" -ge "$CUT_REPIN" ]; then
            cut_tick=0
            refresh_actual
            if ! video_cut_ok; then
                log "cut drifted while the screen is off (status=$ACT_ST enabled=$ACT_EN pclk=$(dp_pclk)) - re-cutting"
                if cut_video >/dev/null 2>&1; then cut_fail=0; else cut_fail=$((cut_fail + 1)); fi
            elif ensure_hpd; then
                echo 0 > "$HPD_NODE" 2>/dev/null
            fi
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

    # ---- v1.11.2-local3: remember that this port carries a display ----
    # This marker is what makes the hold survive a daemon restart, and what
    # keeps a plain USB device on this port from being depowered: it is only
    # written while the DP link is actually streaming.
    if link_present; then
        if [ "$ACT_ST" = "connected" ] && [ "$ACT_EN" = "enabled" ] && [ ! -e "$HOLD_ARMED" ]; then
            touch "$HOLD_ARMED" 2>/dev/null
        fi
    elif [ -e "$HOLD_ARMED" ] && [ "$FORCE_SINK" != "1" ]; then
        # v1.11.2-local5: keep the marker while the user's switch is on, so
        # turning it off falls straight back into the armed auto-hold instead
        # of needing another DP enumeration to re-arm.
        rm -f "$HOLD_ARMED" 2>/dev/null
    fi

    sleep 1
done
