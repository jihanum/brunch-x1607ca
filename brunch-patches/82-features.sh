#!/bin/sh
# Configure ChromeOS flags in /etc/chrome_dev.conf and /etc/init/ui.conf.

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

if [ -L "$CHROME_DEV" ]; then
    mark_err 4
elif ! TMP_FILE=$(mktemp "${ROOT}/etc/.chrome_dev.conf.tmp.XXXXXX"); then
    TMP_FILE=""
    mark_err 4
else
    PRESERVED_BLOCKS=""
    if [ -f "$CHROME_DEV" ]; then
        PRESERVED_BLOCKS=$(awk '/^# --- (PATCH[0-9][0-9]_[A-Z0-9_]+|MESA_LNL|CBX_PATCH)_START ---$/ { keep=1 } keep { print } /^# --- (PATCH[0-9][0-9]_[A-Z0-9_]+|MESA_LNL|CBX_PATCH)_END ---$/ { keep=0 }' "$CHROME_DEV")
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
    } > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
        set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_conf_file:s0"
        if mv -f -- "$TMP_FILE" "$CHROME_DEV"; then
            TMP_FILE=""
        else
            rm -f -- "$TMP_FILE"
            TMP_FILE=""
            mark_err 4
        fi
    else
        rm -f -- "$TMP_FILE"
        TMP_FILE=""
        mark_err 4
    fi
fi

if [ "$acpi_power_button" -eq 1 ] || [ "$acpi_power_button_sleep" -eq 1 ]; then
    if [ -L "${ROOT}/usr/share/power_manager" ] || [ -L "$PM_DIR" ]; then
        mark_err 32
    else
        mkdir -p "$PM_DIR"
        LPB_DST="${PM_DIR}/legacy_power_button"
        if [ -L "$LPB_DST" ]; then
            mark_err 32
        elif ! TMP_FILE=$(mktemp "${PM_DIR}/.legacy_power_button.tmp.XXXXXX"); then
            TMP_FILE=""
            mark_err 32
        elif printf '1\n' > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
            set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_usr_dirs:s0"
            if mv -f -- "$TMP_FILE" "$LPB_DST"; then
                TMP_FILE=""
            else
                rm -f -- "$TMP_FILE"
                TMP_FILE=""
                mark_err 32
            fi
        else
            rm -f -- "$TMP_FILE"
            TMP_FILE=""
            mark_err 32
        fi
    fi
fi

if [ "$enable_crosh_sudo" -eq 1 ] && [ -f "$UI_CONF" ] && [ ! -L "$UI_CONF" ]; then
    MINIOVERRIDE=""
    for cand_lib in /usr/lib/brunch-base/minioverride.so /usr/lib64/brunch-base/minioverride.so; do
        if [ -f "${ROOT}${cand_lib}" ] && [ ! -L "${ROOT}${cand_lib}" ]; then
            MINIOVERRIDE="$cand_lib"
            break
        fi
    done
    if [ -n "$MINIOVERRIDE" ] && ! grep -qxF "env LD_PRELOAD=${MINIOVERRIDE}" "$UI_CONF"; then
        if ! TMP_FILE=$(mktemp "${ROOT}/etc/init/.ui.conf.tmp.XXXXXX"); then
            TMP_FILE=""
            mark_err 64
        elif {
            printf 'env LD_PRELOAD=%s\n' "$MINIOVERRIDE"
            cat "$UI_CONF"
        } > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
            set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_conf_file:s0"
            if mv -f -- "$TMP_FILE" "$UI_CONF"; then
                TMP_FILE=""
            else
                rm -f -- "$TMP_FILE"
                TMP_FILE=""
                mark_err 64
            fi
        else
            rm -f -- "$TMP_FILE"
            TMP_FILE=""
            mark_err 64
        fi
    fi
fi

if [ "$cros_debug" -eq 0 ] && [ -f "$UI_CONF" ] && [ ! -L "$UI_CONF" ]; then
    if grep -qE '"\$\{CHROME_COMMAND_FLAG\}"|\$\{CHROME_COMMAND_FLAG\}' "$UI_CONF"; then
        flags=$(awk '
            /^[[:space:]]*(#|$)/ { next }
            { gsub(/\r/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
            !/^--[A-Za-z0-9_.,:=+@\/-]+$/ { next }
            /^--enable-features=/ { ef = (ef ? ef "," : "") substr($0, 19); next }
            /^--disable-features=/ { df = (df ? df "," : "") substr($0, 20); next }
            { out = (out ? out " " : "") $0 }
            END {
                if (ef != "") out = (out ? out " " : "") "--enable-features=" ef
                if (df != "") out = (out ? out " " : "") "--disable-features=" df
                printf "%s", out
            }
        ' "$CHROME_DEV")
        repl="--chrome-command=/opt/google/chrome/chrome"
        [ -n "$flags" ] && repl="${repl} ${flags}"
        if ! TMP_FILE=$(mktemp "${ROOT}/etc/init/.ui.conf.tmp.XXXXXX"); then
            TMP_FILE=""
            mark_err 1024
        elif BRUNCH_UI_REPL="$repl" awk '
            BEGIN {
                rep = ENVIRON["BRUNCH_UI_REPL"]
                qtok = "\"${CHROME_COMMAND_FLAG}\""
                tok  = "${CHROME_COMMAND_FLAG}"
                qlen = length(qtok)
                tlen = length(tok)
            }
            /^[[:space:]]*#/ { print; next }
            {
                line = $0
                out = ""
                while (1) {
                    qp = index(line, qtok)
                    tp = index(line, tok)
                    if (qp > 0 && (tp == 0 || qp <= tp)) {
                        out = out substr(line, 1, qp - 1) "\"" rep "\""
                        line = substr(line, qp + qlen)
                    } else if (tp > 0) {
                        out = out substr(line, 1, tp - 1) "\"" rep "\""
                        line = substr(line, tp + tlen)
                    } else {
                        break
                    }
                }
                print out line
            }
        ' "$UI_CONF" > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
            set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_conf_file:s0"
            if mv -f -- "$TMP_FILE" "$UI_CONF"; then
                TMP_FILE=""
            else
                rm -f -- "$TMP_FILE"
                TMP_FILE=""
                mark_err 1024
            fi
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
