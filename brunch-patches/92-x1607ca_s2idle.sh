#!/bin/sh
# Configure Arrow/Lunar Lake s2idle, runtime PM, USB wakeup, and D3hot daemon in pure POSIX sh.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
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
        chcon --reference="$ref" "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr --only-values -n security.selinux "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -n security.selinux -v "$ref_ctx" "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
}

write_atomic_file() {
    dst="$1"
    mode="$2"
    content="$3"
    ctx="$4"
    ref="$5"
    [ ! -L "$dst" ] || return 1
    dst_dir=$(dirname -- "$dst")
    dst_base=$(basename -- "$dst")
    TMP_FILE=$(mktemp "${dst_dir}/.${dst_base}.tmp.XXXXXX")
    printf '%s\n' "$content" > "$TMP_FILE"
    chmod "$mode" "$TMP_FILE"
    mv -f "$TMP_FILE" "$dst"
    TMP_FILE=""
    set_selinux_ctx "$dst" "$ref" "$ctx"
    return 0
}

REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
REF_BIN="${ROOT}/usr/bin/mawk"
[ -f "$REF_BIN" ] || REF_BIN="${ROOT}/bin/sh"

if [ -d "${ROOT}/usr/share/power_manager" ]; then
    for pm_dir in "${ROOT}/usr/share/power_manager" "${ROOT}/usr/share/power_manager/board_specific"; do
        [ -d "$pm_dir" ] && [ ! -L "$pm_dir" ] || continue
        write_atomic_file "${pm_dir}/suspend_to_idle" 0644 "1" "u:object_r:cros_system_file:s0" "" || mark_err 1
        write_atomic_file "${pm_dir}/suspend_mode" 0644 "s2idle" "u:object_r:cros_system_file:s0" "" || mark_err 1
        write_atomic_file "${pm_dir}/use_lid" 0644 "1" "u:object_r:cros_system_file:s0" "" || mark_err 1
        write_atomic_file "${pm_dir}/ignore_external_policy" 0644 "1" "u:object_r:cros_system_file:s0" "" || mark_err 1
    done
fi

BTUSB_MODPROBE="${ROOT}/etc/modprobe.d/99-x1607ca-btusb.conf"
if [ -f "$BTUSB_MODPROBE" ] && [ ! -L "$BTUSB_MODPROBE" ]; then
    TMP_FILE=$(mktemp "${ROOT}/etc/modprobe.d/.99-x1607ca-btusb.conf.tmp.XXXXXX")
    if sed 's/enable_autosuspend=0/enable_autosuspend=1/g' "$BTUSB_MODPROBE" > "$TMP_FILE" && \
       chmod 0644 "$TMP_FILE" && mv -f "$TMP_FILE" "$BTUSB_MODPROBE"; then
        TMP_FILE=""
        set_selinux_ctx "$BTUSB_MODPROBE" "" "u:object_r:cros_conf_file:s0"
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
    fi
fi

mkdir -p "${ROOT}/usr/sbin" "${ROOT}/etc/init"
DAEMON_BIN="${ROOT}/usr/sbin/lnl-s2idle-daemon"
TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.lnl-s2idle-daemon.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'DAEMON_EOF' && chmod 0755 "$TMP_FILE" && mv -f "$TMP_FILE" "$DAEMON_BIN"
#!/bin/sh
# Pure POSIX sh s2idle / runtime PM / PCI D3hot helper daemon.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

SYSFS="${S2IDLE_SYSFS:-/sys}"
DEBUGFS="${S2IDLE_DEBUGFS:-/sys/kernel/debug}"
BT_SCO_LOCK="${S2IDLE_SCO_LOCK:-/run/x1607ca-bt-sco.active}"

UNBOUND_BDFS="0000:00:08.0 0000:00:0a.0 0000:00:14.2"
LTR_FALLBACK_INDICES="3 4 6 9 10 11 12 15 17 21 22 24 31 32 34 37 38 39 40"

d3_verified=""

is_d3_verified() {
    case " $d3_verified " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

mark_d3_verified() {
    is_d3_verified "$1" || d3_verified="${d3_verified:+${d3_verified} }$1"
}

_CR=$(printf '\r')
_sval=""

read_sysfs_var() {
    _sval=""
    [ -r "$1" ] || return 0
    IFS= read -r _sval < "$1" 2>/dev/null || true
    _sval=${_sval%"$_CR"}
    _sval=${_sval#"${_sval%%[![:space:]]*}"}
    _sval=${_sval%"${_sval##*[![:space:]]}"}
    return 0
}

read_sysfs() {
    read_sysfs_var "$1"
    printf '%s' "$_sval"
}

write_sysfs() {
    [ -e "$1" ] || return 0
    printf '%s' "$2" > "$1" 2>/dev/null || true
    return 0
}

is_usb_hid() {
    dev_path="$1"
    base=${dev_path##*/}
    case "$base" in
        *:*|usb*) return 1 ;;
    esac
    read_sysfs_var "${dev_path}/bDeviceClass"
    [ "$_sval" = "03" ] && return 0
    for intf in "${dev_path}:"*; do
        [ -e "$intf" ] || continue
        read_sysfs_var "${intf}/bInterfaceClass"
        [ "$_sval" = "03" ] && return 0
        if [ -L "${intf}/driver" ]; then
            drv_target=$(readlink "${intf}/driver" 2>/dev/null || true)
            case "${drv_target##*/}" in
                usbhid|usbkbd|usbmouse|xpad) return 0 ;;
            esac
        fi
        for hid_sub in "${intf}/0003:"*; do
            [ -e "$hid_sub" ] && return 0
        done
    done
    return 1
}

configure_usb_pm() {
    for u in "${SYSFS}/bus/usb/devices/"*; do
        [ -d "$u" ] || continue
        base=${u##*/}
        case "$base" in *:*) continue ;; esac
        ctrl_path="${u}/power/control"
        [ -e "$ctrl_path" ] || continue
        read_sysfs_var "${u}/idVendor"; vid="$_sval"
        case "$vid" in *[A-Z]*) vid=$(printf '%s' "$vid" | tr '[:upper:]' '[:lower:]') ;; esac
        read_sysfs_var "${u}/idProduct"; pid="$_sval"
        case "$pid" in *[A-Z]*) pid=$(printf '%s' "$pid" | tr '[:upper:]' '[:lower:]') ;; esac
        wake_path="${u}/power/wakeup"
        if { [ "$vid" = "8087" ] && [ "$pid" = "0026" ]; } || { [ "$vid" = "3277" ] && [ "$pid" = "0018" ]; }; then
            if [ -e "$wake_path" ]; then
                read_sysfs_var "$wake_path"
                [ "$_sval" = "enabled" ] && write_sysfs "$wake_path" "disabled"
            fi
        fi
        if [ "$vid" = "8087" ] && [ "$pid" = "0026" ]; then
            bt_sco_active=0
            if [ -f "$BT_SCO_LOCK" ]; then
                bt_sco_active=1
            else
                for alt_path in "${u}/"*:1.1/bAlternateSetting; do
                    [ -r "$alt_path" ] || continue
                    read_sysfs_var "$alt_path"
                    if [ -n "$_sval" ] && [ "$_sval" != "0" ]; then bt_sco_active=1; break; fi
                done
            fi
            if [ "$bt_sco_active" -eq 1 ]; then
                read_sysfs_var "$ctrl_path"
                [ "$_sval" != "on" ] && write_sysfs "$ctrl_path" "on"
                continue
            fi
        fi
        delay_path="${u}/power/autosuspend_delay_ms"
        if is_usb_hid "$u"; then
            read_sysfs_var "$ctrl_path"
            [ "$_sval" != "on" ] && write_sysfs "$ctrl_path" "on"
            if [ -e "$wake_path" ]; then
                read_sysfs_var "$wake_path"
                [ "$_sval" = "disabled" ] && write_sysfs "$wake_path" "enabled"
            fi
        else
            if [ -e "$delay_path" ]; then
                read_sysfs_var "$delay_path"
                case "$_sval" in
                    -[0-9]*)
                        case "$base" in
                            usb*) write_sysfs "$delay_path" "0" ;;
                            *) write_sysfs "$delay_path" "2000" ;;
                        esac ;;
                esac
            fi
            read_sysfs_var "$ctrl_path"
            [ "$_sval" != "auto" ] && write_sysfs "$ctrl_path" "auto"
        fi
    done
    return 0
}

force_d3hot() {
    bdf="$1"
    dev_dir="${SYSFS}/bus/pci/devices/${bdf}"
    [ -d "$dev_dir" ] || return 0
    read_sysfs_var "${dev_dir}/vendor"
    [ "$_sval" = "0x8086" ] || return 0
    read_sysfs_var "${dev_dir}/class"
    case "$_sval" in
        0x0880*|0x1180*|0x0500*) ;;
        *) return 0 ;;
    esac
    drv_path="${dev_dir}/driver"
    if [ -e "${drv_path}/unbind" ]; then
        write_sysfs "${drv_path}/unbind" "$bdf"
    fi
    ctrl_path="${dev_dir}/power/control"
    if [ -e "$ctrl_path" ]; then
        read_sysfs_var "$ctrl_path"
        [ "$_sval" != "auto" ] && write_sysfs "$ctrl_path" "auto"
    fi
    [ ! -e "$drv_path" ] || return 0
    read_sysfs_var "${dev_dir}/power_state"
    if [ "$_sval" != "D0" ]; then
        mark_d3_verified "$bdf"
        return 0
    fi
    cfg_path="${dev_dir}/config"
    if [ ! -r "$cfg_path" ] || [ ! -w "$cfg_path" ]; then
        return 0
    fi

    ops=$(dd if="$cfg_path" bs=256 count=1 2>/dev/null | od -v -An -tu1 -w16 | awk '
        {
            for (i = 1; i <= NF; i++) { b[n++] = $i + 0 }
        }
        END {
            if (n < 64) exit 0
            cmd_lo = b[4]; cmd_hi = b[5]
            if ((cmd_lo % 8) != 0) {
                new_cmd_lo = cmd_lo - (cmd_lo % 8)
                printf "2 %d %d\n", new_cmd_lo, cmd_hi
            }
            if (int(b[6] / 16) % 2 == 1) {
                cap_ptr = b[52] - (b[52] % 4)
                steps = 0
                while (cap_ptr >= 64 && cap_ptr + 6 <= n && steps < 48) {
                    steps++
                    cap_id = b[cap_ptr]
                    next_ptr = b[cap_ptr + 1] - (b[cap_ptr + 1] % 4)
                    if (cap_id == 1) {
                        pm_lo = b[cap_ptr + 4]
                        pm_hi = b[cap_ptr + 5]
                        if ((pm_lo % 4) != 3) {
                            new_pm_lo = pm_lo - (pm_lo % 4) + 3
                            printf "%d %d %d\n", int((cap_ptr + 4) / 2), new_pm_lo, pm_hi
                        }
                        break
                    }
                    cap_ptr = next_ptr
                }
            }
        }
    ' 2>/dev/null || true)

    if [ -z "$ops" ]; then
        mark_d3_verified "$bdf"
        return 0
    fi
    printf '%s\n' "$ops" | while read -r word_off lo_byte hi_byte; do
        [ -n "${word_off:-}" ] || continue
        oct_lo=$(printf '%03o' "$lo_byte")
        oct_hi=$(printf '%03o' "$hi_byte")
        printf "\\${oct_lo}\\${oct_hi}" | dd of="$cfg_path" bs=2 seek="$word_off" count=1 conv=notrunc status=none 2>/dev/null || true
    done
    mark_d3_verified "$bdf"
    return 0
}

apply_all() {
    write_sysfs "${SYSFS}/module/pcie_aspm/parameters/policy" "powersupersave"
    for nvme_d3 in "${SYSFS}"/class/nvme/nvme*/device/d3cold_allowed; do
        [ -e "$nvme_d3" ] && write_sysfs "$nvme_d3" "0"
    done
    write_sysfs "${SYSFS}/module/usbcore/parameters/autosuspend" "2"
    write_sysfs "${SYSFS}/module/snd_hda_intel/parameters/power_save" "1"

    for lat in \
        "${SYSFS}"/class/nvme/nvme*/default_ps_max_latency_us \
        "${SYSFS}"/class/nvme/nvme*/power/default_ps_max_latency_us \
        "${SYSFS}/module/nvme_core/parameters/default_ps_max_latency_us"
    do
        if [ -e "$lat" ]; then
            write_sysfs "$lat" "100000"
        fi
    done

    if command -v iw >/dev/null 2>&1; then
        for phy in "${SYSFS}/class/ieee80211/"*; do
            if [ -e "$phy" ]; then
                iw "${phy##*/}" wowlan enable disconnect >/dev/null 2>&1 || true
            fi
        done
    fi

    configure_usb_pm

    for ctrl in \
        "${SYSFS}"/bus/pci/devices/*/power/control \
        "${SYSFS}"/bus/i2c/devices/*/power/control \
        "${SYSFS}"/bus/mei/devices/*/power/control \
        "${SYSFS}"/bus/platform/devices/*/power/control \
        "${SYSFS}"/class/sound/card*/power/control
    do
        [ -e "$ctrl" ] || continue
        read_sysfs_var "$ctrl"
        if [ "$_sval" != "auto" ]; then
            write_sysfs "$ctrl" "auto"
        fi
    done

    set -f
    for bdf in $UNBOUND_BDFS; do
        force_d3hot "$bdf"
    done
    set +f
    return 0
}

resolve_ltr_indices() {
    if [ -r "${DEBUGFS}/pmc_core/ltr_show" ]; then
        awk '
            $1 ~ /^[0-9]+$/ && $2 ~ /^PMC[0-9]+:(GIGABIT_ETHERNET|XHCI|ME|HD_AUDIO|CNV|LPSS|SOUTHPORT_D|ESPI|ISH|THC0|THC1|ESE)$/ {
                out = (out == "" ? $1 : out " " $1)
            }
            END { if (out != "") print out }
        ' "${DEBUGFS}/pmc_core/ltr_show" 2>/dev/null || true
    fi
}

apply_ltr_ignore() {
    write_sysfs "${SYSFS}/module/intel_pmc_core/parameters/ltr_ignore_all_suspend" "N"
    ltr_list=$(resolve_ltr_indices)
    [ -n "$ltr_list" ] || ltr_list="$LTR_FALLBACK_INDICES"
    set -f
    for idx in $ltr_list; do
        write_sysfs "${DEBUGFS}/pmc_core/ltr_ignore" "$idx"
    done
    set +f
    return 0
}

if [ "${1:-}" = "--once" ]; then
    apply_ltr_ignore
    apply_all
    exit 0
fi

wait_cnt=0
while [ "$wait_cnt" -lt 60 ]; do
    [ -e "${DEBUGFS}/pmc_core/ltr_ignore" ] && break
    wait_cnt=$((wait_cnt + 1))
    sleep 1
done

apply_ltr_ignore

pass=0
while [ "$pass" -lt 4 ]; do
    apply_all
    pass=$((pass + 1))
    sleep 2
done

EV_DIR=$(mktemp -d /run/.lnl-s2idle-ev.XXXXXX)
chmod 0700 "$EV_DIR"
EV_FIFO="${EV_DIR}/events.fifo"
mkfifo -m 0600 "$EV_FIFO"

udev_pid=""
dbus_pid=""
tick_pid=""
s2_cleanup() {
    if [ -n "${tick_pid:-}" ]; then
        pkill -P "$tick_pid" 2>/dev/null || true
        kill "$tick_pid" 2>/dev/null || true
    fi
    for cpid in "${udev_pid:-}" "${dbus_pid:-}"; do
        [ -n "$cpid" ] && kill "$cpid" 2>/dev/null || true
    done
    rm -rf -- "$EV_DIR" 2>/dev/null || true
}
trap 's2_cleanup' EXIT
trap 'trap - EXIT INT TERM; s2_cleanup; exit 0' INT TERM

exec 8<>"$EV_FIFO"

if command -v udevadm >/dev/null 2>&1; then
    udevadm monitor --udev --subsystem-match=usb >&8 2>/dev/null &
    udev_pid=$!
fi

if command -v dbus-monitor >/dev/null 2>&1; then
    dbus-monitor --system "type='signal',interface='org.chromium.PowerManager',member='SuspendDone'" >&8 2>/dev/null &
    dbus_pid=$!
fi

(
    while sleep 60; do
        printf 'TICK\n'
    done
) >&8 2>/dev/null &
tick_pid=$!

read_sysfs_var "${SYSFS}/power/suspend_stats/success"
last_susp="$_sval"
while IFS= read -r ev <&8; do
    case "$ev" in
        UDEV*" add "*|UDEV*" bind "*|USB)
            configure_usb_pm
            ;;
        *member=SuspendDone*|RESUME)
            d3_verified=""
            apply_all
            read_sysfs_var "${SYSFS}/power/suspend_stats/success"
            last_susp="$_sval"
            ;;
        TICK)
            read_sysfs_var "${SYSFS}/power/suspend_stats/success"
            cur_susp="$_sval"
            if [ "$cur_susp" != "$last_susp" ]; then
                d3_verified=""
                apply_all
                last_susp="$cur_susp"
                continue
            fi
            set -f
            for bdf in $UNBOUND_BDFS; do
                is_d3_verified "$bdf" && continue
                read_sysfs_var "${SYSFS}/bus/pci/devices/${bdf}/power_state"
                if [ "$_sval" = "D0" ]; then
                    force_d3hot "$bdf"
                else
                    mark_d3_verified "$bdf"
                fi
            done
            set +f
            ;;
    esac
done
DAEMON_EOF
then
    TMP_FILE=""
    set_selinux_ctx "$DAEMON_BIN" "$REF_BIN" "u:object_r:cros_system_file:s0"
else
    mark_err 2
fi

rm -f -- "${ROOT}/etc/init/lnl-runtime-pm.conf"
UPSTART_CONF="${ROOT}/etc/init/lnl-s2idle.conf"
TMP_FILE=$(mktemp "${ROOT}/etc/init/.lnl-s2idle.conf.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'EOF' && chmod 0644 "$TMP_FILE" && mv -f "$TMP_FILE" "$UPSTART_CONF"
description "Arrow Lake s2idle, Runtime PC8, Package C10, and ACPI wakeup daemon"
author "brunch-arl-lnl"

start on starting powerd
stop on stopping powerd
respawn
respawn limit 10 30

env PATH="/usr/sbin:/usr/bin:/sbin:/bin"

pre-start script
    set +e
    [ -w /sys/power/mem_sleep ] && printf 's2idle\n' > /sys/power/mem_sleep 2>/dev/null || true
    [ -w /sys/power/pm_test ] && printf 'none\n' > /sys/power/pm_test 2>/dev/null || true
    [ -w /sys/power/pm_trace ] && printf '0\n' > /sys/power/pm_trace 2>/dev/null || true

    if [ -r /proc/acpi/wakeup ] && [ -w /proc/acpi/wakeup ]; then
        if grep -q "^RP10[[:space:]].*\*enabled" /proc/acpi/wakeup; then
            printf 'RP10\n' > /proc/acpi/wakeup 2>/dev/null || true
        fi
        for dev in XHCI TXHC CNVW LID0; do
            if grep -q "^${dev}[[:space:]].*\*disabled" /proc/acpi/wakeup; then
                printf '%s\n' "$dev" > /proc/acpi/wakeup 2>/dev/null || true
            fi
        done
    fi

    if command -v iw >/dev/null 2>&1; then
        for phy in /sys/class/ieee80211/*; do
            [ -e "$phy" ] && iw "${phy##*/}" wowlan enable disconnect 2>/dev/null || true
        done
    fi

    if [ ! -L /var/lib/power_manager ]; then
        mkdir -p /var/lib/power_manager
        chmod 0755 /var/lib/power_manager
        for kv in "suspend_to_idle:1" "suspend_mode:s2idle" "use_lid:1" "ignore_external_policy:1"; do
            k=${kv%%:*}
            v=${kv#*:}
            dst="/var/lib/power_manager/${k}"
            [ ! -L "$dst" ] || continue
            tmp_pm=$(mktemp "/var/lib/power_manager/.${k}.tmp.XXXXXX")
            printf '%s\n' "$v" > "$tmp_pm" && chmod 0644 "$tmp_pm" && mv -f "$tmp_pm" "$dst" || rm -f -- "$tmp_pm"
        done
        restorecon -R /var/lib/power_manager 2>/dev/null || true
    fi
end script

exec /usr/sbin/lnl-s2idle-daemon
EOF
then
    TMP_FILE=""
    set_selinux_ctx "$UPSTART_CONF" "$REF_INIT" "u:object_r:cros_conf_file:s0"
else
    mark_err 4
fi

if [ "$LIVE" -eq 1 ]; then
    udevadm control --reload-rules 2>/dev/null || true
    udevadm trigger --subsystem-match=usb --subsystem-match=input 2>/dev/null || true
    initctl reload-configuration 2>/dev/null || true
    stop lnl-s2idle 2>/dev/null || true
    start lnl-s2idle 2>/dev/null || true
fi

exit "$ret"
