#!/bin/sh
# Replace chromeos_startup with a portable POSIX /bin/sh startup script.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
    [ "$TARGET_ROOT" = "/" ] && LIVE="${BRUNCH_LIVE:-1}" || LIVE="${BRUNCH_LIVE:-0}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
fi

ret=0
mark_err() { ret=$((ret | $1)); }

mkdir -p "${ROOT}/sbin"
TMP_OUT=""
cleanup() { [ -n "${TMP_OUT:-}" ] && rm -f -- "$TMP_OUT" || true; }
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

TMP_OUT=$(mktemp "${ROOT}/sbin/.chromeos_startup.tmp.XXXXXX")
if cat > "$TMP_OUT" <<'STARTUP' && chmod 0755 "$TMP_OUT" && mv -f "$TMP_OUT" "${ROOT}/sbin/chromeos_startup"
#!/bin/sh
set -u
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

mount_or_fail()
{
    printf 'mount_or_fail was called with the following arguments: %s\n' "$*"
    if ! mount "$@"; then
        reboot -f
    fi
}

mount_with_log()
{
    printf 'mount_with_log was called with the following arguments: %s\n' "$*"
    mount "$@" || true
}

lookup_gid()
{
    awk -F: -v grp="$1" '$1 == grp { print $3; found = 1; exit } END { if (!found) print 0 }' /etc/group 2>/dev/null || printf '0\n'
}

if [ ! -L /root ]; then
    chmod 0700 /root 2>/dev/null || true
    if [ -L /root/brunch_startup_log ]; then
        rm -f -- /root/brunch_startup_log
    fi
    exec >> /root/brunch_startup_log 2>&1
    chmod 0600 /root/brunch_startup_log 2>/dev/null || true
fi
printf 'Brunch startup:\n'

systemd-tmpfiles --create --remove --boot --prefix /dev --prefix /proc --prefix /run || true

mount_with_log -t efivarfs -o nosuid,nodev,noexec efivarfs /sys/firmware/efi/efivars
debugfs_gid=$(lookup_gid "debugfs-access")
mount_with_log -t debugfs -o "nosuid,nodev,noexec,mode=0750,uid=0,gid=${debugfs_gid}" debugfs /sys/kernel/debug
mount_with_log -t tracefs -o "nosuid,nodev,noexec,mode=0750,uid=0,gid=${debugfs_gid}" tracefs /sys/kernel/tracing
mount_with_log -t configfs -o nosuid,nodev,noexec configfs /sys/kernel/config
bpf_gid=$(lookup_gid "bpf-access")
mount_with_log -t bpf -o "nosuid,nodev,noexec,mode=0770,gid=${bpf_gid}" bpf /sys/fs/bpf
mount_with_log -t securityfs -o nosuid,nodev,noexec securityfs /sys/kernel/security
sysctl -q --system || true
mount_with_log -o bind /run/namespaces /run/namespaces
mount_with_log --make-private /run/namespaces

data_partition=""
root_disk=$(rootdev -d 2>/dev/null || true)
if [ -n "$root_disk" ] && [ -b "$root_disk" ] && command -v cgpt >/dev/null 2>&1; then
    cand_state=$(cgpt find -l STATE "$root_disk" 2>/dev/null | head -n 1 || true)
    [ -n "$cand_state" ] && [ -b "$cand_state" ] && data_partition="$cand_state"
fi
if [ -z "$data_partition" ] && command -v blkid >/dev/null 2>&1; then
    cand_state=$(blkid -L H-STATE 2>/dev/null || true)
    [ -n "$cand_state" ] && [ -b "$cand_state" ] && data_partition="$cand_state"
fi
if [ -z "$data_partition" ]; then
    root_src=$(rootdev -s 2>/dev/null || df -P / | awk 'NR == 2 { print $1 }')
    if [ -n "$root_src" ] && [ "$root_src" != "/dev/root" ]; then
        data_partition="$(printf '%s' "$root_src" | sed 's/[0-9][0-9]*$//')1"
    fi
fi
if [ -z "$data_partition" ] || [ ! -b "$data_partition" ]; then
    printf 'data partition %s was not found.\n' "${data_partition:-unknown}"
    reboot -f
fi

tune2fs -g 20119 -O encrypt,project,quota,verity -Q usrquota,grpquota,prjquota "$data_partition" || true
mount_or_fail -o nosuid,nodev,noexec,noatime,commit=600,discard "$data_partition" /mnt/stateful_partition

if [ -f /mnt/stateful_partition/factory_install_reset ]; then
    printf 'the factory_install_reset file triggered a powerwash.\n'
    find /mnt/stateful_partition -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
fi

systemd-tmpfiles --create --remove --boot --prefix /mnt/stateful_partition || true
mount_or_fail -o bind /mnt/stateful_partition/home /home
mount_with_log -o remount,nosuid,nodev,noexec,nosymfollow /home

if [ -f /etc/init/tpm2-simulator.conf ]; then
    initctl start tpm2-simulator || true
fi

mkdir -p /mnt/stateful_partition/encrypted/chronos /mnt/stateful_partition/encrypted/var
chmod 0755 /mnt/stateful_partition/encrypted/chronos /mnt/stateful_partition/encrypted/var
mount_or_fail -o bind /mnt/stateful_partition/encrypted /mnt/stateful_partition/encrypted
mount_or_fail -o bind /mnt/stateful_partition/encrypted/chronos /home/chronos
mount_or_fail -o bind /mnt/stateful_partition/encrypted/var /var
rm -rf /var/log
systemd-tmpfiles --create --remove --boot --prefix /home --prefix /var || true
mount_with_log -o bind /run /var/run
mount_with_log -o bind /run/lock /var/lock

for d in /etc/daemon-store/*/; do
    [ -d "$d" ] || continue
    dname=${d%/}
    dname=${dname##*/}
    [ -n "$dname" ] || continue
    mkdir -p "/run/daemon-store/${dname}"
    chmod 0755 "/run/daemon-store/${dname}"
    mount_with_log -o bind "/run/daemon-store/${dname}" "/run/daemon-store/${dname}"
    mount_with_log --make-shared "/run/daemon-store/${dname}"
    mkdir -p "/run/daemon-store-cache/${dname}"
    chmod 0755 "/run/daemon-store-cache/${dname}"
    mount_with_log -o bind "/run/daemon-store-cache/${dname}" "/run/daemon-store-cache/${dname}"
    mount_with_log --make-shared "/run/daemon-store-cache/${dname}"
done

mount_with_log -t tmpfs -o nosuid,nodev,noexec,mode=0755 media /media
mount_with_log --make-shared /media
systemd-tmpfiles --create --remove --boot --prefix /media || true

restorecon -r /home/chronos /home/root /home/user /sys/devices/system/cpu /var || true
for f in /home/.shadow/* /home/.shadow/.* /home/.shadow/*/*; do
    base=${f##*/}
    [ "$base" = "." ] || [ "$base" = ".." ] && continue
    [ ! -L "$f" ] && [ -f "$f" ] && restorecon "$f" || true
done

mkdir -p /var/log/asan
chmod 0750 /var/log/asan
mkdir -p /mnt/stateful_partition/dev_image
chmod 0755 /mnt/stateful_partition/dev_image
mount_with_log -o bind /mnt/stateful_partition/dev_image /usr/local
mount_with_log -o remount,suid,dev,exec /usr/local

if [ -d /mnt/stateful_partition/var_overlay/cache/dlc-images ]; then
    mount_with_log -o bind /mnt/stateful_partition/var_overlay/cache/dlc-images /var/cache/dlc-images
fi
if [ -d /mnt/stateful_partition/var_overlay/db/pkg ]; then
    mount_with_log -o bind /mnt/stateful_partition/var_overlay/db/pkg /var/db/pkg
fi
if [ -d /mnt/stateful_partition/var_overlay/lib/portage ]; then
    mount_with_log -o bind /mnt/stateful_partition/var_overlay/lib/portage /var/lib/portage
fi

mount_with_log -o remount,ro /sys/kernel/security
pkill -x haveged 2>/dev/null || true

exit 0
STARTUP
then
    TMP_OUT=""
    set_selinux_ctx "${ROOT}/sbin/chromeos_startup" "${ROOT}/sbin/init" "u:object_r:chromeos_startup_exec:s0"
else
    rm -f -- "$TMP_OUT"
    TMP_OUT=""
    mark_err 1
fi

mkdir -p "${ROOT}/etc/sysctl.d"
TMP_OUT=$(mktemp "${ROOT}/etc/sysctl.d/.99-brunch-hardening.conf.tmp.XXXXXX")
if cat > "$TMP_OUT" <<'SYSCTL' && chmod 0644 "$TMP_OUT" && mv -f "$TMP_OUT" "${ROOT}/etc/sysctl.d/99-brunch-hardening.conf"
# Brunch kernel hardening and power efficiency sysctls
kernel.nmi_watchdog = 0
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
kernel.perf_event_paranoid = 2
fs.suid_dumpable = 0
fs.protected_fifos = 1
fs.protected_regular = 2
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.tcp_rfc1337 = 1
SYSCTL
then
    TMP_OUT=""
    set_selinux_ctx "${ROOT}/etc/sysctl.d/99-brunch-hardening.conf" "${ROOT}/etc/sysctl.d/00-sysctl.conf" "u:object_r:cros_conf_file:s0"
else
    rm -f -- "$TMP_OUT"
    TMP_OUT=""
    mark_err 4
fi

exit "$ret"
