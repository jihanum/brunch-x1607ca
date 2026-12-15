#!/bin/sh
# Install an early boot job for Brunch's image-backed root device.
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 022

root=${TARGET_ROOT:-/roota}
case "$root" in
    /) exit 1 ;;
    /*) ;;
    *) exit 1 ;;
esac
init_dir=$root/etc/init
[ -d "$init_dir" ] && [ "$(readlink -f "$init_dir")" = "$init_dir" ] || exit 1
job=$init_dir/brunch-image-storage.conf
if [ -L "$job" ] || { [ -e "$job" ] && [ ! -f "$job" ]; }; then
    exit 1
fi

tmp=$(mktemp "$init_dir/.brunch-image-storage.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
cat > "$tmp" <<'UPSTART'
description "Publish the active Brunch image partition for rootdev"
start on starting startup
task

script
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C

    # Brunch uses the partition-scanning loop device sdz (7:4096).
    # Confirm that the running root is one of its ChromeOS root slots.
    root_dev=$(awk '$4 == "/" && $5 == "/" { print $3 }' /proc/self/mountinfo)
    case "$root_dev" in
        7:4099) partition=sdz3; device_id=7:1003 ;;
        7:4101) partition=sdz5; device_id=7:1005 ;;
        *) exit 0 ;;
    esac
    [ -f /sys/block/sdz/loop/backing_file ] || exit 0
    [ "$(readlink -f "/sys/dev/block/$root_dev")" = "/sys/devices/virtual/block/sdz/$partition" ] || exit 0
    [ -b "/dev/$partition" ] && [ ! -L "/dev/$partition" ] || exit 0
    [ "$(stat -c '%t:%T' "/dev/$partition")" = "$device_id" ] || exit 0

    # librootdev checks ACTIVE_ROOT before scanning sysfs. It requires
    # the relative device basename so it can also resolve the whole disk.
    active=/dev/ACTIVE_ROOT
    if [ -L "$active" ] && [ "$(readlink "$active")" = "$partition" ]; then
        exit 0
    fi
    # -T prevents writing into a directory. With no -f, ln preserves
    # any existing entry and safely handles a concurrent creator.
    if ! ln -sT -- "$partition" "$active"; then
        [ -L "$active" ] && [ "$(readlink "$active")" = "$partition" ] && exit 0
        printf '%s\n' 'Brunch: could not publish the active image partition' >&2
        exit 1
    fi
end script
UPSTART

chmod 0644 "$tmp"
setfattr -h -n security.selinux -v u:object_r:cros_conf_file:s0 -- "$tmp"
mv -fT -- "$tmp" "$job"
