#!/bin/sh
# Configure ASUS X1607CA event-driven power profile controller (/usr/bin/x1607ca-power) and Upstart job.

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

REF_BIN="${ROOT}/usr/bin/amixer"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/sbin/alsactl"
REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"

mkdir -p "${ROOT}/usr/bin" "${ROOT}/etc/init"
TMP_FILE=$(mktemp "${ROOT}/usr/bin/.x1607ca-power.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'POWER_EOF' && chmod 0755 "$TMP_FILE"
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
then
    set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/usr/bin/x1607ca-power"; then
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

TMP_FILE=$(mktemp "${ROOT}/etc/init/.x1607ca-power.conf.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'EOF' && chmod 0644 "$TMP_FILE"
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
EOF
then
    set_selinux_ctx "$TMP_FILE" "$REF_INIT" "u:object_r:cros_conf_file:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/etc/init/x1607ca-power.conf"; then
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

if [ "$LIVE" -eq 1 ]; then
    initctl reload-configuration 2>/dev/null || true
    stop x1607ca-power 2>/dev/null || true
    start x1607ca-power 2>/dev/null || true
fi

exit "$ret"
