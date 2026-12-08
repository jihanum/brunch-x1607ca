#!/bin/sh
# 72-hw-bluetooth.sh
# Configure ASUS X1607CA Bluetooth UHID permissions, btusb autosuspend, and pure POSIX sh WBS/SCO bridge.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    if [ "$TARGET_ROOT" = "/" ]; then
        LIVE="${BRUNCH_LIVE:-1}"
    else
        LIVE="${BRUNCH_LIVE:-0}"
    fi
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
fi

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

set_selinux_ctx() {
    dst="$1"
    ref="$2"
    ctx="$3"
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1; then
        chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr -h --only-values -n security.selinux -- "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -h -n security.selinux -v "$ref_ctx" -- "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -h -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || \
        setfattr -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || true
    fi
    return 0
}

emit_hex_bin() {
    awk '{
        sub(/#.*/, "")
        gsub(/[^0-9a-fA-F]/, "")
        if (length($0) == 0) next
        if (length($0) % 2 != 0) exit 1
        out = ""
        for (i = 1; i <= length($0); i += 2) {
            hi = index("0123456789abcdef", tolower(substr($0, i, 1))) - 1
            lo = index("0123456789abcdef", tolower(substr($0, i + 1, 1))) - 1
            out = out sprintf("\\0%03o", hi * 16 + lo)
        }
        print out
    }' | while IFS= read -r _oct; do
        printf '%b' "$_oct"
    done
}

mkdir -p "${ROOT}/lib/udev/rules.d" "${ROOT}/etc/modprobe.d" "${ROOT}/etc/init" "${ROOT}/usr/sbin"
rm -f -- "${ROOT}/usr/sbin/x1607ca-bt-sco-daemon.py"

REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"
REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
REF_UDEV="${ROOT}/lib/udev/rules.d/50-udev-default.rules"

BT_HELPER="${ROOT}/usr/sbin/x1607ca-bt-helper"
EXPECTED_BT_SHA256="7fcdd6dfb7a5d552895264ebc0182e14a0303d0f5d75f363824758b4e3924001"
TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.x1607ca-bt-helper.tmp.XXXXXX")
if emit_hex_bin > "$TMP_FILE" << 'BT_HEX_EOF'
7f454c4602010100000000000000000002003e00010000007800400000000000
4000000000000000000000000000000000000000400038000100000000000000
0100000005000000000000000000000000004000000000000000400000000000
d80a000000000000d80a00000000000000100000000000004889e5488b5d0048
83fb020f8c640000004c8b65104c89e7488d35be090000e87a0700004885c00f
855d0000004c89e7488d35b0090000e8620700004885c00f85a60100004c89e7
488d35a2090000e84a0700004885c00f85bd0200004c89e7488d3592090000e8
320700004885c00f8541040000bf01000000b83c0000000f0531ffb83c000000
0f054883fb030f8ce1ffffff48c7c79cffffff488b751831d24531d2b8010100
000f054885c00f88c1ffffff4989c44881eca00000004c89e74889e6b8050000
000f054885c00f88010100004c8b6c24304881c4a00000004983fd200f8cf200
000031ff4c89eeba0100000041ba020000004d89e04531c9b8090000000f0548
81f801f0ffff0f83c80000004989c64c89e7b8030000000f054c89f74c89ee48
8d15f6080000b90e000000e8900600004989c44c89f74c89ee488d15ea080000
b920000000e8760600004989c74c89f74c89ee488d15f0080000b90e000000e8
5c0600004889c34c89f74c89eeb80b0000000f054881ec800000004889e74c89
e6e89d070000c6002048ffc04889c74c89fee88c070000c6002048ffc04889c7
4889dee87b070000c6000a48ffc04889c24829e2bf010000004889e6e8bb0700
004881c480000000e9acfeffff4881c4a00000004c89e7b8030000000f05e98a
feffff4883fb070f8c80feffff488b7d20e8230600004885d20f846efeffff49
89c4488b7d28e80e0600004885d20f8459feffff4989c5488b7d30e8f9050000
4885d20f8444feffff4989c6488b7d38e8e40500004885d20f842ffeffff4989
c748c7c79cffffff488b7518ba020002004531d2b8010100000f054885c00f88
09feffff4889c34d85ed0f88260000004889df488d3596070000ba060000004d
89e24d01eab8120000000f054883f8060f856d0000004d85f60f882600000048
89df488d3567070000ba060000004d89e24d01f2b8120000000f054883f8060f
853e0000004d85ff0f88260000004889df488d353e070000ba060000004d89e2
4d01fab8120000000f054883f8060f850f0000004889dfb8030000000f05e976
fdffff4889dfb8030000000f05e95bfdffff4883fb040f8c51fdffff488b7d18
e8f40400004885d20f843ffdffff4883f8010f8c35fdffff4989c4488b7d20e8
d50400004885d20f8420fdffff4989c54c89e731f6b8b20100000f054885c00f
8808fdffff4989c64531ff4883ec304981ff000100000f8d1f0100004c89f74c
89fe31d2b8b60100000f054885c00f88ff0000004889c3c7042400000000c744
240400000000c7442410060000004889df4889e6488d542410b8330000000f05
4885c00f85c00000000fb7042483f81f0f85b30000000fb744240483f8010f85
a50000004d85ed0f885b000000c6442418f1c644241901c644241a04c644241b
01c644241c004c89e88844241d4889df488d742418ba06000000b8010000000f
054883f8060f841d0000004889dfb8030000000f054883c4304c89f7b8030000
000f05e925fcffff4889dfb8030000000f054c89f7b8030000000f054889e74c
89fee8ce040000c6000a48ffc04889c24829e2bf010000004889e6e8fc040000
4883c430e9f0fbffff4889dfb8030000000f0549ffc7e9d4feffff4883c4304c
89f7b8030000000f05e9bffbffffbf1f000000be03000000ba01000000b82900
00000f054885c00f88a0fbffff4989c44881ecc0040000c704241f000000c744
2404000000004c89e74889e6ba06000000b8310000000f054885c00f887f0200
00c744241010000000c7442414ffffffffc7442418ffffffffc744241c000000
004c89e731f6ba020000004c8d54241041b810000000b8360000000f054885c0
0f883a0200004c89e7488d35ba040000ba06000000b8010000000f05bf010000
00488d3591040000ba06000000e80a0400004885c00f88050200004489642420
c744242401000000488d7c2420be01000000bad0070000b8070000000f054885
c00f84700000000f885b0000004c89e7488d742430ba0004000031c00f054883
f8000f8eb80100004989c54983fd030f8ca6ffffff0fb644243083f8040f8598
ffffff0fb644243183f80e0f844a00000083f82c0f849600000083f8050f8418
010000e973ffffff4883f8fc0f8469ffffffe969010000bf01000000488d35dc
030000ba05000000e84f0300004885c00f884a010000e940ffffff4983fd060f
8c36ffffff0fb744243481f8030c00000f8525ffffff4c89e7488d35aa030000
ba06000000b8010000000f05bf01000000488d358c030000ba06000000e8fa02
00004885c00f88f5000000e9ebfeffff4983fd140f8ce1feffff4c8db4244004
000041c6064541c646015341c646024341c646034f41c6460420498d7e050fb6
742433e86d020000c6002048ffc04889c70fb774243481e6ff0f0000e8540200
00c6002048ffc04889c70fb6742443e841020000c6000a48ffc04889c24c29f2
bf010000004c89f6e86f0200004885c00f886a000000e960feffff4983fd070f
8c56feffff4c8db4244004000041c6064441c646014941c646025341c6460343
41c6460420498d7e050fb774243481e6ff0f0000e8dc010000c6000a48ffc048
89c24c29f2bf010000004c89f6e80a0200004885c00f8805000000e9fbfdffff
4881c4c00400004c89e7b8030000000f05e9d7f8ffff0fb6070fb60e39c80f85
1900000085c00f840b00000048ffc748ffc6e9dfffffffb801000000c331c0c3
4839ce0f8c480000004829ce4531c04939f00f8f390000004531c94939c90f8d
210000004d89c24d01ca420fb60417460fb61c0a4439d80f850c00000049ffc1
e9d6ffffff4c89c0c349ffc0e9beffffff48c7c0ffffffffc331c04531c00fb6
0f85c90f84f500000083f92d0f851400000041b80100000048ffc70fb60f85c9
0f84d800000083f9300f858b000000440fb64f014183f9780f840a0000004183
f9580f85720000004883c7020fb60f85c90f84a70000000fb60f85c90f848a00
000083f9300f8c9300000083f9390f8e2c00000083f9410f8c8100000083f946
0f8e2200000083f9610f8c6f00000083f9660f8f6600000083e957e90b000000
83e930e90300000083e93748c1e0044801c848ffc7e99dffffff0fb60f85c90f
842700000083f9300f8c3000000083f9390f8f2700000083e9304869c00a0000
004801c848ffc7e9ceffffff4585c00f840300000048f7d8ba01000000c331c0
31d2c34885f60f8909000000c6072d48ffc748f7de4883ec204531c04889f048
c7c10a00000031d248f7f183c2304288140449ffc04885c00f85e8ffffff49ff
c8420fb61404881748ffc74d85c00f85eaffffff4883c4204889f8c353415441
5589fb4989f44989d54d85ed0f842e00000089df4c89e64c89eab8010000000f
054883f8fc0f84deffffff4883f8000f8e130000004901c44929c5e9c9ffffff
31c0415d415c5bc348c7c0ffffffff415d415c5bc366696e642d736967730070
617463682d6d656d00757365722d6f70006d6f6e69746f720052454144590a54
49434b0a52455345540a011efc020000b801000000c3b83c000000c3488b15d5
851c00488b0dd6851c00554889e54881ec9000000064488b0425280000004889
45f883ff03740583ff05488b0d967e1c00488b15977e1c00
BT_HEX_EOF
then
    actual_sha=$(sha256sum "$TMP_FILE" 2>/dev/null | awk '{print $1}' || true)
    if [ "$actual_sha" = "$EXPECTED_BT_SHA256" ] && chmod 0700 "$TMP_FILE" && mv -f "$TMP_FILE" "$BT_HELPER"; then
        TMP_FILE=""
        set_selinux_ctx "$BT_HELPER" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 8
    fi
else
    rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err 8
fi

CHCON_BIN="/usr/bin/chcon"
for _c in /usr/bin/chcon /bin/chcon; do
    if [ -x "${ROOT}${_c}" ]; then
        CHCON_BIN="$_c"
        break
    fi
done
TMP_FILE=$(mktemp "${ROOT}/lib/udev/rules.d/.99-x1607ca-uhid.rules.tmp.XXXXXX")
if [ ! -L "${ROOT}/lib/udev/rules.d/99-x1607ca-uhid.rules" ] && sed "s|@CHCON_BIN@|${CHCON_BIN}|g" <<'EOF' > "$TMP_FILE" && chown 0:0 "$TMP_FILE" && chmod 0644 "$TMP_FILE"
KERNEL=="uhid", SUBSYSTEM=="misc", ACTION=="add|change", OWNER="bluetooth", GROUP="bluetooth", MODE="0660", RUN+="@CHCON_BIN@ u:object_r:uhid_device:s0 /dev/uhid"
ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0026", TEST=="power/autosuspend_delay_ms", ATTR{power/autosuspend_delay_ms}="2000"
ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0026", TEST=="power/control", ATTR{power/control}="on"
EOF
then
    set_selinux_ctx "$TMP_FILE" "$REF_UDEV" "u:object_r:cros_system_file:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/lib/udev/rules.d/99-x1607ca-uhid.rules"; then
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
    set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_conf_file:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/etc/modprobe.d/99-x1607ca-btusb.conf"; then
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

TMP_FILE=$(mktemp "${ROOT}/etc/init/.x1607ca-bt.conf.tmp.XXXXXX")
if [ ! -L "${ROOT}/etc/init/x1607ca-bt.conf" ] && cat > "$TMP_FILE" <<'EOF' && chown 0:0 "$TMP_FILE" && chmod 0644 "$TMP_FILE"
start on started boot-services
stop on stopping boot-services
respawn
respawn limit 10 60

env BT_USB_AUTOSUSPEND_OFF=1

script
    set +e
    (set -o pipefail) 2>/dev/null && set -o pipefail
    umask 077
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    mkdir -m 0700 /var/log/brunch 2>/dev/null || true
    if [ ! -d /var/log/brunch ] || [ -L /var/log/brunch ]; then
        exit 1
    fi
    chown -h 0:0 /var/log/brunch 2>/dev/null || true
    chmod 0700 /var/log/brunch 2>/dev/null || true
    [ "$(stat -c '%u' /var/log/brunch 2>/dev/null || printf '1')" = "0" ] || exit 1
    if [ -f /var/log/x1607ca-bt.log ] && [ ! -L /var/log/x1607ca-bt.log ]; then
        rm -f -- /var/log/x1607ca-bt.log 2>/dev/null || true
    fi
    if [ -L /var/log/brunch/x1607ca-bt.log ]; then
        rm -f -- /var/log/brunch/x1607ca-bt.log
    fi
    if [ -f /var/log/brunch/x1607ca-bt.log ]; then
        bt_lsz=$(wc -c < /var/log/brunch/x1607ca-bt.log 2>/dev/null | tr -dc '0-9' || printf '0')
        [ "${bt_lsz:-0}" -le 262144 ] || : > /var/log/brunch/x1607ca-bt.log 2>/dev/null || true
    fi
    if ( : >> /var/log/brunch/x1607ca-bt.log ) 2>/dev/null; then
        chmod 0600 /var/log/brunch/x1607ca-bt.log 2>/dev/null || true
        exec >> /var/log/brunch/x1607ca-bt.log 2>&1
    fi
    printf '[%s] Starting x1607ca-bt service (pure POSIX sh)...\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"

    if ! grep -qi "X1607CA" /sys/class/dmi/id/bios_version /sys/class/dmi/id/board_name /sys/class/dmi/id/product_name 2>/dev/null; then
        printf 'Not an X1607CA board, exiting.\n'
        stop -n 2>/dev/null || true
        exit 0
    fi

    if [ -e /dev/uhid ] && [ ! -L /dev/uhid ]; then
        chown bluetooth:bluetooth /dev/uhid 2>/dev/null || true
        chmod 0660 /dev/uhid 2>/dev/null || true
        chcon u:object_r:uhid_device:s0 /dev/uhid 2>/dev/null || true
    fi

    if [ -d /var/lib/bluetooth ] && [ ! -L /var/lib/bluetooth ]; then
        chown -hR bluetooth:bluetooth /var/lib/bluetooth 2>/dev/null || true
        if command -v minijail0 >/dev/null 2>&1; then
            minijail0 -u bluetooth -g bluetooth -- /usr/bin/find /var/lib/bluetooth -xdev -type d -exec /bin/chmod 0770 {} + 2>/dev/null || true
            minijail0 -u bluetooth -g bluetooth -- /usr/bin/find /var/lib/bluetooth -xdev -type f -exec /bin/chmod 0660 {} + 2>/dev/null || true
        fi
        chcon -hR u:object_r:cros_var_lib_bluetooth:s0 /var/lib/bluetooth 2>/dev/null || true
    fi

    HELPER="/usr/sbin/x1607ca-bt-helper"
    if [ ! -x "$HELPER" ]; then
        printf '[%s] %s missing; stopping x1607ca-bt.\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$HELPER"
        stop -n 2>/dev/null || true
        exit 0
    fi

    SCO_LOCK="/run/x1607ca-bt-sco.active"

    ensure_bt_usb_active() {
        bt_devs=""
        for dev in /sys/bus/usb/devices/*; do
            [ -f "${dev}/idVendor" ] && [ -f "${dev}/idProduct" ] || continue
            IFS= read -r vid < "${dev}/idVendor" 2>/dev/null || vid=""
            IFS= read -r pid < "${dev}/idProduct" 2>/dev/null || pid=""
            [ "$vid" = "8087" ] && [ "$pid" = "0026" ] && bt_devs="${bt_devs:+${bt_devs} }${dev}"
        done
        if [ -z "$bt_devs" ]; then
            for drv_intf in /sys/bus/usb/drivers/btusb/*:*; do
                [ -d "$drv_intf" ] || continue
                parent_dev=$(readlink -f "$drv_intf" 2>/dev/null || true)
                parent_dev=${parent_dev%/*}
                case " $bt_devs " in *" $parent_dev "*) continue ;; esac
                [ -f "${parent_dev}/idVendor" ] && bt_devs="${bt_devs:+${bt_devs} }${parent_dev}"
            done
        fi
        set -f
        for dev in $bt_devs; do
            if [ -w "${dev}/power/control" ]; then
                printf 'on' > "${dev}/power/control" 2>/dev/null || true
            fi
            if [ -r "${dev}/power/runtime_status" ]; then
                w=0
                while [ "$w" -lt 50 ]; do
                    IFS= read -r rstat < "${dev}/power/runtime_status" 2>/dev/null || rstat=""
                    [ "$rstat" = "active" ] && break
                    w=$((w + 1))
                    sleep 0.01
                done
            fi
        done
        set +f
        return 0
    }

    set_bt_usb_power() {
        ctrl_mode="$1"
        if [ "${BT_USB_AUTOSUSPEND_OFF:-0}" = "1" ]; then
            ctrl_mode="on"
        fi
        if [ "$ctrl_mode" = "on" ]; then
            if [ ! -L "$SCO_LOCK" ]; then
                printf '1\n' > "$SCO_LOCK" 2>/dev/null || true
            fi
        else
            rm -f -- "$SCO_LOCK" 2>/dev/null || true
        fi
        bt_devs=""
        for dev in /sys/bus/usb/devices/*; do
            [ -f "${dev}/idVendor" ] && [ -f "${dev}/idProduct" ] || continue
            IFS= read -r vid < "${dev}/idVendor" 2>/dev/null || vid=""
            IFS= read -r pid < "${dev}/idProduct" 2>/dev/null || pid=""
            [ "$vid" = "8087" ] && [ "$pid" = "0026" ] && bt_devs="${bt_devs:+${bt_devs} }${dev}"
        done
        if [ -z "$bt_devs" ]; then
            for drv_intf in /sys/bus/usb/drivers/btusb/*:*; do
                [ -d "$drv_intf" ] || continue
                parent_dev=$(readlink -f "$drv_intf" 2>/dev/null || true)
                parent_dev=${parent_dev%/*}
                case " $bt_devs " in *" $parent_dev "*) continue ;; esac
                [ -f "${parent_dev}/idVendor" ] && bt_devs="${bt_devs:+${bt_devs} }${parent_dev}"
            done
        fi
        set -f
        for dev in $bt_devs; do
            if [ -w "${dev}/power/autosuspend_delay_ms" ]; then
                printf '2000' > "${dev}/power/autosuspend_delay_ms" 2>/dev/null || true
            fi
            if [ -w "${dev}/power/control" ]; then
                printf '%s' "$ctrl_mode" > "${dev}/power/control" 2>/dev/null || true
            fi
        done
        set +f
        if [ "$ctrl_mode" = "on" ]; then
            ensure_bt_usb_active
        fi
        return 0
    }

    read_altsetting() {
        for p in /sys/bus/usb/drivers/btusb/*:1.1/bAlternateSetting; do
            [ -r "$p" ] || continue
            IFS= read -r _alt < "$p" 2>/dev/null || _alt=""
            if [ -n "$_alt" ]; then
                printf '%s\n' "$_alt"
                return 0
            fi
        done
        return 1
    }
    switch_usb_altsetting() {
        target_pid="$1"
        target_alt="$2"
        [ -n "$target_pid" ] || return 1
        ensure_bt_usb_active
        attempt=0
        cur="none"
        while [ "$attempt" -lt 2 ]; do
            if "$HELPER" user-op "$target_pid" "$target_alt" >/dev/null 2>&1; then
                sleep 0.03
                cur=$(read_altsetting || printf 'none')
                if [ "$cur" = "$target_alt" ]; then
                    printf 'Switched USB AltSetting -> target=%s, actual=%s
' "$target_alt" "$cur"
                    return 0
                fi
            fi
            attempt=$((attempt + 1))
            sleep 0.05
        done; set +f
        cur=$(read_altsetting || printf 'none')
        printf 'Switched USB AltSetting -> target=%s, actual=%s
' "$target_alt" "$cur"
        [ "$cur" = "$target_alt" ]
    }

    is_pid_patched() {
        case " $patched_pids " in
            *" $1 "*) return 0 ;;
            *) return 1 ;;
        esac
    }

    resolve_btadapterd_sigs() {
        bin_p="$1"
        [ -f "$bin_p" ] && [ ! -L "$bin_p" ] || { printf '%s\n' "-1 -1 -1"; return 0; }
        exec_bounds=$(dd if="$bin_p" bs=16384 count=1 2>/dev/null | od -v -An -tu1 | awk '
            { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
            function u16(o) { return b[o] + b[o + 1] * 256 }
            function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
            function u64(o) { return u32(o) + u32(o + 4) * 4294967296 }
            END {
                if (n < 64 || b[0] != 127 || b[1] != 69 || b[2] != 76 || b[3] != 70 || b[4] != 2) exit 1
                phoff = u64(32); phent = u16(54); phnum = u16(56)
                for (i = 0; i < phnum; i++) {
                    o = phoff + i * phent
                    if (o + phent > n) break
                    if (u32(o) == 1 && (u32(o + 4) % 2) == 1) {
                        printf "%.0f %.0f\n", u64(o + 8), u64(o + 8) + u64(o + 32)
                    }
                }
            }
        ' 2>/dev/null || true)

        in_exec_pt() {
            _chk="$1"
            [ -n "$exec_bounds" ] || return 0
            while IFS=' ' read -r _s _e; do
                [ -n "${_s:-}" ] || continue
                if [ "$_chk" -ge "$_s" ] && [ "$_chk" -lt "$_e" ]; then
                    return 0
                fi
            done <<BOUNDS_EOF
$exec_bounds
BOUNDS_EOF
            return 1
        }

        o1=-1; o2=-1; o3=-1
        if [ "$(printf 'ab\n' | LC_ALL=C grep -Fabo 'b' 2>/dev/null || true)" != "1:b" ]; then
            fb=$("$HELPER" find-sigs "$bin_p" 2>/dev/null || printf '-1 -1 -1')
            set -- $fb
            printf '%s %s %s\n' "${1:--1}" "${2:--1}" "${3:--1}"
            return 0
        fi
        p1=$(printf '\110\071\312\164\057\125\110\211\345\110\211\320\110\203\070\002')
        p2=$(printf '\203\377\003\164\005\203\377\005')
        p3=$(printf '\110\071\321\164\031\125\110\211\345\110\143\367\061\300\110\071\061')

        set -f; for hit in $(LC_ALL=C grep -Fabo "$p1" "$bin_p" 2>/dev/null | cut -d: -f1 || true); do
            [ "$hit" -ge 14 ] || continue
            cand=$((hit - 14))
            in_exec_pt "$cand" || continue
            ok=$(dd if="$bin_p" bs=1 skip="$cand" count=14 2>/dev/null | od -v -An -tu1 | awk '
                { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
                function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
                END {
                    if (n == 14 && b[0] == 72 && b[1] == 139 && b[2] == 21 && b[7] == 72 && b[8] == 139 && b[9] == 13 && u32(10) == u32(3) + 1) print 1
                    else print 0
                }
            ' 2>/dev/null || printf '0')
            if [ "$ok" = "1" ]; then o1="$cand"; break; fi
        done; set +f

        set -f
        for hit in $(LC_ALL=C grep -Fabo -- "$p2" "$bin_p" 2>/dev/null | cut -d: -f1 || true); do
            [ "$hit" -ge 40 ] || continue
            in_exec_pt "$hit" || continue
            back=$(dd if="$bin_p" bs=1 skip=$((hit - 40)) count=40 2>/dev/null | od -v -An -tu1 | awk -v base=$((hit - 40)) '
                { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
                END {
                    for (k = n - 16; k >= 0; k--) {
                        if (b[k] == 85 && b[k+1] == 72 && b[k+2] == 137 && b[k+3] == 229 &&
                            b[k+4] == 72 && (b[k+5] == 129 || b[k+5] == 131) && b[k+6] == 236) {
                            printf "%.0f\n", base + k
                            exit 0
                        }
                    }
                }
            ' 2>/dev/null || true)
            if [ -n "$back" ]; then o2="$back"; break; fi
        done

        for hit in $(LC_ALL=C grep -Fabo -- "$p3" "$bin_p" 2>/dev/null | cut -d: -f1 || true); do
            [ "$hit" -ge 14 ] || continue
            cand=$((hit - 14))
            in_exec_pt "$cand" || continue
            ok=$(dd if="$bin_p" bs=1 skip="$cand" count=14 2>/dev/null | od -v -An -tu1 | awk '
                { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
                function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
                END {
                    if (n == 14 && b[0] == 72 && b[1] == 139 && b[2] == 13 && b[7] == 72 && b[8] == 139 && b[9] == 21 && u32(10) == u32(3) + 1) print 1
                    else print 0
                }
            ' 2>/dev/null || printf '0')
            if [ "$ok" = "1" ]; then o3="$cand"; break; fi
        done
        set +f

        if [ "$o1" = "-1" ] || [ "$o2" = "-1" ] || [ "$o3" = "-1" ]; then
            fb=$("$HELPER" find-sigs "$bin_p" 2>/dev/null || printf '-1 -1 -1')
            set -f
            set -- $fb
            set +f
            [ "$o1" = "-1" ] && o1="${1:--1}"
            [ "$o2" = "-1" ] && o2="${2:--1}"
            [ "$o3" = "-1" ] && o3="${3:--1}"
        fi
        printf '%s %s %s\n' "$o1" "$o2" "$o3"
    }

    attach_and_patch_btadapterd() {
        current_pid=""
        for cmd_path in /proc/[0-9]*/cmdline; do
            [ -r "$cmd_path" ] || continue
            cand_pid=${cmd_path#/proc/}
            cand_pid=${cand_pid%/cmdline}
            exe_p=$(readlink "/proc/${cand_pid}/exe" 2>/dev/null || true)
            [ "$exe_p" = "/usr/bin/btadapterd" ] || continue
            tfd=$("$HELPER" user-op "$cand_pid" -1 2>/dev/null || true)
            [ -n "$tfd" ] || continue
            current_pid="$cand_pid"
            if ! is_pid_patched "$cand_pid"; then
                base_hex=$(awk '
                    function hex2dec(s,    i, k, v) {
                        s = tolower(s); v = 0
                        for (i = 1; i <= length(s); i++) {
                            k = index("0123456789abcdef", substr(s, i, 1)) - 1
                            if (k < 0) return -1
                            v = v * 16 + k
                        }
                        return v
                    }
                    $6 == "/usr/bin/btadapterd" && $2 == "r-xp" {
                        split($1, a, "-")
                        st = hex2dec(a[1]); off = hex2dec($3)
                        if (st >= 0 && off >= 0 && st >= off) {
                            bias = st - off
                            hi = int(bias / 4294967296); lo = bias - hi * 4294967296
                            if (hi > 0) printf "%x%08x\n", hi, lo
                            else printf "%x\n", lo
                            exit
                        }
                    }
                ' "/proc/${cand_pid}/maps" 2>/dev/null || true)
                set -f
                set -- $SIG_OFFS
                set +f
                sig_o1="${1:--1}"; sig_o2="${2:--1}"; sig_o3="${3:--1}"
                case "${sig_o1}:${sig_o2}:${sig_o3}" in
                    -1:-1:-1)
                        printf 'WARNING: No matching WBS signatures found in /usr/bin/btadapterd; skipping RAM patch\n'
                        ;;
                    *)
                        if [ -n "$base_hex" ]; then
                            if "$HELPER" patch-mem "/proc/${cand_pid}/mem" "0x${base_hex}" "$sig_o1" "$sig_o2" "$sig_o3" 2>/dev/null; then
                                patched_pids="${patched_pids} ${cand_pid}"
                                printf 'Patched WBS & packet size in RAM for btadapterd PID %s (offs=%s,%s,%s)
' "$cand_pid" "$sig_o1" "$sig_o2" "$sig_o3"
                            else
                                printf 'RAM patch failed for PID %s
' "$cand_pid"
                            fi
                        fi
                        ;;
                esac
            fi
            printf 'Attached to btadapterd PID %s FD %s
' "$cand_pid" "$tfd"
            return 0
        done
        return 1
    }

    has_sco_handle() {
        case " $sco_handles " in
            *" $1 "*) return 0 ;;
            *) return 1 ;;
        esac
    }

    add_sco_handle() {
        has_sco_handle "$1" || sco_handles="${sco_handles} $1"
    }

    del_sco_handle() {
        new_list=""
        for h in $sco_handles; do
            [ "$h" = "$1" ] || new_list="${new_list:+${new_list} }$h"
        done
        sco_handles="$new_list"
    }

    SIG_OFFS=$(resolve_btadapterd_sigs /usr/bin/btadapterd 2>/dev/null || printf '-1 -1 -1')
    patched_pids=""
    checked_early_nb_mic=0
    set_bt_usb_power "auto"

    BT_RUN_DIR=$(mktemp -d /run/.x1607ca-bt.XXXXXX)
    [ -n "$BT_RUN_DIR" ] && [ -d "$BT_RUN_DIR" ] && chmod 0700 "$BT_RUN_DIR" || exit 1
    BT_FIFO="${BT_RUN_DIR}/mon.fifo"
    mkfifo -m 0600 "$BT_FIFO" || { rm -rf -- "$BT_RUN_DIR" 2>/dev/null || true; exit 1; }
    mon_pid=""
    bt_cleanup() {
        [ -n "${mon_pid:-}" ] && kill "$mon_pid" 2>/dev/null || true
        rm -rf -- "$BT_RUN_DIR" "$SCO_LOCK" 2>/dev/null || true
    }
    trap bt_cleanup EXIT
    trap 'trap - EXIT INT TERM HUP; bt_cleanup; exit 0' INT TERM HUP

    while true; do
        [ -p "$BT_FIFO" ] || break
        current_pid=""
        sco_handles=""
        "$HELPER" monitor > "$BT_FIFO" 2>/dev/null &
        mon_pid=$!

        while IFS=' ' read -r ev a1 a2 a3; do
            case "$ev" in
                READY)
                    attach_and_patch_btadapterd || true
                    if [ -n "$current_pid" ] && [ "$checked_early_nb_mic" -eq 0 ]; then
                        checked_early_nb_mic=1
                        if /usr/bin/cras_test_client --dump_server_info 2>/dev/null | awk '/BLUETOOTH_NB_MIC/{f=1} END{exit !f}'; then
                            printf 'Detected early BLUETOOTH_NB_MIC node; restarting btadapterd to apply WBS...\n'
                            current_pid=""
                            /sbin/initctl stop btadapterd INDEX=0 2>/dev/null || true
                            sleep 1
                            /sbin/initctl start btadapterd INDEX=0 2>/dev/null || true
                        fi
                    fi
                    ;;
                TICK)
                    if [ -z "$current_pid" ] || [ ! -d "/proc/${current_pid}" ]; then
                        attach_and_patch_btadapterd || true
                    fi
                    if [ -n "$current_pid" ] && [ "$checked_early_nb_mic" -eq 0 ]; then
                        checked_early_nb_mic=1
                        if /usr/bin/cras_test_client --dump_server_info 2>/dev/null | awk '/BLUETOOTH_NB_MIC/{f=1} END{exit !f}'; then
                            printf 'Detected early BLUETOOTH_NB_MIC node; restarting btadapterd to apply WBS...\n'
                            current_pid=""
                            /sbin/initctl stop btadapterd INDEX=0 2>/dev/null || true
                            sleep 1
                            /sbin/initctl start btadapterd INDEX=0 2>/dev/null || true
                        fi
                    fi
                    ;;
                RESET)
                    sco_handles=""
                    set_bt_usb_power "auto"
                    attach_and_patch_btadapterd || true
                    ;;
                ESCO)
                    st="${a1:-1}"
                    hdl="${a2:-0}"
                    air="${a3:-0}"
                    case "${st}:${air}" in ''|*|*[!0-9:]*)
                        case "$st" in ''|*[!0-9]*) continue ;; esac
                        case "$air" in ''|*[!0-9]*) air=0 ;; esac
                        ;;
                    esac
                    printf 'eSCO Connect Complete: status=0x%02x handle=%s air_mode=0x%02x\n' "$st" "$hdl" "$air"
                    if [ "$st" -eq 0 ]; then
                        add_sco_handle "$hdl"
                        set_bt_usb_power "on"
                        if [ -z "$current_pid" ] || [ ! -d "/proc/${current_pid}" ]; then
                            attach_and_patch_btadapterd || true
                        fi
                        if [ -n "$current_pid" ]; then
                            if [ "$air" -eq 3 ]; then
                                switch_usb_altsetting "$current_pid" 6 || switch_usb_altsetting "$current_pid" 2 || true
                            else
                                switch_usb_altsetting "$current_pid" 2 || true
                            fi
                        fi
                    fi
                    ;;
                DISC)
                    hdl="${a1:-0}"
                    if has_sco_handle "$hdl"; then
                        del_sco_handle "$hdl"
                        if [ -z "$sco_handles" ]; then
                            if [ -n "$current_pid" ]; then
                                switch_usb_altsetting "$current_pid" 0 || true
                            fi
                            set_bt_usb_power "auto"
                        fi
                    fi
                    ;;
            esac
        done < "$BT_FIFO"

        wait "$mon_pid" 2>/dev/null || true
        mon_pid=""
        sleep 1
    done
end script
EOF
then
    set_selinux_ctx "$TMP_FILE" "$REF_INIT" "u:object_r:cros_conf_file:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/etc/init/x1607ca-bt.conf"; then
        TMP_FILE=""
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 4
    fi
else
    rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err 4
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
            set_selinux_ctx "$TMP_FILE" "$BTADAPTERD_CONF" "u:object_r:cros_conf_file:s0"
            if mv -f -- "$TMP_FILE" "$BTADAPTERD_CONF"; then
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

if [ "$LIVE" -eq 1 ]; then
    if [ ! -L /sys/module/btusb/parameters/enable_autosuspend ] && [ -w /sys/module/btusb/parameters/enable_autosuspend ]; then
        printf 'N\n' > /sys/module/btusb/parameters/enable_autosuspend 2>/dev/null || true
    fi
    udevadm control --reload-rules 2>/dev/null || true
    udevadm trigger --subsystem-match=usb --attr-match=idVendor=8087 --attr-match=idProduct=0026 2>/dev/null || true
    initctl reload-configuration 2>/dev/null || true
    stop x1607ca-bt 2>/dev/null || true
    start x1607ca-bt 2>/dev/null || true
fi

exit "$ret"
