#!/bin/sh
# 64-hw-power-and-tuning.sh
# Consolidated power management, s2idle, ASUS thermal/EPP profile daemon,
# battery charge limit (80%), NVMe/SSD I/O scheduler, BBR/VM sysctls, zram zstd,
# and read-only x1607ca-healthcheck diagnostic tool.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

ACTION="apply"
OPTIONS=""
for _arg in "$@"; do
    case "$_arg" in
        --test) ACTION="test" ;;
        --*) ;;
        *) [ -z "$OPTIONS" ] && OPTIONS="$_arg" ;;
    esac
done

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    if [ -z "$ROOT" ] || [ "$TARGET_ROOT" = "/" ]; then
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

PROC_ROOT="${BRUNCH_PROC:-/proc}"
KMSG_DEV="${BRUNCH_KMSG:-/dev/kmsg}"
SYSFS_ROOT="${BRUNCH_SYSFS:-/sys}"

ret=0
mark_err() { ret=$((ret | $1)); }

WORK_DIR=""
STAGING_TMP=""
REMOUNTED_RO=0

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

cleanup() {
    if [ -n "${STAGING_TMP:-}" ] && [ -e "$STAGING_TMP" ]; then
        run_priv rm -f -- "$STAGING_TMP" 2>/dev/null || true
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
    if [ "${REMOUNTED_RO:-0}" -eq 1 ]; then
        run_priv sync 2>/dev/null || true
        run_priv mount -o remount,ro / 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch64-power.XXXXXX)
        chmod 0700 -- "$WORK_DIR"
    fi
}

log_kmsg() {
    if [ -w "$KMSG_DEV" ]; then
        printf '%s\n' "$1" > "$KMSG_DEV" 2>/dev/null || true
    fi
    return 0
}

restore_selinux() {
    _rs_dst="$1"
    _rs_ref="$2"
    _rs_ctx="$3"
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h --reference="$_rs_ref" -- "$_rs_dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h -- "$_rs_ctx" "$_rs_dst" 2>/dev/null && return 0
    fi
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        _rs_rctx=$(getfattr -h --only-values -n security.selinux -- "$_rs_ref" 2>/dev/null || true)
        if [ -n "$_rs_rctx" ]; then
            run_priv setfattr -h -n security.selinux -v "$_rs_rctx" -- "$_rs_dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -h -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || \
        run_priv setfattr -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || true
    fi
    return 0
}

ensure_dir_ctx() {
    dir_p="$1"
    ref_p="$2"
    ctx_p="$3"
    if [ -L "$dir_p" ]; then
        printf 'ERROR: Refusing symlink directory %s\n' "$dir_p" >&2
        exit 1
    fi
    if [ ! -d "$dir_p" ]; then
        ( ensure_dir_ctx "$(dirname -- "$dir_p")" "$ref_p" "$ctx_p" ) || exit 1
        run_priv mkdir -p -m 0755 -- "$dir_p"
        run_priv chown 0:0 -- "$dir_p"
        restore_selinux "$dir_p" "$ref_p" "$ctx_p"
    fi
}

install_from_file() {
    _iff_src="$1"
    _iff_dst="$2"
    _iff_mode="$3"
    _iff_ref="$4"
    _iff_ctx="$5"
    _iff_dref="${6:-$_iff_ref}"
    _iff_dctx="${7:-$_iff_ctx}"
    if [ -L "$_iff_dst" ] || [ -d "$_iff_dst" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$_iff_dst" >&2
        return 1
    fi
    d_dir=$(dirname -- "$_iff_dst")
    d_base=$(basename -- "$_iff_dst")
    ensure_dir_ctx "$d_dir" "$_iff_dref" "$_iff_dctx"
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$_iff_src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$_iff_mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$_iff_ref" "$_iff_ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_iff_dst"
    STAGING_TMP=""
}

write_atomic_text() {
    _wat_dst="$1"
    _wat_mode="$2"
    _wat_content="$3"
    _wat_ref="$4"
    _wat_ctx="$5"
    _wat_dref="${6:-$_wat_ref}"
    _wat_dctx="${7:-$_wat_ctx}"
    ensure_workdir
    _wat_tmp="${WORK_DIR}/$(basename -- "$_wat_dst").src"
    printf '%s\n' "$_wat_content" > "$_wat_tmp"
    install_from_file "$_wat_tmp" "$_wat_dst" "$_wat_mode" "$_wat_ref" "$_wat_ctx" "$_wat_dref" "$_wat_dctx"
}

REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"
[ -e "$REF_BIN" ] || REF_BIN=""
REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
[ -f "$REF_INIT" ] || REF_INIT=""
REF_PM="${ROOT}/usr/share/power_manager"
[ -e "$REF_PM" ] || REF_PM=""
REF_UDEV="${ROOT}/lib/udev/rules.d/50-udev-default.rules"
[ -f "$REF_UDEV" ] || REF_UDEV="${ROOT}/lib/udev/rules.d/10-dm.rules"
[ -f "$REF_UDEV" ] || REF_UDEV=""

apply_power_settings() {
    PM_BASE="${ROOT}/usr/share/power_manager"
    if [ -L "$PM_BASE" ]; then
        mark_err 1
        return 1
    fi
    PM_DIR="${PM_BASE}/board_specific"

    case ",${OPTIONS}," in
        *,native_chromebook_image,*)
            ensure_dir_ctx "$PM_DIR" "$REF_PM" "u:object_r:cros_usr_dirs:s0"
            ;;
        *)
            SAVED_LEGACY_PB=""
            if [ -f "${PM_DIR}/legacy_power_button" ] && [ ! -L "${PM_DIR}/legacy_power_button" ]; then
                SAVED_LEGACY_PB=$(head -c 16 "${PM_DIR}/legacy_power_button" 2>/dev/null | tr -cd '0-9' || true)
            fi
            if [ -L "$PM_DIR" ]; then
                run_priv rm -f -- "$PM_DIR"
            elif [ -d "$PM_DIR" ]; then
                run_priv rm -rf -- "$PM_DIR"
            elif [ -e "$PM_DIR" ]; then
                run_priv rm -f -- "$PM_DIR"
            fi
            ensure_dir_ctx "$PM_DIR" "$REF_PM" "u:object_r:cros_usr_dirs:s0"
            write_atomic_text "${PM_DIR}/has_ambient_light_sensor" 0644 "0" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
            write_atomic_text "${PM_DIR}/has_keyboard_backlight" 0644 "0" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
            write_atomic_text "${PM_DIR}/multiple_batteries" 0644 "0" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
            write_atomic_text "${PM_DIR}/low_battery_shutdown_percent" 0644 "4" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
            write_atomic_text "${PM_DIR}/battery_poll_interval_ms" 0644 "60000" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
            write_atomic_text "${PM_DIR}/disable_dark_resume" 0644 "1" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
            if [ -n "$SAVED_LEGACY_PB" ]; then
                write_atomic_text "${PM_DIR}/legacy_power_button" 0644 "$SAVED_LEGACY_PB" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
            fi
            ;;
    esac

    # X1607CA s2idle settings (always layered after board_specific init)
    write_atomic_text "${PM_DIR}/suspend_to_idle" 0644 "1" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
    write_atomic_text "${PM_DIR}/suspend_mode" 0644 "s2idle" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
    write_atomic_text "${PM_DIR}/use_lid" 0644 "1" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
    write_atomic_text "${PM_DIR}/ignore_external_policy" 0644 "1" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
}

apply_s2idle() {
    ensure_workdir
    run_priv rm -f -- "${ROOT}/etc/udev/rules.d/99-lnl-usb-pm.rules" "${ROOT}/etc/udev/rules.d/99-lnl-runtime-pm.rules"
    run_priv rm -f -- "${ROOT}/etc/modprobe.d/lnl-runtime-pm.conf" "${ROOT}/etc/init/lnl-runtime-pm.conf"

    udev_rules='# Disable USB autosuspend on built-in 3277:0018 webcam so it never drops/resets on resume
ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="3277", ATTR{idProduct}=="0018", TEST=="power/control", ATTR{power/control}="on"
# Keep internal I2C touchpad wake enabled and bound
ACTION=="add|change", SUBSYSTEM=="i2c", ATTR{name}=="ASUE120B*", TEST=="power/wakeup", ATTR{power/wakeup}="enabled"'
    write_atomic_text "${ROOT}/lib/udev/rules.d/99-lnl-s2idle.rules" 0644 "$udev_rules" "$REF_UDEV" "u:object_r:cros_system_file:s0" || mark_err 2

    modprobe_conf='options snd_hda_intel power_save=1 power_save_controller=Y
options pcie_aspm policy=powersupersave
options nvme_core default_ps_max_latency_us=100000'
    write_atomic_text "${ROOT}/etc/modprobe.d/lnl-s2idle.conf" 0644 "$modprobe_conf" "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 2

    tmp_s2d="${WORK_DIR}/lnl-s2idle-daemon"
    cat > "$tmp_s2d" <<'DAEMON_EOF'
#!/bin/sh
# Pure POSIX sh s2idle / runtime PM / PCI D3hot helper daemon.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

SYSFS="${S2IDLE_SYSFS:-/sys}"
DEBUGFS="${S2IDLE_DEBUGFS:-/sys/kernel/debug}"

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
    { printf '%s\n' "$2" > "$1"; } 2>/dev/null || true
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
            read_sysfs_var "$ctrl_path"
            [ "$_sval" != "on" ] && write_sysfs "$ctrl_path" "on"
            continue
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

    ops=$(dd if="$cfg_path" bs=256 count=1 2>/dev/null | od -v -An -tu1 | awk '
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
    dd_err=0
    while read -r word_off lo_byte hi_byte; do
        [ -n "${word_off:-}" ] || continue
        oct_lo=$(printf '%03o' "$lo_byte")
        oct_hi=$(printf '%03o' "$hi_byte")
        if ! printf "\\${oct_lo}\\${oct_hi}" | dd of="$cfg_path" bs=2 seek="$word_off" count=1 conv=notrunc 2>/dev/null; then
            dd_err=1
        fi
    done <<OPS_EOF
$ops
OPS_EOF
    if [ "$dd_err" -eq 0 ]; then
        read_sysfs_var "${dev_dir}/power_state"
        if [ "$_sval" != "D0" ]; then
            mark_d3_verified "$bdf"
        fi
    fi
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
    install_from_file "$tmp_s2d" "${ROOT}/usr/sbin/lnl-s2idle-daemon" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" || mark_err 2

    tmp_s2c="${WORK_DIR}/lnl-s2idle.conf"
    cat > "$tmp_s2c" <<'S2CEOF'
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

    if [ -d /var/lib/power_manager ] && [ ! -L /var/lib/power_manager ]; then
        if command -v minijail0 >/dev/null 2>&1 && id power >/dev/null 2>&1; then
            minijail0 -u power -g power -- /bin/sh -c '
                for kv in "suspend_to_idle:1" "suspend_mode:s2idle" "use_lid:1" "ignore_external_policy:1"; do
                    k=${kv%%:*}; v=${kv#*:}; dst="/var/lib/power_manager/${k}"
                    [ ! -L "$dst" ] || continue
                    tmp_pm=$(mktemp "/var/lib/power_manager/.${k}.tmp.XXXXXX") || continue
                    if printf "%s\n" "$v" > "$tmp_pm" && chmod 0644 "$tmp_pm" && mv -f -- "$tmp_pm" "$dst"; then
                        :
                    else
                        rm -f -- "$tmp_pm" 2>/dev/null || true
                    fi
                done
            ' 2>/dev/null || true
        fi
        restorecon -R /var/lib/power_manager 2>/dev/null || true
    fi
end script

exec /usr/sbin/lnl-s2idle-daemon
S2CEOF
    install_from_file "$tmp_s2c" "${ROOT}/etc/init/lnl-s2idle.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 2
}

apply_power_profile_daemon() {
    ensure_workdir
    tmp_pwr="${WORK_DIR}/x1607ca-power"
    cat > "$tmp_pwr" <<'POWER_EOF'
#!/bin/sh
# Event-driven ASUS X1607CA power profile & CPU EPP controller.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

SYSFS="${X1607CA_POWER_SYSFS:-/sys}"
BASE="${X1607CA_POWER_STATE_DIR:-/mnt/stateful_partition/brunch/power-profile}"
MODE_FILE="${X1607CA_POWER_MODE_FILE:-${BASE}/selected_mode}"
LOG_FILE="${X1607CA_POWER_LOG_FILE:-${BASE}/daemon.log}"
RUN_DIR="${X1607CA_POWER_RUN_DIR:-/run}"
PROFILE="${X1607CA_POWER_PROFILE:-${SYSFS}/firmware/acpi/platform_profile}"
CHOICES="${X1607CA_POWER_CHOICES:-${SYSFS}/firmware/acpi/platform_profile_choices}"
if [ ! -e "$PROFILE" ] && [ -e "${SYSFS}/class/platform-profile/platform-profile-0/profile" ]; then
    PROFILE="${SYSFS}/class/platform-profile/platform-profile-0/profile"
    CHOICES="${SYSFS}/class/platform-profile/platform-profile-0/choices"
fi
SUPPLIES="${SYSFS}/class/power_supply"
CPUFREQ="${SYSFS}/devices/system/cpu/cpufreq"
LOCK_FILE="${RUN_DIR}/x1607ca-power-events.lock"
PID_FILE="${RUN_DIR}/x1607ca-power-events.pid"
RESUME_FLAG="${RUN_DIR}/x1607ca-power-resume-watcher"

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1"
}

die() {
    printf 'ERROR: %s\n' "$1" >&2
    exit 1
}

_CR=$(printf '\r')
_rval=""

read_val_var() {
    _rval=""
    [ -r "$1" ] || return 0
    IFS= read -r _rval < "$1" 2>/dev/null || true
    _rval=${_rval%"$_CR"}
    return 0
}

read_val() {
    read_val_var "$1"
    printf '%s' "$_rval"
}

supported_device() {
    if [ -n "${X1607CA_POWER_DMI_OVERRIDE:-}" ]; then
        case "$X1607CA_POWER_DMI_OVERRIDE" in
            *[Xx]1607[Cc][Aa]*) return 0 ;;
            *) return 1 ;;
        esac
    fi
    for dmi_name in product_name board_name bios_version; do
        read_val_var "${SYSFS}/class/dmi/id/${dmi_name}"
        case "$_rval" in
            *[Xx]1607[Cc][Aa]*) return 0 ;;
        esac
    done
    return 1
}


ensure_state_dir() {
    parent_b=$(dirname -- "$BASE")
    if [ -L "$parent_b" ] || [ -L "$BASE" ] || [ -L "$MODE_FILE" ]; then
        printf 'ERROR: Refusing symlink state path in %s\n' "$BASE" >&2
        return 1
    fi
    mkdir -p -- "$BASE" || return 1
    chmod 0755 "$parent_b" "$BASE" 2>/dev/null || true
    if [ ! -e "$MODE_FILE" ]; then
        tmp_init=$(mktemp "${BASE}/.selected_mode.init.XXXXXX") || return 1
        if printf 'auto\n' > "$tmp_init" && chmod 0644 "$tmp_init" && mv -f -- "$tmp_init" "$MODE_FILE"; then
            :
        else
            rm -f -- "$tmp_init" 2>/dev/null || true
            return 1
        fi
    else
        chmod 0644 "$MODE_FILE" 2>/dev/null || true
    fi
    return 0
}

get_mode_var() {
    read_val_var "$MODE_FILE"
    case "$_rval" in
        auto|quiet|balanced|performance) _mode_out="$_rval" ;;
        *) _mode_out="auto" ;;
    esac
}

get_mode() {
    get_mode_var
    printf '%s\n' "$_mode_out"
}

power_source_var() {
    saw_supply=0
    _ps_out="unknown"
    if [ -d "$SUPPLIES" ]; then
        for dev in "${SUPPLIES}/"*; do
            [ -e "$dev" ] || continue
            read_val_var "${dev}/type"
            case "$_rval" in
                Mains|USB|USB_*)
                    if [ -e "${dev}/online" ]; then
                        saw_supply=1
                        read_val_var "${dev}/online"
                        if [ "$_rval" = "1" ]; then _ps_out="ac"; return 0; fi
                    fi ;;
            esac
        done
        if [ "$saw_supply" -eq 1 ]; then _ps_out="battery"; return 0; fi
        for dev in "${SUPPLIES}/"*; do
            [ -e "$dev" ] || continue
            read_val_var "${dev}/type"
            [ "$_rval" = "Battery" ] || continue
            read_val_var "${dev}/status"
            case "$_rval" in
                Discharging) _ps_out="battery"; return 0 ;;
                Charging|Full) _ps_out="ac"; return 0 ;;
            esac
        done
    fi
    return 0
}

power_source() {
    power_source_var
    printf '%s\n' "$_ps_out"
}

resolve_desired() {
    get_mode_var; des_mode="$_mode_out"
    power_source_var; des_source="$_ps_out"
    des_target="$des_mode"
    if [ "$des_mode" = "auto" ]; then
        case "$des_source" in
            battery) des_target="quiet" ;;
            ac) des_target="balanced" ;;
            *) return 1 ;;
        esac
    fi
    case "$des_target" in
        quiet) des_epp="balance_power" ;;
        balanced) des_epp="balance_performance" ;;
        performance) des_epp="performance" ;;
        *) return 1 ;;
    esac
    return 0
}

word_in_list() {
    case " $2 " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

count_mismatches() {
    if ! resolve_desired; then return 2; fi
    mismatch_cnt=0
    read_val_var "$PROFILE"
    cur_prof="$_rval"
    [ "$cur_prof" != "$des_target" ] && mismatch_cnt=$((mismatch_cnt + 1))
    for policy in "${CPUFREQ}"/policy*; do
        [ -d "$policy" ] || continue
        pref="${policy}/energy_performance_preference"
        avail="${policy}/energy_performance_available_preferences"
        [ -e "$pref" ] || continue
        read_val_var "$avail"
        word_in_list "$des_epp" "$_rval" || continue
        read_val_var "$pref"
        [ "$_rval" != "$des_epp" ] && mismatch_cnt=$((mismatch_cnt + 1))
    done
    return 0
}

apply_policy() {
    if ! resolve_desired; then
        printf 'Cannot determine AC/battery power source\n' >&2
        return 1
    fi
    read_val_var "$CHOICES"; avail_choices="$_rval"
    if ! word_in_list "$des_target" "$avail_choices"; then
        printf 'Unsupported ASUS profile %s or choices not ready\n' "$des_target" >&2
        return 1
    fi
    if [ ! -w "$PROFILE" ]; then
        printf 'ASUS profile not writable: %s\n' "$PROFILE" >&2
        return 1
    fi
    read_val_var "$PROFILE"; previous="$_rval"
    changed=0
    if [ "$previous" != "$des_target" ]; then
        if ! { printf '%s\n' "$des_target" > "$PROFILE"; } 2>/dev/null; then
            printf 'Failed writing ASUS profile %s -> %s\n' "$des_target" "$PROFILE" >&2
            return 1
        fi
        read_val_var "$PROFILE"
        if [ "$_rval" != "$des_target" ]; then
            printf 'ASUS profile readback does not match %s\n' "$des_target" >&2
            return 1
        fi
        changed=$((changed + 1))
        log "ASUS profile ${previous} -> ${des_target} (${des_mode}, ${des_source})"
    fi
    failures=0
    for policy in "${CPUFREQ}"/policy*; do
        [ -d "$policy" ] || continue
        pref="${policy}/energy_performance_preference"
        avail="${policy}/energy_performance_available_preferences"
        [ -e "$pref" ] || continue
        read_val_var "$avail"
        word_in_list "$des_epp" "$_rval" || continue
        read_val_var "$pref"
        [ "$_rval" = "$des_epp" ] && continue
        if printf '%s\n' "$des_epp" > "$pref" 2>/dev/null; then
            read_val_var "$pref"
            [ "$_rval" = "$des_epp" ] && changed=$((changed + 1)) || failures=$((failures + 1))
        else
            failures=$((failures + 1))
        fi
    done
    if [ "$failures" -gt 0 ]; then
        printf 'Unable to apply %s CPU EPP setting(s)\n' "$failures" >&2
        return 1
    fi
    if [ "$changed" -gt 0 ]; then
        log "Applied ${des_mode} (${des_source}): ${des_target}, EPP=${des_epp}; updated ${changed} setting(s)"
    fi
    return 0
}

daemon_pid() {
    read_val_var "$PID_FILE"; val="$_rval"
    case "$val" in ''|*[!0-9]*) return 1 ;; esac
    [ "$val" -gt 1 ] && [ -r "/proc/${val}/cmdline" ] || return 1
    cmd=$(tr '\0' ' ' < "/proc/${val}/cmdline" 2>/dev/null || true)
    case "$cmd" in *x1607ca-power*daemon*) printf '%s\n' "$val"; return 0 ;; *) return 1 ;; esac
}

cmd_status() {
    read_val_var "${SYSFS}/class/dmi/id/board_name"; board="$_rval"
    read_val_var "${SYSFS}/class/dmi/id/product_name"; product="$_rval"
    [ -n "$product" ] || product="unknown"
    if [ -n "$board" ] && [ "$board" != "$product" ]; then model_str="${product} (${board})"; else model_str="$product"; fi
    printf 'Model: %s\n' "$model_str"
    get_mode_var; printf 'Selected mode: %s\n' "$_mode_out"
    power_source_var; printf 'Power source: %s\n' "$_ps_out"
    read_val_var "$PROFILE"; cur_p="$_rval"
    printf 'ASUS profile: %s\n' "${cur_p:-unavailable}"
    read_val_var "$CHOICES"; cur_c="$_rval"
    printf 'Available: %s\n' "${cur_c:-unavailable}"
    if resolve_desired; then
        printf 'Target: ASUS=%s, CPU EPP=%s\n' "$des_target" "$des_epp"
        count_mismatches || true
        if [ "$mismatch_cnt" -eq 0 ]; then
            printf 'Target mismatch: no\n'
        else
            printf 'Target mismatch: yes\n'
            [ "$cur_p" != "$des_target" ] && printf '  ASUS: %s -> %s\n' "${cur_p:-unavailable}" "$des_target"
            shown=0
            for policy in "${CPUFREQ}"/policy*; do
                [ -d "$policy" ] || continue
                pref="${policy}/energy_performance_preference"
                avail="${policy}/energy_performance_available_preferences"
                [ -e "$pref" ] || continue
                read_val_var "$avail"
                word_in_list "$des_epp" "$_rval" || continue
                read_val_var "$pref"; pval="$_rval"
                if [ "$pval" != "$des_epp" ]; then
                    [ "$shown" -lt 5 ] && printf '  %s: %s -> %s\n' "${policy##*/}" "$pval" "$des_epp"
                    shown=$((shown + 1))
                fi
            done
            [ "$shown" -gt 5 ] && printf '  ...and %d more\n' "$((shown - 5))"
        fi
    else
        printf 'Target unavailable: Cannot determine AC/battery power source\n'
    fi
    printf 'Current EPP distribution:\n'
    for policy in "${CPUFREQ}"/policy*; do
        [ -d "$policy" ] || continue
        read_val_var "${policy}/energy_performance_preference"
        [ -n "$_rval" ] && printf '%s\n' "$_rval"
    done | awk 'NF { c[$0]++ } END { for (k in c) printf "  %4d %s\n", c[k], k }'
    read_val_var "${SYSFS}/devices/system/cpu/intel_pstate/no_turbo"; turbo="$_rval"
    printf 'Turbo disabled (1=yes): %s\n' "${turbo:-unknown}"
    if dpid=$(daemon_pid 2>/dev/null); then
        printf 'Event monitor: running (PID %s)\n' "$dpid"
        if [ -e "$RESUME_FLAG" ]; then printf 'Resume listener: active\n'; else printf 'Resume listener: unavailable (power_supply only)\n'; fi
    else
        printf 'Event monitor: not running\n'
    fi
}

cmd_set_mode() {
    ensure_state_dir
    tmp_mode=""
    trap 'rm -f -- "${tmp_mode:-}" 2>/dev/null || true' EXIT
    trap 'trap - EXIT INT TERM; rm -f -- "${tmp_mode:-}" 2>/dev/null || true; exit 130' INT
    trap 'trap - EXIT INT TERM; rm -f -- "${tmp_mode:-}" 2>/dev/null || true; exit 143' TERM
    tmp_mode=$(mktemp "${BASE}/.selected_mode.tmp.XXXXXX")
    if printf '%s\n' "$1" > "$tmp_mode" && chmod 0644 "$tmp_mode" && mv -f -- "$tmp_mode" "$MODE_FILE"; then
        tmp_mode=""
        trap - EXIT INT TERM
        apply_policy
    else
        rm -f -- "$tmp_mode" 2>/dev/null || true
        tmp_mode=""
        trap - EXIT INT TERM
        return 1
    fi
}

cmd_stop() {
    if dpid=$(daemon_pid 2>/dev/null); then
        if kill -TERM "$dpid" 2>/dev/null; then
            printf 'Sent stop request to event monitor PID %s\n' "$dpid"
        else
            printf 'Event monitor already stopped\n'
        fi
    else
        printf 'Event monitor not running\n'
    fi
}

cmd_daemon() {
    ensure_state_dir
    mkdir -p "$RUN_DIR"
    if [ -L "$LOCK_FILE" ]; then
        printf 'ERROR: Refusing symlink lock file: %s\n' "$LOCK_FILE" >&2
        return 1
    fi
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
        printf 'Event monitor already running\n' >&2
        return 0
    fi
    chmod 0600 "$LOCK_FILE" 2>/dev/null || true

    if [ -L "$PID_FILE" ] || [ -L "$RESUME_FLAG" ]; then
        printf 'ERROR: Refusing symlink runtime file in %s\n' "$RUN_DIR" >&2
        return 1
    fi
    EV_DIR=$(mktemp -d "${RUN_DIR}/.x1607ca-power-ev.XXXXXX")
    chmod 0700 "$EV_DIR"
    EV_FIFO="${EV_DIR}/events.fifo"
    mkfifo -m 0600 "$EV_FIFO"

    udev_pid=""
    dbus_pid=""
    tick_pid=""

    daemon_cleanup() {
        if [ -n "${tick_pid:-}" ]; then
            pkill -P "$tick_pid" 2>/dev/null || true
            kill "$tick_pid" 2>/dev/null || true
        fi
        for cpid in "${udev_pid:-}" "${dbus_pid:-}"; do
            [ -n "$cpid" ] && kill "$cpid" 2>/dev/null || true
        done
        rm -rf -- "$EV_DIR" "$PID_FILE" "$RESUME_FLAG"
        log 'Event-driven monitor stopped'
    }
    trap 'daemon_cleanup' EXIT
    trap 'trap - EXIT INT TERM; daemon_cleanup; exit 0' INT TERM

    printf '%s\n' "$$" > "$PID_FILE"
    chmod 0644 "$PID_FILE"
    exec 8<>"$EV_FIFO"

    if command -v udevadm >/dev/null 2>&1; then
        udevadm monitor --udev --subsystem-match=power_supply >&8 2>/dev/null &
        udev_pid=$!
    fi

    if command -v dbus-monitor >/dev/null 2>&1; then
        printf 'dbus-monitor started\n' > "$RESUME_FLAG"
        dbus-monitor --system "type='signal',interface='org.chromium.PowerManager',member='SuspendDone'" >&8 2>/dev/null &
        dbus_pid=$!
    else
        log 'WARNING: dbus-monitor unavailable; automatic reapply on resume is not guaranteed'
    fi

    (
        while sleep 120; do
            printf 'TICK\n'
        done
    ) >&8 2>/dev/null &
    tick_pid=$!

    log 'Started POSIX event-driven monitor (udev + dbus + drift verification)'
    if ! apply_policy 2>/dev/null; then
        log 'WARNING initial apply deferred'
    fi
    while true; do
        rc=0
        IFS= read -r ev <&8 || rc=$?
        if [ "$rc" -ne 0 ]; then
            [ "$rc" -gt 128 ] && continue
            break
        fi
        case "$ev" in
            UDEV*power_supply*|POWER)
                if count_mismatches; then
                    if [ "$mismatch_cnt" -gt 0 ]; then
                        log "power_supply event: ${mismatch_cnt} mismatch(es); applying"
                        apply_policy || log 'WARNING power_supply apply failed'
                    fi
                fi
                ;;
            *member=SuspendDone*|RESUME)
                if count_mismatches && [ "$mismatch_cnt" -gt 0 ]; then
                    log "powerd SuspendDone: ${mismatch_cnt} mismatch(es); applying"
                    apply_policy || log 'WARNING resume apply failed'
                fi
                ;;
            TICK)
                if count_mismatches && [ "$mismatch_cnt" -gt 0 ]; then
                    log 'Verification check found drift; reapplying'
                    apply_policy || log 'WARNING verification apply failed'
                fi
                ;;
        esac
    done
    return 0
}

operation="${1:-}"
if [ "$(id -u)" -ne 0 ] && [ "$operation" != "status" ] && [ "${X1607CA_POWER_ALLOW_NONROOT:-0}" != "1" ]; then
    die 'Run this controller as root (sudo)'
fi

if ! supported_device; then
    die 'Restricted to ASUS X1607CA (check DMI product_name/board_name)'
fi

case "$operation" in
    status) cmd_status ;;
    auto|quiet|balanced|performance) cmd_set_mode "$operation" ;;
    apply) apply_policy ;;
    daemon) cmd_daemon ;;
    stop) cmd_stop ;;
    *)
        printf 'Usage: x1607ca-power {status|auto|quiet|balanced|performance|apply|daemon|stop}\n'
        exit 2
        ;;
esac
exit 0
POWER_EOF
    install_from_file "$tmp_pwr" "${ROOT}/usr/bin/x1607ca-power" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" || mark_err 4

    tmp_pwrc="${WORK_DIR}/x1607ca-power.conf"
    cat > "$tmp_pwrc" <<'PWRCEOF'
description "ASUS X1607CA event-driven power profile daemon"
author "Brunch rootc patch"

start on started ui
stop on stopping ui

respawn
respawn limit 5 60

pre-start script
    umask 077
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    if ! grep -qi "X1607CA" /sys/class/dmi/id/bios_version /sys/class/dmi/id/board_name /sys/class/dmi/id/product_name 2>/dev/null; then
        stop -n 2>/dev/null || true
        exit 0
    fi
    for chk in /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/power-profile /mnt/stateful_partition/brunch/power-profile/selected_mode; do
        [ ! -L "$chk" ] || exit 1
    done
    mkdir -p -m 0755 /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/power-profile
    chmod 0755 /mnt/stateful_partition/brunch /mnt/stateful_partition/brunch/power-profile
    if [ ! -e /mnt/stateful_partition/brunch/power-profile/selected_mode ]; then
        tmp_sm=$(mktemp /mnt/stateful_partition/brunch/power-profile/.selected_mode.tmp.XXXXXX) || exit 1
        printf 'auto\n' > "$tmp_sm" && chmod 0644 "$tmp_sm" && mv -f -- "$tmp_sm" /mnt/stateful_partition/brunch/power-profile/selected_mode
    fi
    chmod 0644 /mnt/stateful_partition/brunch/power-profile/selected_mode
end script

script
    umask 077
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    sysctl -q -p /etc/sysctl.d/99-brunch-hardening.conf 2>/dev/null || true

    i=0
    while [ "$i" -lt 60 ]; do
        [ -S /run/dbus/system_bus_socket ] && break
        i=$((i + 1))
        sleep 1
    done

    LOG_FILE="/mnt/stateful_partition/brunch/power-profile/daemon.log"
    [ ! -L "$LOG_FILE" ] || rm -f -- "$LOG_FILE"
    if [ -f "$LOG_FILE" ]; then
        log_sz=$(wc -c < "$LOG_FILE" 2>/dev/null | tr -dc '0-9' || printf '0')
        [ "${log_sz:-0}" -gt 262144 ] && : > "$LOG_FILE"
    else
        : > "$LOG_FILE"
    fi
    chmod 0600 "$LOG_FILE" 2>/dev/null || true

    exec /usr/bin/x1607ca-power daemon >> "$LOG_FILE" 2>&1
end script
PWRCEOF
    install_from_file "$tmp_pwrc" "${ROOT}/etc/init/x1607ca-power.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 4
}

apply_battery_limit() {
    ensure_workdir
    set_battery_limit=0
    set -f
    OLD_IFS=$IFS
    IFS=,
    for opt in $OPTIONS; do
        case "$opt" in
            set-battery-limit|set_battery_limit|set-battery-limit=1|set_battery_limit=1) set_battery_limit=1 ;;
        esac
    done
    IFS=$OLD_IFS

    cmdline_raw=""
    [ -r "${PROC_ROOT}/cmdline" ] && IFS= read -r cmdline_raw < "${PROC_ROOT}/cmdline" 2>/dev/null || true
    for arg in $cmdline_raw; do
        case "$arg" in
            set-battery-limit=1|set_battery_limit=1) set_battery_limit=1 ;;
        esac
    done
    set +f

    if [ "$set_battery_limit" -eq 1 ]; then
        log_kmsg "brunch: $0 set-battery-limit enabled"
        tmp_bl="${WORK_DIR}/battery-limit"
        cat > "$tmp_bl" <<'SCRIPT'
#!/bin/sh
# Set and verify ASUS battery charge_control_end_threshold=80.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail

SYSFS="${BATTERY_LIMIT_SYSFS:-/sys}"
TARGET=80
FORCE=0

[ "${1:-}" = "--force" ] && FORCE=1

has_thresh=0
for path in "${SYSFS}/class/power_supply/"*/charge_control_end_threshold; do
    if [ -f "$path" ] && [ ! -L "$path" ]; then
        has_thresh=1
        break
    fi
done

if [ "$has_thresh" -eq 0 ]; then
    modprobe asus_wmi 2>/dev/null || true
    modprobe asus_nb_wmi 2>/dev/null || true
fi

found=0
failed=0

for path in "${SYSFS}/class/power_supply/"*/charge_control_end_threshold; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    found=1

    _CR=$(printf '\r')
    current=""
    IFS= read -r current < "$path" 2>/dev/null || true
    current=$(printf '%s' "${current%"$_CR"}" | tr -d ' \t')

    wrote_ok=0
    if [ "$FORCE" -eq 1 ]; then
        if printf '%s\n' "$TARGET" > "$path" 2>/dev/null; then
            wrote_ok=1
        elif printf '100\n' > "$path" 2>/dev/null; then
            sleep 1
            if printf '%s\n' "$TARGET" > "$path" 2>/dev/null; then
                wrote_ok=1
            else
                failed=1
            fi
        else
            failed=1
        fi
    elif [ -z "$current" ] || [ "$current" != "$TARGET" ]; then
        if printf '%s\n' "$TARGET" > "$path" 2>/dev/null; then
            wrote_ok=1
        else
            failed=1
        fi
    fi

    actual=""
    IFS= read -r actual < "$path" 2>/dev/null || true
    actual=$(printf '%s' "${actual%"$_CR"}" | tr -d ' \t')
    if [ -n "$actual" ]; then
        if [ "$actual" != "$TARGET" ]; then
            printf 'Battery threshold verification failed: %s\n' "$actual" >&2
            failed=1
        fi
    elif [ "$wrote_ok" -ne 1 ] && [ -z "$current" ]; then
        printf 'Battery threshold verification failed: unreadable/unwritable\n' >&2
        failed=1
    fi
done

[ "$found" -eq 1 ] && [ "$failed" -eq 0 ]
SCRIPT
        install_from_file "$tmp_bl" "${ROOT}/usr/sbin/battery-limit" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" || mark_err 8

        tmp_blc="${WORK_DIR}/battery-limit.conf"
        cat > "$tmp_blc" <<'INIT'
description "ASUS Vivobook X1607CA Battery Charge Limit Monitor"
author "brunch-patch"

start on started system-services
stop on stopping system-services

respawn
respawn limit 10 60

script
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    /usr/sbin/battery-limit --force || true

    EV_DIR=""
    dbus_pid=""
    tick_pid=""
    bl_cleanup() {
        if [ -n "${tick_pid:-}" ]; then
            pkill -P "$tick_pid" 2>/dev/null || true
            kill "$tick_pid" 2>/dev/null || true
        fi
        if [ -n "${dbus_pid:-}" ]; then
            pkill -P "$dbus_pid" 2>/dev/null || true
            kill "$dbus_pid" 2>/dev/null || true
        fi
        exec 8>&- 2>/dev/null || true
        [ -n "${EV_DIR:-}" ] && rm -rf -- "$EV_DIR" 2>/dev/null || true
    }
    trap 'bl_cleanup' EXIT
    trap 'trap - EXIT INT TERM; bl_cleanup; exit 0' INT TERM

    EV_DIR=$(mktemp -d /run/.battery-limit-ev.XXXXXX)
    chmod 0700 "$EV_DIR"
    EV_FIFO="${EV_DIR}/events.fifo"
    mkfifo -m 0600 "$EV_FIFO"
    exec 8<>"$EV_FIFO"

    if command -v dbus-monitor >/dev/null 2>&1; then
        (
            while :; do
                dbus-monitor --system "type='signal',interface='org.chromium.PowerManager',member='SuspendDone'" 8>&- 2>/dev/null || true
                sleep 5
            done
        ) >&8 8>&- 2>/dev/null &
        dbus_pid=$!
    fi

    (
        while sleep 1800; do
            printf 'CHECK\n'
        done
    ) >&8 8>&- 2>/dev/null &
    tick_pid=$!

    while true; do
        rc=0
        IFS= read -r _ev <&8 || rc=$?
        if [ "$rc" -ne 0 ]; then
            [ "$rc" -gt 128 ] && continue
            break
        fi
        case "$_ev" in
            *member=SuspendDone*|CHECK) /usr/sbin/battery-limit 8>&- || true ;;
        esac
    done
end script
INIT
        install_from_file "$tmp_blc" "${ROOT}/etc/init/battery-limit.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 8
    else
        run_priv rm -f -- "${ROOT}/etc/init/battery-limit.conf"
    fi
}

apply_system_tuning_and_zram() {
    ensure_workdir
    tmp_sysctl="${WORK_DIR}/99-x1607ca-efficiency.conf"
    cat > "$tmp_sysctl" <<'SYSCTLEOF'
# ASUS X1607CA network & memory efficiency tuning
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
vm.dirty_ratio = 20
vm.dirty_background_ratio = 5
vm.vfs_cache_pressure = 50
SYSCTLEOF
    install_from_file "$tmp_sysctl" "${ROOT}/etc/sysctl.d/99-x1607ca-efficiency.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 16

    tmp_udev="${WORK_DIR}/60-x1607ca-iosched.rules"
    cat > "$tmp_udev" <<'UDEVEOF'
# Use zero-overhead 'none' I/O scheduler on solid-state NVMe, USB SSD (sdz), and loop devices
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="loop[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
UDEVEOF
    install_from_file "$tmp_udev" "${ROOT}/lib/udev/rules.d/60-x1607ca-iosched.rules" 0644 "$REF_UDEV" "u:object_r:cros_system_file:s0" || mark_err 16

    tmp_init="${WORK_DIR}/x1607ca-system-tuning.conf"
    cat > "$tmp_init" <<'INITEOF'
description "Apply X1607CA BBR/VM sysctls and zero-overhead block I/O schedulers"
author "Brunch Patch"

start on started boot-services
task

script
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    modprobe -q tcp_bbr 2>/dev/null || true
    modprobe -q sch_fq 2>/dev/null || true
    if [ -f /etc/sysctl.d/99-x1607ca-efficiency.conf ] && [ ! -L /etc/sysctl.d/99-x1607ca-efficiency.conf ]; then
        /usr/sbin/sysctl -q -p /etc/sysctl.d/99-x1607ca-efficiency.conf 2>/dev/null || true
    fi
    for qdir in /sys/block/nvme* /sys/block/sd* /sys/block/loop*; do
        [ -r "${qdir}/queue/rotational" ] && [ -w "${qdir}/queue/scheduler" ] || continue
        rot=$(cat "${qdir}/queue/rotational" 2>/dev/null || printf '')
        [ "$rot" = "0" ] || continue
        case " $(cat "${qdir}/queue/scheduler" 2>/dev/null || printf '') " in
            *" none "*|*" [none] "*)
                printf 'none\n' > "${qdir}/queue/scheduler" 2>/dev/null || true
                ;;
        esac
    done
end script
INITEOF
    install_from_file "$tmp_init" "${ROOT}/etc/init/x1607ca-system-tuning.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 16

    tmp_hc="${WORK_DIR}/x1607ca-healthcheck"
    cat > "$tmp_hc" <<'HCEOF'
#!/bin/sh
# Read-only healthcheck utility for ASUS X1607CA ChromeOS + Brunch patches.
# Pure POSIX /bin/sh - works cleanly as chronos or root.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

err=0
pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; err=1; }
info() { printf '[INFO] %s\n' "$1"; }

printf '=== X1607CA System Healthcheck ===\n'

# 1. Block I/O schedulers
for qdir in /sys/block/nvme* /sys/block/sd* /sys/block/loop0; do
    [ -r "${qdir}/queue/rotational" ] && [ -r "${qdir}/queue/scheduler" ] || continue
    rot=$(cat "${qdir}/queue/rotational" 2>/dev/null || printf '')
    [ "$rot" = "0" ] || continue
    scheds=$(cat "${qdir}/queue/scheduler" 2>/dev/null || printf '')
    bname=$(basename -- "$qdir")
    case " $scheds " in
        *" [none] "*) pass "I/O scheduler ${bname}: ${scheds}" ;;
        *) fail "I/O scheduler ${bname}: expected [none], got '${scheds}'" ;;
    esac
done

# 2. Sysctl BBR + FQ + VM parameters
check_proc_sys() {
    p="$1"
    want="$2"
    got=$(cat "$p" 2>/dev/null || printf 'MISSING')
    if [ "$got" = "$want" ]; then
        pass "${p}=${got}"
    else
        fail "${p}: expected '${want}', got '${got}'"
    fi
}
check_proc_sys /proc/sys/net/ipv4/tcp_congestion_control bbr
check_proc_sys /proc/sys/net/core/default_qdisc fq
check_proc_sys /proc/sys/vm/dirty_ratio 20
check_proc_sys /proc/sys/vm/dirty_background_ratio 5
check_proc_sys /proc/sys/vm/vfs_cache_pressure 50

# 3. pciguard crash-loop guard
if [ -f /etc/init/pciguard.conf ] && [ ! -L /etc/init/pciguard.conf ] && \
   grep -qF '# BEGIN_X1607CA_PCIGUARD_GUARD' /etc/init/pciguard.conf 2>/dev/null; then
    pass 'pciguard non-Thunderbolt pre-start guard installed'
else
    fail 'pciguard guard missing in /etc/init/pciguard.conf'
fi
if [ ! -e /sys/bus/pci/drivers_allowlist_lockdown ]; then
    pci_st=$(/sbin/initctl status pciguard 2>/dev/null || printf 'unknown')
    case "$pci_st" in
        *start/*) fail "pciguard unexpectedly running: ${pci_st}" ;;
        *) pass "pciguard status=${pci_st}" ;;
    esac
fi

# 4. Power profile utility
if [ -x /usr/bin/x1607ca-power ] && [ ! -L /usr/bin/x1607ca-power ]; then
    if p_out=$(/usr/bin/x1607ca-power status 2>/dev/null); then
        p_mode=$(printf '%s\n' "$p_out" | awk -F': ' '/^Selected mode:/ { print $2; exit }')
        pass "x1607ca-power status ok (Selected mode: ${p_mode:-ok})"
    else
        fail 'x1607ca-power status exited non-zero'
    fi
else
    info 'x1607ca-power not installed'
fi

# 5. Camera control utility
if [ -x /usr/bin/cros-camera-ctrl ] && [ ! -L /usr/bin/cros-camera-ctrl ]; then
    if c_out=$(/usr/bin/cros-camera-ctrl --list 2>/dev/null); then
        c_first=$(printf '%s\n' "$c_out" | head -n 1)
        pass "cros-camera-ctrl --list ok (${c_first:-listed})"
    else
        fail 'cros-camera-ctrl --list exited non-zero'
    fi
else
    info 'cros-camera-ctrl not installed'
fi

# 6. Internal NVMe USB-only UDISKS_IGNORE guard
if [ -b /dev/nvme0n1 ] && command -v udevadm >/dev/null 2>&1; then
    u_val=$(udevadm info -q property -n /dev/nvme0n1 2>/dev/null | awk -F= '$1=="UDISKS_IGNORE" { print $2; exit }')
    if [ "$u_val" = "1" ]; then
        pass 'nvme0n1 UDISKS_IGNORE=1 active'
    else
        fail "nvme0n1 UDISKS_IGNORE expected 1, got '${u_val:-unset}'"
    fi
fi

# 7. SELinux unlabeled check on managed patch files
if [ -e /sys/fs/selinux/enforce ] && command -v ls >/dev/null 2>&1; then
    bad_labels=""
    set +f
    for pfile in \
        /etc/sysctl.d/99-* \
        /etc/init/brunch* \
        /etc/init/fn-lock* \
        /etc/init/pciguard.conf \
        /etc/init/swtpm* \
        /etc/init/x1607ca* \
        /lib/udev/rules.d/60-* \
        /lib/udev/rules.d/99-* \
        /etc/udev/rules.d/99-* \
        /usr/lib/tmpfiles.d/99-* \
        /usr/sbin/x1607ca* \
        /usr/bin/x1607ca* \
        /usr/sbin/update \
        /usr/bin/cros-camera-ctrl \
        /usr/sbin/cros-camera-v4l2 \
        /usr/sbin/brunch-cbx-patch \
        /etc/chrome_dev.conf
    do
        [ -e "$pfile" ] || continue
        zline=$(ls -dZ -- "$pfile" 2>/dev/null || printf '')
        case "$zline" in
            *":unlabeled:"*|*":cros_udev_rules_file:"*|*":chromeos_startup_exec:"*)
                bad_labels="${bad_labels:+${bad_labels}; }${zline}"
                ;;
        esac
    done
    if [ -n "$bad_labels" ]; then
        fail "Invalid/unlabeled SELinux contexts found: ${bad_labels}"
    else
        pass 'Zero unlabeled/invalid SELinux contexts on managed patch files'
    fi
fi

exit "$err"
HCEOF
    install_from_file "$tmp_hc" "${ROOT}/usr/sbin/x1607ca-healthcheck" 0755 "" "u:object_r:cros_unconfined_exec:s0" || mark_err 16

    tmp_zram="${WORK_DIR}/x1607ca-zram-zstd.conf"
    cat > "$tmp_zram" <<'ZRAMEOF'
description "Switch zram0 primary compression to zstd after swap_start"
author "Brunch Patch"

start on stopped swap_start
task

script
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    zdir="/sys/block/zram0"
    [ -r "${zdir}/comp_algorithm" ] || exit 0
    algos=" $(cat "${zdir}/comp_algorithm" 2>/dev/null || true) "
    case "$algos" in
        *" [zstd] "*) exit 0 ;;
        *" zstd "*) ;;
        *) exit 0 ;;
    esac
    used_kb=$(awk '$1 == "/dev/zram0" { print $4; exit }' /proc/swaps 2>/dev/null || printf '')
    avail_kb=$(awk '$1 == "MemAvailable:" { print $2; exit }' /proc/meminfo 2>/dev/null || printf '')
    case "$used_kb" in ''|*[!0-9]*) used_kb=0 ;; esac
    case "$avail_kb" in ''|*[!0-9]*) avail_kb=0 ;; esac
    [ "$avail_kb" -gt 1048576 ] || exit 0
    [ "$used_kb" -lt 131072 ] || exit 0
    [ $((used_kb * 4)) -lt "$avail_kb" ] || exit 0
    disksz=$(cat "${zdir}/disksize" 2>/dev/null || printf '')
    case "$disksz" in ''|*[!0-9]*|0) exit 0 ;; esac
    swapoff /dev/zram0 2>/dev/null || exit 0
    printf '1\n' > "${zdir}/reset" 2>/dev/null || true
    if ! printf 'zstd\n' > "${zdir}/comp_algorithm" 2>/dev/null; then
        printf 'lz4\n' > "${zdir}/comp_algorithm" 2>/dev/null || true
    fi
    if [ -w "${zdir}/recomp_algorithm" ]; then
        printf 'algo=zstd\n' > "${zdir}/recomp_algorithm" 2>/dev/null || true
    fi
    printf '%s\n' "$disksz" > "${zdir}/disksize" 2>/dev/null || exit 0
    /sbin/mkswap /dev/zram0 >/dev/null 2>&1 || exit 0
    /sbin/swapon /dev/zram0 >/dev/null 2>&1 || true
end script
ZRAMEOF
    install_from_file "$tmp_zram" "${ROOT}/etc/init/x1607ca-zram-zstd.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 16
}

apply_live_actions() {
    run_priv modprobe -q tcp_bbr 2>/dev/null || true
    run_priv modprobe -q sch_fq 2>/dev/null || true
    if [ -f /etc/sysctl.d/99-x1607ca-efficiency.conf ] && [ ! -L /etc/sysctl.d/99-x1607ca-efficiency.conf ]; then
        run_priv /usr/sbin/sysctl -q -p /etc/sysctl.d/99-x1607ca-efficiency.conf
    fi
    if command -v udevadm >/dev/null 2>&1; then
        run_priv udevadm control --reload-rules 2>/dev/null || true
        run_priv udevadm trigger --subsystem-match=usb --subsystem-match=input 2>/dev/null || true
    fi
    for qdir in /sys/block/nvme* /sys/block/sd* /sys/block/loop*; do
        [ -r "${qdir}/queue/rotational" ] && [ -e "${qdir}/queue/scheduler" ] || continue
        rot=$(cat "${qdir}/queue/rotational" 2>/dev/null || printf '')
        [ "$rot" = "0" ] || continue
        scheds=" $(cat "${qdir}/queue/scheduler" 2>/dev/null || printf '') "
        case "$scheds" in
            *" [none] "*) ;;
            *" none "*) printf 'none\n' | run_priv tee "${qdir}/queue/scheduler" >/dev/null ;;
        esac
    done

    zdir="${SYSFS_ROOT}/block/zram0"
    if [ -r "${zdir}/comp_algorithm" ]; then
        algos=" $(cat "${zdir}/comp_algorithm" 2>/dev/null || true) "
        case "$algos" in
            *" [zstd] "*) ;;
            *" zstd "*)
                used_kb=$(awk '$1 == "/dev/zram0" { print $4; exit }' /proc/swaps 2>/dev/null || printf '')
                avail_kb=$(awk '$1 == "MemAvailable:" { print $2; exit }' /proc/meminfo 2>/dev/null || printf '')
                case "$used_kb" in ''|*[!0-9]*) used_kb=0 ;; esac
                case "$avail_kb" in ''|*[!0-9]*) avail_kb=0 ;; esac
                if [ "$avail_kb" -gt 1048576 ] && [ "$used_kb" -lt 131072 ] && [ $((used_kb * 4)) -lt "$avail_kb" ]; then
                    disksz=$(cat "${zdir}/disksize" 2>/dev/null || printf '')
                    case "$disksz" in
                        ''|*[!0-9]*|0) ;;
                        *)
                            if run_priv /sbin/swapoff /dev/zram0 2>/dev/null; then
                                printf '1\n' | run_priv tee "${zdir}/reset" >/dev/null 2>&1 || true
                                printf 'zstd\n' | run_priv tee "${zdir}/comp_algorithm" >/dev/null 2>&1 || \
                                    printf 'lz4\n' | run_priv tee "${zdir}/comp_algorithm" >/dev/null 2>&1 || true
                                if [ -w "${zdir}/recomp_algorithm" ] || [ "$(id -u)" -ne 0 ]; then
                                    printf 'algo=zstd\n' | run_priv tee "${zdir}/recomp_algorithm" >/dev/null 2>&1 || true
                                fi
                                printf '%s\n' "$disksz" | run_priv tee "${zdir}/disksize" >/dev/null 2>&1 || true
                                run_priv /sbin/mkswap /dev/zram0 >/dev/null 2>&1 || true
                                run_priv /sbin/swapon /dev/zram0 2>/dev/null || true
                            fi
                            ;;
                    esac
                fi
                ;;
        esac
    fi

    if command -v initctl >/dev/null 2>&1; then
        run_priv initctl reload-configuration 2>/dev/null || true
        run_priv initctl stop lnl-s2idle 2>/dev/null || true
        run_priv initctl start lnl-s2idle 2>/dev/null || true
        run_priv initctl stop x1607ca-power 2>/dev/null || true
        run_priv initctl start x1607ca-power 2>/dev/null || true
    fi
}

check_file_meta() {
    f="$1"; want_mode="$2"; want_ctx="$3"
    [ -f "$f" ] && [ ! -L "$f" ] || return 1
    meta=$(stat -c '%u:%g %a' -- "$f" 2>/dev/null || printf '')
    [ "$meta" = "0:0 ${want_mode}" ] || return 1
    if [ "$LIVE" -eq 1 ] && [ -e /sys/fs/selinux/enforce ]; then
        zctx=$(ls -dZ -- "$f" 2>/dev/null | awk '{ print $1 }' || printf '')
        case "$zctx" in *"${want_ctx}"*) ;; *) return 1 ;; esac
    fi
    return 0
}

run_tests() {
    err=0
    check_file_meta "${ROOT}/etc/sysctl.d/99-x1607ca-efficiency.conf" 644 'cros_conf_file' || err=1
    check_file_meta "${ROOT}/lib/udev/rules.d/60-x1607ca-iosched.rules" 644 'cros_system_file' || err=1
    check_file_meta "${ROOT}/etc/init/x1607ca-system-tuning.conf" 644 'cros_conf_file' || err=1
    check_file_meta "${ROOT}/usr/sbin/x1607ca-healthcheck" 755 'cros_unconfined_exec' || err=1
    check_file_meta "${ROOT}/usr/sbin/lnl-s2idle-daemon" 755 'cros_unconfined_exec' || err=1
    check_file_meta "${ROOT}/usr/bin/x1607ca-power" 755 'cros_unconfined_exec' || err=1
    check_file_meta "${ROOT}/etc/init/x1607ca-zram-zstd.conf" 644 'cros_conf_file' || err=1
    sh -n < "${ROOT}/usr/sbin/x1607ca-healthcheck" 2>/dev/null || err=1
    sh -n < "${ROOT}/usr/sbin/lnl-s2idle-daemon" 2>/dev/null || err=1
    sh -n < "${ROOT}/usr/bin/x1607ca-power" 2>/dev/null || err=1
    return "$err"
}

if [ "$ACTION" = "test" ]; then
    run_tests
    exit $?
fi

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && ($4 ~ /^ro(,|$)/ || $6 ~ /(^|,)ro(,|$)/) { exit 0 } END { exit 1 }' /proc/self/mountinfo 2>/dev/null; then
        run_priv mount -o remount,rw /
        REMOUNTED_RO=1
    fi
fi

apply_power_settings
apply_s2idle
apply_power_profile_daemon
apply_battery_limit
apply_system_tuning_and_zram

if [ "$LIVE" -eq 1 ]; then
    apply_live_actions
    run_tests || mark_err 32
fi

exit "$ret"
