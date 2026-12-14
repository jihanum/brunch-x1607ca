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

TMP_FILE=""
REMOUNTED_RO=0

cleanup() {
    [ -n "${TMP_FILE:-}" ] && run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
    if [ "${REMOUNTED_RO:-0}" -eq 1 ]; then
        run_priv sync 2>/dev/null || true
        run_priv mount -o remount,ro / 2>/dev/null || true
    fi
}
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && ($6 ~ /(^|,)ro(,|$)/) { found=1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
        run_priv mount -o remount,rw /
        REMOUNTED_RO=1
    fi
fi

packages=$ROOTC/packages
patch_include packages/rex-assets.inc || exit 1

apply_cached_rex() (
    case "$(sed -n 's/^CHROMEOS_RELEASE_BOARD=//p' "$ROOT/etc/lsb-release" 2>/dev/null)" in
        volteer|volteer-signed-*) ;; *) exit 0 ;;
    esac
    version=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$ROOT/etc/lsb-release")
    is_asus_x1607ca || exit 0
    if rex_unprovisioned "$ROOTC" "$version"; then
        echo "Rex libraries deferred. Run sudo update --rex-lib and reboot." >&2
        exit 0
    fi
    archive=$(rex_cached_archive "$packages" "$version" npu) ||
        { echo "Missing verified Rex assets for $version" >&2; exit 1; }
    if [ -f "$ROOT/etc/ml_core/.brunch-rex-release" ] && rex_assets_current "${ROOT:-/}" "$version"; then exit 0; fi
    tmp=$(mktemp -d "$ROOT/usr/share/.rex-boot.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$tmp"' EXIT
    tar -xzf "$archive" -C "$tmp" &&
        rex_install_assets "$tmp" "${ROOT:-/}" "$version"
)

REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"
[ -e "$REF_BIN" ] || REF_BIN=""
REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
[ -f "$REF_INIT" ] || REF_INIT=""

run_priv mkdir -p "${ROOT}/usr/sbin"
TMP_FILE=$(run_priv mktemp "${ROOT}/usr/sbin/.chromeos-update.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'UPDATE' && run_priv chmod 0755 "$TMP_FILE"
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

set -eu
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

UPDATE
then
    for helper in packages/rex-assets.inc lib/camera-compat.inc lib/preview.inc lib/slot.inc; do
        patch_include "$helper" || exit 1
        cat "$SCRIPT_DIR/$helper" >> "$TMP_FILE" || exit 1
    done
    cat >> "$TMP_FILE" <<'UPDATE' || exit 1
usage() {
    echo "chromeos-update {-r image | -z zip} [--no-activate] | --activate-only | --discard | --retry"
    echo "Stages verified ROOT-B. Framework and EFI replacement require independent recovery media."
}

resolve_existing_file() {
    p="$1"
    p_dir=$(dirname -- "$p")
    p_base=$(basename -- "$p")
    abs_dir=$(CDPATH= cd -- "$p_dir" && pwd -P)
    readlink -f "${abs_dir%/}/${p_base}" 2>/dev/null || printf '%s/%s\n' "${abs_dir%/}" "$p_base"
}

find_zip_bin_member() {
    zip_p="$1"
    bin_list=$(bsdtar -tf "$zip_p" 2>/dev/null || return 1)
    bin_count=0
    target_member=""
    old_ifs=$IFS
    IFS='
'
    for entry in $bin_list; do
        case "$entry" in
            -*|*/*|*..*|*[!A-Za-z0-9_.+-]*) continue ;;
            *.bin)
                bin_count=$((bin_count + 1))
                target_member="$entry"
                ;;
        esac
    done
    IFS=$old_ifs
    if [ "$bin_count" -ne 1 ] || [ -z "$target_member" ]; then
        return 1
    fi
    printf '%s\n' "$target_member"
}

extent_hash() (
    kind=$1; input=$2; member=$3; offset=$4; length=$5
    export LC_ALL=C
    [ "$length" -gt 0 ] && [ "$offset" -ge 0 ] || exit 1
    work=$(mktemp -d "$RUN_TMP/hash.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$work"' EXIT
    case "$kind" in
        raw) [ -f "$input" ] || [ -b "$input" ] || exit 1 ;;
        zip|tar) [ -f "$input" ] || exit 1 ;;
        *) exit 1 ;;
    esac
    {
        case "$kind" in
            raw) dd if="$input" bs=1048576 skip="$offset" count="$length" iflag=fullblock,skip_bytes,count_bytes 2>"$work/count" || exit 1 ;;
            zip|tar)
                {
                    if [ "$kind" = zip ]; then bsdtar -xOf "$input" -- "$member" || exit 1
                    else tar -xOzf "$input" -- "$member" || exit 1
                    fi
                    : >"$work/archive-ok" || exit 1
                } | {
                    dd bs=1048576 skip="$offset" count="$length" iflag=fullblock,skip_bytes,count_bytes 2>"$work/count" || exit 1
                    cat >/dev/null || exit 1
                } || exit 1
                [ -f "$work/archive-ok" ] || exit 1 ;;
        esac
        : >"$work/read-ok" || exit 1
    } | sha256sum >"$work/hash" || exit 1
    [ -f "$work/read-ok" ] &&
        awk -v n="$length" '$2=="bytes" && $1==n && /copied/ {ok=1} END {exit !ok}' "$work/count" || exit 1
    cat "$work/hash"
)

check_extent() (
    [ "$1" -gt 0 ] && [ "$2" -gt 0 ] && [ "$1" -le 18014398509481983 ] &&
        [ "$2" -le 18014398509481983 ] && [ "$2" -le "$(($3 / 512))" ] || exit 1
    if [ -n "$4" ]; then
        bytes=$(stat -c %s "$4") || exit 1
        [ "$1" -le "$((bytes / 512 - $2))" ] || exit 1
    fi
)

operation=activate
recovery=""
recovery_zip=""
framework=""
update_efi=0
no_activate=0
activate_only=0

while [ $# -gt 0 ]; do
    case "$1" in
        -r|--recovery)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            if [ ! -f "$1" ] || [ -L "$1" ]; then
                printf 'ChromeOS recovery image %s not found or invalid\n' "$1" >&2
                exit 1
            fi
            rec_abs=$(resolve_existing_file "$1")
            rec_roota=$(cgpt find -n -l ROOT-A "$rec_abs" 2>/dev/null | head -n 1 || true)
            [ -n "$rec_roota" ] || rec_roota="3"
            rec_efi=$(cgpt find -n -l EFI-SYSTEM "$rec_abs" 2>/dev/null | head -n 1 || true)
            [ -n "$rec_efi" ] || rec_efi="12"
            part_efi_b=$(cgpt show -i "$rec_efi" -b "$rec_abs" 2>/dev/null || printf '0')
            part_roota_lbl=$(cgpt show -i "$rec_roota" -l "$rec_abs" 2>/dev/null || true)
            case "$part_efi_b" in ''|*[!0-9]*) part_efi_b=0 ;; esac
            if [ "$part_efi_b" -eq 0 ] || [ "$part_roota_lbl" != "ROOT-A" ]; then
                printf '%s is not a valid ChromeOS recovery image (have you unzipped it ?)\n' "$1" >&2
                exit 1
            fi
            recovery="$rec_abs"
            ;;
        -z|--recovery-zip)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            if [ ! -f "$1" ] || [ -L "$1" ]; then
                printf 'ChromeOS recovery zip %s not found or invalid\n' "$1" >&2
                exit 1
            fi
            recovery_zip=$(resolve_existing_file "$1")
            ;;
        -f|--framework|-e|--efi)
            echo "Refusing in-place overwrite of the only boot framework or EFI partition." >&2
            exit 1 ;;
        --discard|--retry) operation=${1#--}; activate_only=1 ;;
        -n|--no-activate)
            no_activate=1
            ;;
        --activate-only)
            activate_only=1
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

if [ -n "$recovery" ] && [ -n "$recovery_zip" ]; then
    printf 'Cannot specify both -r and -z.\n' >&2
    exit 1
fi

if [ "$activate_only" -eq 1 ]; then
    if [ -n "$framework" ] || [ -n "$recovery" ] || [ -n "$recovery_zip" ] || [ "$no_activate" -eq 1 ]; then
        printf -- '--activate-only cannot be combined with -f, -r, -z, or -n.\n' >&2
        exit 1
    fi
elif [ -z "$framework" ] && [ -z "$recovery" ] && [ -z "$recovery_zip" ]; then
    printf 'At least one of -f, -r, -z, or --activate-only must be provided.\n' >&2
    usage >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    printf 'Please run this script with sudo\n' >&2
    exit 1
fi

slot_lock || exit 1
if [ -L /run ] || [ -L /run/chromeos-update.lock ]; then
    printf 'Refusing symlink lock path\n' >&2
    exit 1
fi

RUN_TMP=""
cleanup() {
    [ -n "${RUN_TMP:-}" ] || return 0
    if mountpoint -q "$RUN_TMP/framework" || mountpoint -q "$RUN_TMP/slot"; then
        echo "Retained mounted recovery workspace $RUN_TMP" >&2
    else
        rm -rf -- "$RUN_TMP"
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

exec 9>>/run/chromeos-update.lock
flock -n 9 || { printf 'Another chromeos-update instance is already running.\n' >&2; exit 1; }
chmod 0600 /run/chromeos-update.lock 2>/dev/null || true

RUN_TMP=$(mktemp -d /run/chromeos-update.XXXXXX)
chmod 0700 "$RUN_TMP"

cd /
destination=$(rootdev -d)
case "$destination" in
    *[0-9]) partition="${destination}p" ;;
    *) partition="$destination" ;;
esac
resolve_part_idx() {
    _img="$1"; _lbl="$2"; _fb="$3"
    _idx=$(cgpt find -1 -n -l "$_lbl" "$_img") || return 1
    [ "$_idx" = "$_fb" ] || return 1
    printf '%s\n' "$_idx"
}
refuse_if_mounted() {
    _dev="$1"
    _mnt=$(awk -v d="$_dev" '$1 == d { print $2; exit }' /proc/mounts) || exit 1
    if [ -n "$_mnt" ]; then
        printf 'Target partition %s is currently mounted at %s; unmount it before updating.\n' "$_dev" "$_mnt" >&2
        exit 1
    fi
}
dest_kerna=$(resolve_part_idx "$destination" "KERN-A" "2")
dest_kernb=$(resolve_part_idx "$destination" "KERN-B" "4")
dest_rootb=$(resolve_part_idx "$destination" "ROOT-B" "5")
dest_rootc=$(resolve_part_idx "$destination" "ROOT-C" "7")
dest_efi=$(resolve_part_idx "$destination" "EFI-SYSTEM" "12")
export LC_ALL=C

compatible_root() (
    candidate=$1
    reference=$2
    for key in CHROMEOS_RELEASE_BOARD CHROMEOS_RELEASE_TRACK; do
        before=$(sed -n "s/^$key=//p" "$reference") || exit 1
        after=$(sed -n "s/^$key=//p" "$candidate") || exit 1
        [ -n "$before" ] && [ "$before" = "$after" ] || exit 1
    done
    ver=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$candidate") || exit 1
    ms=$(sed -n 's/^CHROMEOS_RELEASE_CHROME_MILESTONE=//p' "$candidate") || exit 1
    [ -s "$reference" ] && [ "$ms" -gt 0 ] && [ -n "$ver" ] || exit 1
    if [ -n "${BRUNCH_ACTIVATION_VERSION:-}" ]; then
        [ "$ver" = "$BRUNCH_ACTIVATION_VERSION" ] && [ "$ms" = "${BRUNCH_ACTIVATION_MILESTONE:-}" ] || exit 1
    else
            [ "$ms" = "$(sed -n 's/^CHROMEOS_RELEASE_CHROME_MILESTONE=//p' "$reference")" ] || exit 1
    fi
)
check_pair() (
    target_b="${partition}${dest_rootb}"
    [ -b "$target_b" ] && [ "$(rootdev -s)" = "${partition}3" ] || exit 1
    refuse_if_mounted "$target_b" || exit 1
    debugfs -R 'cat /etc/lsb-release' "$target_b" >"$RUN_TMP/release" || exit 1
    compatible_root "$RUN_TMP/release" /etc/lsb-release
)
# A prepared record never authorizes boot. Only an explicit verified
# transition to ready does. New full writes supersede incomplete writes.
slot_action() (
    action=$1
    c=$2
    state=$c/.brunch-update
    [ ! -L "$state" ] && { [ ! -e "$state" ] || [ -f "$state" ]; } || exit 1
    [ "$(rootdev -s)" = "${partition}3" ] &&
        [ "$(cgpt show -i 2 -P "$destination")" = 15 ] &&
        [ "$(cgpt show -i 4 -P "$destination")" = 0 ] || exit 1
    previous=
    if [ -f "$state" ]; then previous=$(cat "$state") || exit 1; fi
    case "$action" in
        begin)
            case "$previous" in ready\ *) [ -s "$c/.brunch-failure" ] || { echo "Already committed. Boot first." >&2; exit 1; } ;; esac
            framework_ok "$c" || exit 1
            free=$(df -Pk /mnt/stateful_partition | awk 'END{print $4}')
            need=$(( $(blockdev --getsize64 "${partition}3") / 1024 + 262144 ))
            [ "$free" -gt "$need" ] || { echo "Need $need KiB for a recoverable rebuild" >&2; exit 1; }
            write_state "$c" writing
            exit $? ;;
        finish)
            [ "$previous" = writing ] || exit 1
            sum=$(sha256sum < "$rootb_dev") || exit 1
            write_state "$c" "prepared ${sum%% *}"
            exit $? ;;
        activate)
            case "$previous" in
                prepared\ *) expected=${previous#prepared } ;;
                donor) expected=$(cat "$c/.brunch-base") || exit 1 ;;
                *) echo 'No complete prepared transaction to activate.' >&2; exit 1 ;;
            esac ;;
        retry)
            [ -s "$c/.brunch-failure" ] || exit 1
            case "$previous" in
                ready\ *) expected=${previous#ready } ;;
                '') expected=$(cat "$c/.brunch-base") || exit 1 ;;
                *) echo "Uncommitted state. Restage instead." >&2; exit 1 ;;
            esac ;;
        discard)
            case "$previous" in ready\ *) [ -s "$c/.brunch-failure" ] || exit 1 ;; esac
            expected=$(cat "$c/.brunch-base") || exit 1 ;;
        *) exit 1 ;;
    esac
    framework_ok "$c" || exit 1
    [ "${#expected}" = 64 ] && [ "$(sha256sum < "$rootb_dev")" = "$expected  -" ] ||
        { echo 'ROOT-B differs from the recorded image. Restage a complete recovery.' >&2; exit 1; }
    if [ "$action" = retry ]; then
        rm -f "$c/.brunch-failure" && sync -f "$c"
        exit $?
    fi
    if [ "$action" = discard ]; then
        rm -f "$state" && sync -f "$c"
        exit $?
    fi
    check_pair || exit 1
    version=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$RUN_TMP/release")
    ms=$(sed -n 's/^CHROMEOS_RELEASE_CHROME_MILESTONE=//p' "$RUN_TMP/release")
    [ "$ms" = "$(sed -n 's/^CHROMEOS_RELEASE_CHROME_MILESTONE=//p' /etc/lsb-release)" ] || exit 1
    bundle=$(rex_bundle "$c/packages" "$version") && grep -Fxq "DONOR_MILESTONE=$ms" "$bundle/donor_meta.env" &&
        camera_recipe "$bundle" "$RUN_TMP" || { echo 'Invalid Rex bundle or camera recipe' >&2; exit 1; }
    mkdir "$RUN_TMP/slot" "$RUN_TMP/preview" || exit 1
    (
        mount -t ext2 -o ro,nosuid,nodev,noexec "$rootb_dev" "$RUN_TMP/slot" || exit 1
        trap 'umount "$RUN_TMP/slot" || exit 1' EXIT
        for f in etc/lsb-release sbin/init usr/bin/crosvm opt/google/chrome/chrome opt/google/chrome/resources.pak; do
            [ -s "$RUN_TMP/slot/$f" ] && [ ! -L "$RUN_TMP/slot/$f" ] &&
                [ "$(readlink -f "$RUN_TMP/slot/$f")" = "$RUN_TMP/slot/$f" ] || exit 1
        done
        prepare_preview "$RUN_TMP/slot/opt/google/chrome/resources.pak" "$c/patches/packages/timeofday.gz" "$RUN_TMP/preview"
    ) || { echo 'ROOT-B system or personalization compatibility failed' >&2; exit 1; }
    rm -f "$c/.brunch-failure" || exit 1
    write_state "$c" "ready $expected"
)

transaction() (
    dev=${partition}${dest_rootc}
    c=$(findmnt -rn -S "$dev" -o TARGET,FSROOT | awk '$2=="/"{print $1;exit}')
    if [ -z "$c" ]; then
        c=$RUN_TMP/framework
        mkdir -p "$c" && mount -o rw,nodev,nosuid,noexec "$dev" "$c" || exit 1
        trap 'umount "$c" || exit 1' EXIT
    fi
    [ "$(findmnt -rn --mountpoint "$c" -o MAJ:MIN)" = "$(lsblk -dnro MAJ:MIN "$dev")" ] || exit 1
    slot_action "$1" "$c"
)
rootb_dev=${partition}${dest_rootb}
if [ "$activate_only" = 1 ]; then
    transaction "$operation" || { echo "Cannot $operation this transaction" >&2; exit 1; }
    echo "Transaction $operation complete."
    exit 0
fi
start=""
size=""
rootb_dev="${partition}${dest_rootb}"
zip_bin_member=""

if [ -n "$recovery" ]; then
    rec_roota=$(resolve_part_idx "$recovery" "ROOT-A" "3")
    start=$(cgpt show -i "$rec_roota" -b "$recovery" 2>/dev/null || printf '')
    size=$(cgpt show -i "$rec_roota" -s "$recovery" 2>/dev/null || printf '')
    case "${start}:${size}" in
        ''|*:*[!0-9]*|*[!0-9]*:*) printf 'Could not read partition table of %s\n' "$recovery" >&2; exit 1 ;;
    esac
    [ -n "$start" ] && [ -n "$size" ] && [ "$size" -gt 0 ] || { printf 'Invalid recovery geometry\n' >&2; exit 1; }
    [ -b "$rootb_dev" ] || { printf 'Target partition %s is not a block device\n' "$rootb_dev" >&2; exit 1; }
    rootb_bytes=$(blockdev --getsize64 "$rootb_dev" 2>/dev/null || printf '0')
    case "$rootb_bytes" in ''|*[!0-9]*) rootb_bytes=0 ;; esac
    check_extent "$start" "$size" "$rootb_bytes" "$recovery" || { echo "Invalid or truncated recovery extent" >&2; exit 1; }
    rec_bytes=$((size * 512))
    if [ "$rec_bytes" -gt "$rootb_bytes" ]; then
        printf 'Recovery ROOT-A (%s bytes) does not fit in ROOT-B (%s bytes)\n' "$rec_bytes" "$rootb_bytes" >&2
        exit 1
    fi
    refuse_if_mounted "$rootb_dev"
fi

if [ -n "$recovery_zip" ]; then
    zip_bin_member=$(find_zip_bin_member "$recovery_zip") || {
        printf '%s does not contain exactly one top-level .bin image\n' "$recovery_zip" >&2
        exit 1
    }
    header=$RUN_TMP/primary.gpt
    raw_size=$(bsdtar -tvf "$recovery_zip" -- "$zip_bin_member" | awk 'NR==1&&/^-/{print $5}')
    case "$raw_size" in ''|*[!0-9]*) exit 1 ;; esac
    [ "$raw_size" -ge 65536 ] && [ "$raw_size" -le 1099511627776 ] || exit 1
    bsdtar -xOf "$recovery_zip" -- "$zip_bin_member" 2>/dev/null |
        dd bs=512 count=128 iflag=fullblock of="$header" status=none || exit 1
    [ "$(stat -c %s "$header")" = 65536 ] && truncate -s "$raw_size" "$header" || exit 1
    resolve_part_idx "$header" ROOT-A 3 >/dev/null 2>&1 && resolve_part_idx "$header" EFI-SYSTEM 12 >/dev/null 2>&1 || exit 1
    start=$(cgpt show -i 3 -b "$header" 2>/dev/null) || exit 1
    size=$(cgpt show -i 3 -s "$header" 2>/dev/null) || exit 1
    efi_b=$(cgpt show -i 12 -b "$header" 2>/dev/null) || exit 1
    [ "$efi_b" -gt 0 ] && [ "$size" -gt 0 ] && [ "$start" -gt 0 ] &&
        [ "$start" -lt "$((raw_size/512))" ] && [ "$size" -le "$((raw_size/512-start))" ] || exit 1
    [ -b "$rootb_dev" ] || { printf 'Target partition %s is not a block device\n' "$rootb_dev" >&2; exit 1; }
    rootb_bytes=$(blockdev --getsize64 "$rootb_dev" 2>/dev/null || printf '0')
    case "$rootb_bytes" in ''|*[!0-9]*) rootb_bytes=0 ;; esac
    check_extent "$start" "$size" "$rootb_bytes" "$recovery" || { echo "Invalid or truncated recovery extent" >&2; exit 1; }
    rec_bytes=$((size * 512))
    if [ "$rec_bytes" -gt "$rootb_bytes" ]; then
        printf 'Recovery ROOT-A (%s bytes) does not fit in ROOT-B (%s bytes)\n' "$rec_bytes" "$rootb_bytes" >&2
        exit 1
    fi
    refuse_if_mounted "$rootb_dev"
fi

if [ -n "$recovery" ]; then
    if [ $((start % 2048)) -eq 0 ] && [ $((size % 2048)) -eq 0 ]; then
        dd_bs=1048576
        dd_skip=$((start / 2048))
        dd_cnt=$((size / 2048))
    elif [ $((start % 8)) -eq 0 ] && [ $((size % 8)) -eq 0 ]; then
        dd_bs=4096
        dd_skip=$((start / 8))
        dd_cnt=$((size / 8))
    else
        dd_bs=512
        dd_skip="$start"
        dd_cnt="$size"
    fi
    expected_hash=$(extent_hash raw "$recovery" - "$((start * 512))" "$rec_bytes") || exit 1
    transaction begin || exit 1
    if ! dd if="$recovery" of="$rootb_dev" bs="$dd_bs" skip="$dd_skip" count="$dd_cnt" conv=fsync 2>"${RUN_TMP}/rec_dd.err"; then
        printf 'Failed to write ROOT-B. ChromeOS was not updated and partition priorities are unchanged.\n' >&2
        exit 1
    fi
    grep -q "^${dd_cnt}+0 records out$" "$RUN_TMP/rec_dd.err" || exit 1
    actual_hash=$(extent_hash raw "$rootb_dev" - 0 "$rec_bytes") || exit 1
    [ "$actual_hash" = "$expected_hash" ] || { echo "ROOT-B readback failed" >&2; exit 1; }
    printf 'ChromeOS partition written.\n' 
fi

if [ -n "$recovery_zip" ]; then
    expected_hash=$(extent_hash zip "$recovery_zip" "$zip_bin_member" "$((start * 512))" "$rec_bytes") || exit 1
    transaction begin || exit 1
    skip_mb=$((start / 2048))
    skip_rem=$((start % 2048))
    size_mb=$((size / 2048))
    size_rem=$((size % 2048))
    rm -f -- "${RUN_TMP}/bsdtar.rc" "${RUN_TMP}/dd_main.err" "${RUN_TMP}/dd_rem.err"
    printf 'Streaming %s ROOT-A (%s MB) directly to %s...\n' "$zip_bin_member" "$((size / 2048))" "$rootb_dev"
    pipe_rc=0
    {
        bsdtar -xOf "$recovery_zip" -- "$zip_bin_member" 2>"${RUN_TMP}/bsdtar.err"
        printf '%s\n' "$?" > "${RUN_TMP}/bsdtar.rc"
    } | {
        if [ "$skip_mb" -gt 0 ]; then
            dd bs=1048576 count="$skip_mb" iflag=fullblock of=/dev/null 2>/dev/null || exit 1
        fi
        if [ "$skip_rem" -gt 0 ]; then
            dd bs=512 count="$skip_rem" iflag=fullblock of=/dev/null 2>/dev/null || exit 1
        fi
        if [ "$size_mb" -gt 0 ]; then
            dd bs=1048576 count="$size_mb" iflag=fullblock of="$rootb_dev" conv=fsync 2>"${RUN_TMP}/dd_main.err" || exit 1
        fi
        if [ "$size_rem" -gt 0 ]; then
            dd bs=512 count="$size_rem" iflag=fullblock of="$rootb_dev" seek=$((size_mb * 2048)) conv=notrunc,fsync 2>"${RUN_TMP}/dd_rem.err" || exit 1
        fi
        cat > /dev/null
    } || pipe_rc=$?
    bsdtar_rc=$(tr -dc '0-9' < "${RUN_TMP}/bsdtar.rc" 2>/dev/null || printf '1')
    main_ok=1
    if [ "$size_mb" -gt 0 ]; then
        grep -q "^${size_mb}+0 records out\$" "${RUN_TMP}/dd_main.err" 2>/dev/null || main_ok=0
    fi
    rem_ok=1
    if [ "$size_rem" -gt 0 ]; then
        grep -q "^${size_rem}+0 records out\$" "${RUN_TMP}/dd_rem.err" 2>/dev/null || rem_ok=0
    fi
    if [ "$pipe_rc" -ne 0 ] || [ "${bsdtar_rc:-1}" != "0" ] || [ "$main_ok" -ne 1 ] || [ "$rem_ok" -ne 1 ]; then
        printf 'Failed to stream ROOT-A from %s (pipe=%s, bsdtar=%s). Partition priorities are unchanged.\n' \
            "$recovery_zip" "$pipe_rc" "${bsdtar_rc:-1}" >&2
        [ -s "${RUN_TMP}/bsdtar.err" ] && cat "${RUN_TMP}/bsdtar.err" >&2 || true
        exit 1
    fi
    actual_hash=$(extent_hash raw "$rootb_dev" - 0 "$rec_bytes") || exit 1
    [ "$actual_hash" = "$expected_hash" ] || { echo "ROOT-B readback failed" >&2; exit 1; }
    printf 'ChromeOS partition written (ZIP CRC32 verified).\n' 
fi

transaction finish || exit 1
if [ "$no_activate" = 0 ]; then
    transaction activate || exit 1
    echo 'Verified transaction committed. Reboot manually.'
else
    echo 'Prepared only. Boot remains on ROOT-A until verified activation.'
fi
UPDATE
    set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
    if run_priv mv -fT -- "$TMP_FILE" "${ROOT}/usr/sbin/chromeos-update"; then
        TMP_FILE=""
    else
        run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 1
    fi
else
    run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err 1
fi

if [ "$LIVE" -eq 1 ] && [ -x /usr/local/bin/update ]; then
    echo "Brunch: check PATH for an update command shadowing /usr/sbin/update" >&2
fi

write_update_script() {
    target="$1"
    t_dir=$(dirname -- "$target")
    t_base=$(basename -- "$target")
    run_priv mkdir -p "$t_dir" || return 1
    TMP_FILE=$(run_priv mktemp "${t_dir}/.${t_base}.tmp.XXXXXX") || return 1
    cat << 'UPDATER_EOF' > "$TMP_FILE" || return 1
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

set -eu
umask 022

export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

GITHUB_REPO="jihanum/brunch-x1607ca"
REQUIRE_RECOVERY_SHA1="true"

STATE_DIR="${BRUNCH_UPDATER_STATE_DIR:-/mnt/stateful_partition/brunch/updater}"
WORK_DIR="${STATE_DIR}/tmp"
MNT_CHECK="${STATE_DIR}/mnt_verify"
STATE_FILE="${STATE_DIR}/version_state.env"
LOG_FILE="${STATE_DIR}/updater.log"
LOCK_FILE="${BRUNCH_UPDATER_LOCK_FILE:-/run/brunch_updater.lock}"

normalize_int() {
    case "${1:-}" in
        ''|*[!0-9]*) printf '0\n' ;;
        *) printf '%s\n' "$1" ;;
    esac
}

get_lsb_val() {
    file="$1"
    key="$2"
    default_val="$3"
    val=""
    if [ -f "$file" ] && [ ! -L "$file" ]; then
        val=$(LSB_KEY="$key" awk -F= '
            BEGIN { k = ENVIRON["LSB_KEY"] }
            $1 == k {
                v = substr($0, length(k) + 2)
                gsub(/[\r\n"\047]/, "", v)
                if (v != "") { print v; exit }
            }
        ' "$file" 2>/dev/null || true)
    fi
    if [ -n "$val" ]; then
        printf '%s\n' "$val"
    else
        printf '%s\n' "$default_val"
    fi
}

CROS_BOARD="${BRUNCH_UPDATER_BOARD:-$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_BOARD" "volteer")}"
CROS_BOARD=$(printf '%s' "${CROS_BOARD%%-*}" | tr -cd 'A-Za-z0-9_-')
[ -n "$CROS_BOARD" ] || CROS_BOARD="volteer"
CROS_CHANNEL="${BRUNCH_UPDATER_CHANNEL:-$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_TRACK" "stable-channel")}"
CROS_CHANNEL=$(printf '%s' "${CROS_CHANNEL%-channel}" | tr -cd 'A-Za-z0-9_-')
[ -n "$CROS_CHANNEL" ] || CROS_CHANNEL="stable"

parse_brunch_info() {
    BRUNCH_RAW="${1:-}" awk '
    function is_leap(y) {
        return ((y % 4 == 0 && y % 100 != 0) || (y % 400 == 0))
    }
    function valid_date(d,    y, m, day, mdays) {
        if (length(d) != 8 || d !~ /^20[0-9][0-9][0-9][0-9][0-9][0-9]$/) return 0
        y = substr(d, 1, 4) + 0
        m = substr(d, 5, 2) + 0
        day = substr(d, 7, 2) + 0
        if (m < 1 || m > 12 || day < 1) return 0
        if (m == 2) mdays = is_leap(y) ? 29 : 28
        else if (m == 4 || m == 6 || m == 9 || m == 11) mdays = 30
        else mdays = 31
        return (day <= mdays)
    }
    BEGIN {
        raw = ENVIRON["BRUNCH_RAW"]
        milestone = "0"
        s = raw
        while (match(s, /r[0-9][0-9][0-9]?/)) {
            pre = (RSTART > 1) ? substr(s, RSTART - 1, 1) : ""
            post = (RSTART + RLENGTH <= length(s)) ? substr(s, RSTART + RLENGTH, 1) : ""
            if (pre !~ /[a-zA-Z0-9]/ && post !~ /[0-9]/) {
                milestone = substr(s, RSTART + 1, RLENGTH - 1)
                break
            }
            s = substr(s, RSTART + 1)
        }
        best_date = "0"
        s = raw
        while (match(s, /20[0-9][0-9][0-9][0-9][0-9][0-9]/)) {
            cand = substr(s, RSTART, 8)
            if (valid_date(cand)) {
                best_date = cand
            }
            s = substr(s, RSTART + 1)
        }
        printf "%s|%s\n", milestone, best_date
    }'
}

is_newer_version() {
    VER_A="$1" VER_B="$2" awk 'BEGIN {
        a = ENVIRON["VER_A"]; b = ENVIRON["VER_B"]
        if (a == b) exit 1
        na = split(a, pa, ".")
        nb = split(b, pb, ".")
        m = (na > nb) ? na : nb
        for (i = 1; i <= m; i++) {
            va = (i <= na && pa[i] ~ /^[0-9]+$/) ? pa[i] + 0 : 0
            vb = (i <= nb && pb[i] ~ /^[0-9]+$/) ? pb[i] + 0 : 0
            if (va > vb) exit 0
            if (va < vb) exit 1
        }
        exit 1
    }'
}

sanitize_state_val() {
    printf '%s' "$1" | tr -cd 'A-Za-z0-9._+-'
}

load_state_file() {
    sf="$1"
    [ -f "$sf" ] && [ ! -L "$sf" ] || return 0
    while IFS= read -r line; do
        case "$line" in
            ''|\#*) continue ;;
            *=*)
                k="${line%%=*}"
                v="${line#*=}"
                v=$(printf '%s' "$v" | tr -d '"'\''\r\n' | tr -cd 'A-Za-z0-9._+-')
                case "$k" in
                    RECORDED_CROS_MILESTONE) RECORDED_CROS_MILESTONE="$v" ;;
                    RECORDED_CROS_PLATFORM_VERSION) RECORDED_CROS_PLATFORM_VERSION="$v" ;;
                    RECORDED_BRUNCH_RELEASE) RECORDED_BRUNCH_RELEASE="$v" ;;
                    RECORDED_BRUNCH_MILESTONE) RECORDED_BRUNCH_MILESTONE="$v" ;;
                    RECORDED_BRUNCH_DATE) RECORDED_BRUNCH_DATE="$v" ;;
                esac
                ;;
        esac
    done < "$sf"
    return 0
}

parse_github_release_json() {
    jq -er --arg prefix "https://github.com/$GITHUB_REPO/releases/download/" '
        def safe: type=="string" and length>0 and (test("[|[:cntrl:]]")|not);
        select(.draft!=true and (.tag_name|safe)) |
        . as $release |
        [.assets[] | select((.name|safe) and (.name|test("^brunch[^/]*\\.tar\\.gz$";"i")))] |
        select(length==1) | .[0] |
        select((.browser_download_url|safe) and (.browser_download_url|startswith($prefix))
               and (.size|tostring|test("^[1-9][0-9]{0,11}$"))) |
        [($release.body // "") | scan("release_sha256sum=[A-Fa-f0-9]{64}(?![A-Fa-f0-9])") |
            split("=")[1] | ascii_downcase] as $body |
        (if .digest then [.digest | capture("^sha256:(?<hash>[a-fA-F0-9]{64})$").hash | ascii_downcase] else [] end) as $dig |
        select((.digest==null or ($dig|length)==1)) |
        ($body+$dig|unique) as $sums | select(($sums|length)==1) |
        [$release.tag_name,.browser_download_url,(.size|tostring),$sums[0],
         ([$release.tag_name,($release.name // "" | gsub("[|[:cntrl:]]";" ")),.name]|join(" "))] | join("|")'
}

parse_recovery_sources() {
    jq -er --arg board "$2" --arg chan "${3%-channel}" --arg ms "$4" --arg ver "${5:-}" '
        [ .[] |
          select((.chrome_version|tostring|split(".")[0])==$ms and
             (.version|tostring|test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) and
             ($ver=="" or .version==$ver) and
             (. as $entry | .url|startswith("https://dl.google.com/dl/edgedl/chromeos/recovery/chromeos_"+$entry.version+"_"+$board+"_recovery_")) and
             (.url|test("^[a-zA-Z0-9:/._-]+\\.bin\\.zip$")) and
             ((.channel // "" | sub("-channel$";""))==$chan or (.url|contains("_recovery_"+$chan+"-channel_"))) and
             (.sha1 // "" | test("^[0-9a-fA-F]{40}$")) and
             (.zipfilesize|tostring|test("^[1-9][0-9]{0,11}$"))) ] |
        max_by(.version|split(".")|map(tonumber)) | select(.!=null) |
        ["recovery2.json",.url,.version,.sha1,.zipfilesize,(.filesize // .file_size // 0)] |
        map(tostring) | join("|")' "$1"
}
fetch_https() {
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C HOME=/nonexistent \
        /sbin/minijail0 -n -u nobody -g nobody -- /usr/bin/curl -q \
        --proto '=https' --proto-redir '=https' --tlsv1.2 "$@"
}
extract_recovery_bin() {
    zip_path="$1"
    out_dir="$2"
    [ -f "$zip_path" ] && [ ! -L "$zip_path" ] || return 1
    [ -d "$out_dir" ] && [ ! -L "$out_dir" ] || return 1
    bin_list=$(bsdtar -tf "$zip_path" 2>/dev/null || return 1)
    bin_count=0
    target_member=""
    set -f
    old_ifs=$IFS
    IFS='
'
    for entry in $bin_list; do
        case "$entry" in
            -*|*/*|*..*) continue ;;
            *.bin)
                bin_count=$((bin_count + 1))
                target_member="$entry"
                ;;
        esac
    done
    IFS=$old_ifs
    set +f
    if [ "$bin_count" -ne 1 ] || [ -z "$target_member" ]; then
        printf 'ERROR: Expected exactly 1 top-level .bin in ZIP, found %s\n' "$bin_count" >&2
        return 1
    fi
    out_bin="${out_dir}/${target_member}"
    if [ -L "$out_bin" ]; then
        printf 'ERROR: Refusing symlink output path %s\n' "$out_bin" >&2
        return 1
    fi
    if ! bsdtar -xOf "$zip_path" -- "$target_member" > "$out_bin"; then
        rm -f -- "$out_bin"
        printf 'ERROR: ZIP CRC/extraction failed for %s\n' "$target_member" >&2
        return 1
    fi
    if [ ! -f "$out_bin" ] || [ -L "$out_bin" ] || [ ! -s "$out_bin" ]; then
        rm -f -- "$out_bin"
        printf 'ERROR: Extracted .bin is invalid or empty: %s\n' "$out_bin" >&2
        return 1
    fi
    printf '%s\n' "$out_bin"
}

validate_download_url() {
    kind="$1"
    url="$2"
    _SQ="'"; _DQ='"'
    case "$url" in
        -*|*..*|*\\*|*[[:space:][:cntrl:]\<\>\|]*|*"$_SQ"*|*"$_DQ"*) return 1 ;;
    esac
    case "$kind" in
        brunch)
            case "$url" in
                "https://github.com/${GITHUB_REPO}/releases/download/"*) return 0 ;;
            esac ;;
        recovery)
            case "$url" in
                "https://dl.google.com/dl/edgedl/chromeos/recovery/"*) return 0 ;;
            esac ;;
    esac
    return 1
}

DL_TMP_FILE=""
download_with_progress() {
    dl_url="$1"
    dl_dst="$2"
    dl_label="${3:-file}"

    case "$dl_url" in
        https://*) ;;
        *)
            printf 'ERROR: Refusing non-HTTPS download URL for %s.\n' "$dl_label"
            return 1
            ;;
    esac
    case "$dl_url" in
        -*|*[[:space:]]*)
            printf 'ERROR: Invalid download URL for %s.\n' "$dl_label"
            return 1
            ;;
    esac

    if [ -L "$dl_dst" ]; then
        printf 'ERROR: Refusing symlink download destination: %s\n' "$dl_dst"
        return 1
    fi

    dl_tmp_dir=$(dirname -- "$dl_dst")
    if [ ! -d "$dl_tmp_dir" ] || [ -L "$dl_tmp_dir" ]; then
        printf 'ERROR: Invalid download directory: %s\n' "$dl_tmp_dir"
        return 1
    fi

    DL_TMP_FILE=$(mktemp "${dl_tmp_dir}/.dl.XXXXXX")
    chmod 0600 "$DL_TMP_FILE"

    dl_rc=0
    for transport in '' '--http1.1'; do
        dl_rc=0
        fetch_https ${transport:+"$transport"} --connect-timeout 15 --speed-limit 10240 \
            --speed-time 60 --max-time 7200 -fLsS \
            -- "$dl_url" > "$DL_TMP_FILE" || dl_rc=$?
        case "$dl_rc" in 16|18|56|92) continue ;; *) break ;; esac
    done
    if [ "$dl_rc" -ne 0 ] || [ ! -s "$DL_TMP_FILE" ]; then
        rm -f -- "$DL_TMP_FILE"
        echo "Download failed: $dl_label (curl $dl_rc)" >&2
        return 1
    fi
    mv -fT "$DL_TMP_FILE" "$dl_dst" || return 1
    DL_TMP_FILE=""
    printf 'Downloaded %s (%s bytes)\n' "$dl_label" "$(stat -c %s "$dl_dst")"
}

UPDATER_EOF
    for helper in packages/rex-assets.inc lib/camera-compat.inc lib/preview.inc lib/slot.inc; do
        cat "$SCRIPT_DIR/$helper" >> "$TMP_FILE" || return 1
    done
    cat << 'UPDATER_EOF' >> "$TMP_FILE" || return 1
tree_unmounted() {
    BRUNCH_CLEAN_DIR="$1" awk '
        {
            path=$5
            gsub(/\\040/, " ", path)
            gsub(/\\011/, "\t", path)
            gsub(/\\012/, "\n", path)
            gsub(/\\134/, "\\\\", path)
            dir=ENVIRON["BRUNCH_CLEAN_DIR"]
            if (path==dir || index(path,dir "/")==1) mounted=1
        }
        END { exit mounted ? 1 : 0 }
    ' /proc/self/mountinfo
}

remove_rex_workspace() (
    dir=$1
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ "$(stat -c %u:%a "$dir")" = 0:700 ] || return 1
    if mountpoint -q "$dir/root"; then
        source=$(findmnt -nro SOURCE --mountpoint "$dir/root") || return 1
        case "$source" in /dev/loop[0-9]*) ;; *) return 1 ;; esac
        backing=$(losetup --list --raw --noheadings --output BACK-FILE -- "$source") || return 1
        case "$backing" in "$dir"/*.bin) ;; *) return 1 ;; esac
        umount "$dir/root" || return 1
    fi
    tree_unmounted "$dir" || return 1
    rm -rf -- "$dir"
)

rex_recovery_record() (
    catalog=$1
    version=$2
    milestone=$3
    record=$(parse_recovery_sources "$catalog" rex "$CROS_CHANNEL" "$milestone" "$version") || {
        if [ "$version:$milestone:$CROS_CHANNEL" = 16868.37.0:158:stable ]; then
            printf '%s|%s|%s|%s\n' \
                'https://dl.google.com/dl/edgedl/chromeos/recovery/chromeos_16868.37.0_rex_recovery_stable-channel_RexMPKeys-v8.bin.zip' \
                ce552b11563c2329cd4118a252d0984a01e30d5e53a262b168673f8d41d63571 2360258782 4621054464
            exit 0
        fi
        echo "Google has no matching rex $version recovery for $CROS_CHANNEL" >&2; exit 1;
    }
    IFS='|' read -r source url platform digest zip_size image_size <<REX_RECORD
$record
REX_RECORD
    [ "$source" = recovery2.json ] && [ "$platform" = "$version" ] || {
        echo "No matching rex recovery for $version" >&2; exit 1;
    }
    validate_download_url recovery "$url" || exit 1
    case "$url" in https://dl.google.com/dl/edgedl/chromeos/recovery/chromeos_${version}_rex_recovery_*.bin.zip) ;; *) exit 1 ;; esac
    printf '%s\n' "$digest" | grep -Eq '^[0-9a-fA-F]{40}$' || exit 1
    case "$zip_size:$image_size" in *[!0-9:]*|:*|*:) exit 1 ;; esac
    [ "$zip_size" -gt 0 ] && [ "$image_size" -gt 0 ] || exit 1
    printf '%s|%s|%s|%s\n' "$url" "$digest" "$zip_size" "$image_size"
)

camera_bundle_ok() (
    base=$1
    [ -d "$base" ] && [ ! -L "$base" ] &&
        grep -Fqx "DONOR_PLATFORM=$2" "$base/donor_meta.env" &&
        grep -Eq '^DONOR_BOARD=rex(-signed-.*)?$' "$base/donor_meta.env" || exit 1
    for f in camera/usr/bin/cros_camera_service camera/usr/lib64/libcros_camera.so \
        camera/usr/share/cros-camera/g3_libs.squash dlc_entries/ml-core-dlc.entry; do
        [ -s "$base/$f" ] && [ -f "$base/$f" ] && [ ! -L "$base/$f" ] || exit 1
    done
)

stage_rex_camera() (
    src=$1
    out=$2
    version=$3
    milestone=$4
    rex_valid_version "$version" || exit 1
    case "$milestone" in ''|*[!0-9]*) exit 1 ;; esac
    mkdir -m 0700 "$out" || exit 1
    mkdir -p "$out/dlc_entries" "$out/camera" || exit 1
    printf 'DONOR_BOARD=rex\nDONOR_MILESTONE=%s\nDONOR_PLATFORM=%s\n' "$milestone" "$version" > "$out/donor_meta.env" || exit 1
    cd "$src" || exit 1
    for f in usr/bin/cros_camera_service usr/lib64/libcros_camera*.so \
        usr/lib64/libcros_ml_core*.so* usr/share/cros-camera/g3_libs.squash \
        usr/share/cros-camera/ml_models/* etc/camera/effects_config.json; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        case "$f" in
            usr/lib64/libcros_camera.so|usr/lib64/libcros_camera_device_config.so|usr/lib64/libcros_camera_android_deps.so|usr/lib64/libcros_camera_effects*.so) ;;
            usr/lib64/libcros_camera*) continue ;;
        esac
        mkdir -p "$out/camera/${f%/*}" && cp -p "$f" "$out/camera/$f" || exit 1
    done
    LC_ALL=C grep -aqF 'Service built with effects' "$out/camera/usr/lib64/libcros_camera.so" || exit 1
    dlc_metadata_util --metadata_dir="$src/opt/google/dlc" --list > "$out/list" || exit 1
    jq -r '.[] | select(test("^(ml-core-dlc$|timeofday-dlc$|translate-|ml-dlc-)"))' "$out/list" > "$out/ids" || exit 1
    while IFS= read -r id; do
        case "$id" in *[!A-Za-z0-9._-]*) continue ;; esac
        dlc_metadata_util --metadata_dir="$src/opt/google/dlc" --get --id="$id" > "$out/entry" || exit 1
        if grep -Eq '"scaled"[[:space:]]*:[[:space:]]*true' "$out/entry"; then
            mv "$out/entry" "$out/dlc_entries/$id.entry" || exit 1
        fi
    done < "$out/ids" || exit 1
    rm -f -- "$out/list" "$out/ids" "$out/entry"
    camera_bundle_ok "$out" "$version" && camera_recipe "$out" "$WORK_DIR"
)

verify_png_ihdr() {
    png_file="$1"
    [ -f "$png_file" ] && [ ! -L "$png_file" ] || return 1

    dims=$(od -v -An -tu1 -N 24 -- "$png_file" 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function be32(o) { return ((b[o]*256 + b[o+1])*256 + b[o+2])*256 + b[o+3] }
        END {
            if (n < 24) exit 1
            if (b[0]!=137 || b[1]!=80 || b[2]!=78 || b[3]!=71 || b[4]!=13 || b[5]!=10 || b[6]!=26 || b[7]!=10) exit 1
            if (be32(8) != 13 || b[12]!=73 || b[13]!=72 || b[14]!=68 || b[15]!=82) exit 1
            w = be32(16); h = be32(20)
            if (w < 1 || w > 8192 || h < 1 || h > 8192) exit 1
            printf "%dx%d\n", w, h
        }
    ') || return 1

    iend_hex=$(tail -c 12 -- "$png_file" 2>/dev/null | od -v -An -tx1 | tr -d ' \t\r\n')
    case "$iend_hex" in
        0000000049454e44ae426082)
            printf '%s\n' "$dims"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}
stage_rex_extras() (
    src=$1
    out=$2
    version=$3
    milestone=$4
    assets=$src/usr/share/chromeos-assets
    anim=$assets/animated_splash_screen
    for scale in 100 200; do
        rel=images_${scale}_percent
        frames=$anim/splash_${scale}_percent
        [ -d "$frames" ] || frames=$assets/$rel
        mkdir -p "$out/splash/$rel" || exit 1
        for frame in "$frames"/boot_splash_frame*.png; do
            verify_png_ihdr "$frame" >/dev/null && cp "$frame" "$out/splash/$rel/" || exit 1
        done
    done
    for item in "$assets/splash_background" "$anim/splash_animation.json" "$anim/booting_animation.json" "$anim/oobe_wallpaper.jpg"; do
        [ -s "$item" ] && [ ! -L "$item" ] || continue
        cp "$item" "$out/splash/" || exit 1
    done
    jq -e 'type=="object"' "$out/splash/splash_animation.json" >/dev/null || exit 1
    board=$(get_lsb_val "$src/etc/lsb-release" CHROMEOS_RELEASE_BOARD '')
    case "$board" in ''|*[!a-zA-Z0-9_-]*) exit 1 ;; esac
    for entry in "$out"/dlc_entries/*.entry; do
        id=${entry##*/}; id=${id%.entry}
        jq -e --arg id "$id" '.manifest.id==$id' "$entry" >/dev/null || exit 1
        jq -e '.manifest|.scaled and ."preload-allowed" and (has("artifacts-meta")|not)' "$entry" >/dev/null || continue
        hash=$(jq -er '.manifest."image-sha256-hash"|select(test("^[a-f0-9]{64}$"))' "$entry") || exit 1
        size=$(jq -er '.manifest.size|tonumber|select(.>0)' "$entry") || exit 1
        dir=$out/dlc_images/$id/package
        mkdir -p "$dir" || exit 1
        img=$dir/dlc.img
        candidate=$src/var/cache/dlc-images/$id/package/dlc.img
        if [ -s "$candidate" ] && [ ! -L "$candidate" ] && [ "$(sha256sum < "$candidate")" = "$hash  -" ]; then
            cp "$candidate" "$img" || exit 1
        else
            url="https://edgedl.me.gvt1.com/edgedl/dlc/$board-release/R$milestone-$version/dlc-scaled/$id/package/dlc.img"
            download_with_progress "$url" "$img" "$id" || exit 1
        fi
        [ "$(stat -c %s "$img")" = "$size" ] && [ "$(sha256sum < "$img")" = "$hash  -" ] || exit 1
    done
    rex_check_tree "$out" "$version" "$out/splash" || exit 1
    cd "$out" || exit 1
    find . -type f > "$WORK_DIR/unsorted" && LC_ALL=C sort "$WORK_DIR/unsorted" > "$WORK_DIR/files" || exit 1
    while IFS= read -r file; do sha256sum "$file" || exit 1; done < "$WORK_DIR/files" > CONTENTS.sha256
    rex_sealed .
)
publish_bundle() (
    v=$1
    p=$2/packages
    [ ! -L "$p" ] && [ -d "$p" ] && rex_valid_version "$v" || exit 1
    [ -z "${LOCAL_DONOR:-}" ] && has_cached_rex "$v" "$2" && exit 0
    src=$WORK_DIR/rex-camera
    rex_check_tree "$src" "$v" "$src/splash" && rex_sealed "$src" || exit 1
    camera_recipe "$src" "$WORK_DIR" || exit 1
    need=$(du -sk "$src" | awk '{print $1}')
    free=$(df -Pk "$p" | awk 'END{print $4}')
    reuse=$(rex_bundle "$p" "$SYS_PLATFORM_VER") || reuse=
    if [ -n "$reuse" ]; then
        need=4096
        while read -r sum rel; do
            rel=${rel#./}
            old=$reuse/$rel
            if [ -f "$old" ] && [ ! -L "$old" ] && [ "$(sha256sum < "$old")" = "$sum  -" ]; then continue; fi
            bytes=$(stat -c %s "$src/$rel") || exit 1
            need=$((need+(bytes+4095)/4096*4))
        done < "$src/CONTENTS.sha256"
    fi
    echo "Incremental ROOT-C need $need KiB plus 8192 KiB reserve, free $free KiB"
    [ "$free" -ge "$((need+8192))" ] || { echo "Not enough space on ROOT-C for $v" >&2; exit 1; }
    stage=$(mktemp -d "$p/.rex-stage-$v-XXXXXXXX") || exit 1
    tmp=
    trap 'if [ -n "$stage" ]; then rm -rf -- "$stage"; fi; if [ -n "$tmp" ]; then rm -f -- "$tmp"; fi' EXIT
    trap 'exit 1' INT TERM HUP
    if [ -z "$reuse" ]; then
        cp -a "$src/." "$stage/" || exit 1
    else
        while read -r sum rel; do
            rel=${rel#./}
            old=$reuse/$rel
            file=$stage/$rel
            mkdir -p "${file%/*}" || exit 1
            if [ -f "$old" ] && [ ! -L "$old" ] && [ "$(sha256sum < "$old")" = "$sum  -" ]; then
                ln -T -- "$old" "$file" || exit 1
            else
                cp -p "$src/$rel" "$file" || exit 1
            fi
        done < "$src/CONTENTS.sha256"
        cp "$src/CONTENTS.sha256" "$stage/" || exit 1
    fi
    rex_sealed "$stage" || exit 1
    token=${stage##*-}
    dest=$p/rex-bundle-$v-$token
    ptr=$p/rex-current-$v
    [ ! -e "$dest" ] && [ ! -L "$dest" ] && [ ! -L "$ptr" ] || exit 1
    tmp=$(mktemp "$p/.ptr.XXXXXXXX") || exit 1
    printf '%s\n' "$token" > "$tmp" || exit 1
    mv -T "$stage" "$dest" || exit 1
    stage=
    sync -f "$dest" && mv -fT "$tmp" "$ptr" && sync -f "$p" || exit 1
    tmp=
    rex_bundle "$p" "$v" >/dev/null
)

rex_space_available() (
    dir=$1
    zip=$2
    image_bytes=$3
    for bytes in "$zip" "$image_bytes"; do
        case "$bytes" in ''|*[!0-9]*|0?*) exit 1 ;; esac
        [ "${#bytes}" -le 12 ] || exit 1
    done
    [ "$image_bytes" -gt 0 ] || exit 1
    needed=$(( (zip + image_bytes + 1023) / 1024 + 393216 ))
    free=$(df -Pk "$dir" | awk 'END { print $4 }')
    case "$free" in ''|*[!0-9]*) echo "Cannot determine free space for Rex" >&2; exit 1 ;; esac
    printf 'Rex staging         : %s MiB free (need %s MiB before OS streaming)\n' \
        "$((free / 1024))" "$(((needed + 1023) / 1024))"
    [ "$free" -ge "$needed" ] || { echo "Insufficient stateful space for Rex staging" >&2; exit 1; }
)

check_rex_download() (
    record=$(rex_recovery_record "$1" "$2" "$3") || exit 1
    IFS='|' read -r url digest zip_size image_size <<REX_PLAN
$record
REX_PLAN
    echo "Rex source          : exact recovery metadata for $2."
    rex_space_available /mnt/stateful_partition "$zip_size" "$image_size"
)

download_rex_archive() (
    set -eu
    umask 077
    tmp=$(mktemp -d "$STATE_DIR/.rex.XXXXXXXX")
    cleanup_rex() {
        remove_rex_workspace "$tmp" || {
            echo "Could not clean rex workspace $tmp" >&2
            exit 1
        }
    }
    trap cleanup_rex EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -m 0700 "$tmp/root" "$tmp/assets"
    version=$1
    milestone=$2
    output=$3
    if [ -n "${LOCAL_DONOR:-}" ]; then
        image=$tmp/local.bin
        bytes=$(stat -c %s "$LOCAL_DONOR") || exit 1
        rex_space_available "$tmp" 0 "$bytes" || exit 1
        cp --sparse=always -- "$LOCAL_DONOR" "$image" || exit 1
    else
    catalog=${RECOVERY_JSON_FILE:-}
    if [ ! -s "$catalog" ]; then
        catalog="$tmp/recovery.json"
        download_with_progress https://dl.google.com/dl/edgedl/chromeos/recovery/recovery2.json "$catalog" 'Google recovery catalog' || exit 1
    fi
    record=$(rex_recovery_record "$catalog" "$version" "$milestone") || exit 1
    IFS='|' read -r url digest zip_size image_size <<REX_DOWNLOAD
$record
REX_DOWNLOAD
    rex_space_available "$tmp" "$zip_size" "$image_size" || exit 1
    download_with_progress "$url" "$tmp/rex.zip" "rex $version" || exit 1
    [ "$(stat -c %s "$tmp/rex.zip")" = "$zip_size" ] || exit 1
    case "${#digest}" in
        40) checker=sha1sum ;;
        64) checker=sha256sum ;;
        *) exit 1 ;;
    esac
    printf '%s  %s\n' "$digest" "$tmp/rex.zip" | "$checker" -c - || exit 1
    image=$(extract_recovery_bin "$tmp/rex.zip" "$tmp") || exit 1
    [ "$(stat -c %s "$image")" = "$image_size" ] || exit 1
    rm -- "$tmp/rex.zip"
    fi
    [ "$(cgpt show -i 3 -l "$image")" = ROOT-A ] || exit 1
    start=$(cgpt show -i 3 -b "$image"); sectors=$(cgpt show -i 3 -s "$image")
    [ "$start" -gt 0 ] && [ "$sectors" -gt 0 ] || exit 1
    mount -o "ro,loop,nosuid,nodev,noexec,offset=$((start*512)),sizelimit=$((sectors*512))" "$image" "$tmp/root" || exit 1
    case "$(get_lsb_val "$tmp/root/etc/lsb-release" CHROMEOS_RELEASE_BOARD '')" in rex|rex-signed-*) ;; *) exit 1 ;; esac
    [ "$(get_lsb_val "$tmp/root/etc/lsb-release" CHROMEOS_RELEASE_VERSION '')" = "$version" ] || exit 1
    stage_rex_camera "$tmp/root" "$WORK_DIR/rex-camera" "$version" "$milestone" || exit 1
    rex_stage_assets "$tmp/root" "$tmp/assets" || exit 1
    tar -czf "$output" -C "$tmp/assets" etc usr || exit 1
    ln "$output" "$WORK_DIR/rex-camera/npu.tar.gz" || exit 1
    stage_rex_extras "$tmp/root" "$WORK_DIR/rex-camera" "$version" "$milestone" || exit 1
)

with_framework() (
    mode=$1
    shift
    dev=$(cgpt find -1 -l ROOT-C "$(rootdev -d)") || exit 1
    [ -b "$dev" ] || exit 1
    existing=$(findmnt -rn -S "$dev" -o TARGET,FSROOT | awk '$2=="/" {print $1; exit}')
    if [ -n "$existing" ]; then
        [ "$(findmnt -nr --mountpoint "$existing" -o MAJ:MIN)" = "$(lsblk -dnro MAJ:MIN "$dev")" ] || exit 1
        if [ "$mode" = rw ]; then
            case ",$(findmnt -nr --mountpoint "$existing" -o OPTIONS)," in *,rw,*) ;; *) exit 1 ;; esac
        fi
        "$@" "$existing"
        exit $?
    fi
    ! mountpoint -q "$MNT_CHECK" || exit 1
    if [ "$mode" = ro ]; then mode=ro,noload; fi
    mount -o "$mode,nosuid,nodev,noexec" "$dev" "$MNT_CHECK" || exit 1
    trap 'umount "$MNT_CHECK" || exit 1' EXIT
    trap 'exit 1' INT TERM
    "$@" "$MNT_CHECK"
)


no_pending() { [ ! -e "$1/.brunch-update" ]; }
has_cached_rex() (
    bundle=$(rex_bundle "$2/packages" "$1") && camera_recipe "$bundle" "$WORK_DIR"
)
preflight() (
    c=$1
    framework_ok "$c" || exit 1
    free=$(df -Pk "$c" | awk 'END{print $4}')
    if [ -e "$c/.brunch-update" ]; then echo "Pending boot transaction detected. Check .brunch-update before updating."; fi
    echo "ROOT-C $free KiB free. Actual incremental size checked before publication."
    [ "$free" -ge 12288 ] || { echo 'Insufficient space for ROOT-C transaction.' >&2; exit 1; }
)
hold_donor() (
    c=$1
    state=$c/.brunch-update
    [ ! -L "$state" ] || exit 1
    [ ! -e "$c/.brunch-copy" ] || exit 1
    if [ -e "$state" ]; then
        [ -f "$state" ] || exit 1
        case "$(cat "$state")" in
            donor) exit 0 ;;
            ready\ *) [ -s "$c/.brunch-failure" ] && [ "$REX_ONLY" = false ] || { echo "Pending rebuild. Boot or recover first." >&2; exit 1; }
                write_state "$c" donor; exit $? ;;
            *) [ "$REX_ONLY" = false ] && [ "$DO_UPDATE_CROS" = true ] || exit 1
               # Retain an existing hold until the new base write starts.
               exit 0 ;;
        esac
    fi
    write_state "$c" donor
)
running_complete() (
    v=$1
    c=$2
    rex_assets_current / "$v" || exit 1
    d=$(rex_bundle "$c/packages" "$v") || exit 1
    w=$(mktemp -d "$WORK_DIR/verify.XXXXXXXX") || exit 1
    trap 'rm -rf "$w"' EXIT
    prepare_camera_pair "$d/camera/usr/bin/cros_camera_service" "$d/camera/usr/lib64/libcros_camera.so" "$w" &&
        prepare_preview /opt/google/chrome/resources.pak "$c/patches/packages/timeofday.gz" "$w" &&
        [ ! -e "$w/personalization.pak" ] || exit 1
    for f in usr/bin/cros_camera_service usr/lib64/libcros_camera.so; do
        [ "$(sha256sum < "/$f")" = "$(sha256sum < "$w/${f##*/}")" ] || exit 1
    done
    for key in TimeOfDayWallpaper TimeOfDayScreenSaver CameraEffectsSupportedByHardware; do
        grep -qF "$key" /etc/chrome_dev.conf || exit 1
    done
    img=$d/dlc_images/timeofday-dlc/package/dlc.img
    [ "$(sha256sum < "$img")" = "$(sha256sum < /usr/share/brunch/preload/timeofday-dlc/dlc.img)" ] || exit 1
    dlc_metadata_util --metadata_dir=/opt/google/dlc --get --id=timeofday-dlc > "$w/dlc" || exit 1
    [ "$(jq -er '.manifest."image-sha256-hash"' "$w/dlc")  -" = "$(sha256sum < "$img")" ] || exit 1
    splash=$d/splash
    [ -d "$splash" ] || splash=$c/packages/cbplus-bootsplash
    assets=/usr/share/chromeos-assets
    for scale in 100 200; do
        for src in "$splash/images_${scale}_percent"/boot_splash_frame*.png; do
            for dst in "$assets/images_${scale}_percent" "$assets/animated_splash_screen/splash_${scale}_percent"; do
                [ "$(sha256sum < "$src")" = "$(sha256sum < "$dst/${src##*/}")" ] || exit 1
            done
        done
    done
    for f in splash_animation.json booting_animation.json oobe_wallpaper.jpg splash_background; do
        [ -f "$splash/$f" ] || continue
        dst=$assets/animated_splash_screen/$f
        [ "$f" != splash_background ] || dst=$assets/$f
        [ "$(sha256sum < "$splash/$f")" = "$(sha256sum < "$dst")" ] || exit 1
    done
)

prepare_rex_archive() (
    version=$1; milestone=$2; output=$3
    rex_valid_version "$version" || exit 1
    assets=$WORK_DIR/rex-assets
    mkdir -m 0700 "$assets" || exit 1
    download_rex_archive "$version" "$milestone" "$output" || exit 1
    tar -xzf "$output" -C "$assets" && rex_assets_present "$assets" || exit 1
)

plan_components() {
    DO_UPDATE_CROS=false
    if [ "$CROS_IS_NEWER" = true ] && [ "$BRUNCH_MILESTONE" = "$RECORDED_BRUNCH_MILESTONE" ]; then
        DO_UPDATE_CROS=true
    fi
    REX_TARGET=$SYS_PLATFORM_VER
    REX_MILESTONE=$SYS_MILESTONE
    if [ "$DO_UPDATE_CROS" = true ]; then
        REX_TARGET=$LATEST_CROS_PLATFORM_VER
        REX_MILESTONE=$BRUNCH_MILESTONE
    fi
}

report_rex_plan() {
    if [ "$CROS_BOARD" != volteer ]; then return 0; fi
    if [ "$REX_TARGET" = "$SYS_PLATFORM_VER" ] && rex_assets_current / "$REX_TARGET"; then
        echo "Rex libraries       : $REX_TARGET verified on running ChromeOS; skip installation."
    elif [ "$REX_TARGET" = "$SYS_PLATFORM_VER" ]; then
        echo "Rex libraries       : install or verify unversioned libraries for ChromeOS $REX_TARGET."
    else
        echo "Rex libraries       : stage $REX_TARGET for the new ChromeOS root on reboot."
    fi
}

if [ "${BRUNCH_UPDATER_LIB_ONLY:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

DRY_RUN=false
REX_ONLY=false
LOCAL_DONOR=
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            printf 'Usage: update [-h|--help] [--rex-lib|--rex-libs] [--check|--dry-run]\n'
            printf 'Hardened Brunch/ChromeOS manual updater (%s / %s / %s).\n' "$GITHUB_REPO" "$CROS_BOARD" "$CROS_CHANNEL"
            exit 0
            ;;
        --rex-lib|--rex-libs) REX_ONLY=true ;;
        --donor=*)
            LOCAL_DONOR=${1#--donor=}
            [ -f "$LOCAL_DONOR" ] && [ ! -L "$LOCAL_DONOR" ] || exit 1
            LOCAL_DONOR=$(readlink -f "$LOCAL_DONOR") || exit 1
            REX_ONLY=true ;;
        --check|--dry-run)
            DRY_RUN=true
            ;;
        *)
            printf 'ERROR: Unknown option: %s\n' "$1" >&2
            printf 'Usage: update [-h|--help] [--rex-lib|--rex-libs] [--check|--dry-run]\n' >&2
            exit 1
            ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    printf 'ERROR: This updater must be run as root.\n' >&2
    exit 1
fi

umask 077
trusted_parent_path() (
    path=$1
    case "$path" in /|*/) return 1 ;; /*) ;; *) return 1 ;; esac
    [ "$(realpath -m -- "$path")" = "$path" ] || return 1
    parent=${path%/*}
    while [ -n "$parent" ]; do
        if [ -e "$parent" ]; then
            [ -d "$parent" ] && [ ! -L "$parent" ] || return 1
            [ "$(stat -c %u -- "$parent")" = 0 ] || return 1
            mode=$(stat -c %a -- "$parent") || return 1
            [ "$((0$mode & 022))" -eq 0 ] || return 1
        fi
        parent=${parent%/*}
    done
)
if ! trusted_parent_path "$STATE_DIR" || ! trusted_parent_path "$LOCK_FILE"; then
    echo 'Updater state and lock require canonical paths in root-controlled directories.' >&2
    exit 1
fi
for guard_path in "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK" "$LOCK_FILE" "$LOG_FILE" "$STATE_FILE"; do
    if [ -L "$guard_path" ]; then
        printf 'ERROR: Refusing symlink path: %s\n' "$guard_path" >&2
        exit 1
    fi
done
for req_dir in "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK"; do
    if [ -e "$req_dir" ]; then
        if [ ! -d "$req_dir" ]; then
            printf 'ERROR: Expected directory at %s\n' "$req_dir" >&2
            exit 1
        fi
        st_uid=$(stat -c '%u' -- "$req_dir" 2>/dev/null || printf '')
        if [ "$st_uid" != "0" ]; then
            printf 'ERROR: Untrusted owner (%s) on %s\n' "$st_uid" "$req_dir" >&2
            exit 1
        fi
    fi
done

if [ "$DRY_RUN" = true ]; then
    WORK_DIR=$(mktemp -d /run/brunch-check.XXXXXXXX) || exit 1
    trap 'rmdir "$WORK_DIR"' EXIT
    MNT_CHECK=$WORK_DIR/mount
    echo 'Read-only check. Temporary metadata in /run only. No staging, repair, logging or activation.'
else
slot_lock || exit 1
mkdir -p "$STATE_DIR"
chown 0:0 "$STATE_DIR"
chmod 0700 "$STATE_DIR"
mkdir -p "$WORK_DIR" "$MNT_CHECK"
chown 0:0 "$WORK_DIR" "$MNT_CHECK"
chmod 0700 "$WORK_DIR" "$MNT_CHECK"
: >> "$LOG_FILE"
chmod 0600 "$LOG_FILE" 2>/dev/null || true

exec 9>> "$LOCK_FILE"
chmod 0600 "$LOCK_FILE" 2>/dev/null || true
if ! flock -n 9; then
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] Updater is already running. Exiting."
    printf '%s\n' "$msg" >> "$LOG_FILE"
    [ -t 1 ] && printf '%s\n' "$msg"
    exit 0
fi
for stale in "$STATE_DIR"/.fifo.??????; do
    [ -d "$stale" ] && [ ! -L "$stale" ] || continue
    [ "$(stat -c %u:%a "$stale")" = 0:700 ] && tree_unmounted "$stale" || exit 1
    if [ -p "$stale/log.fifo" ] && [ ! -L "$stale/log.fifo" ]; then rm -f -- "$stale/log.fifo"; fi
    rmdir -- "$stale" || exit 1
done

for stale in "$STATE_DIR"/.rex.????????; do
    [ -e "$stale" ] || continue
    case "${stale##*/.rex.}" in *[!a-zA-Z0-9]*) continue ;; esac
    remove_rex_workspace "$stale" || { echo "Cannot clean $stale" >&2; exit 1; }
done

fi
TTY_FD=""
TEE_PID=""
FIFO_DIR=""
TMP_STATE=""

cleanup() {
    if mountpoint -q "$MNT_CHECK"; then
        echo "Retained mounted workspace: $MNT_CHECK" >&2
        exit 1
    fi
    if [ -n "${DL_TMP_FILE:-}" ]; then
        rm -f -- "$DL_TMP_FILE" 2>/dev/null || true
        DL_TMP_FILE=""
    fi
    if [ -n "${TMP_STATE:-}" ]; then
        rm -f -- "$TMP_STATE" 2>/dev/null || true
        TMP_STATE=""
    fi
    if [ -n "${TEE_PID:-}" ]; then
        exec >/dev/null 2>&1
        wait "$TEE_PID" 2>/dev/null || true
        TEE_PID=""
    fi
    if [ -n "${FIFO_DIR:-}" ]; then
        rm -rf -- "$FIFO_DIR" 2>/dev/null || true
        FIFO_DIR=""
    fi
    if [ -n "${TTY_FD:-}" ]; then
        exec 3>&- 2>/dev/null || true
        TTY_FD=""
    fi
    if [ "$DRY_RUN" = true ]; then
        case "$WORK_DIR" in /run/brunch-check.????????) ;; *) exit 1 ;; esac
        [ ! -L "$WORK_DIR" ] && tree_unmounted "$WORK_DIR" && rm -rf -- "$WORK_DIR" || exit 1
    elif [ -n "${WORK_DIR:-}" ] && [ ! -L "$WORK_DIR" ] && tree_unmounted "$WORK_DIR"; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
        mkdir -p "$WORK_DIR" 2>/dev/null || true
        chmod 0700 "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'exit 129' HUP
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM
if [ "$DRY_RUN" = true ]; then mkdir -m 0700 "$MNT_CHECK" || exit 1; fi

if [ -t 2 ]; then
    exec 3>&2
    TTY_FD=3
elif [ -t 1 ]; then
    exec 3>&1
    TTY_FD=3
fi

if [ "$DRY_RUN" = true ]; then
    :
elif { [ -t 1 ] || [ "$REX_ONLY" = true ]; } && command -v tee >/dev/null 2>&1; then
    FIFO_DIR=$(mktemp -d "${STATE_DIR}/.fifo.XXXXXX")
    chmod 0700 "$FIFO_DIR"
    LOG_FIFO="${FIFO_DIR}/log.fifo"
    mkfifo -m 0600 "$LOG_FIFO"
    if [ -n "$TTY_FD" ]; then
        tee -a "$LOG_FILE" < "$LOG_FIFO" 3>&- 9>&- &
    else
        tee -a "$LOG_FILE" < "$LOG_FIFO" 9>&- &
    fi
    TEE_PID=$!
    exec > "$LOG_FIFO" 2>&1
else
    exec >> "$LOG_FILE" 2>&1
fi

printf '==========================================\n'
printf '[%s] Starting update check (Board: %s, Channel: %s)...\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$CROS_BOARD" "$CROS_CHANNEL"

for cmd in curl minijail0 jq dlc_metadata_util tune2fs truncate bsdtar sed awk tar cgpt rootdev sha1sum sha256sum flock mount umount df od wc dd; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf "ERROR: Required command '%s' is not installed or not in PATH.\n" "$cmd"
        exit 1
    fi
done

gc_startup_leftovers() {
    before_kb=$(df -Pk /mnt/stateful_partition | awk 'NR == 2 { print $4 }')
    before_kb=$(normalize_int "$before_kb")
    rm -f -- "${STATE_DIR}/.version_state.tmp."* 2>/dev/null || true
    if [ -d "$WORK_DIR" ] && [ ! -L "$WORK_DIR" ]; then
        for entry in "$WORK_DIR"/* "$WORK_DIR"/.*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            ebase=$(basename -- "$entry")
            case "$ebase" in
                .|..) continue ;;
                brunch_latest.tar.gz|recovery.bin.zip)
                    if [ -L "$entry" ] || [ ! -f "$entry" ]; then
                        rm -rf -- "$entry" 2>/dev/null || true
                    fi
                    ;;
                *)
                    rm -rf -- "$entry" 2>/dev/null || true
                    ;;
            esac
        done
    fi
    after_kb=$(df -Pk /mnt/stateful_partition | awk 'NR == 2 { print $4 }')
    after_kb=$(normalize_int "$after_kb")
    if [ "$after_kb" -gt "$before_kb" ]; then
        reclaimed_mb=$(( (after_kb - before_kb) / 1024 ))
        if [ "$reclaimed_mb" -gt 0 ]; then
            printf 'Startup GC          : Reclaimed %s MB of stale temporary files.\n' "$reclaimed_mb"
        else
            printf 'Startup GC          : Reclaimed %s KB of stale temporary files.\n' "$((after_kb - before_kb))"
        fi
    fi
}

tree_unmounted "$WORK_DIR" || { echo "Unexpected mount in $WORK_DIR" >&2; exit 1; }
if [ "$DRY_RUN" != true ]; then gc_startup_leftovers; fi

SYS_MILESTONE=$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_CHROME_MILESTONE" "0")
SYS_PLATFORM_VER=$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_VERSION" "0.0.0")
SYS_BRUNCH_RAW=$(tr -d '\r\n' < /etc/brunch_version 2>/dev/null || printf 'none')

SYS_PARSED=$(parse_brunch_info "$SYS_BRUNCH_RAW")
SYS_BRUNCH_MILESTONE=$(normalize_int "${SYS_PARSED%%|*}")
SYS_BRUNCH_DATE=$(normalize_int "${SYS_PARSED#*|}")
if [ "$CROS_BOARD" = volteer ]; then with_framework ro preflight || exit 1; fi
if [ "$REX_ONLY" = true ]; then
    [ "$CROS_BOARD" = volteer ] || { echo 'Standalone rex provisioning requires volteer.' >&2; exit 1; }
    REX_TARGET=$SYS_PLATFORM_VER
    report_rex_plan
    if [ -z "$LOCAL_DONOR" ] && with_framework ro has_cached_rex "$REX_TARGET"; then
        echo 'Complete matching donor cache verified.'
        if with_framework ro running_complete "$REX_TARGET"; then
            echo "Running camera, ML, splash, Time of Day preload and configured features match."
            if with_framework ro no_pending; then exit 0; fi
        fi
        echo 'Plan: reconcile the complete bundle in a verified offline rebuild.'
    else
        echo 'Full donor refresh required for camera, ML, DLC and boot assets.'
        if [ "$DRY_RUN" = true ]; then
            if [ -n "$LOCAL_DONOR" ]; then
                bytes=$(stat -c %s "$LOCAL_DONOR") || exit 1
                [ "$(cgpt show -i 3 -l "$LOCAL_DONOR")" = ROOT-A ] || { echo 'Invalid donor partition layout' >&2; exit 1; }
                echo 'Local donor layout only. Board and release will be verified during staging.'
                rex_space_available /mnt/stateful_partition 0 "$bytes" || exit 1
            else
                catalog=$WORK_DIR/recovery.json
                fetch_https --connect-timeout 15 --max-time 45 --max-filesize 33554432 -fsSL -- \
                    https://dl.google.com/dl/edgedl/chromeos/recovery/recovery2.json > "$catalog" || exit 1
                check_rex_download "$catalog" "$REX_TARGET" "$SYS_MILESTONE" || exit 1
            fi
        fi
    fi
    [ "$DRY_RUN" != true ] || exit 0
    if [ -n "$LOCAL_DONOR" ] || ! with_framework ro has_cached_rex "$REX_TARGET"; then
        prepare_rex_archive "$REX_TARGET" "$SYS_MILESTONE" "$WORK_DIR/rex-libs.tar.gz"
    fi
    with_framework rw hold_donor
    with_framework rw publish_bundle "$REX_TARGET"
    /usr/sbin/chromeos-update --activate-only
    echo "Rex bundle verified. Reboot to apply camera, ML, splash and DLC assets."
    exit 0
fi

RECORDED_CROS_MILESTONE=""
RECORDED_CROS_PLATFORM_VERSION=""
RECORDED_BRUNCH_RELEASE=""
RECORDED_BRUNCH_MILESTONE=""
RECORDED_BRUNCH_DATE=""

load_state_file "$STATE_FILE"

if [ -z "${RECORDED_CROS_MILESTONE}" ] || [ "${RECORDED_CROS_MILESTONE}" = "0" ]; then
    RECORDED_CROS_MILESTONE="$SYS_MILESTONE"
fi
if [ -z "${RECORDED_CROS_PLATFORM_VERSION}" ] || [ "${RECORDED_CROS_PLATFORM_VERSION}" = "0.0.0" ]; then
    RECORDED_CROS_PLATFORM_VERSION="$SYS_PLATFORM_VER"
fi
RECORDED_BRUNCH_RELEASE="${RECORDED_BRUNCH_RELEASE:-$SYS_BRUNCH_RAW}"

REC_PARSED=$(parse_brunch_info "$RECORDED_BRUNCH_RELEASE")
PARSED_REC_MS=${REC_PARSED%%|*}
PARSED_REC_DATE=${REC_PARSED#*|}
if [ -z "${RECORDED_BRUNCH_MILESTONE}" ] || [ "${RECORDED_BRUNCH_MILESTONE}" = "0" ]; then
    RECORDED_BRUNCH_MILESTONE="$PARSED_REC_MS"
fi
if [ -z "${RECORDED_BRUNCH_DATE}" ] || [ "${RECORDED_BRUNCH_DATE}" = "0" ]; then
    RECORDED_BRUNCH_DATE="$PARSED_REC_DATE"
fi

RECORDED_CROS_MILESTONE=$(normalize_int "$RECORDED_CROS_MILESTONE")
RECORDED_BRUNCH_MILESTONE=$(normalize_int "$RECORDED_BRUNCH_MILESTONE")
RECORDED_BRUNCH_DATE=$(normalize_int "$RECORDED_BRUNCH_DATE")

STATE_RECONCILED=0
if [ "$SYS_MILESTONE" -gt "$RECORDED_CROS_MILESTONE" ] || \
   { [ "$SYS_MILESTONE" -eq "$RECORDED_CROS_MILESTONE" ] && is_newer_version "$SYS_PLATFORM_VER" "$RECORDED_CROS_PLATFORM_VERSION"; }; then
    RECORDED_CROS_MILESTONE="$SYS_MILESTONE"
    RECORDED_CROS_PLATFORM_VERSION="$SYS_PLATFORM_VER"
    STATE_RECONCILED=1
fi
if [ "$SYS_BRUNCH_MILESTONE" -gt "$RECORDED_BRUNCH_MILESTONE" ] || \
   { [ "$SYS_BRUNCH_MILESTONE" -eq "$RECORDED_BRUNCH_MILESTONE" ] && [ "$SYS_BRUNCH_DATE" -gt "$RECORDED_BRUNCH_DATE" ]; }; then
    RECORDED_BRUNCH_MILESTONE="$SYS_BRUNCH_MILESTONE"
    RECORDED_BRUNCH_DATE="$SYS_BRUNCH_DATE"
    RECORDED_BRUNCH_RELEASE="$SYS_BRUNCH_RAW"
    STATE_RECONCILED=1
fi
if is_newer_version "$RECORDED_CROS_PLATFORM_VERSION" "$SYS_PLATFORM_VER" ||
   [ "$RECORDED_BRUNCH_MILESTONE" -gt "$SYS_BRUNCH_MILESTONE" ] ||
   { [ "$RECORDED_BRUNCH_MILESTONE" = "$SYS_BRUNCH_MILESTONE" ] && [ "$RECORDED_BRUNCH_DATE" -gt "$SYS_BRUNCH_DATE" ]; }; then
    state_disk=$(rootdev -d)
    a=$(cgpt find -1 -n -l KERN-A "$state_disk")
    b=$(cgpt find -1 -n -l KERN-B "$state_disk")
    if [ "$(cgpt show -i "$b" -P "$state_disk")" -lt "$(cgpt show -i "$a" -P "$state_disk")" ]; then
        RECORDED_CROS_PLATFORM_VERSION=$SYS_PLATFORM_VER
        RECORDED_CROS_MILESTONE=$SYS_MILESTONE
        RECORDED_BRUNCH_MILESTONE=$SYS_BRUNCH_MILESTONE
        RECORDED_BRUNCH_DATE=$SYS_BRUNCH_DATE
        RECORDED_BRUNCH_RELEASE=$SYS_BRUNCH_RAW
        STATE_RECONCILED=1
    fi
fi
if [ "$STATE_RECONCILED" -eq 1 ] && [ "$DRY_RUN" != true ]; then
    TMP_STATE=$(mktemp "${STATE_DIR}/.version_state.tmp.XXXXXX")
    cat <<EOF > "$TMP_STATE"
RECORDED_CROS_MILESTONE="$(sanitize_state_val "$RECORDED_CROS_MILESTONE")"
RECORDED_CROS_PLATFORM_VERSION="$(sanitize_state_val "$RECORDED_CROS_PLATFORM_VERSION")"
RECORDED_BRUNCH_RELEASE="$(sanitize_state_val "$RECORDED_BRUNCH_RELEASE")"
RECORDED_BRUNCH_MILESTONE="$(sanitize_state_val "$RECORDED_BRUNCH_MILESTONE")"
RECORDED_BRUNCH_DATE="$(sanitize_state_val "$RECORDED_BRUNCH_DATE")"
EOF
    chmod 0600 "$TMP_STATE"
    mv -f -- "$TMP_STATE" "$STATE_FILE"
    TMP_STATE=""
fi

printf "Installed System    : ChromeOS r%s (%s) | Brunch '%s' (r%s, Date: %s)\n" \
    "$SYS_MILESTONE" "$SYS_PLATFORM_VER" "$SYS_BRUNCH_RAW" "$SYS_BRUNCH_MILESTONE" "$SYS_BRUNCH_DATE"
printf "Recorded State      : ChromeOS r%s (%s) | Brunch '%s' (r%s, Date: %s)\n" \
    "$RECORDED_CROS_MILESTONE" "$RECORDED_CROS_PLATFORM_VERSION" "$RECORDED_BRUNCH_RELEASE" "$RECORDED_BRUNCH_MILESTONE" "$RECORDED_BRUNCH_DATE"
[ "$STATE_RECONCILED" -eq 1 ] && printf 'Reconciled State    : Using versions from the installed system.\n'

GH_API_URL="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
GH_JSON=$(fetch_https --connect-timeout 20 --max-time 60 --max-filesize 4194304 -fsSL -- "$GH_API_URL") || exit 1
parse_rc=0
BRUNCH_PARSED=$(printf '%s\n' "$GH_JSON" | parse_github_release_json) || parse_rc=$?
if [ "$parse_rc" -ne 0 ]; then
    printf 'ERROR: GitHub release metadata validation failed (rc=%s, code=%s).\n' "$parse_rc" "${BRUNCH_PARSED:-PARSE_FAILED}"
    exit 1
fi

IFS='|' read -r LATEST_BRUNCH_TAG BRUNCH_TAR_URL BRUNCH_TAR_SIZE BRUNCH_EXPECTED_SHA256 BRUNCH_COMBINED_META <<EOF
$BRUNCH_PARSED
EOF
BRUNCH_INFO=$(parse_brunch_info "$BRUNCH_COMBINED_META")
BRUNCH_MILESTONE=$(normalize_int "${BRUNCH_INFO%%|*}")
BRUNCH_DATE=$(normalize_int "${BRUNCH_INFO#*|}")
BRUNCH_TAR_SIZE=$(normalize_int "${BRUNCH_TAR_SIZE:-0}")
SYS_MILESTONE=$(normalize_int "${SYS_MILESTONE:-0}")
RECORDED_CROS_MILESTONE=$(normalize_int "${RECORDED_CROS_MILESTONE:-0}")
RECORDED_BRUNCH_MILESTONE=$(normalize_int "${RECORDED_BRUNCH_MILESTONE:-0}")
RECORDED_BRUNCH_DATE=$(normalize_int "${RECORDED_BRUNCH_DATE:-0}")

if ! validate_download_url brunch "$BRUNCH_TAR_URL"; then
    printf 'ERROR: Untrusted Brunch release URL: %s\n' "$BRUNCH_TAR_URL"
    exit 1
fi

if [ "$BRUNCH_MILESTONE" = "0" ] || [ "$BRUNCH_DATE" = "0" ]; then
    printf "ERROR: Could not extract valid milestone (rXXX) and build date (YYYYMMDD) from GitHub release '%s'.\n" "$LATEST_BRUNCH_TAG"
    exit 1
fi

printf 'Latest GitHub Brunch: %s (Target: r%s, Build Date: %s)\n' "$LATEST_BRUNCH_TAG" "$BRUNCH_MILESTONE" "$BRUNCH_DATE"
printf 'Brunch SHA-256      : %s\n' "$BRUNCH_EXPECTED_SHA256"

if [ "$BRUNCH_DATE" -gt "$SYS_BRUNCH_DATE" ] || [ "$BRUNCH_MILESTONE" != "$SYS_BRUNCH_MILESTONE" ]; then
    echo "Framework held: the single ROOT-C cannot be safely overwritten in place. Checking OS for installed milestone."
fi
BRUNCH_MILESTONE=$SYS_BRUNCH_MILESTONE
BRUNCH_DATE=$SYS_BRUNCH_DATE
RECOVERY_JSON_FILE="${WORK_DIR}/recovery2.json"
REC_FETCH_OK=0
RECOVERY_PARSED=""
if fetch_https --connect-timeout 15 --max-time 45 --max-filesize 33554432 -fsSL -- \
    https://dl.google.com/dl/edgedl/chromeos/recovery/recovery2.json > "$RECOVERY_JSON_FILE" &&
    jq -e 'type=="array" and length>0' "$RECOVERY_JSON_FILE" >/dev/null; then
    REC_FETCH_OK=1
    RECOVERY_PARSED=$(parse_recovery_sources "$RECOVERY_JSON_FILE" "$CROS_BOARD" "$CROS_CHANNEL" "$BRUNCH_MILESTONE" || true)
fi
RECOVERY_AVAILABLE=true
[ -n "$RECOVERY_PARSED" ] || RECOVERY_AVAILABLE=false

CROS_IS_NEWER=false
RECOVERY_SOURCE=""
RECOVERY_ZIP_URL=""
LATEST_CROS_PLATFORM_VER=""
RECOVERY_SHA1=""
RECOVERY_ZIP_SIZE="0"

if [ "$RECOVERY_AVAILABLE" = "true" ]; then
    IFS='|' read -r RECOVERY_SOURCE RECOVERY_ZIP_URL LATEST_CROS_PLATFORM_VER RECOVERY_SHA1 RECOVERY_ZIP_SIZE _recovery_image_size <<EOF
$RECOVERY_PARSED
EOF
    RECOVERY_ZIP_SIZE=$(normalize_int "${RECOVERY_ZIP_SIZE:-0}")
    printf 'Matched Recovery    : Milestone r%s | Platform %s (Source: %s)\n' "$BRUNCH_MILESTONE" "$LATEST_CROS_PLATFORM_VER" "$RECOVERY_SOURCE"
    if ! validate_download_url recovery "$RECOVERY_ZIP_URL"; then
        printf 'ERROR: Untrusted recovery download URL: %s\n' "$RECOVERY_ZIP_URL"
        exit 1
    fi

    if [ "$BRUNCH_MILESTONE" -gt "$RECORDED_CROS_MILESTONE" ] || \
       { [ "$BRUNCH_MILESTONE" -eq "$RECORDED_CROS_MILESTONE" ] && is_newer_version "$LATEST_CROS_PLATFORM_VER" "$RECORDED_CROS_PLATFORM_VERSION"; }; then
        CROS_IS_NEWER=true
    fi
else
    if [ "$REC_FETCH_OK" -eq 0 ]; then
        printf 'ERROR: Failed to fetch ChromeOS recovery metadata from Google (network/DNS timeout).\n'
        exit 1
    fi
    printf 'Notice              : No recovery image found online for Milestone r%s.\n' "$BRUNCH_MILESTONE"
fi

plan_components
report_rex_plan
if [ "$CROS_BOARD" = volteer ] && [ "$DRY_RUN" = true ] &&
   { [ "$DO_UPDATE_CROS" = true ] || ! with_framework ro has_cached_rex "$REX_TARGET" || ! rex_assets_current / "$REX_TARGET"; }; then
    if with_framework ro has_cached_rex "$REX_TARGET"; then
        echo "Rex source          : matching local donor cache."
    else
        check_rex_download "$RECOVERY_JSON_FILE" "$REX_TARGET" "$REX_MILESTONE" || exit 1
    fi
fi
if [ "$DO_UPDATE_CROS" = true ] && [ "$REQUIRE_RECOVERY_SHA1" = true ] && [ -z "${RECOVERY_SHA1:-}" ]; then
    echo 'Cannot stage a ChromeOS recovery without its catalog checksum.' >&2
    exit 1
fi
REX_ARCHIVE="$WORK_DIR/rex-libs.tar.gz"
if [ "$DO_UPDATE_CROS" != true ]; then
    echo "No compatible ChromeOS upgrade needed. Use --rex-libs to verify or refresh all assets."
    exit 0
fi
[ "$CROS_BOARD" = volteer ] && [ "$BRUNCH_MILESTONE" = "$SYS_MILESTONE" ] || exit 1
if [ "$DRY_RUN" != true ] && { [ -n "$LOCAL_DONOR" ] || ! with_framework ro has_cached_rex "$REX_TARGET"; }; then
    prepare_rex_archive "$REX_TARGET" "$REX_MILESTONE" "$REX_ARCHIVE"
fi
RECOVERY_ZIP="$WORK_DIR/recovery.bin.zip"
RECOVERY_CACHED=false
need=$(( (RECOVERY_ZIP_SIZE+1023)/1024 + 524288 ))
free=$(df -Pk /mnt/stateful_partition | awk 'END {print $4}')
echo "OS archive plus reserve: $need KiB. Rebuild needs 4 GiB plus 256 MiB after cleanup."
[ "$free" -gt "$need" ] && [ "$free" -gt 4456448 ] || { echo 'Insufficient STATE space' >&2; exit 1; }
if [ "$DRY_RUN" = true ]; then
    echo "Plan: verify donor, hold boot, stage ROOT-B, validate system, camera and Chrome pack, commit. Image compatibility untested."
    exit 0
fi
fetch_and_verify_recovery() {
    if [ "$RECOVERY_CACHED" = "true" ]; then
        return 0
    fi
    printf 'Downloading ChromeOS recovery archive (%s)...\n' "$LATEST_CROS_PLATFORM_VER"
    download_with_progress "$RECOVERY_ZIP_URL" "$RECOVERY_ZIP" "ChromeOS recovery archive (${LATEST_CROS_PLATFORM_VER})"
    if [ -n "${RECOVERY_SHA1:-}" ]; then
        ACTUAL_SHA1=$(sha1sum "$RECOVERY_ZIP" | awk '{print tolower($1)}')
        EXPECTED_SHA1=$(printf '%s' "$RECOVERY_SHA1" | tr '[:upper:]' '[:lower:]')
        if [ "$EXPECTED_SHA1" != "$ACTUAL_SHA1" ]; then
            printf 'ERROR: Recovery ZIP SHA-1 mismatch! Expected %s, got %s.\n' "$RECOVERY_SHA1" "$ACTUAL_SHA1"
            exit 1
        fi
        printf 'Recovery ZIP SHA-1 checksum verified.\n'
    fi
    RECOVERY_CACHED=true
}

DEST_DISK=$(rootdev -d)
case "$DEST_DISK" in
    *[0-9]) PART_PREFIX="${DEST_DISK}p" ;;
    *) PART_PREFIX="${DEST_DISK}" ;;
esac
PART_ROOTB=$(cgpt find -l ROOT-B "$DEST_DISK" 2>/dev/null | head -n 1 || true)
[ -n "$PART_ROOTB" ] && [ -b "$PART_ROOTB" ] || PART_ROOTB="${PART_PREFIX}5"
check_unmounted_target() {
    _dev="$1"
    _mnt=$(awk -v d="$_dev" '$1 == d { print $2; exit }' /proc/mounts) || exit 1
    if [ -n "$_mnt" ]; then
        printf 'ERROR: Target partition %s is currently mounted at %s. Unmount it first (sudo umount %s) before updating.\n' "$_dev" "$_mnt" "$_mnt"
        exit 1
    fi
}
[ "$DO_UPDATE_CROS" = "true" ] && check_unmounted_target "$PART_ROOTB"

fetch_and_verify_recovery
with_framework rw hold_donor
with_framework rw publish_bundle "$REX_TARGET"
if [ "$DO_UPDATE_CROS" = true ]; then
    printf 'Running: /usr/sbin/chromeos-update -z %s --no-activate\n' "$RECOVERY_ZIP"
    /usr/sbin/chromeos-update -z "$RECOVERY_ZIP" --no-activate

    if ! mount -o ro,noload,nosuid,nodev,noexec "$PART_ROOTB" "$MNT_CHECK" 2>/dev/null; then
        mount -o ro,nosuid,nodev,noexec "$PART_ROOTB" "$MNT_CHECK"
    fi
    if [ -L "${MNT_CHECK}/etc" ] || [ ! -d "${MNT_CHECK}/etc" ]; then
        umount "$MNT_CHECK"
        printf 'ERROR: Untrusted /etc directory inside flashed ROOT-B.\n'
        exit 1
    fi
    FLASHED_BOARD=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_BOARD" "none")
    FLASHED_PLATFORM_VER=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_VERSION" "none")
    FLASHED_MILESTONE=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_CHROME_MILESTONE" "0")
    umount "$MNT_CHECK"

    if [ "${FLASHED_BOARD%%-*}" != "$CROS_BOARD" ] || \
       [ "$FLASHED_PLATFORM_VER" != "$LATEST_CROS_PLATFORM_VER" ] || \
       [ "$FLASHED_MILESTONE" != "$BRUNCH_MILESTONE" ]; then
        printf 'ERROR: ROOT-B verification failed! Found board=%s, %s (%s), expected board=%s, %s (%s).\n' \
            "$FLASHED_BOARD" "$FLASHED_MILESTONE" "$FLASHED_PLATFORM_VER" "$CROS_BOARD" "$BRUNCH_MILESTONE" "$LATEST_CROS_PLATFORM_VER"
        exit 1
    fi
    printf 'Verified %s (ROOT-B): ChromeOS %s (%s).\n' "$PART_ROOTB" "$FLASHED_MILESTONE" "$FLASHED_PLATFORM_VER"
    rm -f -- "$RECOVERY_ZIP"
    RECORDED_CROS_MILESTONE="$BRUNCH_MILESTONE"
    RECORDED_CROS_PLATFORM_VERSION="$LATEST_CROS_PLATFORM_VER"
fi
if [ "$CROS_BOARD" = volteer ]; then
    with_framework ro has_cached_rex "$REX_TARGET" || { echo "Donor verification failed before activation" >&2; exit 1; }
fi
sync
BRUNCH_ACTIVATION_VERSION="$REX_TARGET" BRUNCH_ACTIVATION_MILESTONE="$BRUNCH_MILESTONE" \
    /usr/sbin/chromeos-update --activate-only
TMP_STATE=$(mktemp "${STATE_DIR}/.version_state.tmp.XXXXXX")
cat <<EOF > "$TMP_STATE"
RECORDED_CROS_MILESTONE="$(sanitize_state_val "$RECORDED_CROS_MILESTONE")"
RECORDED_CROS_PLATFORM_VERSION="$(sanitize_state_val "$RECORDED_CROS_PLATFORM_VERSION")"
RECORDED_BRUNCH_RELEASE="$(sanitize_state_val "$RECORDED_BRUNCH_RELEASE")"
RECORDED_BRUNCH_MILESTONE="$(sanitize_state_val "$RECORDED_BRUNCH_MILESTONE")"
RECORDED_BRUNCH_DATE="$(sanitize_state_val "$RECORDED_BRUNCH_DATE")"
EOF
chmod 0600 "$TMP_STATE"
mv -f -- "$TMP_STATE" "$STATE_FILE"
TMP_STATE=""

printf '[%s] Update verified and recorded! Reboot manually whenever ready.\n' "$(date '+%Y-%m-%d %H:%M:%S')"
UPDATER_EOF
    run_priv chown 0:0 "$TMP_FILE" || return 1
    run_priv chmod 0755 "$TMP_FILE" || return 1
    set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" || return 1
    run_priv mv -fT -- "$TMP_FILE" "$target" || return 1
    TMP_FILE=""
}

install_update_copy() {
    src_u="$1"; dst_u="$2"; err_b="$3"
    d_dir=$(dirname -- "$dst_u"); d_base=$(basename -- "$dst_u")
    run_priv mkdir -p "$d_dir" || { mark_err "$err_b"; return 1; }
    TMP_FILE=$(run_priv mktemp "${d_dir}/.${d_base}.tmp.XXXXXX") || { mark_err "$err_b"; return 1; }
    if run_priv cp -p -- "$src_u" "$TMP_FILE" && run_priv chown 0:0 "$TMP_FILE" && run_priv chmod 0755 "$TMP_FILE"; then
        if set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" &&
           run_priv mv -fT -- "$TMP_FILE" "$dst_u"; then
            TMP_FILE=""
        else
            run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            mark_err "$err_b"
        fi
    else
        run_priv rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err "$err_b"
    fi
}

apply_cached_rex || mark_err 16

if write_update_script "${ROOT}/usr/share/brunch-updater/update"; then
    preview=$ROOTC/packages/time-of-day-r158.zstd
    if [ -f "$preview" ] && [ ! -L "$preview" ] &&
        [ "$(sha256sum < "$preview")" = '6ed8c3e1319946917f0e207b475badff56718af6c1236644db8ca73876a92bd5  -' ]; then
        atomic_install_file "$preview" "$ROOT/usr/share/brunch-updater/time-of-day-r158.zstd" 0644 "" u:object_r:cros_system_file:s0 || mark_err 8
    fi
    install_update_copy "${ROOT}/usr/share/brunch-updater/update" "${ROOT}/usr/sbin/update" 4 || exit "$ret"
    install_update_copy "${ROOT}/usr/share/brunch-updater/update" "${ROOT}/usr/bin/update" 4 || exit "$ret"
else
    run_priv rm -f -- "${TMP_FILE:-}" 2>/dev/null || true
    TMP_FILE=""
    mark_err 2
fi

job=$ROOT/etc/init/brunch-install-update.conf
if [ -f "$job" ] && [ ! -L "$job" ] && grep -Fxq '    exec /usr/sbin/update --check' "$job"; then
    run_priv rm -f -- "$job" || mark_err 8
fi
exit "$ret"
