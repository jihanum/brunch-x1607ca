#!/bin/sh
# Disable Chromebook firmware-flashing tools on unsupported hardware.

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

write_stub_at() {
    target_path="$1"
    err_bit="$2"
    t_dir=$(dirname -- "$target_path")
    t_base=$(basename -- "$target_path")
    if [ -d "$target_path" ] && [ ! -L "$target_path" ]; then
        mark_err "$err_bit"
        return 0
    fi
    TMP_STUB=$(mktemp "${t_dir}/.${t_base}.tmp.XXXXXX")
    if printf '#!/bin/sh\nexit 0\n' > "$TMP_STUB" && chmod 0755 "$TMP_STUB" && mv -f "$TMP_STUB" "$target_path"; then
        TMP_STUB=""
        set_selinux_ctx "$target_path" "${ROOT}/bin/sh" "u:object_r:cros_system_file:s0"
    else
        rm -f -- "$TMP_STUB"
        TMP_STUB=""
        mark_err "$err_bit"
    fi
}

install_noop() {
    tool="$1"
    err_bit="$2"
    write_stub_at "${ROOT}/usr/sbin/${tool}" "$err_bit"
    if [ -f "${ROOT}/usr/bin/${tool}" ] && [ ! -L "${ROOT}/usr/bin/${tool}" ]; then
        write_stub_at "${ROOT}/usr/bin/${tool}" "$err_bit"
    fi
}

install_noop "chromeos-firmwareupdate" 1
install_noop "chromeos-setgoodfirmware" 2
install_noop "chromeos-setgoodkernel" 4
install_noop "flashrom" 8
install_noop "gsctool" 16

rm -rf -- "${ROOT}/opt/google/touch" "${ROOT}"/opt/google/modemfwd* || mark_err 32

exit "$ret"
