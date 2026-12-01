#!/system/bin/sh
# ============================================================================
# diag_cut_usb.sh - does cutting the DP stream (hpd 1->0) also cut the USB
#                   input path?  Run as root on the tablet.
#
# WHY
#   The touchscreen on this platform is a USB device (04f3:8512 ELAN), not an
#   I2C/SPI one - service.sh proves it by scanning /sys/bus/usb/devices/*/
#   for that idVendor/idProduct pair. v1.11.0 cuts the external DP stream by
#   writing 0 to /sys/kernel/debug/drm_dp/hpd, and the user reports that touch
#   dies with it (a sleeping tablet can then only be woken with the power key).
#   screenvid.sh already documents that the OTHER link lever (port_type
#   sink->dual) "kills the touchscreen USB path for a few seconds", so the
#   suspicion is that the hpd write goes through the same USBPD/typec path and
#   takes the dwc3 host controller down with the DP link.
#
# WHAT IT DOES
#   1. snapshot  : DP state, enumerated USB devices, evdev nodes, typec data
#                  role, power state, kernel log watermark
#   2. cut       : echo 0 > hpd, then snapshot at +0.5s +1s +2s +5s
#   3. restore   : echo 1 > hpd, then snapshot at +1s +3s
#   4. verdict   : did the touch USB device disappear?  did it come back?
#                  which kernel messages appeared on the cut edge?
#
# USAGE
#   su -c 'sh /data/adb/tpdp/diag_cut_usb.sh'
#   su -c 'sh /data/adb/tpdp/diag_cut_usb.sh /data/local/tmp/diag.txt'
#
# The screen must be ON and the DP link streaming, otherwise there is nothing
# to cut and every reading below is meaningless; the script refuses in that
# case instead of producing a fake "USB survived" result.
# ============================================================================

S=/sys/class
HPD=/sys/kernel/debug/drm_dp/hpd
DPC=$S/drm/card0-DP-1
DPDBG=/sys/kernel/debug/drm_dp/dp_debug
OUT=${1:-/data/local/tmp/diag_cut_usb-$(date +%H%M%S).txt}
TP_VID=04f3
TP_PID=8512

mkdir -p "$(dirname "$OUT")" 2>/dev/null
: > "$OUT"

say() { echo "$*" | tee -a "$OUT"; }

pclk() { grep -m1 'pclock=' "$DPDBG" 2>/dev/null | sed 's/.*pclock=//; s/KHz.*//'; }
wake() { dumpsys power 2>/dev/null | sed -n 's/.*mWakefulness=\([A-Za-z]*\).*/\1/p' | head -n 1; }

# every enumerated USB device, one "vid:pid" per line, sorted
usb_list() {
    for d in /sys/bus/usb/devices/*/; do
        [ -f "$d/idVendor" ] || continue
        printf '%s:%s\n' "$(cat "$d/idVendor" 2>/dev/null)" "$(cat "$d/idProduct" 2>/dev/null)"
    done | sort
}

tp_present() {
    usb_list | grep -qx "$TP_VID:$TP_PID"
}

# evdev node names - the touch node must keep existing even if the USB device
# vanished, so both signals are needed to tell "no hardware" from "no driver"
ev_names() {
    for n in /sys/class/input/input*/name; do
        [ -f "$n" ] || continue
        printf '%s = %s\n' "$(echo "$n" | cut -d/ -f5)" "$(cat "$n" 2>/dev/null)"
    done | sort
}

snap() {
    local tag="$1" tp
    tp_present && tp=YES || tp=NO
    say "--- $tag"
    say "    wake=$(wake) dp=$(cat "$DPC/status" 2>/dev/null) en=$(cat "$DPC/enabled" 2>/dev/null) pclk=$(pclk)"
    say "    touch_usb=$tp usb_devs=$(usb_list | tr '\n' ' ')"
    say "    data_role=$(cat $S/typec/port0/data_role 2>/dev/null | tr -d ' ') port=$(cat $S/typec/port0/port_type 2>/dev/null | tr -d ' ') usb_online=$(cat $S/power_supply/usb/online 2>/dev/null) otg=$(cat $S/power_supply/otg/online 2>/dev/null)"
}

# ---------------------------------------------------------------- preflight
if [ ! -e "$HPD" ]; then
    mount -t debugfs none /sys/kernel/debug 2>/dev/null
fi
if [ ! -e "$HPD" ]; then
    say "FATAL: $HPD missing (debugfs not mounted) - nothing to test"
    exit 1
fi
if [ "$(cat "$DPC/enabled" 2>/dev/null)" != "enabled" ] || [ "$(pclk)" = "0" ]; then
    say "REFUSED: DP link is not streaming (en=$(cat "$DPC/enabled" 2>/dev/null) pclk=$(pclk))."
    say "         Wake the tablet, make sure the external screen shows a picture, rerun."
    exit 2
fi

say "===== diag_cut_usb $(date '+%Y-%m-%d %H:%M:%S') ====="
say "kernel: $(getprop ro.build.version.release 2>/dev/null) / $(getprop ro.product.model 2>/dev/null) / $(uname -r 2>/dev/null)"
say "hpd now = $(cat "$HPD" 2>/dev/null)"

USB_BEFORE=$(usb_list)
SNAP_BEFORE=$(ev_names)
snap "BASE (streaming, before cut)"

# ---------------------------------------------------------------- the cut
say ""
say ">>> echo 0 > $HPD   (the v1.11.0 cut lever)"
MARK=$(dmesg | wc -l)
echo 0 > "$HPD" 2>/dev/null
say "    write rc=$?"

for d in 0.5 1 2 5; do
    sleep "$d"
    snap "+${d}s after hpd=0"
done

say ""
say "--- kernel messages on the cut edge (xhci/dwc3/typec/dp only)"
dmesg | tail -n "+$((MARK + 1))" 2>/dev/null | grep -iE 'xhci|dwc3|usb[0-9]|typec|ucsi|dp_|hpd|disconnect' | tail -n 40 | tee -a "$OUT"

USB_DURING=$(usb_list)
if [ "$USB_BEFORE" = "$USB_DURING" ]; then
    say ""
    say "VERDICT(cut): USB device list UNCHANGED - the cut does not take the USB bus down."
    say "              If touch still does not wake, the problem is downstream of"
    say "              enumeration (driver low-power/gesture mode or the wake gate)."
else
    say ""
    say "VERDICT(cut): USB device list CHANGED on the cut:"
    echo "$USB_BEFORE" | sed 's/^/    was: /' | tee -a "$OUT"
    echo "$USB_DURING" | sed 's/^/    now: /' | tee -a "$OUT"
fi

# ---------------------------------------------------------------- restore
say ""
say ">>> echo 1 > $HPD   (restore)"
MARK=$(dmesg | wc -l)
echo 1 > "$HPD" 2>/dev/null
say "    write rc=$?"
for d in 1 3; do
    sleep "$d"
    snap "+${d}s after hpd=1"
done
say ""
say "--- kernel messages on the restore edge"
dmesg | tail -n "+$((MARK + 1))" 2>/dev/null | grep -iE 'xhci|dwc3|usb[0-9]|typec|ucsi|dp_|hpd|connect' | tail -n 40 | tee -a "$OUT"

USB_AFTER=$(usb_list)
say ""
if [ "$USB_BEFORE" = "$USB_AFTER" ]; then
    say "VERDICT(restore): USB device list back to the original set."
else
    say "VERDICT(restore): USB device list STILL DIFFERS from the baseline:"
    echo "$USB_BEFORE" | sed 's/^/    was: /' | tee -a "$OUT"
    echo "$USB_AFTER" | sed 's/^/    now: /' | tee -a "$OUT"
fi

# ---------------------------------------------------------------- wake path
# Two very different ways the cut can kill touch wake, both checked here:
#   H1  the hpd write tears the USB bus down (device disappears)  -> section 1
#   H2  the bus survives, but with the HDMI wake lock gone the SoC finally
#       suspends and the xHCI/touch is not armed as a wakeup source
#       (before v1.11.0 the streaming link kept the tablet out of suspend,
#       which is why touch wake "used to work")
say ""
say "--- H2: suspend capability and USB wakeup arming"
say "    suspend states      : $(cat /sys/power/state 2>/dev/null)"
say "    suspend entries     : $(dmesg 2>/dev/null | grep -c 'PM: suspend entry') (grep dmesg 'PM: suspend entry' / 'PM: suspend exit')"
say "    last resume reason  : $(dmesg 2>/dev/null | grep -iE 'PM: suspend exit|resume' | tail -n 3 | tr '\n' '|')"
for d in /sys/bus/usb/devices/usb*/ /sys/bus/usb/devices/*/; do
    [ -f "$d/power/wakeup" ] || continue
    printf '    wakeup %-28s = %s\n' "$(echo "$d" | cut -d/ -f6)" "$(cat "$d/power/wakeup" 2>/dev/null)"
done | tee -a "$OUT"

# The touch device is the only USB function that has to be able to wake us.
# Its wakeup attribute (and the root hub's) is what xhci-hcd consults before it
# arms remote wakeup across suspend.
say ""
say "--- arming USB wakeup (H2 test). This is reversible and harmless:"
armed=0
for d in /sys/bus/usb/devices/*/; do
    [ -f "$d/power/wakeup" ] || continue
    vid=$(cat "$d/idVendor" 2>/dev/null)
    pid=$(cat "$d/idProduct" 2>/dev/null)
    if [ "$vid" = "$TP_VID" ] && [ "$pid" = "$TP_PID" ]; then
        before=$(cat "$d/power/wakeup" 2>/dev/null)
        echo enabled > "$d/power/wakeup" 2>/dev/null
        say "    touch $d -> $(cat "$d/power/wakeup" 2>/dev/null) (was $before)"
        armed=1
    fi
done
for d in /sys/bus/usb/devices/usb*/; do
    [ -f "$d/power/wakeup" ] || continue
    before=$(cat "$d/power/wakeup" 2>/dev/null)
    echo enabled > "$d/power/wakeup" 2>/dev/null
    say "    root  $(echo "$d" | cut -d/ -f6) -> $(cat "$d/power/wakeup" 2>/dev/null) (was $before)"
done
[ "$armed" = "0" ] && say "    NOTE: the touch USB device is not enumerated right now, cannot arm it"

say ""
say "    NEXT: with these armed, turn the screen off and tap it."
say "    - touch wakes it  -> fix is 'arm wakeup after the cut' (cheap, no cut change)"
say "    - still dead      -> see VERDICT above: if the device also vanished on the"
say "                         cut, hpd=0 takes the whole USB path down and the cut"
say "                         lever itself has to change"

# ---------------------------------------------------------------- wake path
say ""
say "--- wake-relevant state while the link is cut (run this block again with"
say "    the screen off to see what a sleeping tablet looks like):"
say "    touch wakeup attr : $(for n in /sys/class/input/input*/device/power/wakeup; do [ -f "$n" ] && printf '%s=%s ' "$(echo "$n" | cut -d/ -f5)" "$(cat "$n")"; done)"
say "    input devices now :"
ev_names | sed 's/^/      /' | tee -a "$OUT"
say ""
say "report: $OUT"
