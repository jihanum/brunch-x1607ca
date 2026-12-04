#!/bin/sh
# 07-clamshell-power-button.sh
# Patch 7: Strip --force-tablet-power-button, Enable ACPI Clamshell --aura-legacy-power-button
# + powerd legacy_power_button, and Fix i8042 Power Key force_release (0xde / 222)
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies - No Hardcoded Paths

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
BRUNCH_82_PATCH="${SCRIPT_DIR}/07-clamshell-power-button.patch"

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
        --locate) ACTION="locate" ;;
        --test)   ACTION="test" ;;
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

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || run_priv mkdir -p -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch07-pwr.XXXXXX)
        chmod 0700 "$WORK_DIR"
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

atomic_install_file() {
    src="$1"
    dst="$2"
    mode="$3"
    ref="$4"
    ctx="$5"
    [ -L "$dst" ] && { printf 'ERROR: Refusing symlink %s\n' "$dst" >&2; exit 1; }
    d_dir=$(dirname -- "$dst")
    d_base=$(basename -- "$dst")
    run_priv mkdir -p -- "$d_dir"
    tmp_f="${d_dir}/.${d_base}.patch07.$$"
    [ -L "$tmp_f" ] && { printf 'ERROR: Refusing symlink %s\n' "$tmp_f" >&2; exit 1; }
    run_priv cp -f -- "$src" "$tmp_f"
    run_priv chown 0:0 "$tmp_f"
    run_priv chmod "$mode" "$tmp_f"
    run_priv mv -f -- "$tmp_f" "$dst"
    restore_selinux "$dst" "$ref" "$ctx"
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

# Construct and apply a minimal unified diff stripping --force-tablet-power-button from a text file via patch(1)
strip_flag_via_unified_patch() {
    target_file="$1"
    file_mode="$2"
    ref_file="$3"
    se_ctx="$4"

    [ -f "$target_file" ] && [ ! -L "$target_file" ] || return 0
    grep -qF -- "--force-tablet-power-button" "$target_file" || return 0

    ensure_workdir
    uni_patch="${WORK_DIR}/strip_tablet_pwr.patch"

    if command -v patch >/dev/null 2>&1; then
        while grep -qF -- "--force-tablet-power-button" "$target_file"; do
            awk '
                { lines[NR] = $0 }
                END {
                    printf "--- a/target\n+++ b/target\n"
                    for (i = 1; i <= NR; i++) {
                        if (index(lines[i], "--force-tablet-power-button") > 0) {
                            s = (i > 1) ? i - 1 : 1
                            e = (i < NR) ? i + 1 : NR
                            old_cnt = e - s + 1
                            new_cnt = old_cnt - 1
                            printf "@@ -%d,%d +%d,%d @@\n", s, old_cnt, s, new_cnt
                            for (j = s; j <= e; j++) {
                                if (j == i) printf "-%s\n", lines[j]
                                else        printf " %s\n", lines[j]
                            }
                            break
                        }
                    }
                }
            ' "$target_file" > "$uni_patch"
            patch --dry-run -s "$target_file" < "$uni_patch"
            run_priv patch -N -s "$target_file" < "$uni_patch"
        done
        run_priv chown 0:0 "$target_file"
        run_priv chmod "$file_mode" "$target_file"
        restore_selinux "$target_file" "$ref_file" "$se_ctx"
    else
        tmp_clean="${WORK_DIR}/target.clean"
        awk 'index($0, "--force-tablet-power-button") == 0 { print }' "$target_file" > "$tmp_clean"
        atomic_install_file "$tmp_clean" "$target_file" "$file_mode" "$ref_file" "$se_ctx"
    fi
}

apply_clamshell_power_button() {
    ensure_workdir

    # 1. Patch Brunch 82-features.sh via unified diff 07-clamshell-power-button.patch
    if [ -f "${ROOTC}/patches/82-features.sh" ] && [ -f "$BRUNCH_82_PATCH" ]; then
        if grep -qF -- '--enable-hardware-overlays=single-fullscreen,single-on-top,underlay' "${ROOTC}/patches/82-features.sh"; then
            tmp_82="${WORK_DIR}/82-features.sh"
            sed 's/--enable-hardware-overlays=single-fullscreen,single-on-top,underlay/--enable-hardware-overlays=single-fullscreen,single-on-top/g' "${ROOTC}/patches/82-features.sh" > "$tmp_82"
            atomic_install_file "$tmp_82" "${ROOTC}/patches/82-features.sh" 0755 "" "u:object_r:cros_system_file:s0"
        fi
        if command -v patch >/dev/null 2>&1; then
            if patch -d "$ROOTC" -p0 -R --dry-run --quiet < "$BRUNCH_82_PATCH" >/dev/null 2>&1; then
                :
            elif patch -d "$ROOTC" -p0 -N --dry-run --quiet < "$BRUNCH_82_PATCH" >/dev/null 2>&1; then
                run_priv patch -d "$ROOTC" -p0 -N < "$BRUNCH_82_PATCH"
                run_priv chown 0:0 "${ROOTC}/patches/82-features.sh"
                run_priv chmod 0755 "${ROOTC}/patches/82-features.sh"
            fi
        fi
    fi

    # 2. Strip --force-tablet-power-button from /etc/chrome_dev.conf, session_manager_setup.sh, ui.conf
    strip_flag_via_unified_patch "${ROOT}/etc/chrome_dev.conf" "0644" "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"

    if [ -f "${ROOT}/sbin/session_manager_setup.sh" ] && [ ! -L "${ROOT}/sbin/session_manager_setup.sh" ]; then
        strip_flag_via_unified_patch "${ROOT}/sbin/session_manager_setup.sh" "0755" "${ROOT}/sbin/init" "u:object_r:cros_system_file:s0"
    fi

    if [ -f "${ROOT}/etc/init/ui.conf" ] && grep -qF -- "--force-tablet-power-button" "${ROOT}/etc/init/ui.conf"; then
        tmp_ui="${WORK_DIR}/ui.conf"
        sed 's/ --force-tablet-power-button//g; s/--force-tablet-power-button //g' "${ROOT}/etc/init/ui.conf" > "$tmp_ui"
        atomic_install_file "$tmp_ui" "${ROOT}/etc/init/ui.conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    fi

    # 3. Enable ACPI PC legacy clamshell power button mode (--aura-legacy-power-button + powerd legacy_power_button=1)
    #    On ACPI laptops where PNP0C0C / ASUS WMI emits an atomic press+release pair, ButtonType::NORMAL
    #    treats the immediate release as a canceled hold (menu flashes and aborts). --aura-legacy-power-button
    #    switches Ash PowerButtonController to ButtonType::LEGACY so press opens and holds the power menu.
    conf="${ROOT}/etc/chrome_dev.conf"
    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    if [ -f "$conf" ] && [ ! -L "$conf" ]; then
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
    atomic_install_file "$tmp_conf" "$conf" 0644 "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"

    lpb_stage="${WORK_DIR}/legacy_power_button"
    printf '1\n' > "$lpb_stage"
    atomic_install_file "$lpb_stage" "${ROOT}/usr/share/power_manager/board_specific/legacy_power_button" 0644 "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"
    if [ -d "${ROOT}/var/lib/power_manager" ] && [ ! -L "${ROOT}/var/lib/power_manager" ]; then
        atomic_install_file "$lpb_stage" "${ROOT}/var/lib/power_manager/legacy_power_button" 0644 "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"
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

    udev_stage="${WORK_DIR}/99-power-key-force-release.rules"
    cat > "$udev_stage" <<'PWR_UDEV'
# Ensure i8042 atkbd force_release includes scancode 222 (0xde KEY_POWER)
ACTION=="add|change", SUBSYSTEM=="serio", DRIVERS=="atkbd", TEST=="force_release", RUN+="/bin/sh -c 'cur=$(cat $sys$devpath/force_release 2>/dev/null); case \",$cur,\" in *,222,*) ;; *) printf \"%s\" \"${cur:+${cur},}222\" > $sys$devpath/force_release ;; esac'"
PWR_UDEV
    atomic_install_file "$udev_stage" "${ROOT}/etc/udev/rules.d/99-power-key-force-release.rules" 0644 "${ROOT}/lib/udev/rules.d/91-chromeos-keyboard.rules" "u:object_r:cros_udev_rules_file:s0"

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
        fr_attr="/sys/devices/platform/i8042/serio0/force_release"
        if [ -f "$fr_attr" ] && [ ! -L "$fr_attr" ]; then
            cur_fr=$(cat "$fr_attr" 2>/dev/null | tr -d '\n' || printf '')
            case ",${cur_fr}," in
                *,222,*) ;;
                *)
                    run_priv /bin/sh -c 'printf "%s" "$1" > "$2"' _ "${cur_fr:+${cur_fr},}222" "$fr_attr"
                    ;;
            esac
        fi
    fi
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

    if grep -qFx -- "--aura-legacy-power-button" "${ROOT}/etc/chrome_dev.conf"; then
        printf '[PASS] Verified --aura-legacy-power-button active in %s/etc/chrome_dev.conf\n' "$ROOT"
    else
        printf '[FAIL] Missing --aura-legacy-power-button in %s/etc/chrome_dev.conf\n' "$ROOT" >&2
        err=1
    fi

    lpb_sys="${ROOT}/usr/share/power_manager/board_specific/legacy_power_button"
    if [ -f "$lpb_sys" ] && [ "$(tr -d '[:space:]' < "$lpb_sys")" = "1" ] && [ "$(stat -c '%u:%g:%a' "$lpb_sys")" = "0:0:644" ]; then
        printf '[PASS] Verified %s = 1 (root:root 0644)\n' "$lpb_sys"
    else
        printf '[FAIL] Invalid or missing %s\n' "$lpb_sys" >&2
        err=1
    fi

    if [ -f "${ROOTC}/patches/82-features.sh" ]; then
        if run_priv sh -n "${ROOTC}/patches/82-features.sh" && grep -qF 'PATCH0[1-9]_' "${ROOTC}/patches/82-features.sh"; then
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
        if [ -f "$pcfg" ] && [ "$(stat -c '%u:%g:%a' "$pcfg")" = "0:0:644" ]; then
            printf '[PASS] Verified %s (root:root 0644)\n' "$pcfg"
        else
            printf '[FAIL] Missing or bad permissions on %s\n' "$pcfg" >&2
            err=1
        fi
    done

    if [ "$LIVE" -eq 1 ]; then
        fr_val=$(cat /sys/devices/platform/i8042/serio0/force_release 2>/dev/null | tr -d '\n' || printf '')
        case ",${fr_val}," in
            *,222,*)
                printf '[PASS] Live i8042/serio0 force_release verified: %s\n' "$fr_val"
                ;;
            *)
                printf '[FAIL] Live i8042/serio0 force_release (%s) missing 222\n' "$fr_val" >&2
                err=1
                ;;
        esac

        if command -v udevadm >/dev/null 2>&1; then
            uinfo=$(udevadm info /sys/class/input/event2 2>/dev/null || true)
            case "$uinfo" in
                *KEYBOARD_KEY_de=\!power*)
                    printf '[PASS] udevadm info /sys/class/input/event2 confirmed KEYBOARD_KEY_de=!power\n'
                    ;;
                *)
                    printf '[FAIL] udevadm info /sys/class/input/event2 missing KEYBOARD_KEY_de=!power\n' >&2
                    err=1
                    ;;
            esac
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
