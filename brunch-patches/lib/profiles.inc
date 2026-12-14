apply_power_profile_daemon() {
    ensure_workdir
    tmp_pwr="${WORK_DIR}/x1607ca-power"
    cat > "$tmp_pwr" <<'POWER_EOF'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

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
GPU_BOOST_FLAG="${RUN_DIR}/brunch-gpu-boost-active"
PM_DEST=org.chromium.PowerManager
PM_PATH=/org/chromium/PowerManager
PM_GET_BSM=org.chromium.PowerManager.GetBatterySaverModeState
APPLY_LOCK="${RUN_DIR}/x1607ca-power-apply.lock"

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
    _ps_out=unknown
    _mains= _usb= _battery=
    for dev in "$SUPPLIES"/*; do
        [ -d "$dev" ] || continue
        read_val_var "$dev/scope"
        [ "$_rval" != Device ] || continue
        _scope=$_rval
        read_val_var "$dev/type"
        case "$_rval:${dev##*/}" in
            Battery:*)
                read_val_var "$dev/status"
                case "$_rval" in
                    Discharging) _battery=battery ;;
                    Charging) _battery=ac ;;
                esac ;;
            Mains:*|:ACAD)
                read_val_var "$dev/online"
                case "$_rval" in
                    1) _ps_out=ac; return 0 ;;
                    0) _mains=battery ;;
                esac ;;
            USB:*|USB_*:*|Wireless:*)
                [ "$_scope" = System ] || continue
                read_val_var "$dev/online"
                [ "$_rval" != 1 ] || _usb=ac ;;
        esac
    done
    case "$_battery:$_usb" in
        battery:*) _ps_out=battery ;;
        ac:*|*:ac) _ps_out=ac ;;
        *) _ps_out=${_mains:-unknown} ;;
    esac
}

power_source() {
    power_source_var
    printf '%s\n' "$_ps_out"
}

battery_saver_active() {
    command -v dbus-send >/dev/null 2>&1 || return 1
    _bsm_out=$(dbus-send --system --print-reply --reply-timeout=1000 --dest="$PM_DEST" "$PM_PATH" "$PM_GET_BSM" 2>/dev/null || true)
    [ -n "$_bsm_out" ] || return 1
    printf '%s\n' "$_bsm_out" | awk '
        /array of bytes \[/ { in_arr = 1 }
        in_arr {
            line = $0
            sub(/^.*array of bytes \[/, "", line)
            if (line ~ /\]/) {
                sub(/\].*$/, "", line)
                stop_arr = 1
            }
            m = split(line, tok, /[[:space:]]+/)
            for (i = 1; i <= m; i++) {
                if (tok[i] ~ /^[0-9a-fA-F][0-9a-fA-F]$/) {
                    b[n++] = strtonum_hex(tok[i])
                }
            }
            if (stop_arr) in_arr = 0
        }
        function hex_digit(c,    p) {
            p = index("0123456789abcdef", tolower(c))
            return p > 0 ? p - 1 : 0
        }
        function strtonum_hex(s) {
            return hex_digit(substr(s, 1, 1)) * 16 + hex_digit(substr(s, 2, 1))
        }
        END {
            idx = 0
            enabled = 0
            while (idx < n) {
                tag = 0; mul = 1; ok = 0
                while (idx < n) {
                    byte = b[idx++]
                    tag += (byte % 128) * mul
                    mul *= 128
                    if (byte < 128) { ok = 1; break }
                }
                if (!ok) break
                wire = tag % 8
                field = int(tag / 8)
                if (wire == 0) {
                    nz = 0; ok = 0
                    while (idx < n) {
                        byte = b[idx++]
                        if ((byte % 128) != 0) nz = 1
                        if (byte < 128) { ok = 1; break }
                    }
                    if (!ok) break
                    if (field == 1) enabled = nz
                } else if (wire == 1) {
                    idx += 8
                } else if (wire == 2) {
                    len = 0; mul = 1; ok = 0
                    while (idx < n) {
                        byte = b[idx++]
                        len += (byte % 128) * mul
                        mul *= 128
                        if (byte < 128) { ok = 1; break }
                    }
                    if (!ok) break
                    idx += len
                } else if (wire == 5) {
                    idx += 4
                } else {
                    break
                }
            }
            exit (enabled ? 0 : 1)
        }
    '
}

gpu_boost_flag_present() {
    [ -f "$GPU_BOOST_FLAG" ] && [ ! -L "$GPU_BOOST_FLAG" ] || return 1
    _gbf_uid=$(stat -c '%u' "$GPU_BOOST_FLAG" 2>/dev/null || printf 'invalid')
    if [ "${X1607CA_POWER_ALLOW_NONROOT:-0}" = "1" ]; then
        [ "$_gbf_uid" = "0" ] || [ "$_gbf_uid" = "$(id -u)" ]
    else
        [ "$_gbf_uid" = "0" ]
    fi
}

gpu_boost_active() {
    gpu_boost_flag_present && ! battery_saver_active
}

resolve_desired() {
    get_mode_var; des_mode="$_mode_out"
    power_source_var; des_source="$_ps_out"
    des_target="$des_mode"
    if [ "$des_mode" = "auto" ]; then
        case "$des_source" in
            battery)
                if battery_saver_active; then
                    des_target="quiet"
                elif gpu_boost_active; then
                    des_target="balanced"
                else
                    des_target="quiet"
                fi
                ;;
            ac) des_target="performance" ;;
            *) return 1 ;;
        esac
    fi
    case "$des_target" in
        quiet) des_epp="balance_power"; des_hwp_boost="0" ;;
        balanced) des_epp="balance_performance"; des_hwp_boost="1" ;;
        performance) des_epp="performance"; des_hwp_boost="1" ;;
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

epp_acceptable() {
    [ "$1" = "$des_epp" ] && return 0
    [ "$des_mode" = "auto" ] && [ "$des_epp" = "balance_performance" ] && [ "$1" = "performance" ] && return 0
    return 1
}

count_mismatches() {
    if ! resolve_desired; then return 2; fi
    mismatch_cnt=0
    read_val_var "$PROFILE"
    cur_prof="$_rval"
    [ "$cur_prof" != "$des_target" ] && mismatch_cnt=$((mismatch_cnt + 1))
    hwp_boost="${SYSFS}/devices/system/cpu/intel_pstate/hwp_dynamic_boost"
    if [ -r "$hwp_boost" ]; then
        read_val_var "$hwp_boost"
        [ "$_rval" != "$des_hwp_boost" ] && mismatch_cnt=$((mismatch_cnt + 1))
    fi
    for policy in "${CPUFREQ}"/policy*; do
        [ -d "$policy" ] || continue
        pref="${policy}/energy_performance_preference"
        avail="${policy}/energy_performance_available_preferences"
        [ -e "$pref" ] || continue
        read_val_var "$avail"
        word_in_list "$des_epp" "$_rval" || continue
        read_val_var "$pref"
        epp_acceptable "$_rval" || mismatch_cnt=$((mismatch_cnt + 1))
    done
    return 0
}

apply_policy_locked() {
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
    hwp_boost="${SYSFS}/devices/system/cpu/intel_pstate/hwp_dynamic_boost"
    if [ -w "$hwp_boost" ]; then
        read_val_var "$hwp_boost"
        if [ "$_rval" != "$des_hwp_boost" ]; then
            if printf '%s\n' "$des_hwp_boost" > "$hwp_boost" 2>/dev/null; then
                changed=$((changed + 1))
            fi
        fi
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
        epp_acceptable "$_rval" && continue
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
        log "Applied ${des_mode} (${des_source}): ${des_target}, EPP=${des_epp}, HWP_BOOST=${des_hwp_boost}; updated ${changed} setting(s)"
    fi
    return 0
}

apply_policy() {
    if [ -d "$RUN_DIR" ] && [ ! -L "$RUN_DIR" ] && [ -w "$RUN_DIR" ] && [ ! -L "$APPLY_LOCK" ] && [ ! -d "$APPLY_LOCK" ] && command -v flock >/dev/null 2>&1; then
        (
            flock -w 5 9 || exit 1
            chmod 0600 "$APPLY_LOCK" 2>/dev/null || true
            apply_policy_locked
        ) 9>>"$APPLY_LOCK"
    else
        apply_policy_locked
    fi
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
            hwp_boost="${SYSFS}/devices/system/cpu/intel_pstate/hwp_dynamic_boost"
            if [ -r "$hwp_boost" ]; then
                read_val_var "$hwp_boost"
                [ "$_rval" != "$des_hwp_boost" ] && printf '  HWP dynamic boost: %s -> %s\n' "$_rval" "$des_hwp_boost"
            fi
            shown=0
            for policy in "${CPUFREQ}"/policy*; do
                [ -d "$policy" ] || continue
                pref="${policy}/energy_performance_preference"
                avail="${policy}/energy_performance_available_preferences"
                [ -e "$pref" ] || continue
                read_val_var "$avail"
                word_in_list "$des_epp" "$_rval" || continue
                read_val_var "$pref"; pval="$_rval"
                if ! epp_acceptable "$pval"; then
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
    _bsm_active=0
    if battery_saver_active; then
        _bsm_active=1
        printf 'Battery saver: active\n'
    else
        printf 'Battery saver: off\n'
    fi
    if [ "$_bsm_active" -eq 1 ]; then
        printf 'GPU boost: suppressed (battery saver)\n'
    elif gpu_boost_flag_present; then
        printf 'GPU boost: active\n'
    else
        printf 'GPU boost: idle\n'
    fi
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
        udevadm monitor --udev --subsystem-match=power_supply --subsystem-match=usb >&8 9>&- 2>/dev/null &
        udev_pid=$!
    fi

    if command -v dbus-monitor >/dev/null 2>&1; then
        printf 'dbus-monitor started\n' > "$RESUME_FLAG"
        dbus-monitor --system \
            "type='signal',interface='org.chromium.PowerManager',member='SuspendDone'" \
            "type='signal',interface='org.chromium.PowerManager',member='BatterySaverModeStateChanged'" >&8 9>&- 2>/dev/null &
        dbus_pid=$!
    else
        log 'WARNING: dbus-monitor unavailable; automatic reapply on resume is not guaranteed'
    fi

    (
        while sleep 120; do
            printf 'TICK\n'
        done
    ) >&8 9>&- 2>/dev/null &
    tick_pid=$!

    repair_devices() {
        /usr/sbin/lnl-s2idle-apply --once || log 'Suspend quirk reapply failed'
        if [ -f /etc/init/battery-limit.conf ] && [ -x /usr/sbin/battery-limit ]; then
            /usr/sbin/battery-limit || log 'Battery limit verification failed'
        fi
        read_val_var "$SYSFS/power/suspend_stats/success"
        last_suspend=$_rval
    }
    repair_devices
    ticks=0
    log 'Watching power, USB and resume events'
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
            UDEV*" add "*"(usb)"*|UDEV*" bind "*"(usb)"*)
                /usr/sbin/lnl-s2idle-apply --usb || log 'USB power reapply failed'
                ;;
            UDEV*power_supply*|POWER)
                if count_mismatches; then
                    if [ "$mismatch_cnt" -gt 0 ]; then
                        log "power_supply event: ${mismatch_cnt} mismatch(es); applying"
                        apply_policy || log 'WARNING power_supply apply failed'
                    fi
                fi
                ;;
            *member=SuspendDone*|RESUME)
                repair_devices
                if count_mismatches && [ "$mismatch_cnt" -gt 0 ]; then
                    log "powerd SuspendDone: ${mismatch_cnt} mismatch(es); applying"
                    apply_policy || log 'WARNING resume apply failed'
                fi
                ;;
            *member=BatterySaverModeStateChanged*)
                if count_mismatches && [ "$mismatch_cnt" -gt 0 ]; then
                    log "powerd BatterySaverModeStateChanged: ${mismatch_cnt} mismatch(es); applying"
                    apply_policy || log 'WARNING battery saver apply failed'
                fi
                ;;
            TICK)
                for pid in "$udev_pid" "$dbus_pid"; do
                    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
                        log 'Monitor exited. Requesting service restart'
                        exit 1
                    fi
                done
                ticks=$((ticks+1))
                read_val_var "$SYSFS/power/suspend_stats/success"
                if [ "$last_suspend" != "$_rval" ] || [ "$ticks" -ge 15 ]; then
                    repair_devices
                    ticks=0
                fi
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
    atomic_install_file "$tmp_pwr" "${ROOT}/usr/bin/x1607ca-power" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" || mark_err 4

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
    atomic_install_file "$tmp_pwrc" "${ROOT}/etc/init/x1607ca-power.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 4
}

