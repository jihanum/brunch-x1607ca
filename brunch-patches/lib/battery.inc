apply_battery_limit() {
    ensure_workdir
    set_battery_limit=0
    set -f
    OLD_IFS=$IFS
    IFS=",$IFS"
    for opt in $OPTIONS; do
        case "$opt" in
            set-battery-limit|set_battery_limit|set-battery-limit=1|set_battery_limit=1) set_battery_limit=1 ;;
        esac
    done
    IFS=$OLD_IFS

    # A space in the EFI options list puts the next flag outside options=.
    cmdline_raw=""
    [ -r "${PROC_ROOT}/cmdline" ] && IFS= read -r cmdline_raw < "${PROC_ROOT}/cmdline" 2>/dev/null || true
    for arg in $cmdline_raw; do
        case "$arg" in
            set-battery-limit|set_battery_limit|set-battery-limit=1|set_battery_limit=1) set_battery_limit=1 ;;
        esac
    done
    set +f

    if [ "$set_battery_limit" -eq 1 ]; then
        log_kmsg "brunch: $0 set-battery-limit enabled"
        tmp_bl="${WORK_DIR}/battery-limit"
        cat > "$tmp_bl" <<'SCRIPT'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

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
        atomic_install_file "$tmp_bl" "${ROOT}/usr/sbin/battery-limit" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" || mark_err 8

        tmp_blc="${WORK_DIR}/battery-limit.conf"
        cat > "$tmp_blc" <<'INIT'
description "Set ASUS charging threshold at startup. Power watcher handles resume and drift."
start on started system-services
task
exec /usr/sbin/battery-limit --force
INIT
        atomic_install_file "$tmp_blc" "${ROOT}/etc/init/battery-limit.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 8
    else
        run_priv rm -f -- "${ROOT}/etc/init/battery-limit.conf"
    fi
}
