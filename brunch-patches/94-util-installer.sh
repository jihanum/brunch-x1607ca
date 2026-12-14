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
TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"

mkdir -p "${ROOT}/usr/sbin"
TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.chromeos-install.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'INSTALL' && chmod 0755 "$TMP_FILE"
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
    printf '\n'
    printf 'Brunch installer: install ChromeOS on device or create disk image from the running environment.\n'
    printf 'Usage: chromeos-install [--overwrite] [-s X] -dst destination\n'
    printf -- '-dst (destination), --destination (destination)\tDevice (e.g. /dev/sda) or Disk image file (e.g. chromeos.img)\n'
    printf -- '-s (disk image size), --size (disk image size)\tDisk image output only: final image size in GB (default=14)\n'
    printf -- '-h, --help\t\t\t\t\tDisplay this menu\n'
}

wait_parts() (
    attempts=0
    while [ "$attempts" -lt 10 ]; do
        n=1
        while [ "$n" -le 12 ] && [ -b "$1$n" ]; do n=$((n + 1)); done
        [ "$n" -le 12 ] || exit 0
        attempts=$((attempts + 1))
        sleep 1 || exit 1
    done
    echo "Partition nodes not ready" >&2
    exit 1
)

stream_part() {
    src="$1"
    dst="$2"
    [ -b "$src" ] && [ -b "$dst" ] || return 1
    bytes=$(blockdev --getsize64 "$src") || return 1
    capacity=$(blockdev --getsize64 "$dst") || return 1
    [ "$bytes" -gt 0 ] && [ "$bytes" -le "$capacity" ] || return 1
    dd if="$src" of="$dst" bs=1048576 conv=fsync || return 1
}

overwrite=0
image_size=14
destination=""
device=0

while [ $# -gt 0 ]; do
    case "$1" in
        --overwrite) overwrite=1 ;;
        -dst|--destination)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            dest_parent=$(dirname -- "$1")
            dest_base=$(basename -- "$1")
            if [ ! -d "$dest_parent" ]; then
                printf 'Destination directory does not exist: %s\n' "$dest_parent" >&2
                exit 1
            fi
            dest_abs_dir=$(CDPATH= cd -- "$dest_parent" && pwd -P)
            destination="${dest_abs_dir%/}/${dest_base}"
            case "$destination" in
                /dev/*) device=1 ;;
            esac
            [ -b "$destination" ] && device=1
            ;;
        -s|--size)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            case "$1" in
                ''|*[!0-9]*)
                    printf 'Provided disk image size is not numeric: %s\n' "$1" >&2
                    exit 1
                    ;;
                *)
                    if [ "$1" -lt 14 ]; then
                        printf 'Disk image size cannot be lower than 14 GB\n' >&2
                        exit 1
                    fi
                    ;;
            esac
            image_size="$1"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf '%s argument is not valid\n' "$1" >&2
            usage >&2
            exit 1
            ;;
    esac
    shift
done

if [ -z "$destination" ]; then
    printf 'At least the output parameter should be provided.\n' >&2
    usage >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    printf 'Please run this script with sudo\n' >&2
    exit 1
fi

blocksize() {
    path="$1"
    if [ -b "$path" ]; then
        dev="${path##*/}"
        sys="/sys/block/${dev}/queue/logical_block_size"
        if [ -r "$sys" ]; then
            IFS= read -r _bsz < "$sys" 2>/dev/null || _bsz="512"
            printf '%s\n' "${_bsz:-512}"
        else
            printf '512\n'
        fi
    else
        printf '512\n'
    fi
}

numsectors() {
    path="$1"
    if [ -b "$path" ]; then
        dev="${path##*/}"
        block_size=$(blocksize "$path")
        IFS= read -r sectors < "/sys/block/${dev}/size"
    else
        bytes=$(stat -c%s "$path")
        rem=$(( bytes % 512 ))
        block_size=512
        sectors=$(( bytes / 512 ))
        if [ "$rem" -ne 0 ]; then
            sectors=$(( sectors + 1 ))
        fi
    fi
    printf '%s\n' $(( sectors * 512 / block_size ))
}

ceil_div() {
    val="$1"
    bs="$2"
    blocks=$(( val / bs ))
    if [ $(( val % bs )) -gt 0 ]; then
        blocks=$(( blocks + 1 ))
    fi
    printf '%s\n' "$blocks"
}

align_4096() {
    val="$1"
    if [ $(( val % 4096 )) -gt 0 ]; then
        val=$(( val + 4096 - (val % 4096) ))
    fi
    printf '%s\n' "$val"
}

write_base_table() {
    target="$1"
    block_size=$(blocksize "$target")
    numsecs=$(numsectors "$target")
    curr=32768
    root_bytes=4294967296
    for ridx in 3 5; do
        if [ -b "${partsource}${ridx}" ]; then
            r_b=$(blockdev --getsize64 "${partsource}${ridx}" 2>/dev/null || printf '0')
            case "$r_b" in
                ''|*[!0-9]*) ;;
                *) [ "$r_b" -gt "$root_bytes" ] && root_bytes="$r_b" ;;
            esac
        fi
    done

    [ -b "${partsource}7" ] && [ "$(cgpt show -i 7 -l "$source")" = ROOT-C ] || exit 1
    rootc_bytes=$(blockdev --getsize64 "${partsource}7") || exit 1
    case "$rootc_bytes" in ''|*[!0-9]*) exit 1 ;; esac
    [ "$rootc_bytes" -gt 0 ] && [ "$rootc_bytes" -le "$((numsecs*block_size))" ] || exit 1
    check_curr=$curr
    for _sz in 8388608 1; do
        _b=$(ceil_div "$_sz" "$block_size")
        check_curr=$(( check_curr + _b * block_size ))
    done
    check_curr=$(align_4096 "$check_curr")
    for _sz in "$rootc_bytes" 1 1 2062336 67108864 67108864; do
        _b=$(ceil_div "$_sz" "$block_size")
        check_curr=$(( check_curr + _b * block_size ))
    done
    check_curr=$(align_4096 "$check_curr")
    for _sz in 16777216 67108864; do
        _b=$(ceil_div "$_sz" "$block_size")
        check_curr=$(( check_curr + _b * block_size ))
    done
    check_curr=$(align_4096 "$check_curr")
    _rb=$(ceil_div "$root_bytes" "$block_size")
    check_curr=$(align_4096 $(( check_curr + _rb * block_size )))
    check_curr=$(align_4096 $(( check_curr + _rb * block_size )))
    state_blocks=$(( numsecs - (check_curr + 24576) / block_size ))
    if [ "$state_blocks" -le 0 ]; then
        printf 'Target %s is too small for ChromeOS + Brunch partitions.\n' "$target" >&2
        exit 1
    fi

    cgpt create -p 0 "$target"

    blocks=$(ceil_div 8388608 "$block_size")
    cgpt add -i 11 -b $(( curr / block_size )) -s "$blocks" -t firmware -l "RWFW" "$target"
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 1 "$block_size")
    cgpt add -i 6 -b $(( curr / block_size )) -s "$blocks" -t kernel -l "KERN-C" "$target"
    curr=$(align_4096 $(( curr + blocks * block_size )))

    blocks=$(ceil_div "$rootc_bytes" "$block_size")
    cgpt add -i 7 -b $(( curr / block_size )) -s "$blocks" -t rootfs -l "ROOT-C" "$target" || exit 1
    [ "$(cgpt show -i 7 -s "$target")" = "$blocks" ] &&
        [ "$(cgpt show -i 7 -l "$target")" = ROOT-C ] || exit 1
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 1 "$block_size")
    cgpt add -i 9 -b $(( curr / block_size )) -s "$blocks" -t reserved -l "reserved" "$target"
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 1 "$block_size")
    cgpt add -i 10 -b $(( curr / block_size )) -s "$blocks" -t reserved -l "reserved" "$target"
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 2062336 "$block_size")
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 67108864 "$block_size")
    cgpt add -i 2 -b $(( curr / block_size )) -s "$blocks" -t kernel -l "KERN-A" "$target"
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 67108864 "$block_size")
    cgpt add -i 4 -b $(( curr / block_size )) -s "$blocks" -t kernel -l "KERN-B" "$target"
    curr=$(align_4096 $(( curr + blocks * block_size )))

    blocks=$(ceil_div 16777216 "$block_size")
    cgpt add -i 8 -b $(( curr / block_size )) -s "$blocks" -t data -l "OEM" "$target"
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 67108864 "$block_size")
    cgpt add -i 12 -b $(( curr / block_size )) -s "$blocks" -t efi -l "EFI-SYSTEM" "$target" || return 1
    [ "$(cgpt show -i 12 -b "$target")" = "$((curr / block_size))" ] &&
        [ "$(cgpt show -i 12 -s "$target")" = "$blocks" ] &&
        [ "$(cgpt show -i 12 -l "$target")" = EFI-SYSTEM ] || return 1
    curr=$(align_4096 $(( curr + blocks * block_size )))

    blocks=$(ceil_div "$root_bytes" "$block_size")
    cgpt add -i 5 -b $(( curr / block_size )) -s "$blocks" -t rootfs -l "ROOT-B" "$target"
    curr=$(align_4096 $(( curr + blocks * block_size )))

    blocks=$(ceil_div "$root_bytes" "$block_size")
    cgpt add -i 3 -b $(( curr / block_size )) -s "$blocks" -t rootfs -l "ROOT-A" "$target"
    curr=$(align_4096 $(( curr + blocks * block_size )))

    blocks=$(( numsecs - (curr + 24576) / block_size ))
    cgpt add -i 1 -b $(( curr / block_size )) -s "$blocks" -t data -l "STATE" "$target"
    cgpt add -i 2 -S 0 -T 15 -P 15 "$target"
    cgpt add -i 4 -S 0 -T 15 -P 0 "$target"
    cgpt add -i 6 -S 0 -T 15 -P 0 "$target"
    cgpt boot -p -i 12 "$target"
    cgpt add -i 12 -B 0 "$target"
    cgpt show "$target"
}

disk_node() (
    pair=$(stat -c '%t:%T' -- "$1") || exit 1
    case "$pair" in *[!0-9a-fA-F:]*|:*|*:|*:*:*) exit 1 ;; esac
    id=$(printf '%d:%d' "0x${pair%:*}" "0x${pair#*:}") || exit 1
    node=$(readlink -f "/sys/dev/block/$id") || exit 1
    [ -d "$node" ] && [ "$(cat "$node/dev")" = "$id" ] || exit 1
    printf '%s\n' "$node"
)

independent_disk() (
    src_node=$(disk_node "$1") || exit 1
    dst_node=$(disk_node "$2") || exit 1
    [ "$dst_node" = "$(readlink -f "/sys/block/${2##*/}")" ] || exit 1
    if [ -d "$src_node/loop" ]; then
        backing=$(losetup -n -O BACK-MAJ:MIN "$1") || exit 1
        backing=$(printf '%s\n' "$backing" | awk 'NF != 1 || $1 !~ /^[0-9]+:[0-9]+$/ {exit 1} {print $1} END {if (NR != 1) exit 1}') || exit 1
        src_node=$(readlink -f "/sys/dev/block/$backing") || exit 1
        [ "$(cat "$src_node/dev")" = "$backing" ] || exit 1
    fi
    if [ -f "$src_node/partition" ]; then src_node=${src_node%/*}; fi
    for node in "$src_node" "$dst_node"; do
        [ -r "$node/dev" ] && [ ! -d "$node/loop" ] && [ ! -f "$node/partition" ] || exit 1
        deps=$(ls -A "$node/slaves") || exit 1
        [ -z "$deps" ] || exit 1
    done
    [ "$src_node" != "$dst_node" ] || exit 1
)

loopdevice=""
CREATED_IMG=""
TMP_GRUB=""
GRUB_BACKUP=""
GRUB_ID=""
cleanup_loop() {
    if [ -n "$GRUB_ID" ] && [ -f "$CREATED_IMG" ] && [ ! -e "$TMP_GRUB" ]; then
        rm -f -- "$CREATED_IMG" || exit 1
        CREATED_IMG=""
        if [ -L "$sidecar" ] || [ "$(stat -c '%d:%i:%s:%y' -- "$sidecar")" != "$GRUB_ID" ]; then
            echo "Unexpected GRUB text change. Retained backup: $GRUB_BACKUP" >&2
            exit 1
        fi
        if [ -n "$GRUB_BACKUP" ]; then
            mv -fT -- "$GRUB_BACKUP" "$sidecar" || { echo "Recover GRUB text from $GRUB_BACKUP" >&2; exit 1; }
            GRUB_BACKUP=""
        else
            rm -f -- "$sidecar" || exit 1
        fi
    fi
    if [ -n "$GRUB_BACKUP" ]; then rm -f -- "$GRUB_BACKUP" || exit 1; fi
    if [ -n "${TMP_GRUB:-}" ]; then
        rm -f -- "$TMP_GRUB" 2>/dev/null || true
    fi
    if [ -n "${loopdevice:-}" ]; then
        losetup -d "$loopdevice" 2>/dev/null || true
    fi
    if [ -n "${CREATED_IMG:-}" ]; then
        rm -f -- "$CREATED_IMG" 2>/dev/null || true
    fi
}
trap 'cleanup_loop' EXIT
trap 'exit 129' HUP
trap 'trap - EXIT INT TERM; cleanup_loop; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup_loop; exit 143' TERM

source=$(rootdev -d)
case "$source" in
    *[0-9]) partsource="${source}p" ;;
    *) partsource="$source" ;;
esac

if [ "$destination" = "$source" ]; then
    printf 'Refusing to overwrite currently booted source disk %s\n' "$source" >&2
    exit 1
fi

cd /

if [ "$device" -eq 1 ]; then
    dest_short="${destination#/dev/}"
    if [ -L "$destination" ] || [ ! -b "$destination" ] || [ ! -d "/sys/block/${dest_short}" ]; then
        printf '%s is not a valid disk name\n' "$destination" >&2
        exit 1
    fi
    independent_disk "$source" "$destination" || {
        echo 'Destination overlaps the boot disk or its independence cannot be verified.' >&2
        exit 1
    }
    if [ "$(blockdev --getsz "$destination")" -lt 29360128 ]; then
        printf 'Not enough space on device %s\n' "$destination" >&2
        exit 1
    fi
    printf 'All data on device %s will be lost, are you sure ? (type yes to continue) ' "$destination"
    IFS= read -r confirm || confirm=""
    if [ "$confirm" != "yes" ]; then
        printf 'Invalid answer %s, exiting\n' "$confirm"
        exit 0
    fi
    for sys_p in "/sys/block/${dest_short}/${dest_short}"*; do
        [ -d "$sys_p" ] || continue
        mpart="/dev/${sys_p##*/}"
        [ -b "$mpart" ] || continue
        while awk -v d="$mpart" '$1 == d { f=1; exit } END { exit !f }' /proc/mounts 2>/dev/null; do
            if ! umount "$mpart" 2>/dev/null; then
                printf 'Partition %s is busy and cannot be unmounted\n' "$mpart" >&2
                exit 1
            fi
        done
    done
    independent_disk "$source" "$destination" || exit 1
    write_base_table "$destination"
    if [ -f "/sys/block/${dest_short}/device/rescan" ]; then
        printf '1\n' > "/sys/block/${dest_short}/device/rescan"
    fi
    partx -u "$destination" || exit 1
    case "$destination" in
        *[0-9]) partdest="${destination}p" ;;
        *) partdest="$destination" ;;
    esac
    wait_parts "$partdest" || exit 1
    i=1
    while [ "$i" -le 12 ]; do
        printf 'Writing partition %s\n' "$i"
        if [ "$i" -eq 1 ]; then
            mkfs.ext4 -F -b 4096 -L "H-STATE" "${partdest}1"
        else
            stream_part "${partsource}${i}" "${partdest}${i}"
        fi
        i=$((i + 1))
    done
    sync
    blockdev --flushbufs "$destination" || exit 1
    printf 'ChromeOS installed.\n'
else
    if [ -L "$destination" ] || [ -d "$destination" ]; then
        printf 'Refusing symlink or directory destination: %s\n' "$destination" >&2
        exit 1
    fi
    dest_dir=$(dirname -- "$destination")
    avail_kb=$(df -Pk -- "$dest_dir" | awk 'NR == 2 { print $(NF - 2) }')
    case "$avail_kb" in ''|*[!0-9]*) avail_kb=0 ;; esac
    prior=""
    if [ -e "$destination" ]; then
        [ "$overwrite" = 1 ] && [ -f "$destination" ] && [ ! -L "$destination" ] || {
            echo "Existing image requires --overwrite and a regular file" >&2; exit 1;
        }
        users=$(losetup -j "$destination") || exit 1
        [ -z "$users" ] || { echo "Image is in use" >&2; exit 1; }
        prior=$(stat -c '%d:%i:%s:%y:%z' -- "$destination") || exit 1
    fi
    [ "$avail_kb" -ge "$((image_size * 1048576))" ] || {
        echo "Insufficient free space for a staged image" >&2; exit 1;
    }
    sidecar="${destination}.grub.txt"
    prior_grub=""
    if [ -e "$sidecar" ] || [ -L "$sidecar" ]; then
        [ "$overwrite" = 1 ] && [ -f "${destination}.grub.txt" ] &&
            [ ! -L "$sidecar" ] || exit 1
        prior_grub=$(stat -c '%d:%i:%s:%y:%z' -- "$sidecar") || exit 1
    fi
    CREATED_IMG=$(mktemp "$dest_dir/.brunch-image.XXXXXXXX") || exit 1
    dd if=/dev/zero of="$CREATED_IMG" bs=1048576 seek=$((image_size * 1024)) count=0 || exit 1
    write_base_table "$CREATED_IMG"
    loopdevice=$(losetup --show -fP "$CREATED_IMG") || exit 1
    partx -u "$loopdevice" || exit 1
    wait_parts "${loopdevice}p" || exit 1
    i=1
    while [ "$i" -le 12 ]; do
        printf 'Writing partition %s\n' "$i"
        if [ "$i" -eq 1 ]; then
            mkfs.ext4 -F -b 4096 -L "H-STATE" "${loopdevice}p1"
        else
            stream_part "${partsource}${i}" "${loopdevice}p${i}"
        fi
        i=$((i + 1))
    done
    sync
    losetup -d "$loopdevice"
    loopdevice=""

    mnt_src=$(df -P -- "$CREATED_IMG" | awk 'NR == 2 { print $1 }')
    img_uuid=$(blkid -s PARTUUID -o value "$mnt_src" 2>/dev/null || true)
    mnt_target=$(findmnt -n -o TARGET -T "$CREATED_IMG")
    mnt_fstype=$(findmnt -n -o FSTYPE -T "$CREATED_IMG")
    mnt_raw_src=$(findmnt -n -o SOURCE -T "$CREATED_IMG")
    btrfs_sub=""
    if [ "$mnt_fstype" = "btrfs" ] && [ ! -b "$mnt_raw_src" ]; then
        btrfs_sub=$(printf '%s' "$mnt_raw_src" | awk -F'[][]' '{ print $2 }')
    fi
    if [ "$mnt_target" = "/" ]; then
        rel_path="$destination"
    else
        rel_path=$(P="$destination" T="$mnt_target" awk 'BEGIN {
            p = ENVIRON["P"]; t = ENVIRON["T"]
            if (index(p, t) == 1) print substr(p, length(t) + 1)
            else print p
        }')
    fi
    img_path="${btrfs_sub}${rel_path}"
    case "$img_path" in
        *[\"\$\`\\]*|*'
'*)
            printf 'Unsafe characters in GRUB img_path: %s\n' "$img_path" >&2
            exit 1
            ;;
    esac

    [ ! -L "${destination}.grub.txt" ] || { printf 'Refusing symlink %s.grub.txt\n' "$destination" >&2; exit 1; }
    grub_dir=$(dirname -- "${destination}.grub.txt")
    grub_base=$(basename -- "${destination}.grub.txt")
    TMP_GRUB=$(mktemp "${grub_dir}/.${grub_base}.tmp.XXXXXX")
    cat <<GRUB > "$TMP_GRUB"
To boot directly from this image file, add the lines between stars to either:
- A brunch usb flashdrive grub config file (then boot from usb and choose boot from disk image in the menu),
- Or your hard disk grub install if you have one (refer to you distro's online resources).
********************************************************************************
menuentry "Brunch" --class "brunch" {
	img_path="$img_path"
	img_uuid="$img_uuid"
	search --no-floppy --set=root --file \$img_path
	loopback loop \$img_path
	source (loop,12)/efi/boot/settings.cfg
	if [ -z \$verbose ] -o [ \$verbose -eq 0 ]; then
		linux (loop,7)\$kernel boot=local noresume noswap loglevel=7 options=\$options chromeos_bootsplash=\$chromeos_bootsplash \$cmdline_params \\
			cros_secure cros_debug img_uuid=\$img_uuid img_path=\$img_path \\
			console= vt.global_cursor_default=0 brunch_bootsplash=\$brunch_bootsplash quiet
	else
		linux (loop,7)\$kernel boot=local noresume noswap loglevel=7 options=\$options chromeos_bootsplash=\$chromeos_bootsplash \$cmdline_params \\
			cros_secure cros_debug img_uuid=\$img_uuid img_path=\$img_path
	fi
	initrd (loop,7)/lib/firmware/amd-ucode.img (loop,7)/lib/firmware/intel-ucode.img (loop,7)/initramfs.img
}

menuentry "Brunch settings" --class "brunch-settings" {
	img_path="$img_path"
	img_uuid="$img_uuid"
	search --no-floppy --set=root --file \$img_path
	loopback loop \$img_path
	source (loop,12)/efi/boot/settings.cfg
	linux (loop,7)/kernel boot=local noresume noswap loglevel=7 options= chromeos_bootsplash= edit_brunch_config=1 \\
		cros_secure cros_debug img_uuid=\$img_uuid img_path=\$img_path
	initrd (loop,7)/lib/firmware/amd-ucode.img (loop,7)/lib/firmware/intel-ucode.img (loop,7)/initramfs.img
}
********************************************************************************
GRUB
    chmod 0644 "$TMP_GRUB"
    [ "$(stat -c %s "$CREATED_IMG")" = "$((image_size * 1073741824))" ] || exit 1
    sync -f "$CREATED_IMG" || exit 1
    if [ -n "$prior_grub" ]; then
        [ ! -L "$sidecar" ] && [ "$(stat -c '%d:%i:%s:%y:%z' -- "$sidecar")" = "$prior_grub" ] || exit 1
        GRUB_BACKUP=$(mktemp "$grub_dir/.brunch-grub-save.XXXXXXXX") || exit 1
        cp -aT -- "$sidecar" "$GRUB_BACKUP" || exit 1
        saved=$(sha256sum <"$GRUB_BACKUP") || exit 1
        [ "$saved" = "$(sha256sum <"$sidecar")" ] || exit 1
        [ ! -L "$sidecar" ] && [ "$(stat -c '%d:%i:%s:%y:%z' -- "$sidecar")" = "$prior_grub" ] || exit 1
    fi
    GRUB_ID=$(stat -c '%d:%i:%s:%y' -- "$TMP_GRUB") || exit 1
    if [ -n "$prior_grub" ]; then
        mv -fT -- "$TMP_GRUB" "$sidecar" || exit 1
    else
        mv -nT -- "$TMP_GRUB" "$sidecar" && [ ! -e "$TMP_GRUB" ] || exit 1
    fi
    if [ -n "$prior" ]; then
        [ ! -L "$destination" ] && [ "$(stat -c '%d:%i:%s:%y:%z' -- "$destination")" = "$prior" ] || exit 1
        users=$(losetup -j "$destination") || exit 1
        [ -z "$users" ] || exit 1
        mv -fT -- "$CREATED_IMG" "$destination" || exit 1
    else
        mv -nT -- "$CREATED_IMG" "$destination" && [ ! -e "$CREATED_IMG" ] || exit 1
    fi
    CREATED_IMG=""
    GRUB_ID=""
    TMP_GRUB=""
    cat -- "${destination}.grub.txt"
fi
INSTALL
then
    set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/usr/sbin/chromeos-install"; then
        TMP_FILE=""
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        ret=1
    fi
else
    rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    ret=1
fi

exit "$ret"
