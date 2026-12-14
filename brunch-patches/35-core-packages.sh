#!/bin/sh

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [ -d /rootc/patches ]; then ROOTC=/rootc; else ROOTC=/mnt/a; fi
for trusted in "$ROOTC" "$ROOTC/patches" "$ROOTC/patches/lib" "$ROOTC/patches/lib/common.inc"; do
    [ ! -L "$trusted" ] && case "$(stat -c '%u:%g:%a' "$trusted")" in 0:0:755|0:0:700|0:0:644) true ;; *) false ;; esac ||
        { echo "Untrusted patch path $trusted" >&2; exit 1; }
done
. "$ROOTC/patches/lib/common.inc" || exit 1

OPTIONS="${1:-}"

ret=0
mark_err() { ret=$((ret | $1)); }

extract_base() {
    set -- 
    if is_asus_x1607ca; then
        if ! has_opt ipts_touchscreen && ! has_opt ithc_touchscreen; then
            set -- "$@" --exclude 'usr/lib/brunch-base/iptsd*' --exclude 'usr/bin/iptsd*' --exclude 'etc/iptsd*' --exclude 'usr/share/iptsd'
        fi
        has_opt pwa || set -- "$@" --exclude usr/sbin/websocketd --exclude usr/lib/brunch-base/websocketd
    fi
    extract_package "$ROOTC/packages/base.tar.gz" "$@"
}
if [ ! -f "${ROOTC}/packages/base.tar.gz" ] || ! extract_base; then
    mark_err 1
else
    for d in usr/lib/brunch-base etc/terminfo; do
        [ -d "$ROOT/$d" ] || continue
        case "$d" in etc/*) ctx=u:object_r:cros_conf_file:s0 ;; *) ctx=u:object_r:cros_system_file:s0 ;; esac
        set_selinux_ctx "$ROOT/$d" "$ctx" || mark_err 1
    done
fi

if has_opt "chromebook_audio"; then
    board=""
    for dmi_field in board_name product_name; do
        [ -r "${SYSFS_ROOT}/class/dmi/id/${dmi_field}" ] || continue
        IFS= read -r raw_board < "${SYSFS_ROOT}/class/dmi/id/${dmi_field}" 2>/dev/null || raw_board=""
        cand=$(printf '%s\n' "$raw_board" | awk '{ s = tolower($0); gsub(/[^a-z0-9_-]/, "", s); print s }')
        case "$cand" in
            ""|brunch|unknown|defaultstring|tobefilledbyoem) continue ;;
            *)
                if [ -f "${ROOTC}/packages/chromebook_audio/${cand}.tar.gz" ]; then
                    board="$cand"
                    break
                fi
                ;;
        esac
    done
    audio_pkg="${ROOTC}/packages/chromebook_audio/${board}.tar.gz"
    if [ -z "$board" ] || [ ! -f "$audio_pkg" ] || ! extract_package "$audio_pkg"; then
        mark_err 2
    fi
fi

if has_opt "rtbth"; then
    rtbth_pkg="${ROOTC}/packages/rtbth.tar.gz"
    if [ ! -f "$rtbth_pkg" ] || ! extract_package "$rtbth_pkg"; then
        mark_err 4
    fi
fi

exit "$ret"
