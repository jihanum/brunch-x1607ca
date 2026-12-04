#!/bin/sh
# Adjust cap_bpf in patchpanel.conf (and minijail config if present) according to the running kernel version (5.8+ supports cap_bpf).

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
CONF="${ROOT}/etc/init/patchpanel.conf"

if [ ! -f "$CONF" ] || [ -L "$CONF" ]; then
    exit 0
fi

cmdline_first=$(awk '{ print $1; exit }' "${PROC_ROOT}/cmdline" 2>/dev/null || true)
kver=""
[ -r "${PROC_ROOT}/version" ] && IFS= read -r kver < "${PROC_ROOT}/version" 2>/dev/null || true

disable_bpf=0
case "$cmdline_first" in
    *chromebook-4.19*|*kernel-4.19*|*chromebook-5.4*|*kernel-5.4*)
        disable_bpf=1
        ;;
esac

if [ -n "$kver" ]; then
    k_old=$(printf '%s\n' "$kver" | awk '{
        if (match($0, /Linux version [0-9]+\.[0-9]+/)) {
            v = substr($0, RSTART + 14, RLENGTH - 14)
            split(v, p, ".")
            maj = p[1] + 0; min = p[2] + 0
            if (maj < 5 || (maj == 5 && min < 8)) { print 1; exit }
        }
        print 0
    }')
    [ "$k_old" = "1" ] && disable_bpf=1
fi

TMP_CONF=""
cleanup() { [ -n "${TMP_CONF:-}" ] && rm -f -- "$TMP_CONF" || true; }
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

patch_cap_bpf_file() {
    target_f="$1"
    ref_f="$2"
    ctx_f="$3"
    [ -f "$target_f" ] && [ ! -L "$target_f" ] || return 0
    t_dir=$(dirname -- "$target_f")
    t_base=$(basename -- "$target_f")
    TMP_CONF=$(mktemp "${t_dir}/.${t_base}.tmp.XXXXXX")
    if [ "$disable_bpf" -eq 1 ]; then
        sed -E 's|^([[:space:]]*)(caps="\$\{caps\},cap_bpf")$|\1# \2|g' "$target_f" > "$TMP_CONF"
    else
        sed -E 's|^([[:space:]]*)#[[:space:]]*(caps="\$\{caps\},cap_bpf")$|\1\2|g' "$target_f" > "$TMP_CONF"
    fi
    chmod 0644 "$TMP_CONF"
    mv -f "$TMP_CONF" "$target_f"
    TMP_CONF=""
    set_selinux_ctx "$target_f" "$ref_f" "$ctx_f"
}

patch_cap_bpf_file "$CONF" "${ROOT}/etc/init/ui.conf" "u:object_r:cros_conf_file:s0"
patch_cap_bpf_file "${ROOT}/usr/share/minijail/patchpanel.conf" "${ROOT}/etc/init/ui.conf" "u:object_r:cros_system_file:s0"
exit 0
