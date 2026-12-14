#!/bin/sh

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [ -d /rootc/patches ]; then ROOTC=/rootc; else ROOTC=/mnt/a; fi
for trusted in "$ROOTC" "$ROOTC/patches" "$ROOTC/patches/lib" "$ROOTC/patches/lib/common.inc"; do
    [ ! -L "$trusted" ] && case "$(stat -c '%u:%g:%a' "$trusted")" in 0:0:755|0:0:700|0:0:644) true ;; *) false ;; esac ||
        { echo "Untrusted patch path $trusted" >&2; exit 1; }
done
. "$ROOTC/patches/lib/common.inc" || exit 1

dmi_root="${BRUNCH_SYSFS:-/sys}/class/dmi/id"
if ! grep -qxF 'ASUSTeK COMPUTER INC.' "$dmi_root/sys_vendor" 2>/dev/null ||
   ! grep -qxF X1607CA "$dmi_root/board_name" 2>/dev/null; then
    patch_skip "not X1607CA"
fi

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

bt_label() {
    setfattr -h -n security.selinux -v "$2" -- "$1"
}

mkdir -p "${ROOT}/lib/udev/rules.d" "${ROOT}/etc/modprobe.d" "${ROOT}/etc/init" "${ROOT}/usr/sbin"
TMP_FILE=$(mktemp "${ROOT}/lib/udev/rules.d/.99-x1607ca-uhid.rules.tmp.XXXXXX")
if [ ! -L "${ROOT}/lib/udev/rules.d/99-x1607ca-uhid.rules" ] && cat <<'EOF' > "$TMP_FILE" && chown 0:0 "$TMP_FILE" && chmod 0644 "$TMP_FILE"
KERNEL=="uhid", SUBSYSTEM=="misc", ACTION=="add|change", OWNER="bluetooth", GROUP="bluetooth", MODE="0660"
ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0026", TEST=="power/autosuspend_delay_ms", ATTR{power/autosuspend_delay_ms}="2000"
ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0026", ATTR{[dmi/id]board_name}!="X1607CA", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0026", ATTR{[dmi/id]board_name}=="X1607CA", TEST=="power/control", ATTR{power/control}="auto"
EOF
then
    if bt_label "$TMP_FILE" u:object_r:cros_system_file:s0 &&
        mv -fT -- "$TMP_FILE" "${ROOT}/lib/udev/rules.d/99-x1607ca-uhid.rules"; then
        TMP_FILE=""
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 1
    fi
else
    rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err 1
fi

TMP_FILE=$(mktemp "${ROOT}/etc/modprobe.d/.99-x1607ca-btusb.conf.tmp.XXXXXX")
if [ ! -L "${ROOT}/etc/modprobe.d/99-x1607ca-btusb.conf" ] && printf 'options btusb enable_autosuspend=0\n' > "$TMP_FILE" && chown 0:0 "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
    if bt_label "$TMP_FILE" u:object_r:cros_conf_file:s0 &&
        mv -fT -- "$TMP_FILE" "${ROOT}/etc/modprobe.d/99-x1607ca-btusb.conf"; then
        TMP_FILE=""
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 2
    fi
else
    rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err 2
fi

[ "$ret" -eq 0 ] || exit "$ret"

bt_stage_uhid() {
    uhid_job="${ROOT}/etc/init/x1607ca-uhid.conf"
    [ ! -L "$uhid_job" ] && { [ ! -e "$uhid_job" ] || [ -f "$uhid_job" ]; } || return 1
    TMP_FILE=$(mktemp "${ROOT}/etc/init/.x1607ca-uhid.conf.tmp.XXXXXX") || return 1
    cat > "$TMP_FILE" <<'UHID_JOB' || return 1
start on starting btadapterd
task

script
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
    if [ ! -r /sys/class/misc/uhid/dev ]; then
        timeout -k 1 5 modprobe uhid || {
            echo "Bluetooth: cannot load the UHID driver" >&2
            exit 1
        }
    fi
    tries=0
    while :; do
        if [ -c /dev/uhid ] && [ ! -L /dev/uhid ] &&
            [ -r /sys/class/misc/uhid/dev ] &&
            [ "$(cat /sys/class/misc/uhid/dev)" = 10:239 ] &&
            [ "$(readlink -f /sys/dev/char/10:239)" = /sys/devices/virtual/misc/uhid ]; then
            case "$(stat -c '%t:%T:%U:%G:%a:%C' /dev/uhid)" in
                a:ef:bluetooth:bluetooth:660:u:object_r:device:s0|\
                a:ef:bluetooth:bluetooth:660:u:object_r:uhid_device:s0) exit 0 ;;
            esac
        fi
        if [ "$tries" -ge 20 ]; then
            echo "Bluetooth: UHID device or udev metadata not ready" >&2
            exit 1
        fi
        tries=$((tries + 1))
        sleep 0.1 || exit 1
    done
end script
UHID_JOB
    chmod 0644 "$TMP_FILE" && bt_label "$TMP_FILE" u:object_r:cros_conf_file:s0 &&
        mv -fT "$TMP_FILE" "$uhid_job" || return 1
    TMP_FILE=""
}
if ! bt_stage_uhid; then
    echo "72: could not safely install the UHID startup job" >&2
    exit 64
fi

BTADAPTERD_CONF="${ROOT}/etc/init/btadapterd.conf"
if [ -f "$BTADAPTERD_CONF" ] && [ ! -L "$BTADAPTERD_CONF" ]; then
    if ! grep -q '# X1607CA_BT_CWD' "$BTADAPTERD_CONF"; then
        TMP_FILE=$(mktemp "${ROOT}/etc/init/.btadapterd.conf.tmp.XXXXXX")
        if awk '
            /^[ \t]*script([ \t]|$)/ { in_script = 1 }
            /^[ \t]*end[ \t]+script([ \t]|$)/ { in_script = 0 }
            in_script && !inserted && /^[ \t]*exec[ \t]+minijail0([ \t]|\\|$)/ {
                print "  # X1607CA_BT_CWD"
                print "  cd /var/lib/bluetooth"
                inserted = 1
            }
            { print }
            END { if (!inserted) exit 1 }
        ' "$BTADAPTERD_CONF" > "$TMP_FILE" && chown 0:0 "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
            if bt_label "$TMP_FILE" u:object_r:cros_conf_file:s0 &&
                mv -fT -- "$TMP_FILE" "$BTADAPTERD_CONF"; then
                TMP_FILE=""
            else
                rm -f -- "$TMP_FILE" 2>/dev/null || true
                TMP_FILE=""
                mark_err 16
            fi
        else
            rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            mark_err 16
        fi
    fi
elif [ -L "$BTADAPTERD_CONF" ]; then
    mark_err 16
fi


# Adapt the existing Linux HFP HAL on this exact Intel/Floss pair only.
# The original executable, minijail policy and service identity stay intact.
# Source for the three byte ranges is packages/floss-r158.S.
bt_voice() (
    native=$ROOT/usr/bin/btadapterd
    dir=$ROOT/usr/libexec/brunch-bt
    job=$ROOT/etc/init/btadapterd.conf
    [ -f "$native" ] && [ ! -L "$native" ] && [ -f "$job" ] && [ ! -L "$job" ] || exit 0
    if [ "$(sha256sum < "$native")" != "112a9b02afe08c934c69f53299e50cc7d2f022cc8873f2b31fa77443d26dfc9f  -" ]; then
        echo '72 skipped: unreviewed Floss build, retaining stock audio' >&2
        exit 0
    fi
    case "$(sha256sum < "$job")" in
        'ec4e93d939db23a7c9ee3bd6b407791a712910423d28d32462860a4fdf8d8552  -') ;;
        '9db17d6710f0615dc2ed305f0a4eb5d448ab79661d6da70824120171b78ca2b5  -') [ "$(sha256sum < "$dir/btadapterd")" = "f51a738e80f72f0af93288d4815f081ab7ebe11548865409ab2ab943378972bf  -" ] && exit 0; exit 1 ;;
        *) echo '72 skipped: unreviewed btadapterd job, retaining stock audio' >&2; exit 0 ;;
    esac
    ensure_dir_ctx "$dir" u:object_r:cros_usr_dirs:s0 || exit 1
    [ "$(stat -c '%u:%g:%a' "$dir")" = 0:0:755 ] || exit 1
    [ ! -L "$dir/btadapterd" ] || exit 1
    out=$(mktemp "$dir/.voice.XXXXXXXX") || exit 1
    temp=
    trap 'rm -f -- "$out"; if [ -n "$temp" ]; then rm -f -- "$temp"; fi' EXIT
    cp "$native" "$out" || exit 1
    printf '\105\205\366\017\205\017\006\000\000\110\215\175\220\110\307\007\001\000\000\000\110\307\107\010\000\000\000\000\110\307\107\020\000\000\000\000\350\153\027\000\000\110\215\175\220\110\307\007\002\000\000\000\110\307\107\010\000\000\000\000\110\307\107\020\074\000\000\000\350\113\027\000\000\351\312\005\000\000' | dd of="$out" bs=1 seek=11242770 conv=notrunc status=none || exit 1
    printf '\353' | dd of="$out" bs=1 seek=11245590 conv=notrunc status=none || exit 1
    printf '\105\205\344\017\205\353\001\000\000\061\322\200\275\134\373\377\377\000\164\020\262\002\074\001\164\012\074\002\017\205\322\001\000\000\262\006\307\205\240\373\377\377\361\001\004\001\306\205\244\373\377\377\000\210\225\245\373\377\377\101\275\003\000\000\000\270\110\000\000\000\104\211\357\276\006\004\000\000\272\003\000\000\000\017\005\205\300\017\210\213\000\000\000\101\211\307\307\205\340\373\377\377\010\000\000\000\104\211\377\110\215\265\350\373\377\377\110\215\225\340\373\377\377\270\063\000\000\000\017\005\205\300\165\130\203\275\340\373\377\377\006\165\117\203\275\350\373\377\377\037\165\106\146\203\275\354\373\377\377\001\165\074\104\211\377\110\215\265\240\373\377\377\272\006\000\000\000\270\001\000\000\000\017\005\101\211\305\104\211\377\270\003\000\000\000\017\005\110\215\205\240\373\377\377\101\203\375\006\111\211\305\017\204\343\001\000\000\351\026\001\000\000\104\211\377\270\003\000\000\000\017\005\101\377\305\101\201\375\000\001\000\000\017\202\111\377\377\377\351\367\000\000\000' | dd of="$out" bs=1 seek=11247809 conv=notrunc status=none || exit 1
    [ "$(sha256sum < "$out")" = "f51a738e80f72f0af93288d4815f081ab7ebe11548865409ab2ab943378972bf  -" ] || exit 1
    chmod 0755 "$out" && bt_label "$out" u:object_r:cros_btadapterd_exec:s0 || exit 1
    temp=$(mktemp "$ROOT/etc/init/.voice.XXXXXXXX") || exit 1
    {
        sed '/^  exec minijail0 /,$d' "$job" || exit 1
        cat <<'BT_VOICE' || exit 1
  # Brunch R158 Intel USB speech compatibility
  adapter=/usr/bin/btadapterd
  audio=/usr/libexec/brunch-bt/btadapterd
  usb=/sys/class/bluetooth/hci0/device
  if [ "$INDEX:$HCI" = 0:0 ] && [ ! -e /run/brunch-stock-bt ] &&
     [ "$(uname -r)" = 7.3.6-generic-brunch-sebanc ] &&
     [ "$(cat /sys/class/dmi/id/board_name)" = X1607CA ] &&
     [ "$(cat "$usb/../idVendor")" = 8087 ] && [ "$(cat "$usb/../idProduct")" = 0026 ] &&
     [ "$(readlink -f "$usb/driver")" = /sys/bus/usb/drivers/btusb ] &&
     [ "$(cat /sys/module/btusb/srcversion)" = 362AF3659ACB896B8AF0701 ] &&
     [ "$(cat /sys/module/bluetooth/srcversion)" = B018512B8C08616275D2C36 ] &&
     [ -x "$audio" ] && [ ! -L "$audio" ] &&
     [ "$(stat -c '%u:%g:%a' "$audio")" = 0:0:755 ] &&
     [ "$(sha256sum < "$adapter")" = "112a9b02afe08c934c69f53299e50cc7d2f022cc8873f2b31fa77443d26dfc9f  -" ] &&
     [ "$(sha256sum < "$audio")" = "f51a738e80f72f0af93288d4815f081ab7ebe11548865409ab2ab943378972bf  -" ]; then
    adapter=$audio
  else
    echo "Brunch Bluetooth: using stock Floss for this adapter and build" >&2
  fi
BT_VOICE
        sed -n '/^  exec minijail0 /,$ { s|^  -- /usr/bin/btadapterd |  -- "$adapter" |; p; }' "$job" || exit 1
    } > "$temp" || exit 1
    [ "$(sha256sum < "$temp")" = "9db17d6710f0615dc2ed305f0a4eb5d448ab79661d6da70824120171b78ca2b5  -" ] || exit 1
    chmod 0644 "$temp" && bt_label "$temp" u:object_r:cros_conf_file:s0 || exit 1
    mv -fT "$out" "$dir/btadapterd" && mv -fT "$temp" "$job"
)
PATCH_STEP='stage Intel USB speech compatibility'
if [ "$LIVE" = 0 ] && [ "$ret" = 0 ]; then
    bt_voice || { echo '72: speech compatibility setup failed' >&2; exit 32; }
fi
exit "$ret"
