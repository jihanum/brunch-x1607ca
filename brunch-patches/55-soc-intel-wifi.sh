#!/bin/sh
# The Brunch wl alias matches every PCI network controller of class 0280.
# Prefer the kernel's native driver for this Intel ID only when both
# known aliases are present. Leave other radios and future kernels alone.
set -eu
PATH=/sbin:/bin
export PATH
umask 022

root=${TARGET_ROOT:-/roota}
case "$root" in /*) ;; *) exit 1 ;; esac
[ -d "$root/etc" ] && [ ! -L "$root/etc" ] || exit 1
release=$(uname -r) || exit 1
aliases="$root/lib/modules/$release/modules.alias"
[ -f "$aliases" ] && [ ! -L "$aliases" ] || exit 0
# The kernel tarball's index may predate inclusion of the vendor module.
# Patch 76 can reindex the tree later, after this patch has already returned.
# Verify the module's own alias if the early index lacks that one entry.
if ! grep -Fxq 'alias pci:v*d*sv*sd*bc02sc80i* broadcom_wl' "$aliases"; then
    vendor_mod=${aliases%/*}/broadcom_wl.ko
    [ -f "$vendor_mod" ] && [ ! -L "$vendor_mod" ] || exit 0
    command -v strings >/dev/null 2>&1 || { echo 'Missing initramfs strings' >&2; exit 1; }
    LC_ALL=C strings "$vendor_mod" | grep -Fx 'alias=pci:v*d*sv*sd*bc02sc80i*' >/dev/null || exit 0
fi
grep -Fxq 'alias pci:v00008086d00007740sv*sd*bc*sc*i* iwlwifi' "$aliases" || exit 0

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
trap 'rm -f "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
printf '%s\n' "$rule" > "$tmp"
chmod 0644 "$tmp"
setfattr -n security.selinux -v u:object_r:cros_conf_file:s0 "$tmp"
ln -T "$tmp" "$file"
