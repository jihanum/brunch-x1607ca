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

# No PCI ID proves that a seccomp bypass is necessary or safe.
if has_opt arcvm_seccomp; then
    echo "58: arcvm_seccomp requested a sandbox bypass. Remove that obsolete option." >&2
    exit 8
fi
vm=$ROOT/usr/bin/crosvm
if [ -e "$vm" ] || [ -L "$vm" ]; then
    [ -f "$vm" ] && [ ! -L "$vm" ] && [ -x "$vm" ] &&
        [ "$(od -An -N4 -tx1 "$vm" | tr -d '[:space:]')" = 7f454c46 ] ||
        { echo '58: expected native crosvm. Rebuild from a clean recovery.' >&2; exit 8; }
    log_kmsg "brunch: native crosvm retained. Other GPU combinations unverified."
fi

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_WRAP=""
cleanup() { [ -n "${TMP_WRAP:-}" ] && rm -f -- "$TMP_WRAP" || true; }
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

mkdir -p "${ROOT}/usr/lib/tmpfiles.d"
TMP_WRAP=$(mktemp "${ROOT}/usr/lib/tmpfiles.d/.99-cros-media-dirs.conf.tmp.XXXXXX")
if cat > "$TMP_WRAP" <<'MEDIAEOF' && chmod 0644 "$TMP_WRAP"
d /media/removable 0755 root root -
d /media/archive 0755 cros-disks cros-disks -
d /media/fuse 0755 root root -
d /var/lib/ml_core/stable_delegate_cache 2775 ml-core ml-core -
MEDIAEOF
then
    set_selinux_ctx "$TMP_WRAP" "${ROOT}/usr/lib/tmpfiles.d/chromeos.conf" "u:object_r:cros_system_file:s0"
    mv -f -- "$TMP_WRAP" "${ROOT}/usr/lib/tmpfiles.d/99-cros-media-dirs.conf"
    TMP_WRAP=""
else
    rm -f -- "$TMP_WRAP"
    TMP_WRAP=""
    mark_err 16
fi

if [ "$LIVE" -eq 1 ] && [ -d /media ] && [ ! -L /media ]; then
    mkdir -p -m 0755 -- /media/removable /media/archive /media/fuse
    chown 0:0 -- /media/removable /media/fuse
    chmod 0755 -- /media/removable /media/archive /media/fuse
    if id cros-disks >/dev/null 2>&1; then
        chown cros-disks:cros-disks -- /media/archive
    else
        chown 0:0 -- /media/archive
    fi
fi

mkdir -p "${ROOT}/usr/sbin"
TMP_WRAP=$(mktemp "${ROOT}/usr/sbin/.brunch-boot-nvme.XXXXXXXX")
cat > "$TMP_WRAP" <<'NVME_HELPER'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
disk=$(rootdev -d) || exit 1
node=$(readlink -f "/sys/class/block/${disk##*/}") || exit 1
if [ -d "$node/loop" ]; then
    backing=$(losetup -n -O BACK-MAJ:MIN "$disk") || exit 1
    backing=$(printf '%s' "$backing" | tr -d '[:space:]')
    case "$backing" in ''|*[!0-9:]*|:*|*:) exit 1 ;; esac
    node=$(readlink -f "/sys/dev/block/$backing") || exit 1
fi
[ ! -f "$node/partition" ] || node=${node%/*}
[ -r "$node/device/transport" ] && [ "$(cat "$node/device/transport")" = pcie ] || exit 1
[ "$(cat "$node/removable")" = 0 ] || exit 1
if [ "$#" -gt 0 ]; then
    case "$1" in ''|*[!a-zA-Z0-9_-]*) exit 1 ;; esac
    candidate=$(readlink -f "/sys/class/block/$1") || exit 1
    [ ! -f "$candidate/partition" ] || candidate=${candidate%/*}
    [ "$candidate" = "$node" ] || exit 1
fi
printf '%s\n' "${node##*/}"
NVME_HELPER
chmod 0755 "$TMP_WRAP"
set_selinux_ctx "$TMP_WRAP" "${ROOT}/usr/bin/rootdev" "u:object_r:cros_system_file:s0"
mv -f -- "$TMP_WRAP" "${ROOT}/usr/sbin/brunch-boot-nvme"
TMP_WRAP=""

mkdir -p "${ROOT}/etc/udev/rules.d"
TMP_WRAP=$(mktemp "${ROOT}/etc/udev/rules.d/.99-hide-internal-nvme.rules.tmp.XXXXXX")
if cat > "$TMP_WRAP" <<'NVMEEOF' && chmod 0644 "$TMP_WRAP"
SUBSYSTEM=="block", SUBSYSTEMS=="usb", GOTO="hide_internal_nvme_end"
SUBSYSTEM=="block", ENV{ID_BUS}=="usb", GOTO="hide_internal_nvme_end"

SUBSYSTEM=="block", SUBSYSTEMS=="thunderbolt", GOTO="hide_internal_nvme_end"
SUBSYSTEM=="block", ATTRS{external_facing}=="1", GOTO="hide_internal_nvme_end"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme*", SUBSYSTEMS=="pci", PROGRAM=="/usr/sbin/brunch-boot-nvme %k", ENV{UDISKS_PRESENTATION_HIDE}="1", ENV{UDISKS_IGNORE}="1"

LABEL="hide_internal_nvme_end"
NVMEEOF
then
    set_selinux_ctx "$TMP_WRAP" "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"
    mv -f -- "$TMP_WRAP" "${ROOT}/etc/udev/rules.d/99-hide-internal-nvme.rules"
    TMP_WRAP=""
else
    rm -f -- "$TMP_WRAP"
    TMP_WRAP=""
    mark_err 32
fi

if [ "$LIVE" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules 2>/dev/null || true
    udevadm trigger --subsystem-match=block --action=change --sysname-match="nvme*" --settle 2>/dev/null || true
fi

for arc_obj in \
    "${ROOT}/usr/libexec/virgl_render_server" \
    "${ROOT}/opt/google/vms/android/system.raw.img"
do
    if [ -f "$arc_obj" ] && [ ! -L "$arc_obj" ]; then
        set_selinux_ctx "$arc_obj" "${ROOT}/opt/google/vms/android/vendor.raw.img" "u:object_r:cros_system_file:s0"
    fi
done
if [ -f "${ROOT}/usr/bin/crosvm" ] && [ ! -L "${ROOT}/usr/bin/crosvm" ]; then
    set_selinux_ctx "${ROOT}/usr/bin/crosvm" "${ROOT}/usr/bin/crosvm.bin" "u:object_r:cros_crosvm_exec:s0"
fi

exit "$ret"
