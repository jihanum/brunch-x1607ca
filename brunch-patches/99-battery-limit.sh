#!/bin/sh
# Install ASUS battery charge_control_end_threshold=80 utility and Upstart monitor when set-battery-limit is enabled.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi

PROC_ROOT="${BRUNCH_PROC:-/proc}"
KMSG_DEV="${BRUNCH_KMSG:-/dev/kmsg}"
OPTIONS="${1:-}"

log_kmsg() {
    if [ -w "$KMSG_DEV" ]; then
        printf '%s\n' "$1" > "$KMSG_DEV" 2>/dev/null || true
    fi
    return 0
}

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

REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"

if [ "$set_battery_limit" -eq 1 ]; then
    log_kmsg "brunch: $0 set-battery-limit enabled"
    mkdir -p "${ROOT}/usr/sbin" "${ROOT}/etc/init"

    TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.battery-limit.tmp.XXXXXX")
    if cat > "$TMP_FILE" <<'SCRIPT' && chmod 0755 "$TMP_FILE"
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
    then
        set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
        dst_bl="${ROOT}/usr/sbin/battery-limit"
        [ -L "$dst_bl" ] && rm -f -- "$dst_bl"
        if mv -f -- "$TMP_FILE" "$dst_bl"; then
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

    TMP_FILE=$(mktemp "${ROOT}/etc/init/.battery-limit.conf.tmp.XXXXXX")
    if cat > "$TMP_FILE" <<'INIT' && chmod 0644 "$TMP_FILE"
description "ASUS Vivobook X1607CA Battery Charge Limit Monitor"
author "brunch-patch"

start on started system-services
stop on stopping system-services

respawn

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
    then
        set_selinux_ctx "$TMP_FILE" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
        dst_blc="${ROOT}/etc/init/battery-limit.conf"
        [ -L "$dst_blc" ] && rm -f -- "$dst_blc"
        if mv -f -- "$TMP_FILE" "$dst_blc"; then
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
else
    rm -f -- "${ROOT}/etc/init/battery-limit.conf"
fi

exit "$ret"
