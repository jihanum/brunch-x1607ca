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

ACTION="apply"
OPTIONS=""
for _arg in "$@"; do
    case "$_arg" in
        --test) ACTION="test" ;;
        --*) ;;
        *) [ -z "$OPTIONS" ] && OPTIONS="$_arg" ;;
    esac
done

PROC_ROOT="${BRUNCH_PROC:-/proc}"
KMSG_DEV="${BRUNCH_KMSG:-/dev/kmsg}"

ret=0
mark_err() { ret=$((ret | $1)); }

WORK_DIR=""
STAGING_TMP=""
REMOUNTED_RO=0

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
trap 'patch_result "$?"; cleanup' EXIT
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
    atomic_install_file "$_wat_tmp" "$_wat_dst" "$_wat_mode" "$_wat_ref" "$_wat_ctx" "$_wat_dref" "$_wat_dctx"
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

    write_atomic_text "${PM_DIR}/suspend_to_idle" 0644 "1" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
    write_atomic_text "${PM_DIR}/suspend_mode" 0644 "s2idle" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
    write_atomic_text "${PM_DIR}/use_lid" 0644 "1" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
    write_atomic_text "${PM_DIR}/ignore_external_policy" 0644 "1" "$REF_PM" "u:object_r:cros_usr_dirs:s0" || mark_err 1
}

patch_include lib/suspend.inc || exit 1
patch_include lib/profiles.inc || exit 1
patch_include lib/battery.inc || exit 1
patch_include lib/tuning.inc || exit 1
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
    check_file_meta "${ROOT}/usr/sbin/lnl-s2idle-apply" 755 'cros_unconfined_exec' || err=1
    check_file_meta "${ROOT}/usr/bin/x1607ca-power" 755 'cros_unconfined_exec' || err=1
    check_file_meta "${ROOT}/etc/init/x1607ca-zram-check.conf" 644 'cros_conf_file' || err=1
    sh -n < "${ROOT}/usr/sbin/x1607ca-healthcheck" 2>/dev/null || err=1
    sh -n < "${ROOT}/usr/sbin/lnl-s2idle-apply" 2>/dev/null || err=1
    sh -n < "${ROOT}/usr/bin/x1607ca-power" 2>/dev/null || err=1
    return "$err"
}

dmi_root="${BRUNCH_SYSFS:-/sys}/class/dmi/id"
if ! grep -qxF 'ASUSTeK COMPUTER INC.' "$dmi_root/sys_vendor" 2>/dev/null ||
   ! grep -qxF X1607CA "$dmi_root/board_name" 2>/dev/null; then
    patch_skip "not X1607CA"
fi

if [ "$ACTION" = "test" ]; then
    run_tests
    exit $?
fi

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && $6 ~ /(^|,)ro(,|$)/ { found=1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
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
