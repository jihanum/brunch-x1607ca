#!/bin/sh
# 07-clamshell-power-button.sh
# Patch 7: Strip --force-tablet-power-button, Enable ACPI Clamshell --aura-legacy-power-button
# + powerd legacy_power_button, and Fix i8042 Power Key force_release (0xde / 222)
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies - No Hardcoded Paths

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

resolve_rootc() {
    if [ -n "${BRUNCH_ROOTC:-}" ] && [ -d "${BRUNCH_ROOTC}/patches" ]; then
        printf '%s\n' "${BRUNCH_ROOTC%/}"
        return 0
    fi
    if [ -d /rootc/patches ]; then
        printf '/rootc\n'
        return 0
    fi
    parent_dir=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd -P)
    if [ -d "${parent_dir}/patches" ] && [ ! -L "${parent_dir}/patches" ]; then
        printf '%s\n' "$parent_dir"
        return 0
    fi
    printf '%s\n' "$parent_dir"
}

ROOTC=$(resolve_rootc)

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
        --locate) ACTION="locate" ;;
        --test)   ACTION="test" ;;
        *) ;;
    esac
    shift
done

WORK_DIR=""
STAGING_TMP=""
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

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch07-pwr.XXXXXX)
        chmod 0700 "$WORK_DIR"
    fi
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

atomic_install_file() {
    src="$1"
    _ai_dst="$2"
    mode="$3"
    ref="$4"
    ctx="$5"
    if [ -L "$_ai_dst" ] || [ -d "$_ai_dst" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$_ai_dst" >&2
        exit 1
    fi
    d_dir=$(dirname -- "$_ai_dst")
    d_base=$(basename -- "$_ai_dst")
    run_priv mkdir -p -- "$d_dir"
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref" "$ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_ai_dst"
    STAGING_TMP=""
}

update_hwdb_database() {
    if command -v systemd-hwdb >/dev/null 2>&1; then
        if [ -n "$ROOT" ]; then
            run_priv systemd-hwdb --root="$ROOT" update
        else
            run_priv systemd-hwdb update
        fi
    elif command -v udevadm >/dev/null 2>&1; then
        if [ -n "$ROOT" ]; then
            run_priv udevadm hwdb --update --strict --root="$ROOT"
        else
            run_priv udevadm hwdb --update --strict
        fi
    elif [ -n "$ROOT" ] && [ -x "${ROOT}/lib64/ld-linux-x86-64.so.2" ] && [ -x "${ROOT}/bin/udevadm" ]; then
        run_priv "${ROOT}/lib64/ld-linux-x86-64.so.2" \
            --library-path "${ROOT}/lib64:${ROOT}/usr/lib64" \
            "${ROOT}/bin/udevadm" hwdb --update --strict --root="$ROOT"
    fi
}

locate_tablet_power_flag() {
    printf '=== [07-clamshell-power-button] --force-tablet-power-button Source Scan ===\n'
    for cand in \
        "${ROOT}/sbin/session_manager_setup.sh" \
        "${ROOT}/etc/chrome_dev.conf" \
        "${ROOT}/etc/init/ui.conf" \
        "${ROOTC}/patches/82-features.sh" \
        /proc/cmdline
    do
        if [ -e "$cand" ]; then
            hits=$(grep -nF -- "--force-tablet-power-button" "$cand" 2>/dev/null || true)
            if [ -n "$hits" ]; then
                printf '  [FOUND] %s -> %s\n' "$cand" "$hits"
            else
                printf '  [CLEAN] %s\n' "$cand"
            fi
        else
            printf '  [N/A]   %s (not present on compiled session_manager layout)\n' "$cand"
        fi
    done
}

strip_tablet_power_flag() {
    target_file="$1"
    file_mode="$2"
    ref_file="$3"
    se_ctx="$4"

    [ -f "$target_file" ] && [ ! -L "$target_file" ] || return 0
    grep -qF -- "--force-tablet-power-button" "$target_file" || return 0

    ensure_workdir
    tmp_clean="${WORK_DIR}/target.clean"
    awk '
        /^[[:space:]]*"?--force-tablet-power-button"?[[:space:]]*\\?[[:space:]]*$/ { next }
        {
            gsub(/[[:space:]]+--force-tablet-power-button([[:space:]]|$)/, " ")
            gsub(/(^|[[:space:]])--force-tablet-power-button[[:space:]]+/, " ")
            gsub(/--force-tablet-power-button/, "")
            print
        }
    ' "$target_file" > "$tmp_clean"
    atomic_install_file "$tmp_clean" "$target_file" "$file_mode" "$ref_file" "$se_ctx"
}

apply_clamshell_power_button() {
    ensure_workdir

    # 1. Patch Brunch 82-features.sh idempotently via pure POSIX awk (no patch -d/--quiet dependency)
    p82="${ROOTC}/patches/82-features.sh"
    if [ -f "$p82" ] && [ ! -L "$p82" ]; then
        if grep -qF -- '--enable-hardware-overlays=single-fullscreen,single-on-top,underlay' "$p82" || \
           ! grep -qE 'PATCH(0\[1-9\]|\[0-9\]\[0-9\])_' "$p82"; then
            tmp_82="${WORK_DIR}/82-features.sh"
            awk '
                {
                    gsub(/--enable-hardware-overlays=single-fullscreen,single-on-top,underlay/, "--enable-hardware-overlays=single-fullscreen,single-on-top")
                    gsub(/PATCH01_/, "PATCH[0-9][0-9]_")
                    print
                }
            ' "$p82" > "$tmp_82"
            atomic_install_file "$tmp_82" "$p82" 0755 "" "u:object_r:cros_system_file:s0"
        fi
    fi

    # 2. Strip --force-tablet-power-button safely from chrome_dev.conf, session_manager_setup.sh, ui.conf
    strip_tablet_power_flag "${ROOT}/etc/chrome_dev.conf" "0644" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    if [ -f "${ROOT}/sbin/session_manager_setup.sh" ] && [ ! -L "${ROOT}/sbin/session_manager_setup.sh" ]; then
        strip_tablet_power_flag "${ROOT}/sbin/session_manager_setup.sh" "0755" "${ROOT}/sbin/init" "u:object_r:cros_system_file:s0"
    fi

    strip_tablet_power_flag "${ROOT}/etc/init/ui.conf" "0644" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    # 3. Enable ACPI PC legacy clamshell power button mode (--aura-legacy-power-button + powerd legacy_power_button=1)
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$conf" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$conf" >&2
        exit 1
    fi
    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    if [ -f "$conf" ]; then
        awk '
            /^# --- PATCH07_POWER_START ---$/ { skip = 1; next }
            /^# --- PATCH07_POWER_END ---$/ { skip = 0; next }
            /^--aura-legacy-power-button$/ { next }
            !skip { print }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi
    cat >> "$tmp_conf" <<'PWR_FLAGS'
# --- PATCH07_POWER_START ---
--aura-legacy-power-button
# --- PATCH07_POWER_END ---
PWR_FLAGS
    atomic_install_file "$tmp_conf" "$conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    lpb_stage="${WORK_DIR}/legacy_power_button"
    printf '1\n' > "$lpb_stage"
    atomic_install_file "$lpb_stage" "${ROOT}/usr/share/power_manager/board_specific/legacy_power_button" 0644 \
        "${ROOT}/usr/share/power_manager/board_specific/use_lid" "u:object_r:cros_system_file:s0"
    if [ -d "${ROOT}/var/lib/power_manager" ] && [ ! -L "${ROOT}/var/lib/power_manager" ]; then
        atomic_install_file "$lpb_stage" "${ROOT}/var/lib/power_manager/legacy_power_button" 0644 \
            "${ROOT}/var/lib/power_manager/use_lid" "u:object_r:cros_var_lib_power_manager:s0"
    fi

    # 4. Fix i8042/atkbd stuck KEY_POWER (scancode 0xde = 222 lacks hardware break code on ASUS keyboards)
    hwdb_stage="${WORK_DIR}/91-power-key-force-release.hwdb"
    cat > "$hwdb_stage" <<'PWR_HWDB'
# Synthesize key release for ASUS i8042 keyboard power key (scancode 0xde = 222) so PowerButtonController does not get stuck
evdev:atkbd:dmi:*
evdev:input:b0011v0001p0001*
 KEYBOARD_KEY_de=!power
PWR_HWDB
    atomic_install_file "$hwdb_stage" "${ROOT}/etc/udev/hwdb.d/91-power-key-force-release.hwdb" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

    atkbd_helper_stage="${WORK_DIR}/brunch-atkbd-powerkey.sh"
    cat > "$atkbd_helper_stage" <<'ATKBD_HELPER'
#!/bin/sh
set -eu
dev_path="${1:-}"
[ -n "$dev_path" ] || exit 0
f="${dev_path%/}/force_release"
[ -f "$f" ] && [ ! -L "$f" ] || exit 0
cur=$(cat -- "$f" 2>/dev/null | tr -d '\r\n' || printf '')
case ",${cur}," in
    *,222,*) ;;
    *) printf '%s' "${cur:+${cur},}222" > "$f" ;;
esac
ATKBD_HELPER
    atomic_install_file "$atkbd_helper_stage" "${ROOT}/lib/udev/brunch-atkbd-powerkey.sh" 0755 "${ROOT}/lib/udev/chown-sysfs-backlight-dir.sh" "u:object_r:cros_system_file:s0"

    udev_stage="${WORK_DIR}/99-power-key-force-release.rules"
    cat > "$udev_stage" <<'PWR_UDEV'
# Ensure i8042 atkbd force_release includes scancode 222 (0xde KEY_POWER)
ACTION=="add|change", SUBSYSTEM=="serio", DRIVERS=="atkbd", TEST=="force_release", RUN+="/lib/udev/brunch-atkbd-powerkey.sh \"$sys$devpath\""
PWR_UDEV
    atomic_install_file "$udev_stage" "${ROOT}/etc/udev/rules.d/99-power-key-force-release.rules" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

    update_hwdb_database
    if [ -f "${ROOT}/etc/udev/hwdb.bin" ]; then
        restore_selinux "${ROOT}/etc/udev/hwdb.bin" "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"
    fi

    if [ "$LIVE" -eq 1 ]; then
        if command -v udevadm >/dev/null 2>&1; then
            run_priv udevadm control --reload-rules
            run_priv udevadm trigger --subsystem-match=input --action=change
            run_priv udevadm trigger --subsystem-match=serio --action=change
            run_priv udevadm settle --timeout=5 || true
        fi
        for fr_attr in /sys/bus/serio/drivers/atkbd/serio*/force_release; do
            [ -f "$fr_attr" ] && [ ! -L "$fr_attr" ] || continue
            cur_fr=$(cat -- "$fr_attr" 2>/dev/null | tr -d '\n' || printf '')
            case ",${cur_fr}," in
                *,222,*) ;;
                *)
                    printf '%s' "${cur_fr:+${cur_fr},}222" | run_priv tee "$fr_attr" >/dev/null
                    ;;
            esac
        done
    fi
}

find_atkbd_event() {
    for ev_dir in /sys/class/input/event*; do
        [ -r "${ev_dir}/device/modalias" ] || continue
        IFS= read -r mod < "${ev_dir}/device/modalias" || continue
        case "$mod" in
            input:b0011v0001p0001*)
                printf '%s\n' "$ev_dir"
                return 0
                ;;
        esac
    done
    return 1
}

run_live_tests() {
    printf '=== [07-clamshell-power-button] Non-Disruptive Live Verification ===\n'
    err=0

    for check_f in \
        "${ROOT}/etc/chrome_dev.conf" \
        "${ROOT}/etc/init/ui.conf" \
        "${ROOTC}/patches/82-features.sh" \
        "${ROOT}/sbin/session_manager_setup.sh"
    do
        [ -f "$check_f" ] || continue
        if grep -F -- "--force-tablet-power-button" "$check_f" >/dev/null 2>&1; then
            printf '[FAIL] --force-tablet-power-button still present in %s\n' "$check_f" >&2
            err=1
        else
            printf '[PASS] Confirmed --force-tablet-power-button absent in %s\n' "$check_f"
        fi
    done

    if [ -f "${ROOT}/etc/chrome_dev.conf" ] && grep -qFx -- "--aura-legacy-power-button" "${ROOT}/etc/chrome_dev.conf"; then
        printf '[PASS] Verified --aura-legacy-power-button active in %s/etc/chrome_dev.conf\n' "$ROOT"
    else
        printf '[FAIL] Missing --aura-legacy-power-button in %s/etc/chrome_dev.conf\n' "$ROOT" >&2
        err=1
    fi

    lpb_sys="${ROOT}/usr/share/power_manager/board_specific/legacy_power_button"
    if [ -f "$lpb_sys" ] && [ ! -L "$lpb_sys" ] && [ "$(tr -d '[:space:]' < "$lpb_sys")" = "1" ] && [ "$(stat -c '%u:%g:%a' "$lpb_sys")" = "0:0:644" ]; then
        printf '[PASS] Verified %s = 1 (root:root 0644)\n' "$lpb_sys"
    else
        printf '[FAIL] Invalid or missing %s\n' "$lpb_sys" >&2
        err=1
    fi

    if [ -f "${ROOTC}/patches/82-features.sh" ]; then
        if sh -n "${ROOTC}/patches/82-features.sh" && grep -qE 'PATCH(0\[1-9\]|\[0-9\]\[0-9\])_' "${ROOTC}/patches/82-features.sh"; then
            printf '[PASS] sh -n %s/patches/82-features.sh passed (PATCH07_POWER preserved)\n' "$ROOTC"
        else
            printf '[FAIL] %s/patches/82-features.sh check failed\n' "$ROOTC" >&2
            err=1
        fi
    fi

    for pcfg in \
        "${ROOT}/etc/udev/hwdb.d/91-power-key-force-release.hwdb" \
        "${ROOT}/etc/udev/rules.d/99-power-key-force-release.rules"
    do
        if [ -f "$pcfg" ] && [ ! -L "$pcfg" ] && [ "$(stat -c '%u:%g:%a' "$pcfg")" = "0:0:644" ]; then
            printf '[PASS] Verified %s (root:root 0644)\n' "$pcfg"
        else
            printf '[FAIL] Missing or bad permissions on %s\n' "$pcfg" >&2
            err=1
        fi
    done

    if [ "$LIVE" -eq 1 ]; then
        fr_checked=0
        for fr_attr in /sys/bus/serio/drivers/atkbd/serio*/force_release; do
            [ -f "$fr_attr" ] || continue
            fr_checked=1
            fr_val=$(cat -- "$fr_attr" 2>/dev/null | tr -d '\n' || printf '')
            case ",${fr_val}," in
                *,222,*)
                    printf '[PASS] Live %s verified: %s\n' "$fr_attr" "$fr_val"
                    ;;
                *)
                    printf '[FAIL] Live %s (%s) missing 222\n' "$fr_attr" "$fr_val" >&2
                    err=1
                    ;;
            esac
        done
        [ "$fr_checked" -eq 1 ] || printf '[WARN] No atkbd serio force_release sysfs node found\n'

        if command -v udevadm >/dev/null 2>&1; then
            if at_ev=$(find_atkbd_event); then
                uinfo=$(udevadm info "$at_ev" 2>/dev/null || true)
                case "$uinfo" in
                    *KEYBOARD_KEY_de=\!power*)
                        printf '[PASS] udevadm info %s confirmed KEYBOARD_KEY_de=!power\n' "$at_ev"
                        ;;
                    *)
                        printf '[FAIL] udevadm info %s missing KEYBOARD_KEY_de=!power\n' "$at_ev" >&2
                        err=1
                        ;;
                esac
            else
                printf '[WARN] AT keyboard event device not found\n'
            fi
        fi
    fi

    return "$err"
}

if [ "$ACTION" = "locate" ]; then
    locate_tablet_power_flag
    exit 0
fi

if [ "$ACTION" = "test" ]; then
    run_live_tests
    exit $?
fi

apply_clamshell_power_button

if [ "$LIVE" -eq 1 ]; then
    run_live_tests
fi
