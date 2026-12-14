install_camera_ctrl_tools() {
    ensure_workdir
    REF_BIN="${ROOT}/usr/sbin/alsactl"
    [ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"
    [ -e "$REF_BIN" ] || REF_BIN=""
    REF_INIT="${ROOT}/etc/init/cras.conf"
    [ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
    [ -f "$REF_INIT" ] || REF_INIT=""
    REF_CONF="${ROOT}/etc/hosts"
    [ -f "$REF_CONF" ] || REF_CONF="$REF_INIT"

    helper=$SCRIPT_DIR/packages/cros-camera-v4l2
    have_helper=0
    if [ -f "$helper" ] && [ ! -L "$helper" ] && [ -f "$helper.sha256" ] && [ ! -L "$helper.sha256" ]; then
        [ "$(cat "$helper.sha256")" = b206a3b761865f4ce9da4681d20830852d64ce74d90c66d537b40a1b2efc8e99 ] &&
            [ "$(stat -c '%u:%g:%a' "$helper")" = 0:0:644 ] &&
            [ "$(stat -c '%u:%g:%a' "$helper.sha256")" = 0:0:644 ] &&
            [ "$(sha256sum < "$helper")" = "$(cat "$helper.sha256")  -" ] || exit 1
        atomic_install_file "$helper" "$ROOT/usr/sbin/cros-camera-v4l2" 0755 "" u:object_r:cros_system_file:s0
        have_helper=1
    fi

    tmp_cconf="${WORK_DIR}/camera-controls.conf"
    cat > "$tmp_cconf" <<'CONFEOF'
USB_VENDOR=3277
USB_PRODUCT=0018

power_line_frequency=2
auto_exposure=3
exposure_dynamic_framerate=1
backlight_compensation=2
white_balance_automatic=1
brightness=8
contrast=36
gamma=140
saturation=74
sharpness=4
gain=0

CONFEOF
    if ! grep -qxF X1607CA "${BRUNCH_SYSFS:-/sys}/class/dmi/id/board_name" 2>/dev/null; then
        printf '\n' > "$tmp_cconf"
    fi
    atomic_install_file "$tmp_cconf" "${ROOT}/etc/camera-controls.conf" 0644 "$REF_CONF" "u:object_r:cros_conf_file:s0"

    tmp_ctrl="${WORK_DIR}/cros-camera-ctrl"
    cat > "$tmp_ctrl" <<'CTRLEOF'
#!/bin/sh

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

DEFAULT_CONF="/etc/camera-controls.conf"
STATEFUL_CONF="/mnt/stateful_partition/etc/camera-controls.conf"
RUNTIME_CONF="/run/cros-camera-ctrl.override.conf"
LOCK_FILE="/run/cros-camera-ctrl.lock"
SYSFS_ROOT="/sys"
V4L2_BIN="/usr/sbin/cros-camera-v4l2"

usage() {
    printf 'Usage: cros-camera-ctrl [--apply | --list | --set [--save] key=val ... | --reset | --daemon | --udev]\n'
}

has_reset=0
has_daemon=0
for _arg in "$@"; do
    case "$_arg" in
        -h|--help)
            usage
            exit 0
            ;;
        --udev)
            exit 0
            ;;
        --reset)
            has_reset=1
            ;;
        --daemon)
            has_daemon=1
            ;;
    esac
done

if [ ! -x "$V4L2_BIN" ]; then
    if [ "$has_reset" -eq 1 ]; then
        for ov in "$RUNTIME_CONF" "$STATEFUL_CONF"; do
            [ ! -L "$ov" ] || { printf 'ERROR: Refusing symlink: %s\n' "$ov" >&2; exit 1; }
            rm -f -- "$ov"
        done
        printf 'Removed camera overrides (%s unavailable).\n' "$V4L2_BIN"
        exit 0
    elif [ "$has_daemon" -eq 1 ]; then
        printf 'cros-camera-ctrl: %s unavailable, daemon exiting.\n' "$V4L2_BIN" >&2
        exit 0
    else
        printf 'ERROR: %s is required for V4L2 camera controls.\n' "$V4L2_BIN" >&2
        exit 1
    fi
fi

normalize_name() {
    RAW_NAME="$1" awk 'BEGIN {
        s = tolower(ENVIRON["RAW_NAME"])
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
        out = ""
        prev_us = 0
        for (i = 1; i <= length(s); i++) {
            ch = substr(s, i, 1)
            if (ch ~ /[a-z0-9]/) {
                out = out ch
                prev_us = 0
            } else if (!prev_us) {
                out = out "_"
                prev_us = 1
            }
        }
        gsub(/^_+|_+$/, "", out)
        print out
    }'
}

has_control_chars() {
    CTRL_VAL="$1" awk 'BEGIN {
        v = ENVIRON["CTRL_VAL"]
        for (i = 1; i <= length(v); i++) {
            c = substr(v, i, 1)
            if (c !~ /[ -~]/) exit 0
        }
        exit 1
    }'
}

get_file_sha256() {
    if [ -f "$1" ] && [ ! -L "$1" ]; then
        sha256sum "$1" 2>/dev/null | awk '{print tolower($1)}' || true
    fi
    return 0
}

_CR=$(printf '\r')
_NL='
'

lower_ascii() {
    _la="$1"
    case "$_la" in
        *[A-Z]*) printf '%s' "$_la" | tr '[:upper:]' '[:lower:]' ;;
        *) printf '%s' "$_la" ;;
    esac
}

read_sysfs() {
    [ -r "$1" ] || return 0
    _rs=""
    IFS= read -r _rs < "$1" 2>/dev/null || true
    _rs=${_rs%"$_CR"}
    _rs=${_rs#"${_rs%%[![:space:]]*}"}
    _rs=${_rs%"${_rs##*[![:space:]]}"}
    printf '%s' "$_rs"
}

load_config_lines() {
    skip_stateful=0
    skip_runtime=0
    if [ -e "$STATEFUL_CONF" ] || [ -e "$RUNTIME_CONF" ]; then
        def_hash=$(get_file_sha256 "$DEFAULT_CONF")
        if [ -n "$def_hash" ]; then
            if [ -f "$STATEFUL_CONF" ] && [ ! -L "$STATEFUL_CONF" ]; then
                bhash=$(awk -F= '/^[ \t]*BASE_CONF_HASH[ \t]*=/ { gsub(/[ \t\r\n]/, "", $2); print tolower($2); exit }' "$STATEFUL_CONF" 2>/dev/null || true)
                if [ "$bhash" != "$def_hash" ]; then
                    skip_stateful=1
                fi
            fi
            if [ -f "$RUNTIME_CONF" ] && [ ! -L "$RUNTIME_CONF" ]; then
                bhash=$(awk -F= '/^[ \t]*BASE_CONF_HASH[ \t]*=/ { gsub(/[ \t\r\n]/, "", $2); print tolower($2); exit }' "$RUNTIME_CONF" 2>/dev/null || true)
                if [ "$bhash" != "$def_hash" ]; then
                    skip_runtime=1
                fi
            fi
        fi
    fi

    set --
    [ -f "$DEFAULT_CONF" ] && [ ! -L "$DEFAULT_CONF" ] && set -- "$@" "$DEFAULT_CONF"
    [ "$skip_stateful" -eq 0 ] && [ -f "$STATEFUL_CONF" ] && [ ! -L "$STATEFUL_CONF" ] && set -- "$@" "$STATEFUL_CONF"
    [ "$skip_runtime" -eq 0 ] && [ -f "$RUNTIME_CONF" ] && [ ! -L "$RUNTIME_CONF" ] && set -- "$@" "$RUNTIME_CONF"
    if [ "$#" -eq 0 ]; then
        printf 'VENDOR:\nPRODUCT:\n'
        return 0
    fi

    awk '
    function norm(raw,    s, out, prev_us, i, ch) {
        s = tolower(raw)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
        out = ""; prev_us = 0
        for (i = 1; i <= length(s); i++) {
            ch = substr(s, i, 1)
            if (ch ~ /[a-z0-9]/) { out = out ch; prev_us = 0 }
            else if (!prev_us) { out = out "_"; prev_us = 1 }
        }
        gsub(/^_+|_+$/, "", out)
        return out
    }
    BEGIN {
        vendor = ""; product = ""
        canon["auto_white_balance"] = "white_balance_automatic"
        canon["exposure_auto"] = "auto_exposure"
        canon["exposure_absolute"] = "exposure_time_absolute"
        canon["exposure_auto_priority"] = "exposure_dynamic_framerate"
        canon["focus_auto"] = "focus_automatic_continuous"
    }
    {
        sub(/#.*/, "")
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "")
        if ($0 == "" || index($0, "=") == 0) next
        eq = index($0, "=")
        k = substr($0, 1, eq - 1)
        v = substr($0, eq + 1)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", k)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", v)
        if (k == "USB_VENDOR") vendor = tolower(v)
        else if (k == "USB_PRODUCT") product = tolower(v)
        else if (k == "BASE_CONF_HASH") next
        else {
            nk = norm(k)
            if (nk == "") next
            c = (nk in canon) ? canon[nk] : nk
            for (ak in canon) {
                if (canon[ak] == c && (ak in ctrls) && ak != nk) delete ctrls[ak]
            }
            if ((c in ctrls) && c != nk) delete ctrls[c]
            ctrls[nk] = v
        }
    }
    END {
        printf "VENDOR:%s\n", vendor
        printf "PRODUCT:%s\n", product
        for (k in ctrls) printf "CTRL:%s=%s\n", k, ctrls[k]
    }' "$@" 2>/dev/null || printf 'VENDOR:\nPRODUCT:\n'
}

save_overrides() {
    target_path="$1"
    shift
    if [ -L "$target_path" ]; then
        printf 'ERROR: Refusing symlink override path: %s\n' "$target_path" >&2
        return 1
    fi
    target_dir=$(dirname -- "$target_path")
    target_base=$(basename -- "$target_path")
    if [ -L "$target_dir" ]; then
        printf 'ERROR: Refusing symlink override directory: %s\n' "$target_dir" >&2
        return 1
    fi
    mkdir -p "$target_dir"
    def_hash=$(get_file_sha256 "$DEFAULT_CONF")

    existing_file=""
    if [ -f "$target_path" ]; then
        if [ -n "$def_hash" ]; then
            bhash=$(awk -F= '/^[ \t]*BASE_CONF_HASH[ \t]*=/ { gsub(/[ \t\r\n]/, "", $2); print tolower($2); exit }' "$target_path" 2>/dev/null || true)
            if [ "$bhash" = "$def_hash" ]; then
                existing_file="$target_path"
            fi
        else
            existing_file="$target_path"
        fi
    fi

    tmp_ov=""
    trap 'rm -f -- "${tmp_ov:-}" 2>/dev/null || true' EXIT
    trap 'trap - EXIT INT TERM; rm -f -- "${tmp_ov:-}" 2>/dev/null || true; exit 130' INT
    trap 'trap - EXIT INT TERM; rm -f -- "${tmp_ov:-}" 2>/dev/null || true; exit 143' TERM
    tmp_ov=$(mktemp "${target_dir}/.${target_base}.tmp.XXXXXX")
    {
        if [ -n "$def_hash" ]; then
            printf 'BASE_CONF_HASH=%s\n' "$def_hash"
        fi
        {
            if [ -n "$existing_file" ]; then
                cat "$existing_file"
            fi
            for kv in "$@"; do
                printf '%s\n' "$kv"
            done
        } | awk '
        function norm(raw,    s, out, prev_us, i, ch) {
            s = tolower(raw)
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
            out = ""; prev_us = 0
            for (i = 1; i <= length(s); i++) {
                ch = substr(s, i, 1)
                if (ch ~ /[a-z0-9]/) { out = out ch; prev_us = 0 }
                else if (!prev_us) { out = out "_"; prev_us = 1 }
            }
            gsub(/^_+|_+$/, "", out)
            return out
        }
        BEGIN {
            v = ""; p = ""
            canon["auto_white_balance"] = "white_balance_automatic"
            canon["exposure_auto"] = "auto_exposure"
            canon["exposure_absolute"] = "exposure_time_absolute"
            canon["exposure_auto_priority"] = "exposure_dynamic_framerate"
            canon["focus_auto"] = "focus_automatic_continuous"
        }
        {
            sub(/#.*/, "")
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "")
            if ($0 == "" || index($0, "=") == 0) next
            eq = index($0, "=")
            k = substr($0, 1, eq - 1)
            val = substr($0, eq + 1)
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", k)
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", val)
            if (k == "USB_VENDOR") v = tolower(val)
            else if (k == "USB_PRODUCT") p = tolower(val)
            else if (k == "BASE_CONF_HASH") next
            else {
                nk = norm(k)
                if (nk == "") next
                c = (nk in canon) ? canon[nk] : nk
                for (ak in canon) {
                    if (canon[ak] == c && (ak in ctrls) && ak != nk) delete ctrls[ak]
                }
                if ((c in ctrls) && c != nk) delete ctrls[c]
                ctrls[nk] = val
                order[++n] = nk
            }
        }
        END {
            if (v != "") printf "USB_VENDOR=%s\n", v
            if (p != "") printf "USB_PRODUCT=%s\n", p
            for (i = 1; i <= n; i++) {
                k = order[i]
                if ((k in ctrls) && !(k in printed)) {
                    printf "%s=%s\n", k, ctrls[k]
                    printed[k] = 1
                }
            }
        }'
    } > "$tmp_ov"
    chmod 0644 "$tmp_ov"
    mv -f "$tmp_ov" "$target_path"
    tmp_ov=""
    trap - EXIT INT TERM
    return 0
}

notify_daemon() {
    [ -f "$LOCK_FILE" ] && [ ! -L "$LOCK_FILE" ] || return 0
    dpid=$(read_sysfs "$LOCK_FILE")
    case "$dpid" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ "$dpid" -gt 1 ] || return 0
    if [ -r "/proc/${dpid}/cmdline" ] && tr '\0' ' ' < "/proc/${dpid}/cmdline" 2>/dev/null | grep -q 'cros-camera-ctrl'; then
        kill -HUP "$dpid" 2>/dev/null || true
    fi
    return 0
}

find_usb_parent_vars() {
    _fup_dir=$(readlink -f "${1}/device" 2>/dev/null || true)
    _usb_dir=""; _usb_v=""; _usb_p=""
    _i=0
    while [ "$_i" -lt 6 ] && [ -n "$_fup_dir" ] && [ "$_fup_dir" != "/" ]; do
        if [ -r "${_fup_dir}/idVendor" ] && [ -r "${_fup_dir}/idProduct" ]; then
            IFS= read -r _usb_v < "${_fup_dir}/idVendor" 2>/dev/null || _usb_v=""
            IFS= read -r _usb_p < "${_fup_dir}/idProduct" 2>/dev/null || _usb_p=""
            _usb_v=${_usb_v%"$_CR"}; _usb_p=${_usb_p%"$_CR"}
            [ -n "$_usb_v" ] && [ -n "$_usb_p" ] && { _usb_dir="$_fup_dir"; return 0; }
        fi
        case "$_fup_dir" in
            */*) _fup_dir=${_fup_dir%/*}; [ -n "$_fup_dir" ] || _fup_dir="/" ;;
            *) break ;;
        esac
        _i=$((_i + 1))
    done
    return 1
}

find_usb_parent() {
    find_usb_parent_vars "$1" || return 1
    case "$_usb_v" in *[A-Z]*) _usb_v=$(lower_ascii "$_usb_v") ;; esac
    case "$_usb_p" in *[A-Z]*) _usb_p=$(lower_ascii "$_usb_p") ;; esac
    printf '%s|%s|%s\n' "$_usb_dir" "$_usb_v" "$_usb_p"
}

apply_camera_power_quirk() {
    usb_dir="$1"
    usb_vid="${2:-}"
    usb_pid="${3:-}"
    [ -n "$usb_dir" ] || return 0
    if [ "$usb_vid" = "3277" ] && [ "$usb_pid" = "0018" ]; then
        if [ -w "${usb_dir}/power/control" ]; then
            IFS= read -r _cur_c < "${usb_dir}/power/control" 2>/dev/null || _cur_c=""
            [ "$_cur_c" = "on" ] || printf 'on\n' > "${usb_dir}/power/control" 2>/dev/null || true
        fi
        return 0
    fi
    return 0
}

find_camera_nodes() {
    t_vend=${1:-}
    t_prod=${2:-}
    case "$t_vend" in *[A-Z]*) t_vend=$(lower_ascii "$t_vend") ;; esac
    case "$t_prod" in *[A-Z]*) t_prod=$(lower_ascii "$t_prod") ;; esac
    rgb_list=""
    for sys_dir in "${SYSFS_ROOT}/class/video4linux/video"*; do
        [ -e "$sys_dir" ] || continue
        dev_name=${sys_dir##*/}
        dev_path="/dev/${dev_name}"
        [ -e "$dev_path" ] || continue
        idx_str=""
        [ -r "${sys_dir}/index" ] && IFS= read -r idx_str < "${sys_dir}/index" 2>/dev/null || true
        idx_str=${idx_str%"$_CR"}
        [ -z "$idx_str" ] || [ "$idx_str" = "0" ] || continue
        find_usb_parent_vars "$sys_dir" || continue
        case "$_usb_v" in *[A-Z]*) _usb_v=$(lower_ascii "$_usb_v") ;; esac
        case "$_usb_p" in *[A-Z]*) _usb_p=$(lower_ascii "$_usb_p") ;; esac
        if [ -n "$t_vend" ] && [ -n "$t_prod" ]; then
            if [ "$_usb_v" != "$t_vend" ] || [ "$_usb_p" != "$t_prod" ]; then
                continue
            fi
        fi
        if [ -z "$t_vend$t_prod" ] && [ -e /dev/camera-internal0 ] &&
           [ ! "$dev_path" -ef /dev/camera-internal0 ]; then
            continue
        fi
        v_name=""
        [ -r "${sys_dir}/name" ] && IFS= read -r v_name < "${sys_dir}/name" 2>/dev/null || true
        case "$v_name" in
            *"IR camera"*|*"IR Camera"*|*" IR "*) continue ;;
        esac
        [ "${3:-apply}" = inspect ] || apply_camera_power_quirk "$_usb_dir" "$_usb_v" "$_usb_p"
        rgb_list="${rgb_list:+${rgb_list}$_NL}${dev_path}"
    done
    if [ -n "$rgb_list" ]; then
        printf '%s\n' "$rgb_list"
    fi
    return 0
}

is_held_by_other_process() {
    dev_path="$1"
    found_fd=$(find /proc/[0-9]*/fd -maxdepth 1 ! -path "/proc/$$/fd/*" -lname "$dev_path" -print -quit 2>/dev/null || true)
    [ -n "$found_fd" ]
}

apply_controls_to_node() {
    dev_path="$1"
    cfg_lines="$2"
    only_if_changed="${3:-0}"
    verbose="${4:-0}"
    strict="${5:-0}"

    q_out=$("$V4L2_BIN" query "$dev_path" 2>/dev/null) || {
        if [ "$verbose" -eq 1 ]; then
            printf '[%s] Failed to open device\n' "$dev_path" >&2
        fi
        return 1
    }

    plan=$(DEV="$dev_path" QDATA="$q_out" CDATA="$cfg_lines" awk -v only="$only_if_changed" -v verb="$verbose" -v strict="$strict" '
    function norm(raw,    s, out, prev_us, i, ch) {
        s = tolower(raw)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
        out = ""; prev_us = 0
        for (i = 1; i <= length(s); i++) {
            ch = substr(s, i, 1)
            if (ch ~ /[a-z0-9]/) { out = out ch; prev_us = 0 }
            else if (!prev_us) { out = out "_"; prev_us = 1 }
        }
        gsub(/^_+|_+$/, "", out)
        return out
    }
    function round_int(x) {
        return (x >= 0) ? int(x + 0.5) : -int(-x + 0.5)
    }
    BEGIN {
        dev = ENVIRON["DEV"]
        qdata = ENVIRON["QDATA"]
        cdata = ENVIRON["CDATA"]
        std["brightness"]                 = 9963776
        std["contrast"]                   = 9963777
        std["saturation"]                 = 9963778
        std["hue"]                        = 9963779
        std["white_balance_automatic"]    = 9963788
        std["auto_white_balance"]         = 9963788
        std["gamma"]                      = 9963792
        std["gain"]                       = 9963795
        std["power_line_frequency"]       = 9963800
        std["hue_auto"]                   = 9963801
        std["white_balance_temperature"]  = 9963802
        std["sharpness"]                  = 9963803
        std["backlight_compensation"]     = 9963804
        std["auto_exposure"]              = 10094849
        std["exposure_auto"]              = 10094849
        std["exposure_time_absolute"]     = 10094850
        std["exposure_absolute"]          = 10094850
        std["exposure_dynamic_framerate"] = 10094851
        std["exposure_auto_priority"]     = 10094851
        std["focus_absolute"]             = 10094858
        std["focus_automatic_continuous"] = 10094860
        std["focus_auto"]                 = 10094860

        alias["auto_white_balance"]     = "white_balance_automatic"
        alias["exposure_auto"]          = "auto_exposure"
        alias["exposure_absolute"]      = "exposure_time_absolute"
        alias["exposure_auto_priority"] = "exposure_dynamic_framerate"
        alias["focus_auto"]             = "focus_automatic_continuous"

        prio["power_line_frequency"] = 1
        prio["auto_exposure"] = 1
        prio["exposure_auto"] = 1
        prio["exposure_dynamic_framerate"] = 1
        prio["exposure_auto_priority"] = 1
        prio["white_balance_automatic"] = 1
        prio["auto_white_balance"] = 1
        prio["hue_auto"] = 1
        prio["focus_automatic_continuous"] = 1
        prio["focus_auto"] = 1

        nq = split(qdata, qlines, "\n")
        for (i = 1; i <= nq; i++) {
            if (qlines[i] == "") continue
            split(qlines[i], f, "|")
            qid = f[1] + 0
            nrm = norm(f[8])
            name_to_id[nrm] = qid
            h_min[qid] = f[2] + 0
            h_max[qid] = f[3] + 0
            h_step[qid] = (f[4] + 0 > 0) ? (f[4] + 0) : 1
            h_flags[qid] = f[6] + 0
            h_cur[qid] = f[7]
        }

        nc = split(cdata, clines, "\n")
        nk = 0
        for (i = 1; i <= nc; i++) {
            if (substr(clines[i], 1, 5) != "CTRL:") continue
            kv = substr(clines[i], 6)
            eq = index(kv, "=")
            if (eq == 0) continue
            ck = substr(kv, 1, eq - 1)
            cv = substr(kv, eq + 1)
            keys[++nk] = ck
            vals[ck] = cv
        }
        for (i = 1; i <= nk; i++) {
            for (j = i + 1; j <= nk; j++) {
                pi = (keys[i] in prio) ? 0 : 1
                pj = (keys[j] in prio) ? 0 : 1
                if (pj < pi || (pj == pi && keys[j] < keys[i])) {
                    t = keys[i]; keys[i] = keys[j]; keys[j] = t
                }
            }
        }

        for (i = 1; i <= nk; i++) {
            k = keys[i]
            spec = vals[k]
            cid = 0
            if (k in name_to_id) cid = name_to_id[k]
            else if ((k in alias) && (alias[k] in name_to_id)) cid = name_to_id[alias[k]]
            else if ((k in std) && (std[k] in h_min)) cid = std[k]

            if (cid == 0) {
                if (verb == 1) {
                    printf "ERR|[%s] Control \"%s\" is not supported by this node (run --list to see valid names)\n", dev, k
                }
                continue
            }

            gsub(/^[ \t]+|[ \t]+$/, "", spec)
            is_pct = (substr(spec, length(spec), 1) == "%")
            num_s = is_pct ? substr(spec, 1, length(spec) - 1) : spec
            gsub(/^[ \t]+|[ \t]+$/, "", num_s)
            if (num_s !~ /^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)$/) {
                if (verb == 1) {
                    printf "ERR|[%s] Invalid value \"%s\" for \"%s\"\n", dev, spec, k
                }
                continue
            }
            num_v = num_s + 0
            if (strict && (seen[cid]++ || int(h_flags[cid]/1)%2 || int(h_flags[cid]/4)%2 ||
                (is_pct && (num_v < 0 || num_v > 100)) ||
                (!is_pct && (num_v < h_min[cid] || num_v > h_max[cid] ||
                             (num_v - h_min[cid]) % h_step[cid] != 0)))) {
                printf "ERR|[%s] Unsupported, duplicate or out-of-range setting for %s\n", dev, k
                continue
            }
            if (is_pct) {
                if (num_v < 0) num_v = 0
                if (num_v > 100) num_v = 100
                raw = h_min[cid] + (h_max[cid] - h_min[cid]) * (num_v / 100.0)
            } else {
                raw = num_v
            }
            clamped = round_int(raw)
            if (clamped < h_min[cid]) clamped = h_min[cid]
            if (clamped > h_max[cid]) clamped = h_max[cid]
            st = h_step[cid]
            tgt = h_min[cid] + int((clamped - h_min[cid]) / st) * st

            if (only == 1 && h_cur[cid] != "None" && (h_cur[cid] + 0) == tgt) continue
            printf "%d|%s|%s|%d|%d\n", cid, k, h_cur[cid], tgt, h_flags[cid]
        }
    }') || return 1

    [ -n "$plan" ] || { [ "$strict" = 0 ]; return; }

    plan_msgs=$(printf '%s\n' "$plan" | sed -n 's/^ERR|//p')
    if [ -n "$plan_msgs" ]; then
        printf '%s\n' "$plan_msgs" >&2
        [ "$strict" = 0 ] || return 1
    fi
    plan=$(printf '%s\n' "$plan" | grep -v '^ERR|' || true)
    [ -n "$plan" ] || return 0

    args=""
    old_ifs=$IFS; IFS="$_NL"; set -f
    for pline in $plan; do
        cid=${pline%%|*}
        rest=${pline#*|}
        k=${rest%%|*}
        rest=${rest#*|}
        oldv=${rest%%|*}
        rest=${rest#*|}
        tgt=${rest%%|*}
        args="${args} ${cid} ${tgt}"
    done
    set +f; IFS=$old_ifs

    set -f
    set_out=$("$V4L2_BIN" set "$dev_path" $args) || { set +f; return 1; }
    set +f
    if [ "$strict" = 1 ]; then
        printf '%s\n' "$set_out" | PLAN="$plan" awk -F'|' '
        BEGIN {
            n=split(ENVIRON["PLAN"], lines, "\n")
            for(i=1;i<=n;i++){split(lines[i],fields,"|");want[fields[1]]=fields[4]}
        }
        NF!=3 || !($1 in want) || seen[$1]++ || $2!="OK" || $3!~/^-?[0-9]+$/ || $3+0!=want[$1]+0 {bad=1}
        END {exit (bad || NR!=n)}' || { echo "Camera rejected requested values" >&2; return 1; }
    fi

    if [ "$verbose" -eq 1 ]; then
        old_ifs=$IFS; IFS="$_NL"; set -f
        for pline in $plan; do
            cid=${pline%%|*}
            rest=${pline#*|}
            k=${rest%%|*}
            rest=${rest#*|}
            oldv=${rest%%|*}
            rest=${rest#*|}
            tgt=${rest%%|*}
            fl=${rest#*|}
            res_line=$(printf '%s\n' "$set_out" | awk -F'|' -v id="$cid" '$1 == id { print $2 "|" $3; exit }')
            status=${res_line%%|*}
            rval=${res_line#*|}
            if [ "$status" = "OK" ]; then
                printf '[%s] %s: %s -> %s (target=%s)\n' "$dev_path" "$k" "$oldv" "$rval" "$tgt"
            elif [ "$status" = "ERR" ]; then
                hint=""
                if [ $((fl & 16)) -ne 0 ]; then
                    hint=" (control is inactive/locked by an auto mode switch)"
                fi
                printf '[%s] Failed to set %s=%s: errno=%s%s\n' "$dev_path" "$k" "$tgt" "$rval" "$hint" >&2
            fi
        done
        set +f; IFS=$old_ifs
    fi
    return 0
}

cmd_list() {
    cfg_lines=$(load_config_lines)
    vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
    product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
    nodes=$(find_camera_nodes "$vendor" "$product" inspect)
    if [ -z "$nodes" ]; then
        nodes=$(find_camera_nodes "" "" inspect)
    fi
    if [ -z "$nodes" ]; then
        printf 'No V4L2 control-capable camera nodes found.\n'
        return 1
    fi

    old_ifs=$IFS; IFS="$_NL"; set -f
    for dev_path in $nodes; do
        set +f; IFS=$old_ifs
        printf '=== %s (USB %s:%s) ===\n' "$dev_path" "$vendor" "$product"
        q_out=$("$V4L2_BIN" query "$dev_path") || return 1
        QDATA="$q_out" CDATA="$cfg_lines" awk '
        function norm(raw,    s, out, prev_us, i, ch) {
            s = tolower(raw)
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
            out = ""; prev_us = 0
            for (i = 1; i <= length(s); i++) {
                ch = substr(s, i, 1)
                if (ch ~ /[a-z0-9]/) { out = out ch; prev_us = 0 }
                else if (!prev_us) { out = out "_"; prev_us = 1 }
            }
            gsub(/^_+|_+$/, "", out)
            return out
        }
        BEGIN {
            qdata = ENVIRON["QDATA"]
            cdata = ENVIRON["CDATA"]
            alias["auto_white_balance"]     = "white_balance_automatic"
            alias["exposure_auto"]          = "auto_exposure"
            alias["exposure_absolute"]      = "exposure_time_absolute"
            alias["exposure_auto_priority"] = "exposure_dynamic_framerate"
            alias["focus_auto"]             = "focus_automatic_continuous"

            nc = split(cdata, clines, "\n")
            for (i = 1; i <= nc; i++) {
                if (substr(clines[i], 1, 5) != "CTRL:") continue
                kv = substr(clines[i], 6)
                eq = index(kv, "=")
                if (eq > 0) cfg[substr(kv, 1, eq - 1)] = substr(kv, eq + 1)
            }
            nq = split(qdata, qlines, "\n")
            for (i = 1; i <= nq; i++) {
                if (qlines[i] == "") continue
                split(qlines[i], f, "|")
                qid = f[1] + 0
                nrm = norm(f[8])
                cval = (nrm in cfg) ? cfg[nrm] : "-"
                if (cval == "-") {
                    for (ak in alias) {
                        if (alias[ak] == nrm && (ak in cfg)) { cval = cfg[ak]; break }
                    }
                }
                fl = f[6] + 0
                inact = (int(fl / 16) % 2 == 1) ? " [INACTIVE]" : ""
                printf "  %-30s (0x%08x): cur=%s  min=%s max=%s step=%s def=%s  [conf: %s]%s\n", \
                    nrm, qid, f[7], f[2], f[3], f[4], f[5], cval, inact
            }
        }'
        IFS="$_NL"; set -f
    done
    set +f; IFS=$old_ifs
    return 0
}

cmd_daemon() {
    if [ -L "$LOCK_FILE" ]; then
        printf 'ERROR: Refusing symlink lock file: %s\n' "$LOCK_FILE" >&2
        return 1
    fi
    lock_dir=$(dirname -- "$LOCK_FILE")
    mkdir -p "$lock_dir"
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
        return 0
    fi
    chmod 0600 "$LOCK_FILE" 2>/dev/null || true
    printf '%s\n' "$$" > "$LOCK_FILE"

    stateful_etc=$(dirname -- "$STATEFUL_CONF")
    if [ -L "$stateful_etc" ]; then
        printf 'ERROR: Refusing symlink dir: %s\n' "$stateful_etc" >&2
        return 1
    fi
    mkdir -p "$stateful_etc"

    EV_DIR=$(mktemp -d "${lock_dir}/.cros-cam-ev.XXXXXX")
    chmod 0700 "$EV_DIR"
    EV_FIFO="${EV_DIR}/events.fifo"
    mkfifo -m 0600 "$EV_FIFO"

    mon_pid=""
    burst_pid=""
    daemon_cleanup() {
        if [ -n "${mon_pid:-}" ]; then
            pkill -P "$mon_pid" 2>/dev/null || true
            kill "$mon_pid" 2>/dev/null || true
            wait "$mon_pid" 2>/dev/null || true
        fi
        if [ -n "${burst_pid:-}" ]; then
            pkill -P "$burst_pid" 2>/dev/null || true
            kill "$burst_pid" 2>/dev/null || true
            wait "$burst_pid" 2>/dev/null || true
        fi
        rm -rf -- "$EV_DIR" 2>/dev/null || true
    }
    exec 8<>"$EV_FIFO"
    trap 'daemon_cleanup' EXIT
    trap 'trap - EXIT INT TERM HUP USR1; daemon_cleanup; exit 0' INT TERM
    trap 'printf "RELOAD\n" >&8 2>/dev/null || true' HUP USR1
    cfg_lines=""
    vendor=""
    product=""
    nodes=""
    ignore_open_until=0

    now_sec() {
        IFS='. ' read -r _up_s _ < /proc/uptime 2>/dev/null || _up_s=""
        [ -n "$_up_s" ] && printf '%s\n' "$_up_s" || date +%s
    }

    refresh_watches() {
        [ -n "${mon_pid:-}" ] && kill "$mon_pid" 2>/dev/null || true
        [ -n "${mon_pid:-}" ] && wait "$mon_pid" 2>/dev/null || true
        mon_pid=""

        cfg_lines=$(load_config_lines)
        vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
        product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
        nodes=$(find_camera_nodes "$vendor" "$product")

        ignore_open_until=$(( $(now_sec) + 1 ))
        old_ifs=$IFS; IFS="$_NL"; set -f
        for dev_path in $nodes; do
            set +f; IFS=$old_ifs
            apply_controls_to_node "$dev_path" "$cfg_lines" 1 0 || true
            IFS="$_NL"; set -f
        done
        minijail0 -n -T static -u nobody -g camera -- "$V4L2_BIN" monitor "$stateful_etc" $nodes >&8 8>&- 9>&- 2>/dev/null &
        set +f; IFS=$old_ifs
        mon_pid=$!
    }

    refresh_watches

    while true; do
        rc=0
        IFS= read -r ev <&8 || rc=$?
        if [ "$rc" -ne 0 ]; then
            [ "$rc" -gt 128 ] && continue
            break
        fi
        case "$ev" in
            RELOAD|RESCAN)
                if [ -n "${burst_pid:-}" ]; then
                    pkill -P "$burst_pid" 2>/dev/null || true
                    kill "$burst_pid" 2>/dev/null || true
                    wait "$burst_pid" 2>/dev/null || true
                fi
                burst_pid=""
                sleep 0.1
                refresh_watches
                ;;
            OPEN)
                cur_t=$(now_sec)
                if [ "$cur_t" -le "$ignore_open_until" ]; then
                    continue
                fi
                if [ -n "${burst_pid:-}" ]; then
                    pkill -P "$burst_pid" 2>/dev/null || true
                    kill "$burst_pid" 2>/dev/null || true
                    wait "$burst_pid" 2>/dev/null || true
                fi
                (
                    sleep 0.5 && printf 'BURST\n' >&8 2>/dev/null || exit 0
                ) &
                burst_pid=$!
                ;;
            BURST)
                ignore_open_until=$(( $(now_sec) + 1 ))
                old_ifs=$IFS; IFS="$_NL"; set -f
                for dev_path in $nodes; do
                    set +f; IFS=$old_ifs
                    if is_held_by_other_process "$dev_path"; then
                        apply_controls_to_node "$dev_path" "$cfg_lines" 1 0 || true
                    fi
                    IFS="$_NL"; set -f
                done
                set +f; IFS=$old_ifs
                ;;
        esac
    done
    return 0
}

case "${1:-}" in
    ""|--apply)
        cfg_lines=$(load_config_lines)
        vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
        product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
        nodes=$(find_camera_nodes "$vendor" "$product")
        [ -n "$nodes" ] || { echo "No matching camera" >&2; exit 1; }
        old_ifs=$IFS; IFS="$_NL"; set -f
        for dev_path in $nodes; do
            set +f; IFS=$old_ifs
            apply_controls_to_node "$dev_path" "$cfg_lines" 0 1 || true
            IFS="$_NL"; set -f
        done
        set +f; IFS=$old_ifs
        notify_daemon
        exit 0
        ;;
    --list)
        cmd_list
        exit $?
        ;;
    --reset)
        for ov in "$RUNTIME_CONF" "$STATEFUL_CONF"; do
            if [ -L "$ov" ]; then
                printf 'Refusing symlink override path: %s\n' "$ov" >&2
                exit 1
            fi
            if [ -e "$ov" ]; then
                rm -f -- "$ov"
                printf 'Removed overrides in %s.\n' "$ov"
            fi
        done
        cfg_lines=$(load_config_lines)
        vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
        product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
        nodes=$(find_camera_nodes "$vendor" "$product")
        [ -n "$nodes" ] || { echo "No matching camera" >&2; exit 1; }
        old_ifs=$IFS; IFS="$_NL"; set -f
        for dev_path in $nodes; do
            set +f; IFS=$old_ifs
            apply_controls_to_node "$dev_path" "$cfg_lines" 0 1 || true
            IFS="$_NL"; set -f
        done
        set +f; IFS=$old_ifs
        notify_daemon
        exit 0
        ;;
    --set)
        shift
        persist_save=0
        ov_lines=""
        set -- "$@"
        for item in "$@"; do
            if [ "$item" = "--save" ]; then
                persist_save=1
                continue
            fi
            case "$item" in
                *=*)
                    k=${item%%=*}
                    v=${item#*=}
                    nk=$(normalize_name "$k")
                    cv=$(printf '%s' "$v" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                    if [ -z "$nk" ] || has_control_chars "$k" || has_control_chars "$v"; then
                        printf 'Invalid override item: %s\n' "$item" >&2
                        exit 1
                    fi
                    ov_lines="${ov_lines:+${ov_lines}$_NL}${nk}=${cv}"
                    ;;
                *)
                    printf 'Invalid override argument (expected key=value): %s\n' "$item" >&2
                    exit 1
                    ;;
            esac
        done
        if [ -z "$ov_lines" ]; then
            printf 'Usage: cros-camera-ctrl --set [--save] key1=val1 [key2=val2 ...]\n' >&2
            exit 1
        fi

        cfg_lines=$(load_config_lines)
        vendor=${cfg_lines#*VENDOR:}; vendor=${vendor%%"$_NL"*}
        product=${cfg_lines#*PRODUCT:}; product=${product%%"$_NL"*}
        ov_cfg=$(printf '%s\n' "$ov_lines" | sed 's/^/CTRL:/')
        nodes=$(find_camera_nodes "$vendor" "$product")
        [ -n "$nodes" ] || { echo "No matching camera" >&2; exit 1; }
        old_ifs=$IFS; IFS="$_NL"; set -f
        for dev_path in $nodes; do
            set +f; IFS=$old_ifs
            apply_controls_to_node "$dev_path" "$ov_cfg" 0 1 1 || exit 1
            IFS="$_NL"; set -f
        done
        set +f; IFS=$old_ifs

        target_conf="$RUNTIME_CONF"
        [ "$persist_save" -eq 1 ] && target_conf="$STATEFUL_CONF"
        old_ifs=$IFS
        IFS='
'
        set -f
        set -- $ov_lines
        set +f
        IFS=$old_ifs
        save_overrides "$target_conf" "$@"
        notify_daemon
        exit 0
        ;;
    --daemon)
        cmd_daemon
        exit $?
        ;;
    *)
        usage
        exit 0
        ;;
esac
CTRLEOF
    atomic_install_file "$tmp_ctrl" "${ROOT}/usr/bin/cros-camera-ctrl" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"

    if [ "$have_helper" != 1 ]; then
        echo 'Camera control helper not packaged. Retaining native camera controls.' >&2
        return 0
    fi
    tmp_cinit="${WORK_DIR}/cros-camera-ctrl.conf"
    cat > "$tmp_cinit" <<'INITEOF'
description "Persistent V4L2 camera property daemon for Brunch ChromeOS"
author "brunch-patch"

start on started system-services or started cros-camera
stop on stopping system-services

respawn
respawn limit 10 30

env PATH="/usr/sbin:/usr/bin:/sbin:/bin"

exec /usr/bin/cros-camera-ctrl --daemon
INITEOF
    atomic_install_file "$tmp_cinit" "${ROOT}/etc/init/cros-camera-ctrl.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0"
}
