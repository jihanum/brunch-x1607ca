#!/bin/sh
# Fixes system crash when looking up storage availability on ChromeOS UI.
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 022

IFS= read -r backing_file 2>/dev/null < /sys/block/sdz/loop/backing_file || backing_file=
case "$backing_file" in
    /mainroot/*.[iI][mM][gG]) ;;
    *) printf "%s\n" "Brunch: 48-core-image-storage.sh skipped: no .img backing file" >&2; exit 0 ;;
esac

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

    root_dev=$(awk '$4 == "/" && $5 == "/" { print $3 }' /proc/self/mountinfo)
    case "$root_dev" in
        7:4099) partition=sdz3; device_id=7:1003 ;;
        7:4101) partition=sdz5; device_id=7:1005 ;;
        *) exit 0 ;;
    esac
    IFS= read -r backing_file 2>/dev/null < /sys/block/sdz/loop/backing_file || exit 0
    case "$backing_file" in
        /mainroot/*.[iI][mM][gG]) ;;
        *) exit 0 ;;
    esac
    [ "$(readlink -f "/sys/dev/block/$root_dev")" = "/sys/devices/virtual/block/sdz/$partition" ] || exit 0
    [ -b "/dev/$partition" ] && [ ! -L "/dev/$partition" ] || exit 0
    [ "$(stat -c '%t:%T' "/dev/$partition")" = "$device_id" ] || exit 0

    active=/dev/ACTIVE_ROOT
    if [ -L "$active" ] && [ "$(readlink "$active")" = "$partition" ]; then
        exit 0
    fi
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
