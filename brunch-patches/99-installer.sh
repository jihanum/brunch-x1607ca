#!/bin/sh
# Install pure POSIX sh chromeos-install script.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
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

REF_BIN="${ROOT}/usr/bin/mawk"
[ -f "$REF_BIN" ] || REF_BIN="${ROOT}/bin/sh"

mkdir -p "${ROOT}/usr/sbin"
TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.chromeos-install.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'INSTALL' && chmod 0755 "$TMP_FILE" && mv -f "$TMP_FILE" "${ROOT}/usr/sbin/chromeos-install"
#!/bin/sh
# Pure POSIX sh Brunch installer: install ChromeOS on block device or disk image.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
    printf '\n'
    printf 'Brunch installer: install ChromeOS on device or create disk image from the running environment.\n'
    printf 'Usage: chromeos-install [-s X] -dst destination\n'
    printf -- '-dst (destination), --destination (destination)\tDevice (e.g. /dev/sda) or Disk image file (e.g. chromeos.img)\n'
    printf -- '-s (disk image size), --size (disk image size)\tDisk image output only: final image size in GB (default=14)\n'
    printf -- '-h, --help\t\t\t\t\tDisplay this menu\n'
}

stream_part() {
    src="$1"
    dst="$2"
    if command -v pv >/dev/null 2>&1; then
        pv "$src" > "$dst"
    else
        dd if="$src" of="$dst" bs=1048576 conv=fsync 2>/dev/null || cat "$src" > "$dst"
    fi
}

image_size=14
destination=""
device=0

while [ $# -gt 0 ]; do
    case "$1" in
        -dst|--destination)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            case "$1" in
                /dev/*) device=1 ;;
            esac
            dest_parent=$(dirname -- "$1")
            dest_base=$(basename -- "$1")
            if [ ! -d "$dest_parent" ]; then
                printf 'Destination directory does not exist: %s\n' "$dest_parent" >&2
                exit 1
            fi
            dest_abs_dir=$(CDPATH= cd -- "$dest_parent" && pwd -P)
            destination="${dest_abs_dir%/}/${dest_base}"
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

    cgpt create -p 0 "$target"

    blocks=$(ceil_div 8388608 "$block_size")
    cgpt add -i 11 -b $(( curr / block_size )) -s "$blocks" -t firmware -l "RWFW" "$target"
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 1 "$block_size")
    cgpt add -i 6 -b $(( curr / block_size )) -s "$blocks" -t kernel -l "KERN-C" "$target"
    curr=$(align_4096 $(( curr + blocks * block_size )))

    blocks=$(ceil_div 1073741824 "$block_size")
    cgpt add -i 7 -b $(( curr / block_size )) -s "$blocks" -t rootfs -l "ROOT-C" "$target"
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
    curr=$(( curr + blocks * block_size ))

    blocks=$(ceil_div 67108864 "$block_size")
    cgpt add -i 12 -b $(( curr / block_size )) -s "$blocks" -t efi -l "EFI-SYSTEM" "$target"
    curr=$(align_4096 $(( curr + blocks * block_size )))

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

loopdevice=""
cleanup_loop() {
    if [ -n "${loopdevice:-}" ]; then
        losetup -d "$loopdevice" 2>/dev/null || true
    fi
}
trap 'cleanup_loop' EXIT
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
        [ -b "$mpart" ] && umount "$mpart" 2>/dev/null || true
    done
    write_base_table "$destination"
    if [ -f "/sys/block/${dest_short}/device/rescan" ]; then
        printf '1\n' > "/sys/block/${dest_short}/device/rescan"
    fi
    partx -u "$destination"
    sleep 5
    case "$destination" in
        *[0-9]) partdest="${destination}p" ;;
        *) partdest="$destination" ;;
    esac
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
    printf 'ChromeOS installed.\n'
else
    if [ -L "$destination" ]; then
        printf 'Refusing symlink destination: %s\n' "$destination" >&2
        exit 1
    fi
    [ -f "$destination" ] && rm -f -- "$destination"
    dest_dir=$(dirname -- "$destination")
    avail_gb=$(( $(df -Pk "$dest_dir" | awk 'NR == 2 { print $4 }') / 1024 / 1024 ))
    if [ $(( avail_gb - image_size )) -lt 0 ]; then
        printf 'Not enough space to create image file, available space is %s GB.\n' "$avail_gb" >&2
        exit 1
    fi
    printf 'Creating image file\n'
    if ! dd if=/dev/zero of="$destination" bs=1G seek="$image_size" count=0; then
        printf 'Could not write image here, try with sudo ?\n' >&2
        rm -f -- "$destination"
        exit 1
    fi
    write_base_table "$destination"
    sleep 5
    loopdevice=$(losetup --show -fP "$destination")
    partx -u "$loopdevice"
    sleep 5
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
    losetup -d "$loopdevice"
    loopdevice=""
    printf 'ChromeOS disk image created.\n'

    mnt_src=$(df -P "$destination" | awk 'NR == 2 { print $1 }')
    img_uuid=$(blkid -s PARTUUID -o value "$mnt_src" 2>/dev/null || true)
    mnt_target=$(findmnt -n -o TARGET -T "$destination")
    mnt_fstype=$(findmnt -n -o FSTYPE -T "$destination")
    mnt_raw_src=$(findmnt -n -o SOURCE -T "$destination")
    btrfs_sub=""
    if [ "$mnt_fstype" = "btrfs" ] && [ ! -b "$mnt_raw_src" ]; then
        btrfs_sub=$(printf '%s' "$mnt_raw_src" | awk -F'[][]' '{ print $2 }')
    fi
    if [ "$mnt_target" = "/" ]; then
        rel_path="$destination"
    else
        rel_path=$(awk -v p="$destination" -v t="$mnt_target" 'BEGIN {
            if (index(p, t) == 1) print substr(p, length(t) + 1)
            else print p
        }')
    fi
    img_path="${btrfs_sub}${rel_path}"

    cat <<GRUB | tee "${destination}.grub.txt"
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
fi
INSTALL
then
    TMP_FILE=""
    set_selinux_ctx "${ROOT}/usr/sbin/chromeos-install" "$REF_BIN" "u:object_r:cros_system_file:s0"
else
    mark_err 1
fi

exit "$ret"
