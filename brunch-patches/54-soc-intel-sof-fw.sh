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
        find "${ROOT}/lib/firmware/intel" -exec setfattr -h -n security.selinux -v "u:object_r:cros_system_file:s0" -- {} + || ret=1
    fi
else
    patch_skip "SOF firmware not selected"
fi

exit "$ret"
