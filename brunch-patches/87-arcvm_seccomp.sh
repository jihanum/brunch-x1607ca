#!/bin/sh
# Install the crosvm seccomp preload shim and POSIX wrapper for ARCVM/termina.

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

arcvm_seccomp=0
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
            0x6420|0x64a0|0x64b0|0x6480|0x7dd1|0x7d51|0x7d41|0x7d67) arcvm_seccomp=1 ;;
        esac
    fi
done

set -f
OLD_IFS=$IFS
IFS=,
for opt in $OPTIONS; do
    case "$opt" in
        arcvm_seccomp) arcvm_seccomp=1 ;;
        no_arcvm_seccomp) arcvm_seccomp=0 ;;
    esac
done
IFS=$OLD_IFS
set +f

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_WRAP=""
cleanup() { [ -n "${TMP_WRAP:-}" ] && rm -f -- "$TMP_WRAP" || true; }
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

if [ "$arcvm_seccomp" -eq 1 ]; then
    log_kmsg "brunch: $0 arcvm_seccomp enabled"

    mkdir -p "${ROOT}/usr/lib64" "${ROOT}/usr/bin"
    SHIM_PKG="${ROOTC}/packages/arcvm-noseccomp-shim.tar.gz"
    if [ ! -f "$SHIM_PKG" ] || ! tar --no-same-owner --no-same-permissions -zxf "$SHIM_PKG" -C "${ROOT}/usr/lib64"; then
        mark_err 1
    fi
    if [ -f "${ROOT}/usr/lib64/brunch-noseccomp-shim.so" ] && [ ! -L "${ROOT}/usr/lib64/brunch-noseccomp-shim.so" ] && \
       chmod 0644 "${ROOT}/usr/lib64/brunch-noseccomp-shim.so"; then
        set_selinux_ctx "${ROOT}/usr/lib64/brunch-noseccomp-shim.so" "" "u:object_r:cros_system_file:s0"
    else
        mark_err 2
    fi

    if [ ! -e "${ROOT}/usr/bin/crosvm.bin" ] && [ ! -L "${ROOT}/usr/bin/crosvm.bin" ]; then
        if [ -f "${ROOT}/usr/bin/crosvm" ] && [ ! -L "${ROOT}/usr/bin/crosvm" ]; then
            crosvm_magic=$(dd if="${ROOT}/usr/bin/crosvm" bs=1 count=4 2>/dev/null | od -An -tx1 | tr -d ' \t\r\n' || true)
            if [ "$crosvm_magic" = "7f454c46" ]; then
                if mv -- "${ROOT}/usr/bin/crosvm" "${ROOT}/usr/bin/crosvm.bin"; then
                    set_selinux_ctx "${ROOT}/usr/bin/crosvm.bin" "" "u:object_r:cros_crosvm_exec:s0"
                else
                    mark_err 4
                fi
            else
                mark_err 4
            fi
        else
            mark_err 4
        fi
    fi

    if [ -f "${ROOT}/usr/bin/crosvm.bin" ] && [ ! -L "${ROOT}/usr/bin/crosvm.bin" ]; then
        if ! TMP_WRAP=$(mktemp "${ROOT}/usr/bin/.crosvm.tmp.XXXXXX"); then
            TMP_WRAP=""
            mark_err 8
        elif cat > "$TMP_WRAP" <<'CROSVMWRAP' && chmod 0755 "$TMP_WRAP"
#!/bin/sh
set -eu
wrap=0
prev_tag=0
for a in "$@"; do
    if [ "$prev_tag" -eq 1 ]; then
        case "$a" in
            ARCVM*|arcvm*|VM\(*) wrap=1 ;;
        esac
        prev_tag=0
        continue
    fi
    case "$a" in
        --) break ;;
        --syslog-tag=ARCVM*|--syslog-tag=arcvm*|--syslog-tag=VM\(*) wrap=1 ;;
        --syslog-tag) prev_tag=1 ;;
    esac
done
if [ "$wrap" -eq 1 ] && [ -f /usr/lib64/brunch-noseccomp-shim.so ] && [ ! -L /usr/lib64/brunch-noseccomp-shim.so ]; then
    case ":${LD_PRELOAD:-}:" in
        *:/usr/lib64/brunch-noseccomp-shim.so:*) ;;
        *) LD_PRELOAD="/usr/lib64/brunch-noseccomp-shim.so${LD_PRELOAD:+:${LD_PRELOAD}}" ;;
    esac
    export LD_PRELOAD
fi
exec /usr/bin/crosvm.bin "$@"
CROSVMWRAP
        then
            set_selinux_ctx "$TMP_WRAP" "" "u:object_r:cros_crosvm_exec:s0"
            if mv -f -- "$TMP_WRAP" "${ROOT}/usr/bin/crosvm"; then
                TMP_WRAP=""
            else
                rm -f -- "$TMP_WRAP"
                TMP_WRAP=""
                mark_err 8
            fi
        else
            rm -f -- "$TMP_WRAP"
            TMP_WRAP=""
            mark_err 8
        fi
    else
        mark_err 8
    fi
fi

exit "$ret"
