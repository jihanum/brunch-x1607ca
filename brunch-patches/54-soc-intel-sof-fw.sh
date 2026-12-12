#!/bin/sh
# Install Intel SOF IPC4 audio DSP firmware and topologies for LNL/MTL/ARL.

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

sof_firmware=0
for dev in "${SYSFS_ROOT}/bus/pci/devices/"*; do
    [ -r "${dev}/vendor" ] && [ -r "${dev}/device" ] || continue
    IFS= read -r vendor < "${dev}/vendor" 2>/dev/null || vendor=""
    if [ "$vendor" = "0x8086" ]; then
        IFS= read -r device < "${dev}/device" 2>/dev/null || device=""
        case "$device" in
            0x7728|0x7e28|0xa828|0x7f50|0x51ca|0x51cc) sof_firmware=1 ;;
            0x6420|0x64a0|0x64b0|0x6480) sof_firmware=1 ;;
            0x7d40|0x7d45|0x7d55|0x7d60|0x7dd5) sof_firmware=1 ;;
            0x7d51|0x7dd1|0x7d41|0x7d67|0xb640) sof_firmware=1 ;;
        esac
    fi
done

set -f
OLD_IFS=$IFS
IFS=,
for opt in $OPTIONS; do
    case "$opt" in
        sof_firmware|lnl_audio_fw) sof_firmware=1 ;;
        no_sof_firmware|no_lnl_audio_fw) sof_firmware=0 ;;
    esac
done
IFS=$OLD_IFS
set +f

ret=0
if [ "$sof_firmware" -eq 1 ]; then
    log_kmsg "brunch: $0 sof_firmware enabled"
    if [ -L "${ROOT}/lib/firmware" ] || [ -L "${ROOT}/lib/firmware/intel" ]; then
        ret=1
    elif [ ! -f "${ROOTC}/packages/intel-sof-fw.tar.gz" ] || ! tar --no-same-owner --no-same-permissions -zxf "${ROOTC}/packages/intel-sof-fw.tar.gz" -C "$ROOT_DIR"; then
        ret=1
    elif [ -d "${ROOT}/lib/firmware/intel" ]; then
        find "${ROOT}/lib/firmware/intel" -exec setfattr -h -n security.selinux -v "u:object_r:cros_system_file:s0" -- {} + 2>/dev/null || \
            chcon -hR -- u:object_r:cros_system_file:s0 "${ROOT}/lib/firmware/intel" 2>/dev/null || true
    fi
fi

exit "$ret"
