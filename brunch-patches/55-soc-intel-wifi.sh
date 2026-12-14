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

[ "$LIVE" = 0 ] || exit 1
root=$ROOT
PATCH_STEP="detect Intel 7740"
found=0
for dev in "$SYSFS_ROOT"/bus/pci/devices/*; do
    [ -r "$dev/vendor" ] || continue
    vendor=$(cat "$dev/vendor") || exit 1
    [ "$vendor" = 0x8086 ] || continue
    device=$(cat "$dev/device") || exit 1
    [ "$device" = 0x7740 ] || continue
    class=$(cat "$dev/class") || exit 1
    [ "$class" = 0x028000 ] && found=1
done
[ "$found" = 1 ] || patch_skip "no matching Intel Wi-Fi adapter"
PATCH_STEP="check iwlwifi and broadcom_wl aliases"
release=$(uname -r) || exit 1
aliases="$root/lib/modules/$release/modules.alias"
[ -f "$aliases" ] && [ -r "$aliases" ] && [ ! -L "$aliases" ] || exit 1
if grep -Fxq 'alias pci:v*d*sv*sd*bc02sc80i* broadcom_wl' "$aliases"; then
    :
else
    [ "$?" = 1 ] || exit 1
    vendor_mod=${aliases%/*}/broadcom_wl.ko
    [ -f "$vendor_mod" ] && [ ! -L "$vendor_mod" ] || patch_skip "no conflicting Broadcom alias"
    command -v strings >/dev/null 2>&1 || { echo 'Missing initramfs strings' >&2; exit 1; }
    if strings "$vendor_mod" | grep -Fx 'alias=pci:v*d*sv*sd*bc02sc80i*' >/dev/null; then
        :
    else
        [ "$?" = 1 ] || exit 1
        patch_skip "no conflicting Broadcom alias"
    fi
fi
grep -Fxq 'alias pci:v00008086d00007740sv*sd*bc*sc*i* iwlwifi' "$aliases" || { echo "Missing iwlwifi alias for 7740" >&2; exit 1; }

PATCH_STEP="install 7740 alias"
dir="$root/etc/modprobe.d"
[ ! -L "$dir" ] || exit 1
mkdir -p "$dir"
file="$dir/99-brunch-intel-wifi.conf"
rule='alias pci:v00008086d00007740sv*sd*bc02sc80i* iwlwifi'
if [ -e "$file" ] || [ -L "$file" ]; then
    if [ -f "$file" ] && [ ! -L "$file" ] &&
       [ "$(wc -c < "$file")" -eq "$((${#rule} + 1))" ] && grep -Fxq "$rule" "$file"; then
        exit 0
    fi
    echo "Brunch Wi-Fi: refusing to replace $file" >&2
    exit 1
fi
tmp=$(mktemp "$dir/.brunch-intel-wifi.XXXXXX") || exit 1
trap 'patch_result "$?"; rm -f "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
printf '%s\n' "$rule" > "$tmp"
chmod 0644 "$tmp"
setfattr -n security.selinux -v u:object_r:cros_conf_file:s0 "$tmp"
ln -T "$tmp" "$file"
