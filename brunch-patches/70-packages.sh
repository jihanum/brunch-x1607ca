#!/bin/sh
# Install complementary Brunch packages (base tools, chromebook_audio, rtbth).

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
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
OPTIONS="${1:-}"

has_opt() {
    case ",${OPTIONS}," in
        *,"$1",*) return 0 ;;
        *) return 1 ;;
    esac
}

ret=0
mark_err() { ret=$((ret | $1)); }

set_selinux_ctx() {
    dst="$1"
    ctx="$2"
    if command -v chcon >/dev/null 2>&1; then
        chcon -h "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -h -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
}

label_extracted_tar() {
    pkg="$1"
    rdir="${2%/}"
    [ -f "$pkg" ] || return 0
    tar -ztf "$pkg" 2>/dev/null | while IFS= read -r ent; do
        ent=${ent#./}
        case "$ent" in
            ""|.|*/|/*|*../*) continue ;;
        esac
        tgt="${rdir}/${ent}"
        [ -e "$tgt" ] || [ -L "$tgt" ] || continue
        ctx="u:object_r:cros_system_file:s0"
        case "$ent" in
            etc/init/*.conf) ctx="u:object_r:cros_conf_file:s0" ;;
            lib/udev/rules.d/*|usr/lib/udev/rules.d/*) ctx="u:object_r:cros_udev_rules_file:s0" ;;
        esac
        set_selinux_ctx "$tgt" "$ctx"
    done
    for d_rel in usr/lib/brunch-base etc/terminfo; do
        d_abs="${rdir}/${d_rel}"
        [ -d "$d_abs" ] && [ ! -L "$d_abs" ] && set_selinux_ctx "$d_abs" "u:object_r:cros_system_file:s0"
    done
}

if [ ! -f "${ROOTC}/packages/base.tar.gz" ] || ! tar --no-same-owner -zxf "${ROOTC}/packages/base.tar.gz" -C "$ROOT_DIR"; then
    mark_err 1
else
    label_extracted_tar "${ROOTC}/packages/base.tar.gz" "$ROOT"
fi

if has_opt "chromebook_audio"; then
    board=""
    for dmi_field in board_name product_name; do
        [ -r "${SYSFS_ROOT}/class/dmi/id/${dmi_field}" ] || continue
        IFS= read -r raw_board < "${SYSFS_ROOT}/class/dmi/id/${dmi_field}" 2>/dev/null || raw_board=""
        cand=$(printf '%s\n' "$raw_board" | awk '{ s = tolower($0); gsub(/[^a-z0-9_-]/, "", s); print s }')
        case "$cand" in
            ""|brunch|unknown|defaultstring|tobefilledbyoem) continue ;;
            *) board="$cand"; break ;;
        esac
    done
    audio_pkg="${ROOTC}/packages/chromebook_audio/${board}.tar.gz"
    if [ -z "$board" ] || [ ! -f "$audio_pkg" ] || ! tar --no-same-owner -zxf "$audio_pkg" -C "$ROOT_DIR"; then
        mark_err 2
    else
        label_extracted_tar "$audio_pkg" "$ROOT"
    fi
fi

if has_opt "rtbth"; then
    rtbth_pkg="${ROOTC}/packages/rtbth.tar.gz"
    if [ ! -f "$rtbth_pkg" ] || ! tar --no-same-owner -zxf "$rtbth_pkg" -C "$ROOT_DIR"; then
        mark_err 4
    else
        label_extracted_tar "$rtbth_pkg" "$ROOT"
    fi
fi

exit "$ret"
