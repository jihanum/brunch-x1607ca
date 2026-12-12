#!/bin/sh
# 90-util-bootscripts.sh
# Allow root-owned, non-writable user bootscripts (*.sh) in /mnt/stateful_partition/brunch/bootscripts/.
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

ret=0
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

REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"

mkdir -p "${ROOT}/etc/init"
TMP_FILE=$(mktemp "${ROOT}/etc/init/.bootscripts.conf.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'BOOTSCRIPTS' && chmod 0644 "$TMP_FILE"
start on stopped udev-trigger

script
    umask 022
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    is_safe_root_dir() {
        [ -d "$1" ] && [ ! -L "$1" ] || return 1
        meta=$(stat -c '%u %a' -- "$1" 2>/dev/null || printf '')
        owner=${meta%% *}
        perm=${meta#* }
        [ "$owner" = "0" ] || return 1
        case "$perm" in
            ''|*[!0-7]*) return 1 ;;
        esac
        perm_oct=$((0${perm}))
        [ $((perm_oct & 022)) -eq 0 ] || return 1
        return 0
    }
    bs_dir="/mnt/stateful_partition/brunch/bootscripts"
    is_safe_root_dir /mnt || exit 0
    is_safe_root_dir /mnt/stateful_partition || exit 0
    is_safe_root_dir /mnt/stateful_partition/brunch || exit 0
    is_safe_root_dir "$bs_dir" || exit 0

    for patch in "${bs_dir}"/*.sh; do
        [ -f "$patch" ] && [ ! -L "$patch" ] || continue
        owner_perm=$(stat -c '%u %a' -- "$patch" 2>/dev/null || printf '')
        owner=${owner_perm%% *}
        perm=${owner_perm#* }
        [ "$owner" = "0" ] || continue
        case "$perm" in
            ''|*[!0-7]*) continue ;;
        esac
        perm_oct=$((0${perm}))
        [ $((perm_oct & 022)) -eq 0 ] || continue
        /bin/sh -- "$patch" || true
    done
end script
BOOTSCRIPTS
then
    set_selinux_ctx "$TMP_FILE" "$REF_INIT" "u:object_r:cros_conf_file:s0"
    dst_bs="${ROOT}/etc/init/bootscripts.conf"
    [ ! -L "$dst_bs" ] || rm -f -- "$dst_bs"
    if mv -f -- "$TMP_FILE" "$dst_bs"; then
        TMP_FILE=""
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        ret=1
    fi
else
    rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    ret=1
fi

exit "$ret"
