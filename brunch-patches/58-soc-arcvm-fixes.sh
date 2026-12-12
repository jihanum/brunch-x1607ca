#!/bin/sh
# 58-soc-arcvm-fixes.sh
# Install the crosvm seccomp preload shim/wrapper for ARCVM/termina, media tmpfiles dirs,
# internal NVMe UDISKS_IGNORE udev guard, and ARCVM SELinux context repairs.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ -z "$ROOT" ] && LIVE="${BRUNCH_LIVE:-1}" || LIVE="${BRUNCH_LIVE:-0}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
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
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v chcon >/dev/null 2>&1; then
        chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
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

# Media / cros-disks directories tmpfiles rule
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

# Match only the fixed PCIe NVMe namespace containing the running Brunch system.
mkdir -p "${ROOT}/usr/sbin"
TMP_WRAP=$(mktemp "${ROOT}/usr/sbin/.brunch-boot-nvme.XXXXXXXX")
cat > "$TMP_WRAP" <<'NVME_HELPER'
#!/bin/sh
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
# Explicit USB mass-storage allowlist guard: never hide external USB drives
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

# Restore SELinux labels for ARCVM virgl_render_server / system.raw.img / crosvm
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
