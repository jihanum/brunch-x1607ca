#!/bin/sh
# 04-fn-lock-boot.sh
# Patch 4: Force Fn-Lock (F1-F12 Default) Active Immediately on Boot
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ -z "$ROOT" ] && LIVE=1 || LIVE=0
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
STAGING_TMP=""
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
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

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

install_atomic_0644() {
    src_f="$1"
    dst_f="$2"
    ref_f="$3"
    se_ctx="$4"
    if [ -L "$dst_f" ] || [ -d "$dst_f" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$dst_f" >&2
        exit 1
    fi
    dst_dir=$(dirname -- "$dst_f")
    dst_base=$(basename -- "$dst_f")
    ensure_dir_ctx "$dst_dir" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    STAGING_TMP=$(run_priv mktemp "${dst_dir}/.${dst_base}.XXXXXX")
    run_priv cp -f -- "$src_f" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod 0644 -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref_f" "$se_ctx"
    run_priv mv -f -- "$STAGING_TMP" "$dst_f"
    STAGING_TMP=""
}

apply_fn_lock() {
    [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
    WORK_DIR=$(mktemp -d /tmp/patch04-fnlock.XXXXXX)
    chmod 0700 "$WORK_DIR"

    mod_stage="${WORK_DIR}/modprobe-fn-lock.conf"
    cat > "$mod_stage" <<'MOD_EOF'
# Force hardware Fn-Lock (F1-F12 primary mode) at kernel module initialization
options asus_wmi fnlock_default=0
options hid_apple fnmode=2
MOD_EOF
    chmod 0644 "$mod_stage"
    install_atomic_0644 "$mod_stage" "${ROOT}/etc/modprobe.d/fn-lock.conf" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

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
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

    write_sysfs_if_writable() {
        sys_p="$1"
        val="$2"
        if [ -f "$sys_p" ] && [ ! -L "$sys_p" ] && [ -w "$sys_p" ]; then
            printf '%s\n' "$val" > "$sys_p" 2>/dev/null || true
        fi
    }

    write_sysfs_if_writable "/sys/module/hid_apple/parameters/fnmode" "2"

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

    udev_stage="${WORK_DIR}/99-fn-lock.rules"
    cat > "$udev_stage" <<'UDEV_EOF'
# Keep Fn-Lock / F1-F12 mode active when keyboards attach or resume
ACTION=="add|change", SUBSYSTEM=="module", KERNEL=="hid_apple", ATTR{parameters/fnmode}="2"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="asus-nb-wmi", TEST=="fn_lock", ATTR{fn_lock}="1"
UDEV_EOF
    chmod 0644 "$udev_stage"
    install_atomic_0644 "$udev_stage" "${ROOT}/etc/udev/rules.d/99-fn-lock.rules" "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

    pol_stage="${WORK_DIR}/fn_lock_top_row.json"
    cat > "$pol_stage" <<'POL_EOF'
{
  "KeyboardDefaultToFunctionKeys": true
}
POL_EOF
    chmod 0644 "$pol_stage"
    install_atomic_0644 "$pol_stage" "${ROOT}/etc/opt/chrome/policies/recommended/fn_lock_top_row.json" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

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
        if [ -f "$cfg" ] && [ ! -L "$cfg" ] && [ "$(stat -c '%u:%g:%a' "$cfg")" = "0:0:644" ]; then
            printf '[PASS] Verified %s (root:root 0644)\n' "$cfg"
        else
            printf '[FAIL] Missing or invalid permissions on %s\n' "$cfg" >&2
            err=1
        fi
    done

    if [ -f "${ROOT}/etc/modprobe.d/fn-lock.conf" ] && grep -qF "fnlock_default=0" "${ROOT}/etc/modprobe.d/fn-lock.conf"; then
        printf '[PASS] Verified asus_wmi fnlock_default=0 in %s/etc/modprobe.d/fn-lock.conf\n' "$ROOT"
    else
        printf '[FAIL] fnlock_default=0 missing from %s/etc/modprobe.d/fn-lock.conf\n' "$ROOT" >&2
        err=1
    fi

    if [ -f "${ROOT}/etc/opt/chrome/policies/recommended/fn_lock_top_row.json" ] && \
       grep -qF '"KeyboardDefaultToFunctionKeys": true' "${ROOT}/etc/opt/chrome/policies/recommended/fn_lock_top_row.json"; then
        printf '[PASS] Verified KeyboardDefaultToFunctionKeys policy in %s/etc/opt/chrome/policies/recommended/fn_lock_top_row.json\n' "$ROOT"
    else
        printf '[FAIL] KeyboardDefaultToFunctionKeys missing from %s/etc/opt/chrome/policies/recommended/fn_lock_top_row.json\n' "$ROOT" >&2
        err=1
    fi

    if [ "$LIVE" -eq 1 ]; then
        if command -v initctl >/dev/null 2>&1; then
            if run_priv initctl check-config fn-lock; then
                printf '[PASS] Upstart initctl check-config fn-lock succeeded (0 unreachable events)\n'
            else
                printf '[FAIL] Upstart initctl check-config fn-lock failed\n' >&2
                err=1
            fi
        fi

        if [ -r /sys/module/asus_wmi/parameters/fnlock_default ]; then
            IFS= read -r asus_fn < /sys/module/asus_wmi/parameters/fnlock_default || true
            printf '[INFO] Current runtime kernel asus_wmi fnlock_default=%s\n' "${asus_fn:-unknown}"
        fi
        if [ -r /sys/module/hid_apple/parameters/fnmode ]; then
            IFS= read -r apple_fn < /sys/module/hid_apple/parameters/fnmode || true
            if [ "${apple_fn:-}" = "2" ]; then
                printf '[PASS] Live kernel hid_apple fnmode=2 (F1-F12 active)\n'
            else
                printf '[FAIL] Live kernel hid_apple fnmode=%s (expected 2)\n' "${apple_fn:-missing}" >&2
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
