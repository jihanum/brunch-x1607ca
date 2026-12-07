#!/bin/sh
# Install the Mesa graphics stack override for Intel Lunar Lake / Arrow Lake GPUs.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi
ROOT_DIR="${ROOT:-/}"

if [ -n "${BRUNCH_ROOTC:-}" ]; then
    ROOTC="${BRUNCH_ROOTC%/}"
elif [ -d /rootc/packages ]; then
    ROOTC="/rootc"
else
    ROOTC=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
fi
SYSFS_ROOT="${BRUNCH_SYSFS:-/sys}"
KMSG_DEV="${BRUNCH_KMSG:-/dev/kmsg}"
OPTIONS="${1:-}"

log_kmsg() {
    if [ -w "$KMSG_DEV" ]; then
        printf '%s\n' "$1" > "$KMSG_DEV" 2>/dev/null || true
    fi
    return 0
}

lnl_mesa=0
for dev in "${SYSFS_ROOT}/bus/pci/devices/"*; do
    [ -r "${dev}/vendor" ] && [ -r "${dev}/device" ] || continue
    IFS= read -r vendor < "${dev}/vendor" 2>/dev/null || vendor=""
    if [ "$vendor" = "0x8086" ]; then
        if [ -r "${dev}/class" ]; then
            IFS= read -r pclass < "${dev}/class" 2>/dev/null || pclass=""
            case "$pclass" in
                0x03*) ;;
                *) continue ;;
            esac
        fi
        IFS= read -r device < "${dev}/device" 2>/dev/null || device=""
        case "$device" in
            0x6420|0x64a0|0x64b0|0x6480|0x7dd1|0x7d51|0x7d41|0x7d67) lnl_mesa=1 ;;
        esac
    fi
done

set -f
OLD_IFS=$IFS
IFS=,
for opt in $OPTIONS; do
    case "$opt" in
        lnl_mesa) lnl_mesa=1 ;;
        no_lnl_mesa) lnl_mesa=0 ;;
    esac
done
IFS=$OLD_IFS
set +f

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_CONF=""
TMP_UI=""
cleanup() {
    [ -n "${TMP_CONF:-}" ] && rm -f -- "$TMP_CONF" || true
    [ -n "${TMP_UI:-}" ] && rm -f -- "$TMP_UI" || true
}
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

label_extracted_tar() {
    pkg="$1"
    rdir="${2%/}"
    default_ctx="$3"
    [ -f "$pkg" ] || return 0
    tar -ztf "$pkg" 2>/dev/null | while IFS= read -r ent; do
        ent=${ent#./}
        ent=${ent%/}
        case "$ent" in
            ""|.|..|/*|../*|*/..|*/../*) continue ;;
            etc|usr|lib|lib64|usr/bin|usr/sbin|usr/lib|usr/lib64|usr/share) continue ;;
        esac
        tgt="${rdir}/${ent}"
        [ -e "$tgt" ] || [ -L "$tgt" ] || continue
        set_selinux_ctx "$tgt" "" "$default_ctx"
    done
    if [ -d "${rdir}/usr/lib64/gbm" ] && [ ! -L "${rdir}/usr/lib64/gbm" ]; then
        set_selinux_ctx "${rdir}/usr/lib64/gbm" "" "$default_ctx"
    fi
    return 0
}

if [ "$lnl_mesa" -eq 1 ]; then
    log_kmsg "brunch: $0 lnl_mesa enabled"
    if [ ! -f "${ROOTC}/packages/mesa-lnl.tar.gz" ] || ! tar --no-same-owner --no-same-permissions -zxf "${ROOTC}/packages/mesa-lnl.tar.gz" -C "$ROOT_DIR"; then
        mark_err 1
    else
        label_extracted_tar "${ROOTC}/packages/mesa-lnl.tar.gz" "$ROOT" "u:object_r:cros_system_file:s0"
    fi

    mkdir -p "${ROOT}/etc"
    CHROME_DEV="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$CHROME_DEV" ]; then
        mark_err 2
    elif ! TMP_CONF=$(mktemp "${ROOT}/etc/.chrome_dev.conf.tmp.XXXXXX"); then
        TMP_CONF=""
        mark_err 2
    else
        if [ -f "$CHROME_DEV" ]; then
            awk '
                /^# --- MESA_LNL_START ---$/ { skip = 1; next }
                /^# --- MESA_LNL_END ---$/ { skip = 0; next }
                /^# --- (PATCH[0-9][0-9]_[A-Z0-9_]+|CBX_PATCH)_START ---$/ { in_other = 1; print; next }
                /^# --- (PATCH[0-9][0-9]_[A-Z0-9_]+|CBX_PATCH)_END ---$/ { in_other = 0; print; next }
                !skip && !in_other && /^# mesa-lnl \(Lunar Lake\):/ { next }
                !skip && !in_other && /^(--use-angle=gl|--use-cmd-decoder=passthrough|--ignore-gpu-blocklist|--disable-gpu-sandbox)$/ { next }
                !skip { print }
            ' "$CHROME_DEV" > "$TMP_CONF"
        fi
        if cat >> "$TMP_CONF" <<'CHROMEFLAGS' && chmod 0644 "$TMP_CONF"
# --- MESA_LNL_START ---
# mesa-lnl (Lunar Lake): force ANGLE on native GL (iris), see brunch 85-mesa_lnl.sh
--use-angle=gl
--use-cmd-decoder=passthrough
--ignore-gpu-blocklist
--disable-gpu-sandbox
# --- MESA_LNL_END ---
CHROMEFLAGS
        then
            set_selinux_ctx "$TMP_CONF" "" "u:object_r:cros_conf_file:s0"
            if mv -f -- "$TMP_CONF" "$CHROME_DEV"; then
                TMP_CONF=""
            else
                rm -f -- "$TMP_CONF"
                TMP_CONF=""
                mark_err 2
            fi
        else
            rm -f -- "$TMP_CONF"
            TMP_CONF=""
            mark_err 2
        fi
    fi

    UI_CONF="${ROOT}/etc/init/ui.conf"
    if [ -f "$CHROME_DEV" ] && [ -f "$UI_CONF" ] && [ ! -L "$UI_CONF" ] && \
       grep -qE '^[[:space:]]*"?--chrome-command=/opt/google/chrome/chrome' "$UI_CONF" 2>/dev/null; then
        ui_flags=$(awk '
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
        ui_repl="--chrome-command=/opt/google/chrome/chrome"
        [ -n "$ui_flags" ] && ui_repl="${ui_repl} ${ui_flags}"
        if ! TMP_UI=$(mktemp "${ROOT}/etc/init/.ui.conf.tmp.XXXXXX"); then
            TMP_UI=""
            mark_err 2
        elif BRUNCH_UI_REPL="$ui_repl" awk '
            /^[[:space:]]*"?--chrome-command=\/opt\/google\/chrome\/chrome/ {
                has_bs = ($0 ~ /\\[[:space:]]*$/)
                printf "  \"%s\"%s\n", ENVIRON["BRUNCH_UI_REPL"], (has_bs ? " \\" : "")
                next
            }
            { print }
        ' "$UI_CONF" > "$TMP_UI" && chmod 0644 "$TMP_UI"; then
            set_selinux_ctx "$TMP_UI" "" "u:object_r:cros_conf_file:s0"
            if mv -f -- "$TMP_UI" "$UI_CONF"; then
                TMP_UI=""
            else
                rm -f -- "$TMP_UI"
                TMP_UI=""
                mark_err 2
            fi
        else
            rm -f -- "$TMP_UI"
            TMP_UI=""
            mark_err 2
        fi
    fi
fi

exit "$ret"
