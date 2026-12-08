#!/bin/sh
# Disable Chromebook firmware-flashing tools on unsupported hardware.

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
mark_err() { ret=$((ret | $1)); }

mkdir -p "${ROOT}/usr/sbin"

TMP_STUB=""
cleanup() { [ -n "${TMP_STUB:-}" ] && rm -f -- "$TMP_STUB" || true; }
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

write_stub_at() {
    target_path="$1"
    err_bit="$2"
    ctx="${3:-u:object_r:cros_unconfined_exec:s0}"
    t_dir=$(dirname -- "$target_path")
    t_base=$(basename -- "$target_path")
    if [ -d "$target_path" ] && [ ! -L "$target_path" ]; then
        mark_err "$err_bit"
        return 0
    fi
    if ! TMP_STUB=$(mktemp "${t_dir}/.${t_base}.tmp.XXXXXX"); then
        TMP_STUB=""
        mark_err "$err_bit"
        return 0
    fi
    if printf '#!/bin/sh\nexit 0\n' > "$TMP_STUB" && chmod 0755 "$TMP_STUB"; then
        set_selinux_ctx "$TMP_STUB" "" "$ctx"
        if mv -f -- "$TMP_STUB" "$target_path"; then
            TMP_STUB=""
        else
            rm -f -- "$TMP_STUB"
            TMP_STUB=""
            mark_err "$err_bit"
        fi
    else
        rm -f -- "$TMP_STUB"
        TMP_STUB=""
        mark_err "$err_bit"
    fi
}

install_noop() {
    tool="$1"
    err_bit="$2"
    ctx="${3:-u:object_r:cros_unconfined_exec:s0}"
    write_stub_at "${ROOT}/usr/sbin/${tool}" "$err_bit" "$ctx"
    if [ -L "${ROOT}/usr/bin/${tool}" ]; then
        link_tgt=$(readlink "${ROOT}/usr/bin/${tool}" 2>/dev/null || printf '')
        case "$link_tgt" in
            "../sbin/${tool}"|"/usr/sbin/${tool}") ;;
            *) write_stub_at "${ROOT}/usr/bin/${tool}" "$err_bit" "$ctx" ;;
        esac
    elif [ -f "${ROOT}/usr/bin/${tool}" ]; then
        write_stub_at "${ROOT}/usr/bin/${tool}" "$err_bit" "$ctx"
    fi
}

install_noop "chromeos-firmwareupdate" 1
install_noop "chromeos-setgoodfirmware" 2
install_noop "chromeos-setgoodkernel" 4
install_noop "flashrom" 8
install_noop "gsctool" 16 "u:object_r:cros_gsctool_exec:s0"

rm -rf -- "${ROOT}/opt/google/touch" "${ROOT}"/opt/google/modemfwd* || mark_err 32

exit "$ret"
