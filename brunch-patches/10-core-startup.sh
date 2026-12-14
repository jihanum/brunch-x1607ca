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

ret=0
mark_err() { ret=$((ret | $1)); }

mkdir -p "${ROOT}/sbin"
TMP_OUT=""
cleanup() { [ -n "${TMP_OUT:-}" ] && rm -f -- "$TMP_OUT" || true; }
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

if ! TMP_OUT=$(mktemp "${ROOT}/sbin/.chromeos_startup.tmp.XXXXXX"); then
    TMP_OUT=""
    mark_err 1
else
    if cat > "$TMP_OUT" <<'STARTUP' && chmod 0755 "$TMP_OUT"
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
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
    awk -F: -v grp="$1" '$1 == grp && $3 ~ /^[0-9]+$/ { print $3; found = 1; exit } END { if (!found) print 0 }' /etc/group 2>/dev/null || printf '0\n'
}

if [ -d /root ] && [ ! -L /root ] && [ -w /root ] &&
    [ ! -L /root/brunch_startup_log ] &&
    { [ ! -e /root/brunch_startup_log ] || [ -f /root/brunch_startup_log ]; }; then
    [ "$(stat -c %a /root)" = 700 ] || chmod 0700 /root || true
    if [ -f /root/brunch_startup_log ]; then
        log_sz=$(wc -c < /root/brunch_startup_log 2>/dev/null | tr -dc '0-9' || printf '0')
        if [ "${log_sz:-0}" -gt 1048576 ]; then
            mv -fT -- /root/brunch_startup_log /root/brunch_startup_log.old 2>/dev/null || true
        fi
    fi
    old_umask=$(umask)
    umask 077
    if ( : >> /root/brunch_startup_log ) 2>/dev/null; then
        [ "$(stat -c %a /root/brunch_startup_log)" = 600 ] || chmod 0600 /root/brunch_startup_log || true
        exec >> /root/brunch_startup_log 2>&1
    fi
    umask "$old_umask"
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
if [ -z "$data_partition" ]; then
    root_src=$(rootdev -s 2>/dev/null || df -P / | awk 'NR == 2 { print $1 }')
    if [ -n "$root_src" ] && [ "$root_src" != "/dev/root" ]; then
        cand_p="$(printf '%s' "$root_src" | sed 's/[0-9][0-9]*$//')1"
        [ -b "$cand_p" ] && data_partition="$cand_p"
    fi
fi
if [ -z "$data_partition" ] && command -v blkid >/dev/null 2>&1; then
    cand_state=$(blkid -L H-STATE 2>/dev/null || true)
    [ -n "$cand_state" ] && [ -b "$cand_state" ] && data_partition="$cand_state"
fi
if [ -z "$data_partition" ] || [ ! -b "$data_partition" ]; then
    printf 'data partition %s was not found.\n' "${data_partition:-unknown}"
    reboot -f
fi

if ! LC_ALL=C dumpe2fs -h "$data_partition" 2>/dev/null | awk '
    /^Filesystem features:/ { for (i=3;i<=NF;i++) f[$i]=1 }
    /^Reserved blocks gid:/ && $4==20119 { group=1 }
    /^(User|Group|Project) quota inode:/ {q++}
    END {exit !(group && q==3 && f["quota"] && f["encrypt"] && f["project"] && f["verity"])}'; then
    tune2fs -g 20119 -O encrypt,project,quota,verity -Q usrquota,grpquota,prjquota "$data_partition" ||
        echo 'Brunch: could not configure stateful features' >&2
fi
mount_or_fail -o nosuid,nodev,noexec,noatime,commit=600,discard "$data_partition" /mnt/stateful_partition

if [ -f /mnt/stateful_partition/factory_install_reset ] && [ ! -L /mnt/stateful_partition/factory_install_reset ]; then
    printf 'the factory_install_reset file triggered a powerwash.\n'
    find /mnt/stateful_partition -mindepth 1 -maxdepth 1 ! -name 'lost+found' -exec rm -rf -- {} +
fi

systemd-tmpfiles --create --remove --boot --prefix /mnt/stateful_partition || true
mount_or_fail -o bind /mnt/stateful_partition/home /home
mount_with_log -o remount,nosuid,nodev,noexec,nosymfollow /home

tpm_job=
if [ -f /etc/init/tpm2-simulator.conf ]; then
    initctl start tpm2-simulator &
    tpm_job=$!
fi

for enc_d in /mnt/stateful_partition/encrypted /mnt/stateful_partition/encrypted/chronos /mnt/stateful_partition/encrypted/var; do
    [ ! -L "$enc_d" ] || rm -f -- "$enc_d"
done
mkdir -p /mnt/stateful_partition/encrypted/chronos /mnt/stateful_partition/encrypted/var
chmod 0755 /mnt/stateful_partition/encrypted/chronos /mnt/stateful_partition/encrypted/var
mount_or_fail -o bind /mnt/stateful_partition/encrypted /mnt/stateful_partition/encrypted
mount_or_fail -o bind /mnt/stateful_partition/encrypted/chronos /home/chronos
mount_or_fail -o bind /mnt/stateful_partition/encrypted/var /var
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

mkdir -p /var/log/asan
chmod 0750 /var/log/asan
marks=/mnt/stateful_partition/.brunch-init
[ -e "$marks" ] || mkdir -m 0700 "$marks"
if [ -L "$marks" ] || [ "$(stat -c '%u:%g:%a' "$marks")" != 0:0:700 ]; then marks=; fi
restorecon -r /sys/devices/system/cpu || echo 'Brunch: CPU labeling failed' >&2
restorecon /home/chronos /home/root /home/user /var || echo 'Brunch: root labeling failed' >&2
label_key=$(
    sha256sum /etc/lsb-release /sbin/chromeos_startup /sys/fs/selinux/policy &&
    stat -c '%d:%i' /home/chronos /home/root /home/user /var
) || label_key=
if [ -z "$marks" ] || [ -z "$label_key" ] || [ ! -f "$marks/labels" ] ||
    [ -L "$marks/labels" ] || [ "$(cat "$marks/labels")" != "$label_key" ]; then
    if restorecon -r /home/chronos /home/root /home/user /var; then
        if [ -n "$marks" ] && [ -n "$label_key" ]; then
            tmp=$(mktemp "$marks/.labels.XXXXXXXX") &&
                printf '%s\n' "$label_key" > "$tmp" && mv -fT "$tmp" "$marks/labels"
        fi
    else
        echo 'Brunch: stateful labeling incomplete, retrying next boot' >&2
    fi
fi
for f in /home/.shadow/* /home/.shadow/.* /home/.shadow/*/*; do
    base=${f##*/}
    [ "$base" = "." ] || [ "$base" = ".." ] && continue
    [ ! -L "$f" ] && [ -f "$f" ] && restorecon "$f" || true
done

mount_dev_image() {
    dev=/mnt/stateful_partition/dev_image
    [ ! -L "$dev" ] && [ ! -L /usr/local ] || return 1
    [ -d "$dev" ] || mkdir -m 0755 "$dev" || return 1
    if [ "$(stat -c '%u:%g:%a' "$dev")" != 0:0:755 ]; then
        chown -h 0:0 "$dev" && chmod 0755 "$dev" || return 1
    fi
    access=noexec
    if grep -Eq '(^|[[:space:]])cros_debug([[:space:]]|$)' /proc/cmdline; then
        access=exec
        for sub in bin sbin lib lib64; do
            [ ! -L "$dev/$sub" ] || { access=noexec; break; }
            [ -e "$dev/$sub" ] || continue
            case "$(stat -c '%u:%g:%a' "$dev/$sub")" in 0:0:755|0:0:750|0:0:700) ;; *) access=noexec ;; esac
        done
    fi
    mount --bind "$dev" /usr/local || return 1
    mount -o "bind,remount,nosuid,nodev,$access" /usr/local || {
        umount /usr/local || echo 'Brunch: failed to undo incomplete developer mount' >&2
        return 1
    }
}
mount_dev_image || echo 'Brunch: dev_image unavailable, check permissions' >&2

if [ -d /mnt/stateful_partition/var_overlay/cache/dlc-images ] && [ ! -L /mnt/stateful_partition/var_overlay/cache/dlc-images ]; then
    mount_with_log -o bind /mnt/stateful_partition/var_overlay/cache/dlc-images /var/cache/dlc-images
fi
if [ -d /mnt/stateful_partition/var_overlay/db/pkg ] && [ ! -L /mnt/stateful_partition/var_overlay/db/pkg ]; then
    mount_with_log -o bind /mnt/stateful_partition/var_overlay/db/pkg /var/db/pkg
fi
if [ -d /mnt/stateful_partition/var_overlay/lib/portage ] && [ ! -L /mnt/stateful_partition/var_overlay/lib/portage ]; then
    mount_with_log -o bind /mnt/stateful_partition/var_overlay/lib/portage /var/lib/portage
fi
systemd-tmpfiles --create --prefix /var/lib/ml_core --prefix /var/cache/dlc-images ||
    echo "Brunch: stateful tmpfiles repair failed" >&2
restorecon /var/lib/ml_core /var/lib/ml_core/opencl_cache /var/lib/ml_core/stable_delegate_cache /var/cache/dlc-images ||
    echo "Brunch: cache contexts need attention" >&2
install_preload() (
    set -eu
    seed=$1
    id=${seed##*/}
    case "$id" in ''|.*|-*|*[!a-zA-Z0-9_-]*) exit 1 ;; esac
    dir=/var/cache/dlc-images/$id/package
    dst=$dir/dlc.img
    digest=$(cat "$seed/sha256")
    [ "${#digest}" -eq 64 ] || exit 1
    stamp=$marks/dlc-$id
    if [ -n "$marks" ] && [ -f "$dst" ] && [ ! -L "$dst" ] && [ "$(readlink -f "$dst")" = "$dst" ] &&
        [ -f "$stamp" ] && [ ! -L "$stamp" ] &&
        [ "$(cat "$stamp")" = "$digest $(stat -c '%d:%i:%s:%y:%z' "$dst")" ]; then exit 0; fi
    minijail0 -n -u dlcservice -g dlcservice -- /bin/dash -eu -c '
        export PATH=/usr/sbin:/usr/bin:/sbin:/bin
        dir=$1
        [ "$(realpath -m "$dir")" = "$dir" ] || exit 1
        mkdir -p -m 0755 "$dir"
        cd -P "$dir"
        [ "$(pwd -P)" = "$dir" ] && [ ! -L dlc.img ] || exit 1
        if [ -s dlc.img ] && [ "$(sha256sum < dlc.img)" = "$3  -" ]; then exit 0; fi
        temp=$(mktemp .preload.XXXXXXXX)
        trap "rm -f -- $temp" EXIT
        cat "$2" > "$temp"
        [ "$(sha256sum < "$temp")" = "$3  -" ] || exit 1
        chmod 0644 "$temp"
        mv -fT "$temp" dlc.img
    ' preload "$dir" "$seed/dlc.img" "$digest"
    [ "$(readlink -f "$dst")" = "$dst" ] || exit 1
    restorecon "$dir/.." "$dir" "$dst"
    if [ -n "$marks" ]; then
        tmp=$(mktemp "$marks/.dlc.XXXXXXXX")
        printf '%s %s\n' "$digest" "$(stat -c '%d:%i:%s:%y:%z' "$dst")" > "$tmp"
        mv -fT "$tmp" "$stamp"
    fi
)
for seed in /usr/share/brunch/preload/*; do
    [ -d "$seed" ] || continue
    install_preload "$seed"
    if [ "$?" -ne 0 ]; then
        echo "Brunch: preload failed for $seed, retrying next boot" >&2
    fi
done
if [ -n "$tpm_job" ]; then
    wait "$tpm_job" || echo 'Brunch: TPM simulator not ready' >&2
fi

mount_with_log -o remount,ro /sys/kernel/security
pkill -x haveged 2>/dev/null || true

exit 0
STARTUP
    then
        set_selinux_ctx "$TMP_OUT" "" "u:object_r:chromeos_startup_script_exec:s0"
        if mv -f -- "$TMP_OUT" "${ROOT}/sbin/chromeos_startup"; then
            TMP_OUT=""
        else
            rm -f -- "$TMP_OUT"
            TMP_OUT=""
            mark_err 1
        fi
    else
        rm -f -- "$TMP_OUT"
        TMP_OUT=""
        mark_err 1
    fi
fi

mkdir -p "${ROOT}/etc/sysctl.d"
if ! TMP_OUT=$(mktemp "${ROOT}/etc/sysctl.d/.99-brunch-hardening.conf.tmp.XXXXXX"); then
    TMP_OUT=""
    mark_err 4
else
    if cat > "$TMP_OUT" <<'SYSCTL' && chmod 0644 "$TMP_OUT"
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
        set_selinux_ctx "$TMP_OUT" "" "u:object_r:cros_conf_file:s0"
        if mv -f -- "$TMP_OUT" "${ROOT}/etc/sysctl.d/99-brunch-hardening.conf"; then
            TMP_OUT=""
        else
            rm -f -- "$TMP_OUT"
            TMP_OUT=""
            mark_err 4
        fi
    else
        rm -f -- "$TMP_OUT"
        TMP_OUT=""
        mark_err 4
    fi
fi

install_shutdown_hook() {
    shutdown_bin="$ROOT/sbin/chromeos_shutdown"
    [ -f "$shutdown_bin" ] && [ ! -L "$shutdown_bin" ] || return 1
    grep -q '^# Brunch teardown v2$' "$shutdown_bin" && return 0
    [ "$(grep -c '^umount_mountpoint "/var/run"$' "$shutdown_bin")" = 1 ] &&
        [ "$(grep -c '^rc="[$]?"$' "$shutdown_bin")" -ge 1 ] &&
        grep -q '^umount_mountpoint()' "$shutdown_bin" &&
        grep -q '^exit "[$](( rc | [$]? ))"$' "$shutdown_bin" &&
        grep -q '^# Ensure that we always claim success\.' "$shutdown_bin" || return 1
    TMP_OUT=$(mktemp "$ROOT/sbin/.shutdown.XXXXXX") || return 1
    sed '/^umount_mountpoint "\/var\/run"$/,$d' "$shutdown_bin" > "$TMP_OUT" || return 1
    cat >> "$TMP_OUT" <<'BRUNCH_UMOUNT' || return 1
# Brunch teardown v2
rc=0
brunch_unmount() {
  umount_mountpoint "$1" || {
    rc=$((rc | $?))
    echo "brunch: cannot unmount $1" >&2
  }
}
brunch_children=$(awk '
  $5 ~ /^\/(var\/|home\/chronos\/|usr\/local\/|mnt\/stateful_partition\/encrypted\/)/ {
    path=$5; n=gsub(/\//,"/",path); print n, $5
  }' /proc/self/mountinfo | sort -rn)
while read -r depth path; do
  [ -n "$path" ] || continue
  case "$path" in *\\012*|*\\011*) echo "Skipped ambiguous mount $path" >&2; rc=1; continue ;; esac
  path=$(printf '%b' "$(printf '%s' "$path" | sed 's/\\\([0-7][0-7][0-7]\)/\\0\1/g')")
  brunch_unmount "$path"
done <<BRUNCH_CHILDREN
$brunch_children
BRUNCH_CHILDREN
brunch_unmount /usr/local
if [ ! -e /dev/mapper/encstateful ] && awk '
    $5 == "/mnt/stateful_partition" && $4 == "/" { state=$3; a++ }
    $5 == "/mnt/stateful_partition/encrypted" && $4 == "/encrypted" { enc=$3; b++ }
    $5 == "/var" && $4 == "/encrypted/var" { var=$3; c++ }
    $5 == "/home/chronos" && $4 == "/encrypted/chronos" { home=$3; d++ }
    END { exit !(a==1 && b==1 && c==1 && d==1 && state==enc && state==var && state==home) }
' /proc/self/mountinfo; then
  brunch_unmount /var
  brunch_unmount /home/chronos
  brunch_unmount /mnt/stateful_partition/encrypted
else
  umount_var_and_home_chronos || rc=$((rc | $?))
fi
BRUNCH_UMOUNT
    sed -n '/^# Check if \/home is mounted/,$p' "$shutdown_bin" |
        sed '/^) >\/run\/mount_encrypted\/umount-encrypted.log/a\
teardown_status=$?
             s/^if \[ "\$?" -ne 0 \]; then$/if [ "$teardown_status" -ne 0 ]; then/
             /^# Ensure that we always claim success\./,$d' >> "$TMP_OUT" || return 1
    grep -q '^teardown_status=' "$TMP_OUT" && grep -q '^umount_mountpoint "/home"' "$TMP_OUT" || return 1
    printf '%s\n' 'exit "$teardown_status"' >> "$TMP_OUT" || return 1
    sh -n "$TMP_OUT" && chmod 0755 "$TMP_OUT" || return 1
    set_selinux_ctx "$TMP_OUT" "" "u:object_r:cros_unconfined_exec:s0" || return 1
    mv -f "$TMP_OUT" "$shutdown_bin" || return 1
    TMP_OUT=""
}
install_shutdown_hook || { echo 'Brunch shutdown hook not installed' >&2; mark_err 8; }

exit "$ret"
