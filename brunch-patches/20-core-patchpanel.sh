#!/bin/sh
# Adjust cap_bpf in patchpanel.conf (and minijail config if present) according to the running kernel version (5.8+ supports cap_bpf).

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
CONF="${ROOT}/etc/init/patchpanel.conf"

kver=""
[ -r "${PROC_ROOT}/version" ] && IFS= read -r kver < "${PROC_ROOT}/version" 2>/dev/null || true

disable_bpf=0
parsed_kver=0
if [ -n "$kver" ]; then
    k_res=$(printf '%s\n' "$kver" | awk '{
        if (match($0, /Linux version [0-9]+\.[0-9]+/)) {
            v = substr($0, RSTART + 14, RLENGTH - 14)
            split(v, p, ".")
            maj = p[1] + 0; min = p[2] + 0
            print (maj < 5 || (maj == 5 && min < 8)) ? "old" : "new"
            exit
        }
        print "unknown"
    }')
    case "$k_res" in
        old) disable_bpf=1; parsed_kver=1 ;;
        new) disable_bpf=0; parsed_kver=1 ;;
    esac
fi

if [ "$parsed_kver" -eq 0 ] && [ -r "${PROC_ROOT}/cmdline" ]; then
    cmdline_all=" $(cat "${PROC_ROOT}/cmdline" 2>/dev/null || true) "
    case "$cmdline_all" in
        *chromebook-4.19*|*kernel-4.19*|*chromebook-5.4*|*kernel-5.4*)
            disable_bpf=1
            ;;
    esac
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

patch_cap_bpf_file() {
    target_f="$1"
    ref_f="$2"
    ctx_f="$3"
    [ -f "$target_f" ] && [ ! -L "$target_f" ] || return 0
    t_dir=$(dirname -- "$target_f")
    t_base=$(basename -- "$target_f")
    TMP_CONF=$(mktemp "${t_dir}/.${t_base}.tmp.XXXXXX")
    if [ "$disable_bpf" -eq 1 ]; then
        sed -E 's|^([[:space:]]*)(caps="\$\{caps\},cap_bpf")([[:space:]]*)$|\1# \2\3|g' "$target_f" > "$TMP_CONF"
    else
        sed -E 's|^([[:space:]]*)#[[:space:]]*(caps="\$\{caps\},cap_bpf")([[:space:]]*)$|\1\2\3|g' "$target_f" > "$TMP_CONF"
    fi
    chmod 0644 "$TMP_CONF"
    set_selinux_ctx "$TMP_CONF" "$ref_f" "$ctx_f"
    mv -f -- "$TMP_CONF" "$target_f"
    TMP_CONF=""
}

patch_cap_bpf_file "$CONF" "" "u:object_r:cros_conf_file:s0"
patch_cap_bpf_file "${ROOT}/usr/share/minijail/patchpanel.conf" "" "u:object_r:cros_usr_dirs:s0"
exit 0
