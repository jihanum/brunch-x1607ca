#!/bin/sh
# Install pure POSIX sh chromeos-update manual updater script (zero-stage streaming).

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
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
        chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr -h --only-values -n security.selinux -- "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -h -n security.selinux -v "$ref_ctx" -- "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -h -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || \
        setfattr -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || true
    fi
    return 0
}

REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"

mkdir -p "${ROOT}/usr/sbin"
TMP_FILE=$(mktemp "${ROOT}/usr/sbin/.chromeos-update.tmp.XXXXXX")
if cat > "$TMP_FILE" <<'UPDATE' && chmod 0755 "$TMP_FILE"
#!/bin/sh
# Pure POSIX sh manual updater for ChromeOS and Brunch partitions (zero-stage streaming).

set -eu
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
    printf '\n'
    printf 'Brunch updater: update ChromeOS or brunch in the running environment.\n'
    printf 'Usage: chromeos-update [-f <brunch.tar.gz>] [-e] [-r <recovery.bin> | -z <recovery.bin.zip>] [-n | --activate-only]\n'
    printf -- '-f, --framework (Brunch release archive path): Update brunch (streams rootc.img directly)\n'
    printf -- '-e, --efi: Update the efi partition (to be used in addition to -f flag)\n'
    printf -- '-r, --recovery (unzipped ChromeOS recovery image path): Update chromeos\n'
    printf -- '-z, --recovery-zip (zipped ChromeOS recovery .bin.zip path): Stream ChromeOS ROOT-A directly without extracting .bin\n'
    printf -- '-n, --no-activate: Write partitions without switching KERN-A/KERN-B boot priorities\n'
    printf -- '    --activate-only: Switch KERN-A/KERN-B boot priorities without writing partitions\n'
    printf -- '-h, --help: Display this menu\n'
}

resolve_existing_file() {
    p="$1"
    p_dir=$(dirname -- "$p")
    p_base=$(basename -- "$p")
    abs_dir=$(CDPATH= cd -- "$p_dir" && pwd -P)
    readlink -f "${abs_dir%/}/${p_base}" 2>/dev/null || printf '%s/%s\n' "${abs_dir%/}" "$p_base"
}

tar_member_info() {
    arc="$1"; name="$2"
    if tar -tzf "$arc" -- "$name" >/dev/null 2>&1; then
        mem="$name"
    elif tar -tzf "$arc" -- "./$name" >/dev/null 2>&1; then
        mem="./$name"
    else
        return 1
    fi
    meta=$(tar -tvzf "$arc" -- "$mem" 2>/dev/null | head -n 1 || true)
    case "$meta" in
        -*) ;;
        *) return 1 ;;
    esac
    sz=$(printf '%s\n' "$meta" | awk '{ print $3 }')
    case "$sz" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$sz" -gt 0 ] || return 1
    printf '%s|%s\n' "$mem" "$sz"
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
            -*|*/*|*..*) continue ;;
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

parse_gpt_from_stdin() {
    dd bs=512 count=128 iflag=fullblock 2>/dev/null | od -v -An -tu1 | awk '
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
    function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
    function u64(o) { return u32(o) + u32(o + 4) * 4294967296 }
    END {
        if (n < 1024) exit 1
        sig = sprintf("%c%c%c%c%c%c%c%c", b[512], b[513], b[514], b[515], b[516], b[517], b[518], b[519])
        if (sig != "EFI PART") exit 1
        part_lba = u64(512 + 72)
        num_ent  = u32(512 + 80)
        ent_sz   = u32(512 + 84)
        if (part_lba < 2 || num_ent < 1 || ent_sz < 128) exit 1
        base = part_lba * 512
        for (e = 0; e < num_ent; e++) {
            off = base + e * ent_sz
            if (off + ent_sz > n) break
            nz = 0
            for (k = 0; k < 16; k++) {
                if (b[off + k] != 0) { nz = 1; break }
            }
            if (!nz) continue
            slba = u64(off + 32)
            elba = u64(off + 40)
            if (elba < slba) continue
            name = ""
            for (k = 56; k + 1 < ent_sz && k < 128; k += 2) {
                ch = b[off + k] + b[off + k + 1] * 256
                if (ch == 0) break
                if (ch >= 32 && ch < 127) name = name sprintf("%c", ch)
            }
            printf "PART %d|%s|%.0f|%.0f\n", e + 1, name, slba, (elba - slba + 1)
        }
    }'
}

verify_tar_member_stream() {
    arc="$1"; mem="$2"; exp_bytes="$3"
    rm -f -- "${RUN_TMP}/tar_chk.rc" "${RUN_TMP}/tar_chk.cnt"
    wr_rc=0
    {
        tar -xOzf "$arc" -- "$mem" 2>/dev/null
        printf '%s\n' "$?" > "${RUN_TMP}/tar_chk.rc"
    } | wc -c > "${RUN_TMP}/tar_chk.cnt" || wr_rc=$?
    [ "$wr_rc" -eq 0 ] || return 1
    tar_rc=$(tr -dc '0-9' < "${RUN_TMP}/tar_chk.rc" 2>/dev/null || printf '1')
    tar_cnt=$(tr -dc '0-9' < "${RUN_TMP}/tar_chk.cnt" 2>/dev/null || printf '0')
    [ "${tar_rc:-1}" = "0" ] && [ "${tar_cnt:-0}" = "$exp_bytes" ]
}

stream_tar_member_to_dev() {
    arc="$1"; mem="$2"; exp_bytes="$3"; dst_dev="$4"
    rm -f -- "${RUN_TMP}/tar_wr.rc" "${RUN_TMP}/tar_dd.err"
    wr_rc=0
    {
        tar -xOzf "$arc" -- "$mem" 2>/dev/null
        printf '%s\n' "$?" > "${RUN_TMP}/tar_wr.rc"
    } | dd bs=1048576 iflag=fullblock of="$dst_dev" conv=fsync 2>"${RUN_TMP}/tar_dd.err" || wr_rc=$?
    [ "$wr_rc" -eq 0 ] || return 1
    tar_rc=$(tr -dc '0-9' < "${RUN_TMP}/tar_wr.rc" 2>/dev/null || printf '1')
    [ "${tar_rc:-1}" = "0" ] || return 1
    awk -v exp_sz="$exp_bytes" '/bytes.*copied/ { if ($1 == exp_sz) ok = 1 } END { exit !ok }' "${RUN_TMP}/tar_dd.err" 2>/dev/null
}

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
        -f|--framework)
            if [ $# -lt 2 ]; then
                printf 'Missing value for %s\n' "$1" >&2
                usage >&2
                exit 1
            fi
            shift
            if [ ! -f "$1" ] || [ -L "$1" ]; then
                printf 'Brunch release archive not found or invalid: %s\n' "$1" >&2
                exit 1
            fi
            fw_abs=$(resolve_existing_file "$1")
            if ! tar_member_info "$fw_abs" "rootc.img" >/dev/null 2>&1; then
                printf '%s is not a valid Brunch release archive\n' "$1" >&2
                exit 1
            fi
            framework="$fw_abs"
            ;;
        -e|--efi)
            update_efi=1
            ;;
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

rootc_mem=""
rootc_img_bytes="0"
if [ -n "$framework" ]; then
    rc_info=$(tar_member_info "$framework" "rootc.img") || {
        printf '%s does not contain a valid rootc.img\n' "$framework" >&2
        exit 1
    }
    rootc_mem=${rc_info%%|*}
    rootc_img_bytes=${rc_info#*|}
fi

efi_mem=""
efi_img_bytes="0"
if [ -n "$framework" ] && [ "$update_efi" -eq 1 ]; then
    ef_info=$(tar_member_info "$framework" "efi_secure.img") || {
        printf '%s does not contain efi_secure.img\n' "$framework" >&2
        exit 1
    }
    efi_mem=${ef_info%%|*}
    efi_img_bytes=${ef_info#*|}
fi

BASE_STAGE="/mnt/stateful_partition/unencrypted/brunch_updater"
for pchk in /mnt /mnt/stateful_partition /mnt/stateful_partition/unencrypted /run; do
    [ ! -L "$pchk" ] || { printf 'Refusing symlink parent %s\n' "$pchk" >&2; exit 1; }
done
if [ -L "$BASE_STAGE" ] || [ -L /run/chromeos-update.lock ]; then
    printf 'Refusing symlink staging/lock path\n' >&2
    exit 1
fi

RUN_TMP=""
cleanup() {
    [ -n "${RUN_TMP:-}" ] && rm -rf -- "$RUN_TMP" || true
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

exec 9>>/run/chromeos-update.lock
flock -n 9 || { printf 'Another chromeos-update instance is already running.\n' >&2; exit 1; }
chmod 0600 /run/chromeos-update.lock 2>/dev/null || true

# Clean up any legacy staging directory leftovers from older chromeos-update runs.
if [ -d "$BASE_STAGE" ] && [ ! -L "$BASE_STAGE" ]; then
    rm -rf -- "$BASE_STAGE" 2>/dev/null || true
fi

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

if [ "$activate_only" -eq 1 ]; then
    sync
    cgpt add -i "$dest_kerna" -S 0 -T 15 -P 0 "$destination"
    cgpt add -i "$dest_kernb" -S 0 -T 15 -P 15 "$destination"
    sync
    printf 'Update complete.\n'
    exit 0
fi

# Pre-validate recovery image & partition fit BEFORE modifying ROOT-C/EFI or KERN-B priorities.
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
    rec_bytes=$((size * 512))
    if [ "$rec_bytes" -gt "$rootb_bytes" ]; then
        printf 'Recovery ROOT-A (%s bytes) does not fit in ROOT-B (%s bytes)\n' "$rec_bytes" "$rootb_bytes" >&2
        exit 1
    fi
fi

if [ -n "$recovery_zip" ]; then
    zip_bin_member=$(find_zip_bin_member "$recovery_zip") || {
        printf '%s does not contain exactly one top-level .bin image\n' "$recovery_zip" >&2
        exit 1
    }
    gpt_lines=$(bsdtar -xOf "$recovery_zip" -- "$zip_bin_member" 2>/dev/null | parse_gpt_from_stdin || true)
    if [ -z "$gpt_lines" ]; then
        printf '%s (%s) does not contain a valid GPT header\n' "$recovery_zip" "$zip_bin_member" >&2
        exit 1
    fi
    efi_b=$(printf '%s\n' "$gpt_lines" | awk -F'|' '$2 == "EFI-SYSTEM" { print $3; exit }')
    roota_pair=$(printf '%s\n' "$gpt_lines" | awk -F'|' '$2 == "ROOT-A" { print $3 ":" $4; exit }')
    case "${efi_b:-0}" in ''|*[!0-9]*) efi_b=0 ;; esac
    start=${roota_pair%%:*}
    size=${roota_pair#*:}
    case "${start}:${size}" in
        ''|*:*[!0-9]*|*[!0-9]*:*) printf 'Could not parse ROOT-A geometry in %s\n' "$zip_bin_member" >&2; exit 1 ;;
    esac
    if [ "$efi_b" -eq 0 ] || [ "$start" -eq 0 ] || [ "$size" -le 0 ]; then
        printf 'Invalid ChromeOS GPT layout inside %s (%s)\n' "$recovery_zip" "$zip_bin_member" >&2
        exit 1
    fi
    [ -b "$rootb_dev" ] || { printf 'Target partition %s is not a block device\n' "$rootb_dev" >&2; exit 1; }
    rootb_bytes=$(blockdev --getsize64 "$rootb_dev" 2>/dev/null || printf '0')
    case "$rootb_bytes" in ''|*[!0-9]*) rootb_bytes=0 ;; esac
    rec_bytes=$((size * 512))
    if [ "$rec_bytes" -gt "$rootb_bytes" ]; then
        printf 'Recovery ROOT-A (%s bytes) does not fit in ROOT-B (%s bytes)\n' "$rec_bytes" "$rootb_bytes" >&2
        exit 1
    fi
fi

# Stream ChromeOS recovery BEFORE Brunch when both are requested, or independently.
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
    if ! dd if="$recovery" of="$rootb_dev" bs="$dd_bs" skip="$dd_skip" count="$dd_cnt" conv=fsync 2>"${RUN_TMP}/rec_dd.err"; then
        printf 'Failed to write ROOT-B. ChromeOS was not updated and partition priorities are unchanged.\n' >&2
        exit 1
    fi
    printf 'ChromeOS partition written.\n'
fi

if [ -n "$recovery_zip" ]; then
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
        # Drain remaining archive bytes to EOF so bsdtar completes full ZIP CRC32 validation.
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
    printf 'ChromeOS partition written (ZIP CRC32 verified).\n'
fi

if [ -n "$framework" ]; then
    rootc_dev="${partition}${dest_rootc}"
    [ -b "$rootc_dev" ] || { printf 'Target partition %s is not a block device\n' "$rootc_dev" >&2; exit 1; }
    rootc_part_bytes=$(blockdev --getsize64 "$rootc_dev" 2>/dev/null || printf '0')
    case "$rootc_part_bytes" in ''|*[!0-9]*) rootc_part_bytes=0 ;; esac
    if [ "$rootc_img_bytes" -le 0 ] || [ "$rootc_img_bytes" -gt "$rootc_part_bytes" ]; then
        printf 'rootc.img (%s bytes) does not fit in %s (%s bytes)\n' "$rootc_img_bytes" "$rootc_dev" "$rootc_part_bytes" >&2
        exit 1
    fi

    if ! verify_tar_member_stream "$framework" "$rootc_mem" "$rootc_img_bytes"; then
        printf 'Integrity check failed while streaming %s from %s\n' "$rootc_mem" "$framework" >&2
        exit 1
    fi

    if [ "$update_efi" -eq 1 ]; then
        efi_dev="${partition}${dest_efi}"
        [ -b "$efi_dev" ] || { printf 'Target partition %s is not a block device\n' "$efi_dev" >&2; exit 1; }
        efi_part_bytes=$(blockdev --getsize64 "$efi_dev" 2>/dev/null || printf '0')
        case "$efi_part_bytes" in ''|*[!0-9]*) efi_part_bytes=0 ;; esac
        if [ "$efi_img_bytes" -le 0 ] || [ "$efi_img_bytes" -gt "$efi_part_bytes" ]; then
            printf 'efi_secure.img (%s bytes) does not fit in %s (%s bytes)\n' "$efi_img_bytes" "$efi_dev" "$efi_part_bytes" >&2
            exit 1
        fi
        if ! verify_tar_member_stream "$framework" "$efi_mem" "$efi_img_bytes"; then
            printf 'Integrity check failed while streaming %s from %s\n' "$efi_mem" "$framework" >&2
            exit 1
        fi
    fi

    printf 'Streaming %s (%s MB) directly to %s...\n' "$rootc_mem" "$((rootc_img_bytes / 1048576))" "$rootc_dev"
    if ! stream_tar_member_to_dev "$framework" "$rootc_mem" "$rootc_img_bytes" "$rootc_dev"; then
        printf 'Failed to write the brunch framework partition.\n' >&2
        exit 1
    fi
    if [ "$update_efi" -eq 1 ]; then
        if ! stream_tar_member_to_dev "$framework" "$efi_mem" "$efi_img_bytes" "$efi_dev"; then
            printf 'Failed to write the EFI partition.\n' >&2
            exit 1
        fi
    fi
    printf 'Brunch partitions written.\n'
fi

if [ "$no_activate" -eq 0 ]; then
    sync
    cgpt add -i "$dest_kerna" -S 0 -T 15 -P 0 "$destination"
    cgpt add -i "$dest_kernb" -S 0 -T 15 -P 15 "$destination"
    sync
    printf 'Update complete.\n'
else
    sync
    printf 'Partitions written (--no-activate; boot priorities unchanged).\n'
fi

exit 0
UPDATE
then
    set_selinux_ctx "$TMP_FILE" "$REF_BIN" "u:object_r:cros_unconfined_exec:s0"
    if mv -f -- "$TMP_FILE" "${ROOT}/usr/sbin/chromeos-update"; then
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
