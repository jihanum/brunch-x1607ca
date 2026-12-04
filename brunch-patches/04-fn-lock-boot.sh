#!/bin/sh
# 04-fn-lock-boot.sh
# Patch 4: Force Fn-Lock (F1-F12 Default) Active Immediately on Boot
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
    [ "$ROOT" = "" ] && LIVE=1 || LIVE=0
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE=0
else
    ROOT=""
    LIVE=1
fi

ACTION="apply"
while [ $# -gt 0 ]; do
    case "$1" in
        --test) ACTION="test" ;;
        *) ;;
    esac
    shift
done

WORK_DIR=""
cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

restore_selinux() {
    dst="$1"
    ref="$2"
    ctx="$3"
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon --reference="$ref" "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
}

install_atomic_0644() {
    src_f="$1"
    dst_f="$2"
    ref_f="$3"
    se_ctx="$4"
    if [ -L "$dst_f" ]; then
        printf 'ERROR: Refusing symlink target %s\n' "$dst_f" >&2
        exit 1
    fi
    dst_dir=$(dirname -- "$dst_f")
    dst_base=$(basename -- "$dst_f")
    run_priv mkdir -p -- "$dst_dir"
    tmp_dst="${dst_dir}/.${dst_base}.tmp.$$"
    [ ! -L "$tmp_dst" ] || { printf 'ERROR: Refusing symlink %s\n' "$tmp_dst" >&2; exit 1; }
    run_priv cp -f -- "$src_f" "$tmp_dst"
    run_priv chown 0:0 "$tmp_dst"
    run_priv chmod 0644 "$tmp_dst"
    run_priv mv -f -- "$tmp_dst" "$dst_f"
    restore_selinux "$dst_f" "$ref_f" "$se_ctx"
}

apply_fn_lock() {
    [ -d /tmp ] || run_priv mkdir -p -- /tmp
    WORK_DIR=$(mktemp -d /tmp/patch04-fnlock.XXXXXX)
    chmod 0700 "$WORK_DIR"

    # 1. Early kernel module options (/etc/modprobe.d/fn-lock.conf) for ASUS WMI & Apple/HID keyboards
    # Note: In Linux asus_wmi, fnlock_default=1 is stock Media/Hotkey mode; fnlock_default=0 flips 0x00100023 to F1-F12 mode.
    mod_stage="${WORK_DIR}/modprobe-fn-lock.conf"
    cat > "$mod_stage" <<'MOD_EOF'
# Force hardware Fn-Lock (F1-F12 primary mode) at kernel module initialization
options asus_wmi fnlock_default=0
options hid_apple fnmode=2
MOD_EOF
    chmod 0644 "$mod_stage"
    install_atomic_0644 "$mod_stage" "${ROOT}/etc/modprobe.d/fn-lock.conf" "${ROOT}/etc/hosts" "u:object_r:cros_conf_file:s0"

    # 2. Upstart boot job (/etc/init/fn-lock.conf) enforcing sysfs EC/WMI/HID Fn-Lock on boot
    upstart_stage="${WORK_DIR}/fn-lock.conf"
    cat > "$upstart_stage" <<'UPSTART_EOF'
description "Force hardware Fn-Lock (F1-F12 function keys) active on boot"
author "chromium-os-systems-engineering"

start on started boot-services
oom score -100
task

script
    set -u
    umask 022
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin"

    write_sysfs_if_writable() {
        sys_p="$1"
        val="$2"
        if [ -f "$sys_p" ] && [ ! -L "$sys_p" ] && [ -w "$sys_p" ]; then
            printf '%s\n' "$val" > "$sys_p" 2>/dev/null || true
        fi
    }

    # HID Apple / generic Fn-mode parameter (2 = F1-F12 without holding Fn)
    write_sysfs_if_writable "/sys/module/hid_apple/parameters/fnmode" "2"

    # Platform WMI / EC fn_lock sysfs attributes (ASUS, Lenovo IdeaPad/ThinkPad, MSI, LG, Huawei)
    for fn_attr in \
        /sys/devices/platform/asus-nb-wmi/fn_lock \
        /sys/bus/platform/drivers/ideapad_acpi/*/fn_lock \
        /sys/devices/platform/thinkpad_acpi/fn_lock \
        /sys/devices/platform/msi-ec/fn_lock \
        /sys/devices/platform/lg-laptop/fn_lock \
        /sys/devices/platform/huawei-wmi/fn_lock_state
    do
        write_sysfs_if_writable "$fn_attr" "1"
    done
end script
UPSTART_EOF
    chmod 0644 "$upstart_stage"
    install_atomic_0644 "$upstart_stage" "${ROOT}/etc/init/fn-lock.conf" "${ROOT}/etc/init/boot-services.conf" "u:object_r:cros_conf_file:s0"

    # 3. udev rule (/etc/udev/rules.d/99-fn-lock.rules) for hotplugged HID keyboards
    udev_stage="${WORK_DIR}/99-fn-lock.rules"
    cat > "$udev_stage" <<'UDEV_EOF'
# Keep Fn-Lock / F1-F12 mode active when keyboards attach or resume
ACTION=="add|change", SUBSYSTEM=="module", KERNEL=="hid_apple", ATTR{parameters/fnmode}="2"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="asus-nb-wmi", TEST=="fn_lock", ATTR{fn_lock}="1"
UDEV_EOF
    chmod 0644 "$udev_stage"
    install_atomic_0644 "$udev_stage" "${ROOT}/etc/udev/rules.d/99-fn-lock.rules" "${ROOT}/lib/udev/rules.d/91-chromeos-keyboard.rules" "u:object_r:cros_udev_rules_file:s0"

    # 4. ChromeOS Ash recommended policy (/etc/opt/chrome/policies/recommended/fn_lock_top_row.json)
    #    Ensures ChromeOS treats top-row keys on internal keyboards (--has-chromeos-keyboard) as F1-F12
    #    immediately on boot while still allowing manual override in Settings -> Device -> Keyboard.
    pol_stage="${WORK_DIR}/fn_lock_top_row.json"
    cat > "$pol_stage" <<'POL_EOF'
{
  "KeyboardDefaultToFunctionKeys": true
}
POL_EOF
    chmod 0644 "$pol_stage"
    install_atomic_0644 "$pol_stage" "${ROOT}/etc/opt/chrome/policies/recommended/fn_lock_top_row.json" "${ROOT}/etc/hosts" "u:object_r:cros_conf_file:s0"

    if [ "$LIVE" -eq 1 ]; then
        if command -v initctl >/dev/null 2>&1; then
            run_priv initctl reload-configuration
            run_priv initctl start fn-lock 2>/dev/null || true
        fi
        if command -v udevadm >/dev/null 2>&1; then
            run_priv udevadm control --reload-rules
        fi
    fi
}

run_live_tests() {
    printf '=== [04-fn-lock-boot] Non-Disruptive Live Verification ===\n'
    err=0

    for cfg in \
        "${ROOT}/etc/init/fn-lock.conf" \
        "${ROOT}/etc/udev/rules.d/99-fn-lock.rules" \
        "${ROOT}/etc/modprobe.d/fn-lock.conf" \
        "${ROOT}/etc/opt/chrome/policies/recommended/fn_lock_top_row.json"
    do
        if [ -f "$cfg" ] && [ "$(stat -c '%u:%g:%a' "$cfg")" = "0:0:644" ]; then
            printf '[PASS] Verified %s (root:root 0644)\n' "$cfg"
        else
            printf '[FAIL] Missing or invalid permissions on %s\n' "$cfg" >&2
            err=1
        fi
    done

    if grep -qF "fnlock_default=0" "${ROOT}/etc/modprobe.d/fn-lock.conf"; then
        printf '[PASS] Verified asus_wmi fnlock_default=0 in %s/etc/modprobe.d/fn-lock.conf\n' "$ROOT"
    else
        printf '[FAIL] fnlock_default=0 missing from %s/etc/modprobe.d/fn-lock.conf\n' "$ROOT" >&2
        err=1
    fi

    if grep -qF '"KeyboardDefaultToFunctionKeys": true' "${ROOT}/etc/opt/chrome/policies/recommended/fn_lock_top_row.json"; then
        printf '[PASS] Verified KeyboardDefaultToFunctionKeys policy in %s/etc/opt/chrome/policies/recommended/fn_lock_top_row.json\n' "$ROOT"
    else
        printf '[FAIL] KeyboardDefaultToFunctionKeys missing from %s/etc/opt/chrome/policies/recommended/fn_lock_top_row.json\n' "$ROOT" >&2
        err=1
    fi

    if [ "$LIVE" -eq 1 ]; then
        if run_priv initctl check-config fn-lock; then
            printf '[PASS] Upstart initctl check-config fn-lock succeeded (0 unreachable events)\n'
        else
            printf '[FAIL] Upstart initctl check-config fn-lock failed\n' >&2
            err=1
        fi

        if run_priv udevadm control --reload-rules; then
            printf '[PASS] udevadm control --reload-rules succeeded\n'
        else
            printf '[FAIL] udevadm control --reload-rules failed\n' >&2
            err=1
        fi

        if [ -r /sys/module/asus_wmi/parameters/fnlock_default ]; then
            IFS= read -r asus_fn < /sys/module/asus_wmi/parameters/fnlock_default || asus_fn=""
            printf '[INFO] Current runtime kernel asus_wmi fnlock_default=%s (fnlock_default=0 takes effect on next reboot)\n' "$asus_fn"
        fi
        if [ -r /sys/module/hid_apple/parameters/fnmode ]; then
            IFS= read -r apple_fn < /sys/module/hid_apple/parameters/fnmode || apple_fn=""
            if [ "$apple_fn" = "2" ]; then
                printf '[PASS] Live kernel hid_apple fnmode=2 (F1-F12 active)\n'
            else
                printf '[FAIL] Live kernel hid_apple fnmode=%s (expected 2)\n' "$apple_fn" >&2
                err=1
            fi
        fi
    fi

    return "$err"
}

if [ "$ACTION" = "test" ]; then
    run_live_tests
    exit $?
fi

apply_fn_lock

if [ "$LIVE" -eq 1 ]; then
    run_live_tests
fi
