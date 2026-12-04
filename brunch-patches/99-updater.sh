#!/bin/sh
# Install pure POSIX sh chromeos-update manual updater script.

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
TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.chromeos-update.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'UPDATE' && chmod 0755 "$TMP_FILE" && mv -f "$TMP_FILE" "${ROOT}/usr/sbin/chromeos-update"
#!/bin/sh
# Pure POSIX sh manual updater for ChromeOS and Brunch partitions.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
    printf '\n'
    printf 'Brunch updater: update ChromeOS or brunch in the running environment.\n'
    printf 'Usage: chromeos-update -f (Brunch release archive) -r (ChromeOS recovery image)\n'
    printf -- '-f, --framework (Brunch release archive path): Update brunch\n'
    printf -- '-e, --efi: Update the efi partition (to be used in addition to -f flag)\n'
    printf -- '-r, --recovery (unzipped ChromeOS recovery image path): Update chromeos\n'
    printf -- '-h, --help: Display this menu\n'
}

resolve_existing_file() {
    p="$1"
    p_dir=$(dirname -- "$p")
    p_base=$(basename -- "$p")
    abs_dir=$(CDPATH= cd -- "$p_dir" && pwd -P)
    readlink -f "${abs_dir%/}/${p_base}" 2>/dev/null || printf '%s/%s\n' "${abs_dir%/}" "$p_base"
}

stream_file() {
    src="$1"
    dst="$2"
    if command -v pv >/dev/null 2>&1; then
        pv "$src" > "$dst"
    else
        dd if="$src" of="$dst" bs=1048576 conv=fsync 2>/dev/null || cat "$src" > "$dst"
    fi
}

recovery=""
framework=""
update_efi=0

while [ $# -gt 0 ]; do
    case "$1" in
        -r|--recovery)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            if [ ! -f "$1" ]; then
                printf 'ChromeOS recovery image %s not found\n' "$1" >&2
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
        -f|--framework)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            if [ ! -f "$1" ]; then
                printf 'Brunch release archive not found: %s\n' "$1" >&2
                exit 1
            fi
            fw_abs=$(resolve_existing_file "$1")
            if ! tar -tzf "$fw_abs" rootc.img >/dev/null 2>&1 && ! tar -tzf "$fw_abs" ./rootc.img >/dev/null 2>&1; then
                printf '%s is not a valid Brunch release archive\n' "$1" >&2
                exit 1
            fi
            framework="$fw_abs"
            ;;
        -e|--efi)
            update_efi=1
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

if [ -z "$framework" ] && [ -z "$recovery" ]; then
    printf 'At least one of -f or -r must be provided.\n' >&2
    usage >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    printf 'Please run this script with sudo\n' >&2
    exit 1
fi

if [ -n "$framework" ] && [ "$update_efi" -eq 1 ]; then
    if ! tar -tzf "$framework" efi_secure.img >/dev/null 2>&1 && ! tar -tzf "$framework" ./efi_secure.img >/dev/null 2>&1; then
        printf '%s does not contain efi_secure.img\n' "$framework" >&2
        exit 1
    fi
fi

BASE_STAGE="/mnt/stateful_partition/unencrypted/brunch_updater"
if [ -L "/mnt/stateful_partition/unencrypted" ] || [ -L "$BASE_STAGE" ] || [ -L "${BASE_STAGE}/.lock" ]; then
    printf 'Refusing symlink staging path in %s\n' "$BASE_STAGE" >&2
    exit 1
fi
mkdir -p "$BASE_STAGE"
chmod 0700 "$BASE_STAGE"
STAGE_DIR=""
cleanup() {
    [ -n "${STAGE_DIR:-}" ] && rm -rf -- "$STAGE_DIR" || true
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

exec 9>"${BASE_STAGE}/.lock"
chmod 0600 "${BASE_STAGE}/.lock" 2>/dev/null || true
flock -n 9 || { printf 'Another chromeos-update instance is already running.\n' >&2; exit 1; }

cd /
destination=$(rootdev -d)
case "$destination" in
    *[0-9]) partition="${destination}p" ;;
    *) partition="$destination" ;;
esac
resolve_part_idx() {
    _img="$1"; _lbl="$2"; _fb="$3"
    _idx=$(cgpt find -n -l "$_lbl" "$_img" 2>/dev/null | head -n 1 || true)
    case "$_idx" in
        ''|*[!0-9]*) printf '%s\n' "$_fb" ;;
        *) printf '%s\n' "$_idx" ;;
    esac
}
dest_kerna=$(resolve_part_idx "$destination" "KERN-A" "2")
dest_kernb=$(resolve_part_idx "$destination" "KERN-B" "4")
dest_rootb=$(resolve_part_idx "$destination" "ROOT-B" "5")
dest_rootc=$(resolve_part_idx "$destination" "ROOT-C" "7")
dest_efi=$(resolve_part_idx "$destination" "EFI-SYSTEM" "12")

if [ -n "$framework" ]; then
    avail_kb=$(df -Pk "$BASE_STAGE" | awk 'NR == 2 { print $4 }')
    if [ $(( avail_kb - (2 * 1024 * 1024) )) -lt 0 ]; then
        printf 'Not enough space to update Brunch.\n' >&2
        exit 1
    fi
    STAGE_DIR=$(mktemp -d "${BASE_STAGE}/work.XXXXXX")
    chmod 0700 "$STAGE_DIR"
    if ! tar --no-same-owner -zxf "$framework" -C "$STAGE_DIR"; then
        printf 'Failed to extract %s\n' "$framework" >&2
        exit 1
    fi
    if [ ! -f "${STAGE_DIR}/rootc.img" ] || [ -L "${STAGE_DIR}/rootc.img" ]; then
        printf 'Invalid rootc.img in extracted archive\n' >&2
        exit 1
    fi
    if ! stream_file "${STAGE_DIR}/rootc.img" "${partition}${dest_rootc}"; then
        printf 'Failed to write the brunch framework partition.\n' >&2
        exit 1
    fi
    if [ "$update_efi" -eq 1 ]; then
        if [ ! -f "${STAGE_DIR}/efi_secure.img" ] || [ -L "${STAGE_DIR}/efi_secure.img" ]; then
            printf 'Invalid efi_secure.img in extracted archive\n' >&2
            exit 1
        fi
        if ! stream_file "${STAGE_DIR}/efi_secure.img" "${partition}${dest_efi}"; then
            printf 'Failed to write the EFI partition.\n' >&2
            exit 1
        fi
    fi
    rm -rf -- "$STAGE_DIR"
    STAGE_DIR=""
    cgpt add -i "$dest_kerna" -S 0 -T 15 -P 0 "$destination"
    cgpt add -i "$dest_kernb" -S 0 -T 15 -P 15 "$destination"
    sync
    printf 'Brunch updated.\n'
fi

if [ -n "$recovery" ]; then
    rec_roota=$(resolve_part_idx "$recovery" "ROOT-A" "3")
    start=$(cgpt show -i "$rec_roota" -b "$recovery")
    size=$(cgpt show -i "$rec_roota" -s "$recovery")
    rootb=$(cgpt show -i "$dest_rootb" -s "$destination")
    if [ -z "$start" ] || [ -z "$size" ] || [ -z "$rootb" ]; then
        printf 'Could not read the partition tables of %s and %s\n' "$recovery" "$destination" >&2
        exit 1
    fi
    if [ "$size" -gt "$rootb" ]; then
        printf 'Recovery ROOT-A (%s sectors) does not fit in ROOT-B (%s sectors)\n' "$size" "$rootb" >&2
        exit 1
    fi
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
    if dd if=/dev/null of=/dev/null count=0 status=progress 2>/dev/null; then
        if ! dd if="$recovery" of="${partition}${dest_rootb}" bs="$dd_bs" skip="$dd_skip" count="$dd_cnt" conv=fsync status=progress; then
            printf 'Failed to write ROOT-B. ChromeOS was not updated and partition priorities are unchanged.\n' >&2
            exit 1
        fi
    else
        if ! dd if="$recovery" of="${partition}${dest_rootb}" bs="$dd_bs" skip="$dd_skip" count="$dd_cnt" conv=fsync; then
            printf 'Failed to write ROOT-B. ChromeOS was not updated and partition priorities are unchanged.\n' >&2
            exit 1
        fi
    fi
    sync
    cgpt add -i "$dest_kerna" -S 0 -T 15 -P 0 "$destination"
    cgpt add -i "$dest_kernb" -S 0 -T 15 -P 15 "$destination"
    sync
    printf 'ChromeOS updated.\n'
fi

exit 0
UPDATE
then
    TMP_FILE=""
    set_selinux_ctx "${ROOT}/usr/sbin/chromeos-update" "$REF_BIN" "u:object_r:cros_system_file:s0"
else
    ret=1
fi

exit "$ret"
