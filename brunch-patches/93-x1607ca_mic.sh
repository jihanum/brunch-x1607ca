#!/bin/sh
# Install the pure POSIX sh Lunar Lake / Arrow Lake SOF microphone mixer and CRAS watchdog.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ "$TARGET_ROOT" = "/" ] && LIVE="${BRUNCH_LIVE:-1}" || LIVE="${BRUNCH_LIVE:-0}"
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

mkdir -p "${ROOT}/usr/sbin" "${ROOT}/etc/init"

TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.lnl-mic-daemon.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'EOF' && chmod 0755 "$TMP_FILE"
#!/bin/sh
# Pure POSIX sh SOF microphone mixer and CRAS input watchdog.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

PROC_ASOUND="${LNL_MIC_PROC_ASOUND:-/proc/asound}"

get_sof_card_index() {
    idx=""
    if [ -r "${PROC_ASOUND}/cards" ]; then
        idx=$(awk '/sof-hda-dsp|sofhdadsp/ && $1 ~ /^[0-9]+$/ { print $1; exit }' "${PROC_ASOUND}/cards" 2>/dev/null || true)
    fi
    printf '%s
' "${idx:-0}"
}

CARD_IDX=$(get_sof_card_index)

apply_alsa_mixer() {
    CARD_IDX=$(get_sof_card_index)
    amixer -c "$CARD_IDX" cset "name='Dmic0 Capture Switch'" on,on,on,on >/dev/null 2>&1 ||         amixer -c "$CARD_IDX" cset numid=49 on,on,on,on >/dev/null 2>&1 || true
    amixer -c "$CARD_IDX" cset "name='Dmic0 Capture Volume'" 45,45 >/dev/null 2>&1 ||         amixer -c "$CARD_IDX" cset numid=48 45,45 >/dev/null 2>&1 || true
    amixer -c "$CARD_IDX" cset "name='Capture Switch'" on,on >/dev/null 2>&1 ||         amixer -c "$CARD_IDX" cset numid=7 on,on >/dev/null 2>&1 || true
    amixer -c "$CARD_IDX" cset "name='Capture Volume'" 57,57 >/dev/null 2>&1 ||         amixer -c "$CARD_IDX" cset numid=6 57,57 >/dev/null 2>&1 || true
    return 0
}

select_internal_mic() {
    target_node="${1:-}"
    [ -n "$target_node" ] || return 0

    case "$target_node" in
        *:*) ;;
        *) return 0 ;;
    esac

    dev_id="${target_node%%:*}"
    sub_id="${target_node#*:}"
    case "$dev_id" in
        ''|*[!0-9]*) return 0 ;;
    esac
    case "$sub_id" in
        ''|*[!0-9]*) return 0 ;;
    esac
    dev_id=${dev_id#"${dev_id%%[!0]*}"}; : "${dev_id:=0}"
    sub_id=${sub_id#"${sub_id%%[!0]*}"}; : "${sub_id:=0}"

    cras_test_client --select_input "$target_node" >/dev/null 2>&1 || true
    cras_test_client --capture_gain 2000 >/dev/null 2>&1 || true

    node_uint64=$(( (dev_id << 32) | sub_id ))
    dbus-send --system --type=method_call --dest=org.chromium.cras \
        /org/chromium/cras org.chromium.cras.Control.SetInputNodeGain \
        "uint64:${node_uint64}" int32:100 >/dev/null 2>&1 || true
    return 0
}

get_cras_input_state() {
    diag="${1:-0}"
    CARD_IDX=$(get_sof_card_index)
    cras_test_client --dump_server_info 2>/dev/null | awk -v diag="$diag" -v card="$CARD_IDX" '
    /^[ \t]*Input Devices:/ { sec = "IDEV"; next }
    /^[ \t]*Input Nodes:/   { sec = "INODE"; next }
    /^[ \t]*Selected Input Node:/ {
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^[0-9]+:[0-9]+$/ && $i != "0:0") {
                sel_node = $i
            }
        }
        sec = ""
        next
    }
    /^[ \t]*(Output Devices|Output Nodes|Attached clients|Selected Output Node|Num active|System |Capture |Audio Thread)/ {
        sec = ""
        next
    }

    sec == "IDEV" && $1 ~ /^[0-9]+$/ {
        dev_info[$1] = $0
        next
    }

    sec == "INODE" {
        id = ""
        id_idx = 0
        for (i = 1; i <= 3 && i <= NF; i++) {
            if ($i ~ /^[0-9]+:[0-9]+$/) {
                id = $i
                id_idx = i
                break
            }
        }
        if (id == "") next

        split(id, parts, ":")
        dev_id = parts[1]
        ui_gain = $(id_idx + 2)

        plugged = "no"
        plug_idx = id_idx + 3
        for (i = id_idx + 1; i <= NF; i++) {
            if ($i == "yes" || $i == "no") {
                plugged = $i
                plug_idx = i
                break
            }
        }

        type = ""
        type_idx = plug_idx + 3
        for (i = plug_idx + 2; i <= NF; i++) {
            if ($i ~ /^[A-Z][A-Z0-9_]+$/ && $i != "X") {
                type = $i
                type_idx = i
                break
            }
        }

        if (type ~ /LOOPBACK/) next

        is_active = 0
        node_name = ""
        for (i = type_idx + 1; i <= NF; i++) {
            tok = $i
            if (i == type_idx + 1) {
                if (tok == "X" || tok ~ /^[0-9]+$/) {
                    continue
                }
                if (tok ~ /^(X|[0-9]+)?\*/) {
                    is_active = 1
                    sub(/^(X|[0-9]+)?\*/, "", tok)
                }
            } else if (tok ~ /^\*/) {
                is_active = 1
                sub(/^\*/, "", tok)
            }
            if (tok != "") {
                node_name = (node_name == "" ? tok : node_name " " tok)
            }
        }

        node_active[id] = is_active
        if (is_active) {
            any_active_count++
        }

        dinfo = dev_info[dev_id]
        is_sof = (dinfo ~ /sof-hda-dsp/)
        is_16k = (node_name ~ /16kHz/ || dinfo ~ /16kHz/)
        r06 = "(:|hw:)" card ",6([^0-9]|$)"
        r07 = "(:|hw:)" card ",7([^0-9]|$)"
        r00 = "(:|hw:)" card ",0([^0-9]|$)"
        is_pcm06 = (dinfo ~ r06 || node_name ~ r06)
        is_pcm07 = (dinfo ~ r07 || node_name ~ r07)
        is_pcm00 = (dinfo ~ r00 || node_name ~ r00)
        is_dmic_name = (node_name ~ /^DMIC/ || dinfo ~ /DMIC/)

        if (type ~ /^BLUETOOTH/ || type == "USB" || type == "HEADPHONE") {
            is_ext[id] = 1
            if (is_active) {
                ext_active = 1
            }
        } else if (type == "MIC" && plugged == "yes" && !is_pcm06 && !is_pcm07 && !is_dmic_name) {
            is_ext[id] = 1
            ext_active = 1
        }

        score = 0
        if (is_sof && !is_16k && (is_pcm06 || is_dmic_name)) {
            score = 100
            if (is_pcm06 && is_dmic_name) score += 5
            if (plugged == "yes") score += 5
        }
        else if (plugged == "yes" && !is_16k && !is_pcm00 && (type == "INTERNAL_MIC" || type == "FRONT_MIC" || type == "REAR_MIC")) {
            score = 85
            if (is_sof) score += 5
        }
        else if (is_sof && (is_16k || is_pcm07)) {
            score = 40
        }
        else if (is_sof && is_pcm00 && !(type == "MIC" && plugged == "yes")) {
            score = 20
        }

        if (diag == "1") {
            printf "DIAG_NODE id=%s dev=%s plugged=%s active=%d ui_gain=%s type=%s score=%d name=\"%s\" dev_info=\"%s\"\n", \
                id, dev_id, plugged, is_active, ui_gain, type, score, node_name, dinfo
        }

        if (score > best_score) {
            best_score = score
            best_id = id
        }
        next
    }

    END {
        if (sel_node != "" && is_ext[sel_node]) {
            ext_active = 1
        }
        if (diag == "1") {
            printf "DIAG_SUMMARY sel_node=%s best_id=%s best_score=%d ext_active=%d\n", \
                sel_node, best_id, best_score, ext_active
        }
        if (ext_active) {
            print "EXTERNAL_ACTIVE:" best_id
        } else if (best_id == "") {
            print "NO_TARGET:"
        } else if (node_active[best_id] && any_active_count == 1 && (sel_node == "" || sel_node == best_id)) {
            print "INTERNAL_ACTIVE:" best_id
        } else {
            print "NEEDS_SWITCH:" best_id
        }
    }'
    return 0
}

run_iteration() {
    apply_alsa_mixer
    cras_out="$(get_cras_input_state || true)"
    state="${cras_out%%:*}"
    target_node="${cras_out#*:}"

    if [ "$state" = "NEEDS_SWITCH" ] && [ -n "$target_node" ]; then
        if [ "$prev_state" = "EXTERNAL_ACTIVE" ] && [ "$once_mode" -eq 0 ]; then
            sleep 3
            cras_out="$(get_cras_input_state || true)"
            state="${cras_out%%:*}"
            target_node="${cras_out#*:}"
        fi
        if [ "$state" = "NEEDS_SWITCH" ] && [ -n "$target_node" ]; then
            select_internal_mic "$target_node"
            state="INTERNAL_ACTIVE"
            gain_initialized=1
        fi
    elif [ "$state" = "INTERNAL_ACTIVE" ] && [ -n "$target_node" ] && [ "$gain_initialized" -eq 0 ]; then
        select_internal_mic "$target_node"
        gain_initialized=1
    fi

    if [ -n "$state" ]; then
        prev_state="$state"
    fi
    return 0
}

if [ "${1:-}" = "--diagnose" ]; then
    get_cras_input_state 1
    exit 0
fi

prev_state=""
gain_initialized=0
once_mode=0

if [ "${1:-}" = "--once" ]; then
    once_mode=1
    run_iteration
    exit 0
fi

i=0
while [ "$i" -lt 30 ]; do
    CARD_IDX=$(get_sof_card_index); [ -d "${PROC_ASOUND}/card${CARD_IDX}" ] && break
    i=$((i + 1))
    sleep 1
done

now_sec() {
    IFS='. ' read -r _up_s _ < /proc/uptime 2>/dev/null || _up_s=""
    [ -n "$_up_s" ] && printf '%s\n' "$_up_s" || date +%s

}

i=0
stable_cnt=0
while [ "$i" -lt 30 ]; do
    run_iteration
    if [ "$gain_initialized" -eq 1 ] && { [ "$prev_state" = "INTERNAL_ACTIVE" ] || [ "$prev_state" = "EXTERNAL_ACTIVE" ]; }; then
        stable_cnt=$((stable_cnt + 1))
        [ "$stable_cnt" -ge 2 ] && break
    else
        stable_cnt=0
    fi
    i=$((i + 1))
    sleep 2
done

EV_DIR=$(mktemp -d /run/.lnl-mic-ev.XXXXXX)
chmod 0700 "$EV_DIR"
EV_FIFO="${EV_DIR}/events.fifo"
mkfifo -m 0600 "$EV_FIFO"

dbus_pid=""
tick_pid=""
mic_cleanup() {
    if [ -n "${tick_pid:-}" ]; then
        pkill -P "$tick_pid" 2>/dev/null || true
        kill "$tick_pid" 2>/dev/null || true
    fi
    [ -n "${dbus_pid:-}" ] && kill "$dbus_pid" 2>/dev/null || true
    rm -rf -- "$EV_DIR" 2>/dev/null || true
}
trap 'mic_cleanup' EXIT
trap 'trap - EXIT INT TERM; mic_cleanup; exit 0' INT TERM

exec 8<>"$EV_FIFO"

if command -v dbus-monitor >/dev/null 2>&1; then
    dbus-monitor --system \
        "type='signal',interface='org.chromium.cras.Control'" \
        "type='signal',interface='org.chromium.PowerManager',member='SuspendDone'" >&8 2>/dev/null &
    dbus_pid=$!
fi

(
    while sleep 60; do
        printf 'TICK\n'
    done
) >&8 2>/dev/null &
tick_pid=$!
last_switch_sec=0
while IFS= read -r ev <&8; do
    case "$ev" in
        *member=NodesChanged*|*member=ActiveInputNodeChanged*|*member=SuspendDone*|EVENT)
            cur_sec=$(now_sec)
            [ $((cur_sec - last_switch_sec)) -lt 2 ] && continue
            ;;
        TICK) ;;
        *) continue ;;
    esac

    CARD_IDX=$(get_sof_card_index)
    m49=$(amixer -c "$CARD_IDX" cget "name='Dmic0 Capture Switch'" 2>/dev/null || amixer -c "$CARD_IDX" cget numid=49 2>/dev/null || true)
    m48=$(amixer -c "$CARD_IDX" cget "name='Dmic0 Capture Volume'" 2>/dev/null || amixer -c "$CARD_IDX" cget numid=48 2>/dev/null || true)
    need_mix=0
    case "$m49" in
        *values=on,on,on,on*) ;;
        *) need_mix=1 ;;
    esac
    case "$m48" in
        *values=45,45*) ;;
        *) need_mix=1 ;;
    esac
    [ "$need_mix" -eq 1 ] && apply_alsa_mixer

    cras_out="$(get_cras_input_state || true)"
    state="${cras_out%%:*}"
    target_node="${cras_out#*:}"

    if [ "$state" = "NEEDS_SWITCH" ] && [ -n "$target_node" ]; then
        if [ "$prev_state" = "EXTERNAL_ACTIVE" ]; then
            sleep 3
            cras_out="$(get_cras_input_state || true)"
            state="${cras_out%%:*}"
            target_node="${cras_out#*:}"
        fi
        if [ "$state" = "NEEDS_SWITCH" ] && [ -n "$target_node" ]; then
            select_internal_mic "$target_node"
            last_switch_sec=$(now_sec)
            prev_state="INTERNAL_ACTIVE"
        elif [ -n "$state" ]; then
            prev_state="$state"
        fi
    elif [ -n "$state" ]; then
        prev_state="$state"
    fi
done
EOF
then
    set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_unconfined_exec:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/usr/sbin/lnl-mic-daemon"; then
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

TMP_FILE=$(mktemp "${ROOT}/etc/init/.lnl-mic.conf.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'EOF' && chmod 0644 "$TMP_FILE"
description "Lunar Lake / Arrow Lake SOF microphone mixer and CRAS input watchdog"
author "brunch-lunar-lake"

start on stopped startup
stop on starting halt or starting reboot
respawn

exec /usr/sbin/lnl-mic-daemon >/dev/null 2>&1
EOF
then
    set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_conf_file:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/etc/init/lnl-mic.conf"; then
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

if [ "$LIVE" -eq 1 ] && [ "$ret" -eq 0 ] && command -v initctl >/dev/null 2>&1; then
    initctl reload-configuration 2>/dev/null || true
    initctl stop lnl-mic 2>/dev/null || true
    initctl start lnl-mic 2>/dev/null || true
fi

exit "$ret"
