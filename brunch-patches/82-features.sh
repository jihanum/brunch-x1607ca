#!/bin/sh
# Configure ChromeOS flags in /etc/chrome_dev.conf and /etc/init/ui.conf.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi
PROC_ROOT="${BRUNCH_PROC:-/proc}"
OPTIONS="${1:-}"

has_opt() {
    case ",${OPTIONS}," in
        *,"$1",*) return 0 ;;
        *) return 1 ;;
    esac
}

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
        chcon --reference="$ref" "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr --only-values -n security.selinux "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -n security.selinux -v "$ref_ctx" "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
}

acpi_power_button=0
acpi_power_button_sleep=0
enable_crosh_sudo=0
if has_opt "acpi_power_button"; then acpi_power_button=1; fi
if has_opt "acpi_power_button_sleep"; then acpi_power_button_sleep=1; fi
if has_opt "enable_crosh_sudo"; then enable_crosh_sudo=1; fi

cros_debug=0
cmdline_raw=""
[ -r "${PROC_ROOT}/cmdline" ] && IFS= read -r cmdline_raw < "${PROC_ROOT}/cmdline" 2>/dev/null || true
set -f
for tok in $cmdline_raw; do
    [ "$tok" = "cros_debug" ] && cros_debug=1
done
set +f

CHROME_DEV="${ROOT}/etc/chrome_dev.conf"
UI_CONF="${ROOT}/etc/init/ui.conf"
PM_DIR="${ROOT}/usr/share/power_manager/board_specific"

[ -f "$CHROME_DEV" ] || mark_err 1
mkdir -p "${ROOT}/etc"

TMP_FILE=$(mktemp "${ROOT}/etc/.chrome_dev.conf.tmp.XXXXXX")
PRESERVED_BLOCKS=""
if [ -f "$CHROME_DEV" ] && [ ! -L "$CHROME_DEV" ]; then
    PRESERVED_BLOCKS=$(awk '/^# --- PATCH0[1-9]_[A-Z0-9_]+_START ---$/ { keep=1 } keep { print } /^# --- PATCH0[1-9]_[A-Z0-9_]+_END ---$/ { keep=0 }' "$CHROME_DEV")
fi
if {
    printf '%s\n' '--ash-debug-shortcuts'
    printf '%s\n' '--gpu-sandbox-failures-fatal=no'
    printf '%s\n' '--enable-hardware-overlays=single-fullscreen,single-on-top'
    if [ "$acpi_power_button" -eq 1 ]; then
        printf '%s\n' '--aura-legacy-power-button'
    fi
    if [ -n "$PRESERVED_BLOCKS" ]; then
        printf '%s\n' "$PRESERVED_BLOCKS"
    fi
} > "$TMP_FILE" && chmod 0644 "$TMP_FILE" && mv -f "$TMP_FILE" "$CHROME_DEV"; then
    TMP_FILE=""
    set_selinux_ctx "$CHROME_DEV" "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"
else
    rm -f -- "$TMP_FILE"
    TMP_FILE=""
    mark_err 4
fi

if [ "$acpi_power_button" -eq 1 ] || [ "$acpi_power_button_sleep" -eq 1 ]; then
    mkdir -p "$PM_DIR"
    LPB_DST="${PM_DIR}/legacy_power_button"
    if [ -L "$LPB_DST" ]; then
        mark_err 32
    else
        TMP_FILE=$(mktemp "${PM_DIR}/.legacy_power_button.tmp.XXXXXX")
        if printf '1\n' > "$TMP_FILE" && chmod 0644 "$TMP_FILE" && mv -f "$TMP_FILE" "$LPB_DST"; then
            TMP_FILE=""
            set_selinux_ctx "$LPB_DST" "" "u:object_r:cros_system_file:s0"
        else
            rm -f -- "$TMP_FILE"
            TMP_FILE=""
            mark_err 32
        fi
    fi
fi

if [ "$enable_crosh_sudo" -eq 1 ] && [ -f "$UI_CONF" ] && [ ! -L "$UI_CONF" ]; then
    MINIOVERRIDE="/usr/lib/brunch-base/minioverride.so"
    for cand_lib in /usr/lib/brunch-base/minioverride.so /usr/lib64/brunch-base/minioverride.so; do
        if [ -f "${ROOT}${cand_lib}" ]; then
            MINIOVERRIDE="$cand_lib"
            break
        fi
    done
    if ! grep -q "^env LD_PRELOAD=${MINIOVERRIDE}$" "$UI_CONF"; then
        TMP_FILE=$(mktemp "${ROOT}/etc/init/.ui.conf.tmp.XXXXXX")
        if {
            printf 'env LD_PRELOAD=%s\n' "$MINIOVERRIDE"
            cat "$UI_CONF"
        } > "$TMP_FILE" && chmod 0644 "$TMP_FILE" && mv -f "$TMP_FILE" "$UI_CONF"; then
            TMP_FILE=""
            set_selinux_ctx "$UI_CONF" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
        else
            rm -f -- "$TMP_FILE"
            TMP_FILE=""
            mark_err 64
        fi
    fi
fi

if [ "$cros_debug" -eq 0 ] && [ -f "$UI_CONF" ] && [ ! -L "$UI_CONF" ]; then
    if grep -qE '"\$\{CHROME_COMMAND_FLAG\}"|\$\{CHROME_COMMAND_FLAG\}' "$UI_CONF"; then
        flags=$(awk '!/^[[:space:]]*(#|$)/ { gsub(/"/, "", $0); printf "%s%s", (n++ ? " " : ""), $0 }' "$CHROME_DEV")
        repl="--chrome-command=/opt/google/chrome/chrome"
        [ -n "$flags" ] && repl="${repl} ${flags}"
        TMP_FILE=$(mktemp "${ROOT}/etc/init/.ui.conf.tmp.XXXXXX")
        if awk -v rep="$repl" '
            {
                line = $0
                out = ""
                while ((pos = index(line, "\"${CHROME_COMMAND_FLAG}\"")) > 0 || (pos = index(line, "${CHROME_COMMAND_FLAG}")) > 0) {
                    if (substr(line, pos, 23) == "\"${CHROME_COMMAND_FLAG}\"") {
                        out = out substr(line, 1, pos - 1) "\"" rep "\""
                        line = substr(line, pos + 23)
                    } else {
                        out = out substr(line, 1, pos - 1) "\"" rep "\""
                        line = substr(line, pos + 21)
                    }
                }
                print out line
            }
        ' "$UI_CONF" > "$TMP_FILE" && chmod 0644 "$TMP_FILE" && mv -f "$TMP_FILE" "$UI_CONF"; then
            TMP_FILE=""
            set_selinux_ctx "$UI_CONF" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
        else
            rm -f -- "$TMP_FILE"
            TMP_FILE=""
            mark_err 1024
        fi
    else
        mark_err 512
    fi
fi

exit "$ret"
